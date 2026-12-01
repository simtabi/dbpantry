#!/usr/bin/env bash
# verify: the Kubernetes restore check's command, run as its pod runs it (a throwaway server and verify-backups sharing one network namespace), restores a real pg dump and proves its rows, and fails a dump that lost them (scratch stack)
# tags: backup pg
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# design.md D-120. Check 102 proves the CronJob is rendered; this proves the
# command inside it works, without a cluster: the pod's two containers become
# two containers here, the verifier joined to the server's network namespace,
# with the same environment the template sets.

scratch_stack "pg"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg
pg_ok() { scratch_exec pg psql -U postgres -tAc 'SELECT 1' >/dev/null 2>&1; }
wait_ready 120 "scratch pg ready" pg_ok

if ! scratch_exec pg psql -U postgres -q -c "CREATE DATABASE podcheck;" >/dev/null 2>&1 \
    || ! scratch_exec pg psql -U postgres -d podcheck -q -c \
        "CREATE TABLE items(id int primary key); INSERT INTO items SELECT generate_series(1, 7);" >/dev/null 2>&1; then
    vfail "could not seed the podcheck database"
fi
scratch_run scripts/backup --engine pg --db podcheck >/dev/null 2>&1 || vfail "scripts/backup failed"
dumps="$SCRATCH_DIR/backups"
dump="$(find "$dumps" -maxdepth 1 -name 'pg_podcheck_*' ! -name '*.sha256' | sort | tail -1)"
[[ -n "$dump" ]] || vfail "no pg_podcheck dump in $dumps"

ver="$(mdb_env_get MDB_PG_VERSION "$SCRATCH_HOME/.env")"; ver="${ver:-17}"
img="$(mdb_image pg "$ver")"
need_image "$img"

work="$(mktemp -d "${TMPDIR:-/tmp}/mdb-podcheck.XXXXXX")"
add_cleanup "rm -rf '$work'"
mkdir -p "$work/verify" "$work/backups"
od -An -N24 -tx1 /dev/urandom | tr -d ' \n' > "$work/verify/password"
chmod 0644 "$work/verify/password"
srv="mdb-podcheck-$$"
add_cleanup "mdb_ctr rm -f -v '$srv' >/dev/null 2>&1 || true"

# verify DIR -- the template's verify container, over the dumps in DIR.
verify() {
    mdb_ctr run --rm --network "container:$srv" \
        -v "$SCRATCH_DIR:/tmp/mdb:ro" -v "$1:/backups:ro" -v "$work/verify:/run/verify:ro" \
        -e MDB_IN_CONTAINER=1 -e MDB_VERIFY_SERVER=local -e MDB_VERIFY_PASSWORD_FILE=/run/verify/password \
        -e MDB_BACKUP_DIR=/backups -e PGHOST=127.0.0.1 -e PGUSER=postgres \
        --entrypoint bash "$img" -c 'cd /tmp/mdb && exec bash scripts/verify-backups --engine pg' 2>&1
}
start_server() {
    mdb_ctr rm -f -v "$srv" >/dev/null 2>&1 || true
    mdb_ctr run -d --name "$srv" -e POSTGRES_PASSWORD_FILE=/run/verify/password \
        -v "$work/verify:/run/verify:ro" "$img" >/dev/null || vfail "the throwaway server did not start"
}

# 1. A good dump: rows restored and counted.
cp "$dump" "$work/backups/"
start_server
out="$(verify "$work/backups")" || vfail "the restore check failed on a good dump: $out"
[[ "$out" == *"row(s) restored and readable"* ]] || vfail "the restore check proved no rows: $out"
[[ "$out" == *"beside this check"* ]] || vfail "the restore check did not use the server beside it: $out"
vinfo "the pod's command restored the podcheck dump into the throwaway server and counted its rows"

# 2. A dump of the same table with no rows is a failure, not a pass.
scratch_exec pg psql -U postgres -d podcheck -q -c "TRUNCATE items;" >/dev/null 2>&1 || vfail "could not empty items"
rm -f "$work/backups"/*
sleep 1
scratch_run scripts/backup --engine pg --db podcheck >/dev/null 2>&1 || vfail "scripts/backup failed"
empty="$(find "$dumps" -maxdepth 1 -name 'pg_podcheck_*' ! -name '*.sha256' -newer "$dump" | sort | tail -1)"
[[ -n "$empty" ]] || vfail "no second dump"
cp "$empty" "$work/backups/"
start_server
out="$(verify "$work/backups")" && vfail "the restore check passed a dump whose table lost its rows: $out"
[[ "$out" == *"restored but no rows"* ]] || vfail "the failure does not say the rows were lost: $out"
vinfo "a dump whose table has no rows fails the check"
