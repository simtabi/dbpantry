#!/usr/bin/env bash
# verify: the chart runs Adminer, phpMyAdmin and pgAdmin for the ui profile, on the images Compose pins, inside the cluster only, with pgAdmin behind its own login
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Production readiness phase 7 (.claude/design/dbpantry/prod-ready, design.md
# D-120). The ui profile deployed nothing on Kubernetes: helm-values printed
# "not deployed on Kubernetes yet". Rendered here with helm template; no
# cluster is needed.

command -v helm >/dev/null 2>&1 || vskip "helm is not installed; the chart was not rendered"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-k8sui.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
chart=deploy/helm/dbpantry

# 1. helm-values turns the ui profile into ui.enabled, and no longer calls it
# undeployed.
printf 'MDB_PROFILES=pg,mysql,ui\n' > "$tmp/env"
hv() { env -i PATH="$PATH" MDB_HELM_ENV_FILE="$tmp/env" bash scripts/helm-values 2>"$tmp/err"; }
out="$(hv)" || vfail "helm-values failed: $(cat "$tmp/err")"
printf '%s\n' "$out" | grep -qx 'ui:' || vfail "helm-values renders no ui block for the ui profile"
printf '%s\n' "$out" | sed -n '/^ui:/,/^[a-z]/p' | grep -qx '  enabled: true' || vfail "the ui profile does not enable ui"
grep -q 'not deployed on Kubernetes yet:.*ui' "$tmp/err" && vfail "helm-values still says ui is not deployed: $(cat "$tmp/err")"
printf 'MDB_PROFILES=pg\n' > "$tmp/env"
hv | sed -n '/^ui:/,/^[a-z]/p' | grep -qx '  enabled: false' || vfail "without the ui profile ui is not disabled"
vinfo "helm-values maps the ui profile to ui.enabled"

# 2. Off by default: nothing rendered.
helm template r "$chart" --set engines.pg.enabled=true >"$tmp/off.yaml" 2>"$tmp/err" || vfail "helm template: $(cat "$tmp/err")"
grep -qE 'adminer|phpmyadmin|pgadmin' "$tmp/off.yaml" && vfail "a UI rendered with ui.enabled false"

# 3. With pg and mysql: three Deployments and three ClusterIP Services, on the
# exact images docker-compose.yml pins.
helm template r "$chart" --set engines.pg.enabled=true --set engines.mysql.enabled=true --set ui.enabled=true \
    >"$tmp/on.yaml" 2>"$tmp/err" || vfail "helm template (ui): $(cat "$tmp/err")"
for ui in adminer phpmyadmin pgadmin; do
    pin="$(awk -v s="  $ui:" '$0==s{f=1;next} f&&/^  [a-z]/{exit} f&&/^[[:space:]]+image:/{print $2; exit}' docker-compose.yml)"
    [[ -n "$pin" ]] || vfail "docker-compose.yml has no image for $ui"
    grep -qF "image: \"$pin\"" "$tmp/on.yaml" || grep -qF "image: $pin" "$tmp/on.yaml" \
        || vfail "$ui does not run the image Compose pins ($pin)"
    awk -v n="  name: r-$ui" '/^kind: Deployment$/{d=1} d&&$0==n{print "ok"; exit} /^---/{d=0}' "$tmp/on.yaml" | grep -q ok \
        || vfail "no Deployment r-$ui"
done
[[ "$(grep -c '^kind: Deployment$' "$tmp/on.yaml")" == 3 ]] || vfail "expected three UI Deployments"
grep -qE '^  type: (NodePort|LoadBalancer)' "$tmp/on.yaml" && vfail "a UI Service is reachable from outside the cluster"
grep -q '^kind: Ingress' "$tmp/on.yaml" && vfail "the chart renders an Ingress (D-64)"
vinfo "Adminer, phpMyAdmin and pgAdmin render on the Compose pins, as ClusterIP Services"

# 4. Each UI points at the engines' Services; phpMyAdmin lists only the
# enabled MySQL-family engines; pgAdmin knows the pg Service.
grep -A1 'name: ADMINER_DEFAULT_SERVER' "$tmp/on.yaml" | grep -q 'value: "pg"' || vfail "Adminer does not default to the pg Service"
grep -A1 'name: PMA_HOSTS' "$tmp/on.yaml" | grep -q 'value: "mysql"' || vfail "phpMyAdmin does not list exactly the mysql Service"
grep -q '"Host": "pg"' "$tmp/on.yaml" || vfail "pgAdmin's servers.json does not name the pg Service"
helm template r "$chart" --set engines.pg.enabled=true --set ui.enabled=true >"$tmp/pgonly.yaml" 2>/dev/null
grep -q 'name: r-phpmyadmin' "$tmp/pgonly.yaml" && vfail "phpMyAdmin rendered with no MySQL-family engine"
helm template r "$chart" --set engines.mysql.enabled=true --set ui.enabled=true >"$tmp/myonly.yaml" 2>/dev/null
grep -q 'name: r-pgadmin' "$tmp/myonly.yaml" && vfail "pgAdmin rendered with no PostgreSQL"

# 5. pgAdmin runs in server mode (its own login) with the password from the
# Secret, readable by its uid 5050; no password in the manifest.
grep -A1 'name: PGADMIN_CONFIG_SERVER_MODE' "$tmp/on.yaml" | grep -q 'value: "True"' \
    || vfail "pgAdmin is in desktop mode, so anyone who reaches it is logged in"
grep -A1 'name: PGADMIN_DEFAULT_PASSWORD_FILE' "$tmp/on.yaml" | grep -q 'value: /run/secrets/pgadmin_password.txt' \
    || vfail "pgAdmin does not read its password from the Secret"
grep -B2 -A2 'key: pgadmin_password.txt' "$tmp/on.yaml" | grep -q 'mode: 0444\|mode: 292' \
    || vfail "pgadmin_password.txt is not readable by pgAdmin's uid"
grep -q 'allowPrivilegeEscalation: false' "$tmp/on.yaml" || vfail "the UIs lost the hardening"
vinfo "pgAdmin uses its own login, with the password file from the Secret"

# 6. The chart's NetworkPolicy, which admits only pods in the namespace,
# selects every pod carrying the release's labels; the UI pods carry them, so
# it covers them with no policy of their own (kubectl port-forward does not
# pass through it).
grep -q '^kind: NetworkPolicy$' "$tmp/on.yaml" || vfail "no NetworkPolicy rendered"
for ui in adminer phpmyadmin pgadmin; do
    awk -v n="  name: r-$ui" '/^kind: Deployment$/{d=1} d&&$0==n{f=1} f&&/^  template:/{t=1} t&&/app.kubernetes.io\/instance: r$/{print "ok"; exit} /^---/{d=0;f=0;t=0}' \
        "$tmp/on.yaml" | grep -q ok || vfail "the $ui pods lack the release labels the NetworkPolicy selects"
done
helm lint "$chart" --set engines.pg.enabled=true --set engines.mysql.enabled=true --set ui.enabled=true >"$tmp/lint" 2>&1 \
    || vfail "helm lint failed with the UIs on: $(tail -5 "$tmp/lint")"
vinfo "the NetworkPolicy covers the UI pods; the chart lints"
