#!/usr/bin/env bash
#
# The health signal, for the image's HEALTHCHECK and the chart's probe: the
# REAL server answers on the socket.
#
# On a fresh volume the official entrypoint first runs a temporary server for
# initdb.d, on this same socket, and then shuts it down. A ping alone passed
# against it, so `up` returned while it was running and the next command found
# no server (check 149). The real server is the one s6 supervises: s6-supervise
# forks and execs the service's run script, and every step from there is an
# exec (execline, run-engine.sh, the official entrypoint, gosu, and its final
# exec of the server), so its parent is s6-supervise. The temporary server is
# started by the entrypoint, so its parent never is. This asks no server
# setting and needs no password, so it holds for a server configured with
# networking off and for one with no secrets mounted.

MDB_STAGE=healthy
export MDB_STAGE
# shellcheck source=mdb-lib.sh
source /usr/local/lib/mdb/mdb-lib.sh

real_server_running() {
    local dir ppid
    for dir in /proc/[0-9]*; do
        # A process may end while it is being read; it is then not the server.
        [[ "$(cat "$dir/comm" 2>/dev/null)" == "$MDB_DAEMON" ]] || continue
        ppid="$(awk '$1 == "PPid:" { print $2 }' "$dir/status" 2>/dev/null)" || continue
        [[ "$ppid" =~ ^[1-9][0-9]*$ ]] || continue
        [[ "$(cat "/proc/$ppid/comm" 2>/dev/null)" == s6-supervise ]] && return 0
    done
    return 1
}

real_server_running || die "the supervised $MDB_DAEMON is not running yet"
exec "$MDB_ADMIN" ping -h localhost --protocol=socket
