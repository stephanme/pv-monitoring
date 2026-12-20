# Immich

- https://immich.stephanme.de
- https://immich-kiosk.stephanme.de
- [Documentation](https://docs.immich.app/overview/quick-start)
- [Release Notes](https://github.com/immich-app/immich/releases)

## Installation

### Photo Storage

- photos are stored pi2 SSD: `/home/immich/immich-library`
- owned by `immich` user on pi2
- photos shared additionally via samba
- backup with kopia
- server cache (v4+): `/home/immich/immich-server-cache` on pi2 SSD, ephemeral
  (create with `mkdir -p /home/immich/immich-server-cache && chown 1001:1001 /home/immich/immich-server-cache`)

### Redis

- simple deployment
- no persistence

### Database

- PostgreSQL instance installed by [CloudNativePG operator](https://cloudnative-pg.io/documentation/current/)
- single instance, no replication
- longhorn pvc with backup
- no superuser

How to access DB:
- ssh into `immich-database-1` pod
- `psql app`

Major version upgrades (CNPG runs `pg_upgrade --link` offline; DB and immich
are down for a few minutes):

- change the major in `imageName` **together with** the vchord extension
  image — `-18`/`-19` must switch in sync, each only loads on its major
- before: scale immich-server to 0 replicas, snapshot the Longhorn volume
  behind PVC `immich-database-1` (no barman/PITR here — the snapshot is the
  rollback path if the upgraded cluster misbehaves)
- watch the `immich-database-1-major-upgrade` job; on failure revert both
  image references (operator deletes the failed job, data untouched)
- after db is up again, run these statements: 
  - `ALTER EXTENSION vchord UPDATE;` - update extension
  - `REINDEX INDEX CONCURRENTLY clip_index;`
  - `REINDEX INDEX CONCURRENTLY face_index;`
  - `ANALYZE;` - in db `app` (pg_upgrade drops statistics)
- scale immich-server back up
- see https://cloudnative-pg.github.io/docs/1.31/postgres_upgrades

### Immich Server

- assigned to pi2 so that `immich-library` can be accessed as `hostPath`
- authentication with Pocket ID: https://pocket-id.org/docs/client-examples/immich
- Note: Immich needs to be configured in the Admin UI to a large extend.

### Immich Machine Learning

- primary ML instance assigned to pi2
- uses RKNN HW acceleration
- uses pi2 SSD for model cache
  - models are ~8 GB on disk
  - download takes many h
- requires lots of mem, ~3G for 1 RKNN thread

- second (temporary) ML instance on pc02 (rocm)

### Immich Kiosk

- nice photo presentation app
- [Configuration](https://docs.immichkiosk.app/configuration/)