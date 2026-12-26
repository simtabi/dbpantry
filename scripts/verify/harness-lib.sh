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
    # The watchdog sleeps in the background and waits, so a signal from here
    # ends it at once rather than after its sleep. USR1, because nothing here
    # traps it: a process bash has just forked has its parent's traps for an
    # instant, and a TERM that came then was lost, or ran the caller's own
    # `exit` (check 161). An untrapped USR1 ends it at any moment.
    # The check is signalled before its children, in one kill, so its TERM is
    # already pending when its foreground child dies: a check that traps TERM
    # (lib.sh does) exits from the trap, and one that does not has already
    # died, rather than running its next line first (audit 2026-12-22, F-047;
    # check 146). The children are listed first: once the check has died they
    # belong to init and -P no longer finds them.
    (
        # $! is the command until the first sleep starts, then that sleep.
        trap '[[ "$!" == "$pid" ]] || kill "$!" 2>/dev/null; exit 0' USR1
        sleep "$secs" & wait "$!"
        kids="$(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ')"
        # shellcheck disable=SC2086  # one pid per word
        kill -TERM "$pid" $kids 2>/dev/null
        sleep "$grace" & wait "$!"
        # Only the children it still has: after the grace, a pid from the
        # first list may belong to another process.
        kids="$(pgrep -P "$pid" 2>/dev/null | tr '\n' ' ')"
        # shellcheck disable=SC2086  # one pid per word
        kill -KILL $kids "$pid" 2>/dev/null
    ) &
    dog=$!
    wait "$pid"; rc=$?
    kill -USR1 "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
    if (( rc > 128 && SECONDS - start >= secs )); then
        return 124
    fi
    return "$rc"
}

# When a process started, the same text for as long as it lives; empty when it
# is gone (or ps is not allowed here).
process_start() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed 's/[[:space:]]*$//'; }

# sweep_dead_checks DIR: remove what the checks of a killed run left. Each check
# keeps a record DIR/<pid> while it runs (lib.sh, live_note): when it started, its
# test projects and its scratch trees. A record whose process is gone, or is
# another process by now, belongs to a check that never cleaned up: the machine
# restarted, or its terminal's app killed it. Only test names are touched.
sweep_dead_checks() {
    local dir="$1" f pid started kind name swept=0 left
    [[ -d "$dir" ]] || return 0
    # Where ps answers nothing every check would look dead: leave them all.
    [[ -n "$(process_start "$$")" ]] || return 0
    # And where the runtime does not answer, nothing can be removed.
    mdb_ctr ps -q >/dev/null 2>&1 || return 0
    for f in "$dir"/*; do
        pid="${f##*/}"
        [[ -f "$f" && "$pid" =~ ^[0-9]+$ ]] || continue
        started="$(sed -n 's/^start //p' "$f")"
        [[ -n "$started" && "$(process_start "$pid")" != "$started" ]] || continue
        left=0
        while read -r kind name; do
            case "$kind" in
                project)
                    [[ "$name" =~ ^(mdbverify|mdbscratch)[A-Za-z0-9]+$ ]] || continue
                    _sweep_named "label=com.docker.compose.project=$name" "" || left=1 ;;
                dir)
                    # shellcheck disable=SC2115  # the pattern below pins the path
                    [[ "$name" =~ /mdb-scratch(-home)?\.[A-Za-z0-9]+$ && -d "$name" ]] && rm -rf "$name" ;;
            esac
        done < "$f"
        # A check's own containers, volumes and networks end in its pid.
        _sweep_named "name=mdb-verify-" "^mdb-verify-.*-$pid\$" || left=1
        if (( left )); then
            printf 'could not remove everything check %s of a killed run left; the next run tries again\n' "$pid"
            continue
        fi
        rm -f "$f"
        swept=$(( swept + 1 ))
    done
    (( swept == 0 )) || printf 'removed what %d check(s) of a killed run left behind\n' "$swept"
}

# The ids of FILTER's containers whose name matches REGEX, or all of them when
# REGEX is empty. By id, because a removal cut short can leave a container
# listed with no name, still attached to its network (check 156).
_sweep_containers() {
    mdb_ctr ps -a --filter "$1" --format '{{.ID}} {{.Names}}' 2>/dev/null \
        | while read -r id name; do
            if [[ -z "$2" || "$name" =~ $2 ]]; then printf '%s\n' "$id"; fi
        done
}

# _sweep_named FILTER REGEX: containers first, then volumes and networks.
# Fails when any of them is still there.
_sweep_named() {
    local filter="$1" re="${2:-.}" n e
    for n in $(_sweep_containers "$filter" "$2"); do mdb_ctr rm -f -v "$n" >/dev/null 2>&1 || true; done
    for n in $(mdb_ctr volume ls --filter "$filter" --format '{{.Name}}' 2>/dev/null | grep -E "$re"); do mdb_ctr volume rm -f "$n" >/dev/null 2>&1 || true; done
    for n in $(mdb_ctr network ls --filter "$filter" --format '{{.Name}}' 2>/dev/null | grep -E "$re"); do
        for e in $(mdb_ctr network inspect "$n" --format '{{range .Containers}}{{.Name}} {{end}}' 2>/dev/null); do
            mdb_ctr network disconnect -f "$n" "$e" >/dev/null 2>&1 || true
        done
        mdb_ctr network rm "$n" >/dev/null 2>&1 || true
    done
    for n in $(_sweep_containers "$filter" "$2"); do
        # Listed with nothing behind it: only an engine restart clears that.
        mdb_ctr container inspect "$n" >/dev/null 2>&1 && return 1
    done
    ! { mdb_ctr volume ls --filter "$filter" --format '{{.Name}}'
        mdb_ctr network ls --filter "$filter" --format '{{.Name}}'; } 2>/dev/null | grep -qE "$re"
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
