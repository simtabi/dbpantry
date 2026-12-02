# Open follow-ups

What has not been verified yet, what is left for later, and how to close each item. Updated 2026-12-02. Planned work is on the [roadmap](../roadmap.md).

## Not verified yet

| Item | State | How to close it |
|---|---|---|
| Windows (`dbpantry.exe`) | The hand-off to the Linux `dbpantry` inside WSL 2 is covered by unit tests and a cross-build only. WSL 2 needs nested virtualization, which VMPal gives Linux guests only (M3 or later), never Windows. On 2026-12-02 a Windows 11 VM had the WSL 1 component enabled, but installing the WSL package (3.0.5, arm64) left `msiexec` idle until the VM stopped answering under memory pressure | On a Windows PC with WSL 2, or a Windows VM with WSL 1: `dbpantry.exe version`, `doctor`, and `dashboard` opening in a Windows browser; `up` needs Docker, so WSL 2 ([windows](../runbooks/windows.md)) |
| FreeBSD | The binary builds for amd64 and arm64; it has never been run. On 2026-12-02 FreeBSD 15.1-RELEASE arm64 (disc1, SHA-256 checked) was booted in a VMPal VM: the loader runs and loads the kernel, which then goes silent, also with the virtio GPU disabled (`set hint.vtgpu.0.disabled=1`). Stock FreeBSD/arm64 does not boot to a console under Apple's Virtualization framework, which gives a VM no UART and a GPU without a framebuffer; the reported routes are a patched kernel or 16.0-CURRENT with a virtio console VMPal does not offer ([freebsd-apple-virtualization](https://github.com/tjfontaine/freebsd-apple-virtualization)) | On FreeBSD hardware, or a hypervisor with a serial or VGA console (UTM's QEMU backend, bhyve): run it with bash and Podman |
| Incus beyond PostgreSQL and MariaDB | On 2026-12-02 `pg,ui` and `mariadb` passed `up`, `status`, `logs`, `backup` and `down` on Incus (after the `USER 0` fix, check 113). Cassandra, HA, PITR and a separate home have not run there | Run them as in [Incus](../guides/incus.md) |
| MySQL on Incus | With `USER 0` its volume is created, but the container never becomes healthy: the official entrypoint loops running `chown` over files under `/dev` ("Operation not permitted"), which suggests its data-directory lookup comes back empty there; MariaDB, from the same family, starts | Reproduce on Incus with the entrypoint traced (`bash -x`), find what `mysql_get_config datadir` returns, then a failing check and the fix |
| `certs trust` in a real trust store | Every platform (macOS keychain, Linux system and NSS stores, Windows user store under WSL) is covered by check 92 against stub tools only; the UIs' certificates were verified against the web CA on the demo, but no real store has had the root added yet | Run `dbpantry certs trust` on macOS, Ubuntu, Fedora and WSL 2, then open a UI in a browser with no warning ([getting started](../guides/getting-started.md)) |
| The release workflow | The shared `go-release.yml` and the provenance attestation are proven only on GitHub, at the first tag (design.md D-110) | Push the first `vX.Y.Z-rc.N` tag and check `gh attestation verify` against its assets |
| CI on the latest changes | GitHub Actions did not start jobs from #45 on, so the work since `main` at `f8c0d69` has been verified locally only (full `make verify`: 86 passed, 1 skipped) | The first CI run of the pull request that carries it |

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
