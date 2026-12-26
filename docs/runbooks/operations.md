# Operations

Running this on a server rather than a laptop: exposure, tuning, monitoring,
rotation and high availability.

## The prod profile is the entry point

```bash
make init-prod ENV_FILE=.env
make up PROFILES=pg,pooler,backup,metrics,prod
```

Without `ENV_FILE`, `init-prod` writes `.env.prod`, which `make up` does not read. It never
replaces a file that exists.

`prod` is not decoration. `check-env` refuses to start the stack if:

- `MDB_TLS_ENFORCE` is not `true`
- `MDB_PGBOUNCER_POOL_MODE` is empty (it does not check that the `pooler` profile is on, so
  include it yourself)
- a UI route is exposed without basic auth
- `MDB_BACKUP_ENCRYPT` is not `true`
- `MDB_PG_PITR` is not `true`
- `MDB_PGBACKREST_REPO_TYPE` is not `s3`, or its key files in `secrets/` are missing
- `ha` is on and `MDB_HA_ETCD_SCHEME` is not `https`
- `COMPOSE_FILE` does not include the prod overlay (`compose.prod.yml` and the
  generated `compose.prod.engines.yml`)

The overlay is what removes engine ports, forces TLS on every engine and pooler,
and sets limits. `make init-prod` writes it into `COMPOSE_FILE`. An env file made
before that did not have it, so its prod boot published the engines' own ports;
`check-env` now refuses that boot and names the fix, which edits only
`COMPOSE_FILE` and is safe to repeat:

```bash
make prod-overlay ENV_FILE=.env
```

`prod` is active when either the file's `MDB_PROFILES` or the run's `PROFILES=`
names it; `make up PROFILES=pg,pooler,prod` on a dev `.env` gets every guard.

These are refusals, not warnings, because every one of them is a mistake that
looks fine until it is on the internet.

## Exposure

By default no engine publishes a port. When one does, it binds to `127.0.0.1`
(`MDB_BIND_ADDR`). On a server, the question is not
"which port do I open" but "should this port be reachable at all".

**Preferred: do not expose the database.** `MDB_PUBLISH=none` is the default and
binds nothing at all — applications join the `mdb_net` network and use service
names. Nothing to firewall, nothing to collide.

When you need host access, reach it over an SSH tunnel rather than a published
port:

```bash
# in .env: MDB_PUBLISH=direct   (PostgreSQL lands on MDB_PORT_BASE + 0)
ssh -L 5432:127.0.0.1:54000 you@server
```

**If you must expose it**, set `MDB_BIND_ADDR` to a specific private address —
never `0.0.0.0` — enforce TLS, and put a firewall in front. Docker publishes
ports by writing DNAT rules that most firewall front-ends do not show you, so a
`ufw` rule that looks like it blocks the port frequently does not.

```
MDB_PUBLISH=proxy      # one process owns the ports, not six
MDB_BIND_ADDR=10.0.1.5
MDB_TLS_ENFORCE=true
MDB_MTLS=true
```

`proxy` mode is worth preferring here: one front door is one thing to firewall,
one thing to audit, and one place a rule can be wrong. It uses Caddy with the
layer4 module — see [image provenance](../reference/image-provenance.md). That module is
pre-1.0, so if you would rather not have it in the connection path, `direct`
publishes the same ports without it.

**Under the prod overlay, `proxy` publishes no database port.** The overlay sets
Caddy's ports to 80 and 443 only, and its layer-4 route for PostgreSQL goes to
`pg`, not the pooler (design.md D-69, D-73). A prod stack that serves an
application on another host uses `direct`, which publishes the pooler and no
engine; see the next section.

`MDB_MTLS=true` requires client certificates. On an exposed database it is
worth the setup. Through the pooler it holds end to end: the client presents a
certificate from the toolkit CA, pgBouncer presents its own to PostgreSQL, and
PostgreSQL still demands a certificate whose CN is the role from any client that
is not the pooler. Settings are in
[Connection pooling](../guides/pooling.md#mutual-tls) (design.md D-74).

### An application on another host

The supported path for an application on a different server is **direct publish
of the pooler on a private address**. `proxy` mode forwards PostgreSQL's port
straight to `pg:5432` and does not publish the pooler at all, because the
generator cannot know whether a pooler will be running (design.md D-69); under
the prod profile that would also bypass the pooler the profile requires.

```
MDB_PUBLISH=direct
MDB_BIND_ADDR=10.0.1.5        # private address, never 0.0.0.0
MDB_EXTRA_SANS="10.0.1.5"     # verify-full by address; the next make up re-issues the certificates
MDB_TLS_ENFORCE=true          # required by the prod profile anyway
```

```bash
make up PROFILES=pg,pooler,backup,prod
```

The prod overlay removes every engine binding, so with it in `COMPOSE_FILE`
(see above) the only database port on the host is `pg-pooler` at
`10.0.1.5:54100` (`MDB_PORT_BASE + 100`). `MDB_PUBLISH_ENGINES=true` puts the
engines' own ports back under prod; it exists for the client that genuinely
cannot use the pooler, is deprecated for prod, and makes `check-env` warn. Under
enforcement the pooler refuses plaintext, so the client uses `sslmode=require`,
or `sslmode=verify-full` with `sslrootcert` pointing at a copy of
`certs/ca.crt`. Connection settings and a Laravel example are in
[Connection pooling](../guides/pooling.md#connecting-from-another-host).

### Firewalling a published port

Docker publishes a port with a DNAT rule in the `nat` table's `PREROUTING`
chain, so the packet is rewritten *before* the host's `INPUT` chain, where `ufw`
and most front-ends put their rules, would see it. Forwarded container traffic
goes through `FORWARD`, and Docker evaluates the `DOCKER-USER` chain first
there. That is where the rule belongs.

By the time a packet reaches `DOCKER-USER` its destination port is already the
container's (`6432`), not the published one (`54100`), so `--dport 54100` never
matches. Match the port the client originally dialled through conntrack:

```bash
# Allow the application server, drop everyone else, for the published pooler port.
iptables -I DOCKER-USER 1 -p tcp -s 10.0.1.10 \
  -m conntrack --ctorigdstport 54100 --ctdir ORIGINAL -j RETURN
iptables -I DOCKER-USER 2 -p tcp \
  -m conntrack --ctorigdstport 54100 --ctdir ORIGINAL -j DROP
```

`--ctdir ORIGINAL` restricts the match to packets travelling in the direction
the connection was opened, so the rule cannot also match reply traffic. Order
matters: the allow (`RETURN`, which hands the packet back to Docker's own
chains) must sit above the drop. Rules added by hand do not survive a reboot; persist
them with whatever the host uses (`iptables-persistent`, or a systemd unit
ordered after `docker.service`). Docker creates `DOCKER-USER` but never fills
it, so what is in it is yours.
Binding to a private `MDB_BIND_ADDR` is the first fence; this is the second.

The UIs go behind Caddy with basic auth on `MDB_CADDY_BIND_ADDR`, and the prod
profile will not start without the auth hash set.

## Tuning

```
MDB_MEM=16
MDB_CPUS=8
```

Engines derive their settings from these — shared buffers, work memory, the
InnoDB buffer pool, WAL sizing. Set the budget, not thirty individual knobs.

Give the *database's* share, not the machine's total. On a 32 GB server also
running your application, `MDB_MEM=16` is honest and `MDB_MEM=32` will get
something OOM-killed.

Per-service hard ceilings, applied by the prod overlay:

```
MDB_PG_CPU_LIMIT=4
MDB_PG_MEM_LIMIT=16g
```

Cassandra sets its heap explicitly, because the JVM does not take a hint:

```
MDB_CASSANDRA_HEAP=8G
MDB_CASSANDRA_HEAP_NEW=800M
```

## Connection pooling

On a server this stops being optional for PostgreSQL. See
[Connection pooling](../guides/pooling.md) for why, and for what transaction pooling
breaks. Short version:

```bash
make up PROFILES=pg,pooler
```

Point applications at **6432**.

## Backups

```
MDB_BACKUP_DIR=backups
MDB_BACKUP_SCHEDULE=0300
MDB_BACKUP_COMPRESSION=ZSTD
MDB_BACKUP_RETAIN_DAILY=7
MDB_BACKUP_RETAIN_WEEKLY=4
MDB_BACKUP_RETAIN_MONTHLY=6
MDB_BACKUP_NOTIFY_URL=https://...
```

`MDB_BACKUP_DIR` is relative to the checkout or absolute. `make backup`, `restore`, `verify-backups` and
the scheduled sidecars (`PROFILES=...,backup`) all use it, so they write and prune one directory; an
`MDB_BACKUP_DIR` in the environment wins over `.env` for all of them. Create a custom directory before
`make up`: one that is missing is created by the container engine, which on Linux makes it root's.

The `backup` profile schedules PostgreSQL, MySQL and MariaDB only. Schedule `make backup-all` on the host
for MongoDB and Cassandra.

Each backup run, scheduled or `make backup-all`, prunes dumps
(`<engine>_<db>_<timestamp>.*`) older than `MDB_BACKUP_RETAIN_DAILY` days. Other
files in the directory are left alone. That includes the backup checks in
`make verify`, which run against this same directory. Only the daily window is
enforced today: `MDB_BACKUP_RETAIN_WEEKLY` and `MDB_BACKUP_RETAIN_MONTHLY` are
read by nothing yet.

Dumps are compressed and checksummed, and with `MDB_BACKUP_ENCRYPT=true` encrypted with
[age](https://github.com/FiloSottile/age) before they are kept or pushed to S3 (design.md D-113).
`init --prod` turns it on, and `check-env` refuses the prod profile without it. Each dump becomes
`<name>.age`, no plaintext is left beside it, and the `.sha256` is of the ciphertext. A plaintext
dump written from the host is mode 0600, and an encrypted one 0644 so the backup sidecar can read and
push it. A backups directory `make backup` creates is 0700, or 0755 with encryption on; an existing
directory keeps its mode, because the sidecar writes there too.

- **The public key** is `MDB_BACKUP_AGE_RECIPIENT` in `.env`. It is not secret, so the backup
  sidecars hold it. You can put your own public key there and keep the private key off the
  server altogether.
- **The private key** is `keys/backup.age-identity` (0600), outside `secrets/`, which the backup
  sidecars mount, so no container ever sees it. Only `make restore` and `make verify-backups`
  read it, on the host. **Copy it off the machine** (a password manager): without it no encrypted
  dump can be restored, and anyone holding it can read them all.
- `make backup-key` (`dbpantry backup key`) makes the pair and never replaces an existing private
  key. `make up` makes one when encryption is on and the public key is missing.
- age runs on the host when it has one, otherwise in the `cli` image (`MDB_BACKUP_AGE_TOOL`), which
  making the key builds if it is missing.

The PITR repository is encrypted separately: pgBackRest encrypts it before it leaves the machine.

Two things that are not optional on a server:

**Get them off the machine.** A backup on the machine that failed is not a
backup. Set an S3-compatible destination and every dump is copied there after
it is taken:

```
MDB_S3_BUCKET=my-backups
MDB_S3_HOST=s3.us-east-1.amazonaws.com
MDB_S3_REGION=us-east-1
MDB_S3_PROVIDER=AWS
MDB_S3_KEY_ID_FILE=secrets/s3_key_id.txt
MDB_S3_KEY_SECRET_FILE=secrets/s3_key_secret.txt
```

Credentials go in `secrets/`, never in `.env`. A failed push **fails the
backup** rather than being logged: a run that reports success having left
everything on the machine is the exact shape of a backup strategy discovered to
be missing at the worst moment.

PostgreSQL additionally sends its WAL archive and base backups off-site through
pgBackRest's own S3 repository — see below — which is what makes recovery to a
point in time survive losing the host.

**Scheduled verification.** `make verify-backups` restores the latest set into
throwaway containers and asserts the row counts, and raises `backup.verify_failed`
when it cannot. Schedule it on the host (it starts containers, which a sidecar
cannot without the container socket); see *Alerts* below. An unverified backup
is a hypothesis, and the moment you need it is the worst possible time to test it.

## Alerts

Everything that must not fail silently goes through `scripts/alert` (design.md
D-114). It always logs, and with `MDB_ALERT_WEBHOOK_URL` set it POSTs JSON
(`event`, `summary`, `detail`, `host`, `project`, `time`, and a `text` that Slack,
Mattermost and Discord-style incoming webhooks show as is), with
`Authorization: Bearer` from `secrets/alert_webhook_token.txt`, so your receiver
can tell these from anyone else's. `MDB_BACKUP_NOTIFY_URL`, the older setting,
receives every alert too. An unreachable receiver never fails a backup.

| Event | Raised by | When |
|---|---|---|
| `backup.failed` | `scripts/backup`, every run, scheduled or not | a dump, its encryption or its upload failed |
| `disk.low` | `scripts/backup` after each run, `dbpantry watch` | the backup disk is below `MDB_ALERT_DISK_MIN_FREE_PCT` (10%) free |
| `backup.verify_failed` | `make verify-backups` | a dump would not restore, or proved nothing |
| `backup.stale` | `dbpantry watch` | an engine's newest dump is older than `MDB_ALERT_BACKUP_MAX_AGE_HOURS` (default twice the interval with the backup profile) |
| `cert.expiring` | `dbpantry watch` | the toolkit CA, an engine or pooler certificate, or the web CA expires within `MDB_ALERT_CERT_DAYS` (21) |
| `service.down`, `service.unhealthy` | `dbpantry watch` | an engine in the active profiles is not running, or is unhealthy |

`dbpantry watch` (`make watch`) checks once and exits 1 when it raised anything.
`dbpantry install` schedules it, and the restore check, on the host (see
[Start at boot](#start-at-boot)).

## Start at boot

```bash
dbpantry install --print   # show the units; change nothing
dbpantry install
```

`install` starts the stack at boot and stops it at shutdown, runs `dbpantry watch`
every 15 minutes and `dbpantry backup verify` daily at 04:30, all for this home
(design.md D-117):

| System | What it writes |
|---|---|
| Linux | systemd units `dbpantry-<project>.service`, `-watch.timer`, `-verify-backups.timer` and their services in `/etc/systemd/system` (through sudo, running as you) |
| Linux, `--user` | the same units in `~/.config/systemd/user`, no sudo; run `loginctl enable-linger $USER` so they keep running after you log out |
| macOS | launchd agents `com.simtabi.dbpantry.<project>.{up,watch,verify-backups}` in `~/Library/LaunchAgents` |

`<project>` is `COMPOSE_PROJECT_NAME`, so two homes on one host install side by
side. The units name the binary, the home and the kit by absolute path and hold no
secret; run `install` again after moving the binary. `dbpantry uninstall`
removes exactly these units and leaves the stack running. Elsewhere, `install
--print` shows the units to write by hand. The firewall is left alone: by default
nothing is published beyond loopback, and Docker bypasses host firewalls such as
ufw for published ports.

`dbpantry up` also leaves the [dashboard](../guides/dashboard.md) running on
127.0.0.1:8484. `MDB_DASHBOARD=off` in `.env` turns that off.

## Monitoring

```bash
make up PROFILES=pg,mariadb,mongodb,metrics,monitoring,ui
```

`metrics` runs an exporter for each selected engine (it expands to `pg-metrics`,
`mysql-metrics` and so on, as `pooler` does), on the stack's network and published to
nothing: PostgreSQL (`pg-exporter`), MySQL and MariaDB (`mysqld-exporter`,
`mariadb-exporter`), MongoDB (`mongodb-exporter`, Percona's, built into the cli
image so its password comes from a file), and Cassandra itself, whose image loads
the JMX exporter agent on `:9404` (`MDB_CASSANDRA_METRICS=false` leaves it out).

`monitoring` adds a Prometheus (design.md D-115). `up` writes its scrape config
for the engines in `MDB_PROFILES` only, so an engine that is not there is never
reported down, and recreates it when that config or `config/prometheus/rules.yml`
changes. The rules cover an unreachable exporter, an engine its exporter cannot
reach, and connections above 80% of the limit. With the `ui` profile it is at
`https://prometheus.db.localhost` (behind basic auth in prod); it publishes no
port. It shows alerts but delivers none (no Alertmanager is shipped);
`dbpantry watch` delivers the signals that matter most (*Alerts*, above). To use
your own Prometheus, leave `monitoring` off and scrape the exporters.

Worth alerting on, in rough order of how often each one is what actually went
wrong:

| Signal | Why |
|---|---|
| disk free on the data volume | the most common cause of a database that stops |
| connection count vs `max_connections` | you are about to refuse connections |
| replication lag | a replica that is silently far behind is not a replica |
| backup job success **and** verification success | the second one is the one that matters (both are alerts: see *Alerts*) |
| oldest transaction age | long-running transactions block vacuum and grow the disk |

## Rotating secrets and certificates

Engine, pooler and role certificates renew themselves (design.md D-116): within
`MDB_CERT_RENEW_DAYS` (30) of expiry, `dbpantry up` and `dbpantry watch` re-issue
them from the same CA and reload each engine with no restart (pgBouncer keeps the
old pair until it restarts). Schedule `dbpantry watch` (*Alerts*) and nothing
expires unnoticed; a failed renewal raises `cert.renew_failed`. The CA is never
replaced automatically, since every client trusts it: `cert.expiring` warns about
it in time to plan the change. `MDB_CERT_AUTO_RENEW=false` turns renewal off.

```bash
make rotate-secrets     # every database password, applied to running engines
make certs-renew        # server certificates, reloaded without downtime
```

`rotate-secrets` changes the password in the engine and in `secrets/` together,
then verifies the old one no longer works. That verification exists because it
once did not: loopback connections were being trusted by `pg_hba.conf`, so
rotation "succeeded" while the old password kept working. Check 30 now fails the
build on any trust rule anywhere.

Applications reading passwords from `secrets/` at startup need a restart after
rotation.

## Point-in-time recovery

A dump gives you the moment it ran. WAL archiving lets you stop recovery at any
instant the archive covers — including the second before a `DELETE` with no
`WHERE` clause.

```
MDB_PG_PITR=true
MDB_PGBACKREST_REPO_TYPE=s3
MDB_PGBACKREST_S3_BUCKET=my-pgbackrest
MDB_PGBACKREST_S3_ENDPOINT=s3.us-east-1.amazonaws.com
```

**Not a live toggle.** `archive_mode` cannot be reloaded, so enabling PITR takes
effect at the next restart. It is off by default because archiving on a
development machine fills a disk with segments nobody will replay; the prod
profile requires it, and also requires the repository to be `s3` — a local
repository dies with the machine it was protecting.

```bash
make pitr-info                                  # repository and recoverable window
make pitr-backup TYPE=full                      # incr by default
make pitr-restore TO='2026-08-09 12:00:00'      # or TO=latest
```

The repository is encrypted before it leaves the machine and lives in its own
volume rather than inside the data volume — a backup stored inside the thing it
backs up goes when that goes, and `make destroy` would take it.

Restoring rewrites the data directory, so `pitr-restore` requires a typed
confirmation. If you are not certain of the target, restore into a copy first;
[Restore](restore.md) covers that.

### The MySQL family

MariaDB has point-in-time recovery through its binary log:

```
MDB_MARIADB_PITR=true
```

The log is written to its own volume, never inside the data directory, in ROW
format with full row images — `STATEMENT` format replays non-deterministic
statements differently than they ran, so recovery would silently diverge from
the database it is meant to reproduce.

**Recovery targets a coordinate, not a time.**

```bash
make pitr-info ENGINE=mariadb                          # current coordinate
make pitr-restore ENGINE=mariadb TO=binlog.000002:873  # after restoring a dump
```

That is not a stylistic preference. `mariadb-binlog` given several files and
`--stop-datetime` exits after the **first** file and silently skips the rest
([MDEV-35528](https://jira.mariadb.org/browse/MDEV-35528)), so a time-bounded
replay recovers almost nothing while reporting success. A position is exact,
has no timezone interpretation, and `--stop-position` applies to the last file
named — earlier files replay in full, the final one stops at a byte offset.

The procedure is: restore the base dump, then replay. Dumps record the
coordinate they were taken at, so the replay knows where to start.

**MySQL works the same way.** The official image ships no `mysqlbinlog`, so the dbpantry
image adds the one from the matching MySQL client package. Set `MDB_MYSQL_PITR=true` and
use `ENGINE=mysql` (check 108).

## High availability

```bash
make up PROFILES=ha
```

That is three Patroni nodes, a three-member etcd quorum, and HAProxy in front.

**`ha` replaces the `pg` profile rather than joining it.** HAProxy owns the
PostgreSQL port and routes it to whichever node is currently leader. Both name 5432
by default, so `check-env` refuses the pair.

```
MDB_HA_CLUSTER_NAME=mdb-pg
MDB_HA_ETCD_HOSTS=etcd1:2379,etcd2:2379,etcd3:2379
MDB_HAPROXY_WRITE_PORT=5432
MDB_HAPROXY_READ_PORT=5433
```

**etcd needs at least three nodes.** A two-node etcd has *lower* availability
than a single node, because it cannot form a majority after losing one. If you
are not going to run three, do not enable HA — run one well-backed-up node and
be honest about the recovery time.

HAProxy routes by Patroni's REST health check: the write port follows the
primary, the read port the replicas.

### pgAdmin after the prod switch to server mode

A prod stack runs pgAdmin in server mode, with the login `MDB_PGADMIN_EMAIL` and
`secrets/pgadmin_password.txt`. pgAdmin creates that login only when its
database, `/var/lib/pgadmin/pgadmin4.db`, does not exist yet, so a prod stack
first started in desktop mode (before this change) keeps only the desktop user
and the configured login is refused. Remove the database once; the next start
creates the login and loads the server list again. Saved preferences and query
history in that database go with it:

```bash
dbpantry shell pgadmin -- rm -f /var/lib/pgadmin/pgadmin4.db
dbpantry restart pgadmin
```

### etcd over TLS

etcd holds Patroni's leader lock, so a client that can write to it chooses
the primary. With `MDB_HA_ETCD_SCHEME=https` every etcd URL, client and peer,
is TLS, and each member demands a certificate from the toolkit CA of every
client and every other member: Patroni presents `certs/etcd/patroni`, and the
members present their own, `certs/etcd/etcd1` to `etcd3`. `dbpantry certs`
(and `up`) issues them. `init-prod` sets https, and `check-env` refuses prod
with the `ha` profile over http. Dev keeps http, the default, and the same
certificate settings are present but unused. Check 131 boots it.

etcd reads its certificate files again for each new connection, so a renewal
reaches it at once. Patroni copies its own when it starts: after
`make certs-renew`, restart `patroni1` to `patroni3` one at a time, the leader
last (`certs-renew` says so).

An etcd cluster keeps the peer URLs it was created with, so switching an
existing one between http and https needs its volumes removed first. They hold
only Patroni's state, which Patroni writes again on the next start:

```bash
make down
docker volume rm mdb_etcd1_data mdb_etcd2_data mdb_etcd3_data   # mdb = COMPOSE_PROJECT_NAME
make up PROFILES=ha
```

**Pooling under HA.** `make up PROFILES=ha,pooler` adds `pgbouncer`, a pooler in
front of HAProxy's write port, so pooled connections follow the leader through a
failover. It publishes on `MDB_BIND_ADDR:MDB_HA_POOLER_HOST_PORT` (6432) and
takes the same TLS settings as the standalone pooler. Each Patroni node runs a
callback that converges the pooler's role and auth function whenever it becomes
primary (design.md D-72); check 27 proves the pooler reaches the primary before
and after a failover.

```bash
make ha-status              # topology, roles and replication lag
make ha-failover            # controlled switchover, typed confirmation
make ha-reinit NODE=patroni2   # rebuild one replica from the leader
```

`ha-failover` performs a **switchover** on a healthy cluster, not a failover:
it hands the role over cleanly instead of simulating a crash. Using a real
failover on a healthy cluster is how people lose the transactions in flight.

For scripting, `scripts/ha leader` prints the leader's name and
`scripts/ha roles` prints member/role/state, tab separated. Use those rather
than parsing `ha-status`, which is formatted for people and includes the
election history.

### What failover actually costs

A killed leader is replaced in about **20 seconds**, which the harness asserts
on every run. That number is not arbitrary and cannot be tuned to zero:

| Setting | Value | Why |
|---|---|---|
| `ttl` | 20s | The leader lock's lifetime. No election can start before it expires, so **a failover budget at or below the ttl is unreachable by construction.** |
| `loop_wait` | 5s | How often each node re-evaluates. |
| `retry_timeout` | 5s | Patroni requires `ttl >= loop_wait + 2 × retry_timeout`. |

Lower is not automatically better. A short `ttl` makes a brief network stall
look like a dead leader, and demoting a healthy primary costs more than a few
extra seconds of failover would have.

### What will not be promoted

Patroni refuses to promote a replica lagging more than
`maximum_lag_on_failover` (1 MB here), and that is correct — promoting a node
that is behind silently discards the writes it never received. The consequence
worth knowing: **if every replica is behind, there is no election at all.** The
cluster stays leaderless and every node logs "I am not the healthiest node".

That is Patroni working, not failing. Check replication lag with
`make ha-status` before assuming a failover mechanism is broken.

`MDB_PG_SYNC_MODE=on` gives zero data loss on failover, at the cost of every
commit waiting for a replica. That is a real latency cost, and the right answer
depends on your data. Choose it deliberately.

MongoDB and Cassandra have their own replication models and are not covered by
this; a single-node Cassandra with RF=1 is a development setup, not a cluster.

## Upgrades and updates

```bash
make self-update      # the toolkit itself; never touches project data
```

It pulls the toolkit, lists the changes and rebuilds the engine images. If you
update the checkout another way, such as `git pull`, run `make build` yourself:
health checks and boot scripts are baked into the images, so an old image keeps
the old ones. Then `make up` recreates what changed.

Database version upgrades are [their own runbook](upgrade.md).

## Disk space

On Docker, the build cache is the first thing to clear: nothing running needs
it, and the next build is slower because it starts again.

```bash
docker system df          # images, containers, volumes and build cache
docker builder prune -a   # the build cache only
```

The cache and unused images belong to every project on the host, not only
dbpantry, and an image you built yourself cannot be downloaded again.

> **Never run `docker volume prune -a`.** After `make down` no container holds the
> data volumes, so Docker counts your databases as unused and deletes them.

## When something breaks

[Restore](restore.md) is the runbook, and its first section is about not
restoring until you know which problem you have.

---

[← Docs index](../../README.md#documentation)
