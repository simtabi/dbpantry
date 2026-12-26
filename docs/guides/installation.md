# Installation

What you need before `make up`, and what to do when the usual things go wrong.

## Requirements

| | Minimum | Notes |
|---|---|---|
| A container runtime | Docker 24 / Podman 4.7 / nerdctl 1.x | Plus a Compose v2-compatible implementation. See [Container runtimes](runtimes.md) |
| RAM for the runtime's VM | 4 GB | 8 GB if you run Cassandra, which alone wants ~2 GB |
| Disk | 20 GB | Images are large; PostgreSQL alone with extensions is ~1 GB per major |
| `make` | any | Preinstalled on macOS and Linux; on Windows see [windows.md](../runbooks/windows.md) |
| `bash` | 3.2 | macOS ships 3.2 from 2007 and every script here supports it |
| `python3` | any 3.x | Picks a free subnet for the stack; macOS's command line tools and most Linux distributions include it |
| Go | the version in `src/go.mod` (1.27) | Every make target runs the `dbpantry` binary, which `make` builds from `src/` on first use ([Command line](../reference/cli.md)) |

Check the first one:

```bash
scripts/runtime info
```

This shows which runtime and Compose dbpantry will use. Docker, OrbStack,
Colima, Rancher Desktop, Podman and nerdctl all work, and `CONTAINER_RUNTIME`
chooses between them ([Container runtimes](runtimes.md)). If it reports that
the engine is unreachable, stop here. Nothing in this toolkit works without a
running engine, and it will tell you so rather than pretending otherwise.

## Platforms

Everything runs on **amd64 and arm64**, including Apple Silicon, and CI proves
both. Every engine image and every PostgreSQL extension builds on each
([design.md](../../design.md), section 4).

**Emulation is not supported.** Running an amd64 image under QEMU on Apple
Silicon appears to work and then corrupts data under load. Use images built for
the machine they run on, which is what `make build` makes.

## Install

```bash
git clone https://github.com/simtabi/dbpantry.git
cd dbpantry
make init
```

`make init` is the only step that is not idempotent-by-design, because it
generates your secrets. It:

1. copies `.env.example` to `.env` if you have no `.env` (yours is never overwritten)
2. generates a random password per engine into `secrets/`
3. generates a local CA and server certificates into `certs/`
4. generates `compose.engines.yml` from the engine descriptors

`secrets/` and `certs/` are gitignored, and check 03 fails the build if anything
in them is ever tracked.

## First run

```bash
make up
```

That starts PostgreSQL, the browser UIs (Adminer, phpMyAdmin and pgAdmin, behind
Caddy) and the dashboard. Other engines start when you ask:

```bash
make up PROFILES=pg,mysql,mongodb,ui
```

Profiles are the engine names — `pg`, `mysql`, `mariadb`, `mongodb`,
`cassandra` — plus `ui`, `pooler`, `backup`, `metrics`, `monitoring`, `ha` and
`prod`. `ferretdb` is declared, but its image is not built yet and `check-env`
refuses it.
See [Configuration](configuration.md).

## Run from the binary alone

Download the binary for your platform from the
[GitHub release](https://github.com/simtabi/dbpantry/releases) and check it
against the release's `checksums.txt`:

```bash
shasum -a 256 -c checksums.txt --ignore-missing
```

Or build it: `make cross` builds every release target into
`build/<os>/dbpantry_<os>_<arch>` (`.exe` on Windows) with `build/checksums.txt`
(`cd build && shasum -a 256 -c checksums.txt`), and `make kit && make dbpantry`
builds `build/<os>/dbpantry` for this machine, with the kit inside it:
the scripts, compose files, engines and image sources. Copied anywhere and run
where there is no checkout, it extracts the kit to
`~/.config/dbpantry/kit/<version>` and keeps the instance (`.env`, `secrets/`,
`certs/`, `backups/`) in `~/.config/dbpantry`:

```bash
dbpantry init
dbpantry start --profiles pg --project myapp
```

The kit is checked against its checksums on every run and extracted again if
anything in it changed. `--home DIR` or `DBPANTRY_HOME` use another home. Two
homes on one host need different project names
(`COMPOSE_PROJECT_NAME` in each home's `.env`): `up` refuses a project that another existing home has
containers in, and names that home. If that home has been deleted without
`down`, `up` takes its containers over, says so, and reuses its volumes, with
the data and passwords that home created (check 137). Images
are built locally on the first `up`, from the image sources in the kit, and any
image that goes missing later is built again on the next `up` (design.md D-85,
D-111).

The dashboard comes from the same binary: `dbpantry dashboard` prints a launch
URL on `127.0.0.1:8484`.

| System | Binary | What it needs |
|---|---|---|
| macOS (amd64, arm64, universal) | `dbpantry_macos_*` | a container runtime ([runtimes](runtimes.md)) |
| Linux (amd64, arm64) | `dbpantry_linux_*` | bash and a container runtime |
| Windows (amd64, arm64) | `dbpantry_windows_*.exe` | WSL 2 with the Linux binary inside it ([windows](../runbooks/windows.md)) |
| FreeBSD (amd64, arm64) | `dbpantry_freebsd_*` | bash, and an engine on another machine: PostgreSQL does not run under FreeBSD's Linux emulation ([follow-ups](../reference/follow-ups.md)) |

On Windows, `dbpantry.exe` runs each command through the Linux `dbpantry` inside
WSL 2 and tells you what to install when it cannot. `dbpantry.exe dashboard`
then serves from WSL and opens in a Windows browser, because WSL 2 forwards its
ports to Windows' `localhost`.

## Verify the install

```bash
make verify
```

This is the same harness CI runs. It is slow the first time because it builds
images; afterwards most checks are seconds. If it passes, your install is
correct — not "probably correct".

## Start at boot

`make install` starts the stack at boot, checks it every 15 minutes and verifies
the backups daily. `make install-print` shows the units first, and
`make uninstall` removes them. See [Operations](../runbooks/operations.md#start-at-boot).

## Uninstall

```bash
make uninstall       # remove the boot units, if you installed them
make certs-untrust   # stop trusting the web CA, if you trusted it
make down            # stop, keep data
make destroy         # after make down: delete the data volumes; asks first
```

`make destroy` deletes the data volumes and keeps the point-in-time recovery
volumes; `dbpantry destroy --all --include-recovery` deletes those too. It asks
you to type `DESTROY ALL`, because "I have run this in the wrong terminal" is a
real way to lose a day.

## When it goes wrong

**`make: command not found` on Windows.** Use WSL2. See [windows.md](../runbooks/windows.md).

**Port already in use.** `make up` refuses before starting anything and names
the port and the setting:

```
check-env port(s) already in use on this machine:
       8080 (MDB_ADMINER_HOST_PORT)
```

With the defaults only the UIs bind host ports: 80 and 443 (Caddy), 8080
(Adminer), 8081 (phpMyAdmin) and 8082 (pgAdmin). Either stop what holds the
port, or move ours in `.env`:

```
MDB_ADMINER_HOST_PORT=8090
```

Find what holds a port with `lsof -nP -iTCP:8080 -sTCP:LISTEN` on macOS, or
`ss -ltnp` on Linux. Ports your own stack already publishes are not flagged —
`make up` on a running stack rebinds them.

**A container starts and immediately exits.** Read the logs before anything
else; every engine here logs why.

```bash
scripts/runtime compose logs pg --tail 50
```

**MongoDB 8.0 or 9.0 crash-loops on start.** That is a known upstream
incompatibility with Linux kernels 6.19 to 7.0.13 (SERVER-121912). MongoDB
exempts 7.0.14 and later, but by the version `uname -r` reports, and Ubuntu's
7.0 kernels all report 7.0.0 (SERVER-136848). Check with
`scripts/runtime ctr run --rm docker.io/library/alpine uname -r`. On an affected kernel, use the default, 7.0.

**A service is `unhealthy`, but its log shows it working.** Look at its last
health probes:

```bash
docker inspect --format '{{range .State.Health.Log}}{{.Start}} {{.End}} exit {{.ExitCode}}{{println}}{{end}}' CONTAINER
```

`exit -1` means the probe ran out of time, not that the service failed. That time
includes starting the probe inside the container, which can take many seconds on
an overloaded host. Every probe has 30 seconds. If yours stop at 3 or 5, the
image is older than that change: run `make build`, then `make up`. If they stop
at 30, the host is short of CPU or disk.

**Cassandra never becomes healthy.** It is almost always memory. Cassandra needs
about 2 GB to itself; give the runtime 8 GB or raise `MDB_CASSANDRA_HEAP`.

**`make build` fails on a PostgreSQL extension.** Every extension builds on amd64
and arm64, so that is a bug worth reporting.

---

[← Docs index](../../README.md#documentation)
