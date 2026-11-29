# kube-system shared resources

Resources for the cluster infrastructure: MetalLB, Traefik, dnsmasq,
node-feature-discovery, descheduler, [Headlamp](./headlamp/README.md) - and the OIDC
client the kube-apiserver uses to accept **Pocket ID logins**, which Headlamp and the
[Traefik dashboard](#traefik-dashboard-pocket-id-sso) also log in with.

`deploy.sh` applies the files in this directory first (Secret, Certificate, RBAC), then the
sub-directory scripts. There is no `namespace.yaml` here (and none for `default/`): kube-system
is created by k3s itself, so every namespaced manifest in this directory states
`namespace: kube-system` explicitly instead.

## Pocket ID login for the Kubernetes API

One Pocket ID OIDC client serves the whole Kubernetes API. Headlamp only *refers* to it to
get tokens; the kube-apiserver decides who is who. That means one place to change
(`/etc/rancher/k3s/config.yaml`) if another consumer shows up later (kubectl/kubelogin,
a second dashboard, ...).

```
browser -> Headlamp -> Pocket ID (passkey) -> id_token
                                                 |
   Headlamp proxies the id_token to kube-apiserver -> iss + aud + claims checked
                                                 |
                       RBAC: Group "oidc:admins" -> ClusterRole cluster-admin
```

Because OIDC is only *added* to the authentication chain, nothing else changes:

- **kubeconfig keeps working.** The client certificates in `/etc/rancher/k3s/k3s.yaml`
  (and every copy of it on a workstation) are still accepted verbatim. OIDC never replaces
  client-certificate or service-account authentication.
- **Headlamp keeps the "paste token" field** (we deliberately do not enable
  `oidc-auto-login`), so the break-glass login with
  `kubectl -n kube-system get secret headlamp-sa-token -o jsonpath='{.data.token}' | base64 -d`
  still works when Pocket ID is down. That service account is cluster-admin
  (`headlamp-admin` ClusterRoleBinding).
- **The plain-http URL stays**: http://headlamp.fritz.box (see
  [headlamp/README.md](./headlamp/README.md)).

### Rollout order

1. Create the Pocket ID client (below) and put its id/secret in `secrets.yaml`.
2. `./kube-system/deploy.sh` - Secret + Certificate + RBAC first, then the apps including
   [Headlamp](./headlamp/README.md). Wait until the Certificate is Ready (~5 min DNS-01).
   Headlamp already shows the OIDC sign-in button now, but the cluster still rejects the
   token - that is expected until step 3.
3. The `kube-apiserver-arg` flags on the nodes, one server at a time (below).
4. Verify: OIDC login in Headlamp, `kubectl get nodes` with the kubeconfig, and the
   `headlamp-sa-token` break-glass login.
5. Then the Pocket ID outage test (below) on one node.

Rollback at any point: delete the `oidc-*` lines on the nodes and/or revert the Headlamp
`env:` block. Neither the kubeconfig nor the service-account break-glass login is ever
affected.

### Pocket ID setup (one time, https://pocketid.stephanme.de)

1. **User Groups**: the group `admins` is used for cluster-admin, other groups get
   no cluster access at all.
2. **OIDC Clients -> Add OIDC Client**, name `Kubernetes API (k3s)`:
   - confidential client (Headlamp sends a client secret),
   - callback URL, exactly: `https://headlamp.stephanme.de/oidc-callback`
     (https only - Pocket ID runs with `ALLOW_INSECURE_CALLBACK_URLS=false`), plus the
     callback/logout URLs of the [Traefik dashboard](#traefik-dashboard-pocket-id-sso),
   - **Access tab: allow the group `admins` only**, so nobody else can even get a code,
   - copy client id + secret (shown once) into `secrets.yaml`
     (gitignored, copy `secrets.yaml.template`).
3. Scopes/PKCE stay at the Pocket ID defaults; Headlamp asks for `openid profile email
   groups` (Pocket ID only puts the `groups` claim in the token if the `groups` scope is
   requested).

### kube-apiserver flags

Append to `/etc/rancher/k3s/config.yaml` on **each of the three server nodes** (merge into
an existing `kube-apiserver-arg:` list if there is one):

```yaml
kube-apiserver-arg:
  - "oidc-issuer-url=https://pocketid.stephanme.de"
  - "oidc-client-id=<client id from secrets.yaml>"
  - "oidc-username-claim=preferred_username"
  - "oidc-username-prefix=oidc:"
  - "oidc-groups-claim=groups"
  - "oidc-groups-prefix=oidc:"
```

- `preferred_username` instead of `email`: with `oidc-username-claim=email` the API server
  rejects every token that is not flagged `email_verified` in Pocket ID. The prefix is
  needed because claims other than `email` are prefixed with `<issuer>#` by default.
- The issuer URL must be exactly Pocket ID's `APP_URL` (no trailing slash), and
  `oidc-client-id` must be the client Headlamp uses, otherwise the API server rejects the
  forwarded token because of the audience.
- Pocket ID has RS256 keys and a public-CA certificate, so `oidc-signing-algs` and
  `oidc-ca-file` stay at their defaults.

Before touching a node, check that the API server can actually reach the issuer from it
(the API server fetches the discovery document itself):

```bash
ssh <server> curl -fsS https://pocketid.stephanme.de/.well-known/openid-configuration
```

If that fails, add `192.168.178.230 pocketid.stephanme.de` to the node's `/etc/hosts` so
it does not depend on dnsmasq (which itself runs in the cluster).

### Node rollout

Roll one server node at a time, waiting for `kubectl get nodes` to show it Ready and the
control plane healthy before continuing; do the agent-less servers first and `nasbox`
(storage/Samba host) last. Do not combine this with a scheduled k3s upgrade.

*Attention:* Migrate zot away from the node before draining/restarting. Otherwise image pull
will be slow or even fail.

```bash
ssh <server> systemctl restart k3s
```

Rollback per node: delete the six `oidc-*` lines from `/etc/rancher/k3s/config.yaml`,
`systemctl restart k3s`. The kubeconfig keeps working the whole time.

### Failure modes

- **Pocket ID down**: the UI still loads, kubeconfig and service-account-token logins keep
  working, only *new* OIDC logins fail. Tokens that were already issued stay valid until
  they expire (the API server caches the signing keys).
- **Cold start**: some Kubernetes versions refuse to start kube-apiserver when the OIDC
  discovery endpoint is unreachable, i.e. a reboot with Pocket ID broken would be painful.
  After enabling the flags, test it on one node with
  `kubectl -n pocketid scale deploy/pocket-id --replicas=0` followed by
  `systemctl restart k3s` on that node (and restore `--replicas=1`). If the API server does
  not come back: remove the `oidc-*` lines on that node, restart k3s, restore Pocket ID,
  then re-add the lines node by node.
- **Sessions**: Headlamp forwards the (short-lived) ID token, so an idle browser has to
  sign in again when the token expires. Refresh tokens/`offline_access` are not configured.
- Users without the `admins` group have no OIDC groups and therefore no access.

### Future work (nothing in the API server has to change for these)

- **kubectl via Pocket ID**: add a loopback callback to the same client - Pocket ID accepts
  `http://localhost/callback` even with insecure callbacks disabled, and a loopback URL
  without a port matches any port - then add a `kubelogin` `exec` user to the kubeconfig
  next to the existing certificate user.
- A second OIDC client with a different audience would need `--oidc-client-id` to list both
  audiences, or a structured `--authentication-config`.

## Traefik dashboard (Pocket ID SSO)

Traefik is the k3s embedded chart, configured by
[traefik/traefik-config.yaml](./traefik/traefik-config.yaml). Everything Traefik serves on
the hostname `k3s.stephanme.de` - its own dashboard and the redirects of that host - is routed
in [traefik/dashboard-ingress.yaml](./traefik/dashboard-ingress.yaml).

| URL | Resource | Auth |
| --- | --- | --- |
| `https://k3s.stephanme.de/traefik/dashboard/` | `traefik-dashboard-tls` (entrypoint `websecure`) | Pocket ID SSO, only members of the user group `admins` |
| `http://k3s.stephanme.de/traefik/...` | `traefik-dashboard-http-redirect` | 301 to the same URL on https |
| `https://k3s.stephanme.de/<anything else>` | `k3s-host-https-redirect-home` | 302 to https://stephanme.de/ |
| `http://k3s.stephanme.de/<anything else>` | `k3s-host-http-redirect-home` | 302 to https://stephanme.de/ |

The host only belongs to Traefik itself, so everything that is not `/traefik` points at the
homepage instead of answering 404 - including the root. The catch-alls are **302**, not 301:
a permanent redirect gets cached by browsers for years and this host may carry other paths
later. Route priorities (30 / 20 / 10) are set explicitly so the `/traefik` routes always win
over the catch-all instead of relying on Traefik deriving priority from the rule length.

The dashboard shows the full dynamic Traefik configuration, so it is *not* served over plain
http any more: the chart route (`ingressRoute.dashboard`) is disabled because it had no
`Host()` match and answered on every hostname of the `web` entrypoint. `http://k3s.fritz.box/traefik/dashboard/`
is now a 404 and [../default/homepage/index.html](../default/homepage/index.html) links to the
https URL instead.

### How it works

- `--api.basepath=/traefik` (see `traefik/traefik-config.yaml`) is what puts the UI at
  `/traefik/dashboard/` and the API at `/traefik/api/`; the route serves the internal
  `api@internal` service (`kind: TraefikService`) and must match the whole `/traefik` prefix,
  because the OIDC callback `/traefik/oidc/callback` is handled by the middleware on that route.
- Auth is the [`traefik-oidc-auth`](https://traefik-oidc-auth.sevensolutions.cc/) plugin
  middleware `traefik-dashboard-oidc`, the same one that protects
  [the Longhorn UI](../longhorn-system/README.md#pocket-id-https-route) - same plugin, same
  `admins` group, same `CheckOnEveryRequest` behaviour. The Traefik dashboard UI has no login
  or logout button of its own; sign out via `https://k3s.stephanme.de/traefik/logout`, which
  lands on the homepage.
- **Same Pocket ID client as Headlamp and the kube-apiserver** (`k3s-oidc-client`): Pocket ID
  accepts several callback URLs per client, so the dashboard adds two URIs to the existing
  *"Kubernetes API (k3s)"* client instead of getting its own client. Consequences:
  - one-time edit of that client (below), no change to `oidc-client-id` on the nodes and no
    node rollout;
  - one audience for all three, which is exactly what the API server requires;
  - rotating the client secret affects Headlamp, the dashboard *and* the API server flags at
    the same time.
- TLS comes from the shared `kube-system-stephanme-de` Certificate. `k3s.stephanme.de` needed
  no DNS change (dnsmasq wildcard) but does mean one DNS-01 re-issue for the whole name set.

### Pocket ID setup (one time, https://pocketid.stephanme.de)

Edit the existing client *Administration -> OIDC Clients -> "Kubernetes API (k3s)"*:

1. Add the Callback URL `https://k3s.stephanme.de/traefik/oidc/callback` - keep the Headlamp
   one, both must be listed.
2. Add the Logout Callback URL `https://stephanme.de/` (must match
   `PostLogoutRedirectUri` byte for byte, see the
   [traefik-oidc-auth Pocket ID guide](https://traefik-oidc-auth.sevensolutions.cc/docs/identity-providers/pocket-id)).
   That is also where `/traefik/logout` sends the browser, and where the catch-all of this
   host points - landing back on the dashboard URL instead works as well, but immediately
   triggers the next login.
3. The Access tab must still allow only the `admins` user group: belt and braces, a
   non-member then never gets past Pocket ID instead of seeing the 403 page.
4. Add a 32-character `plugin-secret` to `secrets.yaml`
   (`openssl rand -base64 24 | cut -c1-32`). It only encrypts the plugin's own state cookie;
   changing it signs everybody out.

Then `./kube-system/deploy.sh` (applies `secrets.yaml` and `certificate.yaml` before
`traefik/deploy.sh`). Expect one DNS-01 round (~5 min) for the certificate - which re-issues
Headlamp's certificate too, same Secret - and a rolling restart of the Traefik DaemonSet
because the `HelmChartConfig` changed.

### Failure modes

- **Missing Secret key**: Traefik resolves the `urn:k8s:secret:...` references from this
  namespace; if `k3s-oidc-client` or one of its keys is missing the Middleware is invalid and
  the dashboard route is not served at all (`kubectl -n kube-system get secret k3s-oidc-client`).
- **Pocket ID or its certificate broken**: there is no unauthenticated copy of the dashboard,
  by design. Break-glass is a *temporary* route on Traefik's internal `traefik` entrypoint
  (8080 - no `hostPort`, not part of `svc/traefik`, so only reachable through `port-forward`
  or pod IPs). A plain `kubectl port-forward ... 8080:8080` is not enough: Traefik v3 removed
  `--api.insecure`, so 8080 only serves `/ping` until a router for `api@internal` exists.

  ```bash
  kubectl apply -f- <<'EOF'
  apiVersion: traefik.io/v1alpha1
  kind: IngressRoute
  metadata: {name: traefik-dashboard-breakglass, namespace: kube-system}
  spec:
    entryPoints: [traefik]
    routes:
      - match: PathPrefix(`/traefik`)
        kind: Rule
        services:
          - name: api@internal
            kind: TraefikService
  EOF
  kubectl -n kube-system port-forward ds/traefik 8080:8080
  # open http://localhost:8080/traefik/dashboard/ , then:
  kubectl -n kube-system delete ingressroute traefik-dashboard-breakglass
  ```

- **Plugin download**: Traefik fetches the plugin from GitHub into an `emptyDir`
  (`/plugins-storage`) on every pod start; a failed download leaves Traefik running but
  without the OIDC routes (`abortOnPluginFailure` is false).
- Rollback: set `ingressRoute.dashboard.enabled: true` again and delete
  `traefik-dashboard-tls`, `traefik-dashboard-http-redirect`, `traefik-dashboard-oidc`,
  `traefik-dashboard-https-redirect`. The extra dnsName and the extra Pocket ID URLs can stay,
  neither affects Headlamp or the kubeconfig.
