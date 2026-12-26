# Roadmap

What is planned next for dbpantry, grouped by what each item needs before work can start. Updated 2026-12-26.

The [production readiness](../design.md#7-decision-log) work is done: encrypted backups (D-113), alerts and `dbpantry watch` (D-114), metrics (D-115), automatic certificate renewal (D-116), `dbpantry install` (D-117), secret stores (D-118), the chart's UIs and restore checks (D-120), and the poolers, exporters, Prometheus and an optional Ingress on Kubernetes (D-130). This page lists what comes after it. What has shipped but is not yet verified everywhere is tracked separately in [open follow-ups](reference/follow-ups.md).

## Ready to start

Nothing at the moment. The two items that were here, `verify-backups` reporting a failed restore and `scripts/upgrade` keeping the MySQL-family password off its command lines, shipped as D-123, along with a fix that lets `make upgrade` upgrade MariaDB at all.

## Needs a Kubernetes cluster

Nothing at the moment. On 2026-12-02, on a kind cluster: checks 61 (CloudNativePG password rotation) and 91 (separate home) passed; the UIs and the restore checks ran for the first time, now check 109, after fixes to pgAdmin, the backup bundle and the restore check (D-129); and the poolers, exporters and Prometheus were added to the chart (D-130), which check 112 runs. Cassandra's metrics followed (D-131, check 132).

## Needs other machines

| Item | Why | Done when |
|---|---|---|
| Windows | The hand-off from `dbpantry.exe` to the Linux binary in WSL is verified live under WSL 1 (2026-12-02, [follow-ups](reference/follow-ups.md)): commands reach the Linux `dbpantry` and stop where a container engine is needed. A Windows VM on an Apple silicon Mac gets no nested virtualization, so no WSL 2 and no engine | On a Windows PC with WSL 2: `dbpantry.exe up` and `dashboard` work, and the dashboard opens in a Windows browser |
| FreeBSD | The binary and `init` work on FreeBSD 15.1 (2026-12-24), but PostgreSQL does not run in its Linux containers: the emulation has no `signalfd` ([follow-ups](reference/follow-ups.md)) | FreeBSD's Linux emulation supports `signalfd`, and `make verify-fast` passes there |

## Suggesting an item

Open an issue on [GitHub](https://github.com/simtabi/dbpantry/issues) describing what you need and why. Work on an item starts with a failing check, as for any change ([contributing](../CONTRIBUTING.md)).

---

[← Docs index](../README.md#documentation)
