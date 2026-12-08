# homeassistant

Home Assistant ([../homeassistant/homeassistant](./homeassistant)) plus its satellites (mosquitto,
zigbee2mqtt, music-assistant, btproxy, mqtt-exporter).

## Home Assistant configuration is **not** in this repo

HA's config lives on its Longhorn PVC (`homeassistant-pvc`), mounted at `/config` in the pod, and is
edited in place (codeserver sidecar on port 12321, or `kubectl -n homeassistant exec`). Relevant
files:

| File | Loaded as | Reload |
| --- | --- | --- |
| `configuration.yaml` | main config (backs up as `configuration.yaml.bak-<date>` before edits) | restart |
| `automations.yaml` / `scenes.yaml` / `sensors.yaml` / `templates.yaml` | `automation:` / `scene:` / `sensor:` / `template:` | `<domain>.reload` |
| [`wol.yaml`](#wake-on-lan-via-the-fritzbox) | `rest_command:` | `rest_command.reload` |
| `binary_sensors.yaml` | `binary_sensor:` | `rest.reload` |
| `secrets.yaml` | `!secret` values (never committed, mode 600) | restart |

Helpers, dashboards and automations created in the UI are stored in `.storage/` and are managed
through the UI/API, never by editing files.

## Wake-on-LAN via the FRITZ!Box

`pc02` and `htpc` cannot be woken by Home Assistant itself: HA runs as a pod, so its magic packets
are SNATed through the node and never reach the `192.168.178.0/24` broadcast domain. **The FRITZ!Box
puts the packet on the LAN** instead, over TR-064 (plain http, port 49000,
digest auth) - a normal unicast request, which the pod network handles fine.

| Purpose | TR-064 service/action (namespace `urn:dslforum-org:service:Hosts:1`) | Needs FRITZ!Box permissions |
| --- | --- | --- |
| wake a host | `X_AVM-DE_WakeOnLANByMACAddress` | no |
| read one host (`NewActive` = powered on) | `GetSpecificHostEntry` (by MAC) | no |

The account is `fritzbox_tr064_user` / `fritzbox_tr064_password` in `secrets.yaml`.

`wol.yaml` exposes one action per machine: `rest_command.wake_pc02`, `rest_command.wake_htpc`.
`binary_sensors.yaml` polls the host table once a minute: `binary_sensor.htpc`,
`binary_sensor.pc02`. Cards live on the **Maintenance**
dashboard (`/lovelace-maintenance-hub`, view *Wake-on-LAN*).

Gotchas:

- `rest` and `rest_command` are YAML-only integrations.
- **Method case differs between the two**: `binary_sensor.rest` wants `method: POST` (`METHODS =
  ["POST", "GET"]`), `rest_command` wants `method: post` (`SUPPORT_REST_METHODS`, lowercased
  anyway). Copying one block into the other breaks.
- `binary_sensor.rest` accepts neither `attributes` nor `availability_template` - the availability
  template is simply called `availability` there. That is also why the sensors carry no `ip` /
  `interface` attributes; the addresses are written into the dashboard row names instead.
- Validate before restarting: `homeassistant.check_config` (Developer Tools → Actions) - and check
  `home-assistant.log` afterwards, a rejected platform config is only visible there.
- A SOAP fault makes the binary sensor `unavailable` rather than `off` (the availability template
  checks for `NewActive`), so "off" really means "the box says the host is inactive".
- The FRITZ!Box also has per-host **Auto Wake on LAN**
  (`X_AVM-DE_SetAutoWakeOnLANByMACAddress`): the router then wakes a host whenever something tries
  to reach it. Currently disabled for both hosts.
