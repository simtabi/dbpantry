# Getting started

From a fresh clone to an application talking to a database, in about a minute once the images exist.
The first `make up` builds each engine image locally, which took about 8 minutes for PostgreSQL and
MySQL together on an Apple Silicon Mac (measured 2026-11-17); later boots reuse them.

Assumes [installation](installation.md) is done and `make verify-structure`
passes.

## The one command

```bash
make start PROFILES=pg,mysql PROJECTS=myapp
```

That boots the profiles and waits until they are healthy, provisions `myapp` on every engine in
them (`PROJECTS=myapp:pg,billing` names one engine for a project), then serves the dashboard
until Ctrl-C. Ctrl-C stops the dashboard only; the stack keeps running. Every step is
idempotent, so running it again changes nothing and reuses each project's passwords. In a script
or CI, add `NO_DASHBOARD=1` to stop after provisioning. The sections below are the same steps
one at a time.

## 1. Start what you need

```bash
make up PROFILES=pg,ui
```

Profiles are opt-in, one per engine, so a laptop is never running six databases
to serve one project. Available: `pg`, `mysql`, `mariadb`, `mongodb`,
`cassandra`, plus `ui`, `pooler`, `backup`, `metrics`, `monitoring`, `ha` and `prod`.
`ferretdb` is declared, but its image is not built yet and `check-env` refuses it.

```bash
make status
```

## 2. Provision a project

```bash
make new-project NAME=myapp
```

That one command creates the database, an owner role with least privilege, a
read-only companion role, the configured extensions, and prints a paste-ready
connection block:

```
DB_CONNECTION=pgsql
DB_HOST=pg
DB_PORT=5432
DB_DATABASE=myapp
DB_USERNAME=myapp_user
DB_PASSWORD=
```

The block leaves the password empty and names the file that holds it,
`secrets/pg_myapp_user_password.txt`. Add `SHOW_SECRETS=1`
(`dbpantry project new --show-secrets`) to print it in the block. Passwords are
generated, written to `secrets/` and never committed: the secret scan fails the
build on a literal credential in any tracked file.

`DB_HOST` is the service name because your application container joins the
toolkit network. From the host it is `127.0.0.1`.

For another engine, the command is the same:

```bash
make new-project NAME=myapp ENGINE=mysql
make new-project NAME=myapp ENGINE=mongodb
make new-project NAME=myapp ENGINE=cassandra
```

The owner role and the read-only role get **different** passwords, both written
to `secrets/`. They are separate principals, and sharing one credential would
mean a leak of the read-only role is a leak of the writable one.

On PostgreSQL, `CREATOR=1` (`dbpantry project new --creator`) adds a third
role, `<name>_user_creator`: it logs in and can create databases and roles, and
is not a superuser, like the admin a managed PostgreSQL service hands you. Use
it for a tool or test suite that manages databases and accounts. It gets its
own password file, and `project drop` removes it.

## 3. Connect

The dashboard shows all of this in one place. `make up` leaves it running and prints its
sign-in link; open that link on `127.0.0.1` or `localhost` only.
Each project's page has its paste-ready `.env` block (the password blurred until you show it,
with a copy button), the compose snippet that joins the network, and its roles, password files
and extensions. The Connect page explains the publish modes, TLS and the shells.

A shell, without needing a client installed on your machine:

```bash
make psql                    # as the superuser
scripts/runtime exec pg psql -U myapp_user -d myapp   # as the project role
make mysql
make mariadb
```

These connect over the unix socket rather than TCP — faster, and it removes a
network surface entirely.

### Nothing is published by default

`MDB_PUBLISH=none` is the default, so no database port is bound on the host. The
UIs still listen on 127.0.0.1. For the engines that is the one setting that cannot
conflict with software you already run, and it is how
applications are meant to connect anyway — join the network and use the service
name, exactly as the block above prints:

```yaml
networks:
  default:
    external: true
    name: mdb_net
```

**For a GUI client that cannot join the compose network**, publish, in `.env` (these two are read
from the env file only; a different value on the command line, such as `MDB_PUBLISH=direct make up`,
is refused rather than ignored):

```
MDB_PUBLISH=direct     # each engine gets its own host port
MDB_PORT_BASE=54000    # PostgreSQL 54000, MySQL 54001, MariaDB 54002, ...
```

or put everything behind one front door:

```
MDB_PUBLISH=proxy      # Caddy owns the ports and forwards to the engines
```

Either way a port is `MDB_PORT_BASE + offset`, so if 54000 is taken you move
one number and every engine follows. Ports bind to loopback only, which is
deliberate: an engine reachable from the network the moment it starts is how
development databases end up on the internet.

The browser UIs are on <https://adminer.db.localhost> under the `ui` profile — Adminer
for the SQL engines, plus per-engine consoles. Their certificates come from a web CA
the toolkit generates in `certs/web/`, which can sign for localhost names only. Trust it
once and browsers accept every UI without a warning:

```bash
make certs-trust        # dbpantry certs trust; macOS asks for your password
```

On Linux, most browsers read stores of their own, not the system's. `certs-trust` writes them all: Chrome,
Chromium, Brave, Edge, Vivaldi and Opera, and every profile of Firefox and its forks, from a package, a
snap or a flatpak. It needs `certutil`, so install `libnss3-tools` (Debian, Ubuntu) or `nss-tools`
(Fedora, Oracle Linux) first. Three things to know there:

- Start a new browser once before you run it, and run it again after you add a Firefox profile: a store
  exists only from the first start.
- Restart a browser that is open, so it reads its store again.
- A Firefox profile with a primary password locks its store. `certs-trust` names that profile and fails;
  import `certs/web/root.crt` there in Firefox's certificate settings.

On macOS and Windows, Firefox reads the system's store as Safari, Edge and Chrome do. If it still warns,
turn on **Settings › Privacy & Security › Certificates › Allow Firefox to automatically trust third-party
root certificates you install**.

`make certs-untrust` removes it. A deleted home or an old demo leaves its own CA trusted:
`make certs-list` shows every one this machine trusts, and `make certs-prune` removes those that
are not this home's, after you type `PRUNE`. The dashboard has the same four actions under
**Operations › Security**.

When `MDB_CADDY_HTTPS_PORT` moves HTTPS off 443, the UIs
are at `https://adminer.db.localhost:<port>/`, and `http://` on the HTTP port redirects there.

## 4. Isolation is real, and worth confirming

Roles cannot reach each other's databases. That is not a convention here, it is
enforced and tested — `myapp` connecting to `otherapp` is refused. If you have
two projects, try it; the harness does.

## 5. Back up before you need to

```bash
make backup ENGINE=pg DB=myapp     # one database
make backup-all                    # every database on every running engine
make verify-backups                # restore them into throwaway containers
```

`verify-backups` is the one that matters. It restores the latest dumps into
disposable containers and asserts the row counts came back, because a backup
nobody has restored is a hypothesis. Run it before you rely on the backups, not
after you need them.

Set `MDB_BACKUP_ENCRYPT=true` to encrypt every dump with age. `make backup-key` makes the
key pair. Keep a copy of `keys/backup.age-identity` off this machine, because a restore
needs it.

## Where to go next

| You want to | Read |
|---|---|
| Understand every setting | [Configuration](configuration.md) |
| Put this on a VPS | [Operations](../runbooks/operations.md) |
| Handle a thousand connections | [Connection pooling](pooling.md) |
| Restore under pressure | [Restore](../runbooks/restore.md) |
| Move an existing database in | [Onboarding](../runbooks/onboarding.md) |
| Change PostgreSQL major version | [Upgrade](../runbooks/upgrade.md) |
| Add a database engine | [Adding an engine](adding-an-engine.md) |

---

[← Docs index](../../README.md#documentation)
