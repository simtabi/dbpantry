#!/usr/bin/env bash
# verify: no check pipes a container's logs into an early-exiting grep, which under pipefail reads a found line as missing (no container)
# tags: structure fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The harness runs with pipefail. `mdb_ctr logs NAME | grep -q PATTERN` stops
# reading at its first match, the logs command then takes SIGPIPE, and the
# pipeline fails although the line was there. A check that requires the line
# then fails at random on a long log (check 16 on MariaDB, 2026-12-02), and a
# check that forbids it passes when it should not (check 10). Capture the
# output first, then match it, as checks 16 and 35 do.

cd "$MDB_ROOT/scripts/verify" || exit 1
n=0 bad=""
for f in [0-9]*.sh; do
    n=$(( n + 1 ))
    [[ "$f" == "${BASH_SOURCE[0]##*/}" ]] && continue
    while IFS= read -r hit; do
        bad+="      $f:$hit"$'\n'
    done < <(grep -nE '(logs|_logs)[^|#]*\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*[qm]' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
done
(( n >= 100 )) || vfail "inspected only $n checks; the glob no longer finds the harness"
[[ -z "$bad" ]] || vfail "a check pipes container logs into an early-exiting grep (-q or -m), which pipefail turns into a missed match:
${bad}       capture the logs into a variable first, then match"
vinfo "$n checks inspected: none pipes container logs into grep -q or -m"
