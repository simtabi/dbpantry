#!/usr/bin/env bash
#
# Build the dbpantry binary from src/ (design.md D-68). A developer tool, not
# part of the kit the binary embeds: it needs the checkout's src/.
#
# Usage: scripts/dev/build-dbpantry.sh OUT      the host build, into OUT
#        scripts/dev/build-dbpantry.sh --cross  every release target of
#            src/.goreleaser.yaml into the org's layout:
#            build/<os>/dbpantry_<os>_<arch>[.exe] (macos, not darwin), and one
#            build/checksums.txt with build/-relative paths, so
#            `cd build && shasum -a 256 -c checksums.txt` verifies as it is.
#
# GO names the toolchain (default go).

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

GO="${GO:-go}"
CROSS_TARGETS=(linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 windows/arm64 freebsd/amd64 freebsd/arm64)

version="$(git describe --tags --always --dirty 2>/dev/null || echo dev)"
commit="$(git rev-parse --short HEAD 2>/dev/null || echo none)"
pkg=github.com/simtabi/dbpantry/src/internal/cli
ldflags="-s -w -X $pkg.version=$version -X $pkg.commit=$commit"

# build OUT [VAR=VALUE...]: one binary, OUT relative to the repository root,
# with GOOS/GOARCH (or nothing, for the host) in the environment.
build() {
    local out="$1"; shift
    mkdir -p "$(dirname "$out")"
    env CGO_ENABLED=0 "$@" "$GO" -C src build -trimpath -ldflags "$ldflags" -o "../$out" ./cmd/dbpantry
}

if [[ "${1:-}" != --cross ]]; then
    [[ -n "${1:-}" ]] || { printf 'usage: %s OUT | --cross\n' "$0" >&2; exit 2; }
    build "$1"
    printf 'built %s\n' "$1" >&2
    exit 0
fi

for t in "${CROSS_TARGETS[@]}"; do
    goos="${t%/*}" arch="${t#*/}" os="${t%/*}" ext=""
    [[ "$goos" == darwin ]] && os=macos
    [[ "$goos" == windows ]] && ext=.exe
    out="build/$os/dbpantry_${os}_${arch}${ext}"
    build "$out" GOOS="$goos" GOARCH="$arch"
    printf 'built %s\n' "$out"
done
(cd build && find . -mindepth 2 -type f -name 'dbpantry_*' | sed 's|^\./||' | sort | xargs shasum -a 256 > checksums.txt)
printf 'wrote build/checksums.txt (%s files)\n' "$(grep -c . build/checksums.txt)"
