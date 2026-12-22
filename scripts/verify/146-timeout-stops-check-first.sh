#!/usr/bin/env bash
# verify: a check stopped by its timeout runs no further line, whether or not it traps TERM (no container)
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Audit 2026-12-22 (F-047): with_timeout sent TERM to the check's children
# before the check itself, so a check whose foreground command died first ran
# its next line before its own TERM arrived. Check 141's planted 60s check
# then logged its end past the budget, in about 1 run in 4. Each case runs
# five times: the race was lost often but not always.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-timeout.XXXXXX")"
add_cleanup "rm -rf '$tmp'"

# with_timeout reaches a check's children by listing them; where processes
# cannot be listed (some sandboxes refuse it), no order can be tested.
sleep 30 & probe=$!
seen="$(pgrep -P "$$" 2>/dev/null || true)"
kill "$probe" 2>/dev/null
grep -qx "$probe" <<<"$seen" || vskip "this host cannot list a process's children (pgrep -P), which with_timeout needs to stop them"

# plain: no TERM trap, as check 141's planted checks; trapping: as lib.sh
# (trap 'exit 143' TERM), which bash runs only once the foreground child ends.
# shellcheck disable=SC2016  # $1 is the planted script's own argument
printf '#!/usr/bin/env bash\nsleep 30\ntouch "$1"\n' > "$tmp/plain.sh"
# shellcheck disable=SC2016  # $1 is the planted script's own argument
printf '#!/usr/bin/env bash\ntrap "exit 143" TERM\nsleep 30\ntouch "$1"\n' > "$tmp/trapping.sh"
chmod +x "$tmp/plain.sh" "$tmp/trapping.sh"

for kind in plain trapping; do
    for i in 1 2 3 4 5; do
        marker="$tmp/$kind-$i.ran-on"
        start=$SECONDS rc=0
        WITH_TIMEOUT_GRACE=5 with_timeout 1 "$tmp/$kind.sh" "$marker" || rc=$?
        (( rc == 124 )) || vfail "$kind check $i: with_timeout returned $rc, not 124"
        (( SECONDS - start < 5 )) || vfail "$kind check $i took $(( SECONDS - start ))s: TERM did not stop it, the grace's KILL did"
        [[ ! -e "$marker" ]] || vfail "$kind check $i ran its next line after its timeout: the check was signalled after its children"
    done
done
vinfo "a timed-out check stops at once and runs no further line, with and without a TERM trap (5 runs each)"
