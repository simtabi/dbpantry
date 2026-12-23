#!/usr/bin/env bash
# verify: the harness runs checks in VERIFY_JOBS lanes at once (at most 8), slowest last run first, runs a check marked "# alone:" first with nothing beside it, reports the rest in numeric order, still stops one that outruns its timeout, stops and fails a run that reaches VERIFY_BUDGET, and on an interrupt stops every check and waits for its cleanup (a planted harness, no container)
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

# most_at_once -- the most checks that were running together, from the lane log.
most_at_once() { awk '$1=="start"{ if (++n > m) m = n } $1=="end"{ n-- } END{ print m + 0 }' "$lane_log"; }

# Counted, not timed. This used to require the run to finish within 11s, but a
# healthy run takes 10s, so a busy host failed it at 14s and 15s with all three
# lanes working (2026-12-23). The VERIFY_JOBS=1 run below is the control: it
# must count 1.
run env VERIFY_JOBS=3 || vfail "the planted harness failed with 3 lanes: $(tail -5 "$tmp/out")"
most="$(most_at_once)"
[[ "$most" == 3 ]] || vfail "at most $most of three 4s checks ran at once in 3 lanes: $(tr '\n' ' ' < "$lane_log")"
vinfo "three 4s checks ran at once with VERIFY_JOBS=3"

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

# Escaped bug (full verify, OrbStack, 2026-12-09: 135 passed, then "the run
# took 1802s, over the 1800s budget" with 131 stopped after 147s): lanes took
# checks in numeric order, so a slow check numbered late (131, ~140s) started
# near the end and ran alone while the other lanes sat empty. A run records
# how long each laned check took (VERIFY_DURATIONS, run/verify-durations.tsv
# by default) and the next run starts the slowest first; the report keeps its
# numeric order.
durations="$tmp/run/verify-durations.tsv"
[[ -s "$durations" ]] || vfail "a run did not record its checks' durations in run/verify-durations.tsv"
for n in 21-slow-a 22-slow-b 23-slow-c 25-quick; do
    grep -qE "^$n	[0-9]+\$" "$durations" || vfail "run/verify-durations.tsv has no line for $n: $(tr '\n' '|' < "$durations")"
done
grep -q '24-loner' "$durations" && vfail "an '# alone:' check was recorded, though it never takes a lane"
printf '21-slow-a\t1\n22-slow-b\t1\n23-slow-c\t1\n25-quick\t300\n99-gone\t7\n' > "$durations"
run env VERIFY_JOBS=2 || vfail "the planted harness failed with recorded durations: $(tail -5 "$tmp/out")"
first="$(grep '^start' "$lane_log" | grep -v 24-loner | head -1 | cut -d' ' -f2)"
[[ "$first" == 25-quick ]] || vfail "the check recorded as slowest did not start first: $(tr '\n' ' ' < "$lane_log")"
order="$(grep -oE '^→ [0-9]+-[a-z-]+' "$tmp/out" | sed -E 's/^→ //' | tr '\n' ' ')"
[[ "$order" == "24-loner 21-slow-a 22-slow-b 23-slow-c 25-quick " ]] \
    || vfail "with recorded durations the report left numeric order: $order"
grep -qE '^99-gone	7$' "$durations" || vfail "a run dropped the recorded duration of a check it did not select"
grep -qE '^25-quick	[0-9]$' "$durations" || vfail "a run did not replace a check's old duration with its new one: $(tr '\n' '|' < "$durations")"
vinfo "lanes start the checks that took longest last run first (run/verify-durations.tsv), and the report stays numeric"

# One lane is the serial runner it always was.
run env VERIFY_JOBS=1 || vfail "VERIFY_JOBS=1 failed: $(tail -5 "$tmp/out")"
[[ "$(grep -c '^start' "$lane_log")" == 5 ]] || vfail "VERIFY_JOBS=1 did not run all five"
[[ "$(most_at_once)" == 1 ]] || vfail "VERIFY_JOBS=1 ran two checks at once: $(tr '\n' ' ' < "$lane_log")"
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

# The budget stops the run, not only the verdict: a check still running when
# the budget runs out is stopped, and the run ends near the budget rather than
# after every check's own VERIFY_CHECK_TIMEOUT (review of PR 64, finding 4).
plant 26-sleeper 'sleep 60'
started=$SECONDS
if run env VERIFY_JOBS=2 VERIFY_BUDGET=6 VERIFY_CHECK_TIMEOUT=600; then vfail "a run with a 60s check passed a 6s budget"; fi
(( SECONDS - started < 30 )) || vfail "a run with VERIFY_BUDGET=6 went on for $(( SECONDS - started ))s: the budget does not stop it"
grep -q 'over the 6s budget' "$tmp/out" || vfail "the stopped run does not name its budget: $(tail -6 "$tmp/out")"
grep -q 'end 26-sleeper' "$lane_log" && vfail "the 60s check ran to its end past the budget"
rm -f "$tmp/scripts/verify/26-sleeper.sh"
vinfo "a run that reaches VERIFY_BUDGET stops the checks still running and fails"

# Lanes take ports and subnets from eight fixed blocks (lib.sh, scratch_stack),
# so a ninth lane would share one with lane 0 (finding 3).
if run env VERIFY_JOBS=9; then vfail "VERIFY_JOBS=9 was accepted, though lanes 0 and 8 would share ports and a subnet"; fi
grep -q 'VERIFY_JOBS' "$tmp/out" || vfail "VERIFY_JOBS=9 failed without naming the setting: $(tail -3 "$tmp/out")"
vinfo "VERIFY_JOBS above 8 is refused"

# An interrupt stops every lane's check, lets each clean up, waits for that,
# and only then removes the run's files and exits 130 (findings 1 and 2). The
# planted checks sleep in the foreground, so bash runs their TERM trap only
# once the sleep itself is stopped: the whole check, not just its shell.
for n in 28-held-a 29-held-b; do
    # shellcheck disable=SC2016  # expanded by the planted check
    plant "$n" 'sleep 30' "trap 'sleep 1; printf \"cleaned %s\\\\n\" $n >> \"\$LANE_LOG\"; exit 143' TERM"
done
for n in 21-slow-a 22-slow-b 23-slow-c 24-loner 25-quick; do mv "$tmp/scripts/verify/$n.sh" "$tmp/$n.parked"; done
: > "$lane_log"; mkdir -p "$tmp/t"
env -u VERIFY_CHECKS -u VERIFY_TAGS TMPDIR="$tmp/t" LANE_LOG="$lane_log" NO_COLOR=1 VERIFY_JOBS=2 \
    bash "$tmp/scripts/verify/run.sh" >"$tmp/out" 2>&1 &
runner=$!
deadline=$(( SECONDS + 15 ))
until [[ "$(grep -c '^start' "$lane_log")" == 2 ]] || (( SECONDS > deadline )); do sleep 0.2; done
[[ "$(grep -c '^start' "$lane_log")" == 2 ]] || { kill -KILL "$runner" 2>/dev/null; vfail "the two held checks never both started: $(cat "$tmp/out")"; }
started=$SECONDS
kill -TERM "$runner"
rc=0; wait "$runner" || rc=$?
cleaned="$(grep -c '^cleaned' "$lane_log")"
for n in 21-slow-a 22-slow-b 23-slow-c 24-loner 25-quick; do mv "$tmp/$n.parked" "$tmp/scripts/verify/$n.sh"; done
rm -f "$tmp/scripts/verify/28-held-a.sh" "$tmp/scripts/verify/29-held-b.sh"
[[ "$rc" == 130 ]] || vfail "an interrupted run exited $rc, not 130: $(tail -4 "$tmp/out")"
(( SECONDS - started < 15 )) || vfail "the interrupted run took $(( SECONDS - started ))s to stop: its checks were not stopped"
[[ "$cleaned" == 2 ]] || vfail "the run exited before its checks cleaned up ($cleaned of 2): $(tr '\n' ' ' < "$lane_log")"
grep -q '^end' "$lane_log" && vfail "an interrupted check ran to its end: $(tr '\n' ' ' < "$lane_log")"
grep -q 'interrupted' "$tmp/out" || vfail "the interrupted run does not say so: $(tail -3 "$tmp/out")"
left="$(find "$tmp/t" -maxdepth 1 -name 'mdb-verify-*' | tr '\n' ' ')"
[[ -z "$left" ]] || vfail "the interrupted run left its files behind: $left"
vinfo "an interrupt stops both lanes' checks, waits for their cleanup, removes its files and exits 130"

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
