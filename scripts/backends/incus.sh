#!/usr/bin/env bash
# shellcheck shell=bash
# Backend: Incus system containers through incus-compose (design.md D-66).
#
# Built from the incus-compose docs (https://incus-compose.org), pinned against
# stub incus/incus-compose binaries (scripts/verify/58-incus-backend.sh), and run
# on one live host on 2026-11-04 (Incus 7.0.2, incus-compose 1.3.5, the pg and ui
# profiles). See docs/guides/incus.md for what that run found.
#
# incus-compose is a drop-in for `docker compose`: it reads the same files,
# .env and profiles. What it does differently, and what this file maps:
#   - each Compose project is an Incus project of the same name, and a
#     service's instance is <service>-1 in it;
#   - health is written by the ic-healthd sidecar to the instance config key
#     user.healthcheck.status (unknown|stopped|starting|healthy|unhealthy);
#   - `exec -u` takes a user like Compose, the default is the image's user;
#   - volumes are Incus custom storage volumes in the project.

_mdb_incus_project() { mdb_project_name; }

# incus-compose, with the files and profiles of the stack passed explicitly
# (the caller's -f/--profile win), pinned to the project.
_mdb_incus_compose() {
    local -a ic pre=()
    read -r -a ic <<< "${MDB_INCUS_COMPOSE:-incus-compose}"
    command -v "${ic[0]}" >/dev/null 2>&1 \
        || { _mdb_rt_err "MDB_BACKEND=incus needs incus-compose on PATH (docs/guides/incus.md)"; return 127; }
    local a has_f=0 has_p=0 f p
    for a in "$@"; do
        # After --, the words belong to the command run in a service, whose own
        # -f (`patronictl list -f tsv`) is not incus-compose's --file.
        [[ "$a" == -- ]] && break
        case "$a" in
            -f|--file|--file=*) has_f=1 ;;
            --profile|--profile=*) has_p=1 ;;
        esac
    done
    if (( ! has_f )); then
        for f in $(_mdb_rt_compose_var COMPOSE_FILE | tr ':' ' '); do
            # The instance's copy first (generated files live in MDB_HOME).
            f="$(_mdb_compose_file "$f")"
            [[ -f "$f" ]] && pre+=(-f "$f")
        done
        # Incus-only overrides, last so they win. incus-compose loads its own
        # override only beside a file named compose.yaml, which the stack has not.
        [[ -f "$MDB_RT_ROOT/compose.incus.yml" ]] && pre+=(-f "$MDB_RT_ROOT/compose.incus.yml")
    fi
    if (( ! has_p )); then
        for p in $(_mdb_rt_compose_var COMPOSE_PROFILES | tr ',' ' '); do pre+=(--profile "$p"); done
    fi
    # The instance's env file, the OS environment and the project, as the Compose
    # backend passes them (_mdb_compose_home). incus-compose otherwise reads .env
    # beside the first compose file, the kit's, and interpolates nothing from the
    # environment: a separate home booted as project "mdb" on the default subnet,
    # with secrets/ and certs/ from the kit (live, incus-compose 1.3.5, 2026-11-24).
    local envf; envf="$(mdb_env_default_file)"
    local -a glob=()
    [[ -f "$envf" ]] && glob+=(--env-file "$envf")
    glob+=(--os-env -p "$(_mdb_incus_project)")
    # The backup sidecars bind-mount the dump directory. Compose creates a
    # missing bind source (create_host_path); incus-compose stats it, so `status`
    # in a new home, before the first backup, failed with "stat .../backups: no
    # such file or directory" (incus-compose 1.4.2, 2026-12-08). Create it first.
    local bdir; bdir="$(mdb_backup_dir "$MDB_HOME" "$envf")"
    [[ -n "$bdir" ]] && mkdir -p "$bdir"
    (cd "$MDB_RT_ROOT" && COMPOSE_PROJECT_NAME="$(_mdb_incus_project)" \
        MDB_NETWORK_GATEWAY="$(_mdb_incus_gateway)" \
        MDB_BACKUP_DIR="$bdir" \
        "${ic[@]}" "${glob[@]}" ${pre[@]+"${pre[@]}"} "$@")
}

# incus-compose refuses a network whose ipam names a subnet and no gateway
# ("ipam gateway cannot be empty", measured on 1.3.5); Compose picks the first
# host itself. compose.incus.yml names it: MDB_NETWORK_GATEWAY when set, else the
# first host of MDB_NETWORK_SUBNET.
_mdb_incus_gateway() {
    local gw subnet net a b c d
    gw="$(_mdb_rt_compose_var MDB_NETWORK_GATEWAY)"
    [[ -n "$gw" ]] && { printf '%s' "$gw"; return; }
    subnet="$(_mdb_rt_compose_var MDB_NETWORK_SUBNET)"
    net="${subnet:-172.28.0.0/16}"; net="${net%/*}"
    IFS=. read -r a b c d <<< "$net"
    printf '%s.%s.%s.%s' "$a" "$b" "$c" "$(( d + 1 ))"
}

# incus, pinned to the project. --project goes before a `--`, which ends incus's
# own flags: after it the flag reaches the command run in the instance instead
# (`exec pg-1 -- id -u postgres --project mdb` asked id for three users).
_mdb_incus() {
    command -v incus >/dev/null 2>&1 \
        || { _mdb_rt_err "MDB_BACKEND=incus needs the incus client on PATH (docs/guides/incus.md)"; return 127; }
    local -a own=()
    while [[ $# -gt 0 && "$1" != -- ]]; do own+=("$1"); shift; done
    incus "${own[@]}" --project "$(_mdb_incus_project)" "$@"
}

# Instances with the service each runs, from the label incus-compose sets on
# every one: "name,state,service". The name is not enough: incus-compose 1.4.2
# names an instance after the service's container_name when it has one (the HA
# nodes: mdb-etcd1), else <service>-<n>. Its sidecars carry no service label.
_mdb_incus_instances() {
    _mdb_incus list -f csv -c ns,config:user.label.incus-compose.service 2>/dev/null
}

_mdb_incus_instance() {
    local name
    name="$(_mdb_incus_instances | awk -F, -v s="$1" '$3 == s {print $1; exit}')"
    printf '%s\n' "${name:-$1-1}"
}

_mdb_be_incus_down()   { _mdb_incus_compose --profile '*' "$@" down; }
_mdb_be_incus_status() { _mdb_incus_compose --profile '*' "$@" ps; }
# Restart, start and stop keep a service's data, as on Compose. Every profile, as
# exec does: the service may sit in one MDB_PROFILES leaves out.
_mdb_be_incus_restart() { _mdb_incus_compose --profile '*' restart "$@"; }
_mdb_be_incus_start()   { _mdb_incus_compose --profile '*' start "$@"; }
_mdb_be_incus_stop()    { _mdb_incus_compose --profile '*' stop "$@"; }

# incus-compose logs takes -f/--follow and service names, nothing else (1.3.5,
# cmd/incus-compose/logs.go): `make logs` passes Compose's --tail=100, which it
# refuses as an undefined flag. The Compose-only options are dropped with a note;
# those that take a value drop it too.
_mdb_be_incus_logs() {
    local -a keep=() dropped=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
            # Spelled out: _mdb_incus_compose reads a bare -f as --file and
            # would then leave out the stack's compose files.
            -f|--follow) keep+=(--follow) ;;
            --tail|-n|--since|--until|--index) dropped+=("$1 ${2-}"); [[ $# -gt 1 ]] && shift ;;
            -*) dropped+=("$1") ;;
            *) keep+=("$1") ;;
        esac
        shift
    done
    [[ ${#dropped[@]} -eq 0 ]] \
        || _mdb_rt_err "incus-compose logs has no ${dropped[*]}; showing the whole log"
    _mdb_incus_compose --profile '*' logs "${keep[@]}"
}

# Running services: the service labels of RUNNING instances. The healthd
# sidecar and one-off helpers incus-compose may add carry none.
_mdb_be_incus_running() {
    _mdb_incus_instances | awk -F, '$2 == "RUNNING" && $3 != "" {print $3}' | sort -u || true
}

_mdb_be_incus_health() {
    local inst st state
    inst="$(_mdb_incus_instance "$1")"
    state="$(_mdb_incus list -f csv -c s "^${inst}\$" 2>/dev/null | head -1)"
    if [[ -z "$state" ]]; then printf 'absent\n'; return 0; fi
    st="$(_mdb_incus config get "$inst" user.healthcheck.status 2>/dev/null || true)"
    case "$state/$st" in
        RUNNING/healthy) printf 'healthy\n' ;;
        RUNNING/unhealthy) printf 'unhealthy\n' ;;
        RUNNING/|RUNNING/unknown)
            # No verdict: no healthcheck declared (none), or healthd has not
            # reported yet. A watched instance carries user.healthcheck.enabled.
            if [[ "$(_mdb_incus config get "$inst" user.healthcheck.enabled 2>/dev/null)" == true ]]; then
                printf 'starting\n'
            else
                printf 'none\n'
            fi ;;
        RUNNING/*) printf 'starting\n' ;;
        *) printf 'unhealthy\n' ;;
    esac
}

# up -d, then wait like `compose up --wait`: every started service healthy (or
# running without a healthcheck), until MDB_WAIT_TIMEOUT (600s by default, the
# harness's figure: past the 350s pg's healthcheck may take on a first boot).
_mdb_be_incus_up() {
    mdb_export_caddy_config_hash
    # Patroni is built FROM dbpantry-pg. incus-compose builds each image under a
    # throwaway tag and deletes it once imported, so the pg base never stays in
    # the builder's store ("failed to resolve source metadata for
    # localhost/dbpantry-pg:17", incus-compose 1.4.2, 2026-12-08). Compose keeps
    # it, so only this backend builds it first.
    if grep -qE '^patroni[0-9]*$' <<<"$(_mdb_incus_compose "$@" config --services 2>/dev/null)"; then
        "$MDB_RT_ROOT/scripts/build" pg || return
    fi
    # DNS runs in the project, on the stack's network (compose.incus.yml), so
    # lookups never cross a bridge that Docker's FORWARD DROP policy cuts. A
    # scope the project already carries wins over the file, so a project an
    # earlier up opted into the shared sidecar is moved first.
    local scope
    scope="$(_mdb_incus project get "$(_mdb_incus_project)" user.label.dns.scope 2>/dev/null || true)"
    if [[ -n "$scope" && "$scope" != project ]]; then
        _mdb_incus project set "$(_mdb_incus_project)" user.label.dns.scope=project || return
    fi
    _mdb_incus_compose "$@" up -d || return
    local budget="${MDB_WAIT_TIMEOUT:-600}" i svcs s pending
    for (( i = 0; i < budget; i += 2 )); do
        svcs="$(_mdb_be_incus_running)"
        pending=0
        for s in $svcs; do
            case "$(_mdb_be_incus_health "$s")" in
                healthy|none) ;;
                unhealthy) _mdb_rt_err "service $s is unhealthy"; return 1 ;;
                *) pending=$(( pending + 1 )) ;;
            esac
        done
        (( pending == 0 )) && [[ -n "$svcs" ]] && return 0
        sleep 2
    done
    _mdb_rt_err "timed out after ${budget}s waiting for services to become healthy"
    return 1
}

_mdb_incus_exec() {
    local tty="$1"; shift
    _mdb_svc_args "$@" || return; shift "$_MDB_SVC_SHIFT"
    local -a flags=()
    [[ "$tty" == 1 && -t 0 && -t 1 ]] || flags=(-T)
    if [[ -n "$_MDB_SVC_USER" ]]; then
        local uid
        uid="$(_mdb_incus_uid "$_MDB_SVC" "$_MDB_SVC_USER")" || return
        flags+=(-u "$uid")
    fi
    # Every profile: the service may sit in one MDB_PROFILES leaves out (a stack
    # started with up --profiles mongodb). Compose enables a targeted service's
    # profile; incus-compose loads only those it is given ("No service ...",
    # incus-compose 1.4.2, 2026-12-08).
    # -- ends incus-compose's flags, so the command's own reach it unread.
    _mdb_incus_compose --profile '*' exec ${flags[@]+"${flags[@]}"} "$_MDB_SVC" -- "$@"
}

# incus-compose exec -u takes a numeric uid only ("invalid argument "postgres"
# for "--user" flag", measured on 1.3.5), where Compose takes a name. A name is
# resolved inside the service's instance, so it is the image's own uid.
_mdb_incus_uid() {
    local svc="$1" user="$2" uid
    [[ "$user" =~ ^[0-9]+$ ]] && { printf '%s' "$user"; return; }
    uid="$(_mdb_incus exec "$(_mdb_incus_instance "$svc")" -- id -u "$user" 2>/dev/null)"
    [[ "$uid" =~ ^[0-9]+$ ]] || { _mdb_rt_err "no user '$user' in service $svc"; return 1; }
    printf '%s' "$uid"
}
_mdb_be_incus_exec()     { _mdb_incus_exec 0 "$@"; }
_mdb_be_incus_exec_tty() { _mdb_incus_exec 1 "$@"; }

_mdb_be_incus_cp() { _mdb_incus_compose --profile '*' cp "$1" "$2"; }

# Custom storage volumes of the project, in MDB_INCUS_POOL (default: default).
_mdb_be_incus_volumes() {
    _mdb_incus storage volume list "${MDB_INCUS_POOL:-default}" -f csv -c tn 2>/dev/null \
        | awk -F, '$1=="custom" {print $2}' | sort || true
}
_mdb_be_incus_volume_rm() { _mdb_incus storage volume delete "${MDB_INCUS_POOL:-default}" "$1"; }

_mdb_be_incus_image_load()   { :; }   # incus-compose pulls, or builds `build:` itself
_mdb_be_incus_secrets_sync() { :; }   # secrets/ is a bind-mounted file, as on Compose

_mdb_be_incus_info() {
    printf 'backend:   incus (MDB_BACKEND=%s) -- tested by hand, see docs/guides/incus.md\n' "$MDB_BACKEND"
    printf 'project:   %s\n' "$(_mdb_incus_project)"
    printf 'pool:      %s\n' "${MDB_INCUS_POOL:-default}"
    if command -v incus >/dev/null 2>&1; then
        printf 'incus:     %s\n' "$(incus version 2>/dev/null | head -1)"
    else
        printf 'incus:     NOT on PATH\n'
    fi
    local -a ic; read -r -a ic <<< "${MDB_INCUS_COMPOSE:-incus-compose}"
    if command -v "${ic[0]}" >/dev/null 2>&1; then
        printf 'incus-compose: %s\n' "$("${ic[@]}" version 2>/dev/null | head -1)"
    else
        printf 'incus-compose: NOT on PATH\n'
    fi
}

mdb_backend_register incus
