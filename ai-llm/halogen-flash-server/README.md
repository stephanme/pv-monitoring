# Halogen Flash Server

Serves two Qwen checkpoints on pc02's AMD Strix Halo iGPU (gfx1151) via
[halogen-flash-server](https://github.com/peonist-ai/halogen-flash-server),
one Deployment per model:

| Deployment                  | checkpoint                      | model id                     | memory request |
|-----------------------------|---------------------------------|------------------------------|----------------|
| `halogen-qwen38-flash-next` | `qwen38-flash-next-v2.hgn`      | `halogen-qwen3.8-flash-next` | 100Gi          |
| `halogen-qwen4-35b-a3b`     | `qwen4-35b-a3b-ht4.hgn` (4-bit) | `halogen-qwen4-35b-a3b`      | 40Gi           |

The model id is the `HALOGEN_MODEL_ID` label (the server's default per
checkpoint family, listed at `/v1/models`); neither Deployment overrides it.

**Note: Manual start required** — only one model is meant to run at a time
(100 Gi + 40 Gi memory requests). Each Deployment has its own Service
(`halogen-qwen38-flash-next`, `halogen-qwen4-35b-a3b`) used by the agentgateway
proxy in `ai`; the shared Service + http://halogen.fritz.box are kept for the
migration. Requires that `k3s-agent` service is
running on pc02. Then scale one of the Deployments to 1 replica:

```
kubectl scale deployment halogen-qwen4-35b-a3b --replicas=1
# or
kubectl scale deployment halogen-qwen38-flash-next --replicas=1
```

- http://halogen.fritz.box — OpenAI-compatible API (`/v1/chat/completions`,
  `/v1/completions`, `/v1/responses`, `/v1/messages`), no auth, LAN-only
- upstream: <https://github.com/peonist-ai/halogen-flash-server> (its `docs/`
  tree is the reference for every `HALOGEN_*` flag)

## Deployment

Kustomize overlay in this directory, applied by [deploy.sh](./deploy.sh)
(through `ai-llm/deploy.sh`). The image tag is pinned in
[kustomization.yaml](./kustomization.yaml); Renovate bumps it there.

Each Deployment in [deployment.yaml](./deployment.yaml) carries only what is
model-specific — name, `HALOGEN_CHECKPOINT`, memory request and model
hostPath; the pod spec the two share lives once in
[deployment-common.yaml](./deployment-common.yaml), which the kustomization
patches onto both Deployments.

The pod runs the image's default mode `all`: one container with the engine
(binds `127.0.0.1:8730` inside the pod — its token protocol has no auth, so
it is never published) and the API front end (binds all interfaces on 8731,
the only port the Service and the IngressRoute expose).

## pc02 is a temporary agent node

The deployment is pinned with `nodeSelector: kubernetes.io/hostname: pc02`
(the only node with the Strix Halo GPU and the model files). pc02 joins the
cluster only when its `k3s-agent` service runs, and that service is
`disabled` on the host: starting it is a manual step (`ssh pc02` then
`sudo systemctl start k3s-agent`), it does not happen at boot or on its own.
While pc02 is away the pod stays `Pending` — that is expected, not a
failure. The commented-out
`temporary=pc02:NoSchedule` taint in pc02's `/etc/rancher/k3s/config.yaml`
is deliberately not tolerated: if it is ever enabled, the pod should go
Pending like everything else.

## Host prerequisites on pc02

- Model files (read-only hostPath mounts, the same directories the
  `~/models/*` symlinks point to): `/var/lib/lemonade/user-models/` with one
  directory per model — `halogen-qwen3.8-flash-next/` and
  `halogen-qwen4-35b-a3b/` — each with the checkpoint, its ngram lookup
  table, the draft heads and the vision tower beside it (the engine finds
  the companions by filename; only the qwen4 Deployment enables the tower,
  with `HALOGEN_VISION_TOWER=1`). Plus `tokenizer/` (mounted at `/tokenizer`,
  the image's `HALOGEN_TOKENIZER`).
- GPU devices are passed in as hostPath mounts (`/dev/kfd`, `/dev/dri`);
  the container runs as root, so no render/video group mapping is needed.
  The mounts only make the nodes visible — the access grant itself is
  `privileged: true` (see "Settings that are easy to break").

## Settings that are easy to break

- `privileged: true` is load-bearing for the GPU and stays: the hostPath
  mounts only make `/dev/kfd` and `/dev/dri` visible — on cgroup v2
  (pc02's Ubuntu) the container's device access is an eBPF filter that
  denies everything off runc's default allowlist, whatever the file mode,
  uid or capabilities (an unprivileged `open()` of `/dev/kfd` fails
  `EPERM` even as root). No capability substitutes and Kubernetes has no
  per-container `devices:` field; the only alternative, an AMD GPU device
  plugin, would run a privileged DaemonSet instead — the same privilege,
  more machinery, on a one-GPU node. It also supplies the `IPC_LOCK`
  capability the memlock note below needs.
- `hostIPC: true` is load-bearing: without the host IPC namespace the ROCm
  runtime dies during startup and no `shm_size` substitutes.
- `IPC_LOCK` capability: the k3s agent unit caps `RLIMIT_MEMLOCK` at 8 MiB
  and the engine pins large regions of weights (tens of GiB; the podman run
  needed `--ulimit memlock=-1:-1` for the same reason).
- No memory limit on purpose: a cgroup limit would OOM-kill the engine
  mid-load; the requests (40Gi / 100Gi) only guide scheduling on this
  dedicated node.
- Probes: the API binds only once the engine is ready (cold load takes
  minutes), and `/health` waits up to 30 s for the engine's PONG — hence the
  35 s probe timeouts and the 20 min startup window (the same figures the
  upstream compose file uses).
- `HALOGEN_TEMPERATURE` / `HALOGEN_TOP_P` / `HALOGEN_TOP_K` are the request
  defaults for clients that send none.

## Upgrades

Bump `newTag` in [kustomization.yaml](./kustomization.yaml) (Renovate opens
the PR). Before merging a bump, check the upstream CHANGELOG: newer images
can require different companion files in the model directories (e.g. 0.24.0
uses a 5-bit `ht5` checkpoint option and a different block drafter than the
`qwen4-35b-a3b-dflash2-mixed.hgn` the qwen4 model directory on pc02
carries).

## Monitoring

The API serves Prometheus metrics at `/metrics` (port 8731) and a status
page at `/health`. There is no ScrapeConfig yet.