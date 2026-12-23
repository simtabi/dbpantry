#!/usr/bin/env bash
# verify: no product script or library pipes into an early-exiting grep, which under pipefail can read a found line as missing (no container)
# tags: structure fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Check 118 covers container logs in the harness. The scripts users run and the
# libraries they source run under `set -o pipefail` too: in `cmd | grep -q P`
# grep exits at its first match, a cmd still writing then takes SIGPIPE, and
# the pipeline fails although the line was there. `security find-certificate -a
# -Z` in scripts/certs dumps the whole login keychain, so a CA already trusted
# could read as missing and be added again. Capture the output first and match
# the variable (a here-string or [[ ]]), which has no pipe to break.

pipe_re='(^|[^|])\|[[:space:]]*grep[[:space:]]([^|]*[[:space:]])?-[a-zA-Z]*[qm]'
# Controls first (audit 2026-12-22, F-041): the pattern must catch a planted
# pipe into grep -q and grep -m, and pass a captured match and a || chain.
# shellcheck disable=SC2016  # literal sample lines
for line in 'security find-certificate -a | grep -q "$cn"' 'ps ax | grep -m1 x'; do
    grep -qE "$pipe_re" <<<"$line" || vfail "the pattern misses a planted early-exit grep: $line"
done
# shellcheck disable=SC2016  # literal sample lines
for line in 'out="$(security find-certificate -a)"; grep -q "$cn" <<<"$out"' 'cmd || grep -q x file'; do
    ! grep -qE "$pipe_re" <<<"$line" || vfail "the pattern flags a safe line: $line"
done

cd "$MDB_ROOT/scripts" || exit 1
n=0 bad=""
while IFS= read -r -d '' f; do
    [[ "$f" == *.sh ]] || head -1 "$f" | grep -qE '^#!.*(ba)?sh' || continue
    n=$(( n + 1 ))
    while IFS= read -r hit; do
        bad+="      ${f#./}:$hit"$'\n'
    done < <(grep -nE "$pipe_re" "$f" \
                 | grep -vE '^[0-9]+:[[:space:]]*#' || true)
done < <(find . -path ./verify -prune -o -type f -print0)
(( n >= 40 )) || vfail "inspected only $n scripts; the search no longer finds them"
[[ -z "$bad" ]] || vfail "a script pipes into an early-exiting grep (-q or -m), which pipefail can turn into a missed match:
${bad}       capture the output into a variable first, then match it"
vinfo "$n scripts inspected outside the harness: none pipes into grep -q or -m"
