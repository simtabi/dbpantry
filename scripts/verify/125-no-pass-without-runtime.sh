#!/usr/bin/env bash
# verify: no check passes because no container runtime is reachable; a missing runtime fails (need_runtime), it is never a skip or a pass
# tags: fast structure
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-015: checks 34 and 107 ran their static half, then
# `exit 0` when mdb_runtime_ready failed, so a machine with no engine reported
# the live half as passed. CLAUDE.md: a container runtime is required, and a
# check stops rather than mocking. need_runtime fails with the reason.

files=(scripts/verify/[0-9]*.sh)
(( ${#files[@]} >= 100 )) || vfail "found ${#files[@]} checks; expected at least 100, so the glob is broken"

hits=""
for f in "${files[@]}"; do
    [[ "$f" == */125-no-pass-without-runtime.sh ]] && continue
    while IFS= read -r line; do
        [[ -n "$line" ]] && hits="${hits}
       $f:$line"
    done < <(awk '
        /mdb_runtime_ready/ && /if[[:space:]]+!/ { start = NR; next }
        start && NR - start <= 3 && /(^|[^a-z_])(exit 0|vskip)/ { print start ": passes or skips when no runtime is reachable"; start = 0 }
        NR - start > 3 { start = 0 }' "$f")
done
[[ -z "$hits" ]] || vfail "use need_runtime, which fails, instead of passing without a runtime:$hits"
vinfo "${#files[@]} checks: none passes or skips for want of a container runtime"
