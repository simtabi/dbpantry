#!/usr/bin/env bash
# verify: killing the Patroni leader elects a new one, the write port follows, and the HA pooler follows it too
# tags: ha
# phase: 7
# alone: times leader election against MDB_HA_FAILOVER_BUDGET, which load from other stacks would stretch

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# SPEC section 21.5. This is the only check that proves the HA stack does the
# one thing it exists to do. Note section 21.2's warning: single-host compose
# HA is a REHEARSAL topology -- it demonstrates election, it is not production
# HA, and the docs must not pretend otherwise.

need_file "$MDB_ROOT/docker-compose.yml"

# A psql that does not depend on which other services happen to be running.
#
# This used to run `docker compose exec -T pgbouncer psql ...`, from a time when
# a hand-written service by that name was assumed. The pooler is generated from
# the descriptors now and is called pg-pooler, and the pgBouncer image has no
# psql in it anyway. Using the engine image with --entrypoint psql bypasses its
# s6 entrypoint, which would otherwise wrap every result in supervision logging.
# The port is HAProxy's port INSIDE the network (5432 writes, 5433 reads), which
# compose.ha.yml fixes; MDB_HAPROXY_WRITE_PORT and _READ_PORT move only the host
# side of the mapping. This used to pass the host port, so moving it off a port
# the host already held (a local PostgreSQL on 5432) sent the probe to a port
# HAProxy does not listen on.
psql_via_haproxy() {
    local port="$1" sql="$2" net pw
    # The exact compose network, not a substring search. Matching anything
    # containing "mdb" picked up a leftover throwaway network from another
    # check (mdb-verify-pool-net-NNNN), where no service resolves -- so every
    # probe failed with "could not translate host name", and the check reported
    # that the write port was not routing when it had never been reached.
    net="${SCRATCH_PROJECT}_net"
    # The superuser password, not an anonymous connection. pg_hba is
    # scram-sha-256 for every host rule -- check 30 fails the build if it ever
    # is not -- so a passwordless attempt is refused, and the check then reads
    # as "the write port does not route to a primary" when the routing was
    # fine all along.
    pw="$(tr -d '\n' < "$SCRATCH_HOME/secrets/pg_superuser_password.txt" 2>/dev/null)"
    # The value reaches the container from the environment (-e NAME), never
    # the command line, where the process list would show the operator's
    # superuser password (check 87).
    PGPASSWORD="$pw" mdb_ctr run --rm --network "$net" \
        -e PGPASSWORD \
        --entrypoint psql "$(image_name pg)" \
        "connect_timeout=5 host=haproxy port=${port} user=postgres dbname=postgres sslmode=require" \
        -tAc "$sql" 2>/dev/null | tr -d ' \r' || true
}

# Through the HA pooler (design.md D-72): pgBouncer in front of HAProxy's write
# port, reached by its service name, as an application role -- never the
# superuser, whose verifier pgbouncer.get_auth() refuses by design.
psql_via_pooler() {
    local sql="$1" net
    net="${SCRATCH_PROJECT}_net"
    mdb_ctr run --rm --network "$net" \
        -e PGPASSWORD="${TW_APP}" \
        --entrypoint psql "$(image_name pg)" \
        "connect_timeout=5 host=pgbouncer port=6432 user=poolha dbname=postgres sslmode=prefer" \
        -tAc "$sql" 2>/dev/null | tr -d ' \r' || true
}

budget="$(env_get MDB_HA_FAILOVER_BUDGET 30)"
cd "$MDB_ROOT" || exit 1

# PROFILES=ha, not pg,ha.
#
# HA REPLACES the standalone engine rather than joining it: HAProxy owns the
# PostgreSQL port and routes it to whichever Patroni node is leader. Asking for
# both binds 5432 twice, which check-env now refuses outright.
#
# A scratch stack of its own (design.md D-129), not the operator's project.
# This check used to stop the operator's stack and boot the HA profile with
# the checkout's .env, so HAProxy published the host's 5432, 5433 and 7000:
# on a machine whose own PostgreSQL holds 5432 (Postgres.app, Homebrew) or
# whose AirPlay Receiver holds 7000 (macOS) it could not run at all. The
# scratch stack moves every host port to a free high one, has its own subnet,
# secrets and volumes, and starts empty -- so Patroni's settings in etcd and
# the nodes' data directories are this run's own (a leftover etcd volume once
# pinned timings from an earlier run, and nodes from an older timeline sat at
# "waiting for WAL"), and the operator's stack is never stopped.
scratch_stack "ha,pooler"
# compose says only "container mdb-patroniN is unhealthy", which is the one
# fact that does not narrow anything down -- and N moves between runs, which
# reads as a flaky node. Patroni says exactly why in its own log, so print it:
# locally the same symptom was "password authentication failed for user
# postgres", a replica that had cloned a data directory predating the current
# secrets, and nothing in compose's output hinted at credentials.
# `pooler` too: the HA pooler is part of what has to survive a failover.
if ! scratch_up PROFILES=ha,pooler; then
    for n in 1 2 3; do
        c="${SCRATCH_PROJECT}-patroni${n}"
        printf '      ----- %s -----\n' "$c" >&2
        # The API tracebacks are noise: connection resets from the healthcheck
        # probing a node that is not answering yet. Only stack frames are
        # filtered, so the initdb or post-bootstrap error that says WHY
        # bootstrap failed stays in the 40 lines.
        mdb_ctr logs "$c" 2>&1 \
            | grep -viE '^ +File "|^\s+\^+\s*$|ConnectionResetError' \
            | tail -40 | sed 's/^/      /' >&2 || true
    done
    # The HA pooler too: compose names it unhealthy and nothing else.
    printf '      ----- pgbouncer -----\n' >&2
    scratch_call mdb_compose logs --tail 30 pgbouncer 2>&1 | sed 's/^/      /' >&2 || true
    vfail "make up PROFILES=ha,pooler failed (each node's own log is above)"
fi

# Parsed through `scripts/ha`'s machine-readable verbs, not by grepping the
# human table. The table is for people and changes shape: `ha status` also
# prints the election history, whose header contains the words "New Leader", so
# counting lines matching "leader" never yields 1 however healthy the cluster
# is. This check was written before the implementation existed and assumed an
# output that never appeared.
# shellcheck disable=SC2016  # evaluated by the subshell, not here
wait_for 240 "the Patroni cluster to converge on one leader" bash -c \
    '[[ -n $(cd "$SCRATCH_DIR" && env -u COMPOSE_PROJECT_NAME MDB_RT_ROOT="$SCRATCH_DIR" scripts/ha leader 2>/dev/null) ]]'

leader="$(scratch_run scripts/ha leader 2>/dev/null || true)"
[[ -n "$leader" ]] || vfail "could not identify the cluster leader"

# Streaming, not merely present: a replica that exists but is not replicating
# is the exact failure this topology is supposed to make visible.
# Every poll below ends in `|| true`. lib.sh runs this under `set -e` and
# pipefail, so a probe that fails once -- patronictl while the cluster has no
# leader, curl while a node restarts -- ended the whole check on that line,
# with no vfail message and no retry. On 2026-11-01 that is how check 27
# failed in CI: "killed leader patroni1", then nothing. A failed probe is an
# unanswered poll, and the loop's own budget decides when that is a failure.
streaming=0
for (( i = 0; i < 180; i++ )); do
    # State is "streaming", not "running". A replica reports "running" while it
    # is still catching up or has fallen back to archive recovery; "streaming"
    # is the one that means it is connected to the primary and following it.
    # Accepting "running" would pass on exactly the degraded cluster this is
    # meant to catch.
    streaming="$(scratch_run scripts/ha roles 2>/dev/null \
        | awk -F'\t' '$2 == "Replica" && $3 == "streaming"' | wc -l | tr -d ' ' || true)"
    streaming="${streaming:-0}"
    (( streaming >= 2 )) && break
    sleep 1
done

replicas="$streaming"
(( replicas >= 2 )) || vfail "expected 2 streaming replicas, found $replicas"
vinfo "cluster converged: leader=$leader, replicas=$replicas"

# etcd must have a real quorum. Section 21.2 is explicit that a two-node etcd
# is worse than one node, so a 2-member cluster is a failure, not a warning.
members="$(scratch_exec etcd1 etcdctl member list 2>/dev/null | grep -c . || echo 0)"
(( members >= 3 )) || vfail "etcd has $members member(s); section 21.2 requires a quorum of 3 minimum"
vinfo "etcd quorum: $members members"

# Caught up, not merely "streaming".
#
# Patroni refuses to promote a replica lagging more than
# maximum_lag_on_failover, and rightly so -- promoting a node that is 80MB
# behind silently discards those writes. A replica reports state "running"
# from the moment it starts streaming, long before it has caught up, so
# killing the leader at that point produces a cluster where NO node is
# eligible and no election ever happens. That is Patroni behaving correctly
# and the test being unfair, which is the harder failure to read: the logs
# say "i am not the healthiest node" on every node at once.
max_lag=1048576
caught_up=0
for (( i = 0; i < 180; i++ )); do
    worst="$(scratch_exec patroni1 sh -c 'curl -s http://127.0.0.1:8008/cluster' 2>/dev/null \
        | tr ',' '\n' | grep -oE '"lag": *[0-9]+' | grep -oE '[0-9]+' \
        | sort -n | tail -1 || true)"
    worst="${worst:-999999999}"
    if (( worst < max_lag )); then caught_up=1; break; fi
    sleep 1
done
(( caught_up )) || vfail "replicas never caught up to within ${max_lag} bytes; no node would be eligible for election"
vinfo "replicas caught up (worst lag ${worst} bytes, limit ${max_lag})"

# The HA pooler authenticates an application role before the failover. The
# role is created through the write port; the pooler resolves it with
# auth_query, which works only once the leader's callback has converged
# pgbouncer.get_auth() -- the objects the Patroni image used to have no way to
# create at all.
psql_via_haproxy 5432 \
    "DO \$\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='poolha') THEN CREATE ROLE poolha LOGIN PASSWORD '${TW_APP}'; END IF; END \$\$" >/dev/null
pooled=""
for (( i = 0; i < 90; i++ )); do
    pooled="$(psql_via_pooler "SELECT 'pooled-' || NOT pg_is_in_recovery()")"
    [[ "$pooled" == "pooled-true" ]] && break
    sleep 2
done
[[ "$pooled" == "pooled-true" ]] \
    || vfail "the HA pooler did not reach the primary as an application role (got '${pooled}')"
vinfo "HA pooler authenticates through auth_query and reaches the primary"

# Write through the HAProxy write port, then kill the leader.
scratch_exec haproxy sh -c 'true' >/dev/null 2>&1 || vfail "haproxy is not running"

scratch_call mdb_compose kill "$leader" >/dev/null 2>&1 || vfail "could not kill the leader"
vinfo "killed leader $leader"

start=$(date +%s)
elected=""
for (( i = 0; i < budget; i++ )); do
    elected="$(scratch_run scripts/ha leader 2>/dev/null || true)"
    [[ -n "$elected" && "$elected" != "$leader" ]] && break
    sleep 1
done
elapsed=$(( $(date +%s) - start ))

[[ -n "$elected" && "$elected" != "$leader" ]] \
    || vfail "no new leader was elected within ${budget}s"
vinfo "new leader $elected elected in ${elapsed}s (budget ${budget}s)"

# The write port must actually follow the new leader, not just report it.
#
# `docker compose exec haproxy true` used to stand in for this. It only proved
# the container was alive, which it always is -- HAProxy stays up whether or not
# any backend is usable, so that probe could not fail for the reason it existed
# to catch. HAProxy needs a few health-check intervals to notice the new
# primary, so the real query is retried instead.
# An explicit loop rather than wait_for: wait_for runs its command in a
# subshell, which cannot see psql_via_haproxy defined above.
writable=""
for (( i = 0; i < budget; i++ )); do
    writable="$(psql_via_haproxy 5432 \
        "SELECT NOT pg_is_in_recovery()")"
    [[ "$writable" == "t" ]] && break
    sleep 2
done
[[ "$writable" == "t" ]] || vfail "the write port does not route to a writable primary after failover"
vinfo "write port follows the new leader"

# The read port must serve replicas only.
# Retried until it is CORRECT, not until it merely answers.
#
# Breaking on any non-empty reply accepted "f" -- the read port still routing
# to the node that had just been promoted, because HAProxy had not yet re-run
# its /replica check (inter 3s, rise 2). That is a transient state on the way
# to the right one, and treating it as the final answer failed a working
# cluster.
in_recovery=""
for (( i = 0; i < budget; i++ )); do
    in_recovery="$(psql_via_haproxy 5433 \
        "SELECT pg_is_in_recovery()")"
    [[ "$in_recovery" == "t" ]] && break
    sleep 2
done
[[ "$in_recovery" == "t" ]] || vfail "the read port served a primary; it must serve replicas only"
vinfo "read port serves replicas only"

# The pooler follows the new leader as well: same role, same service name, and
# the new primary had its own callback converge the auth objects (idempotent;
# they were already there by replication).
pooled=""
for (( i = 0; i < budget; i++ )); do
    pooled="$(psql_via_pooler "SELECT 'pooled-' || NOT pg_is_in_recovery()")"
    [[ "$pooled" == "pooled-true" ]] && break
    sleep 2
done
[[ "$pooled" == "pooled-true" ]] \
    || vfail "the HA pooler does not reach a writable primary after failover (got '${pooled}')"
vinfo "HA pooler follows the new leader"
