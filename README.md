# VPS Infrastructure Setup

GitOps infrastructure on k3s with FluxCD.

## Manual Security Patch for Copy fail

```bash
echo "install algif_aead /bin/false" > /etc/modprobe.d/disable-algif.conf
rmmod algif_aead
```

## Prerequisites

- Fresh VPS with Ubuntu/Debian
- Domain pointing to your VPS
- Cloudflare account for DNS
- Tailscale account (for VPN access)

The following must be applied on **every** node (server and workers).

### SSH

Node access is Tailscale SSH (`tailscale set --ssh`). `sshd` stays disabled. If Tailscale is down, use the provider console.

```bash
systemctl disable --now ssh
```

### Public interface filter

Flannel's VXLAN socket listens on `0.0.0.0:8472` (the kernel cannot bind it to one interface), and kube-proxy opens Traefik's NodePorts on every address. A dedicated nftables table drops VXLAN that does not come through `tailscale0`, and new connections to the NodePort range (30000-32767) on `eth0`. It also keeps the source port of the Tailscale egress proxies ([Tailscale egress proxies](#tailscale-egress-proxies)). Everything else is untouched: 80/443 (svclb), Tailscale (UDP 41641) and the k3s rules.

The chain runs at priority -160, after conntrack and before the DNAT of kube-proxy and svclb, so a NodePort is dropped before it is rewritten. `/etc/nftables.conf` and `nftables.service` stay unused: that file starts with `flush ruleset`, which would also wipe the k3s and Tailscale rules. Replace `eth0` if the public interface has another name.

```bash
cat <<'EOF' > /etc/nftables-edge.nft
#!/usr/sbin/nft -f
# Public-interface filter for k3s nodes. Only this table is replaced:
# /etc/nftables.conf flushes the whole ruleset, k3s and Tailscale rules included.
table inet edge
delete table inet edge

table inet edge {
	chain prerouting {
		# After conntrack (-200), before the kube-proxy and svclb DNAT (-100).
		type filter hook prerouting priority -160; policy accept;

		# Flannel VXLAN only arrives through the Tailscale tunnel.
		udp dport 8472 iifname != "tailscale0" counter drop

		# NodePorts are not published on the Internet. Traefik is served on 80/443 by svclb.
		iifname "eth0" ct state new tcp dport 30000-32767 counter drop
		iifname "eth0" ct state new udp dport 30000-32767 counter drop

		# Tailscale egress proxies. A peer packet that arrives before the proxy's own would
		# take the port in conntrack, and the proxy would leave from another one.
		iifname "eth0" ct state new udp dport 20000-29999 counter drop
	}

	chain postrouting {
		# Before the flannel masquerade (100, --random-fully).
		type nat hook postrouting priority 90; policy accept;

		# Tailscale egress proxies keep their source port, so peers can connect directly.
		ip saddr 10.42.0.0/16 oifname "eth0" udp sport 20000-29999 counter masquerade
	}
}
EOF

cat <<'EOF' > /etc/systemd/system/nftables-edge.service
[Unit]
Description=Public-interface filter for k3s nodes
Wants=network-pre.target
Before=network-pre.target shutdown.target k3s.service k3s-agent.service
Conflicts=shutdown.target
DefaultDependencies=no

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/nftables-edge.nft
ExecStop=/usr/sbin/nft delete table inet edge

[Install]
WantedBy=sysinit.target
EOF

nft -c -f /etc/nftables-edge.nft
systemctl daemon-reload
systemctl enable --now nftables-edge.service
```

Check: `nft list table inet edge` shows the drop counters. From outside, the NodePorts are `filtered`, and a UDP packet to 8472 raises the first counter:

```bash
nmap -Pn -p 80,443,30685,32305 <public-ip>
printf x | nc -u -w1 <public-ip> 8472
```

Rollback: `systemctl disable --now nftables-edge.service` (deletes the table).

### Unattended upgrades

Debian and Debian Security packages are installed once a day. The node does not reboot by itself. Tailscale and other third-party archives are left alone.

```bash
apt-get install -y unattended-upgrades
cat <<'EOF' | tee /etc/apt/apt.conf.d/20auto-upgrades
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
```

`apt-daily-upgrade.timer` runs around 06:00 UTC, plus up to 60 minutes. On a node that already has a backlog, run the first pass by hand:

```bash
unattended-upgrade -v
```

When `/var/run/reboot-required` exists, kured reboots the node (see below).

### Reboots and k3s upgrades

Debian package installs stay on the node (`unattended-upgrades`). What happens afterwards is in the cluster.

kured watches `/var/run/reboot-required`. Between 08:30 and 10:30 Europe/Paris it drains one node, then reboots it. The single-instance Postgres budgets block that drain, so after three minutes the reboot proceeds anyway. The database stops with the node and comes back with it.

The system-upgrade plans follow `https://update.k3s.io/v1-release/channels/v1.36`. They do not follow the `stable` channel, which is the next minor. Between 11:00 and 13:00 Europe/Paris the server plan upgrades the control plane, then the agent plan upgrades the worker. A plan cordons the node and restarts k3s. It does not reboot the machine.

kured labels a node `kured=rebooting` while it reboots, and the plans skip that node. Deleting a plan stops further k3s upgrades.

kured tolerates `dedicated=spare:NoSchedule`, so spare workers (`tag:server`) are rebooted after `unattended-upgrades`. The system-upgrade `agent-plan` does not tolerate that taint; k3s upgrades on spare workers are manual.

### Restart k3s with Tailscale

k3s runs entirely on `tailscale0`: `node-ip`, `flannel-iface`, and on the server `bind-address`. When tailscaled restarts (Tailscale auto-update, `systemctl restart tailscaled`, crash), `tailscale0` is deleted and recreated, and the kernel deletes `flannel.1` with it. Since k3s v1.36.6, flannel recreates `flannel.1` in place but does not restore the route, FDB and ARP entries for the other nodes (`reCreateVxlan`, still the case on flannel `master`). k3s stays `active`, and pods lose the other node and the cluster DNS.

A drop-in orders k3s after tailscaled and ties it to it with `PartOf=`: when tailscaled is stopped or restarted, systemd stops k3s first and starts it again once tailscaled is up. On startup, flannel rebuilds every route. Pods keep running (`KillMode=process`). On the server, the API is unavailable for about 15 seconds. Tailscale auto-update stays enabled.

```bash
UNIT=k3s          # k3s-agent on workers
mkdir -p /etc/systemd/system/$UNIT.service.d
cat <<'EOF' > /etc/systemd/system/$UNIT.service.d/10-tailscale.conf
# k3s runs on tailscale0 (node-ip, flannel-iface). When tailscaled restarts,
# tailscale0 and flannel.1 are recreated and flannel loses its peer routes:
# restart k3s with it. See README "Restart k3s with Tailscale".
[Unit]
After=tailscaled.service
PartOf=tailscaled.service
EOF
systemctl daemon-reload
```

Check: `systemctl show tailscaled -p ConsistsOf` lists the k3s unit. To test it, restart tailscaled from a timer, because the SSH session itself goes through Tailscale. After about 15 seconds, the route to the other node's pod CIDR is back:

```bash
systemd-run --on-active=3 systemctl restart tailscaled
# reconnect, then:
journalctl -u $UNIT -u tailscaled --since -2min | grep -E 'Stopping|Started'
ip route | grep 'dev flannel.1'
bridge fdb show dev flannel.1
```

If cross-node pod traffic breaks without a tailscaled restart, the same symptom (no `dev flannel.1` route) is fixed by `systemctl restart k3s` (or `k3s-agent`) on the affected node.

### NTP (required on every node)

Every k3s node **must** have NTP enabled and running. Without NTP, the system clock drifts over time and breaks services that validate clock accuracy (e.g., Authelia checks clock sync on startup and refuses to start if the drift exceeds 3 seconds).

```bash
# Verify
timedatectl status
# Should show: System clock synchronized: yes / NTP service: active

# If NTP is not active (Debian/Ubuntu):
apt-get install -y systemd-timesyncd
systemctl enable --now systemd-timesyncd

# If the clock has already drifted, force a step correction:
apt-get install -y ntpsec-ntpdate
ntpdate -b time.cloudflare.com
```

### inotify limits (required on every node)

```bash
# Apply immediately (no reboot needed)
sudo sysctl fs.inotify.max_user_instances=1024
sudo sysctl fs.inotify.max_user_watches=524288

# Persist across reboots
cat <<EOF | sudo tee /etc/sysctl.d/99-inotify.conf
fs.inotify.max_user_instances=1024
fs.inotify.max_user_watches=524288
EOF
sudo sysctl -p /etc/sysctl.d/99-inotify.conf
```

### CIFS utilities (required on nodes mounting SMB storage)

Immich stores cold originals on a Hetzner Storage Box mounted over SMB via `csi-driver-smb`. Every node that can run Immich, FileBrowser, archive-index, Vaultwarden, Vikunja or GOWA must have the CIFS mount helper installed. All Storage Box PVs mount with `seal` (SMB 3 encryption): from `contabo` the traffic crosses the Internet.

```bash
apt-get update
apt-get install -y cifs-utils
command -v mount.cifs
```
---

## Setup Guide

### Step 1: Install k3s server (without Traefik)

```bash
# 1. Get the Tailscale IP
TS_IP=$(tailscale ip -4)

# 2. Create the config directory and write the k3s server config
#    (config must exist before install so k3s picks it up at first boot)
sudo mkdir -p /etc/rancher/k3s
cat <<EOF | sudo tee /etc/rancher/k3s/config.yaml > /dev/null
node-name: "$(hostname)"
disable:
  - traefik
bind-address: "$TS_IP"
node-ip: "$TS_IP"
advertise-address: "$TS_IP"
tls-san:
  - "$TS_IP"
  - "$(hostname)"
flannel-iface: "tailscale0"
kubelet-arg:
  - "system-reserved=memory=800Mi"
  - "kube-reserved=memory=256Mi"
egress-selector-mode: disabled
EOF

# 3. Install k3s (picks up config.yaml automatically at first boot)
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=v1.36 sh
```

> **Note on egress-selector-mode:** the workers bind their kubelet to the Tailscale address (`address=` in the agent config below). With the default mode (`agent`), the API server reaches kubelets through the k3s agent tunnel, which dials `127.0.0.1:10250` on the worker and gets refused: `kubectl logs`, `kubectl exec` and `kubectl port-forward` then fail with `EOF` for every pod on that worker. `disabled` makes the API server dial each kubelet directly on its node IP over Tailscale (allowed by the tailnet policy, see [Tailscale VPN Setup](#tailscale-vpn-setup)). On an existing server, add the line to `/etc/rancher/k3s/config.yaml` and run `systemctl restart k3s`.

> **Note on system-reserved:** By default k3s sets allocatable = capacity, so the scheduler thinks ALL RAM is available for pods. The `system-reserved` and `kube-reserved` kubelet args reserve memory for the k3s server process (~1.6Gi) and OS, giving the scheduler a realistic view. Adjust values based on observed `k3s server` RSS (`ps aux --sort=-rss | grep k3s`).

### Step 2: Configure kubectl access

```bash
# Copy kubeconfig to your home directory
mkdir -p ~/.kube
cp /etc/rancher/k3s/k3s.yaml ~/.kube/config
chown $USER:$USER ~/.kube/config
# Point to the control-plane node (zeus, Hetzner)
kubectl config set-cluster default --server=https://zeus:6443 --tls-server-name=zeus
```

### Step 3: Deploy FluxCD

```bash
kubectl apply --server-side --force-conflicts -f https://raw.githubusercontent.com/BaptTF/vps-infra/refs/heads/main/clusters/k3s/flux-system/gotk-components.yaml
kubectl -n flux-system wait --for=condition=Available deployment \
  source-controller kustomize-controller helm-controller notification-controller \
  image-reflector-controller image-automation-controller --timeout=180s
```

### Step 4: Deploy the GitOps sync

```bash
kubectl apply --server-side --force-conflicts -f https://raw.githubusercontent.com/BaptTF/vps-infra/refs/heads/main/clusters/k3s/flux-system/gotk-sync.yaml

# Check reconciliation status
kubectl get kustomizations,helmreleases -A
```

### Step 5: Install kubeseal (for SealedSecrets)

```bash
# Linux
# Download from https://github.com/bitnami-labs/sealed-secrets/releases
# macOS
# brew install kubeseal
```

### Step 6: Generate SealedSecret for Infisical Machine Identity

For the InfisicalSecret CR to authenticate with Infisical, you need to create a machine identity and seal its credentials.

1. Create a machine identity in Infisical UI:
   - Go to your project → Machine Identities → Create new
   - Copy the clientId and clientSecret

2. Generate the SealedSecret (replace with your values)

```bash
CLIENT_ID="your-machine-identity-client-id" &&\
CLIENT_SECRET="your-machine-identity-client-secret" &&\
kubectl create secret generic infisical-universal-auth \
  --namespace infisical \
  --from-literal=clientId="$CLIENT_ID" \
  --from-literal=clientSecret="$CLIENT_SECRET" \
  --dry-run=client -o yaml | kubeseal --format yaml --cert pub-cert.pem > infrastructure/configs/infisical/00-infisical-auth-secret.yaml && git add infrastructure/configs/infisical/00-infisical-auth-secret.yaml && \
  git commit -m "chore: create infisical univ auth"
```

---

## Adding a Worker Node

Worker nodes run k3s in agent mode and join the existing cluster over Tailscale. The inter-node traffic (Flannel VXLAN) is encapsulated inside the Tailscale WireGuard tunnel.

### Prerequisites

- Debian/Ubuntu VM with Tailscale installed and connected to the same tailnet
- SSH access as root through Tailscale SSH
- The k3s server node-token (on the master at `/var/lib/rancher/k3s/server/node-token`)
- Swap disabled (kubelet fails with swap on): `swapoff -a`, then comment the swap entry in `/etc/fstab`
- NTP active and inotify limits raised (see "NTP" and "inotify limits" above)

### Step 1: Create the agent config

```bash
# On the worker node
MASTER_TS_IP="<tailscale IP of the master node>"
WORKER_TS_IP=$(tailscale ip -4)
K3S_TOKEN="<contents of /var/lib/rancher/k3s/server/node-token on master>"

sudo mkdir -p /etc/rancher/k3s /var/lib/rancher/k3s/agent

# Write token to a file (not in config.yaml, to avoid leaking it)
echo "$K3S_TOKEN" | sudo tee /var/lib/rancher/k3s/agent/token > /dev/null
sudo chmod 600 /var/lib/rancher/k3s/agent/token

# Write agent config
cat <<EOF | sudo tee /etc/rancher/k3s/config.yaml > /dev/null
server: "https://${MASTER_TS_IP}:6443"
token-file: "/var/lib/rancher/k3s/agent/token"
node-name: "$(hostname)"
node-ip: "${WORKER_TS_IP}"
flannel-iface: "tailscale0"
kubelet-arg:
  - "address=${WORKER_TS_IP}"
  - "system-reserved=memory=512Mi"
  - "kube-reserved=memory=256Mi"
EOF
```

The `address` argument makes the kubelet listen on the node's Tailscale address, port 10250. On a worker that is already in the cluster, add that line to `/etc/rancher/k3s/config.yaml` and restart the k3s agent.

> **Note:** Worker agent uses lower system-reserved (512Mi vs 1800Mi for server) because the k3s agent binary is much lighter than the server.

### Step 2: Install k3s agent

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=v1.36 sh -s - agent
```

K3s reads `/etc/rancher/k3s/config.yaml` automatically. The agent will connect to the master over Tailscale and join the cluster.

> Pin `INSTALL_K3S_CHANNEL` to the same minor as the system-upgrade channel (`v1.36`). `stable` currently installs v1.37, which a v1.36 server rejects.

### Step 3: Label the node

From any machine with kubectl access:

```bash
# Label for scheduling purposes
kubectl label nodes <worker-node-name> node-role=worker

# Verify
kubectl get nodes -o wide
```

### Personal server worker (`tag:server`, tainted)

Personal/home servers join as spare workers. They keep `tag:server` (not `tag:k3s`), whose tailnet access is limited to k3s (see [Tailscale VPN Setup](#tailscale-vpn-setup)). The worker is tainted so nothing schedules on it by default.

Prerequisites: the generic worker prerequisites above, plus:

- Tailscale tag `tag:server` on the machine.
- `unattended-upgrades` installed and configured (see "Unattended upgrades" above); kured reboots the node when needed.
- The worker must not receive application workloads: use `dedicated=spare:NoSchedule`.

#### 1. Disable swap

```bash
swapoff -a
cp -a /etc/fstab /etc/fstab.bak.$(date +%F)
sed -i 's|^UUID=<swap-uuid>[[:space:]]|#&|' /etc/fstab
swapon --show   # must be empty
```

Use the swap UUID from `swapon --show` or `/etc/fstab`.

#### 2. inotify limits

```bash
cat <<'EOF' > /etc/sysctl.d/99-inotify.conf
fs.inotify.max_user_instances=1024
fs.inotify.max_user_watches=524288
EOF
sysctl --system
```

#### 3. Agent config

The token must be copied from the admin machine: `tag:server` has no SSH to the master. The worker only needs the token file.

```bash
# From the admin machine
ssh root@<master> 'cat /var/lib/rancher/k3s/server/node-token' \
  | ssh root@<worker> 'umask 077; install -d -m 700 /var/lib/rancher/k3s/agent; cat > /var/lib/rancher/k3s/agent/token'
```

On the worker:

```bash
MASTER_TS_IP="<tailscale IP of the master>"
WORKER_TS_IP=$(tailscale ip -4)
NODE_NAME=$(hostname)

install -d -m 755 /etc/rancher/k3s
cat <<EOF > /etc/rancher/k3s/config.yaml
server: "https://${MASTER_TS_IP}:6443"
token-file: "/var/lib/rancher/k3s/agent/token"
node-name: "${NODE_NAME}"
node-ip: "${WORKER_TS_IP}"
flannel-iface: "tailscale0"
node-label:
  - "node-role=spare"
  - "dedicated=spare"
node-taint:
  - "dedicated=spare:NoSchedule"
kubelet-arg:
  - "address=${WORKER_TS_IP}"
  - "system-reserved=memory=512Mi"
  - "kube-reserved=memory=256Mi"
EOF
```

> Do not set `node-role.kubernetes.io/*` labels through `--node-labels`: kubelet refuses reserved labels. Use `node-role=spare`; the standard `node-role.kubernetes.io/*` label is managed by the API server.

#### 4. Install the agent

```bash
curl -sfL https://get.k3s.io | INSTALL_K3S_CHANNEL=v1.36 sh -s - agent
```

#### 5. Restart k3s with Tailscale

Apply the drop-in from "Restart k3s with Tailscale" with `UNIT=k3s-agent`, then:

```bash
systemctl daemon-reload
systemctl restart k3s-agent
```

#### 6. Verify

```bash
kubectl get nodes -o wide
kubectl get node <node-name> -o jsonpath='{.spec.taints}'
kubectl describe node <node-name> | grep -A4 Taints
kubectl get pods -A -o wide --field-selector spec.nodeName=<node-name>
```

Expected: `Ready`, taint `dedicated=spare:NoSchedule`, and only the system DaemonSets that tolerate the taint: node-exporter, kured, and csi-smb-node. A pod without the toleration must stay `Pending`; a pod with `dedicated=spare:NoSchedule` must run.

`csi-smb-node` tolerates all taints and runs on the spare. If a workload mounting SMB storage is later scheduled here, install `cifs-utils` (see "CIFS utilities").

#### 7. Rollback

```bash
/usr/local/bin/k3s-agent-uninstall.sh
# From kubectl
kubectl delete node <node-name>
rm -rf /etc/rancher/k3s /var/lib/rancher/k3s
rm -f /etc/systemd/system/k3s-agent.service.d/10-tailscale.conf
systemctl daemon-reload
# Swap: restore /etc/fstab.bak.* and run swapon -a
```

### Removing a worker node

```bash
# On the worker
sudo /usr/local/bin/k3s-agent-uninstall.sh

# From kubectl
kubectl delete node <worker-node-name>
```

---

## Scheduling Strategy

The cluster uses the default Kubernetes scheduler with correctly-sized resource requests to achieve automatic load balancing:

- **Resource requests must match real usage.** The scheduler uses requests (not limits) to decide pod placement. Over-provisioned requests waste allocatable capacity; under-provisioned requests cause the scheduler to overcommit nodes. Use `kubectl top pods -A` to compare actual usage vs requests.
- **system-reserved is configured** on all nodes so that allocatable reflects real available memory (excludes k3s binary, OS, kernel buffers).
- **Services with PVCs are naturally pinned** to the node where the PV was provisioned by `local-path-provisioner`. They won't migrate automatically.
- **Stateless workloads float freely** between nodes based on available resources.
- **If a worker node goes down**, stateless pods will reschedule on the master only if the master has enough allocatable headroom (based on requests). If not, they stay in `Pending` until the worker recovers.

### Current node layout (for reference)

| Host | k3s node name | Role | vCPU | RAM | Allocatable | OS | Typical workloads |
|------|---------------|------|------|-----|-------------|-----|-------------------|
| `zeus` (Hetzner VPS) | `debian-16gb-hel1-2` | control-plane | 8 | 15Gi | ~12Gi | Debian 13 | FluxCD, CNPG, Traefik, cert-manager, agents, critical stateful services |
| `atlas` (Contabo VPS) | `vmi2735515.contaboserver.net` | worker | 6 | 12Gi | ~11Gi | Debian 13 | Prometheus, Loki, overflow workloads |

### Node names

The host name (OS and Tailscale) and the k3s node name are separate. Every node pins `node-name:` in `/etc/rancher/k3s/config.yaml`: without it k3s takes the hostname, and a new hostname registers a new node. Local-path PVs (immutable `nodeAffinity`) and the `kubernetes.io/hostname` nodeSelectors use the node name.

To rename a host: pin the current `node-name:`, add the new name to `tls-san` on the server, `hostnamectl set-hostname`, fix `/etc/hosts`, `tailscale set --hostname`, then restart k3s. On Hetzner, `/etc/cloud/cloud.cfg.d/99-hostname.cfg` (`preserve_hostname: true`, `manage_etc_hosts: false`) keeps cloud-init from restoring the server name at boot.

### Upgrading a node to a new Debian release

Take a provider snapshot first. The node keeps its k3s, Tailscale and firewall setup; only apt changes.

1. Silence Alertmanager except `Watchdog` (`amtool silence add 'alertname!=Watchdog' --duration=90m`), then `kubectl drain <node> --ignore-daemonsets --delete-emptydir-data`. Pods on the node's local-path volumes stay Pending until it is back (on atlas: Prometheus, Loki, vulcain, openbot). kured only reboots between 08:30 and 10:30.
2. Run apt from a transient unit, `systemd-run --unit=upgrade sh -c '... > /root/upgrade.log 2>&1'`: the tailscaled upgrade cuts the Tailscale SSH session. Use `DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none` and `-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold` to keep local config (`/etc/default/grub` holds `net.ifnames=0`, which names the interface `eth0`). First `full-upgrade` on the current release, then `sed -i s/bookworm/trixie/g` on `/etc/apt/sources.list` and `/etc/apt/sources.list.d/tailscale.list`, `upgrade --without-new-pkgs`, `full-upgrade`, `autoremove --purge`, `dpkg --audit`.
3. Before rebooting, check `find /etc -name '*.ucf-dist' -o -name '*.dpkg-dist'` and `systemctl --failed`, then reboot.
4. After the reboot:
   - **sshd:** the openssh upgrade enables `ssh.service` again. Run `systemctl disable --now ssh`.
   - **sysctl:** Debian 13 no longer reads `/etc/sysctl.conf` and renames a modified one to `.dpkg-bak`. Move its settings to `/etc/sysctl.d/`. On atlas, the Contabo image settings (`net.ipv6.conf.all.disable_ipv6 = 1`, `kernel.panic = 10`) are in `/etc/sysctl.d/99-contabo.conf`.
   - **Checks:** `nftables-edge`, `k3s-agent`, `tailscaled`, `timedatectl`, and from another host the NodePorts and udp 8472 filtered. Then `kubectl uncordon` and expire the silence.

---

## Services

| Service | URL | Access |
|---------|-----|--------|
| Prometheus (1 year, application metrics) | https://prometheus-longterm (Tailscale) | Tailscale VPN |
| Prometheus | https://prometheus (Tailscale) | Tailscale VPN |
| Alertmanager | https://alertmanager (Tailscale) | Tailscale VPN |
| Vaultwarden | https://vault.bapttf.com | Public |
| JujuDB | https://jujudb.bapttf.com | Public |
| Vulcain | https://vulcain.bapttf.com | Public (Authelia OIDC, group:family or group:vulcain) |
| Artifacts | https://artifacts.bapttf.com | Public (UUID) / Authelia OIDC (`group:family`) |
| Vulcain (legacy, pinned `sha-f66dc3b`) | https://vulcain-legacy.bapttf.com | Public (Authelia ForwardAuth, group:family) |
| Bifrost (LLM gateway) | https://bifrost (Tailscale) | Tailscale VPN |
| Infrastructure dashboards | https://dashboard.bapttf.com / https://dashboard (Tailscale) | Authelia (group:family) / Tailscale tag:monitoring |
| Documentation portal | https://docs.bapttf.com / https://docs (Tailscale) | Authelia (group:family) / Tailscale tag:docs |
| Camille | https://camille.bapttf.com | Public (Authelia, group:family) |
| Alex | https://alex.bapttf.com / https://alex (Tailscale) | Authelia (group:family) / Tailscale tag:alex-site |
| Maison Roquefort | https://maison.bapttf.com | Public (Authelia, group:family) |
| Scans | https://scans.bapttf.com | Public (Authelia, group:family) |
| Home | https://home.bapttf.com | Public (Authelia, group:family) |
| Hardware | https://hardware.bapttf.com | Public |
| Home Assistant (Roquefort) | https://ha.bapttf.com | Public (Home Assistant login) |
| Home Assistant (Eyguians) | https://eyguians.bapttf.com | Public (Home Assistant login) |

---

## Cloudflare in front of the origin

Public hostnames are proxied by Cloudflare. The origin (Traefik on 80/443 of both nodes) only answers a proxied hostname when the client presents the Cloudflare [Authenticated Origin Pulls](https://developers.cloudflare.com/ssl/origin-configuration/authenticated-origin-pull/set-up/global/) certificate, so the node IPs cannot be used to skip Cloudflare.

- The `default` TLSOption (`infrastructure/controllers/traefik/values.yaml`) requires a client certificate signed by the CA in `infrastructure/configs/traefik/cloudflare-origin-pull-ca.yaml` (public, expires 2029-11-01). Every IngressRoute with `tls: {}` gets it.
- `immich.bapttf.com` and `drive.bapttf.com` are DNS-only (grey cloud, A records on both node IPs): the Cloudflare free plan rejects their large uploads. Their IngressRoutes select the `direct` TLSOption, without client certificate.
- Traefik answers `421 Misdirected Request` when the SNI is `immich` or `drive` and the `Host` header is another hostname, so the direct hostnames cannot front for the others.

Cloudflare settings (SSL/TLS, zone `bapttf.com`): encryption mode **Full (strict)**, Origin Server, Authenticated Origin Pulls, **Global: On**. Turn it on before the `default` TLSOption reaches the cluster, or every proxied hostname fails the handshake (Cloudflare error 525/526). Turning it on first is harmless: an origin that does not ask for a client certificate ignores it.

A new DNS-only hostname needs the `direct` option in its IngressRoute:

```yaml
  tls:
    options:
      name: direct
      namespace: traefik
```

Check from outside Cloudflare (expect a handshake failure, then `421`, then `200`):

```bash
curl -sS -o /dev/null -w '%{http_code}\n' --resolve vault.bapttf.com:443:65.21.186.192 https://vault.bapttf.com/
curl -sS -o /dev/null -w '%{http_code}\n' --resolve immich.bapttf.com:443:65.21.186.192 -H 'Host: vault.bapttf.com' https://immich.bapttf.com/
curl -sS -o /dev/null -w '%{http_code}\n' https://vault.bapttf.com/alive
```

Rollback: remove the `clientAuth` block from the `default` TLSOption, then turn Authenticated Origin Pulls off.

---

## Pod security

Application namespaces (`ai-usage-exporter`, `alex-site`, `artifacts`, `authelia`, `bapttf-front`, `billing-exporter`, `camille`, `dashboard-infra`, `documentation`, `gowa`, `hardware`, `home`, `immich`, `lldap`, `maison-roquefort`, `mcps`, `openbot`, `openclaw`, `scans`, `some-roast`, `tripkit`, `vaultwarden`, `vikunja`, `vulcain`, `vulcain-legacy`) carry Pod Security Admission labels in their `namespace.yaml`: `enforce: baseline`, `warn: restricted`, `audit: restricted`. The API server refuses a pod that is privileged, uses host namespaces, `hostPath` or added capabilities; restricted violations only print a warning. System namespaces (`kube-system`, `monitoring`, `tailscale`, `system-upgrade`) run node agents and stay unlabelled.

Every application pod sets:

```yaml
    spec:
      automountServiceAccountToken: false   # keep only for pods with RBAC (hermes-leo, hermes-lea)
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: app
          securityContext:
            allowPrivilegeEscalation: false
```

Application containers run as non-root with `runAsNonRoot: true`, an explicit `runAsUser`/`runAsGroup` and `capabilities: drop: [ALL]`. Set the uid even when the image has a `USER`: the kubelet refuses `runAsNonRoot` with a named user (`lldap`, `sws:sws`). Low ports need no capability: the pod sysctl `net.ipv4.ip_unprivileged_port_start` is `0`.

| uid | Containers |
|---|---|
| 1000 | bapttf-front, dashboard-infra, lldap, vikunja, filebrowser, bifrost, vaultwarden, immich (server, microservices, machine learning), vulcain, vulcain-legacy, openbot, `mcps` (`brave`, `google-baptiste`, `google-leo`, `google-rene`, `osm`, `searxng`, `ssh-ha`, `ssh-ha-eyg`, `ssh-nas`, `immich-baptiste`, `immich-famille`) |
| 1001 | `mcps` (`weather`) |
| 999 / 977 / 101 / 99 | valkey (immich, authelia) / searxng / nginx (tripkit frontend) / haproxy (`egress-proxy`) |
| 20001:20000 | gowa (started as `/app/whatsapp`, not through the root entrypoint's `su-exec`) |
| 65532 | ai-usage-exporter, alex-site, artifacts, billing-exporter, documentation, hardware, home, maison-roquefort, scans, sws, authelia, tripkit-backend, some-roast, `mcps` (`tricount`, `stm-taxibus`, `kubernetes`, `loki`) |
| 65534 | camille git sync (`nobody`: ssh needs a passwd entry), `mcps` (`prometheus`) |

What breaks when an image moves to non-root:

- **Volumes stay root-owned.** `fsGroup` is not applied to local-path volumes. To move a volume written by root, deploy once with an init container `data-ownership` (busybox, `runAsUser: 0`, `runAsNonRoot: false`, `drop: [ALL]`, `add: [CHOWN]`) that runs `find <path> -xdev ! -user <uid> -exec chown <uid>:<uid> {} +`, check `find <path> ! -user <uid>` is empty, then remove it. Only `CHOWN` is allowed: `DAC_READ_SEARCH` and other extra capabilities are outside baseline, and the namespace refuses the pod. A restic restore of a snapshot taken before 2026-11-09 brings back root-owned files: run the same init container once after it. The SMB volumes are already mounted `uid=1000`.
- **Root-only paths in the image.** `HOME=/root` is not writable: Immich machine learning sets `HOME=/tmp`. nginx gets emptyDirs on `/run` and `/var/cache/nginx`. tripkit-frontend renders `config.js` in an init container (same image) into an emptyDir mounted with `subPath` over `/usr/share/nginx/html/config.js`. Authelia sets `X_AUTHELIA_HEALTHCHECK=""` so it does not write `/app/.healthcheck.env`.
- **git and emptyDir mount points.** The mount point stays root-owned: `chmod` it fails and git reports dubious ownership. camille's `pull.sh` only chmods the content and trusts `/www` through `GIT_CONFIG_*`.

Images that must start as root run in a user namespace (`hostUsers: false`): uid 0 in the container maps to an unprivileged uid range on the node, and volumes are idmapped so file ownership is unchanged. Hermes Léo and Léa use it (s6-overlay starts as root and drops to uid 10000 itself), and so does camofox (upstream installs the browser under `/root`, mode 0700, and ships no non-root image), which also drops every capability. User namespaces need kernel 6.3+ to idmap tmpfs volumes (secrets, `/dev/shm`); a node on an older kernel fails these pods with `RunContainerError`. Both nodes run Debian 13 (kernel 6.12), so these pods can run on either.

`RuntimeDefault` is the same seccomp profile Docker applies by default, so images built for Docker run unchanged. Rollback is a `git revert`; a pod that breaks shows `CreateContainerConfigError` (non-numeric user) or `operation not permitted` in its logs.

---

## Webhook GitHub → FluxCD

GitHub notifies Flux (`notification-controller`) on every push so `GitRepository/flux-system` reconciles immediately without waiting for the 5-minute poll (`infrastructure/configs/flux-webhook/webhook-receiver.yaml`).

| Setting | Value |
|---------|-------|
| Payload URL | `https://flux-webhook.bapttf.com<status.webhookPath>` (`kubectl -n flux-system get receiver github-receiver -o jsonpath='{.status.webhookPath}'`) |
| Content type | `application/json` |
| Events | `push` |
| Secret | Infisical `infrastructure`/`prod` path `/fluxcd/webhook`, key `token` → Kubernetes Secret `flux-system/flux-webhook-token` (do not commit the value) |

Only `POST /hook/*` is public (`IngressRoute` `flux-webhook`).

**Test:** GitHub → repo Settings → Webhooks → Recent Deliveries. A good push shows HTTP 200 from Flux.

---

## Home Assistant (ha.bapttf.com)

Roquefort is published like Eyguians. Traefik reaches `homeassistant.tail4c7c90.ts.net:8123` and strips the proxy headers before they arrive. There is no Authelia in front: the Home Assistant companion app cannot get through a forward-auth redirect, so Home Assistant's own login (password, then TOTP for the admins) is the only gate. Cloudflare is the only way in once the Livebox forward is removed.

`ha.bapttf.com` is already covered by the wildcard DNS record and the wildcard certificate. The instance `external_url` is still `https://harjullien.duckdns.org`. Set it to `https://ha.bapttf.com` under Settings, System, Network. `harjullien.duckdns.org` answers directly on the Roquefort public IP, without Cloudflare, until that name and the Livebox forward are removed.

Home Assistant cannot ban brute force here: every request reaches it from the Tailscale egress proxy, so a ban would lock out everyone (`login_attempts_threshold: -1`). Prometheus watches instead. A second IngressRoute, `login`, sends `/auth/login_flow` through its own Traefik router in `ha` and `ha-eyg`. A wrong password still answers HTTP 200, so the `sre-homeassistant` rules count POSTs: `HomeAssistantLoginBurst` above 20 in 15 minutes (critical), `HomeAssistantLoginSustained` above 60 in 6 hours (warning). A normal login is 2 or 3 POSTs. Rule tests: `infrastructure/configs/monitoring/tests/sre-homeassistant.test.yaml`.

---

## DNS (CoreDNS)

CoreDNS is a k3s AddOn, not a Flux app: k3s writes `/var/lib/rancher/k3s/server/manifests/coredns.yaml` on every start and rewrites it, so that file cannot be edited. `infrastructure/configs/coredns/deployment.yaml` therefore applies a **partial Deployment** with `kustomize.toolkit.fluxcd.io/ssa: Merge`, which claims `spec.replicas: 2` only and leaves the rest (image, Corefile, probes, securityContext) to k3s.

The packaged `topologySpreadConstraints` (`maxSkew: 1`, `DoNotSchedule` on `kubernetes.io/hostname`) put one replica on each VPS, so no lookup has to cross Tailscale (~50 ms per query, times the `ndots:5` search list). kube-proxy picks a ClusterIP endpoint at random, so `infrastructure/configs/coredns/service.yaml` also claims `spec.trafficDistribution: PreferSameNode` on the `kube-dns` Service, again with `ssa: Merge`. kube-proxy then prefers the endpoint on the caller's node and falls back to any endpoint when there is none, so DNS keeps answering while a CoreDNS pod is rescheduled. Do not use `PreferClose`: it is deprecated in 1.36 and zone-based, and these nodes carry no `topology.kubernetes.io/zone`, so it changes nothing.

The packaged manifest does not set `spec.replicas` (it is absent from the `objectset.rio.cattle.io/applied` annotation), so a k3s restart does not touch it. Flux keeps two replicas if someone scales CoreDNS by hand or the Deployment is recreated with the default of one. Both resources carry `kustomize.toolkit.fluxcd.io/prune: disabled`: pruning cannot delete CoreDNS.

Lookups take 1-3 ms (8-15 ms for a name never resolved before). CoreDNS caches the `ndots:5` search-list queries for 30 s, so lowering `ndots` is not needed.

## Monitoring

Prometheus and Loki run on `atlas` (node `vmi2735515.contaboserver.net`): their disks are local-path volumes and `zeus`'s disk is nearly full. Alertmanager has no volume. Alloy is a DaemonSet on both nodes and ships pod stdout to Loki. There is no OTLP collector and no Grafana: agents query Prometheus and Loki through their APIs.

Two Prometheus instances:

| Instance | Content | Retention | Tailscale |
|---|---|---|---|
| `kps-kube-prometheus-stack-prometheus` | every target, 30s | 30d / 18 GB (the size cap is reached after ~18 days at ~1 GB/day, 70% of it kubelet and apiserver) | `https://prometheus` |
| `longterm` (`system/monitoring/prometheus-longterm.yaml`) | application jobs copied from the main one through `/federate`: applications (Bifrost, Hermes, Immich, Traefik, CNPG, ...) at 30s, Home Assistant and node-exporter every 5 minutes (`query.lookbackDelta: 15m`). No kubelet, apiserver or kube-state-metrics | 365d / 45 GB, PVC 50Gi (~26-35 GB/year expected) | `https://prometheus-longterm` |

To keep a job for a year, add it to the `match[]` of `longterm-federate-30s` or `longterm-federate-5m`. The ScrapeConfigs have no `release: kps` label, so the main Prometheus does not pick them up. Federation only copies what the main Prometheus still has: a job added later starts its history then.

`ai-usage-exporter` polls the OpenCode, Cursor and Devin subscription APIs and has no ingress. The OpenCode Go keys come from `/agents/bifrost/opencode`. Cursor is polled per account: `ai-usage-exporter-secret-cursor` (Infisical `/agents/cursor`) must hold three keys, with no `default` account and no bare `CURSOR_API_KEY`:

| Key | Account |
|---|---|
| `CURSOR_API_KEY_R_PERSONAL` | R Personal |
| `CURSOR_API_KEY_B_PERSONAL` | B Personal |
| `CURSOR_API_KEY_B_STUDENT` | B Student |

All three are `optional: true`, so a missing key only stops that account. `CURSOR_REFRESH_TOKEN` stays optional as the legacy fallback for `r_personal` only. `dashboard-infra` reads from `longterm` in its TanStack Start server functions; neither Prometheus nor the provider credentials are available to the browser. Its public hostname is protected by Authelia `group:family`, and its Tailscale ingress uses `tag:monitoring`. Both GHCR packages may stay private: their pull secrets and the Image Updater credentials are synced from Infisical `/github/b`.

`antigravity-exporter` is a separate instance in `ai-usage-exporter`, selected by the same ServiceMonitor. Only its `agy` container mounts the dedicated Google profile (`antigravity-home`, local-path, not backed up). Sign in to the official CLI interactively on first use or after revocation:

```sh
kubectl -n ai-usage-exporter exec -it deploy/antigravity-exporter -c agy -- /opt/agy/agy
```

Sign in with Google, exit the CLI, then check `ai_usage_collection_success{provider="antigravity"}`. A Gemini API key does not expose these quotas. Never copy a workstation profile into the cluster.

The init container verifies the Google archive against the SHA-512 for its architecture. `agy usage --json` runs every three minutes. The exporter reads only the temporary report on a read-only memory volume. `ai_usage_quota_disabled` replaces usage for disabled limits. No additional ingress or long-term federation rule is required.

Tailscale is the only interactive access path to the monitoring backends. The SRE agent (service account `grokbot`) has read-only access to the cluster (ClusterRole `agents-readonly`), including the monitoring and k8up backup CRDs. It cannot create or delete anything: when a restore is needed, it proposes the k8up `Restore` manifest and Baptiste applies it. It can call:

- Prometheus: `GET https://prometheus/api/v1/query`, `/api/v1/alerts`, `/api/v1/rules`; one year of application metrics on `https://prometheus-longterm/api/v1/query_range`
- Alertmanager: `GET https://alertmanager/api/v2/alerts`, and `POST`/`DELETE` `/api/v2/silences` to create and expire silences
- Loki: `https://loki` (Tailscale ingress, no authentication), `GET /loki/api/v1/query_range` with LogQL. Loki's delete API is disabled; logs only expire through the 14-day retention.

Alertmanager posts firing and resolved alerts to the webhook URL in Infisical. That webhook is what wakes the SRE agent. A real alert that stays firing is repeated every 4 hours.

Alerts the agent cannot act on go to the `discord` receiver. Alertmanager 0.34.2 (kube-prometheus-stack 92.17.1) reads `discord_configs.webhook_url_file` when it sends, and `send_resolved` is true. Each of those routes sets `repeat_interval: 4h`, so a firing alert is not repeated more often than on the SRE webhook. The Discord URL is not in git. It is the key `ALERTMANAGER_DISCORD_WEBHOOK_URL` on the existing Secret `alertmanager-webhook` (Infisical path `/monitoring/alertmanager`, already mounted via `alertmanagerSpec.secrets`). A missing key does not stop Alertmanager from loading the config (the file is read at send time), but every Discord notification fails.

`Watchdog` is the dead man's switch. It always fires, and Alertmanager posts it every minute to the Healthchecks.io ping URL in Infisical (`ALERTMANAGER_HEALTHCHECKS_PING_URL` on the same Secret `alertmanager-webhook`). Alertmanager reads `webhook_configs.url_file` when it sends (`send_resolved: false`, `group_wait: 0s`, `group_interval: 1m`, `repeat_interval: 1m`, `continue: false`). The Healthchecks.io check has a 1-minute period, a 10-minute grace and the Discord integration: if the key is missing, the check goes down once the grace expires.

The routes are in `system/monitoring/values/kube-prometheus-stack.yaml`. Sent to Discord:

- `HomeAssistantDown`.
- `TargetDown` only when `job` is `homeassistant`, `homeassistant-livebox`, `homeassistant-eyg`, or `homeassistant-appart` (instances outside the cluster), or `node-exporter` or `kubelet` (node-level scrapes that fail when a host is unreachable). Alertmanager cannot match "the node is down" more finely than the job label; routing every `TargetDown` would also hide an application scrape failure (Immich, bifrost, SNMP). Any other `TargetDown` stays on the webhook.
- `TraefikService5xx` and `TraefikHighLatencyP95` only when `exported_service` is the Roquefort or Eyguians IngressRoute (`ha-ha-<20 hex>@kubernetescrd` or `ha-eyg-ha-eyg-<20 hex>@kubernetescrd`). Traefik errors for every other service stay on the webhook. The livebox instance has no IngressRoute.
- `LocalPathPVCOverRequested`. local-path does not enforce the request. `LocalPathPVCGrowingFast` stays on the webhook.
- `KubeNodeNotReady`, `KubeNodeUnreachable`, `KubeletDown`, and `KubeletInstanceUnreachable`. A down node cannot be fixed in GitOps. `KubeDaemonSetRolloutStuck` and `KubeDaemonSetMisScheduled` stay on the webhook (a broken DaemonSet rollout is actionable). An inhibit rule without `equal` mutes those two and `KubeletInstanceUnreachable` while `KubeNodeNotReady` or `KubeNodeUnreachable` is already firing, so a down node's fallout is not a second page.
- `severity="info"`, except `KubeNodePressure`, `KubeNodeEviction`, `NodeCPUHighUsage`, and `KubeletTooManyPods`. kube-prometheus-stack 92.17.0 ships those four at info, and they are node pressure or saturation, so they stay on the webhook. The info route therefore sends `CPUThrottlingHigh`, `KubeQuotaAlmostFull`, and `KubeQuotaFullyUsed` to Discord. The chart's `InfoInhibitor` rule would still suppress those four while it is firing, so that inhibit rule excludes the same four names. A lone node-pressure alert reaches the webhook.

`Watchdog` goes to `watchdog-hc`. `InfoInhibitor` (severity `none`) stays on `null`.

`LocalPathExporterScanErrors` and `LocalPathExporterScanSlow` stay on the webhook. `local_path_exporter_scan_errors_total` and `local_path_exporter_scan_duration_seconds` are one series per node: they have no `persistentvolumeclaim` or volume `namespace` label. A matcher on `immich-library` would never match, and matching the alert name would also drop a real I/O error, including on the other large volume (`hermes-leo-data`).

OOMKilled, CrashLoop, pods not ready, Argo CD out of sync or degraded, node pressure and saturation, disk and volume full, exporter down (other than `node-exporter` and `kubelet` TargetDown), CNPG and backup failures, the R2 bucket, certificates, and every other warning or critical alert stay on the webhook.

Keys in Infisical project `infrastructure`, environment `prod`. Each path feeds its own Kubernetes Secret, so Prometheus and Alertmanager each only see their own credentials.

Path `/monitoring/alertmanager` -> Secret `alertmanager-webhook` (mounted in Alertmanager only):

| Key | Used by |
|-----|---------|
| `ALERTMANAGER_WEBHOOK_URL` | Alertmanager webhook URL, one line. |
| `ALERTMANAGER_WEBHOOK_KEY` | Bearer token sent as `Authorization: Bearer`. One line, no quotes. |
| `ALERTMANAGER_DISCORD_WEBHOOK_URL` | Discord webhook URL for the `discord` receiver (`https://discord.com/api/webhooks/...`). One line, no quotes. |
| `ALERTMANAGER_HEALTHCHECKS_PING_URL` | Healthchecks.io ping URL for the `watchdog-hc` receiver (`https://hc-ping.com/...`). One line, no quotes. |

Path `/monitoring/scrape` -> Secret `monitoring-scrape-auth` (mounted in Prometheus; snmp-exporter only gets `SNMP_COMMUNITY`):

| Key | Used by |
|-----|---------|
| `HA_TOKEN` | Prometheus scrape of `homeassistant` (`/api/prometheus`, 60s) |
| `HA_CAM_TOKEN` | Prometheus scrape of `homeassistant-cam` (60s) |
| `HA_EYG_TOKEN` | Prometheus scrape of `homeassistant-eyg` (120s, the Pi 3) |
| `HA_APPART_TOKEN` | Prometheus scrape of `homeassistant-appart` (`/api/prometheus`, 60s) |
| `SNMP_COMMUNITY` | snmp-exporter read of `dsplay.tail4c7c90.ts.net`. Read-only community, no quotes, backslashes or spaces. |

Path `/monitoring/billing` -> Secret `billing-exporter` (billing-exporter only):

| Key | Used by |
|-----|---------|
| `CLOUDFLARE_API_TOKEN` | Cloudflare Billing Read token. |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare account id, 32 characters. The metric label stays `main`. |
| `HETZNER_API_TOKEN` | Hetzner Cloud token for the project labelled `cloud`. A second project is `HETZNER_API_TOKEN_<SUFFIX>`. |
| `VERCEL_API_KEY` | Vercel personal access token (`vcp_`) that can read team invoices. The metric label stays `team`. This is not the AI Gateway key. |
| `billing.yaml` | Declared ledger mounted at `/config/billing.yaml`. Contabo and OpenCode Go prices live here, not in git. `account`, `item` and `resource` are role names (`vps`, `b`), never an instance id, an IP, a hostname or a person's name. |

Path `/monitoring/cloudflare` -> Secret `cloudflare-exporter` (cloudflare-exporter only, for the R2 bucket size):

| Key | Used by |
|-----|---------|
| `CF_API_TOKEN` | Cloudflare **user** API token (My Profile > API Tokens, not an account-owned token: release 0.2.3 verifies it through `/user/tokens/verify` and crashloops otherwise), with Account Analytics Read and Account Settings Read. |
| `CF_ACCOUNTS` | Cloudflare account ID. Unused by release 0.2.3, which reports every account the token can read; kept for newer releases. |

SearXNG `/metrics` stays off until path `/agents/searxng` also has `OPEN_METRICS` (the basic-auth password; the username is ignored). Its Tailscale ingress carries `tag:searxng` (`workloads/agents/searxng/tailscale-ingress.yaml`), and its outbound traffic goes through the HAProxy failover pool `egress-proxy:3128` (`workloads/agents/nas-proxy/egress-proxy.yaml`), balancing across `nas-proxy` (`dsplay:3128`) and `appart-proxy` (`homeassistant-appart:3128`).

Nothing uses the host network. Off-cluster targets (the four Home Assistants and the NAS over SNMP/UDP 161) are reached through Tailscale egress Services in `system/monitoring/tailscale-egress.yaml` (`ha-home`, `ha-cam`, `ha-eyg`, `ha-appart`, `nas-snmp`), the same pattern as `nas-proxy`. App metrics that are enabled in-cluster: Traefik, Argo CD, cert-manager, sealed-secrets, CNPG, Authelia (`:9959`), Immich (`8081` and `8082`), Vikunja (`/api/v1/metrics`, denied on the public ingress), Bifrost, Camille, the image updater, and R2 storage through cloudflare-exporter. Vaultwarden and LLDAP have no metrics endpoint.

### CNPG backups

Both clusters (`postgres-cluster`, `immich-postgres`) archive WAL and take base backups through the Barman Cloud plugin (`plugin-barman-cloud` chart in `infrastructure/controllers/cloudnative-pg/`). The `ObjectStore` `cnpg-r2` writes to the R2 bucket `cnpg-backups` (10 GB) under `<serverName>/`, keeps 5 days (`retentionPolicy: 5d`), and reads its keys from Infisical path `/r2` (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`). A full backup runs every Sunday (04:00 and 04:30 UTC); WAL fills the gap. With a 5-day window on a weekly cadence, Barman prunes the older copy on Friday before Sunday's backup, keeping at most two base backups (~6.8 GB peak) and 5 to 12 days of PITR.

The `sre-backups` group in `system/monitoring/prometheusrules-sre.yaml` alerts per cluster on a base backup older than 8 days (or none at all), a failed backup, a recovery point older than 23 days (retention not pruning), missing plugin metrics, stalled WAL archiving, `pg_wal` above 2 GiB, the bucket above 9 GB, and cloudflare-exporter down or never reporting. Plugin metrics (`barman_cloud_cloudnative_pg_io_*`) have no cluster label; the rules derive it from the pod name. They come through the instance metrics port, scraped by `enablePodMonitor`. Rule tests: `system/monitoring/tests/sre-backups.test.yaml` (`promtool test rules`, command in the file header).

Emergency stop, if R2 is unreachable and `pg_wal` grows: remove the `plugins:` block from the affected `Cluster`. CNPG then turns `archive_command` into a no-op and Postgres recycles WAL at the next checkpoint.

To remove backups, revert in two commits: first drop `plugins:` from both Clusters and the `ScheduledBackup` files, then remove the chart and `objectstore.yaml` once the pods restarted without the sidecar. The plugin resources and the `ObjectStore` carry `PruneLast=true` so a single revert still prunes them last, and the `objectstores.barmancloud.cnpg.io` CRD has `Prune=false`; delete it by hand once nothing uses it.

## PVC backups (k8up)

Local PVCs are copied daily to a restic repository on the NAS (`dsplay`). Postgres stays on the CNPG backups above. Immich originals on the Storage Box go to a second restic repository, `/k3s/photos`, described below.

k8up only backs up a PVC annotated `k8up.io/backup: "true"`:

| PVC | Namespace | Repository |
|-----|-----------|------------|
| `immich-storagebox` | `immich` | `/k3s/photos` |
| `immich-archives` | `immich` | `/k3s/archives` |
| `hermes-lea-data`, `hermes-leo-data` | `openclaw` | `/k3s` |
| `vikunja-storagebox` | `vikunja` | `/k3s` |
| `vaultwarden-storagebox` | `vaultwarden` | `/k3s` |
| `vulcain-zeus` | `vulcain` | `/k3s` |
| `vulcain-legacy-data` | `vulcain-legacy` | `/k3s` |
| `gowa-storagebox` | `gowa` | `/k3s` |
| `openbot-data` | `openbot` | `/k3s` |

Caches (Immich machine-learning, Prometheus, Loki), Authelia sessions (`authelia-valkey`), and the CNPG data directories are left out. `hermes-leo-data` is the Hermes Leo volume. `immich-storagebox` carries `backup.bapttf.com/repository` so each schedule takes only its own volume. Schedules run between 02:00 and 04:00 UTC. Prune and check are not scheduled in the cluster: the listener k8up uses is append-only. The Pi prunes `/k3s` only.

On the NAS the repositories live under `/volume1/homes/Baptiste/restic/k3s/`: `k3s`, `photos` and `archives` for the three repositories above. Sizes (November 2026): 72 GiB, 583 GiB and 602 GiB, with 566 GiB free on the volume. Nothing prunes `photos` or `archives`: they only grow.

Keys in Infisical project `infrastructure`, environment `prod`, path `/k8up`. Secret `k8up-restic` is synced into each namespace above.

| Key | Description |
|-----|-------------|
| `RESTIC_PASSWORD` | restic repository password. Not the htpasswd password. |
| `REST_USERNAME` | `k3s` |
| `REST_PASSWORD` | htpasswd password for user `k3s` |

Path `/k8up/photos` feeds Secret `k8up-restic-photos` in `immich` only. It holds the encryption password of the Storage Box repository. HTTP auth stays the `k3s` user from `/k8up`.

| Key | Description |
|-----|-------------|
| `RESTIC_PASSWORD` | password of the `/k3s/photos` repository |

`--private-repos` only requires the first folder to match the username, so this repository is `http://dsplay.tail4c7c90.ts.net:8000/k3s/photos`. On disk that is `restic/k3s/photos`, a second restic repository under the `/k3s` directory. The schedule backs up the whole SMB share, including `encoded-video`, except `thumbs`: Immich can regenerate it, and the PVC annotation `k8up.io/backup-restic-args` passes `--exclude /data/immich-storagebox/thumbs` to restic. If that annotation is not valid JSON, k8up skips the PVC. The cluster reaches `dsplay` over a direct Tailscale path, not a DERP relay. The job asks for 512 MiB and may use up to 4 GiB. Nothing prunes `/k3s/photos`: the Pi script only forgets `/k3s`, and port 8001 is not reachable from the cluster. Unchanged photos are stored once. Snapshots of that repository accumulate until a forget can run against the prune listener.

### rest-server on the NAS

The DS218play has no Docker. `scripts/nas/rest-serve.sh` runs two `rest-server` 0.14.0 processes from Baptiste's home. DSM Task Scheduler starts it at boot, as user Baptiste, with `sh /var/services/homes/Baptiste/bin/rest-serve.sh`. The task stays in the foreground.

Install the binary once over SSH. Generate the htpasswd file on a machine that has `htpasswd` (bcrypt, `-B`); DSM does not ship it.

```bash
htpasswd -nbB k3s 'the-htpasswd-password' > k3s.htpasswd
ssh dsplay 'mkdir -p /var/services/homes/Baptiste/bin /var/services/homes/Baptiste/.config'
ssh dsplay 'umask 077; cat > /var/services/homes/Baptiste/.config/k3s.htpasswd' < k3s.htpasswd
ssh dsplay 'cat > /var/services/homes/Baptiste/bin/rest-serve.sh && chmod 755 /var/services/homes/Baptiste/bin/rest-serve.sh' < scripts/nas/rest-serve.sh
ssh dsplay 'cd /var/services/homes/Baptiste
curl -fsSL -o rest-server.tar.gz \
  https://github.com/restic/rest-server/releases/download/v0.14.0/rest-server_0.14.0_linux_arm64.tar.gz
echo "cef139cbe8b27b16bda731d17f093b0aa466b8c60b136c12d78b6f2bff3daf22  rest-server.tar.gz" | sha256sum -c
tar -xzf rest-server.tar.gz --strip-components=1 -C bin rest-server_0.14.0_linux_arm64/rest-server
chmod 755 bin/rest-server
rm -f rest-server.tar.gz'
rm -f k3s.htpasswd
```

`scp` cannot create `/var/services/homes/Baptiste/.config` on this NAS. Send the file over SSH instead.

`--append-only` is process-wide, so k8up and prune cannot share one process. Tailscale on the DS218play has a `tailscale0` interface, so both processes bind the Tailscale address `100.75.160.28` directly and `tailscale serve` is not used. The `tailscale-tun` boot task runs `tailscale configure-host` and restarts the package so Tailscale comes up in TUN mode; the script then waits up to 600 s for that address before starting. The DSM boot task above is what starts it again after a reboot.

- Append-only, for k8up: `100.75.160.28:8000`. URL `rest:http://k3s:<htpasswd>@dsplay.tail4c7c90.ts.net:8000/k3s`. `--private-repos` requires the first folder to be the username. A second folder is a separate repository, so Immich originals use `/k3s/photos`.
- Prune: `100.75.160.28:8001`. It shares `k3s.htpasswd` with the append-only listener, so the k8up password can also delete snapshots. When a prune host is chosen, the prune listener gets its own htpasswd.

Who reaches each port on the tailnet: [Tailscale VPN Setup](#tailscale-vpn-setup). The cluster reaches the NAS over a direct Tailscale path.

Initialize the repository once from a tailnet host:

```bash
export RESTIC_REPOSITORY="rest:http://k3s:${REST_PASSWORD}@dsplay.tail4c7c90.ts.net:8000/k3s"
restic init
```

The repository `e10bfe4460` already exists, so `restic init` fails if run again. The Storage Box repository `7b784aa042` is at `/k3s/photos`, created the same way with the password from `/k8up/photos`.

### Prune

The NAS does not run `restic`: it does not have the RAM. No machine prunes `/k3s` (the Home Assistant Pi 4 is a candidate). `scripts/nas/prune.sh` targets `127.0.0.1:8001` through an SSH tunnel; point it at `dsplay.tail4c7c90.ts.net:8001` and grant that host `tcp:8001` in the tailnet policy once it is chosen. Weekly, from that host:

```bash
REST_PASSWORD=... RESTIC_PASSWORD=... ./scripts/nas/prune.sh
```

That keeps 14 daily and 8 weekly snapshots, then runs `restic check`. k8up's Prometheus rules alert when a backup job fails, which is also how an unreachable rest-server shows up.

### NAS hardening

`scripts/nas/dsplay-harden.sh` holds the manual hardening of `dsplay`. Baptiste has no passwordless sudo on the NAS, so Baptiste runs it:

```bash
ssh dsplay 'cat > /var/services/homes/Baptiste/bin/dsplay-harden.sh' < scripts/nas/dsplay-harden.sh
ssh -t dsplay 'sudo sh ~/bin/dsplay-harden.sh report'   # read-only, ~/dsplay-harden-report.txt
ssh -t dsplay 'sudo sh ~/bin/dsplay-harden.sh apply'    # log in ~/dsplay-harden-apply.txt
```

What `apply` sets:

- **Squid (ProxyServer):** `squid/etc/local_hardening.conf`, included right after `acl_syno.conf`, accepts only tailnet sources and denies every private, CGNAT, loopback, link-local and multicast destination. It has to sit before the stock `http_access allow CONNECT SSL_ports`, which otherwise lets any source tunnel to any `host:443`. The agents keep Internet egress through the home IP; they do not reach the LAN, DSM or Home Assistant through Squid (403). A ProxyServer package update can rewrite `squid.conf`: check `grep local_hardening /var/packages/ProxyServer/target/squid/etc/squid.conf` after one, and rerun `apply` if the line is gone.
- **SSH:** `PasswordAuthentication no` in `/etc/ssh/sshd_config` (backup `.bak-<date>`). Every SSH client uses a key: Baptiste's laptop, René's Pis, Hermes Léo and grokbot (in `Rene`'s `authorized_keys`). Saving the Terminal settings in DSM can rewrite the file; rerun `apply` after that.
- **QuickConnect:** QuickConnect, its relay and UPnP port forwarding are off, so DSM is not reachable from the Internet through `rjullienplay.quickconnect.to`. The Synology DDNS `rjullienplay.synology.me` stays, for the fallback VPN (VPN Center, OpenVPN `udp/1194` forwarded by the Livebox).
- **Services off:** WebDAV, iSCSI, Tailscale web client. NFS (exports to the LAN) and AFP (Time Machine is advertised over AFP only) stay on.
- **FTP and FTPS on:** the Brother printer scans to the NAS over FTP (Roquefort LAN). Not granted on the tailnet beyond the admin.

---

## Camille (camille.bapttf.com)

Camille's site. Static Web Server serves the current content and pulls it every 60s. The files come from the `site` branch of `rjullien/camille-potager`, which GitHub Actions rebuilds on push to `main`. Another site for Camille later is a path on this same host (`camille.bapttf.com/<path>`), not a new hostname.

Deploy key `k3s-camille.bapttf.com` (read-only). Private key in Infisical, project `infrastructure`, environment `prod`, path `/camille`, key `id_ed25519`. Authelia allows `group:family`.

---

## Alex (alex.bapttf.com)

Alex's site, repo `BaptTF/alex-site` (SvelteKit static build served by Bun `server.ts` on 8080, with a live Home Assistant proxy under `/api/ha/*`, a Vikunja proxy under `/api/vikunja/*`, and an Alexa Custom Skill webhook at `/api/alexa`). First page: the apartment live control dashboard, interactive 2D floor plan with presence sensors and fields of view, and installation guide (`/appartement`). Another page for Alex is a route of this site, not a new hostname.

Image `ghcr.io/bapttf/alex-site`, private, built by GitHub Actions on push to `main` of the private repo `BaptTF/alex-site` and bumped by Image Updater (`sha-*` tags). The repo has the Write role in the package's Actions access. Pull secret and Image Updater credentials from Infisical `/github/b`; Home Assistant token (`HA_TOKEN`), optional Alexa Skill ID (`ALEXA_SKILL_ID`) and optional Vikunja token (`VIKUNJA_TOKEN`) from Infisical `/alex-site`. `VIKUNJA_URL` points to the in-cluster Service `http://vikunja.vikunja.svc.cluster.local:3456`. Accessible publicly on `https://alex.bapttf.com` behind Authelia (`group:family`, except `POST /api/alexa` which verifies Amazon's RSA request signature and `ALEXA_SKILL_ID`, returning 503 if unset) and over Tailscale on `https://alex` (`tag:alex-site`, access rules in `infra-private`). NetworkPolicy: ingress from Traefik and the `alex` Tailscale ingress proxy only; egress to DNS, Tailscale egress Service `ha-appart` (`homeassistant-appart.tail4c7c90.ts.net:8123`), Vikunja (`vikunja.vikunja.svc.cluster.local:3456`), and public HTTPS (443) for Amazon's certificate chain and Alexa Progressive Response API.

---

## Maison Roquefort (maison.bapttf.com)

Dashboard domotique et inventaire IoT 2D de la maison de Roquefort, repo privé `BaptTF/maison-roquefort` (build statique SvelteKit servi par Bun `server.ts` sur 8080, proxy temps réel Home Assistant `/api/ha/*`).

Image `ghcr.io/bapttf/maison-roquefort`, privée, construite par GitHub Actions sur push `main` et mise à jour par Image Updater (`sha-*`). Pull secret depuis Infisical `/github/b` ; jeton Home Assistant non-admin (`HA_TOKEN`, utilisateur `maison_roquefort` dans `system-users`) depuis Infisical `/maison-roquefort`. Protégé par Authelia (`group:family`). Egress : DNS et Service Tailscale `ha-roquefort` (`homeassistant.tail4c7c90.ts.net:8123`).

---

## Hardware (hardware.bapttf.com)

Site statique public de documentation, listes d'achats et guides de montage pour les projets hardware et domotique DIY, repo public `BaptTF/hardware` (SvelteKit statique servi par `static-web-server` sur 8080).

Image publique `ghcr.io/bapttf/hardware` publiée par GitHub Actions sur push `main`. Flux vérifie le digest de `latest` toutes les 30 s (`ImagePolicy/hardware`) et le fixe dans `apps/hardware/deployment.yaml`. Le scan complet des tags reste à 5 min. Accès public (sans Authelia). NetworkPolicy : ingress depuis Traefik uniquement, aucun egress.

---

## Documentation (docs.bapttf.com)

Portail des services (`bapttf.com` + Tailscale) et documentation généraliste, repo privé `BaptTF/documentation` (Astro Starlight statique servi par `static-web-server` sur 8080).

Image privée `ghcr.io/bapttf/documentation` publiée par GitHub Actions sur push `main`, pull secret depuis Infisical `/github/b`, suivi par Flux (`ImagePolicy/documentation`, digest `:latest`). Accessible sur `https://docs.bapttf.com` derrière Authelia (`group:family`) et sur Tailscale (`https://docs`, `tag:docs` — règles d'accès dans `infra-private`). NetworkPolicy : ingress depuis Traefik et le proxy Tailscale `docs` uniquement, aucun egress.

---

## Scans (scans.bapttf.com)

Visionneuse de scans 3D privés, repo privé `BaptTF/scans` (SvelteKit statique servi par `static-web-server` sur 8080). Protégée par Authelia (`group:family`). NetworkPolicy : ingress depuis Traefik uniquement, aucun egress.

| Image privée | Construite par | Contenu |
|---|---|---|
| `ghcr.io/bapttf/scans` | `BaptTF/scans`, push `main` | Le site, sans aucune donnée |
| `ghcr.io/bapttf/scans-data` | `BaptTF/infra-private`, push `main` qui touche `scans/web/` | Les scans, montés en lecture seule sur `/var/public/data` par un volume `image` |

Flux suit le digest `:latest` des deux (`ImagePolicy/scans`, `ImagePolicy/scans-data`), pull secret depuis Infisical `/github/b`. Toutes les réponses sont en `Cache-Control: private` : Cloudflare garderait sinon des copies accessibles sans Authelia. Ajouter ou modifier un scan : `scans/README.md` d'`infra-private`.

---

## Home (home.bapttf.com)

Page d'accueil de la famille, repo privé `BaptTF/home` (SvelteKit statique servi par `static-web-server` sur 8080). Protégée par Authelia (`group:family`). NetworkPolicy : ingress depuis Traefik uniquement, aucun egress.

Image privée `ghcr.io/bapttf/home` publiée par GitHub Actions sur push `main`, pull secret depuis Infisical `/github/b`, suivie par Flux (`ImagePolicy/home`, digest `:latest`). Seuls les fichiers de `/icons/` sont servis sans Authelia : Safari demande l'icône de l'écran d'accueil sans cookie. Le reste est en `Cache-Control: private`, comme `scans`.

---

## Some(roast) Discord bot

Discord bot from `lmandrelli/some-roast-bot` (image `ghcr.io/lmandrelli/some-roast-bot`, bumped by Image Updater on every `X.Y.Z` release, not Renovate). Gateway connection only: no Service, no ingress. One replica (`Recreate`), or every message gets two answers.

| What | Where |
|---|---|
| Discord token | Infisical `/some-roast`, key `DISCORD_TOKEN`. Other bot env vars (e.g. `MAGIC_WORD`) can go in the same folder (`envFrom`) |
| LLM | Bifrost VK `some-roast`, `opencode-go/glm-5.3-flash` (images go to the same model) |
| Database | `some_roast` on `postgres-cluster` (`DATABASE_URL`), credentials in Infisical `/some-roast/db`. Schema migrations run at bot startup |
| Egress | DNS, Bifrost, Postgres, Internet on 443 without private ranges |

---

## OpenBot

Self-hosted [OpenBot](https://openbot.run) server (`ghcr.io/nightly-labs/openbot`, pinned exact tag, bumped via Renovate PRs — never auto-updated because DB migrations are one-way and `docker/seccomp.json` may change). No Service, no ingress: connects outbound only and is driven from `openbot.run/app` or the desktop/mobile apps.

| What | Where |
|---|---|
| Node | Pinned to `atlas` (`vmi2735515.contaboserver.net`) to isolate its custom seccomp profile from `zeus` |
| Seccomp (manual node op) | `/var/lib/kubelet/seccomp/profiles/openbot-seccomp.json` on `atlas` (mode `0644`, from `nightly-labs/openbot` tag `v<version>/docker/seccomp.json`). Extends Docker's default profile with `clone`/`unshare` for the Electron user-namespace sandbox |
| Storage | `openbot-data` (`local-path`, 30 Gi, `/data`, k8up daily at 03:30 UTC). Keep `/data` as one unit (keyring + password + SQLite `openbot.db`). `/dev/shm` is a 1 Gi `Memory` `emptyDir` |
| Resources | `requests: 500m / 1Gi`, `limits: 2 / 3Gi` (cgroup v2 ceiling caps concurrent turns at 2) |
| Egress | DNS, Bifrost (`:8080`), public Internet (`443`, `80`, UDP for Signal/WebRTC/TURN) without private ranges (`openbot-egress` scoped to `app: openbot` so k8up jobs can reach the NAS) |
| LLM | Bifrost VK `openbot` (`opencode-go`, `helios`), injected as `BIFROST_API_KEY` + `BIFROST_BASE_URL` from `openbot-secret-bifrost` (Infisical `/agents/bifrost/virtual-keys`) |
| Sign-in | `kubectl -n openbot exec -it deploy/openbot -- openbot login` (or `openbot login --claim` / `openbot mobile-connect`) |

Node setup on `atlas` (and check diff before merging Renovate bumps):

```bash
mkdir -p /var/lib/kubelet/seccomp/profiles
curl -fsSL "https://raw.githubusercontent.com/nightly-labs/openbot/v<version>/docker/seccomp.json" \
  -o /var/lib/kubelet/seccomp/profiles/openbot-seccomp.json
chmod 0644 /var/lib/kubelet/seccomp/profiles/openbot-seccomp.json
```

---

## Tailscale VPN Setup

The tailnet policy (ACL), the access it grants and the inventory of machines on the tailnet live only in the private repository `BaptTF/infra-private`, because they list personal email addresses and home LAN ranges: `tailscale/README.md` (tags, access matrix, flows the cluster depends on), `tailscale/access-map.md` (diagrams, NetworkPolicies included), `devices/`. This README documents the tags the manifests set, not who reaches them.

### 1. Configure Tailscale in Infisical

After Infisical is deployed, add your Tailscale OAuth credentials:

- **Project**: `infrastructure`
- **Path**: `/tailscale`
- **Keys**:
  - `client_id`: Your Tailscale OAuth client ID
  - `client_secret`: Your Tailscale OAuth client secret

### 2. Create OAuth Client (first time only)

1. Go to the Trust credentials page of the admin console
2. Create an OAuth credential
3. Set permissions: `Devices Core`, `Auth Keys` and `Services` (write), with tag `tag:k8s-operator`. Nothing else: a leak of this client must not be able to rewrite the tailnet policy or DNS.
4. Copy the Client ID and Client Secret
5. Add them to Infisical

### Tailscale egress proxies

Every egress Service sets `tailscale.com/proxy-class: egress`, or `contabo` to also pin the proxy to `atlas` (`infrastructure/configs/tailscale/proxyclass-*.yaml`). Both classes allow direct WireGuard connections instead of a DERP relay:

| Setting | Why |
|---|---|
| `net.ipv4.ip_local_port_range` = 20000-29999 | `nftables-edge` keeps these source ports ([Public interface filter](#public-interface-filter)). The flannel masquerade picks a random port per destination, and peers behind a NAT cannot answer it |
| `TS_DEBUG_MTU` = 1168 | Pod MTU (1230) minus 60 bytes of WireGuard headers, rounded down to a multiple of 16 (WireGuard padding: 1170 is already too big). Above that, datagrams are fragmented and many are lost ([tailscale#22133](https://github.com/tailscale/tailscale/issues/22133)). It turns IPv6 off in the tunnel, so Ingress proxies do not use these classes |

Egress Services are `ssa: IfNotPresent`: Flux does not update an existing one. Apply an annotation change with `kubectl annotate` too.

Check: `kubectl -n tailscale exec <proxy pod> -c tailscale -- tailscale status` shows `direct` for the target, and `tailscale netcheck` shows `MappingVariesByDestIP: false`.

### Hermes Léo on the tailnet

The `hermes-leo` pod is a tailnet node itself (`tag:agents`, like the grokbot bots): a `tailscale` native sidecar (`workloads/agents/hermes/leo/hermes-leo-deployment.yaml`) runs `tailscaled` in userspace mode, without `NET_ADMIN` or `/dev/net/tun` (the `openclaw` namespace enforces `baseline`).

| | |
|---|---|
| Node | `hermes-leo`, ephemeral, state in an `emptyDir`: each new pod is a new node. During a rolling update the second one is `hermes-leo-1` for a few seconds |
| Credential | Its own OAuth client (Auth Keys write, `tag:agents`), Infisical `/agents/hermes-leo/tailscale`, key `TS_AUTHKEY` (the bare client secret). `hermes-leo-infisical-secret-tailscale` renders it as `TS_AUTHKEY` with `?ephemeral=true&preauthorized=true`, in `hermes-leo-secret-tailscale`, read by the sidecar only |
| Proxies | SOCKS5 `127.0.0.1:1055`, HTTP (CONNECT) `127.0.0.1:1056`. The `hermes-leo` container gets them as `TAILNET_SOCKS5_PROXY` and `TAILNET_HTTP_PROXY`; nothing is proxied by default |
| Use | `curl --proxy "$TAILNET_SOCKS5_PROXY" https://iris.tail4c7c90.ts.net/status` (`socks5h`: MagicDNS names resolve through Tailscale). SSH: `ProxyCommand tailnet-nc %h %p` (`/usr/local/bin/tailnet-nc`, stdlib Python, ConfigMap `hermes-leo-tailnet-nc`; the image has no `nc`) |
| Reach | What the tailnet policy grants `tag:agents` (see [Tailscale VPN Setup](#tailscale-vpn-setup)). No NetworkPolicy applies inside the tunnel |

The sidecar has no probe and its secret is optional: if Tailscale cannot log in, Léo still starts, without the tailnet. Léo has no egress Service: a new tailnet target only needs a `tag:agents` grant in the policy.

### 3. Connect to VPN

```bash
# Install Tailscale client on your machine
curl -fsSL https://tailscale.com/install.sh | sh  # Linux
# or: brew install tailscale  # macOS

# Connect to your VPN
tailscale up --accept-routes

# Check connection status
tailscale status

# Access services via private IP
# Example: curl http://<internal-ip>:8080
```

### 4. Expose Services via Tailscale (optional)

To expose a Kubernetes service via Tailscale, add this annotation to the service:

```yaml
apiVersion: v1
kind: Service
metadata:
  name: myservice
  annotations:
    tailscale.com/expose: "true"
```

This can be added directly to your service definitions in Git.

## FileBrowser drive (drive.bapttf.com)

Family file management runs on FileBrowser Quantum at `https://drive.bapttf.com`, protected by Authelia (`group:family`). Uploads land in `/data/family/inbox`; sorted files go in `/data/family/library`. The `NAS` source is PVC `immich-archives` (`/nas/archives`: `dsplay` and `diskstation`), mounted at `/srv/nas`. Indexing is disabled on that source (`viewable` on `/`). Family members can create, modify, and delete files there; a delete removes the file on the Storage Box.

v2 keeps its database as SQLite at `/home/filebrowser/data/database.sqlite` on PVC `filebrowser-data`. The first start imports the v1 BoltDB file `database.db` and does not modify it. Leave that file in place while `server.database.migrateFrom` is set: v2 exits if the path is missing.

Immich keeps nothing on the local disk, so its pods can run on any node. Storage Box PVC `immich-storagebox` holds every media folder through `subPath` mounts (`apps/immich/server/api.yaml`): `/data/upload`, `/data/library`, `/data/thumbs`, `/data/encoded-video`, `/data/profile`, `/data/backups`, `/data/family` and `/external/family`. The machine-learning model cache is an `emptyDir` (10 Gi limit), downloaded again after a reschedule.

Thumbnails and transcoded videos therefore live on the Storage Box too: about 488 000 `preview`/`thumbnail` files, roughly 114 GiB. They are small files behind an SMB round trip, so anything that walks `/data/thumbs` pays ~36 ms per file — a full `find` there takes hours. Only `thumbs` is left out of the k8up backup (Immich regenerates it).

Storage Box PV `immich-storagebox` (`apps/immich/server/storagebox-pv.yaml`): sub-account `u619007-sub1` (`immich/`), managed by `infrastructure/configs/storagebox/immich.yaml` (credentials and `${immich_source}` in `flux-system/storagebox-immich-secret`).

Sorted photos are an Immich external library, import path `/external/family/library` (Immich rejects paths under its media root `/data`). Do not sort files already indexed by Immich via FileBrowser: move photos in `inbox` before scanning. Immich native upload folders (`/data/upload`, `/data/library`) are not exposed in FileBrowser.

### NAS archives (Immich external libraries)

The imported NAS photos live under `/nas` on the Storage Box (`archives/dsplay`, `archives/diskstation`). They are mounted **read-write** in `immich-server` at `/mnt/archives` and in FileBrowser at `/srv/nas` (source `NAS`) through PVC `immich-archives`, and read-only in `archive-index` through PVC `archive-index-archives` (sub-account `u619007-sub3`, base directory `nas/`, managed by `infrastructure/configs/storagebox/archives.yaml`, credentials and `${archives_source}` in `flux-system/storagebox-archives-secret`). Emptying the Immich trash, or deleting a file in drive, deletes the file on the Storage Box. Only `/nas/archives` is mounted (PV `volumeAttributes.subDir: archives`). Import paths: `/mnt/archives/dsplay` and `/mnt/archives/diskstation`. Backed up by k8up Schedule `archives-backup` to restic repo `k3s/archives`.

## Storage Box sub-accounts (tofu-controller)

All Hetzner Storage Box (`u619007`, ID `601280`) sub-accounts (`immich`, `backup`, `archives`, `vaultwarden`, `vikunja`, `gowa`) are managed via Flux `tofu-controller` (`infrastructure/controllers/tofu-controller/`) using the reusable OpenTofu module `infrastructure/tofu/storagebox-subaccount/` (`hcloud_storage_box_subaccount` + `random_password`). The Read & Write Hetzner API token lives in Infisical `infrastructure`/`prod`, path `/hetzner/tofu` (`HCLOUD_TOKEN`), synced to `flux-system/hetzner-tofu-token`.

Each `Terraform` CR under `infrastructure/configs/storagebox/` (`infra-storagebox` Flux Kustomization) carries its `import_id` (`601280/<subaccount_id>`) for disaster-recovery re-imports and writes its `username`, `password`, `server` and source outputs to a Secret in `flux-system` (`storagebox-<app>-secret`). App PVs mount with `dir_mode=0775` / `file_mode=0664` (so `k8up`, running as `uid 65532`, can read them), reference that Secret in `nodeStageSecretRef`, and inject the SMB source via Flux `postBuild.substituteFrom`. OpenTofu state lives in `flux-system` Secrets (`tfstate-default-storagebox-<app>`); on a full cluster rebuild, each CR automatically re-imports its existing sub-account and resets its password without touching data.

## Vaultwarden data

Vaultwarden keeps its database in CNPG (`postgres-cluster`). `/data` (`rsa_key.pem`, `attachments/`, `sends/`, `icon_cache/`) is PVC `vaultwarden-storagebox` on the Storage Box, provisioned by `infrastructure/configs/storagebox/vaultwarden.yaml` (base directory `vaultwarden`, SMB with `seal` and External Reachability, credentials in `flux-system/storagebox-vaultwarden-secret`).

## Vikunja files

Vikunja keeps its database in CNPG (`postgres-cluster`). `/app/vikunja/files` is PVC `vikunja-storagebox` on the Storage Box, provisioned by `infrastructure/configs/storagebox/vikunja.yaml` (base directory `vikunja`, SMB with `seal` and External Reachability, credentials in `flux-system/storagebox-vikunja-secret`).

## Old Contabo data backup

The Storage Box sub-account `u619007-sub2` (`backup/`, managed by `infrastructure/configs/storagebox/backup.yaml`, SFTP credentials in `flux-system/storagebox-backup-secret`) holds a restic repository over SFTP with `/root`, `/var/lib/rancher/k3s/storage` (old local-path PVC data) and `/opt/openclaw` (legacy OpenCLAW config) from `atlas` before its cleanup. It is not a system backup: the system is rebuilt from this repo. restic asks for the SFTP password and the repository password; without the repository password the backup cannot be decrypted.

```bash
REPO=sftp:u619007-sub2@u619007-sub2.your-storagebox.de:backups/contabo
restic -r $REPO snapshots
restic -r $REPO restore latest --target /tmp/restic-restore --include /opt/openclaw
```

## Authelia sessions

The `authelia_session` cookie is stored in Valkey (`authelia-valkey` in the `authelia` namespace), encrypted with `session-secret` from `/authelia`. A restart of Authelia keeps existing logins. Expiration, inactivity and remember-me still apply: Valkey holds each session until Authelia's own lifetime elapses.

Valkey persists an AOF on the PVC `authelia-valkey` (local-path, 1 Gi request, pinned to `zeus` (node `debian-16gb-hel1-2`) next to Authelia). The PVC is annotated `k8up.io/backup: "false"`: sessions are disposable, and reusable session tokens must not land on the NAS. `maxmemory` is 32mb with `noeviction`, so a full store refuses new writes instead of dropping logins. The password is Infisical path `/authelia/valkey`, key `password` (`openssl rand -hex 32`), synced to the Kubernetes secret `authelia-valkey`. Without that key, new pods stay unready and the previous Authelia pod keeps serving.

Rotating `password` or `session-secret` invalidates every session.

## Authelia OIDC

Authelia is the OIDC provider for Immich, Vikunja, Vulcain and Artifacts.

Vulcain runs beside `postgres-cluster` on `zeus`. Accounts and courses use the `vulcain` database; notes and conversations live on `vulcain-zeus`. Restore both with the same `/data` paths.
The `ca` entry in Infisical `/vulcain/db` is the public `ca.crt` from `cnpg-system/postgres-cluster-ca`. Refresh it when rotating the CNPG CA and restart Vulcain to reload the trust bundle.
Immich and Vikunja use `family_only`. Do **not** add ForwardAuth to these two apps.

For Vulcain-only access, add the user to `vulcain` in LLDAP. Other group memberships still grant their own permissions.
The `vulcain_access` OIDC policy accepts `vulcain` or `family`. Do **not** add ForwardAuth to Vulcain (it handles OIDC sign-in itself and exposes `/mcp` with bearer agent keys).

OIDC client registrations live in Git. The secrets below do not: create them in Infisical **before** Authelia syncs a new client, or Authelia will fail to start.

### 1. Create OIDC secrets in Infisical

In project `infrastructure`, environment `prod`, path `/authelia`, add:

| Key | Description |
|---|---|
| `ldap-bind-password` | Password of the LLDAP user `authelia`, member of `lldap_strict_readonly` only. Authelia binds with it; it never gets the LLDAP admin password |
| `oidc-hmac-secret` | Random 64+ char string (`authelia crypto rand --length 64 --charset rfc3986`) |
| `oidc-jwks-private-key` | RSA 2048 private key PEM (`openssl genrsa 2048`) |
| `immich-oidc-client-secret-hash` | pbkdf2 hash of the Immich client secret (for Authelia) |
| `vikunja-oidc-client-secret-hash` | pbkdf2 hash of the Vikunja client secret (for Authelia) |
| `vulcain-oidc-client-secret-hash` | PBKDF2 digest of Vulcain’s client secret |
| `artifacts-oidc-client-secret-hash` | PBKDF2 digest of Artifacts' OIDC client secret (`group:family`, PKCE S256; plaintext in `/artifacts` `oidc-client-secret`) |

Path `/vikunja`:

| Key | Description |
|---|---|
| `service-secret` | Random 32+ byte string (`openssl rand -base64 32`) |
| `oidc-client-secret` | Plaintext OAuth client secret (hash stored under `/authelia` as `vikunja-oidc-client-secret-hash`) |

Generate a client secret pair:

```bash
CLIENT_SECRET="$(openssl rand -base64 32)"
echo "Plaintext: $CLIENT_SECRET"
authelia crypto hash generate pbkdf2 --password "$CLIENT_SECRET"
```

Immich: store the plaintext in `/immich` as `oauth-client-secret` (injected into the Immich config file) and the hash in `/authelia` as `immich-oidc-client-secret-hash`. Authelia only reads the hash.  
Vikunja: store plaintext in `/vikunja` `oidc-client-secret` and the hash in `/authelia` `vikunja-oidc-client-secret-hash`.

Vulcain: `/vulcain` `oidc-client-secret` and `/authelia` `vulcain-oidc-client-secret-hash`. The confidential client uses PKCE S256, `client_secret_basic` and `https://vulcain.bapttf.com/auth/callback`. The `vulcain-oidc` service selects only `auth: oidc` pods and receives traffic directly from Traefik without ForwardAuth.

Authelia reads the hashes from the Infisical-managed `authelia-secrets` Kubernetes secret via the template filter.

### 2. Configure Immich OAuth (one-time admin setup)

In Immich admin → **Administration → OAuth**:

| Field | Value |
|---|---|
| Issuer URL | `https://auth.bapttf.com/.well-known/openid-configuration` |
| Client ID | `immich` |
| Client Secret | value from Infisical `/immich` `oauth-client-secret` |
| Scope | `openid profile email` |
| Auto Register | enabled |

Only lldap users in group `family` can authenticate via OAuth. Auto Register creates an Immich account on first login.

### 3. Verify

```bash
curl -s https://auth.bapttf.com/.well-known/openid-configuration | jq .
kubectl -n authelia logs deploy/authelia --tail=50
```

Test web login via the OAuth button on Immich, then test the mobile app (redirect URI `app.immich:///oauth-callback`).

Check ForwardAuth with `vulcain` as the only group (`one_factor` for Vulcain, `deny` for Drive):

```bash
for host in vulcain drive; do
  kubectl -n authelia exec deploy/authelia -- authelia access-control check-policy \
    --config /config/configuration.yml --url "https://$host.bapttf.com/" --username policy-test --groups vulcain
done
```

Test OIDC separately in a private window with a `vulcain`-only account: Vulcain should open, Immich and Vikunja should deny sign-in.

## Bifrost provider secrets

Bifrost loads provider API keys from the Kubernetes secret `bifrost-secret` in namespace `openclaw`, populated by the InfisicalSecret at path `/agents/bifrost` (project `infrastructure`, env `prod`). The deployment mounts all keys in this path via `envFrom`, so adding a new provider key only requires adding it to Infisical — no manifest change.

| Key | Description |
|---|---|
| `GOOGLE_API_KEY` | Google AI Studio API key (Gemini provider `gemini`) |
| `GROQ_API_KEY` | Groq API key (provider `groq`, whisper transcriptions) |
| `OPENCODE_GO_API_KEY_B` | OpenCode Go subscription API key, account B (https://opencode.ai/auth → Go). Backs two providers: `opencode-go` (OpenAI-compatible, models `glm-5.2`/`glm-5.1`/`glm-5`/`kimi-k2.7-code`/`kimi-k2.6`/`kimi-k2.5`/`deepseek-v4-pro`/`deepseek-v4-flash`/`mimo-v2.5`/`mimo-v2.5-pro`/`mimo-v2-pro`/`mimo-v2-omni`) and `opencode-go-anthropic` (Anthropic-compatible, models `minimax-m3`/`minimax-m2.7`/`minimax-m2.5`/`qwen3.7-max`/`qwen3.7-plus`/`qwen3.6-plus`/`qwen3.5-plus`). Same key used for both — Bifrost sends the right auth header per `base_provider_type`. |

The `opencode-go` provider rotates over `OPENCODE_GO_API_KEY_B`, `_R` and `_N` from `bifrost-secret-opencode` (`/agents/bifrost/opencode`). Keep the Infisical templates and deployments for Bifrost and `ai-usage-exporter` in sync with the provider keys.

`SUBSCRIPTION_ENDS` on `dashboard-infra` controls visibility and current prices, not routing. Retire an expired key from the provider, the two templates and their workloads; keep past invoices in the ledger.

The Bedrock provider (`bedrock` in `bifrost_config.json`) does not reference a key `value` — Bifrost's Bedrock provider resolves AWS credentials via the standard SDK chain (env vars / IAM), so the AWS credentials for Bedrock are also stored in this Infisical path under the conventional `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` names.

### Virtual keys

Every Bifrost client authenticates with its own virtual key (VK), so cost and tokens are attributed per caller. Prometheus scrapes `bifrost_cost_total`, `bifrost_input_tokens_total` and `bifrost_output_tokens_total` with the `virtual_key_name` label; `prometheus-longterm` keeps them for a year. The Bifrost log store (`logs.db`) is pod-local and lost on restart; Prometheus keeps the history.

| VK (`id`) | Used by | Access |
|---|---|---|
| `hermes-lea` | Hermes Lea | `bedrock`, `groq`; MCPs: `vikunja_rene`, `context7`, `gowa`, `ha_home`, `ha_eyg`, `kubernetes` (RO), `prometheus` (RO), `loki` (RO), `weather`, `osm`, `searxng`, `brave`, `immich_famille` (RO), `github_rene`, `google_rene`, `ssh_ha`, `ssh_ha_eyg`, `ssh_nas`, `talos_cdp` |
| `hermes-leo` | Hermes Leo | `gemini`, `groq`, `opencode-go`, `vercel` (DeepSeek V4.1 Flash); same MCPs as Lea, plus `google_leo` |
| `vulcain` | Vulcain | `gemini`, `groq`, `opencode-go`; MCPs: `context7`, `weather`, `osm`, `searxng`, `brave`, `seerr` |
| `some-roast` | Discord bot Some(roast) | `opencode-go` only |
| `ha-appart` | Alex's Home Assistant (`homeassistant-appart`) | `opencode-go` only |
| `ha-roquefort` | Roquefort Home Assistant (`homeassistant`) | `opencode-go` only |
| `openbot` | OpenBot (`openbot` namespace) | `opencode-go`, `helios`; same MCPs as `tailscale-baptiste` |
| `artifacts` | Artifacts (`artifacts` namespace, opt-in `window.ai`) | `opencode-go` (`deepseek-v4.1-flash` only); no MCPs |
| `grokbot-b` | Grok Bot (`tag:agents`), through the Tailscale ingress (`/mcp`) | no provider; MCPs: `tricount` (RO), `kubernetes` (RO), `prometheus` (RO), `loki` (RO), `stm_taxibus` |
| `tailscale-baptiste` | Baptiste's OpenCode, through the Tailscale ingress | `gemini`, `groq`, `opencode-go`, `helios`; MCPs: `tricount` (RO), `vikunja_baptiste`, `context7`, `gowa`, `ha_home`, `ha_eyg`, `ha_appart`, `kubernetes` (RO), `prometheus` (RO), `loki` (RO), `weather`, `osm`, `searxng`, `brave`, `immich_baptiste` (RO), `immich_famille` (RO), `github_baptiste`, `google_baptiste`, `ssh_ha`, `ssh_ha_eyg`, `ssh_nas`, `talos_cdp`, `stm_taxibus` |
| `tailscale-emma` | Emma's OpenCode (Mac), through the Tailscale ingress | same as `vulcain` |
| `tailscale-alex` | Alex, through the Tailscale ingress | `opencode-go`, `helios` |

Keys list their providers explicitly (deny by default): a provider added to `bifrost_config.json` later must be added to their `provider_configs` to be reachable.

Values live in Infisical `/agents/bifrost/virtual-keys` (keys `BIFROST_VK_<ID>`, value `sk-bf-<random>`). Bifrost loads the whole folder (`bifrost-secret-vk`, referenced as `env.BIFROST_VK_*` in `bifrost_config.json`). Each agent has its own InfisicalSecret on the same folder that templates only its key into `BIFROST_API_KEY`:

- Hermes: `api_key: ${BIFROST_API_KEY}` in `config.yaml` (Hermes expands `${VAR}`)
- Some(roast): `OPENAI_API_KEY` env var (`workloads/some-roast/deployment.yaml`)
- Vulcain: `llm.provider.apiKey: "${BIFROST_API_KEY}"` in `/data/.vulcain/config/config.json` on the PVC (pi expands `${VAR}`). Set once with `kubectl -n vulcain exec`, it is not in git
- OpenCode v2 (laptops): the key goes in the OpenCode credential store, not in `opencode.jsonc` (v2 ignores `settings.apiKey` and sends the stored credential, even an empty one). Replace the `bifrost` credential: `opencode auth export` → set `.value.key` on the `bifrost` entry → `opencode auth logout bifrost <id>` → `opencode auth import <file>` → `opencode reload` (the background service caches credentials and config)

Add a key: create `BIFROST_VK_<ID>` in Infisical (`echo "sk-bf-$(openssl rand -hex 24)"`), add the VK to `governance.virtual_keys`, push. Rotate: change the value in Infisical; the auto-reload annotation restarts Bifrost and the agent.

Bifrost's pricing catalog has no `opencode-go` models. `governance.pricing_overrides` sets one override per model (scope `provider`, `pattern` = model without the `opencode-go/` prefix) with the per-token prices from https://opencode.ai/docs/go ("Usage limits", the same for every plan). This is the API-equivalent price counted against the Go allowance, not money paid (the subscription is flat). Limits of the mapping:

- DeepSeek V4.1 Flash / V4 Pro use the Off-Peak price: Bifrost has no time-of-day pricing (Peak is 01:00-04:00 and 06:00-10:00 UTC on weekdays, 2x)
- Qwen3.7 Plus (> 256K) and MiniMax M3 (> 512K) are priced at their base tier: Bifrost tiers only exist above 100k/128k/200k/272k. Grok 4.7 (200k), GPT 6 / 5.6 Luna (272k) and Claude Haiku 5.5 (100k) have their tier
- Free models have no override (cost 0). A new Go model costs 0 until it gets an override

Regenerate when OpenCode changes the prices or the model list (`GET /v1/models?provider=opencode-go` lists the IDs).

The Bedrock provider has `prompt_cache.auto_inject`. Hermes sends no cache marker, and Bedrock caches nothing without one, so Bifrost marks the first cacheable block. That prefix is what stays stable across turns. A marker the client already sent is left untouched. The lifetime is Bedrock's default, five minutes. Claude models only: a model that cannot take a cache point is skipped.

`client.enforce_auth_on_inference` is on: an inference request without a valid VK gets `401`. Scripts and skills inside the agent pods must send `Authorization: Bearer $BIFROST_API_KEY`. `/metrics` stays open (`whitelisted_routes`), and `/api` uses the setup token, not a VK.

### Shared Camoufox display

`openclaw/camofox` uses one shared display. Before rollout set `VNC_PASSWORD` (8 random alphanumeric characters, unique to VNC) in Infisical `infrastructure/prod` at `/agents/camofox`. The `camofox-vnc` Secret must contain this key for the pod to start. Restart the deployment after rotation.

Open a tab through the `camofox` MCP client, then run `kubectl -n openclaw port-forward --address 127.0.0.1 deployment/camofox 6080:6080` and open `http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale`. Stop forwarding with Ctrl+C when done. Neither VNC port is exposed by a Service or Ingress.

Closing noVNC does not sign out. All clients share the display; only use accounts intended for shared access. Browser, session and tab idle timeouts are 30 minutes. The tab timer tracks tool calls, not noVNC input. The persistence plugin saves site state by user ID on graceful session close or shutdown to `camofox-profiles`, not live tabs. Crashes and site expiry can require signing in again. `camofox-ca` has a separate browser and no VNC.

The shared server uses a 512 MiB Node old-space limit inside the 3 GiB container. Check `/health` for `memory.heapUsedMb` (Node) and `memory.cgroup.usedMb` (whole container). The 2400 MiB browser RSS watchdog is independent of the Node heap.

### MCP gateway

Clients use Bifrost `/mcp` with their [virtual key](#virtual-keys). `/v1/mcp` is the separate administration endpoint, blocked on the Tailscale ingress.
In `apps/agents/bifrost/bifrost_config.json`, `mcp.client_configs` lists upstream servers and tools; `governance.virtual_keys[].mcp_configs` grants a subset to each client.
Automatic tool injection into inference requests is off. All MCP servers except `context7` use Bifrost Code Mode (`is_code_mode_client: true`) so clients discover and call them through four meta-tools without bloating context windows. Hermes Léo and Léa discover tools directly through `mcp_servers.bifrost` using their existing `BIFROST_API_KEY`.

Native and remote MCP upstreams:

| Bifrost client | Upstream | Infisical | Notes |
|---|---|---|---|
| `vikunja_baptiste` | `http://vikunja.vikunja.svc.cluster.local:3456/api/v2/mcp` | `/agents/bifrost/mcp/vikunja` (`VIKUNJA_MCP_TOKEN_BAPTISTE`) | Full Vikunja MCP (27 tools, Code Mode); Baptiste only |
| `vikunja_rene` | `http://vikunja.vikunja.svc.cluster.local:3456/api/v2/mcp` | `/agents/bifrost/mcp/vikunja` (`VIKUNJA_MCP_TOKEN_RENE`) | Full Vikunja MCP (27 tools, Code Mode); shared by Léo & Léa |
| `context7` | `https://mcp.context7.com/mcp` | none | Public docs lookup (`resolve-library-id`, `query-docs`) |
| `gowa` | `http://gowa.gowa.svc.cluster.local:3000/mcp` | none | Built-in GOWA MCP (all 8 tools) |
| `ha_home` | `http://ha.ha.svc.cluster.local:8123/api/mcp` | `/agents/bifrost/mcp/homeassistant` (`HA_HOME_TOKEN`) | Via Tailscale egress `ha` (full, Code Mode) |
| `ha_eyg` | `http://ha-eyg.ha-eyg.svc.cluster.local:8123/api/mcp` | `/agents/bifrost/mcp/homeassistant` (`HA_EYG_TOKEN`) | Via Tailscale egress `ha-eyg` (full, Code Mode) |
| `ha_appart` | `http://ha-appart.alex-site.svc.cluster.local:8123/api/mcp` | `/agents/bifrost/mcp/homeassistant` (`HA_APPART_TOKEN`) | Via Tailscale egress `ha-appart` (full, Code Mode); Baptiste only |
| `github_baptiste` | `https://api.githubcopilot.com/mcp/x/all` | `/agents/bifrost/mcp/github` (`GITHUB_MCP_TOKEN_BAPTISTE`) | Official remote GitHub MCP, all toolsets (Code Mode); Baptiste only |
| `github_rene` | `https://api.githubcopilot.com/mcp/x/all` | `/agents/bifrost/mcp/github` (`GITHUB_MCP_TOKEN_RENE`) | Official remote GitHub MCP, all toolsets (Code Mode, `rjullien` token); Léo & Léa |

Flux reconciles standalone servers together from `apps/mcps/`. Each serves Streamable HTTP at `http://<name>.mcps.svc.cluster.local:8080/mcp`.
The shared NetworkPolicy admits only Bifrost on TCP 8080 and allows DNS egress. Each server declares its additional egress and its own InfisicalSecret.

| Server | Infisical | Additional egress |
|---|---|---|
| `tricount` | `/mcps/tricount`, one `TRICOUNT_<ALIAS>` per Tricount | Public IPv4 HTTPS |
| `brave` | `/mcps/brave` (`BRAVE_API_KEY`) | Public IPv4 HTTPS (Brave Search API) |
| `google-baptiste` | `/mcps/google` (`GOOGLE_*_BAPTISTE`, Gmail/Calendar/Tasks/Drive RO/Contacts RO) | Public IPv4 HTTPS (Google APIs) |
| `google-rene` | `/mcps/google` (`GOOGLE_*_RENE`, Gmail/Calendar/Tasks/Drive RO/Contacts RO) | Public IPv4 HTTPS (Google APIs) |
| `google-leo` | `/mcps/google` (`GOOGLE_*_LEO`, Gmail/Calendar/Tasks/Drive RO/Contacts RO) | Public IPv4 HTTPS (Google APIs) |
| `kubernetes` | none (SA `kubernetes-mcp` bound to `agents-readonly`) | Kubernetes API server (`100.127.213.54:6443`, `10.43.0.1:443`) |
| `prometheus` | none | `monitoring` Prometheus (`9090`) |
| `loki` | none | `monitoring` Loki (`3100`) |
| `osm` | none | Public IPv4 HTTPS (Nominatim & Overpass) |
| `weather` | none | Public IPv4 HTTPS (Open-Meteo) |
| `searxng` | `/mcps/searxng` (`SEARXNG_MCP_TOKEN`, shared with Bifrost) | `openclaw` SearXNG (`8080`) + public IPv4 HTTP/HTTPS |
| `ssh-ha` | `/mcps/ssh` (`SSH_MCP_TOKEN_HA`, `SSH_KEY_MAIN`, `SSH_CONFIG_HA`) + Tailscale sidecar (`tag:agents`) | Tailscale control plane / DERP (443) & WireGuard UDP |
| `ssh-ha-eyg` | `/mcps/ssh` (`SSH_MCP_TOKEN_HA_EYG`, `SSH_KEY_EYG`, `SSH_CONFIG_HA_EYG`) + Tailscale sidecar (`tag:agents`) | Tailscale control plane / DERP (443) & WireGuard UDP |
| `ssh-nas` | `/mcps/ssh` (`SSH_MCP_TOKEN_NAS`, `SSH_KEY_MAIN`, `SSH_CONFIG_NAS`) + Tailscale sidecar (`tag:agents`) | Tailscale control plane / DERP (443) & WireGuard UDP |
| `talos-cdp` | Tailscale sidecar (`tag:agents`, `/agents/hermes-leo/tailscale`) | Tailscale control plane / DERP (443) & WireGuard UDP (`talos` CDP) |
| `immich-baptiste` | `/mcps/immich` (`IMMICH_API_KEY_BAPTISTE`) | `immich` server (`2283`) |
| `immich-famille` | `/mcps/immich` (`IMMICH_API_KEY_FAMILLE`) | `immich` server (`2283`) |
| `stm-taxibus` | `/mcps/stm-taxibus` (`STM_EMAIL`, `STM_PASSWORD`, `STM_MORNING_*`, `STM_EVENING_*`) | Public IPv4 HTTPS (`taxicollectif.stm.info`) |

### Bifrost routing weights

The `bifrost-weights` sidecar observes the routing weight of each OpenCode Go key on the provider console and exposes the last values it actually read on `:9091/metrics` (`/healthz` for probes). The series are `bifrost_provider_key_weight{provider,subscription,key}`, `bifrost_weight_sidecar_observation_success` and `bifrost_weight_sidecar_last_observation_timestamp_seconds`; Prometheus scrapes them every 30s through the `weights-metrics` port of the `bifrost` Service, and the NetworkPolicy only admits the `monitoring/prometheus` pods on that port. A weight of `0` is a valid value (the key is observed but carries no traffic), not a missing sample: absence of a series or a stale observation timestamp means the sidecar could not read the console. The `dashboard-infra` subscriptions view joins these series to the OpenCode subscription data by normalizing the sidecar's `provider="opencode-go"` to the exporter's `provider="opencode"` and comparing the subscription name case-insensitively.

### Hermes Leo usage per user

Bifrost only sees one VK per agent. The `usage-exporter` sidecar of `hermes-leo` (`workloads/agents/hermes/leo/usage-exporter.py`, stdlib Python) reads the Hermes `state.db` on the PVC read-only at every scrape and exposes `hermes_sessions_total`, `hermes_tokens_total{type=input|output|cache_read|cache_write|reasoning}` and `hermes_cost_usd_total` on port `9464`. The same scrape also exposes `hermes_window_cost_usd`, `hermes_window_tokens` and `hermes_window_sessions` for `window` `1m`, `3m`, `6m` and `1y`: the part of each session that falls in that span (1st of the month, Europe/Paris). A session crossing the boundary is split by time. Tokens and cost also carry `provider` and `model`, from `session_model_usage` (the route that served the tokens). A model stored as `opencode-go/deepseek-v4-flash` is split into those two labels; otherwise the billing provider is kept, except the Hermes profile name `custom`. `hermes_sessions_total` without provider and model counts every session once; with them, it counts sessions that used that route. Sub-agent sessions count for the user of their root session. Cost is `actual_cost_usd + estimated_cost_usd`: the columns are disjoint, and a stored 0 must not hide the other. Opus 5.5 (`us.anthropic.claude-opus-5-5`) is priced from the Bedrock US catalogue ($4.40 / $22 per million), and `deepseek-v4-flash-vision-exp` from the OpenCode Go list ($0.15 / $0.60 per million), because the custom Bifrost route stores no cost. If the per-model table is missing or empty, the session row is used instead (the model the session ended on).

The `user` label is the latest sender display name Hermes stored for that user (`origin_json.user_name` in `state.db`, e.g. the Telegram name), else `<source>:<user_id>`. The exporter reads nothing else from the PVC, and no name or ID is in this repo (it is public). Telegram sessions recorded before Hermes stored the sender show as `inconnu`, cron/API sessions as `aucun`. The counters are recomputed from `state.db`, so pruning sessions (`sessions.auto_prune`, off) would lower them.

### OpenCode Go session headers

OpenCode Go requires `x-opencode-session` (sticky upstream + prompt cache). Bifrost v2.0.0 drops the organic header and only forwards `x-bf-eh-*`. Do **not** add custom code to OpenAI-compat clients to send a per-conversation ID: keep the OpenAI abstraction, with a default session on the gateway and optional per-agent overrides. Hermes supports it natively through config (`session_affinity_header`), so it is used for Leo.

| Who | Session | Where |
|---|---|---|
| Default (curl, any OpenAI-compat app) | `ses_bifrost_default_YYYYMMDD` | `workloads/agents/bifrost/bifrost_config.json` → `providers.opencode-go.network_config.extra_headers.x-opencode-session` |
| Hermes Leo | per conversation (Hermes conversation root id) | `workloads/agents/hermes/leo/config.yaml` → `providers.bifrost.session_affinity_header: x-bf-eh-x-opencode-session`. No static ID: a bad pin only affects one conversation, `/new` starts a fresh one. Auxiliary calls (vision, compression, titles) reuse the conversation key |
| Hermes Lea | `ses_hermeslea_YYYYMMDD` | `workloads/agents/hermes/lea/config.yaml` (same keys) |

`x-bf-eh-x-opencode-session` from a client **overrides** the Bifrost default. A bare `x-opencode-session` from a client is dropped; that caller falls back to the default. Never reuse a dead ID (`ses_hermesleo` is pinned to a dead `blackbox-dsv4flash` upstream).

Symptom that the pin is dead: `Error from provider (Console Go): Upstream request failed: [server_error] Upstream response was not valid JSON` (often HTTP 530 on the OpenCode side). Confirm with a **fresh** session before rotating:

```bash
KEY=$(kubectl get secret -n openclaw bifrost-secret-vk -o jsonpath='{.data.BIFROST_VK_TAILSCALE_BAPTISTE}' | base64 -d)
# Fresh ID works → the stuck session is the problem, not the keys/models
curl -skS -m 45 -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -H "x-bf-eh-x-opencode-session: ses_diag_$(date +%Y%m%dT%H%M%S)" \
  https://bifrost.tail4c7c90.ts.net/v1/chat/completions \
  -d '{"model":"opencode-go/deepseek-v4-flash","messages":[{"role":"user","content":"pong"}],"max_tokens":8}'
```

Then bump **only** the stuck ID (`ses_<name>_YYYYMMDDTHHMMSS`) and push. Hashed ConfigMaps restart the touched workload (Hermes init copies `config.yaml` onto the PVC at pod start). Bifrost SQLite is pod-local: a live `PUT /api/providers/opencode-go` unsticks the default immediately, but git must follow or the next Bifrost restart reloads the old ID. Rotating the default does not affect Hermes overrides; rotating a Hermes ID does not bounce the other agents.
