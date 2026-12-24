#!/usr/bin/env bash
# verify: on a real cluster Cassandra serves its metrics through the cassandra-metrics Service, and Prometheus scrapes it and reports the cassandra job up (needs a local cluster)
# tags: kubernetes metrics cassandra
# phase: 4
# alone: deploys to the cluster named by MDB_VERIFY_K8S_CONTEXT and port-forwards on an unprobed port

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Check 111 renders the cassandra-metrics Service and its scrape job; this runs
# them (the 2026-12-07 audit, P29/F-029), in a namespace of its own that it
# deletes afterwards. Check 112 does the same for pg and mysql.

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
need_image "$(image_name cassandra)"

scratch_stack "cassandra,metrics,monitoring"
require_test_name "$SCRATCH_PROJECT" namespace
add_cleanup "kubectl --context '$ctx' delete namespace '$SCRATCH_PROJECT' --ignore-not-found --wait=false >/dev/null 2>&1 || true"
printf '\n# check 132: the Kubernetes backend\nMDB_BACKEND=kubernetes\nMDB_K8S_CONTEXT=%s\nMDB_PROMETHEUS_SCRAPE_INTERVAL=5s\n' "$ctx" >> "$SCRATCH_HOME/.env"
k() { kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" "$@"; }
rel="$SCRATCH_PROJECT"

out="$(scratch_run "$DBPANTRY_BIN" up --plain 2>&1)" \
    || vfail "dbpantry up failed on Kubernetes:
$(printf '%s\n' "$out" | tail -25 | sed 's/^/       /')"
# Cassandra takes minutes to start.
wait_for 600 "cassandra to report healthy" scratch_healthy cassandra
k rollout status "deployment/$rel-prometheus" --timeout=300s >/dev/null 2>&1 \
    || vfail "prometheus did not roll out: $(k logs "deployment/$rel-prometheus" --tail 15 2>&1 | sed 's/^/       /')"
k get service cassandra-metrics >/dev/null 2>&1 || k get service "$rel-cassandra-metrics" >/dev/null 2>&1 \
    || vfail "no cassandra-metrics Service in the namespace: $(k get services -o name 2>&1 | tr '\n' ' ')"
vinfo "Cassandra, its metrics Service and Prometheus run on the cluster"

# 1. The JMX agent's page answers through the Service, from inside the pod
# network (Prometheus's own container, which has wget).
svc="$(k get services -o name 2>/dev/null | grep -E 'cassandra-metrics$' | head -1)"
svc="${svc#service/}"
page=""
for _ in $(seq 1 60); do
    page="$(k exec "deployment/$rel-prometheus" -- wget -T 5 -qO- "http://$svc:9404/metrics" 2>/dev/null || true)"
    grep -qE '^org_apache_cassandra_metrics' <<< "$page" && break
    sleep 3
done
grep -qE '^org_apache_cassandra_metrics' <<< "$page" \
    || vfail "the $svc Service did not serve Cassandra's metrics on 9404 (got $(printf '%s' "$page" | head -c 200))"
vinfo "the $svc Service serves Cassandra's metrics"

# 2. Prometheus scrapes it, and the cassandra job reports up.
lport=$(( 44000 + $$ % 1000 ))
kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" port-forward "svc/$rel-prometheus" "$lport:9090" >/dev/null 2>&1 &
pf=$!
add_cleanup "kill $pf 2>/dev/null || true"
ups=""
for _ in $(seq 1 60); do
    ups="$(curl -s -m 5 "http://127.0.0.1:$lport/api/v1/query?query=up" 2>/dev/null \
        | grep -oE '"job":"[a-z]+"[^}]*\},"value":\[[0-9.]+,"[01]"' | sed -E 's/.*"job":"([a-z]+)".*"([01])"$/\1=\2/' | sort | tr '\n' ' ' || true)"
    [[ "$ups" == "cassandra=1 " ]] && break
    sleep 3
done
kill "$pf" 2>/dev/null || true
[[ "$ups" == "cassandra=1 " ]] || vfail "Prometheus reports '$ups'; want cassandra=1"
vinfo "Prometheus scrapes Cassandra's metrics, and the cassandra job is up"

scratch_run "$DBPANTRY_BIN" down --plain >/dev/null 2>&1 || true
