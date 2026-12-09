#!/usr/bin/env bash
# verify: the chart runs the poolers, exporters and Prometheus for the pooler, metrics and monitoring profiles as Compose does (Cassandra's metrics too), on the Compose pins, inside the cluster only, and an Ingress only for the UIs and Prometheus (no cluster)
# tags: kubernetes pooler metrics
# phase: 4
# alone: may run scripts/gen-compose, rewriting the checkout's generated compose files

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# design.md D-130. Until then helm-values reported "not deployed on Kubernetes
# yet: pooler, metrics, monitoring" and the chart had none of them. Rendered
# here with helm template, from the values scripts/helm-values writes.

command -v helm >/dev/null 2>&1 || vskip "helm is not installed"
cd "$MDB_ROOT" || exit 1
chart=deploy/helm/dbpantry
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-k8s-p8.XXXXXX")" || vfail "mktemp failed"
add_cleanup "rm -rf '$tmp'"
[[ -f compose.engines.yml ]] || scripts/gen-compose >/dev/null 2>&1 || vfail "scripts/gen-compose failed"

hv() { COMPOSE_PROFILES="$1" MDB_PROFILES="$1" "${@:2}" scripts/helm-values 2>"$tmp/err"; }
manifest() { # the document of kind $1 named $2, from file $3
    awk -v k="kind: $1" -v n="  name: $2" '/^---/{if(f)exit; d=0} $0==k{d=1} d&&$0==n{f=1} d{buf=buf $0 "\n"} /^---/{buf=""} END{if(f)printf "%s", buf}' "$3"
}

# 1. helm-values maps the profiles and no longer calls them undeployed.
hv pg,mysql,pooler,metrics,monitoring,ui env >"$tmp/on-values.yaml" || vfail "helm-values failed: $(cat "$tmp/err")"
grep -qE 'not deployed on Kubernetes yet:.*(pooler|metrics|monitoring)' "$tmp/err" \
    && vfail "helm-values still reports pooler, metrics or monitoring as not deployed: $(cat "$tmp/err")"
for k in '^poolers:' '^metrics:' '^monitoring:' '^ingress:'; do
    grep -qE "$k" "$tmp/on-values.yaml" || vfail "helm-values rendered no ${k#^} block"
done
# As `up` passes them: scripts/profiles replaces `pooler` with one profile per
# engine (pg-pooler, ...) and adds pg-metrics and the like. helm-values first
# saw only those, called them undeployed, and deployed no pooler (check 112's
# first run, 2026-12-02).
expanded="$(scripts/profiles pg,mysql,pooler,metrics,monitoring,ui)"
hv "$expanded" env >"$tmp/exp-values.yaml" || vfail "helm-values failed for $expanded: $(cat "$tmp/err")"
grep -q 'not deployed on Kubernetes yet' "$tmp/err" && vfail "helm-values reports profiles of $expanded as not deployed: $(cat "$tmp/err")"
sed 1d "$tmp/on-values.yaml" >"$tmp/a"; sed 1d "$tmp/exp-values.yaml" >"$tmp/b"
diff "$tmp/a" "$tmp/b" >"$tmp/exp-diff" \
    || vfail "the profiles as up expands them ($expanded) render other values than as written: $(head -8 "$tmp/exp-diff")"
vinfo "helm-values maps pooler, metrics and monitoring"

# Cassandra serves its own metrics: the JMX agent in its image listens on :9404
# (design.md D-131), so there is no exporter Deployment, only a ClusterIP
# Service over the engine's pods. Not on the engine's own Service, which a
# LoadBalancer may publish. Prometheus scrapes it like any exporter.
hv cassandra,metrics,monitoring env >"$tmp/cas-values.yaml" || vfail "helm-values failed for cassandra,metrics,monitoring"
grep -q 'not deployed on Kubernetes yet:.*cassandra' "$tmp/err" && vfail "helm-values still calls Cassandra's metrics undeployed: $(cat "$tmp/err")"
helm template r "$chart" -f "$tmp/cas-values.yaml" >"$tmp/cas.yaml" 2>"$tmp/err" || vfail "helm template failed for cassandra: $(cat "$tmp/err")"
svc="$(manifest Service cassandra-metrics "$tmp/cas.yaml")"
[[ -n "$svc" ]] || vfail "no cassandra-metrics Service with Cassandra and the metrics profile"
printf '%s' "$svc" | grep -q 'type: ClusterIP' || vfail "the cassandra-metrics Service is not ClusterIP"
printf '%s' "$svc" | grep -q 'port: 9404' || vfail "the cassandra-metrics Service does not serve 9404"
printf '%s' "$svc" | grep -q 'app.kubernetes.io/component: cassandra$' || vfail "the cassandra-metrics Service does not select the Cassandra pods"
manifest Deployment r-cassandra-metrics "$tmp/cas.yaml" | grep -q . && vfail "an exporter Deployment rendered for Cassandra, which serves its own metrics"
manifest Service cassandra "$tmp/cas.yaml" | grep -q 9404 && vfail "the engine's own Service carries the metrics port"
manifest ConfigMap r-prometheus "$tmp/cas.yaml" | grep -qF 'targets: ["cassandra-metrics:9404"]' \
    || vfail "Prometheus does not scrape cassandra-metrics:9404"
vinfo "Cassandra's metrics: a ClusterIP Service over its pods on :9404, scraped by Prometheus"

helm template r "$chart" -f "$tmp/on-values.yaml" >"$tmp/on.yaml" 2>"$tmp/err" || vfail "helm template failed: $(cat "$tmp/err")"
hv pg,mysql env >"$tmp/off-values.yaml" || vfail "helm-values failed"
helm template r "$chart" -f "$tmp/off-values.yaml" >"$tmp/off.yaml" 2>/dev/null || vfail "helm template failed"
grep -qE 'name: r-(pg-pooler|mysql-pooler|pg-exporter|mysqld-exporter|prometheus)$' "$tmp/off.yaml" \
    && vfail "a pooler, exporter or Prometheus rendered without its profile"
grep -q '^kind: Ingress$' "$tmp/off.yaml" && vfail "an Ingress rendered with no host set"

# 2. Poolers: one per enabled engine that has one, pointed at the engine's
# Service, its settings from the descriptor (no second list in the chart).
n=0
for eng in $(engine_list); do
    ( engine_load "$eng" >/dev/null 2>&1 && [[ -n "${MDB_ENGINE_POOLER_IMAGE:-}" ]] ) || continue
    [[ "$eng" == pg || "$eng" == mysql ]] || continue
    n=$(( n + 1 ))
    d="$(manifest Deployment "r-$eng-pooler" "$tmp/on.yaml")"
    [[ -n "$d" ]] || vfail "no pooler Deployment for $eng"
    manifest Service "$eng-pooler" "$tmp/on.yaml" | grep -q 'type: ClusterIP' || vfail "the $eng-pooler Service is missing or not ClusterIP"
    printf '%s' "$d" | grep -A1 'name: DB_HOST' | grep -q "value: \"$eng\"" || vfail "the $eng pooler does not point at the $eng Service"
    port="$( (engine_load "$eng" >/dev/null 2>&1; printf '%s' "${MDB_ENGINE_POOLER_PORT:-}") )"
    printf '%s' "$d" | grep -q "containerPort: $port" || vfail "the $eng pooler does not listen on its descriptor's port $port"
    boot="$( (engine_load "$eng" >/dev/null 2>&1; printf '%s' "${MDB_ENGINE_POOLER_BOOTSTRAP:-}") )"
    if [[ -n "$boot" ]]; then
        cm="$(manifest ConfigMap "r-$eng-pooler-bootstrap" "$tmp/on.yaml")"
        [[ -n "$cm" ]] || vfail "the $eng pooler's bootstrap ($boot) is not in a ConfigMap"
        printf '%s' "$d" | grep -q 'subPath: bootstrap' || vfail "the $eng pooler does not mount its bootstrap"
        # The script as the kit has it: its last non-empty line, as YAML carries it.
        last="$(grep -v '^[[:space:]]*$' "$boot" | tail -1)"
        printf '%s' "$cm" | grep -qF -- "$(printf '%s' "$last" | sed 's/"/\\"/g')" || vfail "the $eng pooler's ConfigMap does not hold $boot as the kit has it"
    fi
done
(( n >= 2 )) || vfail "checked $n pooler(s) for pg and mysql; expected 2"
vinfo "pg-pooler and mysql-pooler render from their descriptors, point at their engines and stay in the cluster"

# 3. No password value in any rendered pooler or exporter: only file paths.
# A path to a password file, or pgBouncer's auth query, names the word only.
if grep -nE '^\s+value: ' "$tmp/on.yaml" | grep -iE 'password|secret' \
    | grep -vE '\.txt"?$|cat /run/secrets/|SELECT username, password FROM' >"$tmp/leak"; then
    vfail "a rendered value looks like a credential: $(head -3 "$tmp/leak")"
fi

# 4. Exporters and Prometheus on the images docker-compose.yml pins.
pin() { awk -v s="  $1:" '$0==s{f=1;next} f&&/^  [a-z0-9-]+:$/{exit} f&&/^    image: /{print $2; exit}' docker-compose.yml; }
for pair in pg:pg-exporter mysql:mysqld-exporter mariadb:mariadb-exporter; do
    eng="${pair%%:*}"; svc="${pair#*:}"
    want="$(pin "$svc")"
    [[ -n "$want" ]] || vfail "docker-compose.yml has no image for $svc"
    got="$(awk -v e="    $eng:" '/^metrics:/{m=1} m&&$0==e{f=1;next} f&&/^      image: /{print $2; exit}' "$chart/values.yaml")"
    [[ "$got" == "$want" ]] || vfail "metrics.exporters.$eng.image is '$got'; docker-compose.yml pins '$want'"
done
want="$(pin prometheus)"
got="$(awk '/^monitoring:/{m=1} m&&/^  image: /{print $2; exit}' "$chart/values.yaml")"
[[ "$got" == "$want" ]] || vfail "monitoring.image is '$got'; docker-compose.yml pins '$want'"
for svc in pg-exporter mysqld-exporter prometheus; do
    manifest Deployment "r-$svc" "$tmp/on.yaml" | grep -q 'image: ' || vfail "no Deployment for $svc"
done
grep -q 'name: r-mariadb-exporter$' "$tmp/on.yaml" && vfail "an exporter rendered for an engine that is not enabled"
vinfo "the exporters and Prometheus run on the images docker-compose.yml pins, only for enabled engines"

# 5. Prometheus scrapes exactly the exporters that run, with the kit's rules.
cm="$(manifest ConfigMap r-prometheus "$tmp/on.yaml")"
targets="$(printf '%s' "$cm" | grep -oE 'targets: \["[^"]+"\]' | sort | tr '\n' ' ')"
[[ "$targets" == 'targets: ["mysqld-exporter:9104"] targets: ["pg-exporter:9187"] ' ]] \
    || vfail "Prometheus scrapes '$targets'; want exactly pg-exporter and mysqld-exporter"
first_rule="$(grep -m1 -E '^\s+- alert: ' config/prometheus/rules.yml | sed 's/^ *//')"
printf '%s' "$cm" | grep -qF -- "$first_rule" || vfail "Prometheus does not carry config/prometheus/rules.yml ($first_rule)"
vinfo "Prometheus scrapes exactly the running exporters and evaluates the kit's rules"

# 6. The Ingress: only for hosts that are set, only to UIs and Prometheus,
# with a policy that opens only those pods to the controller's namespace.
hv pg,mysql,ui,monitoring env MDB_K8S_INGRESS_HOST_PGADMIN=pga.example.test MDB_K8S_INGRESS_HOST_PROMETHEUS=prom.example.test \
    MDB_K8S_INGRESS_HOST_ADMINER= >"$tmp/ing-values.yaml" || vfail "helm-values failed with Ingress hosts"
helm template r "$chart" -f "$tmp/ing-values.yaml" >"$tmp/ing.yaml" 2>/dev/null || vfail "helm template failed with the Ingress on"
ing="$(manifest Ingress r-ui "$tmp/ing.yaml")"
[[ -n "$ing" ]] || vfail "no Ingress with hosts set"
backends="$(printf '%s' "$ing" | awk '/service:/{getline; print $2}' | sort | tr '\n' ' ')"
[[ "$backends" == 'r-pgadmin r-prometheus ' ]] || vfail "the Ingress routes to '$backends'; want exactly r-pgadmin and r-prometheus"
printf '%s' "$ing" | grep -qE 'name: (pg|mysql|mariadb|mongodb|cassandra|[a-z]+-pooler)$' && vfail "the Ingress routes to a database or pooler Service"
pol="$(manifest NetworkPolicy r-ingress "$tmp/ing.yaml")"
[[ -n "$pol" ]] || vfail "no NetworkPolicy lets the ingress controller reach the UIs"
comps="$(printf '%s' "$pol" | awk '/app.kubernetes.io\/component/{f=1;next} f&&/^          - /{print $2} f&&/policyTypes/{exit}' | tr -d '"' | sort | tr '\n' ' ')"
[[ "$comps" == 'pgadmin prometheus ' ]] || vfail "the ingress NetworkPolicy opens '$comps'; want exactly pgadmin and prometheus"
helm lint "$chart" -f "$tmp/on-values.yaml" >"$tmp/lint" 2>&1 || vfail "helm lint failed: $(tail -5 "$tmp/lint")"
vinfo "the Ingress routes only the UIs and Prometheus that run, behind a policy for those pods alone; the chart lints"
