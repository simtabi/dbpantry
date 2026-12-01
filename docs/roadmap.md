# Roadmap

What is planned next for dbpantry, grouped by what each item needs before work can start. Updated 2026-12-01.

The [production readiness](../design.md#7-decision-log) work is done: encrypted backups (D-113), alerts and `dbpantry watch` (D-114), metrics (D-115), automatic certificate renewal (D-116), `dbpantry install` (D-117), secret stores (D-118), and the chart's UIs and restore checks (D-120). This page lists what comes after it. What has shipped but is not yet verified everywhere is tracked separately in [open follow-ups](reference/follow-ups.md).

## Ready to start

These need only a checkout and the local container runtime.

| Item | Why | Done when |
|---|---|---|
| Report a failed restore in `verify-backups` | It discards the restore's errors, so a restore that failed reads as "the source database was empty; nothing proven". Check 93 met this once on 2026-12-01, and passed on rerun | A restore that exits non-zero is reported as a failure with its error, and a check makes a restore fail on purpose and asserts the failure |
| No MySQL-family password on a command line in `scripts/upgrade` | It still passes `-p<password>` five times, visible in the host's process list while an upgrade runs. Check 87 counts these as exemptions | It reads the secret inside the container into `MYSQL_PWD`, as `certs-renew` does (D-116), and check 87's exemption for it is removed |

## Needs a working network for image builds

These change what is baked into the engine images, or prove the images themselves, so they need `make build` to reach Docker Hub, the distribution mirrors and the Go module proxy.

| Item | Why | Done when |
|---|---|---|
| No MySQL-family password on a command line in the engines' `50-converge.sh` | It passes the root password twice at every engine start (`images/_shared/mysql-family/scripts/50-converge.sh`) | Rebuilt MySQL and MariaDB images read it into `MYSQL_PWD`, check 87's last exemption is gone, and checks 16, 17 and 87 pass on the new images |
| A full verification of `main` | The last local run could not rebuild images, so only the checks whose images already existed ran (85 of 104 passed; the failures were missing images and failed pulls) | `make build`, the Trivy scans and the full `make verify` pass on `main`, and the result is recorded as a `manual-ci` status, or as CI once GitHub Actions runs again |

## Needs a Kubernetes cluster

A local cluster is enough: kind, or OrbStack's Kubernetes.

| Item | Why | Done when |
|---|---|---|
| Run the chart's new parts on a cluster | The UIs and the scheduled restore checks (D-120) are proven by rendering the chart and by running the restore check's command outside a cluster (checks 101 to 103), never on one | On a cluster: pgAdmin, Adminer and phpMyAdmin answer through `kubectl port-forward`, a restore-check Job completes, and `dbpantry backup verify` reports it |
| Run the cluster-only checks | Checks 61 (CloudNativePG password rotation) and 91 (separate home) skip without a cluster | Both pass with `MDB_VERIFY_KIND_CONTEXT` and `MDB_VERIFY_K8S_CONTEXT` set |
| Poolers, Caddy and the exporters on Kubernetes | Under Compose the `pooler`, `metrics` and `monitoring` profiles run pgBouncer and ProxySQL, the Prometheus exporters and Prometheus, and Caddy fronts the UIs. On Kubernetes, `make up` names these profiles as not deployed | A design decision first (which of them belong in the chart, and how a pooler finds its engine's Service), then templates with offline checks like 101 and 102, then a run on a cluster |

## Needs other machines

| Item | Why | Done when |
|---|---|---|
| Windows | The hand-off from `dbpantry.exe` to the Linux binary inside WSL 2 is covered by unit tests and a cross-build only ([Windows](runbooks/windows.md)) | On Windows 11 with WSL 2: `dbpantry.exe version`, `up` and `dashboard` work, and the dashboard opens in a Windows browser |
| FreeBSD | The binary builds for amd64 and arm64 and has never been run | It runs with bash and Podman on FreeBSD, and `make verify-fast` passes there |
| Incus beyond PostgreSQL | Only the `pg` profile has run on Incus ([Incus](guides/incus.md)) | `status`, `logs`, the other engines, HA and PITR run on Incus with a separate home |

## Suggesting an item

Open an issue on [GitHub](https://github.com/simtabi/dbpantry/issues) describing what you need and why. Work on an item starts with a failing check, as for any change ([contributing](../CONTRIBUTING.md)).

---

[← Docs index](../README.md#documentation)
