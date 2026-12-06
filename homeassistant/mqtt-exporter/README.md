# mqtt-exporter

One pod with eight `mqtt2prometheus` containers, one per MQTT topic family. Each
container subscribes to its own topic, keeps the last value of every metric it has
seen in memory, and exposes it as Prometheus metrics on its own port. Deployed with
`./deploy.sh` (kustomize).

- `config-*.yaml` - one file per container: broker, MQTT topic, `cache.timeout`,
  and the list of MQTT attributes to export. Packed by `configMapGenerator`, so a
  change to any of them creates a new ConfigMap hash and restarts the pod.
- `deployment.yaml` - Deployment (single replica, `strategy: type: Recreate`),
  Service and ServiceMonitor, in that order.
- `prometheus-rules.yaml` - `ws90.rules` and `mqtt-exporter.rules`.
- `ws90-grafana.yaml` - dashboard for the weather station.

Every container connects with the fixed `client_id` from its own config file, so
the pod never runs two generations of the same container at the same time: mosquitto
disconnects clients that fight over one id, and Prometheus could not tell the two
caches apart anyway, because the ServiceMonitor drops the `instance` and `pod`
labels.

## Which port scrapes what

| port | config | MQTT topic | devices |
| --- | --- | --- | --- |
| 9641 | config-broker.yaml | `$SYS/broker/#` | mosquitto itself |
| 9642 | config-shelly.yaml | `shellies/+/+` | 6 Shelly **SHSW-25** shutters (studio, wozi): `shelly_online`, `shelly_temperature` |
| 9643 | config-shelly25.yaml | `shellies/+/roller/0/+` | the same 6: `shelly_position`, `shelly_power` |
| 9644 | config-zigbee2mqtt.yaml | `zigbee2mqtt/+` | zigbee devices: thermometers, covers, plugs, WS90 |
| 9645 | config-zigbee2mqtt-availability.yaml | `zigbee2mqtt/+/availability` | the same zigbee devices: `z2m_online` |
| 9646 | config-shellygen4.yaml | `shellies2/+/online` | 4 shutters of the `shellies2/` group (bath, kizi_s): `shelly_online` |
| 9647 | config-shellypm2gen4.yaml | `shellies2/+/status/cover:0` | the same 4: `shelly_position`, `shelly_power`, `shelly_temperature` |
| 9648 | config-ws90.yaml | `zigbee2mqtt/ecowitt_ws90` | WS90 weather station |

The shutters on `shellies/` and the ones on `shellies2/` are different physical
devices, so the same `prom_name` on two ports is not a duplicate - the `topic`
label separates them - but a bare `avg(shelly_temperature)` averages ten switch
cases of both topic groups. Filter on `topic` in dashboards.

## What a restart costs

`mqtt2prometheus` has no persistence: an empty cache means no metrics for a device
until a message for it arrives again. How long that takes depends on what the
broker holds:

| source | retained in mosquitto | a new container has data |
| --- | --- | --- |
| Shelly `shellies/...`, `shellies2/...` | yes (Shelly publishes retained) | immediately |
| zigbee2mqtt `*/availability`, `bridge/*` | yes | immediately |
| zigbee2mqtt device state `zigbee2mqtt/<device>` | yes, expires 2 h after the last publish | immediately, at most 2 h old |
| `$SYS/broker/#` | no (mosquitto republishes every ~30 s) | within seconds |

The zigbee2mqtt state is retained through `device_options` in
`homeassistant/zigbee2mqtt/deployment.yaml` (`retain: true`, `retention: 7200` -
MQTT 5 Message Expiry, which requires `mqtt.version: 5`). `device_options` applies
to all devices, so newly paired devices are covered; a single device can opt out
with `retain: false` in `/data/devices.yaml`. `retention` only has an effect
together with `retain`: MQTT 5 Message Expiry applies to retained messages only.

## Staleness

`cache.timeout` decides how long a value is exported without a fresh message:
`24h` in config-shelly.yaml, config-shellygen4.yaml and
config-zigbee2mqtt-availability.yaml, `-1` (never deleted) in the other five. For
the ones set to `-1` that is deliberate - the Tuya battery thermometers publish
only every ~30 minutes, covers only on movement, and the broker statistics and the
WS90 are the metrics this deployment cares about most. The price is that a device
which stopped publishing keeps exporting its last value indefinitely,
indistinguishable from a live one. Check `z2m_online` (zigbee) or `shelly_online`
(Shelly) before trusting a value, and expect gaps of about 30 minutes between two
readings of the same thermometer to be normal.

## Alerting

`prometheus-rules.yaml`, both groups in the `homeassistant` namespace:

- `MqttExporterDisconnectedFromBroker` - a container has been off the broker for
  15 min, so everything it exports is stale.
- `IndoorTemperatureSeriesMissing` - a device that `z2m_online` reports as online
  but for which no `z2m_temperature_celsius` exists. Covers an exporter that lost
  the device (empty cache, dropped subscription) and a friendly name that no
  longer matches `sensor_name_filter` in config-zigbee2mqtt.yaml.
- `WS90Offline`, `WS90NoMqttMessages`, `WS90BatteryLow` - see the comments in the
  file.
