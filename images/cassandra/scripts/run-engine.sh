#!/usr/bin/env bash
#
# The supervised engine. As with every other engine here, the upstream
# entrypoint owns first-run initialisation and we invoke it rather than
# reimplementing it (SPEC section 6.1).

MDB_STAGE=mdb-engine
export MDB_STAGE
# shellcheck source=mdb-lib.sh
source /usr/local/lib/mdb/mdb-lib.sh

# Metrics for the monitoring profile (design.md D-115): the JMX exporter agent
# on :9404, inside the stack's network only. cassandra-env.sh appends
# JVM_EXTRA_OPTS to the JVM's options. MDB_CASSANDRA_METRICS=false turns it off.
if [[ "${MDB_CASSANDRA_METRICS:-true}" == true ]]; then
    JVM_EXTRA_OPTS="${JVM_EXTRA_OPTS:-} -javaagent:/opt/mdb/jmx_prometheus_javaagent.jar=9404:/etc/mdb/jmx-exporter.yaml"
    export JVM_EXTRA_OPTS
    stage "metrics on :9404 (JMX exporter)"
fi

stage "starting Cassandra via the official entrypoint"
exec /usr/local/bin/docker-entrypoint.sh cassandra -f
