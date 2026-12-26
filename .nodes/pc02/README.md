# pc02 — graceful k3s node shutdown

pc02 is a temporary k3s **agent** node (see root [README](../../README.md), "k3s Agent"):
powered on when AI workloads are needed, powered off from **Home Assistant** via a dedicated
power-off user (`ssh` → `sudo systemctl poweroff` or equivalent). `k3s-agent.service` is
enabled, so the node re-registers itself when the box boots.

Without cleanup, every power-off leaves the Node object NotReady → `KubeNodeNotReady`,
`TargetDown` for pc02's kubelet/node-exporter targets, `LonghornNodeDown` (pc02 is a diskless
Longhorn node that Longhorn keeps counting while its CR lingers), and the `k3s-agent`
**UpgradePlan** stalls/fails on the next k3s bump (it selects all non-control-plane nodes).

These hooks make a power-off alert-free: cordon + drain, stop k3s, then **delete the Node
object and the Longhorn node CR** — the kubelet and the local longhorn-manager are gone, so
nothing re-registers them and the node simply does not exist while the box is off. Bring-up
needs nothing: the enabled k3s-agent re-joins, NFD re-labels the node, DaemonSets schedule,
longhorn-manager re-registers the Longhorn node; scale the two pinned AI deployments back
manually as usual.

## How it works (variant: trigger-agnostic systemd hooks)

Home Assistant keeps doing exactly what it does today — **no HA change is needed**. A plain
`poweroff` stops `k3s-agent.service` like any unit, and a drop-in on that unit carries the
cleanup:

```
systemctl poweroff (from HA over ssh)
 └─ k3s-agent stop
     ├─ ExecStopPre  = pc02-drain     # kubelet still alive → cordon + evict pods
     ├─ k3s SIGTERM                    # kubelet shutdownGracePeriod (30s/10s, kubelet-config)
     └─ ExecStopPost = pc02-delnode   # kubelet + longhorn-manager gone → delete Node object
                                       # and Longhorn node CR (safe, nothing re-registers)
```

Both scripts start with `pc02-off-gate`, which exits non-zero unless
`systemctl is-system-running` reports `stopping`. That is the gate distinguishing a real
power-off/reboot from a plain `systemctl stop/restart k3s-agent` — the **system-upgrade
controller does the latter during every k3s bump**, and must not drain or delete the node
object mid-upgrade. Both hooks also end in `|| true` / `exit 0`: if the API is unreachable,
poweroff always continues (worst case = old behavior, node goes NotReady).

Nothing about pc02 is lost by deleting the node: it carries no custom labels/taints, no
Longhorn disks and no attached volumes, so a fresh Node object on boot loses nothing. The
Longhorn node CR works the same way: deleting it is safe exactly because pc02 has no replicas
(Longhorn's node controller removes the finalizer), and longhorn-manager recreates it when
pc02 boots — this is what keeps `LonghornNodeDown` silent while the box is off.
The long-term Prometheus already excludes pc02 from the federated node series
(`monitoring/prometheus/prometheus-lt.yaml`), so the LT `ScrapeError` threshold is unaffected.

## Files

```
.nodes/
  cluster/                     shared cluster-side RBAC (reusable for future temporary agents)
    deploy.sh                  one-time: kubectl apply the RBAC
    rbac.yaml                  agent-node-cleanup SA + ClusterRole/Binding + token Secret
  pc02/                        pc02-specific hooks + installer
    .gitignore                 keeps the generated kubeconfig out of git
```

| File | Lives on | Purpose |
|---|---|---|
| `../cluster/deploy.sh` | admin machine | one-time cluster setup of the RBAC (`agent-node-cleanup`) |
| `install.sh` | admin machine | builds the token kubeconfig, tars all files to a staging dir on pc02 (plain ssh), runs `install-remote.sh` via one `ssh -t` sudo, removes staging |
| `install-remote.sh` | copied to pc02, run there as root | installs scripts/drop-in/kubeconfig with final modes, kubectl if missing, `daemon-reload`, smoke test |
| `pc02-off-gate` | pc02 `/usr/local/bin` | gate: exit 0 only while the system is `stopping` |
| `pc02-drain` | pc02 `/usr/local/bin` | `ExecStopPre`: cordon + drain (daemonsets ignored) |
| `pc02-delnode` | pc02 `/usr/local/bin` | `ExecStopPost`: `kubectl delete node pc02` + delete Longhorn node CR |
| `k3s-agent.service.d/cleanup.conf` | pc02 `/etc/systemd/system/k3s-agent.service.d/` | drop-in with `TimeoutStopSec=180` + the two hooks |
| `agent-node-cleanup.kubeconfig` | generated, gitignored | token-only kubeconfig (SA token ⇒ never commit), copied to pc02 `/root/.kube/` |

The SA/RBAC is deliberately named `agent-node-cleanup` (not pc02-specific): additional
temporary agent nodes reuse the same ServiceAccount and kubeconfig, they only need their own
`<node>/` folder with the three scripts (adapted `NODE=`) and the drop-in.

The hooks deliberately use `ExecStopPre`/`ExecStopPost`, **not** `ExecStop` — overriding
`ExecStop` would replace the SIGTERM path and break the kubelet's graceful shutdown.

## Install

```bash
cd .nodes/cluster && ./deploy.sh    # once per cluster: applies the RBAC
cd ../pc02 && ./install.sh          # = build kubeconfig + copy to pc02 (ssh + sudo) + daemon-reload
```

`install.sh` assumes `cluster/deploy.sh` has been run and only reads the token back. pc02 has
no root login, so the flow is: files are tar-staged into `~/.pc02-install-staging` with plain
ssh (kubeconfig keeps mode 0600, readable only by you), then **one** `ssh -t` + `sudo`
call runs `install-remote.sh` - exactly one sudo password prompt for the whole install
(plain `ssh` has no tty and `sudo` refuses to authenticate without one). `install-remote.sh`
installs everything to its final locations/modes (`/root/.kube/agent-node-cleanup.kubeconfig`
ends up root-owned, 0600), installs a linux/amd64 `kubectl` if none exists (agent nodes don't
ship one) and finishes with `daemon-reload` + smoke test. Security note: root executes a
script from your user-writable staging dir - acceptable since your sudo already grants
full root.

**Idempotent**: every remote write is an overwrite (`install -m ... /dev/stdin`), the kubeconfig
is regenerated from the current token, `daemon-reload` is safe - so to roll out a script or
drop-in change, just edit and re-run `./install.sh` (while pc02 is on; after a `daemon-reload`
the next stop of the unit uses the new hooks). `cluster/deploy.sh` likewise is plain
`kubectl apply`.

### Verify

```bash
# hooks registered:
ssh pc02 'systemctl show k3s-agent -p ExecStopPre -p ExecStopPost -p TimeoutStopSec'
# kubeconfig + RBAC:
ssh pc02 'sudo KUBECONFIG=/root/.kube/agent-node-cleanup.kubeconfig kubectl get node pc02'
# gate is inert during normal operation:
ssh pc02 '/usr/local/bin/pc02-off-gate; echo $?'   # must print 1
# full end-to-end: power off from HA, then
kubectl get node pc02                                    # NotFound, no NotReady window, no alerts
kubectl -n longhorn-system get nodes.longhorn.io pc02   # NotFound (reappears on boot)
```

`systemctl stop k3s-agent` on a *running* system must leave the node intact (gate blocks both
hooks) — that is the k3s-upgrade code path and is the main regression to check.

## Caveats

- **Reboot also triggers cleanup** (`is-system-running` is `stopping` for reboot too). Harmless
  here: the node re-registers seconds later. If that ever becomes annoying, extend the gate
  with a marker file written by a shutdown-only wrapper.
- **Hard power loss / plug pull**: no hooks run, node lingers NotReady (and its Longhorn node CR
  stays, so `LonghornNodeDown` fires after 5 min) and alerts fire. That is accepted — an
  unplanned outage *should* page. Recovery of the Longhorn CR alert without power: 
  `kubectl -n longhorn-system delete nodes.longhorn.io pc02`.
- **UpgradePlan note**: while pc02 is off and its node object is deleted, the `k3s-agent` plan
  simply has no node to upgrade — nothing to do. When pc02 is *on*, normal upgrade flow applies
  and the gate keeps these hooks out of it.
- RBAC token Secrets of type `kubernetes.io/service-account-token` are never rotated by k3s;
  if the cluster join/bearer tokens are ever rebuilt, re-run `../cluster/deploy.sh`
  and then `./install.sh`.
