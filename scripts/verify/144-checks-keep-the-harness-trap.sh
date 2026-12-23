#!/usr/bin/env bash
# verify: no check installs its own EXIT trap, which would replace the harness's and skip its container and file cleanup (no container)
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# lib.sh installs the one EXIT trap (mdb_cleanup). A `trap ... EXIT` in a check
# replaces it, so every container, network and add_cleanup command the check
# registered is silently skipped. Audit 2026-12-22 (F-040) found four checks
# doing it (104, 123, 138, 140); register the work with add_cleanup instead.
# At the start of a line or after ; & | (a `cond && trap` or `x; trap`), for
# EXIT or its number 0, ended by a space, ; or the line's end (review, F-046).
trap_re='(^|[;&|])[[:space:]]*trap[[:space:]].*[[:space:]](EXIT|0)([[:space:];]|$)'

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-traps.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
# shellcheck disable=SC2016  # the planted trap is literal text
printf '#!/usr/bin/env bash\nwork=x\ntrap '"'"'rm -rf "$work"'"'"' EXIT\n' > "$tmp/bad.sh"
printf '#!/usr/bin/env bash\nadd_cleanup "rm -rf x"\ngrep -qE "^trap foo EXIT" scripts/backup\n' > "$tmp/good.sh"
grep -qE "$trap_re" "$tmp/bad.sh" || vfail "the trap scan misses a planted EXIT trap"
# shellcheck disable=SC2016  # literal sample lines
for line in 'trap "rm -rf x" EXIT;' 'trap "rm -rf x" 0' '[[ -d x ]] && trap "rm -rf x" EXIT' 'cd x; trap "rm -rf x" EXIT'; do
    grep -qE "$trap_re" <<<"$line" || vfail "the trap scan misses: $line"
done
for line in 'trap "kill 0" TERM' 'grep -qE "^trap foo EXIT" scripts/backup' 'add_cleanup "rm -rf x"'; do
    ! grep -qE "$trap_re" <<<"$line" || vfail "the trap scan flags a safe line: $line"
done
! grep -qE "$trap_re" "$tmp/good.sh" || vfail "the trap scan flags add_cleanup or a grep for a trap"

n=0 bad=""
for f in scripts/verify/[0-9]*.sh; do
    n=$(( n + 1 ))
    hits="$(grep -nE "$trap_re" "$f" || true)"
    [[ -z "$hits" ]] || bad+="      ${f##*/}:${hits%%$'\n'*}"$'\n'
done
(( n >= 140 )) || vfail "inspected only $n checks; the glob no longer finds them"
[[ -z "$bad" ]] || vfail "these checks install their own EXIT trap, replacing the harness's cleanup:
${bad}       use add_cleanup instead"
vinfo "$n checks inspected: none installs its own EXIT trap (a planted one is caught)"
