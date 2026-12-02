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

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
cd "$ROOT" || exit 1

readonly EXIT_SKIP=3
# shellcheck source=harness-lib.sh
. "$HERE/harness-lib.sh"
CHECK_TIMEOUT="${VERIFY_CHECK_TIMEOUT:-1800}"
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
MDB_IMAGE_SNAPSHOT="$(mktemp)"
export MDB_IMAGE_SNAPSHOT
trap 'rm -f "$MDB_IMAGE_SNAPSHOT"; [[ -n "${VERIFY_BIN_DIR:-}" ]] && rm -rf "$VERIFY_BIN_DIR"' EXIT
mdb_ctr images --format '{{.Repository}}:{{.Tag}}' > "$MDB_IMAGE_SNAPSHOT" 2>/dev/null || true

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


for c in "${CHECKS[@]}"; do
    name="$(basename "$c" .sh)"
    desc="$(meta verify "$c")"
    tags="$(meta tags "$c")"
    phase="$(meta phase "$c")"

    selected "$name" "$tags" || continue
    ran=$(( ran + 1 ))

    # The name on its own line and the description wrapped beneath it, so a
    # long description never runs under the next column or the next check.
    printf '%s→%s %s%s%s\n' "$BLU" "$OFF" "$BLD" "$name" "$OFF"
    [[ -n "$desc" ]] && fold -s -w "$(( WRAP - 2 ))" <<<"$desc" | sed "s/^/  ${DIM}/; s/\$/${OFF}/"

    if ! on_backend "$c"; then
        skip=$(( skip + 1 )); skipped_names+=("$name")
        printf '  %s· skip%s %snot a %s check (# backends: %s)%s\n' "$YLW" "$OFF" "$DIM" \
            "$VERIFY_BACKEND" "$(meta backends "$c" | sed 's/^$/compose/')" "$OFF"
        continue
    fi

    rc=0
    started=$SECONDS
    # A check's lines are shown as it prints them, so a long one is visibly
    # working; its verdict and time follow. No check reads the terminal: a
    # stub or a prompt reading stdin would otherwise wait on the keyboard for
    # ever, where CI's empty stdin passes. And none runs for ever: past
    # VERIFY_CHECK_TIMEOUT it is stopped, given time to clean up, and failed.
    WITH_TIMEOUT_GRACE=120 with_timeout "$CHECK_TIMEOUT" "$c" </dev/null 2>&1 || rc=$?
    took="$(( SECONDS - started ))s"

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
            fail=$(( fail + 1 )); failed_names+=("$name (stopped after ${CHECK_TIMEOUT}s)")
            printf '  %s✗ fail%s %sstopped after %ss (VERIFY_CHECK_TIMEOUT)%s\n' "$RED" "$OFF" "$DIM" "$CHECK_TIMEOUT" "$OFF"
            ;;
        *)
            fail=$(( fail + 1 )); failed_names+=("$name (phase $phase)")
            printf '  %s✗ fail%s %s(expected until phase %s)  %s%s\n' "$RED" "$OFF" "$DIM" "$phase" "$took" "$OFF"
            ;;
    esac
    printf '\n'
done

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
            mdb_ctr image inspect "$img" >/dev/null 2>&1 || reclaimed=$(( reclaimed + 1 ))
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
    exit 1
fi

printf '\n%s✓ all checks green%s\n' "$GRN" "$OFF"
