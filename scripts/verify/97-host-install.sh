#!/usr/bin/env bash
# verify: dbpantry install writes boot and schedule units for systemd (system or --user) and launchd that name the binary, home and kit explicitly, enables them, and uninstall removes exactly those
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Production readiness phase 5 (.claude/design/dbpantry/prod-ready, design.md
# D-117). Nothing started the stack at boot or ran `dbpantry watch` and
# `verify-backups` on a schedule; the runbook left it to the operator.
# scripts/install-host writes the units and enables them. Run here against stub
# systemctl, launchctl and sudo under a scratch root (MDB_INSTALL_ROOT) and
# home, so no real unit is written.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-install.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
stubs="$tmp/bin"; sys="$tmp/sys"; userhome="$tmp/user"; log="$tmp/calls.log"
home="$tmp/inst"; bin="$tmp/opt/dbpantry"
mkdir -p "$stubs" "$sys/etc/systemd/system" "$userhome" "$home" "$(dirname "$bin")"
# The units carry normalized paths; TMPDIR often ends in a slash.
tmp="$(cd "$tmp" && pwd)"; stubs="$tmp/bin"; sys="$tmp/sys"; userhome="$tmp/user"; log="$tmp/calls.log"
home="$tmp/inst"; bin="$tmp/opt/dbpantry"
cp .env.example "$home/.env"
printf '\nCOMPOSE_PROJECT_NAME=shop\n' >> "$home/.env"
printf '#!/bin/sh\n' > "$bin"; chmod +x "$bin"

for t in systemctl launchctl plutil loginctl; do
    # shellcheck disable=SC2016  # expanded in the stub
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "%s" "$*" >> "$STUB_LOG"\n' "$t" > "$stubs/$t"
done
cat > "$stubs/sudo" <<'STUB'
#!/usr/bin/env bash
printf 'sudo %s\n' "$*" >> "$STUB_LOG"
exec "$@"
STUB
cat > "$stubs/uname" <<'STUB'
#!/usr/bin/env bash
case "$1" in -s) printf '%s\n' "$STUB_S" ;; *) printf 'x\n' ;; esac
STUB
cat > "$stubs/id" <<'STUB'
#!/usr/bin/env bash
case "$1" in -un) printf 'operator\n' ;; -u) printf '501\n' ;; *) /usr/bin/id "$@" ;; esac
STUB
chmod +x "$stubs"/*

# run OS ARGS... -- scripts/install-host on a stub platform; calls in $log.
run() {
    local os="$1"; shift
    : > "$log"
    env -i PATH="$stubs:/usr/bin:/bin" HOME="$userhome" MDB_HOME="$home" MDB_INSTALL_ROOT="$sys" \
        STUB_LOG="$log" STUB_S="$os" bash scripts/install-host --bin "$bin" "$@" 2>&1
}
calls() { cat "$log"; }
# Matched with a here-string: a cat piped into `grep -q` can lose a match (check 118).
called() { grep "$@" <<<"$(calls)"; }
unitdir="$sys/etc/systemd/system"
units=(dbpantry-shop.service dbpantry-shop-watch.service dbpantry-shop-watch.timer
       dbpantry-shop-verify-backups.service dbpantry-shop-verify-backups.timer)

# 1. --print writes and enables nothing.
out="$(run Linux --print)" || vfail "install-host --print failed: $out"
[[ -z "$(ls -A "$unitdir")" ]] || vfail "--print wrote files: $(ls "$unitdir")"
[[ -z "$(calls)" ]] || vfail "--print ran commands: $(calls)"
[[ "$out" == *"[Unit]"* && "$out" == *"[Timer]"* ]] || vfail "--print shows no units"
vinfo "--print shows the units and writes nothing"

# Escaped bug (2026-12-08, about 1 run in 38 on macOS's /bin/bash 3.2):
# --print wrote each unit inside the loop that reads systemd_units through a
# process substitution. When that child exited mid-write, its SIGCHLD broke the
# write: "printf: write error: Interrupted system call", exit 1. It needs a
# pipe that can block, as a $(...) capture is (/dev/null never blocks), and one
# run rarely shows it, so --print runs 300 times here, under the host's bash.
fails=0
for _ in $(seq 1 300); do
    printed="$(run Linux --print)" || fails=$(( fails + 1 ))
    [[ "$printed" == *"[Timer]"* ]] || fails=$(( fails + 1 ))
done
(( fails == 0 )) || vfail "install-host --print failed $fails of 300 runs (an interrupted write)"
vinfo "--print succeeded 300 times in a row"

# 2. Linux, system units: five files named for the project, each naming the
# binary, home and kit by absolute path, and none holding a secret.
printf 'keep me\n' > "$unitdir/other.service"
out="$(run Linux)" || vfail "install-host failed on Linux: $out"
for u in "${units[@]}"; do [[ -s "$unitdir/$u" ]] || vfail "no $u in /etc/systemd/system"; done
grep -q "^ExecStart=$bin --home $home --root $MDB_ROOT --plain up\$" "$unitdir/dbpantry-shop.service" \
    || vfail "the boot unit does not run up with the binary, home and kit: $(grep ExecStart "$unitdir/dbpantry-shop.service")"
grep -q "^ExecStop=$bin --home $home --root $MDB_ROOT --plain down\$" "$unitdir/dbpantry-shop.service" \
    || vfail "the boot unit does not stop the stack"
grep -q '^User=operator$' "$unitdir/dbpantry-shop.service" || vfail "the boot unit does not run as the installing user"
grep -q 'After=.*docker.service' "$unitdir/dbpantry-shop.service" || vfail "the boot unit does not start after the container engine"
grep -q "watch\$" "$unitdir/dbpantry-shop-watch.service" || vfail "the watch unit does not run watch"
grep -q 'OnUnitActiveSec=15min' "$unitdir/dbpantry-shop-watch.timer" || vfail "watch is not every 15 minutes"
grep -q 'backup verify$' "$unitdir/dbpantry-shop-verify-backups.service" || vfail "the verify unit does not run backup verify"
grep -q 'OnCalendar=\*-\*-\* 04:30:00' "$unitdir/dbpantry-shop-verify-backups.timer" || vfail "backup verify is not daily at 04:30"
grep -qiE 'password|secret|token' "$unitdir"/dbpantry-shop* && vfail "a unit names a secret"
called -q 'systemctl daemon-reload' || vfail "systemd was not reloaded"
called -qx 'systemctl enable dbpantry-shop.service' || vfail "the boot unit was not enabled: $(calls | tr '\n' ';')"
called -qx 'systemctl enable --now dbpantry-shop-watch.timer dbpantry-shop-verify-backups.timer' \
    || vfail "the timers were not enabled and started: $(calls | tr '\n' ';')"
called -q '^sudo ' || vfail "system units were written without sudo"
vinfo "Linux: boot unit and two timers written, absolute paths, no secret, enabled through sudo"

# 3. A second install is the same; uninstall removes exactly ours.
before="$(cat "$unitdir"/dbpantry-shop* | cksum)"
run Linux >/dev/null || vfail "a second install failed"
[[ "$(cat "$unitdir"/dbpantry-shop* | cksum)" == "$before" ]] || vfail "a second install changed the units"
run Linux --uninstall >/dev/null || vfail "uninstall failed"
for u in "${units[@]}"; do [[ ! -e "$unitdir/$u" ]] || vfail "uninstall left $u"; done
[[ -s "$unitdir/other.service" ]] || vfail "uninstall removed a unit that is not dbpantry's"
called -qx "sudo systemctl disable --now dbpantry-shop-watch.timer dbpantry-shop-verify-backups.timer" \
    || vfail "uninstall did not stop and disable the timers: $(calls | tr '\n' ';')"
# The boot unit is disabled, not stopped: stopping it runs its ExecStop, which
# would take the stack down. Uninstall leaves the stack as it is.
called -qx "sudo systemctl disable dbpantry-shop.service" \
    || vfail "uninstall did not disable the boot unit (or stopped it): $(calls | tr '\n' ';')"
vinfo "install is repeatable; uninstall removes exactly its five units"

# 4. Linux --user: the user's systemd, no sudo, no User= line.
out="$(run Linux --user)" || vfail "install-host --user failed: $out"
udir="$userhome/.config/systemd/user"
for u in "${units[@]}"; do [[ -s "$udir/$u" ]] || vfail "--user wrote no $u"; done
grep -q '^User=' "$udir/dbpantry-shop.service" && vfail "a user unit sets User="
called -q '^sudo ' && vfail "--user used sudo"
called -q 'systemctl --user enable --now dbpantry-shop-watch.timer' || vfail "--user did not enable the timers with systemctl --user"
[[ "$out" == *"loginctl enable-linger"* ]] || vfail "--user does not say how to keep units running after logout"
vinfo "Linux --user: the user's systemd, no sudo"

# 5. macOS: three launchd agents in the user's LaunchAgents, loaded.
out="$(run Darwin)" || vfail "install-host failed on macOS: $out"
adir="$userhome/Library/LaunchAgents"
for p in up watch verify-backups; do
    f="$adir/com.simtabi.dbpantry.shop.$p.plist"
    [[ -s "$f" ]] || vfail "no $(basename "$f")"
    grep -q "<string>$bin</string>" "$f" || vfail "$(basename "$f") does not run the binary"
done
grep -q '<key>RunAtLoad</key>' "$adir/com.simtabi.dbpantry.shop.up.plist" || vfail "the up agent does not run at login"
grep -q '<integer>900</integer>' "$adir/com.simtabi.dbpantry.shop.watch.plist" || vfail "watch is not every 900s"
grep -q '<key>Hour</key>' "$adir/com.simtabi.dbpantry.shop.verify-backups.plist" || vfail "backup verify is not on a calendar"
called -q 'launchctl bootstrap gui/501 ' || vfail "the agents were not loaded: $(calls | tr '\n' ';')"
called -q '^sudo ' && vfail "macOS used sudo"
run Darwin --uninstall >/dev/null || vfail "uninstall failed on macOS"
[[ -z "$(ls -A "$adir" 2>/dev/null)" ]] || vfail "uninstall left agents: $(ls "$adir")"
called -q 'launchctl bootout gui/501/com.simtabi.dbpantry.shop.watch' || vfail "uninstall did not unload the agents"
vinfo "macOS: three agents in LaunchAgents, loaded and unloaded; no sudo"

# 6. Anything else is refused with the units to write by hand.
out="$(run FreeBSD)" && vfail "an unsupported system reported success"
[[ "$out" == *"--print"* ]] || vfail "an unsupported system was not told about --print: $out"
