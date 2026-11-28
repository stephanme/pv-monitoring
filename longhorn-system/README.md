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

| URL | route | notes |
| --- | --- | --- |
| `https://longhorn.stephanme.de` | `longhorn-tls` (entrypoint `websecure`) | Let's Encrypt cert `longhorn-stephanme-de` via netcup DNS-01 |
| `http://longhorn.stephanme.de` | `longhorn-http-redirect` | 301 to https |
| `http://longhorn.fritz.box` | `longhorn-http` (entrypoint `web`) | plain http LAN route, never redirected; needs `longhorn.fritz.box` in [../kube-system/dnsmasq/dnsmasq.conf](../kube-system/dnsmasq/dnsmasq.conf) |

The UI has no login of its own, so all UI routes use the Traefik basic-auth middleware
`longhorn-auth` (Secret `longhorn-ui-basic-auth`, see `secrets.yaml.template`).