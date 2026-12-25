# Open follow-ups

What has not been verified yet, what is left for later, and how to close each item. Updated 2026-12-24. Planned work is on the [roadmap](../roadmap.md).

## Not verified yet

| Item | State | How to close it |
|---|---|---|
| Windows (`dbpantry.exe`) | **Verified live on 2026-12-02 under WSL 1**, in a Windows 11 (24H2, arm64) VM in VMPal: the WSL package 3.0.5 installed (SHA-256 checked), an Alpine 3.24.4 minirootfs imported as a WSL 1 distribution with bash, and the Linux `dbpantry` in `~/.local/bin`. `dbpantry.exe version` runs natively; with no dbpantry in WSL, `status` prints what to install (exit 64); with it, `status` is handed to WSL, which extracts the kit and stops at "no container runtime found" (exit 125); with `DBPANTRY_NO_WSL=1`, `status` is refused with what to do (exit 64). Two defects found there are fixed: the hand-off now puts `~/.local/bin` on `PATH` itself (Alpine's login shell does not), and a native script command is refused before the kit is extracted, not failed on NTFS file modes. Still unverified: anything that needs a container engine, which needs WSL 2, and WSL 2 needs nested virtualization that VMPal gives Linux guests only | On a Windows PC with WSL 2 and Docker Desktop: `dbpantry.exe up`, `status` and `dashboard` opening in a Windows browser ([windows](../runbooks/windows.md)) |
| FreeBSD | **Run on 2026-12-24** on FreeBSD 15.1 arm64, in QEMU through Lima. The binary runs, extracts its kit, and `init` creates the environment, secrets and certificates. As root, Podman 5.8 with Compose 5.5 starts Linux containers and pulls the upstream images. The database engines do not run: PostgreSQL needs `signalfd`, which FreeBSD's Linux emulation refuses, so `initdb` stops with `FATAL: signalfd() failed` (upstream `pgvector` image, without dbpantry). `podman build` also needs `--platform linux/arm64` there, which dbpantry does not pass | Closed as unsupported for running engines on the FreeBSD host itself. Reopen when its Linux emulation supports `signalfd` |
| Incus beyond PostgreSQL and MariaDB | **Verified live on 2026-12-08** (design.md D-137), each in a separate home, through restart, rebuild and down/up, with Docker as the builder and its `FORWARD` policy at DROP: MySQL, MongoDB and Cassandra 11 of 11 steps; PITR 18 of 19 (`pitr restore` is Compose-only); the HA topology 14 of 14, including failover and rejoin | Closed; rerun after an incus-compose upgrade |
| `certs trust` in real trust stores | **Verified on 2026-12-24** on real stores: Debian 12 and Oracle Linux 9 (check 157, on every run), and the Windows 11 user store in a VM, with the same two `certutil.exe` commands. Each refuses the UI certificate before, accepts it after, and refuses it again after `untrust`. On macOS 27 the owner ran `certs --trust`: `security verify-cert` accepted a certificate for `adminer.db.localhost`, refused one for another domain, and Chrome opened a test page with no warning; after `--untrust` the certificate and its trust settings were gone. `certs prune` then removed an old demo's CA there, trust settings included, and left the seven other entries. On 2026-12-25 the dashboard's Clean up old browser certificates ran against a real Debian 12 store: refused without the typed `PRUNE`, then removed the old CA and kept this home's. The same button then ran in Safari on a macOS 27.3.1 VM, with the system's password dialog: cancelled, it reports a failure and removes nothing; answered, it removed the old CA with its trust settings and kept this home's (design.md D-149, which also fixes two defects found there). Not verified: browsers' own NSS stores on Linux | On Linux with Chrome: `dbpantry certs trust`, open `https://adminer.db.localhost` |
| The release workflow | **Rehearsed on 2026-12-24**: in a clone tagged `v0.2.0-rc.1`, GoReleaser built the nine binaries, archives, SBOMs and checksums as the shared `go-release.yml` calls it. Publishing and the provenance attestation need GitHub's own identity, so only the first tag proves them (design.md D-110) | Once Actions runs jobs again: push the first `vX.Y.Z-rc.N` tag and check `gh attestation verify` against its assets |
| CI on the latest changes | GitHub Actions did not start jobs from #45 on, so the work since `main` at `f8c0d69` has been verified locally only. The last full run, for #74 on 2026-12-24: 151 passed, 0 failed, and the 5 Kubernetes checks passed on a kind cluster | The first CI run of the pull request that carries it |

## Waiting on the owner

Each of these needs a decision or a machine only the owner can provide; an agent cannot close them.

| Item | What is needed | Then |
|---|---|---|
| GitHub Actions starts no job | **NEEDS-USER:** the account is locked for billing: every job of #74 on 2026-12-24 was refused, as on #70 to #73, with "your account is locked due to a billing issue", which reaches this public repository too. Until it is lifted, a pull request is merged on a full local `make verify` recorded as a `manual-ci` commit status | Settle the invoice under the account's Billing and plans; the next pull request's CI then runs again |

## Left for later, on purpose

| Item | Why |
|---|---|
| `overrides/<engine>/` stays in the kit | It is tracked, operator-tunable configuration that the generated compose file mounts; it moves to the instance home only with a reason of its own (design.md D-84) |
| Some commands have no dashboard button | Interactive commands (`shell`, `tools`, `forward`, `env use`), commands about the binary or the repository (`self-update`, `dev`, `init`), host file paths (`data import --from`, `data export --to`), and the destructive Compose-only `pitr restore` and `upgrade` stay on the command line (design.md D-111) |
| No Git Bash or PowerShell path on Windows | The scripts need a real bash and the Linux filesystem; WSL 2 is the one supported route ([windows](../runbooks/windows.md)) |
| The dashboard does not measure the container runtime on each refresh | Each refresh stays cheap; a runtime that does not answer shows as unavailable on the page, and `dbpantry doctor` measures it ([API](api.md)) |
| Check 142 does not scan pipes into `head` | Those producers print once (a `find` of one file, one row), so the SIGPIPE race needs a writer still writing; a rule for them needs its own decision (design.md D-143) |
| dbpantry is not run under WSL 2 | WSL 2 needs nested virtualization, which a Windows guest does not get on an Apple silicon Mac. Tried on 2026-12-24 in a throwaway Windows 11 (24H2, arm64) VM: with both Windows features on and WSL 3.0.5 installed, registering Debian as WSL 2 fails with `HCS_E_HYPERV_NOT_INSTALLED`, and `dbpantry.exe up` says what to install (exit 64). A second Windows 11 VM on 2026-12-25 had no virtualization either, and VMPal does not offer it for that guest. VMPal's x64 systems, which run on an emulated PC, report no nested virtualization either (a throwaway CentOS Stream 10 x64 VM; its CPU flags were not read), so an x64 Windows VM was not installed. WSL 1 was verified live (above); a Windows PC is the route if it is wanted |

## Closing an item

Fix it with a failing check first, as for any bug (`CLAUDE.md`), update the page that describes it, and remove its row here in the same change.

---

[← Docs index](../../README.md#documentation)
