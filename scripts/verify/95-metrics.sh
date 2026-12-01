#!/usr/bin/env bash
# verify: MySQL, MariaDB, MongoDB and Cassandra export metrics, the monitoring profile's Prometheus scrapes only the running engines and loads its alert rules, and no credential shows in docker inspect
# tags: metrics monitoring mariadb mongodb cassandra
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Production readiness phase 3 (.claude/design/dbpantry/prod-ready, design.md
# D-115). Only PostgreSQL and MySQL had exporters, and no Prometheus came with
# the stack. Now MariaDB shares the mysqld exporter, MongoDB has Percona's
# (built into the cli image, so its password is read from a file rather than
# set in the container's environment), Cassandra loads the JMX exporter agent,
# and the monitoring profile runs a Prometheus that scrapes the exporters of
# the engines in MDB_PROFILES, with alert rules.
need_image "$(image_name mysql)"
need_image "$(image_name mariadb)"
need_image "$(image_name cassandra)"
need_image "$(image_name cli)"

scratch_stack "mysql,mariadb,mongodb,cassandra,metrics,monitoring"
scratch_up || vfail "make up failed with the metrics and monitoring profiles"
# Cassandra takes minutes to start; each engine is waited for on its own, so a
# timeout names the one that did not come up. MongoDB has no healthcheck (a
# measured gap, check 72's exemptions), so it is asked directly.
ready() {
    case "$1" in
        mongodb) scratch_exec mongodb mongosh --quiet --eval 'db.adminCommand({ping: 1}).ok' 2>/dev/null | grep -qx 1 ;;
        *) scratch_healthy "$1" ;;
    esac
}
for e in mysql mariadb mongodb cassandra; do
    ok=""
    for _ in $(seq 1 140); do
        if ready "$e" >/dev/null 2>&1; then ok=1; break; fi
        sleep 3
    done
    if [[ -z "$ok" ]]; then
        scratch_call mdb_compose logs --tail 15 "$e" 2>&1 | sed 's/^/      /' >&2
        vfail "$e did not become healthy in 420s (its log above)"
    fi
done

# metrics SERVICE PORT -- the exporter's /metrics, fetched inside its container.
metrics() {
    scratch_exec "$1" sh -c "wget -qO- http://127.0.0.1:$2/metrics 2>/dev/null || curl -fsS http://127.0.0.1:$2/metrics"
}
# await_metric SERVICE PORT REGEX WHAT
await_metric() {
    local i
    local out
    for (( i = 0; i < 60; i++ )); do
        # Read whole, then match: piped into grep -q, a large page (Cassandra
        # serves thousands of series) has its writer killed by SIGPIPE at the
        # first match, which pipefail reports as a failure.
        out="$(metrics "$1" "$2" 2>/dev/null || true)"
        grep -qE "$3" <<< "$out" && return 0
        sleep 3
    done
    # The exporter's own account of why, which the metric alone does not give.
    printf '      ----- %s log -----\n' "$1" >&2
    scratch_call mdb_compose logs --tail 15 "$1" 2>&1 | sed 's/^/      /' >&2
    metrics "$1" "$2" 2>/dev/null | grep -E '^(mysql_up|mongodb_up|up)' | head -3 | sed 's/^/      /' >&2
    vfail "$1 never reported $4 (/$3/ on :$2)"
}

# 1. Each engine's exporter sees its engine. The MySQL exporter was given
# MYSQLD_EXPORTER_PASSWORD_FILE, which mysqld_exporter does not read, so it
# connected with no password and reported mysql_up 0 from the day it was added
# (found by this check, 2026-11-30).
await_metric mysqld-exporter 9104 '^mysql_up 1' "MySQL up"
await_metric mariadb-exporter 9104 '^mysql_up 1' "MariaDB up"
await_metric mongodb-exporter 9216 '^mongodb_up(\{[^}]*\})? 1' "MongoDB up"
await_metric cassandra 9404 '^org_apache_cassandra_metrics' "Cassandra metrics"
vinfo "MySQL, MariaDB, MongoDB and Cassandra metrics are served"

# 2. No exporter carries a password in its container definition.
for s in mysqld-exporter mariadb-exporter mongodb-exporter; do
    id="$(scratch_call mdb_compose ps -q "$s" | head -1)"
    def="$(mdb_ctr inspect "$id" 2>/dev/null)"
    for f in mysql_root_password.txt mariadb_root_password.txt mongodb_root_password.txt; do
        pw="$(tr -d '\n' < "$SCRATCH_HOME/secrets/$f")"
        [[ -n "$pw" ]] || continue
        grep -qF "$pw" <<< "$def" && vfail "$s shows the password from $f in docker inspect"
    done
done
vinfo "no exporter shows a password in docker inspect"

# 3. Prometheus scrapes the exporters of the running engines, all up, and
# nothing for an engine that is not in MDB_PROFILES.
targets() { scratch_exec prometheus wget -qO- http://127.0.0.1:9090/api/v1/targets 2>/dev/null; }
ok=""
for _ in $(seq 1 60); do
    t="$(targets)"
    if [[ "$t" == *'"job":"mysql"'* && "$t" == *'"job":"mariadb"'* && "$t" == *'"job":"mongodb"'* && "$t" == *'"job":"cassandra"'* ]] \
       && ! grep -q '"health":"down"\|"health":"unknown"' <<< "$t"; then
        ok=1; break
    fi
    sleep 3
done
[[ -n "$ok" ]] || vfail "Prometheus targets are not all up for mysql, mariadb, mongodb and cassandra: $(targets | head -c 600)"
grep -q '"job":"pg"' <<< "$t" && vfail "Prometheus scrapes an engine that is not in MDB_PROFILES"
vinfo "Prometheus scrapes mysql, mariadb, mongodb and cassandra, all up, and not pg"

# 4. Its alert rules are loaded.
rules="$(scratch_exec prometheus wget -qO- http://127.0.0.1:9090/api/v1/rules 2>/dev/null)"
for a in DbpantryExporterDown DbpantryEngineDown DbpantryConnectionsHigh; do
    [[ "$rules" == *"\"name\":\"$a\""* ]] || vfail "Prometheus has no $a alert rule"
done
vinfo "Prometheus loaded the dbpantry alert rules"

# 5. Prometheus publishes no host port: it is on the stack's network (and
# behind Caddy with the ui profile), like the exporters.
# The container's own bindings: `compose port` prints ":0" for an exposed but
# unpublished port, so its output is not a test.
id="$(scratch_call mdb_compose ps -q prometheus | head -1)"
[[ -n "$id" ]] || vfail "no prometheus container"
bindings="$(mdb_ctr inspect -f '{{json .NetworkSettings.Ports}}' "$id" 2>/dev/null)"
grep -q 'HostPort' <<< "$bindings" && vfail "Prometheus publishes a host port: $bindings"
vinfo "Prometheus publishes nothing to the host"
