# AGENTS.md

GitOps infrastructure for a multi-node k3s cluster (domain: `bapttf.com`), managed by FluxCD (`v2.9.5`). No CI pipeline, no task runner -- pushing to `main` is the deploy mechanism.

Cluster nodes communicate over Tailscale (WireGuard). Flannel VXLAN is used for the pod overlay network, encapsulated inside the Tailscale tunnel.

## Repo layout

- `clusters/k3s/` -- Flux entrypoint: `flux-system/` (controllers + `GitRepository` + root `Kustomization`), `infrastructure.yaml`, `apps.yaml`, `image-automation.yaml`
- `infrastructure/sources/` -- `HelmRepository` CRs (all in `flux-system`)
- `infrastructure/controllers/` -- platform operators and Helm charts as `HelmRelease` CRs (Traefik, cert-manager, CNPG, Infisical, monitoring, Tailscale, tofu-controller, k8up, kured, VPA, sealed-secrets, csi-driver-smb, system-upgrade)
- `infrastructure/tofu/` -- reusable OpenTofu modules reconciled by `tofu-controller` (`storagebox-subaccount/` for Hetzner Storage Box sub-accounts)
- `infrastructure/configs/` -- cluster configs and CRs that depend on operators (`ClusterIssuer`, CNPG `Cluster`/`Database`/`ObjectStore`, monitoring rules/monitors/longterm, CoreDNS partial SSA, Authelia, LLDAP, k8up schedules, `storagebox` `Terraform` CRs, optional `flux-webhook`)
- `infrastructure/image-automation/` -- Flux `ImageRepository`, `ImagePolicy`, and `ImageUpdateAutomation` CRs for first-party apps and `some-roast`
- `apps/` -- application workloads as Kustomize dirs (`apps/<name>/`) plus per-app Flux `Kustomization` CRs in `apps/k3s/`
- `disable-apps/` -- parking lot for disabled apps. Move a Flux `Kustomization` CR out of `apps/k3s/` (and remove it from `apps/k3s/kustomization.yaml`) to disable it. PVCs carry `kustomize.toolkit.fluxcd.io/prune: disabled` so pruning never deletes volumes
- `scripts/` -- one-shot migration scripts (Docker Compose -> k3s, ArgoCD -> FluxCD). Not part of ongoing workflow

## How apps are wired

`clusters/k3s/flux-system/gotk-sync.yaml` reconciles `./clusters/k3s`, which sequences:
1. `infra-sources` (`./infrastructure/sources`)
2. `infra-controllers` (`./infrastructure/controllers`, `dependsOn: infra-sources`)
3. `infra-configs` (`./infrastructure/configs`, `dependsOn: infra-controllers`)
4. `apps` (`./apps/k3s`, `dependsOn: infra-configs`) -> one Flux `Kustomization` per active workload (`./apps/<name>`)
5. `k8up-schedules` (`./infrastructure/configs/k8up`, `dependsOn: [infra-configs, apps]`) and `image-automation` (`./infrastructure/image-automation`, `dependsOn: infra-configs`)

All `Kustomization`s reconcile with `prune: true` and Server-Side Apply. Each app creates its own namespace via `namespace.yaml` (annotated `kustomize.toolkit.fluxcd.io/prune: disabled`).

## Secrets: two-tier model

1. **SealedSecrets** -- only used for the Infisical bootstrap credential (`infrastructure/configs/infisical/00-infisical-auth-secret.yaml`). Sealed with `pub-cert.pem` at repo root
2. **InfisicalSecret CRs** -- all other secrets. Each service has an `infisical-secret.yaml` referencing project `infrastructure`, environment `prod`, and a path like `/agents/openclaw`

To create or rotate the sealed bootstrap secret:
```bash
kubectl create secret generic infisical-universal-auth \
  --namespace infisical \
  --from-literal=clientId="$CLIENT_ID" \
  --from-literal=clientSecret="$CLIENT_SECRET" \
  --dry-run=client -o yaml | kubeseal --format yaml --cert pub-cert.pem \
  > infrastructure/configs/infisical/00-infisical-auth-secret.yaml
```

## Adding a new service

1. Create manifests in `apps/<name>/` (or `infrastructure/controllers/` + `infrastructure/configs/` for platform services), including `namespace.yaml` with `kustomize.toolkit.fluxcd.io/prune: disabled` and Pod Security labels (`enforce: baseline`, `warn: restricted`, `audit: restricted`). Give every pod `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false` and `automountServiceAccountToken: false`, plus `runAsNonRoot` and `drop: [ALL]` when the image runs as non-root (README "Pod security")
2. Annotate any `PersistentVolumeClaim` or `PersistentVolume` with `kustomize.toolkit.fluxcd.io/prune: disabled`
3. Add a Flux `Kustomization` CR in `apps/k3s/<name>.yaml` and register it in `apps/k3s/kustomization.yaml`
4. If the service needs secrets, add an `infisical-secret.yaml` using `universalAuth` pointed at `infisical-universal-auth` in the `infisical` namespace
5. If publicly exposed, add a Traefik `IngressRoute` on `websecure` with `tls: {}`. TLS is the cluster default wildcard (`infrastructure/configs/traefik/certificate.yaml`); do not add a per-app Certificate. The hostname must be proxied by Cloudflare: the default TLSOption only accepts Cloudflare's origin pull certificate. A DNS-only hostname (only `immich` and `drive` today) uses `tls.options: {name: direct, namespace: traefik}` (README "Cloudflare in front of the origin")

## Commit conventions

This repo uses **Conventional Commits**: `type(scope): description`

- **type**: `feat` (new feature), `fix` (bug fix), `docs` (documentation), `build` (automated image bumps), `chore` (maintenance/cleanup), `refactor`
- **scope**: the service or component name (e.g., `monitoring`, `traefik`, `tripkit`, `flux`). Omit scope for cross-cutting changes
- **description**: lowercase, imperative mood, concise

Examples:
```
feat(monitoring): replace victoria-metrics with kube-prometheus-stack
fix(authelia): use Cloudflare NTP server instead of disabling check
docs: document all node prerequisites
build: automatic image update
```

## Key conventions

- System Helm charts run as native Flux `HelmRelease` (`helm.toolkit.fluxcd.io/v2`) objects in `infrastructure/controllers/` with `HelmRepository` sources in `infrastructure/sources/`. Charts with standalone `values.yaml` files use `configMapGenerator` + `kustomizeconfig.yaml` (`valuesFrom`)
- Namespace per service, except `apps/agents` (shared `openclaw`) and standalone MCP servers in `apps/mcps` (shared `mcps`)
- TLS: one wildcard cert (`bapttf.com` + `*.bapttf.com`) as Traefik's default TLSStore, issued via DNS-01/Cloudflare. Public IngressRoutes use `tls: {}` (no secretName), which requires Cloudflare Authenticated Origin Pulls. Private ingress: Tailscale `Ingress` with `ingressClassName: tailscale`
- Tailscale egress `ExternalName` Services (`externalName: placeholder`) carry `kustomize.toolkit.fluxcd.io/ssa: IfNotPresent` so Flux does not overwrite the operator's rewritten `externalName`
- Flux Image Automation (`infrastructure/image-automation/`) auto-commits image bumps to `main` for first-party images (`ghcr.io/bapttf/*`, `ghcr.io/rjullien/*`) and `ghcr.io/lmandrelli/some-roast-bot` via `# {"$imagepolicy": "flux-system:<policy>"}` markers. Renovate opens PRs for third-party images, Helm charts, Flux controllers, and other dependencies (`renovate.json`)
- Tailnet access (who reaches which tag and port) is documented only in the private repo `BaptTF/infra-private` (`tailscale/README.md`, `tailscale/access-map.md`). Link there; never restate grants in this public repo
- Resource requests must be right-sized to actual usage -- the scheduler relies on them for multi-node placement. `system-reserved` and `kube-reserved` are configured on all nodes so allocatable reflects real available memory

## Gotchas

- `clusters/k3s/flux-system/gotk-components.yaml` is generated by `flux install --export --components-extra=image-reflector-controller,image-automation-controller`. Do not hand-edit it; put customizations as Kustomize patches in `clusters/k3s/flux-system/kustomization.yaml`
- `pub-cert.pem` is the SealedSecrets public cert. Committed intentionally -- it is not a secret
- `apps/agents/` is a Kustomize aggregator. Hermes (leo, lea, lya) lives under `hermes/`, next to bifrost and the other agents. ClusterRoles and the grokbot service account live under `rbac/`
- Add standalone MCP servers under `apps/mcps/<name>/` and register them in `apps/mcps/kustomization.yaml`, not individually in `apps/k3s/`. The shared policy allows Bifrost on TCP 8080 and DNS egress; scope extra egress to the server's `app` label. Check `kustomize build apps/mcps`, `kustomize build apps/agents` and `kustomize build apps/k3s` together (README "MCP gateway").
- Native MCP endpoints stay in their application's namespace. Bifrost MCP client names use underscores, not hyphens. Each static upstream identity needs a separate client and explicit tool grants on the intended VKs. Hermes discovers tools via `/mcp`, not inference auto-injection.
- Monitoring stack (kube-prometheus-stack: Prometheus, node-exporter, kube-state-metrics with Flux `customResourceState`; no Grafana, agents use the Prometheus and Loki APIs) runs in namespace `monitoring` -- all non-DaemonSet components are scheduled on the worker node by the scheduler (resource-based). A second Prometheus `longterm` keeps one year of application metrics federated from the main one (`infrastructure/configs/monitoring/prometheus-longterm.yaml`): a new app whose metrics matter over months must be added to its `match[]`
- CNPG backups use the Barman Cloud plugin (`ObjectStore` `cnpg-r2`, `method: plugin`); the in-tree `barmanObjectStore` is not supported by the operator anymore. Keep the R2 bucket under 10 GB: weekly full backups, 14-day retention
- Bifrost virtual keys: one per client (Hermes lea/leo/lya, vulcain, Tailscale users), values in Infisical `/agents/bifrost/virtual-keys`; only `hermes-lea` reaches `bedrock`. A new Bifrost client needs its own VK (README "Virtual keys")
- OpenCode Go session: default `x-opencode-session` lives on Bifrost `extra_headers`; Hermes overrides with `x-bf-eh-x-opencode-session` (Leo: per conversation via `providers.bifrost.session_affinity_header`; Lea/Lya: static ID). Rotate a stuck static ID via git (see README "OpenCode Go session headers"). Do not put a reverse proxy in front of Bifrost for this.

## Manual operations policy

Any manual setup performed directly on a node (SSH, package installs, kernel config, DNS changes, etc.) **must** be documented in the README for reproducibility. This does not apply to GitOps commits or kubectl cluster operations -- those are self-documenting via Git history and manifests.

## Writing documentation

- Describe the current state: what is configured, where, and what to know to operate it. Not a log: no dated narrative ("renamed on…", "was…"), no list of steps already done, no backup files. Git history keeps that.
- Keep it short: one fact per line, tables over prose, link to another doc instead of repeating it.
- No rationale that does not help operate the system (e.g. why a host has its name).
