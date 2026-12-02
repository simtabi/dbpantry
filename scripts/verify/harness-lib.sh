#!/usr/bin/env bash
# shellcheck shell=bash
#
# What the runner (run.sh) and the checks (lib.sh) share. Sourced, never run.

# with_timeout SECS CMD...: run CMD, and stop it (and its children) if it is
# still running after SECS seconds; then return 124, as timeout(1) does. macOS
# ships no timeout(1), and a probe such as `compose exec` can block for ever.
# A TERM comes first; KILL follows WITH_TIMEOUT_GRACE seconds later (2), so a
# check given longer can run its cleanup.
with_timeout() {
    local secs="$1" grace="${WITH_TIMEOUT_GRACE:-2}" pid dog rc start=$SECONDS; shift
    "$@" &
    pid=$!
    # The watchdog sleeps in the background and waits, so a TERM from here
    # ends it at once rather than after its sleep.
    (
        trap 'kill "$s" 2>/dev/null; exit 0' TERM
        sleep "$secs" & s=$!; wait "$s"
        pkill -TERM -P "$pid" 2>/dev/null; kill -TERM "$pid" 2>/dev/null
        sleep "$grace" & s=$!; wait "$s"
        pkill -KILL -P "$pid" 2>/dev/null; kill -KILL "$pid" 2>/dev/null
    ) &
    dog=$!
    wait "$pid"; rc=$?
    kill -TERM "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
    if (( rc > 128 && SECONDS - start >= secs )); then
        return 124
    fi
    return "$rc"
}


# verify_build_dbpantry ROOT OUT: build the dbpantry binary from ROOT's src/
# into OUT. The kit first (design.md D-85), so the binary embeds the scripts as
# they are now, not as the last `make kit` left them; it writes only
# src/internal/kit/files, which is gitignored build output.
verify_build_dbpantry() {
    local root="$1" out="$2"
    make -s -C "$root" --no-print-directory kit >&2 || return 1
    CGO_ENABLED=0 go -C "$root/src" build -o "$out" ./cmd/dbpantry >&2
}
