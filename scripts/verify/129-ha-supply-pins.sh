#!/usr/bin/env bash
# verify: the HA images install exact, verified versions: Patroni's Python packages from a hash-locked requirements file, pgBouncer at a pinned package version, and the chart's CloudNativePG image by digest
# tags: fast structure supply ha
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-011. Every base image is pinned by digest
# (images/bases.tsv), but three things inside the HA path were not:
#   - Patroni's venv pinned patroni itself and nothing else, so psycopg and
#     every transitive package resolved fresh on each build, unverified;
#   - pgBouncer took whatever PGDG served that day (its ARG was never used);
#   - the chart's CloudNativePG operand was a bare tag, which can move.

pd=images/patroni/Dockerfile req=images/patroni/requirements.txt
[[ -f "$req" ]] || vfail "$req is missing: Patroni's packages are not locked"
grep -qE -- '--require-hashes' "$pd" || vfail "$pd does not install with --require-hashes"
grep -qE -- '-r[[:space:]]+/[^ ]*requirements\.txt|--requirement' "$pd" || vfail "$pd does not install from the requirements file"
grep -qE '"psycopg\[binary\]"' "$pd" && vfail "$pd still installs an unpinned psycopg"
# Each requirement: name==version, then at least one --hash line.
pkgs=0 bad=""
while IFS= read -r line; do
    [[ "$line" =~ ^[A-Za-z0-9] ]] || continue
    pkgs=$((pkgs + 1))
    [[ "$line" =~ ^[A-Za-z0-9._-]+(\[[a-z0-9,]+\])?==[0-9][^[:space:]]*[[:space:]]+\\$ ]] || bad="${bad}
       not pinned with hashes: $line"
done < "$req"
(( pkgs >= 10 )) || vfail "$req holds $pkgs requirements; expected at least 10 (Patroni and its dependencies)"
[[ -z "$bad" ]] || vfail "$req:$bad"
hashes="$(grep -cE -- '--hash=sha256:[0-9a-f]{64}' "$req")"
(( hashes >= pkgs )) || vfail "$req has $hashes hashes for $pkgs packages"

bd=images/pgbouncer/Dockerfile
grep -qE '^ARG PGBOUNCER_VERSION=[0-9]+\.[0-9]+\.[0-9]+' "$bd" || vfail "$bd: PGBOUNCER_VERSION has no pinned default"
grep -qE 'pgbouncer="?\$\{PGBOUNCER_VERSION\}' "$bd" || vfail "$bd installs pgbouncer without its pinned version"

v=deploy/helm/dbpantry/values.yaml
img="$(grep -E '^[[:space:]]+imageName:' "$v" | head -1)"
[[ -n "$img" ]] || vfail "no imageName in $v, so the parse is broken"
[[ "$img" =~ @sha256:[0-9a-f]{64} ]] || vfail "the CloudNativePG image is not pinned by digest:$img"
vinfo "Patroni: $pkgs packages, $hashes hashes; pgBouncer pinned; CloudNativePG by digest"
