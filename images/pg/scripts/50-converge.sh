#!/usr/bin/env bash
#
# Stage 5: cluster-level convergence, applied on EVERY start.
#
# Stage 4 emits into /docker-entrypoint-initdb.d, which the upstream entrypoint
# runs exactly once, on first init. That is right for project provisioning --
# re-running CREATE DATABASE against a live cluster would be wrong -- but it is
# wrong for cluster-level objects that a later change may need to introduce.
#
# The concrete case is the pooler. Enabling the `pooler` profile on a checkout
# whose volume was created months earlier must work; requiring `make destroy`
# to gain a connection pooler would be an absurd trade. So the objects the
# pooler needs are converged here, idempotently, after the server is accepting
# connections.
#
# This runs as a oneshot AFTER mdb-postgres, so it must wait for readiness
# itself rather than assuming it.

MDB_STAGE=mdb-converge
export MDB_STAGE
# The absolute path is correct inside the image; this tells shellcheck where
# to find the same file in the repository.
# shellcheck source=mdb-lib.sh
source /usr/local/lib/mdb/mdb-lib.sh

# Clear a marker a previous start left behind (design.md D-109). /run lives in
# the container's filesystem, so it survives `docker restart`; without this, one
# failed convergence kept the healthcheck refusing for good, even after a later
# start converged. This start writes it again only if it fails too.
rm -f /run/mdb/converge-failed
# Healthy only once this has finished (check 134): written on the two ways it
# finishes well, below.
rm -f /run/mdb/converged

secret=/run/secrets/pgbouncer_password.txt

# This stage converges more than one thing, so nothing here may exit early on
# behalf of the others. An absent pgbouncer secret used to `exit 0` for the
# whole script, which silently skipped PITR setup entirely -- the stanza was
# never created and archiving never started, on a container that reported
# converging successfully.
converge_pgbouncer=0
[[ -r "$secret" ]] && converge_pgbouncer=1

# Skip the readiness wait only when EVERY concern this script owns is absent.
# The first version of this gate skipped on "no /run/secrets", which read as
# "not a composed engine" -- and broke check 37, whose bare container mounts no
# secrets and legitimately expects PITR convergence from MDB_PG_PITR=true
# alone. The concerns decide, not the mounts: with no pooler secret and PITR
# off, there is nothing to wait FOR, and waiting anyway stalls the CMD in a
# client container (`docker run <image> psql ...`, check 12) by up to 300s
# against a server that is never going to exist.
if (( ! converge_pgbouncer )) && ! is_true "${MDB_PG_PITR:-false}"; then
    stage "no pooler secret and PITR off; nothing to converge"
    mkdir -p /run/mdb && : > /run/mdb/converged
    exit 0
fi

# Bounded wait. An unbounded one turns "PostgreSQL failed to start" into a
# container that hangs with no explanation, which is strictly worse.
# 300 seconds, not 60 -- a fresh volume's full initialisation can exceed the
# short budget on a loaded machine -- and timing out is a FAILURE, not a
# skip-with-success. The mysql-family twin of this script exited 0 here and
# left the pooler looping on Access denied against an engine whose log said
# the convergence service started successfully.
#
# The same deadline bounds every later step too (check 134). The healthcheck's
# start period is this budget and its retries add 50s, which covers the s6
# stages that run before this one; a step that could run past the deadline
# turned a container still at work into "unhealthy", and `up` failed on it.
deadline=$(( SECONDS + 300 ))
budget=300

# Seconds left of the deadline, never below 0.
left() { local l=$(( deadline - SECONDS )); (( l > 0 )) || l=0; printf '%s\n' "$l"; }

# Every pgBackRest step runs through here, so none outlasts the deadline: each
# waits up to archive-timeout (300s, 20-conf.sh) per WAL segment, and three
# first-backup attempts plus a check could otherwise take far longer than the
# healthcheck waits. Exit 124, as timeout(1) gives, when it was stopped or had
# no time left to start.
pgbackrest_bounded() {
    local l
    l="$(left)"
    if (( l < 15 )); then
        printf 'ERROR: the %ss convergence deadline was reached before pgBackRest could run\n' "$budget"
        return 124
    fi
    timeout "$l" gosu postgres pgbackrest "$@"
}

# Wait for the real server: the postmaster s6 supervises as mdb-postgres, once
# it says it is ready. s6-supervise forks and execs the service's run script,
# and every step from there is an exec (execline, run-postgres.sh, the official
# entrypoint, gosu, and its final `exec postgres`), so the real postmaster's
# parent is s6-supervise. The temporary server the entrypoint first runs for
# initdb.d (docker_temp_server_start) is started in the background by pg_ctl,
# so its parent is never s6-supervise. postmaster.pid's first line is the
# postmaster's PID and its eighth its status, "ready" once it accepts
# connections (src/include/utils/pidfile.h, PostgreSQL 10 on).
#
# Two probes came before this one, each fooled once (check 138). Asking over
# the socket took the init server for the real one: the pooler's psql met "the
# database system is shutting down" and no marker was written. Asking over TCP
# on 127.0.0.1 never saw a real server whose mounted 90-local.conf sets
# listen_addresses = '' or leaves 127.0.0.1 out (20-conf.sh supports that), so
# such a server failed convergence after 300s. This asks no setting at all.
#
# A server that was killed leaves its file behind, saying ready, and the PID in
# it is this boot's run script, on its way to being the postmaster: so the file
# must be newer than the start of this boot (10-perms.sh; design.md D-155).
proc=/proc
real_server_ready() {
    local pidfile="$PGDATA_DIR/postmaster.pid" pid status ppid
    [[ -r "$pidfile" && "$pidfile" -nt /run/mdb/boot ]] || return 1
    pid="$(sed -n 1p "$pidfile")"
    status="$(sed -n 8p "$pidfile")"
    [[ "$pid" =~ ^[1-9][0-9]*$ && "${status%%[[:space:]]*}" == ready ]] || return 1
    ppid="$(awk '$1 == "PPid:" { print $2 }' "$proc/$pid/status" 2>/dev/null)"
    [[ "$ppid" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ "$(cat "$proc/$ppid/comm" 2>/dev/null)" == s6-supervise ]]
}
until real_server_ready; do
    if (( SECONDS >= deadline )); then
        stage "PostgreSQL not ready after ${budget}s; convergence FAILED"
        # Marker + exit 0, not exit 1 -- see the mysql-family twin. This image
        # runs `docker run <image> psql ...` as a pure client (check 12 does),
        # where no server exists for this probe to find; a failing oneshot
        # halts s6 before that psql ever executes. The healthcheck refuses on
        # the marker instead, which only a real server container has.
        mkdir -p /run/mdb && : > /run/mdb/converge-failed
        exit 0
    fi
    sleep 1
done

if (( converge_pgbouncer )); then
# The pooler's role and its narrow auth function. Moved verbatim to
# converge-pooler.sh so the Patroni image -- which has no converge stage --
# runs exactly the same SQL on whichever node leads (design.md D-72).
/usr/local/lib/mdb/converge-pooler.sh "$secret" -- \
    gosu postgres psql -h /var/run/postgresql

stage "converged pooler auth objects"
else
    stage "no pgbouncer secret mounted; skipping the pooler objects"
fi

# -----------------------------------------------------------------------------
# PITR: create the stanza and take the first backup
# -----------------------------------------------------------------------------
# stanza-create needs a RUNNING server, which is exactly why this is here and
# the archive settings are in stage 2: archive_mode cannot be reloaded, and a
# stanza cannot be created before there is something to query.
#
# Both are idempotent, so a restart re-checks rather than re-does.
if is_true "${MDB_PG_PITR:-false}"; then
    stanza="${MDB_PGBACKREST_STANZA:-mdb}"

    if stanza_out="$(pgbackrest_bounded --stanza="$stanza" stanza-create 2>&1)" \
        && ! grep -qi 'error' <<< "$stanza_out"; then
        stage "pgBackRest stanza '$stanza' ready"
    else
        stage "WARNING: stanza-create failed; PITR is NOT active: $(grep -iE 'error' <<< "$stanza_out" | tail -1 || true)"
    fi

    # A stanza with no full backup can archive WAL and restore nothing: recovery
    # replays forward FROM a base backup, so without one the segments are
    # inert. Taking it here means PITR is usable from first boot rather than
    # from whenever someone remembers to run a backup.
    if ! pgbackrest_bounded --stanza="$stanza" info 2>/dev/null | grep -q 'full backup'; then
        stage "taking the initial full backup (PITR needs a base to replay from)"
        # Up to three attempts, 30s apart: a first boot shares the machine with
        # everything else starting, and one slow WAL segment should not leave
        # PITR unusable until someone runs a backup by hand (check 135). All of
        # them fit in the deadline: a retry is tried only while 90s are left.
        # The last ERROR line pgBackRest printed goes into the log, because "it
        # failed" alone cannot be acted on.
        backup_ok=0 backup_err=""
        for attempt in 1 2 3; do
            rc=0
            backup_out="$(pgbackrest_bounded --stanza="$stanza" --type=full backup 2>&1)" || rc=$?
            if (( rc == 0 )); then
                backup_ok=1
                break
            fi
            # `|| true`: under mdb-lib's set -euo pipefail, an output with no
            # ERROR line failed this assignment and ended convergence with no
            # marker at all, so pg was never healthy (check 138).
            backup_err="$(grep -E 'ERROR' <<< "$backup_out" | tail -1 || true)"
            (( rc == 124 )) && backup_err="stopped at the ${budget}s convergence deadline${backup_err:+ ($backup_err)}"
            stage "initial full backup attempt $attempt failed: ${backup_err:-$(tail -1 <<< "$backup_out")}"
            (( attempt < 3 )) || break
            if (( $(left) > 90 )); then sleep 30; else stage "too little of the ${budget}s deadline left to try again"; break; fi
        done
        (( backup_ok )) \
            || stage "WARNING: the initial full backup failed after $attempt attempt(s); PITR is NOT usable yet: ${backup_err:-see the attempts above}"
    fi

    if pgbackrest_bounded --stanza="$stanza" check >/dev/null 2>&1; then
        stage "pgBackRest check passed: archiving and the repository both work"
    else
        stage "WARNING: pgBackRest check failed; archiving may not be working"
    fi
fi

# Done: the pooler objects and PITR's stanza and first backup are in place.
mkdir -p /run/mdb && : > /run/mdb/converged
