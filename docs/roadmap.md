# Roadmap

What is planned next for dbpantry, grouped by what each item needs before work can start. Updated 2026-12-02.

The [production readiness](../design.md#7-decision-log) work is done: encrypted backups (D-113), alerts and `dbpantry watch` (D-114), metrics (D-115), automatic certificate renewal (D-116), `dbpantry install` (D-117), secret stores (D-118), the chart's UIs and restore checks (D-120), and the poolers, exporters, Prometheus and an optional Ingress on Kubernetes (D-130). This page lists what comes after it. What has shipped but is not yet verified everywhere is tracked separately in [open follow-ups](reference/follow-ups.md).

## Ready to start

Nothing at the moment. The two items that were here, `verify-backups` reporting a failed restore and `scripts/upgrade` keeping the MySQL-family password off its command lines, shipped as D-123, along with a fix that lets `make upgrade` upgrade MariaDB at all.

## Needs a working network for image builds

These change what is baked into the engine images, or prove the images themselves, so they need `make build` to reach Docker Hub, the distribution mirrors and the Go module proxy.

| Item | Why | Done when |
|---|---|---|
| A full verification of `main` | The last local run could not rebuild images, so only the checks whose images already existed ran (85 of 104 passed; the failures were missing images and failed pulls) | `make build`, the Trivy scans and the full `make verify` pass on `main`, and the result is recorded as a `manual-ci` status, or as CI once GitHub Actions runs again |

## Needs a Kubernetes cluster

Nothing at the moment. On 2026-12-02, on a kind cluster: checks 61 (CloudNativePG password rotation) and 91 (separate home) passed; the UIs and the restore checks ran for the first time, through checks 109 and 112, after fixes to pgAdmin, the backup bundle and the restore check (D-129); and the poolers, exporters and Prometheus were added to the chart (D-130).

| Item | Why | Done when |
|---|---|---|
| Cassandra's metrics on a cluster | Since D-131 the chart renders a `cassandra-metrics` Service over Cassandra's JMX agent and Prometheus scrapes it, checked offline by check 111; it has not run on a cluster | Prometheus on a cluster reports `cassandra-metrics:9404` up, with a live check like 112 |

## Needs other machines

| Item | Why | Done when |
|---|---|---|
| Windows | The hand-off from `dbpantry.exe` to the Linux binary inside WSL 2 is covered by unit tests and a cross-build only ([Windows](runbooks/windows.md)). A Windows VM on an Apple silicon Mac gets no nested virtualization, so no WSL 2; with WSL 1 the WSL package's install stalled there (2026-12-02, [follow-ups](reference/follow-ups.md)) | On a Windows PC with WSL 2: `dbpantry.exe version`, `up` and `dashboard` work, and the dashboard opens in a Windows browser |
| FreeBSD | The binary builds for amd64 and arm64 and has never been run. Stock FreeBSD 15.1 does not boot to a console under Apple's Virtualization framework, which VMPal uses: the loader runs, then the kernel goes silent (2026-12-02, [follow-ups](reference/follow-ups.md)) | In a QEMU VM with Apple's Hypervisor framework, through Lima's FreeBSD 15.1 template (the researched route, [follow-ups](reference/follow-ups.md)), or on FreeBSD hardware: it runs with bash and Podman, and `make verify-fast` passes there |
| Incus beyond PostgreSQL and MariaDB | On 2026-12-02, on Ubuntu 26.04 with Incus 7.0.2 and incus-compose 1.4.2, `pg,ui` and `mariadb` passed `up`, `status`, `logs`, `backup` and `down`, after the engine images moved to `USER 0` (D-129). MySQL and MongoDB do not start there yet ([follow-ups](reference/follow-ups.md)) | MySQL, MongoDB, Cassandra, HA and PITR run on Incus with a separate home |

## Suggesting an item

Open an issue on [GitHub](https://github.com/simtabi/dbpantry/issues) describing what you need and why. Work on an item starts with a failing check, as for any change ([contributing](../CONTRIBUTING.md)).

---

[← Docs index](../README.md#documentation)
