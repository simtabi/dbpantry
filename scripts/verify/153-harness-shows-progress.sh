#!/usr/bin/env bash
# verify: a laned run whose output goes to a file names a failed check at once and reports progress while an earlier check holds the results back, and its summary gives the host's load (a planted harness, no container)
# tags: fast structure
# phase: 1
# alone: times planted checks in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Results print in numeric order, and the status line is for a terminal only.
# In a log, one slow check hid 120 finished ones and a failure for half an hour
# (2026-12-23), which reads as a hang.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-progress.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"
plant() {
    printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: structure\n# phase: 1\n%s\n' "$1" "$2" > "$tmp/scripts/verify/$1.sh"
    chmod +x "$tmp/scripts/verify/$1.sh"
}
# shellcheck disable=SC2016  # expanded by the planted check
plant 21-slow 'for _ in $(seq 100); do [[ -e "$GO_ON" ]] && exit 0; sleep 0.2; done; exit 1'
plant 22-fails 'exit 1'
plant 23-fine 'exit 0'

GO_ON="$tmp/go" VERIFY_PROGRESS=1 NO_COLOR=1 VERIFY_JOBS=2 VERIFY_BUDGET=0 \
    env -u VERIFY_CHECKS -u VERIFY_TAGS -u VERIFY_LANE bash "$tmp/scripts/verify/run.sh" > "$tmp/out" 2>&1 &
runner=$!
add_cleanup "kill $runner"
for _ in $(seq 60); do grep -q 'progress: 2 of 3' "$tmp/out" && break; sleep 0.2; done
cp "$tmp/out" "$tmp/early"
touch "$tmp/go"
wait "$runner" && vfail "a run with a failed check passed"
grep -q '→ 21-slow' "$tmp/early" && vfail "the planted slow check finished too early to test anything"
grep -q '22-fails failed' "$tmp/early" || vfail "a failure is not named until the checks before it finish: $(cat "$tmp/early")"
grep -Eq 'progress: 2 of 3 finished, 1 failed, running: 21' "$tmp/early" || vfail "no progress while an earlier check runs: $(cat "$tmp/early")"
[[ "$(grep -c '✗ fail ' "$tmp/out")" == 1 && "$(grep -c '^→' "$tmp/out")" == 3 ]] || vfail "the results are no longer printed once each: $(cat "$tmp/out")"
grep -Eq '3 check\(s\) in .*host load [0-9]+ at the start, [0-9]+ at the end, [0-9]+ CPU' "$tmp/out" || vfail "the summary does not give the host's load: $(tail -4 "$tmp/out")"
vinfo "a held-back failure and the run's progress show at once; the summary gives the host's load"
