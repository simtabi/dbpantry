#!/usr/bin/env bash
# verify: the Incus backend keeps the backend contract and maps each verb onto incus-compose and incus
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# MDB_BACKEND=incus (design.md D-66) was run on a live host on 2026-11-04 (Incus
# 7.0.2, incus-compose 1.3.5; docs/guides/incus.md). This
# check pins its mapping against stub incus and incus-compose binaries: every
# required verb exists, every incus call is pinned to the project, exec -u is
# passed to incus-compose, health reads ic-healthd's user.healthcheck.status,
# and nothing runs without incus-compose on PATH.

cd "$MDB_ROOT" || exit 1

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-incus.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
stubs="$tmp/bin"; mkdir -p "$stubs" "$tmp/root"
for t in incus incus-compose; do
    cat > "$stubs/$t" <<STUB
#!/usr/bin/env bash
printf '$t %s\n' "\$*" >> "\$STUB_LOG"
[[ "$t" == incus-compose ]] && printf 'gateway %s\n' "\${MDB_NETWORK_GATEWAY:-}" >> "\$STUB_LOG"
[[ "$t" == incus-compose ]] && printf 'backupdir %s\n' "\${MDB_BACKUP_DIR:-}" >> "\$STUB_LOG"
case "\$*" in
    "exec pg-1 --project proj -- id -u postgres") echo 999 ;;
    "exec pg-1 --project proj -- id -u nobody-here") exit 1 ;;
    "list -f csv -c ns,config:user.label.incus-compose.service "*)
        printf 'pg-1,RUNNING,pg\nmysql-1,STOPPED,mysql\nic-healthd-1,RUNNING,\nmdb-etcd1,RUNNING,etcd1\n' ;;
    "list -f csv -c s ^pg-1\$ "*|"list -f csv -c s ^mdb-etcd1\$ "*) echo RUNNING ;;
    "config get mdb-etcd1 user.healthcheck.status "*) echo healthy ;;
    "exec mdb-etcd1 --project proj -- id -u etcd") echo 1001 ;;
    "list -f csv -c s ^mysql-1\$ "*) echo STOPPED ;;
    "config get pg-1 user.healthcheck.status "*) echo "\${STUB_PG_HEALTH-healthy}" ;;
    "config get pg-1 user.healthcheck.enabled "*) echo true ;;
    "storage volume list "*) printf 'custom,vol-pg-data\nimage,abc\ncustom,vol-pg-pitr\n' ;;
    *" config --services") printf '%s\n' \${STUB_SERVICES:-pg} ;;
    "project get proj user.label.dns.scope --project proj") printf '%s\n' "\${STUB_DNS_SCOPE-}" ;;
esac
exit 0
STUB
    chmod +x "$stubs/$t"
done
log="$tmp/calls.log"
printf 'COMPOSE_PROJECT_NAME=proj\nCOMPOSE_FILE=compose.yml\nCOMPOSE_PROFILES=pg\n' > "$tmp/root/.env"
: > "$tmp/root/compose.yml"

# inc <PATH> <bash snippet> [VAR=value...]
inc() {
    local path="$1" snippet="$2"; shift 2
    : > "$log"
    # shellcheck disable=SC2016  # expanded by the inner bash
    env -i PATH="$path" HOME="$HOME" STUB_LOG="$log" MDB_RT_ROOT="$tmp/root" MDB_BACKEND=incus "$@" \
        bash -c '. "$1"; mdb_backend_init || exit; '"$snippet" _ "$MDB_ROOT/scripts/backend-lib.sh" 2>&1 || true
}
P="$stubs:/usr/bin:/bin"
# What every incus-compose call starts with: the instance's env file, the OS
# environment for interpolation (MDB_HOME, the gateway), and the project. Without
# them incus-compose reads .env beside the first compose file (the kit), so a
# separate home booted as project "mdb" on the default subnet, with secrets/ and
# certs/ from the kit (live, Incus 7.0.2 + incus-compose 1.3.5, 2026-11-24).
ICP="--env-file $tmp/root/.env --os-env -p proj"

for v in $MDB_BACKEND_REQUIRED_VERBS exec_tty status logs cp volume_rm image_load secrets_sync info; do
    got="$(inc "$P" "declare -F _mdb_be_incus_$v >/dev/null && echo yes")"
    [[ "$got" == yes ]] || vfail "the incus backend has no '$v' verb"
done

# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc /usr/bin:/bin 'mdb_svc_exec pg true; echo rc=$?')"
[[ "$got" == *"needs incus-compose"* && "$got" == *rc=127* ]] || vfail "no incus-compose was not refused: [$got]"

got="$(inc "$P" 'mdb_be_running' | tr '\n' ' ')"
[[ "$got" == "etcd1 pg " ]] || vfail "running is not the RUNNING services without the healthd sidecar: [$got]"
grep '^incus ' "$log" | grep -qv -- '--project proj$' && vfail "an incus call is not pinned to the project: $(grep '^incus ' "$log" | grep -v -- '--project proj$' | head -1)"
# incus-compose 1.4.2 names an instance after the service's container_name when
# it has one (the HA nodes: mdb-etcd1), else <service>-<n>. Read by name alone,
# every HA service was "absent", so `up` waited out its budget with the whole
# topology healthy (live, 2026-12-08). The service is the instance's label.
[[ "$(inc "$P" 'mdb_svc_health etcd1')" == healthy ]] \
    || vfail "health does not find an instance named by container_name: $(cat "$log")"
inc "$P" 'mdb_svc_exec -u etcd etcd1 true' >/dev/null
grep -qx "incus exec mdb-etcd1 --project proj -- id -u etcd" "$log" \
    || vfail "exec -u does not resolve the user in an instance named by container_name: $(cat "$log")"

[[ "$(inc "$P" 'mdb_svc_health pg')" == healthy ]] || vfail "health does not read user.healthcheck.status"
[[ "$(inc "$P" 'mdb_svc_health pg' STUB_PG_HEALTH=starting)" == starting ]] || vfail "a starting instance is not starting"
[[ "$(inc "$P" 'mdb_svc_health pg' STUB_PG_HEALTH=)" == starting ]] || vfail "a watched instance with no verdict yet is not starting"
[[ "$(inc "$P" 'mdb_svc_health mysql')" == unhealthy ]] || vfail "a stopped instance is not unhealthy"
[[ "$(inc "$P" 'mdb_svc_health mongodb')" == absent ]] || vfail "a missing instance is not absent"

# incus-compose exec -u takes a numeric uid only (measured on 1.3.5, 2026-11-04),
# so a name is resolved inside the service's instance first.
inc "$P" 'mdb_svc_exec -u postgres pg psql -c "select 1"' >/dev/null
grep -qx "incus exec pg-1 --project proj -- id -u postgres" "$log" \
    || vfail "exec -u NAME does not resolve the name inside the instance: $(cat "$log")"
grep '^incus ' "$log" | grep -q -- ' -- .*--project' \
    && vfail "--project follows --, so it reaches the command in the instance: $(grep '^incus ' "$log")"
grep -qxF "incus-compose $ICP -f $tmp/root/compose.yml --profile * exec -T -u 999 pg -- psql -c select 1" "$log" \
    || vfail "exec -u is not incus-compose exec -T -u UID, with the stack's files and profiles: $(cat "$log")"
inc "$P" 'mdb_svc_exec -u 70 pg true' >/dev/null
grep -q 'exec -T -u 70 pg -- true$' "$log" || vfail "a numeric -u is not passed through as it is: $(cat "$log")"
grep -q '^incus exec ' "$log" && vfail "a numeric -u was resolved inside the instance"
# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc "$P" 'mdb_svc_exec -u nobody-here pg true; echo rc=$?')"
[[ "$got" == *"no user 'nobody-here' in service pg"* && "$got" != *rc=0* ]] \
    || vfail "an unknown user was not refused: [$got]"
grep -q '^incus-compose ' "$log" && vfail "exec ran although the user could not be resolved"

mkdir -p "$tmp/home"
printf 'COMPOSE_PROJECT_NAME=homeproj\nCOMPOSE_FILE=compose.yml\nCOMPOSE_PROFILES=pg\n' > "$tmp/home/.env"
inc "$P" 'mdb_svc_exec pg true' MDB_HOME="$tmp/home" >/dev/null
grep -qxF "incus-compose --env-file $tmp/home/.env --os-env -p homeproj -f $tmp/root/compose.yml --profile * exec -T pg -- true" "$log" \
    || vfail "a separate home's env file and project do not reach incus-compose: $(cat "$log")"
grep -qx "backupdir $tmp/home/backups" "$log" \
    || vfail "the dump directory is not handed to incus-compose absolute, in the home: $(cat "$log")"
# Compose creates a missing bind source (create_host_path); incus-compose stats
# it, so `status` (every profile) failed in a new home with no backups/ yet
# ("stat .../backups: no such file or directory", live, incus-compose 1.4.2,
# 2026-12-08). The backend creates the dump directory before it calls incus-compose.
for verb in status up; do
    rm -rf "${tmp:?}/home/backups"
    inc "$P" "mdb_be_$verb" MDB_HOME="$tmp/home" >/dev/null
    [[ -d "$tmp/home/backups" ]] \
        || vfail "$verb in a new home does not create the dump directory before incus-compose stats it"
done
rm -rf "${tmp:?}/home"

# The network needs a gateway on Incus: compose.incus.yml names it, last.
cp "$MDB_ROOT/compose.incus.yml" "$tmp/root/compose.incus.yml"
inc "$P" 'mdb_svc_exec pg true' >/dev/null
grep -qxF "incus-compose $ICP -f $tmp/root/compose.yml -f $tmp/root/compose.incus.yml --profile * exec -T pg -- true" "$log" \
    || vfail "compose.incus.yml is not passed after the stack's files: $(cat "$log")"
grep -qx 'gateway 172.28.0.1' "$log" || vfail "the default gateway is not the default subnet's first host: $(cat "$log")"
inc "$P" 'mdb_svc_exec pg true' MDB_NETWORK_SUBNET=10.20.0.0/16 >/dev/null
grep -qx 'gateway 10.20.0.1' "$log" || vfail "the gateway does not follow MDB_NETWORK_SUBNET: $(cat "$log")"
inc "$P" 'mdb_svc_exec pg true' MDB_NETWORK_SUBNET=10.20.0.0/16 MDB_NETWORK_GATEWAY=10.20.0.254 >/dev/null
grep -qx 'gateway 10.20.0.254' "$log" || vfail "MDB_NETWORK_GATEWAY does not win: $(cat "$log")"
# shellcheck disable=SC2016  # a literal ${...} in compose.incus.yml
grep -q 'gateway: ${MDB_NETWORK_GATEWAY' "$MDB_ROOT/compose.incus.yml" \
    || vfail "compose.incus.yml does not read MDB_NETWORK_GATEWAY"
rm -f "$tmp/root/compose.incus.yml"
inc "$P" 'mdb_svc_exec pg true' >/dev/null
grep -q 'exec -T pg -- true$' "$log" || vfail "exec without -u is not incus-compose exec -T: $(cat "$log")"
# The command run in the service may take its own -f: `patronictl list -f tsv`
# was read as incus-compose's --file, so the stack's files and compose.incus.yml
# were dropped and incus-compose refused the network ("ipam gateway cannot be
# empty"); scripts/ha leader then found no leader (live, 2026-12-08). exec ends
# incus-compose's flags with --, and the file scan stops there.
cp "$MDB_ROOT/compose.incus.yml" "$tmp/root/compose.incus.yml"
inc "$P" 'mdb_svc_exec patroni1 patronictl list -f tsv' >/dev/null
grep -qxF "incus-compose $ICP -f $tmp/root/compose.yml -f $tmp/root/compose.incus.yml --profile * exec -T patroni1 -- patronictl list -f tsv" "$log" \
    || vfail "a -f in the command run by exec drops the stack's files: $(cat "$log")"
rm -f "$tmp/root/compose.incus.yml"

inc "$P" 'mdb_svc_cp pg:/tmp/x /tmp/y' >/dev/null
grep -q 'cp pg:/tmp/x /tmp/y$' "$log" || vfail "cp is not incus-compose cp"
# exec and cp name one service, which may sit in a profile the instance's
# MDB_PROFILES leaves out (a stack started with `up --profiles mongodb` on a home
# whose .env says pg,ui). Compose enables a targeted service's profile; incus-compose
# loads only the profiles it is given and answered "No service ... service=mongodb"
# (live, incus-compose 1.4.2, 2026-12-08). Both load every profile, as status does.
inc "$P" 'mdb_svc_exec mongodb true' >/dev/null
grep -qF -- "--profile * exec -T mongodb -- true" "$log" \
    || vfail "exec on a service outside MDB_PROFILES does not load every profile: $(cat "$log")"
grep -q -- '--profile pg ' "$log" && vfail "exec still passes the instance's profiles: $(cat "$log")"
inc "$P" 'mdb_svc_cp mongodb:/tmp/x /tmp/y' >/dev/null
grep -qF -- "--profile * cp mongodb:/tmp/x /tmp/y" "$log" \
    || vfail "cp on a service outside MDB_PROFILES does not load every profile: $(cat "$log")"
# restart, start and stop keep a service's data, as on Compose. incus-compose has
# all three (1.4.2), but the backend had none, so `dbpantry restart pg` answered
# "the incus backend does not support 'restart'" (live, 2026-12-08).
for verb in restart start stop; do
    inc "$P" "mdb_be_$verb mongodb pg" >/dev/null
    grep -qF -- "--profile * $verb mongodb pg" "$log" \
        || vfail "$verb is not incus-compose $verb over every profile: $(cat "$log")"
done

# Volume names as incus-compose 1.3.5 creates them on a live host: vol-<name>.
got="$(inc "$P" 'mdb_be_volumes')"
[[ "$got" == $'vol-pg-data\nvol-pg-pitr' ]] || vfail "volumes are not the project's custom volumes: [$got]"
grep -q '^incus storage volume list default -f csv -c tn --project proj$' "$log" || vfail "volumes do not default to pool 'default': $(cat "$log")"
inc "$P" 'mdb_be_volume_rm vol-pg-data' MDB_INCUS_POOL=fast >/dev/null
grep -q '^incus storage volume delete fast vol-pg-data --project proj$' "$log" || vfail "volume_rm does not delete from MDB_INCUS_POOL"

# destroy keeps recovery volumes out of --all; on Incus that one is vol-pg-pitr.
recovery="$(sed -n '/^is_recovery_volume()/,/^}/p' scripts/destroy)"
[[ -n "$recovery" ]] || vfail "scripts/destroy has no is_recovery_volume"
for v in vol-pg-pitr mdbverify_pg_pitr; do
    bash -c "$recovery"$'\n''is_recovery_volume "$1"' _ "$v" || vfail "destroy does not keep $v as a recovery volume"
done
bash -c "$recovery"$'\n''is_recovery_volume "$1"' _ vol-pg-data && vfail "destroy treats vol-pg-data as a recovery volume"

# incus-compose logs has -f and nothing else (1.3.5): `make logs` passes
# `-f --tail=100`, which failed on the live host on 2026-11-16. Follow is sent as
# --follow, because a bare -f reads as --file and drops the stack's files.
got="$(inc "$P" 'mdb_be_logs -f --tail=100')"
grep -qx "incus-compose $ICP -f $tmp/root/compose.yml --profile \* logs --follow" "$log" \
    || vfail "logs -f --tail=100 does not reach incus-compose as logs --follow with the stack's files: $(cat "$log")"
[[ "$got" == *"has no --tail=100"* ]] || vfail "dropping --tail=100 is not reported: [$got]"
inc "$P" 'mdb_be_logs --tail 50 --since 1h -t pg' >/dev/null
grep -qx "incus-compose $ICP -f $tmp/root/compose.yml --profile \* logs pg" "$log" \
    || vfail "a Compose-only option or its value reached incus-compose logs: $(cat "$log")"
got="$(inc "$P" 'mdb_be_logs --follow pg')"
grep -qx "incus-compose $ICP -f $tmp/root/compose.yml --profile \* logs --follow pg" "$log" \
    || vfail "logs --follow SERVICE is not passed as it is: $(cat "$log")"
[[ -z "$got" ]] || vfail "a supported logs call printed a note: [$got]"

inc "$P" 'mdb_be_down' >/dev/null
grep -q "^incus-compose $ICP -f $tmp/root/compose.yml --profile \* down$" "$log" || vfail "down is not incus-compose down over every profile: $(cat "$log")"

# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc "$P" 'mdb_be_up; echo rc=$?' MDB_WAIT_TIMEOUT=4)"
[[ "$got" == *rc=0* ]] || vfail "up did not return once the running services were healthy: [$got]"
grep -q 'up -d$' "$log" || vfail "up is not incus-compose up -d"
# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc "$P" 'mdb_be_up; echo rc=$?' MDB_WAIT_TIMEOUT=4 STUB_PG_HEALTH=unhealthy)"
[[ "$got" == *"pg is unhealthy"* && "$got" != *rc=0* ]] || vfail "up did not fail on an unhealthy service: [$got]"

# Patroni is built FROM dbpantry-pg. incus-compose builds each image under a
# throwaway tag and deletes it once imported, so the pg base is never in the
# builder's store and the Patroni build failed with "failed to resolve source
# metadata for localhost/dbpantry-pg:17" (live, incus-compose 1.4.2, 2026-12-08).
# up builds the base first when a Patroni node is among the services, and only then.
mkdir -p "$tmp/root/scripts"
# shellcheck disable=SC2016  # expanded by the stub when it runs
printf '#!/usr/bin/env bash\nprintf "build %%s\\n" "$*" >> "$STUB_LOG"\nexit "${STUB_BUILD_RC:-0}"\n' > "$tmp/root/scripts/build"
chmod +x "$tmp/root/scripts/build"
# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc "$P" 'mdb_be_up; echo rc=$?' MDB_WAIT_TIMEOUT=4 STUB_SERVICES='etcd1 patroni1 patroni2 haproxy')"
[[ "$got" == *rc=0* ]] || vfail "up with Patroni nodes did not succeed: [$got]"
grep -qx 'build pg' "$log" || vfail "up with a Patroni node does not build the pg base first: $(cat "$log")"
[[ "$(grep -nx 'build pg' "$log" | cut -d: -f1)" -lt "$(grep -n 'up -d$' "$log" | cut -d: -f1)" ]] \
    || vfail "the pg base is built after incus-compose up: $(cat "$log")"
inc "$P" 'mdb_be_up' MDB_WAIT_TIMEOUT=4 >/dev/null
grep -q '^build ' "$log" && vfail "up without a Patroni node builds images: $(cat "$log")"
# shellcheck disable=SC2016  # expanded by the inner bash
got="$(inc "$P" 'mdb_be_up; echo rc=$?' MDB_WAIT_TIMEOUT=4 STUB_SERVICES=patroni1 STUB_BUILD_RC=1)"
[[ "$got" != *rc=0* ]] || vfail "up went on after the pg base failed to build: [$got]"
grep -q 'up -d$' "$log" && vfail "incus-compose up ran although the pg base failed to build: $(cat "$log")"
rm -rf "${tmp:?}/root/scripts"

# Docker sets the host's FORWARD policy to DROP, which drops traffic between
# Incus bridges, and incus-compose's shared DNS sidecar sits on its own bridge.
# The HA topology's etcd nodes then logged "lookup etcd2: i/o timeout" and never
# became healthy (live, Docker 29.1.3 + incus-compose 1.4.2, 2026-12-08).
# compose.incus.yml runs a sidecar of the project's own on the stack's network,
# so lookups never cross a bridge. A project an earlier up opted into the shared
# one keeps that label, which wins over the file, so up moves it first.
dns="$(sed -n '/^x-incus-compose:/,/^[^ ]/p' "$MDB_ROOT/compose.incus.yml")"
for want in '^  dns:$' '^    scope: project$' '^    network: mdb$'; do
    grep -qE "$want" <<< "$dns" \
        || vfail "compose.incus.yml does not run the DNS sidecar in the project, on the stack's network ($want): [$dns]"
done
inc "$P" 'mdb_be_up' MDB_WAIT_TIMEOUT=4 STUB_DNS_SCOPE=global >/dev/null
grep -qx 'incus project set proj user.label.dns.scope=project --project proj' "$log" \
    || vfail "up does not move a project off the shared DNS sidecar: $(cat "$log")"
[[ "$(grep -n 'user.label.dns.scope=project' "$log" | cut -d: -f1)" -lt "$(grep -n 'up -d$' "$log" | cut -d: -f1)" ]] \
    || vfail "the DNS scope is moved after incus-compose up: $(cat "$log")"
for scope in project ''; do
    inc "$P" 'mdb_be_up' MDB_WAIT_TIMEOUT=4 STUB_DNS_SCOPE="$scope" >/dev/null
    grep -q 'project set' "$log" && vfail "up changes a project whose DNS scope is '$scope': $(cat "$log")"
done

# A secret's target is absolute: Compose reads a bare name as /run/secrets/<name>,
# incus-compose 1.3.5 as /<name>, so pgAdmin found no password and exited.
n=0
while IFS= read -r line; do
    n=$(( n + 1 ))
    [[ "$line" =~ target:\ */ ]] || vfail "a secret target is not absolute: $line"
done < <(awk '/^    secrets:/{s=1; next} s && /^    [a-z]/{s=0} s && /target:/{print FILENAME": "$0}' \
         docker-compose.yml compose.*.yml)
(( n >= 1 )) || vfail "found no service secret target to inspect (expected pgAdmin's)"

# The rootless low-port rule applies where the runtime publishes ports, Compose
# only: on Incus a proxy device publishes them and Podman only builds images.
rule="$(grep -n 'mdb_runtime_rootless; then' scripts/check-env)"
[[ -n "$rule" ]] || vfail "check-env has no rootless port rule to inspect"
sed -n "$(( ${rule%%:*} - 1 )),${rule%%:*}p" scripts/check-env | grep -q 'MDB_BACKEND:-compose}" == compose' \
    || vfail "check-env applies the rootless port rule on every backend"

# up waits at least as long as the slowest image healthcheck may take to turn
# healthy: its start period plus its retries. pg's is 300s + 5 x 10s, and a
# 300s wait failed a slow first boot that was still converging (review of
# PR 64, 2026-12-09).
wait_default="$(grep -oE 'MDB_WAIT_TIMEOUT:-[0-9]+' scripts/backends/incus.sh | head -1 | sed 's/.*:-//')"
[[ -n "$wait_default" ]] || vfail "the incus backend's up has no MDB_WAIT_TIMEOUT default to inspect"
need=0; seen=0
for df in images/*/Dockerfile; do
    hc="$(grep -E '^HEALTHCHECK' "$df" || true)"
    [[ -n "$hc" ]] || continue
    seen=$(( seen + 1 ))
    sp="$(sed -nE 's/.*--start-period=([0-9]+)s.*/\1/p' <<< "$hc")"
    iv="$(sed -nE 's/.*--interval=([0-9]+)s.*/\1/p' <<< "$hc")"
    rt="$(sed -nE 's/.*--retries=([0-9]+).*/\1/p' <<< "$hc")"
    t=$(( ${sp:-0} + ${iv:-30} * ${rt:-3} ))
    (( t > need )) && need=$t
done
(( seen >= 3 )) || vfail "read only $seen image healthchecks; the images have more"
(( wait_default >= need )) || vfail "incus up waits ${wait_default}s by default, less than the ${need}s an image healthcheck may take"
vinfo "incus up waits ${wait_default}s by default, at least the ${need}s the slowest of $seen image healthchecks may take"

vinfo "incus backend: verbs map onto incus-compose and incus, pinned to the project (stubs; run live on Incus 7.0.2 + incus-compose 1.3.5, 2026-11-04)"
