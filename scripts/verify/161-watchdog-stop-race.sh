#!/usr/bin/env bash
# verify: stopping a finished command's watchdog is immediate however early it comes, and a check's cleanup runs in the check itself, never in a process it started (no container)
# tags: fast structure
# phase: 1
# alone: times short commands in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (check 152 on Linux, 2026-12-26): with_timeout stopped its
# watchdog with TERM as soon as the command ended, and lib.sh traps TERM. A
# process bash has just forked still has its parent's traps for an instant. A
# TERM in that instant was either lost, so an instant probe took its whole
# limit, or ran the parent's `exit 143` and with it the parent's EXIT trap: the
# watchdog cleaned up after a check that was still running.
cd "$MDB_ROOT" || exit 1

# 1. Deterministic: the cleanup does nothing outside the check's own process.
mark="$(mktemp "${TMPDIR:-/tmp}/mdb-race.XXXXXX")"
add_cleanup "rm -f '$mark'"
# shellcheck disable=SC2016  # expanded by the inner shell
bash -c 'source scripts/verify/lib.sh; add_cleanup "echo cleaned >> \"$1\""; ( mdb_cleanup ); echo body >> "$1"' \
    "$MDB_ROOT/scripts/verify/161-inner.sh" "$mark" || vfail "the inner check failed"
[[ "$(tr '\n' ' ' < "$mark")" == "body cleaned " ]] \
    || vfail "a process the check started ran its cleanup: expected 'body cleaned', got '$(tr '\n' ' ' < "$mark")'"
vinfo "a cleanup called in a process the check started does nothing; the check's own exit runs it"

# 2. The race itself, over many instant commands under lib.sh's traps. Measured
# on Linux before the fix: about 1 in 150 took its whole limit.
runs=600 slow=0
for (( i = 0; i < runs; i++ )); do
    t0=$SECONDS
    with_timeout 4 test -e "$mark" || vfail "run $i: the check's temporary file was removed while the check ran"
    (( SECONDS - t0 < 3 )) || { slow=$(( slow + 1 )); (( slow < 3 )) || break; }
done
(( slow == 0 )) || vfail "$slow of $(( i < runs ? i + 1 : runs )) instant commands took their whole limit: the watchdog missed its stop"
vinfo "$runs instant commands: none waited for its watchdog"
