#!/usr/bin/env bash
#
# The Go module's checks, as CI runs them. The module lives in src/, so every
# command runs go with -C src: a bare `go test ./...` at the root finds no
# packages and passes.
#
# Usage: scripts/dev/go.sh fmt-check|vet|test|lint
#   GO names the toolchain (default go); GOLANGCI_LINT_VERSION the linter.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

GO="${GO:-go}"

case "${1:-}" in
    fmt-check)
        out="$(gofmt -l src)"
        if [[ -n "$out" ]]; then
            printf 'not gofmt-clean:\n%s\n' "$out" >&2
            exit 1
        fi
        ;;
    vet)
        "$GO" -C src vet ./...
        ;;
    test)
        # On the generated kit: the tests fail rather than skip without it.
        DBPANTRY_KIT_REQUIRED=1 "$GO" -C src test -race -count=1 ./...
        ;;
    lint)
        # Built with this Go, so it understands the stdlib it reads.
        "$GO" -C src run "github.com/golangci/golangci-lint/v2/cmd/golangci-lint@${GOLANGCI_LINT_VERSION:?}" run ./...
        ;;
    *)
        printf 'usage: %s fmt-check|vet|test|lint\n' "$0" >&2
        exit 2
        ;;
esac
