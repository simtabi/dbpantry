#!/usr/bin/env bash
#
# The dbpantry acceptance harness runner.
#
# Discovers every check in this directory, runs it, and reports. A check is a
# NN-slug.sh (or NNN-slug.sh) script carrying three metadata headers:
#
#   # verify: one-line description of what this proves
#   # tags:   space-separated (fast, pg, mysql, mariadb, tls, backup, ha, ...)
#   # phase:  the kit.md phase that makes this check pass
#
# and optionally
#
#   # backends: the deployment backends it runs on (compose kubernetes incus,
#               or any). Absent means compose: almost every check drives the
#               Compose stack. Checks tagged "structure" read files only and
#               run on every backend. On another MDB_BACKEND the rest are
#               skipped, not failed (design.md D-62).
#
# Usage:
#   run.sh                    run everything
#   run.sh --structure-only   validate the harness itself, run no checks
#   VERIFY_TAGS=fast run.sh   run only checks carrying a matching tag
#   VERIFY_TAGS=pg,backup     several tags (comma or space separated): a check
#                             runs when it carries ANY of them
#   VERIFY_CHECKS=21,28       run only these checks, by number or full name
#                             (make verify CHECKS=21,28 sets this)
#
# Both filters may be combined; a check must then pass both.
#
# Checks run in VERIFY_JOBS lanes at once (4 by default; 1 is the old serial
# run). A check that shares anything with another -- the operator's stack, the
# checkout's own files, a fixed name, port or subnet, the image store -- says
# so with a header, and runs first, one at a time, with no lane busy:
#
#   # alone: why it cannot share the machine with another check
#
# A whole run must finish within VERIFY_BUDGET seconds (1800 by default; 0
# turns the limit off), or it fails though every check passed (check 141).
#
# Lanes start the checks that took longest last run first, so a slow check
# numbered late does not run on its own at the end; the report stays in numeric
# order. Each run records its laned checks' seconds in VERIFY_DURATIONS
# (run/verify-durations.tsv by default, gitignored): "name<TAB>seconds" lines.
# A check with no record keeps its numeric place ahead of the recorded ones.
#
# While other checks run, no more start as long as the container engine takes over
# VERIFY_ENGINE_SLOW seconds (5; 0 never waits) to list its containers, except
# checks that only read files: piling more on it only makes every check time out
# (design.md D-148, check 159).
#
# Until then a failed check is named at once, and output that is not a terminal
# gets a progress line every VERIFY_PROGRESS seconds (60).
#
# Ctrl-C, TERM or closing the terminal stops every running check and waits for
# its cleanup.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
cd "$ROOT" || exit 1

readonly EXIT_SKIP=3
# shellcheck source=harness-lib.sh
. "$HERE/harness-lib.sh"
CHECK_TIMEOUT="${VERIFY_CHECK_TIMEOUT:-1800}"
# How long a lane lost without a verdict gets to clean up after a TERM before
# its process group is killed (check 143 shortens it).
LOST_GRACE="${VERIFY_LOST_GRACE:-130}"
DURATIONS="${VERIFY_DURATIONS:-$ROOT/run/verify-durations.tsv}"
durations_new=""
STRUCTURE_ONLY=0
[[ "${1:-}" == "--structure-only" ]] && STRUCTURE_ONLY=1

if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'; BLU=$'\033[34m'
    DIM=$'\033[2m'; BLD=$'\033[1m'; OFF=$'\033[0m'
else
    RED=''; GRN=''; YLW=''; BLU=''; DIM=''; BLD=''; OFF=''
fi

# Is word $1 in the comma/space separated list $2?
in_list() {
    local item
    for item in ${2//,/ }; do
        [[ "$item" == "$1" ]] && return 0
    done
    return 1
}

# Does a check, by its name and tags, pass the VERIFY_TAGS and VERIFY_CHECKS
# filters? Unset filters select everything.
selected() {
    local name="$1" tags="$2" num t hit
    if [[ -n "${VERIFY_CHECKS:-}" ]]; then
        num="${name%%-*}"
        in_list "$num" "$VERIFY_CHECKS" || in_list "$name" "$VERIFY_CHECKS" \
            || in_list "$((10#$num))" "$VERIFY_CHECKS" || return 1
    fi
    if [[ -n "${VERIFY_TAGS:-}" ]]; then
        hit=1
        for t in $tags; do
            in_list "$t" "$VERIFY_TAGS" && { hit=0; break; }
        done
        return "$hit"
    fi
    return 0
}

meta() { grep -m1 -E "^# $1:" "$2" 2>/dev/null | sed -E "s/^# $1:[[:space:]]*//" || true; }

# Does a check run on the selected backend?
VERIFY_BACKEND="${MDB_BACKEND:-}"
if [[ -z "$VERIFY_BACKEND" && -f "$ROOT/.env" ]]; then
    # shellcheck source=../env-lib.sh
    . "$ROOT/scripts/env-lib.sh"
    VERIFY_BACKEND="$(mdb_env_get MDB_BACKEND "$ROOT/.env")"
fi
VERIFY_BACKEND="${VERIFY_BACKEND:-compose}"
on_backend() {
    local c="$1" b
    b="$(meta backends "$c")"
    in_list structure "$(meta tags "$c")" && return 0
    [[ -n "$b" ]] || b=compose
    in_list any "$b" || in_list "$VERIFY_BACKEND" "$b"
}

# bash 3.2 has no mapfile, and macOS ships bash 3.2 (SPEC section 1 makes
# macOS first-class), so every array is built with a read loop instead.
#
# Two or three digits (check 100 came after 99, design.md D-119), in numeric
# order: a plain sort would run 100 before 11.
CHECKS=()
while IFS= read -r c; do
    [ -n "$c" ] && CHECKS+=("$c")
done < <(find "$HERE" -maxdepth 1 \( -name '[0-9][0-9]-*.sh' -o -name '[0-9][0-9][0-9]-*.sh' \) \
    | awk -F/ '{ n = $NF; sub(/-.*/, "", n); print (n + 0) "\t" $0 }' | sort -n | cut -f2-)

if (( ${#CHECKS[@]} == 0 )); then
    printf '%sNo checks found in %s%s\n' "$RED" "$HERE" "$OFF" >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Structural validation. This is what must be green in phase 1: the harness
# itself is well-formed, even while the features it checks do not exist.
# -----------------------------------------------------------------------------
structural_errors=0
for c in "${CHECKS[@]}"; do
    rel="${c#"$ROOT"/}"
    [[ -x "$c" ]] || { printf '%sstructure%s %s is not executable\n' "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 )); }
    [[ -n "$(meta verify "$c")" ]] || { printf '%sstructure%s %s has no "# verify:" header\n' "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 )); }
    [[ -n "$(meta phase  "$c")" ]] || { printf '%sstructure%s %s has no "# phase:" header\n'  "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 )); }
    [[ -n "$(meta tags   "$c")" ]] || { printf '%sstructure%s %s has no "# tags:" header\n'   "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 )); }
    bash -n "$c" 2>/dev/null || { printf '%sstructure%s %s is not valid bash\n' "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 )); }
    if grep -qE '^# alone:' "$c" && [[ -z "$(meta alone "$c")" ]]; then
        printf '%sstructure%s %s has an "# alone:" header with no reason\n' "$RED" "$OFF" "$rel"; structural_errors=$(( structural_errors + 1 ))
    fi
done

if (( STRUCTURE_ONLY )); then
    if (( structural_errors )); then
        printf '\n%s✗ harness structure: %d problem(s)%s\n' "$RED" "$structural_errors" "$OFF"
        exit 1
    fi
    printf '%s✓ harness structure: %d checks, all well-formed%s\n' "$GRN" "${#CHECKS[@]}" "$OFF"
    exit 0
fi

if (( structural_errors )); then
    printf '\n%s✗ refusing to run: harness structure has %d problem(s)%s\n' "$RED" "$structural_errors" "$OFF"
    exit 1
fi

# -----------------------------------------------------------------------------
# Execution
# -----------------------------------------------------------------------------
# Counters use $(( x + 1 )), never (( x++ )).
#
# `(( x++ ))` returns the OLD value as its exit status, so the first increment
# from zero exits 1 -- and under `set -e` that aborts the runner. It survives on
# bash 3.2 and does not on the bash 5 CI runs on, which is why the harness ran
# all 42 checks locally and died after the first passing check in CI, printing
# the check's name and nothing else.
pass=0; fail=0; skip=0; ran=0
failed_names=()
skipped_names=()

# An inventory of the images that exist right now, shared with every check.
#
# A full run takes tens of minutes, and Docker reclaims unused images under
# disk pressure. When that happens mid-run, checks fail with "image not built
# yet (run: make build)" -- which sends you diagnosing a build that worked
# perfectly. Recording what was here at the start lets need_image tell the two
# apart, and lets the summary say so once rather than eight times.
MDB_IMAGE_SNAPSHOT="$(mktemp "${TMPDIR:-/tmp}/mdb-verify-images.XXXXXX")"
export MDB_IMAGE_SNAPSHOT
trap 'rm -f "$MDB_IMAGE_SNAPSHOT"; [[ -n "${VERIFY_BIN_DIR:-}" ]] && rm -rf "$VERIFY_BIN_DIR"' EXIT
# Until the lanes set theirs below: without it a Ctrl-C during the binary's build
# ended only the build, and the run went on (check 152).
trap 'exit 130' INT TERM HUP
# Run COMMAND with the runtime library loaded. In a subshell, so what the library
# exports does not reach the checks, which load it themselves.
with_runtime() (
    [[ -f "$ROOT/scripts/runtime-lib.sh" ]] || exit 1
    # shellcheck source=../runtime-lib.sh
    . "$ROOT/scripts/runtime-lib.sh"
    "$@"
)
# Leftovers of a run that was killed: they hold CPU, ports and subnets (check 156).
with_runtime sweep_dead_checks "$ROOT/run/verify-live" || true
with_runtime mdb_ctr images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -v '<none>' > "$MDB_IMAGE_SNAPSHOT" || true

# The width a check's description wraps to: the terminal's, at most 100 (the
# CLI's own column), and 100 off a terminal.
WRAP=100
if [[ -t 1 ]]; then
    cols="${COLUMNS:-$(tput cols 2>/dev/null || echo 100)}"
    [[ "$cols" =~ ^[0-9]+$ ]] && (( cols >= 40 && cols < WRAP )) && WRAP="$cols"
fi

# A blank line first: `make up && make verify` runs this straight after
# another command's output, and the header must not run into it.
filters=""
[[ -n "${VERIFY_CHECKS:-}" ]] && filters+="  ·  checks ${VERIFY_CHECKS}"
[[ -n "${VERIFY_TAGS:-}" ]] && filters+="  ·  tags ${VERIFY_TAGS}"
printf '\n%s%sdbpantry verify%s  %s%s%s%s\n' "$BLD" "$BLU" "$OFF" "$DIM" "$(date '+%H:%M:%S')" "$filters" "$OFF"
printf '%s%s%s\n\n' "$DIM" "$(printf '─%.0s' $(seq 1 "$WRAP"))" "$OFF"

# One dbpantry binary for the whole run. Each check that needed one built its
# own (make kit, then go build) -- 13 builds a run; they now share this one.
# Skipped where there is no src/ (check 100's planted harness) or no go: a
# check that needs the binary then builds or fails as before.
if [[ -z "${DBPANTRY_BIN:-}" && -d "$ROOT/src" ]] && command -v go >/dev/null 2>&1; then
    VERIFY_BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mdb-verify-bin.XXXXXX")"
    printf '%sbuilding the dbpantry binary once for this run%s\n' "$DIM" "$OFF"
    if verify_build_dbpantry "$ROOT" "$VERIFY_BIN_DIR/dbpantry" 2>/dev/null; then
        export DBPANTRY_BIN="$VERIFY_BIN_DIR/dbpantry"
    fi
fi


JOBS="${VERIFY_JOBS:-4}"
BUDGET="${VERIFY_BUDGET:-1800}"
# At most 8: a lane's scratch stacks take ports and a subnet from one of eight
# fixed blocks (lib.sh, scratch_stack), so a ninth lane would share lane 0's.
[[ "$JOBS" =~ ^[1-8]$ ]] || { printf '%sVERIFY_JOBS must be a number of lanes from 1 to 8 (got %s)%s\n' "$RED" "$JOBS" "$OFF" >&2; exit 1; }
[[ "$BUDGET" =~ ^[0-9]+$ ]] || { printf '%sVERIFY_BUDGET must be a number of seconds, 0 for none (got %s)%s\n' "$RED" "$BUDGET" "$OFF" >&2; exit 1; }
RUN_STARTED=$SECONDS
PROGRESS="${VERIFY_PROGRESS:-60}"
[[ "$PROGRESS" =~ ^[1-9][0-9]*$ ]] || { printf '%sVERIFY_PROGRESS must be a number of seconds, 1 or more (got %s)%s\n' "$RED" "$PROGRESS" "$OFF" >&2; exit 1; }
ENGINE_SLOW="${VERIFY_ENGINE_SLOW:-5}"
[[ "$ENGINE_SLOW" =~ ^[0-9]+$ ]] || { printf '%sVERIFY_ENGINE_SLOW must be a number of seconds, 0 to never wait (got %s)%s\n' "$RED" "$ENGINE_SLOW" "$OFF" >&2; exit 1; }

# Does the engine take longer than ENGINE_SLOW to list its containers? Only a
# timeout counts: an engine that is absent or refuses is the checks' to report.
engine_slow() {
    local rc=0
    (( ENGINE_SLOW > 0 )) || return 1
    with_runtime with_timeout "$ENGINE_SLOW" mdb_ctr ps -q >/dev/null 2>&1 || rc=$?
    (( rc == 124 ))
}

# The one-minute load average, whole; "?" where uptime gives none.
host_load() { LC_ALL=C uptime 2>/dev/null | awk -F'load averages?: *' 'NF > 1 { printf "%d", $2; f = 1 } END { if (!f) printf "?" }'; }
LOAD_STARTED="$(host_load)"

# The seconds a check may run: VERIFY_CHECK_TIMEOUT, or what is left of the
# budget if that is less, so the budget stops a run rather than only judging
# it afterwards. 0 means the budget is spent and the check is not started.
check_limit() {
    local t="$CHECK_TIMEOUT" left
    if (( BUDGET > 0 )); then
        left=$(( BUDGET - (SECONDS - RUN_STARTED) ))
        (( left < t )) && t="$left"
    fi
    (( t > 0 )) || t=0
    printf '%s\n' "$t"
}

# Each check's verdict, once it has finished: counts it and prints the line.
verdict() {
    local name="$1" phase="$2" rc="$3" took="${4}s" limit="${5:-$CHECK_TIMEOUT}"
    case "$rc" in
        0)
            pass=$(( pass + 1 ))
            printf '  %s✓ pass%s  %s%s%s\n' "$GRN" "$OFF" "$DIM" "$took" "$OFF"
            ;;
        "$EXIT_SKIP")
            skip=$(( skip + 1 )); skipped_names+=("$name")
            printf '  %s· skip%s  %s%s%s\n' "$YLW" "$OFF" "$DIM" "$took" "$OFF"
            ;;
        124)
            fail=$(( fail + 1 )); failed_names+=("$name (stopped after ${limit}s)")
            printf '  %s✗ fail%s %sstopped after %ss (VERIFY_CHECK_TIMEOUT or VERIFY_BUDGET)%s\n' "$RED" "$OFF" "$DIM" "$limit" "$OFF"
            ;;
        lost)
            fail=$(( fail + 1 )); failed_names+=("$name (no verdict: its lane ended first)")
            printf '  %s✗ fail%s %sno verdict: its lane ended before the check reported (killed, out of memory, or a full TMPDIR)%s\n' "$RED" "$OFF" "$DIM" "$OFF"
            ;;
        budget)
            fail=$(( fail + 1 )); failed_names+=("$name (not run: the run reached VERIFY_BUDGET)")
            printf '  %s✗ fail%s %snot run: the run reached its %ss budget (VERIFY_BUDGET)%s\n' "$RED" "$OFF" "$DIM" "$BUDGET" "$OFF"
            ;;
        *)
            fail=$(( fail + 1 )); failed_names+=("$name (phase $phase)")
            printf '  %s✗ fail%s %s(expected until phase %s)  %s%s\n' "$RED" "$OFF" "$DIM" "$phase" "$took" "$OFF"
            ;;
    esac
    printf '\n'
}

# The name on its own line and the description wrapped beneath it, so a long
# description never runs under the next column or the next check.
heading() {
    printf '%s→%s %s%s%s\n' "$BLU" "$OFF" "$BLD" "$1" "$OFF"
    [[ -n "$2" ]] && fold -s -w "$(( WRAP - 2 ))" <<<"$2" | sed "s/^/  ${DIM}/; s/\$/${OFF}/"
    return 0
}

lane_pid=(); lane_check=(); LANE_DIR=""
# Each check runs in a process group of its own (set -m below), in a lane or not, so one signal
# reaches the whole check: its shell, the command it is waiting on, and that
# command's children. Signalling only the check's shell left it waiting on
# its foreground command, often a `make up`, before its cleanup could run,
# and pkill cannot see processes in some sandboxes. Then wait for every
# group to empty, so a check's cleanups (which may run the shared binary)
# finish before the EXIT trap removes anything; past 130s, kill what is left.
stop_lanes() {
    local p deadline
    for p in ${lane_pid[@]+"${lane_pid[@]}"}; do
        [[ -n "$p" ]] || continue
        kill -TERM -- "-$p" 2>/dev/null || kill -TERM "$p" 2>/dev/null || true
    done
    deadline=$(( SECONDS + 130 ))
    for p in ${lane_pid[@]+"${lane_pid[@]}"}; do
        [[ -n "$p" ]] || continue
        wait "$p" 2>/dev/null || true
        while kill -0 -- "-$p" 2>/dev/null && (( SECONDS < deadline )); do sleep 0.2; done
        kill -KILL -- "-$p" 2>/dev/null || true
    done
    return 0
}
# HUP too: closing the terminal, or quitting the app that owns it, killed the run
# and left its checks going with nothing to clean up after them (check 152).
trap 'trap "" INT TERM HUP; stop_lanes; [[ -z "$LANE_DIR" ]] || rm -rf "$LANE_DIR"; printf "\n%sinterrupted%s\n" "$RED" "$OFF" || true; exit 130' INT TERM HUP

# A check is shown as it prints, so a long one is visibly working. No check
# reads the terminal: a stub or a prompt reading stdin would otherwise wait on
# the keyboard for ever, where CI's empty stdin passes. And none runs for ever:
# past VERIFY_CHECK_TIMEOUT it is stopped, given time to clean up, and failed.
run_live() {
    local c="$1" name rc=0 started limit
    name="$(basename "$c" .sh)"
    heading "$name" "$(meta verify "$c")"
    started=$SECONDS
    limit="$(check_limit)"
    if (( limit == 0 )); then
        rc=budget
    else
        set -m
        ( WITH_TIMEOUT_GRACE=120 with_timeout "$limit" "$c" </dev/null 2>&1 ) &
        lane_pid[0]=$!
        set +m
        wait "${lane_pid[0]}" || rc=$?
        lane_pid[0]=""
    fi
    verdict "$name" "$(meta phase "$c")" "$rc" "$(( SECONDS - started ))" "$limit"
}

skip_backend() {
    local c="$1" name
    name="$(basename "$c" .sh)"
    heading "$name" "$(meta verify "$c")"
    skip=$(( skip + 1 )); skipped_names+=("$name")
    printf '  %s· skip%s %snot a %s check (# backends: %s)%s\n\n' "$YLW" "$OFF" "$DIM" \
        "$VERIFY_BACKEND" "$(meta backends "$c" | sed 's/^$/compose/')" "$OFF"
}

# The selected checks: those that run alone, then the rest, each in numeric
# order. With one lane there is nothing to keep apart, and the order is plain.
ALONE=(); LANED=()
for c in "${CHECKS[@]}"; do
    selected "$(basename "$c" .sh)" "$(meta tags "$c")" || continue
    ran=$(( ran + 1 ))
    if (( JOBS > 1 )) && [[ -n "$(meta alone "$c")" ]]; then ALONE+=("$c"); else LANED+=("$c"); fi
done

for c in ${ALONE[@]+"${ALONE[@]}"}; do
    if on_backend "$c"; then run_live "$c"; else skip_backend "$c"; fi
done

if (( JOBS == 1 )); then
    for c in ${LANED[@]+"${LANED[@]}"}; do
        if on_backend "$c"; then run_live "$c"; else skip_backend "$c"; fi
    done
elif (( ${#LANED[@]} > 0 )); then
    # Each check writes its output and then "RC SECONDS" to files of its own;
    # the verdicts are printed in numeric order as soon as every check before
    # one has finished. VERIFY_LANE (0 to JOBS-1) lets a scratch stack take
    # ports and a subnet no other lane can (lib.sh, scratch_stack).
    LANE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/mdb-verify-lanes.XXXXXX")"
    status_shown=0; finished=0; early_fail=0; progress_due=$(( SECONDS + PROGRESS ))
    clear_status() { (( status_shown )) && printf '\r\033[K'; status_shown=0; return 0; }
    show_status() {
        local i list=""
        for i in "${!lane_pid[@]}"; do
            [[ -n "${lane_pid[i]}" ]] && list+=" ${lane_check[i]%%-*}"
        done
        if [[ -t 1 ]]; then
            printf '\r\033[K%s  %d of %d finished, %d failed, running:%s  (%ss)%s' \
                "$DIM" "$finished" "$total" "$early_fail" "$list" "$(( SECONDS - RUN_STARTED ))" "$OFF"
            status_shown=1
        elif (( SECONDS >= progress_due )); then
            # A log has no status line to rewrite: a line a minute, so one slow
            # check holding the results back does not read as a hang (check 153).
            progress_due=$(( SECONDS + PROGRESS ))
            printf '%sprogress: %d of %d finished, %d failed, running:%s (%ss)%s\n' \
                "$DIM" "$finished" "$total" "$early_fail" "$list" "$(( SECONDS - RUN_STARTED ))" "$OFF"
        fi
    }

    # The order lanes take checks in: no record first, then slowest recorded.
    QUEUE=()
    while IFS=$'\t' read -r _ idx; do QUEUE+=("${LANED[idx]}"); done < <(
        for idx in "${!LANED[@]}"; do
            secs=999999
            [[ -f "$DURATIONS" ]] && secs="$(awk -F'\t' -v n="$(basename "${LANED[idx]}" .sh)" \
                '$1 == n && $2 ~ /^[0-9]+$/ { s = $2 } END { print (s == "" ? 999999 : s) }' "$DURATIONS")"
            printf '%s\t%s\n' "$secs" "$idx"
        done | sort -t$'\t' -k1,1nr -k2,2n)
    total=${#LANED[@]}; next=0; shown=0; held=0
    # Tagged "structure", and none of the few of those that use the engine too.
    files_only() { in_list structure "$(meta tags "$1")" && ! grep -qE '^(need_runtime|need_image|scratch_stack)' "$1"; }
    lanes_busy() { local p; for p in "${lane_pid[@]}"; do [[ -z "$p" ]] || return 0; done; return 1; }
    for (( i = 0; i < JOBS; i++ )); do lane_pid[i]=""; lane_check[i]=""; done
    while (( shown < total )); do
        # Fill every free lane with the next check.
        for (( i = 0; i < JOBS && next < total; i++ )); do
            [[ -z "${lane_pid[i]}" ]] || continue
            # Never with every lane idle: a check at a time still gets there.
            # One that only reads files does not wait: the first of those goes next.
            if lanes_busy && ! files_only "${QUEUE[next]}" && engine_slow; then
                held=1
                for (( j = next + 1; j < total; j++ )); do files_only "${QUEUE[j]}" && break; done
                (( j < total )) || break
                c="${QUEUE[j]}"
                for (( ; j > next; j-- )); do QUEUE[j]="${QUEUE[j-1]}"; done
                QUEUE[next]="$c"
            fi
            c="${QUEUE[next]}"; name="$(basename "$c" .sh)"
            limit="$(check_limit)"
            if ! on_backend "$c"; then
                printf 'backend 0\n' > "$LANE_DIR/$name.rc"; finished=$(( finished + 1 ))
            elif (( limit == 0 )); then
                printf 'budget 0 0\n' > "$LANE_DIR/$name.rc"; finished=$(( finished + 1 )); early_fail=$(( early_fail + 1 ))
            else
                set -m
                ( s=$SECONDS; rc=0
                  VERIFY_LANE="$i" WITH_TIMEOUT_GRACE=120 with_timeout "$limit" "$c" \
                      </dev/null >"$LANE_DIR/$name.out" 2>&1 || rc=$?
                  printf '%s %s %s\n' "$rc" "$(( SECONDS - s ))" "$limit" > "$LANE_DIR/$name.rc.tmp" \
                      && mv "$LANE_DIR/$name.rc.tmp" "$LANE_DIR/$name.rc" ) &
                lane_pid[i]=$!; lane_check[i]="$name"
                set +m
            fi
            next=$(( next + 1 ))
        done
        # Free the lanes whose check has written its verdict. A lane whose
        # subshell is gone with no verdict (killed, out of memory, the write
        # failed) never will write one: fail it as lost, and stop what is left
        # of its process group, or this loop would wait for it for ever (F-039).
        for (( i = 0; i < JOBS; i++ )); do
            if [[ -n "${lane_pid[i]}" && ! -f "$LANE_DIR/${lane_check[i]}.rc" ]] \
                    && ! kill -0 "${lane_pid[i]}" 2>/dev/null \
                    && [[ ! -f "$LANE_DIR/${lane_check[i]}.rc" ]]; then
                # As stop_lanes does: TERM, a grace for its cleanup, then KILL,
                # so the next check in this lane never shares its ports with
                # what is left of this one (review, F-044).
                kill -TERM -- "-${lane_pid[i]}" 2>/dev/null || true
                deadline=$(( SECONDS + LOST_GRACE ))
                while kill -0 -- "-${lane_pid[i]}" 2>/dev/null && (( SECONDS < deadline )); do sleep 0.2; done
                kill -KILL -- "-${lane_pid[i]}" 2>/dev/null || true
                printf 'lost 0 0\n' > "$LANE_DIR/${lane_check[i]}.rc" || true
            fi
            [[ -n "${lane_pid[i]}" && -f "$LANE_DIR/${lane_check[i]}.rc" ]] || continue
            wait "${lane_pid[i]}" 2>/dev/null || true
            finished=$(( finished + 1 ))
            read -r rc _ < "$LANE_DIR/${lane_check[i]}.rc" || true
            if [[ "${rc:-lost}" != 0 && "${rc:-lost}" != "$EXIT_SKIP" ]]; then
                early_fail=$(( early_fail + 1 ))
                # Named now when an earlier check is still holding its output.
                if [[ "$(basename "${LANED[shown]}" .sh)" != "${lane_check[i]}" ]]; then
                    clear_status
                    printf '%s%s failed%s; its output follows in its turn\n' "$RED" "${lane_check[i]}" "$OFF"
                fi
            fi
            lane_pid[i]=""; lane_check[i]=""
        done
        # Print, in order, every finished check no earlier one is holding back.
        while (( shown < total )); do
            c="${LANED[shown]}"; name="$(basename "$c" .sh)"
            [[ -f "$LANE_DIR/$name.rc" ]] || break
            clear_status
            # An empty or short verdict (the disk filled as it was written)
            # is a lost one, never a reason for the runner itself to exit.
            read -r rc took limit < "$LANE_DIR/$name.rc" || true
            [[ -n "${rc:-}" ]] || { rc=lost; took=0; limit=0; }
            if [[ "$rc" == backend ]]; then
                skip_backend "$c"
            else
                heading "$name" "$(meta verify "$c")"
                [[ -f "$LANE_DIR/$name.out" ]] && cat "$LANE_DIR/$name.out"
                verdict "$name" "$(meta phase "$c")" "$rc" "$took" "$limit"
                [[ "$rc" == budget || "$rc" == lost ]] || durations_new+="$name"$'\t'"$took"$'\n'
            fi
            shown=$(( shown + 1 ))
        done
        (( shown < total )) || break
        show_status
        sleep 1
    done
    clear_status
    rm -rf "$LANE_DIR"; LANE_DIR=""
fi

# Record this run's laned durations for the next run's order, keeping the
# records of checks this run did not select. Best effort: a run that cannot
# write it still reports.
if [[ -n "$durations_new" ]]; then
    {
        mkdir -p "$(dirname "$DURATIONS")" && dtmp="$(mktemp "$DURATIONS.XXXXXX")" &&
        { printf '%s' "$durations_new"
          if [[ -f "$DURATIONS" ]]; then
              awk -F'\t' 'NR == FNR { seen[$1] = 1; next } !($1 in seen)' <(printf '%s' "$durations_new") "$DURATIONS"
          fi
        } > "$dtmp" && mv "$dtmp" "$DURATIONS"
    } 2>/dev/null || { [[ -n "${dtmp:-}" ]] && rm -f "$dtmp"; }
fi

# A filter that matches nothing is a typo, not a green run.
if (( ran == 0 )); then
    printf '%s✗ no check matched VERIFY_TAGS=%s VERIFY_CHECKS=%s%s\n' \
        "$RED" "${VERIFY_TAGS:-}" "${VERIFY_CHECKS:-}" "$OFF" >&2
    exit 1
fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
printf '%s%ssummary%s\n' "$BLD" "$BLU" "$OFF"
printf '  %s%d passed%s   %s%d failed%s   %s%d skipped%s\n' \
    "$GRN" "$pass" "$OFF" "$RED" "$fail" "$OFF" "$YLW" "$skip" "$OFF"

if (( skip )); then
    printf '\n%sskipped:%s\n' "$YLW" "$OFF"
    for n in "${skipped_names[@]}"; do printf '  · %s\n' "$n"; done
fi

if (( fail )); then
    printf '\n%sfailed:%s\n' "$RED" "$OFF"
    for n in "${failed_names[@]}"; do printf '  ✗ %s\n' "$n"; done
    # Say it once. Eight checks each reporting a missing image reads as eight
    # problems; it is one, and it is not a problem with the code.
    if [[ -s "$MDB_IMAGE_SNAPSHOT" ]]; then
        reclaimed=0
        while IFS= read -r img; do
            [[ -n "$img" ]] || continue
            with_runtime mdb_ctr image inspect "$img" >/dev/null 2>&1 || reclaimed=$(( reclaimed + 1 ))
        done < "$MDB_IMAGE_SNAPSHOT"
        if (( reclaimed > 0 )); then
            printf '\n%s%d image(s) that existed when this run started are gone.%s\n' \
                "$YLW" "$reclaimed" "$OFF"
            printf '%sDocker reclaims unused images under disk pressure. Failures above that\n' "$DIM"
            printf 'say "image not built yet" are that, not defects -- free disk space and\n'
            printf 're-run.%s\n' "$OFF"
        fi
    fi

    printf '\n%sA failing check is the point: fix the root cause, never the check.%s\n' "$DIM" "$OFF"
fi

# The run's own time, against its budget (owner, 2026-12-09: "it should never
# take more than 30 mins"). Over it, the run fails even when every check passed.
elapsed=$(( SECONDS - RUN_STARTED ))
# The host's load beside it: a wait that timed out on a host at 20 times its CPUs
# is worth running again before anything else is concluded from it.
printf '\n%s%d check(s) in %dm%02ds, %d lane(s), host load %s at the start, %s at the end, %s CPUs%s\n' \
    "$DIM" "$ran" $(( elapsed / 60 )) $(( elapsed % 60 )) "$JOBS" "$LOAD_STARTED" "$(host_load)" \
    "$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo '?')" "$OFF"
if (( ${held:-0} )); then
    printf '%sthe container engine answered slowly (over %ss), so checks waited for it: a timeout above may be the host, not the code%s\n' \
        "$YLW" "$ENGINE_SLOW" "$OFF"
fi
# Containers the engine lists with no name and nothing behind them, left by a
# removal it lost under load. No command removes them (design.md D-146, D-148).
lost="$(with_runtime with_timeout 30 mdb_ctr ps -a --format '{{.ID}}|{{.Names}}|{{.Image}}' 2>/dev/null | awk -F'|' 'NF == 3 && $2 == "" { printf " %s", $1 }' || true)"
if [[ -n "$lost" ]]; then
    printf '%s%d container(s) without a name are listed by the engine:%s. Only restarting it clears them%s\n' \
        "$YLW" "$(wc -w <<<"$lost")" "$lost" "$OFF"
fi
over=0
if (( BUDGET > 0 && elapsed >= BUDGET )); then
    over=1
    printf '%s✗ the run took %ds, over the %ds budget (VERIFY_BUDGET): find the slow check, do not raise the budget%s\n' \
        "$RED" "$elapsed" "$BUDGET" "$OFF"
fi
(( fail == 0 && over == 0 )) || exit 1

printf '\n%s✓ all checks green%s\n' "$GRN" "$OFF"
