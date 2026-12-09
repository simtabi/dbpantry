#!/usr/bin/env bash
# verify: the harness finds checks numbered 100 and up, runs every check in numeric order, and selects one by its number
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Check 99 took the last two-digit number (design.md D-118), and run.sh, check
# 60 and check 74 all matched [0-9][0-9]-*.sh, so a check 100 would never have
# run, and nothing would have said so. A plain sort would also run 100 before
# 11. Run here on a copy of run.sh with three planted checks.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-nnn.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"
for n in 09-nine 11-eleven 100-hundred; do
    # shellcheck disable=SC2016  # $ORDER_LOG is expanded by the planted check
    printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: structure\n# phase: 1\nprintf "%%s\\n" %s >> "$ORDER_LOG"\n' "$n" "$n" \
        > "$tmp/scripts/verify/$n.sh"
    chmod +x "$tmp/scripts/verify/$n.sh"
done
order="$tmp/order.log"
# One lane: the order checks START in is what this asserts, and lanes start
# several at once (check 141 covers them).
run() { : > "$order"; env -u VERIFY_CHECKS -u VERIFY_TAGS ORDER_LOG="$order" NO_COLOR=1 VERIFY_JOBS=1 "$@" bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1; }

run env || vfail "the planted harness failed: $(tail -5 "$tmp/out")"
[[ "$(tr '\n' ' ' < "$order")" == "09-nine 11-eleven 100-hundred " ]] \
    || vfail "checks did not run in numeric order, or 100 was not found: $(tr '\n' ' ' < "$order")"
run env VERIFY_CHECKS=100 || vfail "CHECKS=100 failed: $(tail -5 "$tmp/out")"
[[ "$(cat "$order")" == 100-hundred ]] || vfail "CHECKS=100 did not run exactly check 100: $(cat "$order")"
run env VERIFY_CHECKS=9 || vfail "CHECKS=9 failed"
[[ "$(cat "$order")" == 09-nine ]] || vfail "CHECKS=9 did not select check 09: $(cat "$order")"
bash "$tmp/scripts/verify/run.sh" --structure-only > "$tmp/out" 2>&1 || vfail "structure-only failed: $(cat "$tmp/out")"
grep -q '3 checks' "$tmp/out" || vfail "structure-only did not count the three planted checks: $(cat "$tmp/out")"
vinfo "checks 09, 11 and 100 ran in that order; CHECKS=100 and CHECKS=9 each selected one"

# No check reads the runner's stdin. Check 107's stub read the keyboard and
# hung `make verify CHECKS=107` in a terminal while CI's empty stdin passed;
# here the runner's stdin has a line, and a planted check that reads must get
# nothing.
# shellcheck disable=SC2016  # $ORDER_LOG is expanded by the planted check
printf '#!/usr/bin/env bash\n# verify: planted reader\n# tags: structure\n# phase: 1\nif IFS= read -r l; then printf "read:%%s\\n" "$l" >> "$ORDER_LOG"; else printf "eof\\n" >> "$ORDER_LOG"; fi\n' \
    > "$tmp/scripts/verify/12-reader.sh"
chmod +x "$tmp/scripts/verify/12-reader.sh"
: > "$order"
printf 'typed at the keyboard\n' | env -u VERIFY_TAGS VERIFY_CHECKS=12 ORDER_LOG="$order" NO_COLOR=1 \
    bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1 || vfail "the planted reader failed: $(tail -5 "$tmp/out")"
[[ "$(cat "$order")" == eof ]] || vfail "a check read the runner's stdin: $(cat "$order")"
grep -q '^  planted reader$' "$tmp/out" || vfail "a check's description is not on its own line under its name: $(cat "$tmp/out")"
vinfo "a check reading stdin gets end of file, not the runner's input; its description sits under its name"

# No check runs for ever: past VERIFY_CHECK_TIMEOUT the runner stops it, fails
# it by name, and goes on to the next.
printf '#!/usr/bin/env bash\n# verify: planted sleeper\n# tags: structure\n# phase: 1\nsleep 60\n' \
    > "$tmp/scripts/verify/13-sleeper.sh"
chmod +x "$tmp/scripts/verify/13-sleeper.sh"
started=$SECONDS
if env -u VERIFY_TAGS VERIFY_CHECKS=13 VERIFY_CHECK_TIMEOUT=3 NO_COLOR=1 \
    bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1; then
    vfail "a check that outran VERIFY_CHECK_TIMEOUT passed: $(cat "$tmp/out")"
fi
(( SECONDS - started < 30 )) || vfail "the runner waited $(( SECONDS - started ))s for a check limited to 3s"
grep -q 'stopped after 3s' "$tmp/out" || vfail "the stopped check is not named as stopped: $(cat "$tmp/out")"
vinfo "a check that outruns VERIFY_CHECK_TIMEOUT is stopped and failed, and the run goes on"

# The real harness counts this check among its own.
bash scripts/verify/run.sh --structure-only 2>&1 | grep -qE '[0-9]+ checks' || vfail "the harness reports no check count"
compgen -G "scripts/verify/1[0-9][0-9]-*.sh" >/dev/null || vfail "no three-digit check exists to be found"
