# Incus

The `incus` backend (design.md D-66) runs the same Compose files as the
default backend, on Incus system containers, through
[incus-compose](https://incus-compose.org), a drop-in for `docker compose`.
Configuration stays in `.env`; profiles, healthchecks and secrets work as they
do on Compose.

> **Tested once, on one host.** On 2026-11-04 the `pg` and `ui` profiles were
> run end to end on Ubuntu 26.04 (arm64) with Incus 7.0.2 and incus-compose
> 1.3.5: `make init`, `make up` with every service `healthy`, `make status`,
> `make logs`, a query through the backend's exec, `make backup ENGINE=pg`,
> and a row surviving `make down` and `make up`. On 2026-11-16 the same run was
> repeated on the same OS and versions, from `main` at `00726f1`: every step passed
> except `make logs`, which incus-compose refused over `--tail` (fixed since). The
> other engines, HA and PITR have not been run on Incus. Verify check 58 pins the mapping against stub
> binaries.
>
> **With a separate home (`MDB_HOME` apart from the kit), run once.** On 2026-11-24, on the same OS and
> versions, the steps of check 77 passed with `MDB_BACKEND=incus`: init into the home, `dbpantry up` with
> pg `healthy`, a query and the home's superuser password through the backend's exec, `project new`,
> `backup run` with the dump in the home's `backups/`, `down`, and the kit unchanged (522 paths). The
> first attempt found that incus-compose read the kit's `.env`, not the home's, and booted as project
> `mdb` on the default subnet with `secrets/` and `certs/` from the kit; the backend now passes
> `--env-file`, `--os-env` and `-p` (check 58). `make status` and `make logs` were not repeated in that
> run.
>
> **Again on 2026-12-02**, from `main` at `10624b0` on Ubuntu 26.04 (arm64) with Incus 7.0.2 (Zabbly
> `lts-7.0`) and incus-compose 1.4.2, Podman as the builder: `make up PROFILES=pg,ui` with every service
> healthy, then `make status`, `make logs`, `make backup` and `make down`, all passed, and the stack came back
> by itself when the VM restarted. **MariaDB** then passed the same five steps, once its image said `USER 0`
> (below). **MySQL** gets past the same error but never becomes healthy: its entrypoint loops trying to `chown`
> files under `/dev`. **MongoDB** stops with "Permission denied" on its password file. FerretDB is not built yet.
> MySQL and MongoDB are open [follow-ups](../reference/follow-ups.md).

## Requirements

- **Incus 7.0.2 LTS or 7.5+.** incus-compose refuses older daemons when it
  connects. Ubuntu's own `incus` package is 6.0; use the upstream packages from
  [Zabbly](https://github.com/zabbly/incus) (`lts-7.0`).
- **incus-compose on PATH**: a [release archive](https://github.com/lxc/incus-compose/releases)
  (check it against the release's `checksums.txt`) or its install script.
- **The server listening on the network**, even for a local client:
  `incus config set core.https_address=<host-ip>:8443`. incus-compose copies
  images between Incus projects in pull mode, and `up` fails without it.
- **An https remote as the client's default**, for health checks (the
  ic-healthd sidecar reaches Incus over HTTPS):

  ```bash
  incus remote generate-certificate
  incus config trust add-certificate ~/.config/incus/client.crt
  incus remote add local-https https://<host-ip>:8443 --accept-certificate
  incus remote switch local-https
  ```

- **Podman or Docker, for builds.** incus-compose builds the toolkit's own
  images (`dbpantry-pg`, `dbpantry-caddy`) with one of them. Podman runs
  rootless; run `make` from a normal login session, not under `sg`, which
  changes the primary group and makes Podman's uid mapping fail.
- **Containers that cannot resolve names** (seen on a VM whose resolver is its
  host's NAT gateway) fail the image build at `apt-get update`. incus-compose
  ignores a Compose `build.network`, but takes its builder from
  `INCUS_COMPOSE_UP_BUILDER`, so a wrapper that runs `docker build --network
  host` fixes the build without changing Docker's daemon configuration.
- **With Docker as the builder, keep the `FORWARD` policy open.** Docker sets
  the host's `FORWARD` policy to DROP, which drops traffic between Incus
  bridges. The instances on the stack's network then cannot reach
  incus-compose's DNS server on its own bridge, so services that find each
  other by name never become healthy: the HA topology's etcd nodes log
  `lookup etcd2: i/o timeout`. A single engine needs no lookups and starts
  anyway. Docker 28 and later leave the policy alone with
  `"ip-forward-no-drop": true` in `/etc/docker/daemon.json`; restart Docker,
  then run `iptables -P FORWARD ACCEPT` once, or reboot.
- On macOS, Incus runs in a VM: `brew install colima incus` then
  `colima start --runtime incus`. Remove it with `colima delete`.

## Use

Set the backend before `make init`, or init's `check-env` applies Compose's
rootless-Podman rule and refuses the default Caddy ports below 1024, which do
not apply on Incus (seen 2026-12-02): `MDB_BACKEND=incus make init`, or add the
line to `.env` and run `make check-env` again.

```bash
# .env
MDB_BACKEND=incus
#MDB_INCUS_POOL=default          # storage pool of the project's volumes
#MDB_INCUS_COMPOSE=incus-compose # the command, if it is not on PATH by that name
#MDB_NETWORK_GATEWAY=172.28.0.1  # default: the first host of MDB_NETWORK_SUBNET
```

`make up`, `make down`, `make status`, `make logs`, `make psql` (and the other
shells), `make backup` and `make restore` go through the backend. Each
`COMPOSE_PROJECT_NAME` becomes an Incus project of the same name; a service's
instance is `<service>-1` in it:

```bash
incus list --project mdb
incus config get pg-1 user.healthcheck.status --project mdb
```

## How the verbs map

| Verb | Incus |
|---|---|
| up | `incus-compose up -d`, then wait for every service's `user.healthcheck.status` to be `healthy` (written by the ic-healthd sidecar) |
| down, status, logs | `incus-compose down`, `ps`, `logs`; `logs` takes only `-f` and service names, so Compose's `--tail`, `--since` and the like are dropped with a note |
| restart, start, stop | `incus-compose restart`, `start`, `stop` with the service names; the data stays |
| exec `[-u USER]` | `incus-compose exec -T [-u UID] SERVICE ...`; a user name is resolved to its uid inside the instance first |
| cp | `incus-compose cp SERVICE:PATH DEST` |
| running, health | `incus list --project P` (RUNNING `<service>-<n>`) and `user.healthcheck.status` |
| volumes, volume_rm | custom volumes in `incus storage volume list MDB_INCUS_POOL --project P` |
| image_load, secrets_sync | nothing: incus-compose pulls or builds, and `secrets/` is bind-mounted |

## Where Incus differs, and what the backend does about it

Measured on the 2026-11-04 run. Each one is pinned by check 58.

| Difference | What the backend does |
|---|---|
| A network that names a subnet and no gateway is refused ("ipam gateway cannot be empty") | `compose.incus.yml`, which only this backend loads, names the gateway: `MDB_NETWORK_GATEWAY`, else the subnet's first host |
| `exec -u` takes a numeric uid only | a name is resolved with `id -u` inside the instance; an unknown name is refused before anything runs |
| A secret's bare `target` lands at `/<name>`, not `/run/secrets/<name>` | secret targets in the Compose files are absolute paths, the same file on both backends |
| Volumes are named `vol-<name>` (`vol-pg-data`, `vol-pg-pitr`) | `make destroy` treats `*-pitr` as a recovery volume, as it does `*_pitr` on Compose |
| incus-compose loads only the profiles it is given, where Compose enables a named service's own | exec, cp, restart, start and stop pass every profile, so a service outside `MDB_PROFILES` is found |
| incus-compose builds each image under a throwaway tag and deletes it once imported, so an image built `FROM` another of ours finds no base | `up` builds the pg base first when a Patroni node is among the services |
| An instance is named after its service's `container_name` when it has one (the HA nodes: `mdb-etcd1`), else `<service>-<n>` | running services, health and `exec -u` find an instance by its `user.label.incus-compose.service` label, not its name |
| Changing a published port on a running stack is not applied to an existing instance | `make down` then `make up` |
| Ports are proxy devices, not the build runtime's | check-env's rootless low-port rule applies on Compose only; collisions are still checked on every backend |
| A new storage volume's owner comes from the image's `USER`, and a native Incus image cannot resolve a name ("no such user or group in the image") | the engine images set `USER 0`, never `USER root` (check 113) |
| A built image is kept, in the project and in `incus-compose-cache`, and reused by later `up`s even after its Dockerfile changes | after `make build` or a dbpantry upgrade, delete the old ones so `up` rebuilds them (below) |

To make `up` rebuild an image (here MySQL's) after an upgrade:

```bash
incus image list --project mdb                     # find its fingerprint
incus image delete <fingerprint> --project mdb
incus image delete <fingerprint> --project incus-compose-cache
podman rmi localhost/dbpantry-mysql:8.4            # or docker rmi
```

## Not known yet

- Whether the Compose hardening keys (`cap_drop`, `security_opt`, `ulimits`,
  `shm_size`) are all honoured; incus-compose's compatibility matrix is the
  reference. Incus-specific limits go in `x-incus` blocks.
- MySQL, MongoDB, Cassandra, the HA topology and PITR on Incus. MySQL's
  entrypoint loops on `chown` under `/dev`; MongoDB stops with "Permission
  denied" on its password file, which the upstream image reads as uid 999
  ([follow-ups](../reference/follow-ups.md)).
- incus-compose waits at most two minutes for a service's health check, a
  limit it does not let a caller raise.
- `make status` asks for every profile, so incus-compose warns about the
  images, volumes and instances of profiles that are not running before it
  prints the table. The table is right; the warnings are noise.
- Scripts that require the Compose backend (`pitr restore`, `upgrade`) refuse
  on Incus, as on Kubernetes (`upgrade` checked: exit 64).

---

[← Docs index](../../README.md#documentation)
