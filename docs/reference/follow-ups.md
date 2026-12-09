# Open follow-ups

What has not been verified yet, what is left for later, and how to close each item. Updated 2026-12-09. Planned work is on the [roadmap](../roadmap.md).

## Not verified yet

| Item | State | How to close it |
|---|---|---|
| Windows (`dbpantry.exe`) | **Verified live on 2026-12-02 under WSL 1**, in a Windows 11 (24H2, arm64) VM in VMPal: the WSL package 3.0.5 installed (SHA-256 checked), an Alpine 3.24.4 minirootfs imported as a WSL 1 distribution with bash, and the Linux `dbpantry` in `~/.local/bin`. `dbpantry.exe version` runs natively; with no dbpantry in WSL, `status` prints what to install (exit 64); with it, `status` is handed to WSL, which extracts the kit and stops at "no container runtime found" (exit 125); with `DBPANTRY_NO_WSL=1`, `status` is refused with what to do (exit 64). Two defects found there are fixed: the hand-off now puts `~/.local/bin` on `PATH` itself (Alpine's login shell does not), and a native script command is refused before the kit is extracted, not failed on NTFS file modes. Still unverified: anything that needs a container engine, which needs WSL 2, and WSL 2 needs nested virtualization that VMPal gives Linux guests only | On a Windows PC with WSL 2 and Docker Desktop: `dbpantry.exe up`, `status` and `dashboard` opening in a Windows browser ([windows](../runbooks/windows.md)) |
| FreeBSD | The binary builds for amd64 and arm64; it has never been run. On 2026-12-02 FreeBSD 15.1-RELEASE arm64 (disc1, SHA-256 checked) was booted in a VMPal VM: the loader runs and loads the kernel, which then goes silent, also with the virtio GPU disabled (`set hint.vtgpu.0.disabled=1`). Stock FreeBSD/arm64 does not boot to a console under Apple's Virtualization framework, which gives a VM no UART and a GPU without a framebuffer; the reported routes are a patched kernel or 16.0-CURRENT with a virtio console VMPal does not offer ([freebsd-apple-virtualization](https://github.com/tjfontaine/freebsd-apple-virtualization)) | **Recommended (researched 2026-12-02): QEMU with Apple's Hypervisor framework through [Lima](https://lima-vm.io/docs/usage/guests/freebsd/)** (2.1 or later, `limactl start --name=fbsd template:freebsd-15`), which boots FreeBSD's official 15.1 arm64 cloud-init image (`FreeBSD-15.1-RELEASE-arm64-aarch64-BASIC-CLOUDINIT`, SHA-256 checked by the template) and runs commands over SSH (`limactl shell fbsd -- ...`); Lima's own template sets `vmType: qemu` because the image does not boot under VZ. FreeBSD guests in Lima are experimental, with no guest agent or automatic port forwarding. Then: install bash and Podman there and run the binary and `make verify-fast`. Alternatives: plain `qemu-system-aarch64 -M virt,accel=hvf` with the same image and a `cidata` seed disk for nuageinit; or CI with [vmactions/freebsd-vm](https://github.com/vmactions/freebsd-vm) (emulated, slow, billed in private repos). Staying on VZ needs a patched or forked FreeBSD (16.0-CURRENT per freebsd-apple-virtualization, or the [Kestilo](https://codeberg.org/brechanbech/Kestilo) 15.1 fork) and a virtio serial console VMPal does not offer |
| Incus beyond PostgreSQL and MariaDB | **Verified live on 2026-12-08** (design.md D-137), each in a separate home, through restart, rebuild and down/up, with Docker as the builder and its `FORWARD` policy at DROP: MySQL, MongoDB and Cassandra 11 of 11 steps; PITR 18 of 19 (`pitr restore` is Compose-only); the HA topology 14 of 14, including failover and rejoin | Closed; rerun after an incus-compose upgrade |
| `certs trust` in a real trust store | Every platform (macOS keychain, Linux system and NSS stores, Windows user store under WSL) is covered by check 92 against stub tools only; the UIs' certificates were verified against the web CA on the demo, but no real store has had the root added yet | Run `dbpantry certs trust` on macOS, Ubuntu, Fedora and WSL 2, then open a UI in a browser with no warning ([getting started](../guides/getting-started.md)) |
| The release workflow | The shared `go-release.yml` and the provenance attestation are proven only on GitHub, at the first tag (design.md D-110) | Push the first `vX.Y.Z-rc.N` tag and check `gh attestation verify` against its assets |
| CI on the latest changes | GitHub Actions did not start jobs from #45 on, so the work since `main` at `f8c0d69` has been verified locally only (full `make verify`: 86 passed, 1 skipped) | The first CI run of the pull request that carries it |

## Known issues

Found by the review of PR 64 on 2026-12-09, by reading the code; neither has been reproduced on a container engine yet.

| Issue | Effect | How to close it |
|---|---|---|
| `up` refuses after the other home is deleted | `mdb_project_other_home` (`scripts/runtime-lib.sh`) lists exited containers too. When the home that made them has been deleted, their `/run/secrets` source no longer resolves, so it differs from this home's and `up` refuses with "run down from that home first", which is no longer possible. `make down` from this home clears it. Unchecked: whether Docker Desktop reports bind-mount sources with a `/host_mnt` prefix, which would make every second `up` refuse | Reproduce with two homes and a deleted one, write the failing check, then ignore sources that no longer exist, or name `make down` from this home as the remedy |
| pg's convergence probes TCP on 127.0.0.1 | `images/pg/scripts/50-converge.sh` waits with `pg_isready -h 127.0.0.1`. An override in a mounted `90-local.conf` with `listen_addresses = ''`, or a list without 127.0.0.1, makes convergence wait its 300s and mark the container `converge-failed`, where the old socket probe passed | Write the failing check with such an override, then probe the socket once the init server is gone, or document that `listen_addresses` must include 127.0.0.1 |

## Left for later, on purpose

| Item | Why |
|---|---|
| `overrides/<engine>/` stays in the kit | It is tracked, operator-tunable configuration that the generated compose file mounts; it moves to the instance home only with a reason of its own (design.md D-84) |
| Some commands have no dashboard button | Interactive commands (`shell`, `tools`, `forward`, `env use`), commands about the binary or the repository (`self-update`, `dev`, `init`), host file paths (`data import --from`, `data export --to`), and the destructive Compose-only `pitr restore` and `upgrade` stay on the command line (design.md D-111) |
| No Git Bash or PowerShell path on Windows | The scripts need a real bash and the Linux filesystem; WSL 2 is the one supported route ([windows](../runbooks/windows.md)) |
| The dashboard does not measure the container runtime on each refresh | Each refresh stays cheap; a runtime that does not answer shows as unavailable on the page, and `dbpantry doctor` measures it ([API](api.md)) |

## Closing an item

Fix it with a failing check first, as for any bug (`CLAUDE.md`), update the page that describes it, and remove its row here in the same change.

---

[← Docs index](../../README.md#documentation)
