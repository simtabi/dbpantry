#!/usr/bin/env bash
# verify: a closed terminal (HUP) or a TERM stops the checks the harness is running, in lanes, alone or one at a time, and lets each clean up (a planted harness, no container)
# tags: fast structure
# phase: 1
# alone: times planted checks in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Quitting the app that owned the terminal sent HUP, which run.sh and lib.sh
# did not trap: the run died, its lanes went on without it, and a container, a
# volume and a network stayed behind (2026-12-23). A check marked "# alone:"
# ran with no trap in the runner at all, so TERM and Ctrl-C left it running.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-hangup.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"

plant() {
    # shellcheck disable=SC2016  # expanded by the planted check
    printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: structure\n# phase: 1\n%s\ntrap '\''echo "cleaned %s" >> "$PLANT_LOG"; exit 143'\'' TERM\necho "start %s $$" >> "$PLANT_LOG"\nsleep 30\necho "end %s" >> "$PLANT_LOG"\n' \
        "$1" "$2" "$1" "$1" "$1" > "$tmp/scripts/verify/$1.sh"
    chmod +x "$tmp/scripts/verify/$1.sh"
}

# stops MODE SIGNAL JOBS STARTED: signal only the runner, as the reach of a
# signal to the rest of the terminal's processes varies, and expect it to stop
# every check that had started.
stops() {
    local mode="$1" sig="$2" jobs="$3" want="$4" runner rc=0 t0 pid
    export PLANT_LOG="$tmp/log-$mode-$sig"
    : > "$PLANT_LOG"
    set -m
    env -u VERIFY_CHECKS -u VERIFY_TAGS -u VERIFY_LANE NO_COLOR=1 VERIFY_JOBS="$jobs" VERIFY_BUDGET=0 \
        bash "$tmp/scripts/verify/run.sh" > "$tmp/out" 2>&1 &
    runner=$!
    set +m
    wait_for 20 "$mode: $want planted check(s) to start" eval "[[ \$(grep -c '^start' '$PLANT_LOG') == $want ]]"
    t0=$SECONDS
    kill "-$sig" "$runner"
    wait "$runner" || rc=$?
    sleep 1
    while read -r pid; do
        kill -0 "$pid" 2>/dev/null || continue
        kill -KILL "$pid" 2>/dev/null
        vfail "$mode, $sig: a check was still running after the harness had gone"
    done < <(awk '/^start/ { print $3 }' "$PLANT_LOG")
    (( rc != 0 )) || vfail "$mode, $sig: the stopped run exited 0"
    (( SECONDS - t0 < 15 )) || vfail "$mode, $sig: the run took $(( SECONDS - t0 ))s to stop"
    [[ "$(grep -c '^cleaned' "$PLANT_LOG")" == "$want" ]] || vfail "$mode, $sig: a check did not clean up: $(tr '\n' ' ' < "$PLANT_LOG")"
    vinfo "$mode, $sig: $want check(s) stopped and cleaned up"
}

plant 21-one ''; plant 22-two ''
stops lanes HUP 2 2
stops one-at-a-time HUP 1 1
rm -f "$tmp/scripts/verify/"2?-*.sh
plant 23-alone '# alone: planted'
stops alone HUP 2 1
stops alone TERM 2 1

# A check itself: lib.sh runs its cleanups when its terminal goes.
# shellcheck disable=SC2016  # expanded by the inner shell
bash -c 'source scripts/verify/lib.sh; add_cleanup "touch \"$1\""; echo up > "$2"; sleep 30 & s=$!; add_cleanup "kill $s"; wait' \
    "$MDB_ROOT/scripts/verify/152-inner.sh" "$tmp/cleaned" "$tmp/up" >/dev/null 2>&1 &
inner=$!
wait_for 20 "the inner check to start" test -s "$tmp/up"
sleep 1; kill -HUP "$inner"; wait "$inner" || true
[[ -e "$tmp/cleaned" ]] || vfail "a check that receives HUP does not run its cleanups"
vinfo "a check that receives HUP runs its cleanups"
