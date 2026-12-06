# zigbee2mqtt

[zigbee2mqtt](https://www.zigbee2mqtt.io/) bridges the Zigbee devices of the Sonoff Zigbee 3.0 USB
dongle to MQTT ([../mosquitto](../mosquitto)), and Home Assistant picks the devices up through MQTT
discovery (`homeassistant.enabled: true` in the ConfigMap).

- node-pinned by the `feature.node.kubernetes.io/custom-zigbee` node affinity
  ([../node-feature-discovery](../../kube-system/node-feature-discovery/zigbee-device.yaml)),
  `privileged: true` and `strategy: Recreate` because it owns the radio
- data on a Longhorn PVC, configuration and MQTT credentials from the ConfigMap and the
  `zigbee2mqtt-secrets` Secret (gitignored, template:
  [../secrets.yaml.template](../secrets.yaml.template)); the ConfigMap is mounted as a file, so a
  change needs a pod restart (`kubectl -n homeassistant rollout restart deploy/zigbee2mqtt`)
- device state is published **retained** (`device_options` in the ConfigMap: `retain: true`,
  `retention: 7200`), so mosquitto keeps the last payload of every device and expires it two hours
  after the last publish; a restarting consumer (Home Assistant,
  [../mqtt-exporter](../mqtt-exporter)) therefore has current values on subscribe. `device_options`
  covers all devices including later pairings; one device opts out with
  `retain: false` in `/data/devices.yaml`. A retained payload can be up to two hours old - the
  retained `zigbee2mqtt/<device>/availability` topic says whether the device is alive
- the coordinator firmware is flashed by the suspended job in
  [zigbee-firmware.yaml](./zigbee-firmware.yaml)
- deployed with kustomize: `./homeassistant/zigbee2mqtt/deploy.sh` (`kubectl apply -k`, tag pinned
  in `kustomization.yaml`, bumped by renovate)

## UI

| URL | Resource | Auth |
| --- | --- | --- |
| `https://homeassistant.stephanme.de/zigbee2mqtt/` | `zigbee2mqtt` (entrypoint `websecure`) | Pocket ID SSO, only members of the user group `admins` |
| `http://homeassistant.fritz.box/zigbee2mqtt/` | `zigbee2mqtt-http-redirect` | 301 to the https URL above |

There is **no plain http route any more** - the UI has no login of its own, so Traefik alone decides
who may open it. `http://homeassistant.stephanme.de/zigbee2mqtt/` is covered by the existing
`homeassistant-http-redirect` route of
[../homeassistant/ingress.yaml](../homeassistant/ingress.yaml). Both `.../zigbee2mqtt` and
`.../zigbee2mqtt/` work.

The route is `Host(homeassistant.stephanme.de) && PathPrefix(`/zigbee2mqtt`)` inside the Home
Assistant host: a longer rule wins over the Home Assistant catch-all of the same
entrypoint, so no explicit priority is needed. `zigbee2mqtt-stripprefix` hands the UI the path it
expects (`frontend.base_url` is not set in `configuration.yaml`).

### Pocket ID (one time, https://pocketid.stephanme.de)

`zigbee2mqtt-oidc` is a [`traefik-oidc-auth`](https://traefik-oidc-auth.sevensolutions.cc/) plugin
middleware (the plugin itself is enabled in
[../../kube-system/traefik/traefik-config.yaml](../../kube-system/traefik/traefik-config.yaml),
`experimental.plugins`), the same setup as
[the Longhorn UI](../../longhorn-system/README.md#pocket-id-https-route) and
[the Traefik dashboard](../../kube-system/README.md#traefik-dashboard-pocket-id-sso).
Authorization is the `groups` claim of the Pocket ID ID token: only the user group `admins` may
open the UI, everyone else gets a 403 page after signing in.

1. **OIDC Clients -> Add OIDC Client**, name `zigbee2mqtt UI`, **confidential** client.
2. Callback URL `https://homeassistant.stephanme.de/zigbee2mqtt/oidc/callback`, Logout Callback URL
   `https://stephanme.de/` (must match `PostLogoutRedirectUri` byte for byte - it is also where
   `/zigbee2mqtt/logout` sends the browser, the UI itself has no logout button).
3. **Access tab: allow the group `admins` only** - belt and braces, non-members then never get past
   Pocket ID instead of seeing the 403 page.
4. Copy client ID and secret plus a 32-character `plugin-secret`
   (`openssl rand -base64 24 | cut -c1-32`) into `../secrets.yaml` as the `zigbee2mqtt-oidc`
   Secret (template: [../secrets.yaml.template](../secrets.yaml.template)), then
   `./homeassistant/deploy.sh`.

`CallbackUri` and `LogoutUri` live under `/zigbee2mqtt/` because that is what the route matches, and
because the OIDC middleware runs **before** `zigbee2mqtt-stripprefix` - the plugin has to see the
unstripped path.

### Notes and failure modes

- **Missing Secret key**: Traefik resolves the `urn:k8s:secret:...` references from this namespace;
  if `zigbee2mqtt-oidc` or one of its keys is missing the Middleware is invalid and the route is
  not served at all (`kubectl -n homeassistant get secret zigbee2mqtt-oidc`).
- **Pocket ID down = no UI.** Deliberately, since the old LAN route is gone: Pocket ID itself
  runs in this cluster behind Traefik. Zigbee devices keep working regardless - only the UI is
  unreachable. Nothing else talks to the UI over HTTP; Home Assistant talks MQTT.
- **Expired session**: the UI's live updates ride a same-origin websocket that carries the session
  cookie, so an expired session shows up as a broken websocket - reload the page and sign in again.
- **Renovate/apply note**: this directory is applied with `kubectl apply -k`, which does not prune.
  That is why the https route reuses the old name `zigbee2mqtt` instead of the `-tls` suffix used
  elsewhere: a rename would leave the unauthenticated plain-http route of the UI running.
