# Longhorn

[Documentation](https://longhorn.io/docs)

- disks created on the 3 server nodes: nasbox, pi1, pi2
  - no disks on new nodes unless node label `node.longhorn.io/create-default-disk=true` is set
- 2 replicas per volume (default)
- daily trim and snapshots
  - also for volumes w/o backup to keep volume head small, see [Replica Rebuilding](https://longhorn.io/docs/1.10.1/advanced-resources/rebuilding/)
- weekly backups on nasbox Samba (HDD)
  - unless labeled with `recurring-job-group.longhorn.io/no-backup: enabled` (see e.g. [zot pvc](../zot/zot/zot.yaml))

## UI

Routing (Traefik + cert-manager) lives in [ingress.yaml](./ingress.yaml), Longhorn itself in
[longhorn.yaml](./longhorn.yaml).

| URL | route | auth |
| --- | --- | --- |
| `https://longhorn.stephanme.de` | `longhorn-tls` (entrypoint `websecure`) | Pocket ID SSO, only members of the Pocket ID group `admins` |
| `http://longhorn.stephanme.de` | `longhorn-http-redirect` | 301 to https |
| `http://longhorn.fritz.box` | `longhorn-http` (entrypoint `web`) | basic auth (`longhorn-auth`, Secret `longhorn-ui-basic-auth`) |

The UI has no login of its own, so authentication happens in Traefik.

TLS: Let's Encrypt cert `longhorn-stephanme-de` via netcup DNS-01; `longhorn.fritz.box` needs an
entry in [../kube-system/dnsmasq/dnsmasq.conf](../kube-system/dnsmasq/dnsmasq.conf)
(`*.stephanme.de` is already served by the dnsmasq wildcard).

### Pocket ID (https route)

`longhorn-oidc` is a [`traefik-oidc-auth`](https://traefik-oidc-auth.sevensolutions.cc/)
plugin middleware (the plugin itself is enabled in
[../kube-system/traefik/traefik-config.yaml](../kube-system/traefik/traefik-config.yaml),
`experimental.plugins`). Authorization is the `groups` claim of the Pocket ID ID token:
only users in the user group `admins` (the same group that is cluster-admin in the cluster,
see [../kube-system/oidc-rbac.yaml](../kube-system/oidc-rbac.yaml)) may open the UI,
everyone else gets a 403 page after signing in.

One-time setup in Pocket ID (<https://pocketid.stephanme.de>):

1. Administration -> OIDC Clients -> Add OIDC Client, name e.g. `Longhorn UI`, **confidential** client.
2. Callback URL `https://longhorn.stephanme.de/oidc/callback`, Logout Callback URL
   `https://longhorn.stephanme.de/` (must match `PostLogoutRedirectUri` byte for byte, otherwise
   logout fails - see [traefik-oidc-auth Pocket ID guide](https://traefik-oidc-auth.sevensolutions.cc/docs/identity-providers/pocket-id)).
   `Skip Consent` can be enabled, it is our own client.
3. Access tab: restrict the client to the `admins` user group - belt and braces, non-members then
   never get past Pocket ID instead of seeing the 403 page.
4. Copy client ID and secret into `secrets.yaml` (gitignored, template:
   [secrets.yaml.template](./secrets.yaml.template)) together with a 32-character `plugin-secret`
   (`openssl rand -base64 24 | cut -c1-32`), then `./deploy.sh`.

Notes and failure modes:

- Traefik resolves the `urn:k8s:secret:...` references from this namespace. If the Secret or a key
  is missing the Middleware is invalid and Traefik does not serve `longhorn.stephanme.de` at all
  (`kubectl -n longhorn-system get secret longhorn-oidc` to check).
- Traefik downloads the plugin from GitHub into an `emptyDir` (`/plugins-storage`) whenever a
  Traefik pod starts - no image change, but a node restart needs internet access. Download failures
  do not stop Traefik (`abortOnPluginFailure: false`), only the OIDC route breaks.
- Self-dependency: Pocket ID runs in this cluster and is reached through Traefik itself
  (`pocketid.stephanme.de` -> Traefik VIP). If Pocket ID or Traefik is down, use the break-glass
  route `http://longhorn.fritz.box` with basic auth - it does not use OIDC.
- Longhorn UI websocket features (terminal, live logs) work while the session is valid, an expired
  session shows up as a failed websocket - reload the page to sign in again.