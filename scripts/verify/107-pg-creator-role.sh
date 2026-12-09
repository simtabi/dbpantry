#!/usr/bin/env bash
# verify: new-project --creator gives a PostgreSQL project a login that creates databases and roles and is not a superuser, reported by endpoints only when provisioned
# tags: provisioning pg structure
# phase: 6
# alone: provisions a project in the operator's running stack and writes the checkout's secrets/

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# design.md D-124. laranail/db-console-webui's live tests assert they run as a
# restricted admin -- rolsuper false, rolcreatedb and rolcreaterole true -- which
# neither the project owner (a plain LOGIN role) nor the engine's superuser is.
# `new-project --creator` adds <name>_user_creator for that, opt-in, so no
# project gains a privileged login it did not ask for.
#
# The first half needs no engine: it reads the SQL the hook sends, which
# families define the hook, and that new-project refuses --creator where it
# cannot keep the promise. The second half runs against a running pg.
cd "$MDB_ROOT" || vfail "no repository root"

# shellcheck source=../engine-lib.sh
. "$MDB_ROOT/scripts/engine-lib.sh"

# -----------------------------------------------------------------------------
# The SQL the hook sends
# -----------------------------------------------------------------------------
# shellcheck disable=SC2030 # the stub engine lives in the subshell on purpose
sql="$(
    MDB_ENGINE_NAME=pg
    engine_exec() { cat; }
    # shellcheck source=../../engines/_family/postgres.sh
    . "$MDB_ROOT/engines/_family/postgres.sh"
    hook_provision_creator shop shop_user "pw'x" </dev/null
)" || vfail "hook_provision_creator failed against a stub engine"
for want in \
    "CREATE ROLE shop_user_creator WITH LOGIN CREATEDB CREATEROLE NOSUPERUSER NOREPLICATION NOBYPASSRLS PASSWORD 'pw''x'" \
    "ALTER ROLE shop_user_creator WITH LOGIN CREATEDB CREATEROLE NOSUPERUSER NOREPLICATION NOBYPASSRLS PASSWORD 'pw''x'" \
    "GRANT CONNECT, TEMPORARY ON DATABASE shop TO shop_user_creator;"; do
    grep -qF "$want" <<<"$sql" || vfail "hook_provision_creator does not send: $want"
done
vinfo "hook_provision_creator: LOGIN CREATEDB CREATEROLE NOSUPERUSER NOREPLICATION NOBYPASSRLS, quote-escaped password, CONNECT on the database"

# Dropping a project drops the creator first, after handing what it owns to
# postgres: DROP ROLE refuses a role that still owns a database.
# The stub reads stdin for the heredocs; the first call passes its SQL with -c
# and no heredoc, so stdin must be /dev/null or the stub waits on whatever the
# harness was started from (a terminal, under `make verify`).
# shellcheck disable=SC2030,SC2031 # as above
drop="$(
    MDB_ENGINE_NAME=pg
    engine_exec() { cat 2>/dev/null; printf '%s\n' "$*"; }
    # shellcheck source=../../engines/_family/postgres.sh
    . "$MDB_ROOT/engines/_family/postgres.sh"
    hook_drop_project shop shop_user </dev/null
)" || vfail "hook_drop_project failed against a stub engine"
grep -qF "REASSIGN OWNED BY shop_user_creator TO postgres" <<<"$drop" \
    || vfail "hook_drop_project does not reassign what the creator owns before dropping it"
grep -qF "DROP ROLE shop_user_creator" <<<"$drop" \
    || vfail "hook_drop_project does not drop the creator role"
vinfo "hook_drop_project reassigns and drops shop_user_creator"

# Only the postgres family defines the hook; the positive control is pg.
with="" without=0
while IFS= read -r engine; do
    [[ -z "$engine" ]] && continue
    engine_load "$engine" || vfail "could not load the descriptor for '$engine'"
    if ( engine_load_hooks >/dev/null 2>&1 && declare -F hook_provision_creator >/dev/null ); then
        # shellcheck disable=SC2031 # engine_load set it in this shell
        with+="$MDB_ENGINE_NAME "
    else
        without=$(( without + 1 ))
    fi
done < <(engine_list)
[[ " $with" == *" pg "* ]] || vfail "pg defines no hook_provision_creator (the positive control)"
[[ "$with" == "pg " ]] || vfail "hook_provision_creator is defined outside PostgreSQL: ${with% }"
(( without >= 4 )) || vfail "only $without engine(s) without the hook were inspected; expected the other families"
vinfo "hook_provision_creator: pg only; $without other engine(s) have none"

# new-project refuses where it cannot keep the promise, before writing anything.
proj="vfycr$$"
add_cleanup "rm -f '$MDB_ROOT'/secrets/*_${proj}_user*_password.txt '$MDB_ROOT'/secrets/fixture/*_${proj}_user*_password.txt"
out="$(./scripts/new-project --name "$proj" --engine mysql --creator </dev/null 2>&1)" \
    && vfail "new-project --creator succeeded on mysql"
grep -q "PostgreSQL only" <<<"$out" || vfail "new-project --creator on mysql said: $out"
out="$(./scripts/new-project --name "$proj" --engine pg --creator --show </dev/null 2>&1)" \
    && vfail "new-project --creator --show succeeded; --show provisions nothing"
compgen -G "$MDB_ROOT/secrets/*_${proj}_user*_password.txt" >/dev/null \
    && vfail "a refused new-project --creator wrote a password file"
vinfo "new-project refuses --creator on mysql and with --show, and writes no file"

# -----------------------------------------------------------------------------
# Against a running pg
# -----------------------------------------------------------------------------
need_runtime
if ! mdb_be_running 2>/dev/null | grep -qx pg; then
    vinfo "pg is not running; skipped the live half"
    exit 0
fi
health="$(mdb_svc_health pg 2>/dev/null || true)"
[[ "$health" == healthy ]] \
    || vfail "pg is running but ${health:-of unknown health}; the live half needs a healthy engine, so read its log and restart the stack"

project_new() { ./scripts/new-project --name "$proj" --engine pg "$@" </dev/null >/dev/null 2>&1; }
psql_su() { mdb_svc_exec pg psql -U postgres -d postgres -tAc "$1" </dev/null | tr -d '\r '; }
# As the creator, over TCP with its password, read from stdin so it reaches
# no command line.
as_creator() {
    # shellcheck disable=SC2016 # expanded by the container's shell
    mdb_svc_exec pg sh -c 'PGPASSWORD="$(cat)" psql -h 127.0.0.1 -U "$1" -d postgres -v ON_ERROR_STOP=1 -tAc "$2"' \
        sh "${proj}_user_creator" "$1" < "$MDB_ROOT/secrets/pg_${proj}_user_creator_password.txt"
}
add_cleanup "CONFIRM=yes '$MDB_ROOT/scripts/project' drop --name '$proj' --engine pg </dev/null >/dev/null 2>&1 || true"

project_new || vfail "new-project failed against a running pg"
[[ -z "$(psql_su "SELECT 1 FROM pg_roles WHERE rolname = '${proj}_user_creator'")" ]] \
    || vfail "new-project without --creator made a creator role"
[[ -e "$MDB_ROOT/secrets/pg_${proj}_user_creator_password.txt" ]] \
    && vfail "new-project without --creator wrote a creator password file"
vinfo "without --creator: no role, no file"

project_new --creator || vfail "new-project --creator failed against a running pg"
[[ -s "$MDB_ROOT/secrets/pg_${proj}_user_creator_password.txt" ]] || vfail "no creator password file"
attrs="$(psql_su "SELECT rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls FROM pg_roles WHERE rolname = '${proj}_user_creator'")"
[[ "$attrs" == "t|f|t|t|f|f" ]] \
    || vfail "${proj}_user_creator: login|super|createdb|createrole|replication|bypassrls = '$attrs', want t|f|t|t|f|f"
vinfo "${proj}_user_creator: LOGIN CREATEDB CREATEROLE, not a superuser"

# Idempotent, and a re-run without the flag keeps it (its file exists).
project_new || vfail "re-running new-project on a project with a creator failed"
[[ "$(psql_su "SELECT rolcreaterole FROM pg_roles WHERE rolname = '${proj}_user_creator'")" == t ]] \
    || vfail "re-running new-project lost the creator role"

# What the role can do, and what it cannot.
db="${proj}_made"; role="${proj}_made_role"
as_creator "CREATE DATABASE ${db}" >/dev/null || vfail "the creator could not create a database"
as_creator "CREATE ROLE ${role} LOGIN" >/dev/null || vfail "the creator could not create a role"
as_creator "ALTER ROLE ${proj}_user_creator SUPERUSER" >/dev/null 2>&1 \
    && vfail "the creator made itself a superuser"
as_creator "GRANT pg_execute_server_program TO ${proj}_user_creator" >/dev/null 2>&1 \
    && vfail "the creator granted itself pg_execute_server_program"
as_creator "CREATE ROLE ${role}_su SUPERUSER" >/dev/null 2>&1 \
    && vfail "the creator created a superuser"
vinfo "the creator creates a database and a role, and cannot reach superuser"

# endpoints reports it, as role creator, with the file new-project wrote.
need_dbpantry
eps="$("$DBPANTRY_BIN" endpoints -o json --project "$proj" 2>&1)" || vfail "dbpantry endpoints failed: $eps"
grep -q '"role": *"creator"' <<<"$eps" || vfail "endpoints --project $proj reports no creator principal"
grep -q "pg_${proj}_user_creator_password.txt" <<<"$eps" || vfail "endpoints names another creator password file"
vinfo "endpoints reports the creator principal"

# Dropping the project drops the creator too, keeping the database it made.
CONFIRM=yes ./scripts/project drop --name "$proj" --engine pg </dev/null >/dev/null 2>&1 \
    || vfail "project drop failed with a creator that owns a database"
[[ -z "$(psql_su "SELECT 1 FROM pg_roles WHERE rolname = '${proj}_user_creator'")" ]] \
    || vfail "project drop left ${proj}_user_creator behind"
[[ -e "$MDB_ROOT/secrets/pg_${proj}_user_creator_password.txt" ]] \
    && vfail "project drop left the creator password file behind"
[[ "$(psql_su "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = '${db}'")" == postgres ]] \
    || vfail "the database the creator made was not handed to postgres"
psql_su "DROP DATABASE ${db}" >/dev/null; psql_su "DROP ROLE ${role}" >/dev/null
vinfo "project drop removes the creator and its file; what it made is kept, owned by postgres"
