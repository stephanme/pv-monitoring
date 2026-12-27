# agentgateway

[agentgateway](https://agentgateway.dev) — Rust LLM/AI gateway (Linux Foundation
project, Apache-2.0). Single OpenAI-compatible endpoint for the local
halogen-flash-server models and external OpenRouter models, plus built-in UI
and Prometheus metrics. No database.

- http://llm.fritz.box — `/v1/chat/completions` etc. + UI at `/ui`
- LAN-only, no auth (like the other `*.fritz.box` services)

## Models served (config.yaml)

| model name                  | upstream                                              |
|-----------------------------|-------------------------------------------------------|
| `halogen-qwen3.8-flash-next`| `halogen-qwen38-flash-next` Service in `ai-llm` (8731) |
| `halogen-qwen4-35b-a3b`     | `halogen-qwen4-35b-a3b` Service in `ai-llm` (8731)     |
| `openrouter/nvidia/nemotron-3-ultra-550b-a55b:free` | OpenRouter, `openrouter/` prefix stripped, key from Secret |
| `openrouter/nvidia/nemotron-3.5-super-vl:free`      | OpenRouter, `openrouter/` prefix stripped, key from Secret |

OpenRouter models are listed explicitly, not via an `openrouter/*` wildcard:
only configured models are reachable (everything else is `model_not_found`),
and they then show up in `/v1/models`. A wildcard would not expand anyway (the
built-in model catalog has no openrouter entries), and a model-level CEL rule
restricting to `:free` would fail closed on `GET /v1/models` (no request body
to bind `llmRequest`) and hide the models from discovery. When OpenRouter
deprecates or renames a free model, update this list and redeploy.

Per-model Services mean the proxy addresses each Deployment directly; both
models could technically serve at once now (RAM permitting, see
`ai-llm/halogen-flash-server/README.md`). Clients must still scale/start the
local model themselves; the proxy does not manage it. Fallback local→OpenRouter
would be a later extension.

## Layout

Plain kustomize manifests **borrowed from the upstream standalone Helm chart**
(`controller/install/helm/agentgateway-standalone` in the agentgateway repo —
compare when upgrading): Deployment probes/security context, config layout
(`config.storage.mode: file`), monitoring (as a ServiceMonitor instead of the
chart's PodMonitor). Not deployed as a Helm chart.

- `config.yaml` → hash-named ConfigMap, mounted read-only → UI is read-only,
  config changes go through this file + redeploy (also rolls the pod).
  `deploy.sh` applies with `--prune --prune-allowlist=core/v1/ConfigMap` (same
  pattern as `homeassistant/mqtt-exporter/deploy.sh`), so stale hash-named
  ConfigMaps from previous config edits are deleted on each redeploy.
- `secrets.yaml` (gitignored, from template) → env `OPENROUTER_API_KEY` and
  `SESSION_KEY` (32 hex bytes, `openssl rand -hex 32`). `SESSION_KEY` is
  required: in `file` storage mode agentgateway otherwise generates a session
  key at startup and tries to write it back into the read-only config
  ConfigMap (`failed to write generated session key`, Read-only file system).
- `servicemonitor.yaml` → scraped by kube-prometheus-stack (`release: prometheus`).
  Grafana: the upstream dashboard JSON (`files/agentgateway-dashboard.json` in the chart,
  vendored from the deployed tag) is imported as a `grafana_dashboard` ConfigMap in
  [agentgateway-grafana.yaml](./agentgateway-grafana.yaml).

## Upgrading

Bump `newTag` in `kustomization.yaml` (tags are `v`-prefixed on ghcr; Renovate
bumps the kustomize `images:` entry). Check
[releases](https://github.com/agentgateway/agentgateway/releases) — the
standalone config schema occasionally moves between minor versions, so diff
the chart templates above on larger jumps. Known moves: v1.8 dropped
`params.baseUrl` inside `custom.formats[]` (that object is now `{type, path}`
only); the base URL lives in provider/model-level `params` (`LocalLLMParams`).
Validate a config before deploying:
`uvx check-jsonschema --schemafile <(curl -sL https://raw.githubusercontent.com/agentgateway/agentgateway/<tag>/schema/config.json) config.yaml`.
