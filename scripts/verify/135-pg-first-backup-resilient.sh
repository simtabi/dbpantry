#!/usr/bin/env bash
# verify: PostgreSQL's first PITR backup waits long enough for WAL under load, retries, and logs why it failed
# tags: fast structure pg pitr
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (full verify under load, OrbStack, 2026-12-09): check 37 waited
# 180s, saw no pgBackRest process and no full backup, and failed. The converge
# stage had already given up: its first full backup failed and was not retried,
# and the stage threw pgBackRest's output away (>/dev/null 2>&1), so the log
# said only "the initial full backup failed" with no reason. The likely cause
# is pgBackRest's archive-timeout, 60s by default, which bounds the wait for
# each WAL segment the backup needs; a loaded machine can take longer to
# archive one. The pass alone on both engines fits that.
#
# So: pgbackrest.conf sets an archive-timeout of at least 300s, the first full
# backup is attempted more than once, and a failure logs pgBackRest's own
# error line.
cd "$MDB_ROOT" || vfail "no repository root"

conf=images/pg/scripts/20-conf.sh
conv=images/pg/scripts/50-converge.sh
for f in "$conf" "$conv"; do [[ -f "$f" ]] || vfail "missing $f"; done

timeout="$(sed -nE "s/.*printf 'archive-timeout=([0-9]+)\\\\n'.*/\\1/p" "$conf" | head -1)"
[[ -n "$timeout" ]] || vfail "$conf does not set pgBackRest's archive-timeout, so the backup waits only the 60s default for each WAL segment"
(( timeout >= 300 )) || vfail "$conf sets archive-timeout=$timeout; under load a WAL segment can take longer, want at least 300"
vinfo "pgbackrest.conf: archive-timeout=${timeout}s"

# The first full backup, as the converge stage runs it.
mapfile -t lines < <(grep -n -- '--type=full backup' "$conv")
(( ${#lines[@]} == 1 )) || vfail "$conv runs the first full backup on ${#lines[@]} line(s), want 1"
line="${lines[0]#*:}"; lno="${lines[0]%%:*}"
[[ "$line" != *'>/dev/null 2>&1'* ]] || vfail "$conv line $lno discards pgBackRest's output, so a failure says nothing about why"

# Inside a bounded loop: the nearest enclosing `for`/`while` above it.
loop="$(head -n "$lno" "$conv" | grep -nE '^[[:space:]]*(for|while)[[:space:]]' | tail -1 || true)"
[[ -n "$loop" ]] || vfail "$conv tries the first full backup once; a transient failure leaves PITR unusable until someone notices"
[[ "${loop#*:}" == *attempt* ]] || vfail "$conv's loop around the backup is not an attempt counter: ${loop#*:}"
vinfo "the first full backup is retried: ${loop#*:}"

# Its failure message carries the reason.
grep -qE 'initial full backup failed.*\$' "$conv" \
    || vfail "$conv's failure message for the first full backup carries no reason"
vinfo "a failed first backup logs pgBackRest's error"
