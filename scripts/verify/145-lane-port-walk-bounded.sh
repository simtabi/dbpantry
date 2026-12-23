#!/usr/bin/env bash
# verify: a lane's search for free ports stops at the end of the lane's own block rather than walking into the next lane's (no container)
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Audit 2026-12-22 (F-042): scratch_stack moved a busy fixture base up by 200
# and a busy stack port up by 1 with no bound, so on a busy host lane L could
# take ports from lane L+1's block, the race the blocks exist to prevent.
# _next_free BASE STEP LIMIT PROBE walks from BASE in STEPs while PROBE says
# busy, and fails rather than reach LIMIT; an empty LIMIT is no bound.
declare -F _next_free >/dev/null || vfail "lib.sh has no _next_free: the port walks in scratch_stack are unbounded"

all_busy()  { return 0; }
none_busy() { return 1; }
busy_below_57400() { (( $1 < 57400 )); }

[[ "$(_next_free 57000 200 57895 none_busy)" == 57000 ]] || vfail "_next_free moved off a free base"
[[ "$(_next_free 57000 200 57895 busy_below_57400)" == 57400 ]] || vfail "_next_free did not stop at the first free base"
if out="$(_next_free 57000 200 57895 all_busy)"; then
    vfail "_next_free left the block on an all-busy host (gave $out, limit 57895)"
fi
if out="$(_next_free 57895 200 57895 none_busy)"; then
    vfail "_next_free accepted a free base at its limit (gave $out): a run of ports stepped past the block"
fi
[[ "$(_next_free 41000 1 "" busy_below_57400)" == 57400 ]] || vfail "_next_free with no limit did not walk on"

# scratch_stack uses it for both walks, with the lane's block end as LIMIT.
# shellcheck disable=SC2016  # literal variable names in the patterns
n="$(grep -cE '_next_free "\$(fbase|base)"' scripts/verify/lib.sh || true)"
(( n == 2 )) || vfail "scratch_stack calls _next_free $n time(s); both the fixture and the stack port walks should"
# shellcheck disable=SC2016  # literal variable names in the patterns
grep -qE 'while _(fixture_)?port(s)?_busy "\$f?base"; do' scripts/verify/lib.sh \
    && vfail "scratch_stack still walks ports in an unbounded while loop"
vinfo "lane port walks stop at the lane's block: a free base is kept, the first free one is found, an all-busy block fails"
