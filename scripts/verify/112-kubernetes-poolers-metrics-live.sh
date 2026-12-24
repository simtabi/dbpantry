#!/usr/bin/env bash
# verify: on a real cluster an application role connects through pg-pooler and mysql-pooler, pooler sync makes ProxySQL see a new user, and Prometheus reports every exporter up (needs a local cluster)
# tags: kubernetes pooler metrics pg mysql
# phase: 4
# alone: deploys to the cluster named by MDB_VERIFY_K8S_CONTEXT and port-forwards on an unprobed port

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Check 111 renders the poolers, exporters and Prometheus (design.md D-130);
# this runs them, in a namespace of its own that it deletes afterwards.

ctx="${MDB_VERIFY_K8S_CONTEXT:-}"
[[ -n "$ctx" ]] || vskip "needs a local Kubernetes cluster: set MDB_VERIFY_K8S_CONTEXT (kind-<name>, orbstack, docker-desktop, rancher-desktop or minikube)"
case "$ctx" in
    kind-*|orbstack|docker-desktop|rancher-desktop|minikube) ;;
    *) vfail "MDB_VERIFY_K8S_CONTEXT must name a local cluster (this check deploys and deletes a namespace): $ctx" ;;
esac
for t in kubectl helm curl; do
    command -v "$t" >/dev/null 2>&1 || vfail "$t is required"
done
kubectl --context "$ctx" get --raw /version >/dev/null 2>&1 || vfail "the cluster of context $ctx does not answer"
need_runtime
need_dbpantry
need_image "$(image_name pg)"
need_image "$(image_name mysql)"
need_image "$(mdb_image_prefix)/dbpantry-pgbouncer:dev"

scratch_stack "pg,mysql,pooler,metrics,monitoring"
require_test_name "$SCRATCH_PROJECT" namespace
add_cleanup "kubectl --context '$ctx' delete namespace '$SCRATCH_PROJECT' --ignore-not-found --wait=false >/dev/null 2>&1 || true"
printf '\n# check 112: the Kubernetes backend\nMDB_BACKEND=kubernetes\nMDB_K8S_CONTEXT=%s\nMDB_PROMETHEUS_SCRAPE_INTERVAL=5s\n' "$ctx" >> "$SCRATCH_HOME/.env"
k() { kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" "$@"; }
rel="$SCRATCH_PROJECT"

out="$(scratch_run "$DBPANTRY_BIN" up --plain 2>&1)" \
    || vfail "dbpantry up failed on Kubernetes:
$(printf '%s\n' "$out" | tail -25 | sed 's/^/       /')"
wait_for 300 "pg and mysql to report healthy" scratch_healthy pg mysql
for d in pg-pooler mysql-pooler pg-exporter mysqld-exporter prometheus; do
    k rollout status "deployment/$rel-$d" --timeout=300s >/dev/null 2>&1 \
        || vfail "$d did not roll out: $(k logs "deployment/$rel-$d" --tail 15 2>&1 | sed 's/^/       /')"
done
vinfo "the poolers, the exporters and Prometheus roll out beside pg and mysql"

# 1. pgBouncer: an application role, never the superuser (pgbouncer.get_auth
# refuses it by design), through the pg-pooler Service.
scratch_exec pg psql -U postgres -q -c "CREATE ROLE poolk8s LOGIN PASSWORD '${TW_APP}';" >/dev/null 2>&1 \
    || vfail "could not create the application role on pg"
got=""
for _ in $(seq 1 30); do
    got="$(scratch_exec pg env PGPASSWORD="$TW_APP" psql "host=pg-pooler port=6432 user=poolk8s dbname=postgres sslmode=prefer connect_timeout=5" \
        -tAc "SELECT 'pooled-' || current_user" 2>/dev/null | tr -d ' \r' || true)"
    [[ "$got" == pooled-poolk8s ]] && break
    sleep 2
done
[[ "$got" == pooled-poolk8s ]] || vfail "an application role could not connect through pg-pooler (got '$got')"
vinfo "an application role connects through pg-pooler, authenticated by auth_query"

# 2. ProxySQL mirrors users only as it starts: a user made after it started
# is refused until `pooler sync`, which on Kubernetes restarts its Deployment.
# shellcheck disable=SC2016  # expanded by the pod's sh
scratch_exec mysql sh -c 'MYSQL_PWD="$(cat /run/secrets/mysql_root_password.txt)" exec mysql -uroot --protocol=socket -e "$1"' sh \
    "CREATE USER 'poolk8s'@'%' IDENTIFIED BY '${TW_APP}';" >/dev/null 2>&1 || vfail "could not create the user on mysql"
out="$(scratch_run "$DBPANTRY_BIN" pooler sync mysql 2>&1)" || vfail "pooler sync mysql failed on Kubernetes: $out"
[[ "$out" == *restarted* ]] || vfail "pooler sync did not restart mysql-pooler: $out"
got=""
for _ in $(seq 1 30); do
    # shellcheck disable=SC2016  # expanded by the pod's sh
    got="$(scratch_exec mysql sh -c 'MYSQL_PWD="$1" exec mysql -h mysql-pooler -P 6033 -upoolk8s --protocol=TCP -N -B -e "SELECT CONCAT(\"pooled-\", 1)"' sh "$TW_APP" 2>/dev/null | tr -d ' \r' || true)"
    [[ "$got" == pooled-1 ]] && break
    sleep 2
done
[[ "$got" == pooled-1 ]] || vfail "the new user could not connect through mysql-pooler after pooler sync (got '$got')"
vinfo "pooler sync restarts mysql-pooler, which then lets the new user through"

# 3. Prometheus scrapes both exporters, and each reports up.
lport=$(( 43000 + $$ % 1000 ))
kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" port-forward "svc/$rel-prometheus" "$lport:9090" >/dev/null 2>&1 &
pf=$!
add_cleanup "kill $pf 2>/dev/null || true"
ups=""
for _ in $(seq 1 45); do
    ups="$(curl -s -m 5 "http://127.0.0.1:$lport/api/v1/query?query=up" 2>/dev/null \
        | grep -oE '"job":"[a-z]+"[^}]*\},"value":\[[0-9.]+,"[01]"' | sed -E 's/.*"job":"([a-z]+)".*"([01])"$/\1=\2/' | sort | tr '\n' ' ' || true)"
    [[ "$ups" == "mysql=1 pg=1 " ]] && break
    sleep 2
done
kill "$pf" 2>/dev/null || true
[[ "$ups" == "mysql=1 pg=1 " ]] || vfail "Prometheus reports '$ups'; want mysql=1 and pg=1"
vinfo "Prometheus scrapes pg-exporter and mysqld-exporter, and both are up"

scratch_run "$DBPANTRY_BIN" down --plain >/dev/null 2>&1 || true
