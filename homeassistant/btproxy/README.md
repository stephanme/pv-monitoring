# btproxy - Bluetooth proxy for Home Assistant on pi2

[btproxy](https://github.com/yuzi-co/btproxy) exports a Bluetooth adapter as an
[ESPHome Bluetooth proxy](https://esphome.io/components/bluetooth_proxy.html), so Home Assistant sees a
BLE scanner without an ESP32 and without ESPHome firmware. pi2's onboard adapter (AP6275P) is the radio,
the pod is pinned to pi2.

- API: TCP 6053, served on the **host** network (Bluetooth HCI sockets are network-namespace scoped)
- HA adds it as `btproxy.homeassistant.svc.cluster.local:6053` with the ESPHome integration
- used for BTHome advertisement devices such as the Shelly BLU Remote Control

## Host prep on pi2 (one-time, out of cluster)

The kernel backend needs the adapter to itself and **refuses to start while `bluetoothd` runs**
([Backends](https://github.com/yuzi-co/btproxy#backends)), so BlueZ has to stay off on pi2.

Look at the current state first:

```bash
ls -l /sys/class/bluetooth/          # which hci index exists (expect hci0)
rfkill list
systemctl list-units --all | grep -iE 'blue|hci|btsdio|attach'
dmesg | grep -iE 'blue|hci|btsdio|bcmdhd|bcm'
```

Then:

```bash
sudo systemctl mask --now bluetooth  # the kernel backend owns the stack from now on
```

What that does **not** touch on pi2 is the adapter bring-up and the LE setting:

- The onboard AMPAK **AP6611 (BCM43711)** is attached by the kernel itself: the serdev slave driver
  `hci_uart_bcm` binds `serial0-0` under `feba0000.serial`, reads the chip id and downloads the patch
  `/lib/firmware/brcm/SYN43711A0.hcd`. The shipped `ap6611s-bluetooth.service` cannot work here (it
  wants `/dev/ttyS7`, which this kernel does not create) and shows *failed* - ignore it.
- With `bluetooth.service` masked **nothing turns LE on any more** - `bluetoothd` used to do it. btproxy
  does it itself (`internal/ble/kernel/adapter.go` sends `opSetLE` + `opSetPowered` over the mgmt
  socket), so the pod is fine after a reboot, but a manual test right after a re-attach needs
  `sudo btmgmt le on` first, otherwise `btmgmt info` shows `current settings: powered br/edr` and
  discovery reports nothing.

Checks after masking:

```bash
systemctl is-enabled bluetooth ; systemctl is-active bluetooth    # masked / inactive
sudo btmgmt info | sed -n '2,6p'      # current settings must contain: le
hciconfig hci0                         # UP RUNNING once the adapter is powered
```

Re-attach the adapter (reload the patchram) without rebooting - stop btproxy first, it has the
controller to itself:

```bash
kubectl -n homeassistant scale deploy/btproxy --replicas=0
ssh pi2
sudo sh -c 'echo serial0-0 > /sys/bus/serial/drivers/hci_uart_bcm/unbind; sleep 2; \
            echo serial0-0 > /sys/bus/serial/drivers/hci_uart_bcm/bind'
sudo journalctl -k --since -1m | grep hci0     # expect: SYN43711A0 ... Patch, build 1000
sudo btmgmt le on
sudo btmgmt find -l                            # LE discovery, ctrl-c after a few seconds
kubectl -n homeassistant scale deploy/btproxy --replicas=1
```

Do **not** trust `hcitool lescan` on this kernel: raw LE commands from userspace are blocked by the
HCI core, so it always fails with `Set scan parameters failed: Input/output error` and status `0x0c`
(Command Disallowed) even when the controller is fine. `btmgmt find -l` is the honest test.

- Anything that powers the adapter over D-Bus (a hand-written `bt-startup.service` with
  `dbus-send ... org.bluez`) has to be masked too - that is BlueZ.
- If the adapter ends up as `hci1`, change `-adapter` in `deployment.yaml` **and** the initContainer path.

### The onboard radio needs its antenna

The AMPAK module shares one antenna for WiFi and Bluetooth, and pi2 runs on Ethernet - so nothing
points the receiver at the house. Symptom without the antenna: everything looks healthy (attach works,
patch loads, `btmgmt le on` OK, `btmgmt find -l` says `Discovery started`) but **not one advertisement
comes in**, and btproxy logs `no advertisements or failing commands ... silent=3m`.

With the antenna attached the same test fills up immediately, e.g.:

```
hci0 dev_found: F8:44:77:0A:22:B8 type LE Public rssi -82  name SBRC-005B   <- Shelly BLU Remote
hci0 dev_found: BC:10:2F:07:37:C2 type LE Public rssi -79  name Dryer
hci0 dev_found: E8:65:B7:EF:F2:48 type LE Random rssi -86  name Hue Go
```

If the scanner ever goes deaf again: check the antenna first, then `btmgmt le on`, then re-attach as
above. (The WiFi function `06cb:aabf` on SDIO has no `brcmfmac` driver loaded here at all, so the
Bluetooth side is the only user of the chip.)

Do not let btproxy "recover" the adapter on its own either: its stall watchdog power-cycles it, and a
power cycle drops the Broadcom patchram. Hence `-stall-timeout=0` in `deployment.yaml`.

With a USB dongle instead: plug it in, check `ls /sys/class/bluetooth` for the new index (onboard
usually keeps `hci0`, dongle becomes `hci1`), set `-adapter=` to that index in `deployment.yaml` and
in the initContainer path, redeploy. Nothing else changes.

## Deploy

```bash
./homeassistant/btproxy/deploy.sh
```

`ghcr.io/yuzi-co/btproxy` is mirrored by [regsync](../../zot/README.md); the nightly run has to have
seen it once, otherwise the first pull goes straight to ghcr (slower, still works).

## Home Assistant

Settings → Devices & Services → **ESPHome** → Add Hub → host `btproxy.homeassistant.svc.cluster.local`,
port `6053`, no password. If the Service name ever gives trouble, `pi2.fritz.box:6053` is the same port.

Then the proxy appears as a Bluetooth scanner and BTHome devices show up on their own.

### Shelly BLU devices (Button1, BLU Remote, ...)

There is **no pairing** between a Shelly BLU device and the proxy or Home Assistant:

1. Shelly BLU devices sleep and broadcast **BTHome v2 advertisements only when woken - press a
   button**. Waking needs an *active* scan, which is what `-scan-mode=active` does; a passive-only
   scanner never sees them.
2. The proxy forwards every advertisement to HA, HA's **Bluetooth** integration hands them to the
   **BTHome** integration, and the device (button events, battery, RSSI) is created by itself.
3. If BTHome **encryption** was ever enabled on that device, HA discovers it but asks for a key -
   read it from the *Shelly BLE Debug* app.

If no device appears, the scanner is not hearing anything: watch `advertisement_rate` on the proxy's
device page in HA (or the `no advertisements` warning in the pod log) before looking for the device.

## Check

```bash
kubectl -n homeassistant logs deploy/btproxy      # "btproxy started" with adapter=hci0
kubectl -n homeassistant get pod -l app.kubernetes.io/name=btproxy -o wide
```

Expected log lines: `btproxy started version=... name=btproxy-pi2 adapter=hci0 bt_mac=...`, and the
warning `API is not encrypted` (encryption is off by design, see below). After that the log should be
silent apart from Home Assistant connecting once and staying connected - a scanner that reports
advertisements does not spam, so new `client connected`/`disconnected` pairs every few seconds mean
somebody is port-probing 6053 (the pod deliberately has **no** kubelet probes: a tcpSocket probe
only proves the port is open, and each one would log such a pair).

```bash
# who is connected to the API (10.42.x.x = a pod, i.e. Home Assistant; stays ESTABLISHED)
ssh pi2 'ss -tn state established "( sport = :6053 )"'
```

`stream closed: EOF for homeassistant/btproxy-...(wait-for-hci)` in `kubectl logs` is not an error -
it is the runtime reporting that the init container's log stream ended.

Acceptance: HA shows the proxy online, advertisements/RSSI arrive, and the Shelly BLU Remote's buttons
fire automations. Bonds (paired devices) live in `/var/lib/btproxy` on pi2 and survive pod restarts.

## Notes and gotchas

- **bonds**: `/var/lib/btproxy` hostPath on pi2 by design - the proxy belongs to that radio, so no
  Longhorn volume. A kernel-backend first start copies existing BlueZ bonds from `/var/lib/bluetooth`.
- **seccomp**: if the log says `operation not permitted` while opening an HCI socket, the runtime's
  default profile blocks `AF_BLUETOOTH` - set `seccompProfile: Unconfined` on the container.
- **`bluetoothd` must stay masked**: if it starts later it does not kick btproxy out, btproxy logs an
  error within a minute and must be restarted (`kubectl -n homeassistant rollout restart deploy/btproxy`).
- **bluez fallback**: only if the kernel backend misbehaves with this chipset - unmask `bluetooth`,
  `-backend=bluez` and mount `/run/dbus` read-only. Passive scanning there also needs
  `bluetoothd --experimental`.
- **several BLE receivers**: the Shelly BLE proxies in the house hear the same advertisements; Home
  Assistant keeps the freshest one, so a button or sensor is not "owned" by pi2 - that is expected.
- **`-name` is pinned** (`btproxy-pi2`): an unpinned name follows the pod name and would hand HA a new
  proxy identity on every restart. If HA ever shows duplicate scanners, also pin `-mac` with the value
  from `ip -br link show eth0` on pi2.
- **API encryption is off** (trusted LAN). To turn it on, put a base64 key in a secret and pass
  `-encryption-key-file` - and give the same key to the ESPHome integration in HA.
