# AGENTS.md

GitOps infrastructure for a multi-node k3s cluster (domain: `bapttf.com`), managed by ArgoCD with the App of Apps pattern. No CI pipeline, no task runner -- pushing to `main` is the deploy mechanism.

Cluster nodes communicate over Tailscale (WireGuard). Flannel VXLAN is used for the pod overlay network, encapsulated inside the Tailscale tunnel.

## Repo layout

- `root-app.yaml` -- ArgoCD root Application, points at `apps/`
- `apps/` -- ArgoCD Application CRs (one per service). ArgoCD prunes anything removed from here
- `system/` -- platform services (Traefik, cert-manager, CNPG, Infisical, etc.). Mostly **Kustomize + Helm inflation** (`helmCharts:` in `kustomization.yaml`)
- `workloads/` -- application workloads as Kustomize dirs (no Helm inflation)
- `disable-apps/` -- parking lot for disabled apps. Move an Application CR here to disable it (prune removes it on sync). Move it back to `apps/` to re-enable
- `argocd-bootstrap.yaml` -- pre-rendered ArgoCD install. **Regenerate after changing `system/argocd/`**: `kustomize build --enable-helm system/argocd/ > argocd-bootstrap.yaml`
- `scripts/` -- one-shot data migration scripts (Docker Compose -> k3s). Not part of ongoing workflow

## How apps are wired

Each file in `apps/` is an ArgoCD `Application` CR pointing to either:
1. A `system/<name>/` or `workloads/<name>/` directory (Kustomize, including Helm inflation via `helmCharts:`)
2. An upstream Helm chart directly (e.g., `sealed-secrets`, `infisical-operator`)

All apps auto-sync with `prune: true` and `selfHeal: true`. Every app creates its own namespace via `CreateNamespace=true` sync option.

## Secrets: two-tier model

1. **SealedSecrets** -- only used for the Infisical bootstrap credential (`system/infisical/00-infisical-auth-secret.yaml`). Sealed with `pub-cert.pem` at repo root
2. **InfisicalSecret CRs** -- all other secrets. Each service has an `infisical-secret.yaml` referencing project `infrastructure`, environment `prod`, and a path like `/argocd` or `/agents/openclaw`

To create or rotate the sealed bootstrap secret:
```bash
kubectl create secret generic infisical-universal-auth \
  --namespace infisical \
  --from-literal=clientId="$CLIENT_ID" \
  --from-literal=clientSecret="$CLIENT_SECRET" \
  --dry-run=client -o yaml | kubeseal --format yaml --cert pub-cert.pem \
  > system/infisical/00-infisical-auth-secret.yaml
```

## Adding a new service

1. Create manifests in `system/<name>/` (with `kustomization.yaml` if using Kustomize/Helm) or `workloads/<name>/`
2. Add an ArgoCD `Application` CR in `apps/<name>.yaml` -- follow an existing file as template, including the Pod Security labels in `managedNamespaceMetadata`. Give every pod `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false` and `automountServiceAccountToken: false`, plus `runAsNonRoot` and `drop: [ALL]` when the image runs as non-root (README "Pod security")
3. If the service needs secrets, add an `infisical-secret.yaml` using `universalAuth` pointed at `infisical-universal-auth` in the `infisical` namespace
4. If publicly exposed, add a Traefik `IngressRoute` on `websecure` with `tls: {}`. TLS is the cluster default wildcard (`system/traefik/certificate.yaml`); do not add a per-app Certificate. The hostname must be proxied by Cloudflare: the default TLSOption only accepts Cloudflare's origin pull certificate. A DNS-only hostname (only `immich` and `drive` today) uses `tls.options: {name: direct, namespace: traefik}` (README "Cloudflare in front of the origin")

## Commit conventions

This repo uses **Conventional Commits**: `type(scope): description`

- **type**: `feat` (new feature), `fix` (bug fix), `docs` (documentation), `build` (automated image bumps), `chore` (maintenance/cleanup), `refactor`
- **scope**: the service or component name (e.g., `monitoring`, `traefik`, `tripkit`, `openclaw`). Omit scope for cross-cutting changes
- **description**: lowercase, imperative mood, concise

Examples:
```
feat(monitoring): replace victoria-metrics with kube-prometheus-stack
fix(authelia): use Cloudflare NTP server instead of disabling check
docs: document all node prerequisites
build: automatic update of voyage
```

## Key conventions

- System Helm charts are inflated via Kustomize (`helmCharts:` block), **not** Helm releases -- ArgoCD must have `--enable-helm` in its Kustomize config
- Namespace per service, named after the service
- TLS: one wildcard cert (`bapttf.com` + `*.bapttf.com`) as Traefik's default TLSStore, issued via DNS-01/Cloudflare. Public IngressRoutes use `tls: {}` (no secretName), which requires Cloudflare Authenticated Origin Pulls. Private ingress: Tailscale `Ingress` with `ingressClassName: tailscale`
- ArgoCD Image Updater auto-commits image tag bumps to `main` for first-party images (`ghcr.io/bapttf/*`, `ghcr.io/rjullien/*`) and `ghcr.io/lmandrelli/some-roast-bot`. Renovate opens PRs for third-party images, Helm charts, and other dependency updates (`renovate.json`)
- Tailnet access (who reaches which tag and port) is documented only in the private repo `BaptTF/infra-private` (`tailscale/README.md`, `tailscale/access-map.md`). Link there; never restate grants in this public repo
- Resource requests must be right-sized to actual usage -- the scheduler relies on them for multi-node placement. `system-reserved` and `kube-reserved` are configured on all nodes so allocatable reflects real available memory

## Gotchas

- `argocd-bootstrap.yaml` is a generated file (~5k lines of CRDs). Do not edit it directly. Regenerate with: `kustomize build --enable-helm system/argocd/ > argocd-bootstrap.yaml`
- `pub-cert.pem` is the SealedSecrets public cert. Committed intentionally -- it is not a secret
- `workloads/agents/` is a Kustomize aggregator. Hermes (leo, lea, lya) lives under `hermes/`, next to bifrost and the other agents. ClusterRoles and the grokbot service account live under `rbac/`
- Monitoring stack (kube-prometheus-stack: Prometheus, node-exporter, kube-state-metrics; no Grafana, agents use the Prometheus and Loki APIs) runs in namespace `monitoring` -- all non-DaemonSet components are scheduled on the worker node by the scheduler (resource-based). A second Prometheus `longterm` keeps one year of application metrics federated from the main one (`system/monitoring/prometheus-longterm.yaml`): a new app whose metrics matter over months must be added to its `match[]`
- CNPG backups use the Barman Cloud plugin (`ObjectStore` `cnpg-r2`, `method: plugin`); the in-tree `barmanObjectStore` is not supported by the operator anymore. Keep the R2 bucket under 10 GB: weekly full backups, 14-day retention
- Bifrost virtual keys: one per client (Hermes lea/leo/lya, vulcain, Tailscale users), values in Infisical `/agents/bifrost/virtual-keys`; only `hermes-lea` reaches `bedrock`. A new Bifrost client needs its own VK (README "Virtual keys")
- OpenCode Go session: default `x-opencode-session` lives on Bifrost `extra_headers`; Hermes overrides with `x-bf-eh-x-opencode-session` (Leo: per conversation via `providers.bifrost.session_affinity_header`; Lea/Lya: static ID). Rotate a stuck static ID via git (see README "OpenCode Go session headers"). Do not put a reverse proxy in front of Bifrost for this.

## Manual operations policy

Any manual setup performed directly on a node (SSH, package installs, kernel config, DNS changes, etc.) **must** be documented in the README for reproducibility. This does not apply to GitOps commits or kubectl cluster operations -- those are self-documenting via Git history and manifests.

## Writing documentation

- Describe the current state: what is configured, where, and what to know to operate it. Not a log: no dated narrative ("renamed on…", "was…"), no list of steps already done, no backup files. Git history keeps that.
- Keep it short: one fact per line, tables over prose, link to another doc instead of repeating it.
- No rationale that does not help operate the system (e.g. why a host has its name).
