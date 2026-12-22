#!/usr/bin/env bash
# verify: a lane that ends without writing its check's verdict (killed, out of memory, a full temp dir) is failed and named, and the run still ends (a planted harness, no container)
# tags: fast structure
# phase: 1
# alone: times planted checks in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Audit 2026-12-22 (F-039): run.sh frees a lane only once the lane's subshell
# has written "$name.rc", which it does last. A lane killed before that (the
# OOM killer, a stray signal, the write failing on a full TMPDIR) never writes
# it, and the scheduling loop had no deadline of its own: VERIFY_BUDGET bounds
# only checks not yet started, so `make verify` spun for ever.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-lost.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"

plant() {
    printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: structure\n# phase: 1\n%s\n' "$1" "$2" \
        > "$tmp/scripts/verify/$1.sh"
    chmod +x "$tmp/scripts/verify/$1.sh"
}
# with_timeout starts the check in the background of the lane's subshell, so
# the check's parent is that subshell: killing it is a lane lost mid-check.
# shellcheck disable=SC2016  # expanded by the planted check
plant 21-lane-killed 'bash -c "trap \"\" TERM; exec sleep 60" & echo $! > "$LOST_CHILD"; kill -KILL "$PPID"; exit 0'
plant 22-fine 'echo fine'

# The lost check leaves a child that ignores TERM, as a cleanup still running
# would: the run must stop it (KILL after VERIFY_LOST_GRACE) before it frees
# the lane, or the next check shares the lane's ports with it (review, F-044).
child_pid="$tmp/child.pid"
rc=0
with_timeout 45 env -u VERIFY_CHECKS -u VERIFY_TAGS NO_COLOR=1 VERIFY_JOBS=2 VERIFY_CHECK_TIMEOUT=20 \
    VERIFY_BUDGET=0 VERIFY_LOST_GRACE=3 LOST_CHILD="$child_pid" bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1 || rc=$?
[[ "$rc" != 124 ]] || vfail "the run never ended after a lane died without a verdict (stopped after 45s): $(tail -6 "$tmp/out")"
[[ "$rc" != 0 ]] || vfail "a run whose lane died without a verdict passed: $(tail -6 "$tmp/out")"
grep -q '21-lane-killed' "$tmp/out" || vfail "the lost check is not named: $(tail -8 "$tmp/out")"
grep -q 'no verdict' "$tmp/out" || vfail "the run does not say the lane ended without a verdict: $(tail -8 "$tmp/out")"
grep -q '1 passed' "$tmp/out" || vfail "the other check did not pass beside the lost one: $(tail -6 "$tmp/out")"
[[ -s "$child_pid" ]] || vfail "the planted check did not record its child"
if kill -0 "$(cat "$child_pid")" 2>/dev/null; then
    kill -KILL "$(cat "$child_pid")" 2>/dev/null
    vfail "the lost lane's child (ignoring TERM) was still running after the run: the lane was freed before its group was stopped"
fi
vinfo "a lane that dies without a verdict is failed as such, the other check passes, and the run ends (exit $rc)"
