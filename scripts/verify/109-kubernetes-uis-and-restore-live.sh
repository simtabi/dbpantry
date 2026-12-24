#!/usr/bin/env bash
# verify: on a real cluster the chart's UIs answer through port-forward, and a restore-check Job restores a pg backup and proves its rows through dbpantry backup verify (needs a local cluster)
# tags: kubernetes backup pg ui
# phase: 4
# alone: deploys to the cluster named by MDB_VERIFY_K8S_CONTEXT and port-forwards on an unprobed port

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Checks 101 to 103 prove the chart's UIs and restore checks (design.md D-120)
# by rendering the chart and by running the restore check's command outside a
# cluster; nothing had run them on one (docs/roadmap.md). This deploys pg,
# mysql, ui and backup to a local cluster in its own mdbscratch* namespace,
# which it deletes afterwards.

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

scratch_stack "pg,mysql,ui,backup"
require_test_name "$SCRATCH_PROJECT" namespace
add_cleanup "kubectl --context '$ctx' delete namespace '$SCRATCH_PROJECT' --ignore-not-found --wait=false >/dev/null 2>&1 || true"
printf '\n# check 109: the Kubernetes backend\nMDB_BACKEND=kubernetes\nMDB_K8S_CONTEXT=%s\n' "$ctx" >> "$SCRATCH_HOME/.env"
k() { kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" "$@"; }
rel="$SCRATCH_PROJECT"

out="$(scratch_run "$DBPANTRY_BIN" up --plain 2>&1)" \
    || vfail "dbpantry up failed on Kubernetes:
$(printf '%s\n' "$out" | tail -25 | sed 's/^/       /')"
wait_for 300 "pg to report healthy" scratch_healthy pg

# 1. The UIs: each Deployment rolls out, and its page answers through
# kubectl port-forward, the only way the chart offers to reach it (D-120).
lport=$(( 41000 + $$ % 1000 ))
for ui in adminer phpmyadmin pgadmin; do
    k rollout status "deployment/$rel-$ui" --timeout=300s >/dev/null 2>&1 \
        || vfail "the $ui Deployment did not roll out: $(k get pods -l app.kubernetes.io/component=$ui -o wide 2>&1 | tail -3)"
    kubectl --context "$ctx" --namespace "$SCRATCH_PROJECT" port-forward "svc/$rel-$ui" "$lport:80" >/dev/null 2>&1 &
    pf=$!
    add_cleanup "kill $pf 2>/dev/null || true"
    code=""
    for _ in $(seq 1 30); do
        code="$(curl -s -o /dev/null -m 5 -w '%{http_code}' -L "http://127.0.0.1:$lport/" 2>/dev/null || true)"
        [[ "$code" == 200 ]] && break
        sleep 2
    done
    kill "$pf" 2>/dev/null || true
    [[ "$code" == 200 ]] || vfail "$ui did not answer 200 through port-forward (got '$code')"
    lport=$(( lport + 1 ))
done
vinfo "Adminer, phpMyAdmin and pgAdmin each roll out and answer through kubectl port-forward"

# 2. A backup Job, then the restore check run by dbpantry backup verify, which
# on Kubernetes runs the restore-check CronJob once (D-120).
if ! scratch_exec pg psql -U postgres -q -c "CREATE DATABASE k8scheck;" >/dev/null 2>&1 \
    || ! scratch_exec pg psql -U postgres -d k8scheck -q -c \
        "CREATE TABLE items(id int primary key); INSERT INTO items SELECT generate_series(1, 42);" >/dev/null 2>&1; then
    vfail "could not seed the k8scheck database"
fi
k create job --from="cronjob/$rel-backup-pg" "$rel-backup-now" >/dev/null 2>&1 || vfail "could not start a backup Job"
k wait --for=condition=complete "job/$rel-backup-now" --timeout=600s >/dev/null 2>&1 \
    || vfail "the backup Job did not complete: $(k logs "job/$rel-backup-now" 2>&1 | tail -10)"
vinfo "a backup Job wrote pg's dumps to its claim"

out="$(scratch_run scripts/verify-backups --engine pg 2>&1)" \
    || vfail "the restore check failed on the cluster:
$(printf '%s\n' "$out" | tail -20 | sed 's/^/       /')"
[[ "$out" == *"row(s) restored and readable"* ]] || vfail "the restore check proved no rows: $out"
[[ "$out" == *"beside this check"* ]] || vfail "the restore check did not use the throwaway server in its pod: $out"
vinfo "backup verify ran the restore-check Job: a throwaway server in the pod restored the dump and proved its rows"

scratch_run "$DBPANTRY_BIN" down --plain >/dev/null 2>&1 || true
