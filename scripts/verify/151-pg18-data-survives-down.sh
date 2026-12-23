#!/usr/bin/env bash
# verify: a stack on PostgreSQL 18 keeps its data in the named pg18 volume, so it survives make down and make up
# tags: pg versions
# phase: 2

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
need_image "$(mdb_image pg 18)"

# MDB_PG_DATA_MOUNT was documented, and check-env insisted on it, but the
# generated service mounted pg_data at PostgreSQL 17's path whatever it said.
# Check 14 mounts the volume itself with `docker run`, so nothing tested the
# stack an operator runs (2026-12-23).
scratch_stack "pg"
sed -i.bak -E 's|^MDB_PG_VERSION=.*|MDB_PG_VERSION=18|; s|^MDB_PG_DATA_MOUNT=.*|MDB_PG_DATA_MOUNT=/var/lib/postgresql|' "$SCRATCH_HOME/.env" \
    && rm -f "$SCRATCH_HOME/.env.bak"
scratch_run scripts/check-env --quiet >/dev/null 2>&1 || vfail "check-env refuses the documented PostgreSQL 18 settings"
scratch_up || vfail "make up failed on PostgreSQL 18"

sql() { scratch_exec pg psql -U postgres -tAc "$1"; }
ver="$(sql 'SHOW server_version_num')"
[[ "$ver" == 18* ]] || vfail "expected PostgreSQL 18, got $ver"
sql "CREATE TABLE marker(v text); INSERT INTO marker VALUES ('kept')" >/dev/null || vfail "could not write the marker row"

dir="$(sql 'SHOW data_directory')"
id="$(scratch_call mdb_compose ps -q pg)"
vol="$(mdb_ctr inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Destination}} {{.Name}}{{"\n"}}{{end}}{{end}}' "$id" \
    | awk -v d="$dir/" 'index(d, $1 "/") == 1 && length($1) > n { n = length($1); v = $2 } END { print v }')"
[[ "$vol" == "${SCRATCH_PROJECT}_pg18_data" ]] \
    || vfail "PostgreSQL 18 writes $dir into volume ${vol:-none}, not ${SCRATCH_PROJECT}_pg18_data"
vinfo "PostgreSQL 18's data directory is in the named pg18 volume"

scratch_run make down >/dev/null 2>&1 || vfail "make down failed"
scratch_up || vfail "make up failed the second time"
[[ "$(sql 'SELECT v FROM marker' 2>/dev/null)" == kept ]] || vfail "the row written before make down is gone"
vinfo "a row survives make down and make up on PostgreSQL 18"
