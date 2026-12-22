#!/usr/bin/env bash
# verify: build-go-tool retries every step that reaches the network (clone, module fetches) three times before it fails the image build
# tags: fast structure supply-chain
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# design.md D-121. On 2026-12-01 `make up` failed because one module download
# inside the pg image's postgres_exporter step hit an i/o timeout at the Go
# module proxy, and build-go-tool ran each network step once. This check holds
# two things:
#
#   1. retry() retries a failing command and gives up after the third try;
#   2. every network step in build-go-tool goes through it.

cd "$MDB_ROOT" || vfail "no repository root"

helper=images/_shared/gotools/build.sh
need_file "$helper"

# --- 1. retry ---------------------------------------------------------------
fn="$(sed -n '/^retry()/,/^}/p' "$helper")"
[[ -n "$fn" ]] || vfail "$helper defines no retry()"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-verify-retry.XXXXXX")" || vfail "mktemp failed"
add_cleanup "rm -rf '$tmp'"
# flaky N: fails until it has been called N times.
run_retry() {
    local fails="$1"
    rm -f "$tmp/count"
    sh -c 'sleep() { :; }
name=test
'"$fn"'
flaky() { c=$(cat "$1/count" 2>/dev/null || echo 0); c=$((c + 1)); echo "$c" > "$1/count"; [ "$c" -gt "$2" ]; }
retry flaky "$1" "$2"' sh "$tmp" "$fails" 2>/dev/null
}
run_retry 2 || vfail "retry() gave up on a command that fails twice and then succeeds"
[[ "$(cat "$tmp/count")" == 3 ]] || vfail "retry() ran a twice-failing command $(cat "$tmp/count") time(s), expected 3"
if run_retry 3; then vfail "retry() succeeded on a command that failed all three tries"; fi
[[ "$(cat "$tmp/count")" == 3 ]] || vfail "retry() ran an always-failing command $(cat "$tmp/count") time(s), expected 3"
vinfo "retry() retries a failing step and stops after the third try"

# --- 2. every network step goes through it ----------------------------------
code="$(grep -vE '^[[:space:]]*#' "$helper")"
steps=0
while IFS= read -r line; do
    steps=$(( steps + 1 ))
    [[ "$line" =~ (^|[[:space:]\&\|\;])retry[[:space:]] ]] \
        || vfail "$helper runs a network step without retry: $(echo "$line" | xargs)"
done < <(grep -E '(^|[[:space:]])go (get|mod (tidy|download))([[:space:]]|$)' <<< "$code")
(( steps >= 4 )) || vfail "found $steps go module step(s) in $helper, expected at least 4; the pattern is wrong"
clones="$(grep -cE 'git clone' <<< "$code")"
(( clones == 1 )) || vfail "$helper runs git clone $clones time(s), expected once, inside clone()"
grep -qE '^clone\(\) \{.*git clone' <<< "$code" || vfail "$helper's git clone is not inside clone()"
grep -qE '^retry clone$' <<< "$code" || vfail "$helper does not run clone through retry"
vinfo "$steps module step(s) and the clone all go through retry"
