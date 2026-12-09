#!/usr/bin/env bash
# verify: the harness runs checks in VERIFY_JOBS lanes at once, runs a check marked "# alone:" first with nothing beside it, reports the rest in numeric order, still stops one that outruns its timeout, and fails a run that outlasts VERIFY_BUDGET (a planted harness, no container)
# tags: fast structure
# phase: 1
# alone: times planted checks in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Owner, 2026-12-09: "it should never take more than 30 mins". A full run took
# about 56 minutes because run.sh ran 140 checks one after another, and about
# 30 of them each spend 80-160s booting a scratch stack of their own. Those
# share nothing, so they run in lanes; a check that does share something (the
# operator's stack, the checkout's files, a fixed name or port) says so with
# "# alone: <why>" and runs with no other check. The run fails past
# VERIFY_BUDGET seconds (1800 by default), so a slow-down is a red run rather
# than a habit.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-lanes.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"

# plant NAME BODY [EXTRA-HEADER]: a check that logs its start and end.
plant() {
    local f="$tmp/scripts/verify/$1.sh"
    {
        printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: structure\n# phase: 1\n' "$1"
        [[ -n "${3:-}" ]] && printf '%s\n' "$3"
        # shellcheck disable=SC2016  # expanded by the planted check
        printf 'printf "start %%s\\n" %s >> "$LANE_LOG"\n%s\nprintf "end %%s\\n" %s >> "$LANE_LOG"\n' "$1" "$2" "$1"
    } > "$f"
    chmod +x "$f"
}
plant 21-slow-a 'sleep 4'
plant 22-slow-b 'sleep 4'
plant 23-slow-c 'sleep 4'
plant 24-loner  'sleep 1' '# alone: planted; must see no other check running'
plant 25-quick  'echo "quick output"'

lane_log="$tmp/lanes.log"
run() { : > "$lane_log"; env -u VERIFY_CHECKS -u VERIFY_TAGS LANE_LOG="$lane_log" NO_COLOR=1 "$@" bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1; }

started=$SECONDS
run env VERIFY_JOBS=3 || vfail "the planted harness failed with 3 lanes: $(tail -5 "$tmp/out")"
took=$(( SECONDS - started ))
# One after another they take 12s and the loner 1s more; together, about 5.
(( took < 11 )) || vfail "three 4s checks in 3 lanes took ${took}s: they did not run at once"
vinfo "three 4s checks finished together (${took}s for the whole run) with VERIFY_JOBS=3"

# The loner ran with nothing else started or unfinished around it.
awk '
    $1 == "start" { running[$2] = 1 }
    $1 == "end"   { delete running[$2] }
    $1 == "start" && $2 == "24-loner" { for (r in running) if (r != "24-loner") bad = bad " " r }
    $1 == "end"   && $2 == "24-loner" { if (length(running) > 0) for (r in running) bad = bad " " r }
    END { if (bad != "") { print bad; exit 1 } }
' "$lane_log" >/dev/null || vfail "the check marked '# alone:' ran beside others: $(tr '\n' ' ' < "$lane_log")"
grep -q 'start 24-loner' "$lane_log" || vfail "the loner never ran: $(tr '\n' ' ' < "$lane_log")"
vinfo "a check marked '# alone:' ran with nothing beside it"

# The "# alone:" checks run first, one at a time, so no lane has to empty for
# each; the rest follow in numeric order, each with its output under its name.
order="$(grep -oE '^→ [0-9]+-[a-z-]+' "$tmp/out" | sed -E 's/^→ //' | tr '\n' ' ')"
[[ "$order" == "24-loner 21-slow-a 22-slow-b 23-slow-c 25-quick " ]] \
    || vfail "checks were not reported alone-first, then in numeric order: $order"
awk '/^→ 25-quick/{on=1} on && /quick output/{f=1} END{exit !f}' "$tmp/out" \
    || vfail "a check's output is not under its own name: $(cat "$tmp/out")"
grep -q '5 passed' "$tmp/out" || vfail "the summary does not count all five: $(tail -4 "$tmp/out")"
vinfo "the alone check is reported first, the rest in numeric order, each with its output under its name"

# One lane is the serial runner it always was.
run env VERIFY_JOBS=1 || vfail "VERIFY_JOBS=1 failed: $(tail -5 "$tmp/out")"
[[ "$(grep -c '^start' "$lane_log")" == 5 ]] || vfail "VERIFY_JOBS=1 did not run all five"
awk '$1=="start"{n++} $1=="end"{n--} n>1{exit 1}' "$lane_log" || vfail "VERIFY_JOBS=1 ran two checks at once"
vinfo "VERIFY_JOBS=1 runs one check at a time"

# A check that outruns its timeout is stopped in its lane; the others finish.
plant 26-sleeper 'sleep 60'
started=$SECONDS
if run env VERIFY_JOBS=3 VERIFY_CHECK_TIMEOUT=8; then vfail "a check past VERIFY_CHECK_TIMEOUT passed in a lane"; fi
(( SECONDS - started < 30 )) || vfail "a lane waited $(( SECONDS - started ))s for a check limited to 8s"
grep -q 'stopped after 8s' "$tmp/out" || vfail "the stopped check is not named: $(tail -8 "$tmp/out")"
grep -q '5 passed' "$tmp/out" || vfail "the other checks did not all pass beside the stopped one: $(tail -6 "$tmp/out")"
rm -f "$tmp/scripts/verify/26-sleeper.sh"
vinfo "a check that outruns VERIFY_CHECK_TIMEOUT is stopped in its lane, and the rest pass"

# The budget: a run that outlasts VERIFY_BUDGET fails, and says by how much.
if run env VERIFY_JOBS=1 VERIFY_BUDGET=5; then vfail "a run longer than VERIFY_BUDGET=5 passed: $(tail -4 "$tmp/out")"; fi
grep -q 'over the 5s budget' "$tmp/out" || vfail "the run past its budget does not say so: $(tail -4 "$tmp/out")"
run env VERIFY_JOBS=3 VERIFY_BUDGET=60 || vfail "a run inside its budget failed: $(tail -4 "$tmp/out")"
vinfo "a run past VERIFY_BUDGET fails and names the budget; one inside it passes"

# An "# alone:" header with no reason is refused, as every exemption needs one.
plant 27-bare 'true' '# alone:'
if bash "$tmp/scripts/verify/run.sh" --structure-only >"$tmp/out" 2>&1; then
    vfail "an '# alone:' header with no reason passed the structure check"
fi
grep -q 'alone' "$tmp/out" || vfail "the structure check does not name the bare '# alone:' header: $(cat "$tmp/out")"
vinfo "an '# alone:' header must give its reason"

# Every check that does something no other check may do at the same time says
# so. These are the shapes the 2026-12-09 audit found: rewriting the checkout's
# generated compose files, provisioning in the operator's stack, rebuilding the
# shared images, deploying to a cluster, and stopping processes host-wide. A
# check that does one of them without "# alone:" would run in a lane beside
# checks that read what it changes.
# shellcheck disable=SC2016  # literal $MDB_ROOT and $( in the pattern
shared_re='^[[:space:]]*(\[\[[^]]*\]\][[:space:]]*\|\|[[:space:]]*)?scripts/gen-compose[[:space:]]+>|cd "\$MDB_ROOT"[^)]*&& \./scripts/new-project|\$\(\./scripts/new-project|^[[:space:]]*(if ! )?build_image |MDB_VERIFY_(K8S|KIND)_CONTEXT:-|pkill -f '
unmarked() {   # FILE...: those matching shared_re with no "# alone:" reason
    local f
    for f in "$@"; do
        grep -qE "$shared_re" "$f" || continue
        [[ -n "$(grep -m1 -E '^# alone:' "$f" | sed -E 's/^# alone:[[:space:]]*//')" ]] || printf '%s\n' "${f##*/}"
    done
}
printf '#!/usr/bin/env bash\nscripts/gen-compose >/dev/null 2>&1\n' > "$tmp/bad.sh"
printf '#!/usr/bin/env bash\n# alone: rewrites the generated compose files\nscripts/gen-compose >/dev/null 2>&1\n' > "$tmp/good.sh"
[[ "$(unmarked "$tmp/bad.sh" "$tmp/good.sh")" == bad.sh ]] || vfail "the shared-state scan does not tell a marked check from an unmarked one"

checks=(scripts/verify/[0-9]*.sh)
(( ${#checks[@]} >= 130 )) || vfail "the shared-state scan read ${#checks[@]} checks; the harness has more"
matched=0
for f in "${checks[@]}"; do grep -qE "$shared_re" "$f" && matched=$(( matched + 1 )); done
(( matched >= 10 )) || vfail "the shared-state scan matched only $matched checks; it has stopped finding them"
bad="$(unmarked "${checks[@]}")"
[[ -z "$bad" ]] || vfail "these checks change shared state but are not marked '# alone:': $(tr '\n' ' ' <<< "$bad")"
vinfo "${#checks[@]} checks scanned: the $matched that change shared state are all marked '# alone:'"
