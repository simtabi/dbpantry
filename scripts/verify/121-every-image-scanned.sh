#!/usr/bin/env bash
# verify: every image under images/ is built and Trivy-scanned by CI and by a release, not only the engines
# tags: fast structure ci security
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit (P2) found the scan matrix built from the engine
# descriptors alone, so caddy, cli, pgbouncer and patroni were never scanned in
# CI and three of them never in a release: 25 of the 40 fixable HIGH findings
# that day sat in images no gate could fail on. The matrix is now the engines
# plus `scripts/ci-matrix support`, which is derived from images/*/Dockerfile,
# and both workflows build each entry through scripts/ci-build-image.

dirs=""
n=0
for f in images/*/Dockerfile; do
    [[ -f "$f" ]] || continue
    d="${f#images/}"; d="${d%/Dockerfile}"
    dirs="$dirs $d"; n=$(( n + 1 ))
done
(( n >= 8 )) || vfail "found $n images/*/Dockerfile; expected at least 8, so the glob is broken"

[[ -x scripts/ci-matrix ]] || vfail "scripts/ci-matrix is missing"
support="$(scripts/ci-matrix support 2>&1)" || vfail "scripts/ci-matrix support failed: $support"
engines="$(scripts/ci-matrix versions)" || vfail "scripts/ci-matrix versions failed"
covered="$(printf '%s %s' "$engines" "$support" | grep -oE '"engine":"[a-z0-9-]+"' | cut -d'"' -f4 | sort -u)"

missing=""
for d in $dirs; do
    grep -qxF "$d" <<<"$covered" || missing="$missing $d"
done
[[ -z "$missing" ]] || vfail "images with a Dockerfile that no scan matrix entry builds:$missing"
vinfo "all $n images/*/Dockerfile are in the scan matrix (engines plus scripts/ci-matrix support)"

for wf in .github/workflows/ci.yml .github/workflows/release.yml; do
    grep -qE 'ci-matrix support' "$wf" || vfail "$wf does not add scripts/ci-matrix support to its scan matrix"
    grep -qE 'scripts/ci-build-image ' "$wf" || vfail "$wf does not build matrix entries through scripts/ci-build-image"
done
vinfo "ci.yml and release.yml both scan the support images and build them the same way"
