#!/usr/bin/env bash
# verify: verify-backups reports a restore that failed as a failed restore with its error, never as an empty database (scratch stack, pg)
# tags: backup pg
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# docs/roadmap.md, "Report a failed restore in verify-backups" (design.md
# D-123). The restore's exit status and errors were discarded (`|| true`), so a
# dump that could not be restored was read as "the source database was empty;
# nothing proven": one line among others, saying nothing about why. Check 93
# met it once on 2026-12-01. Here a real dump is truncated, as an interrupted
# copy or upload leaves it, and verify-backups must say the restore failed and
# show the error.

scratch_stack "pg"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg
pg_ok() { scratch_exec pg psql -U postgres -tAc 'SELECT 1' >/dev/null 2>&1; }
wait_ready 120 "scratch pg ready" pg_ok

if ! scratch_exec pg psql -U postgres -q -c "CREATE DATABASE restorecheck;" >/dev/null 2>&1 \
    || ! scratch_exec pg psql -U postgres -d restorecheck -q -c \
        "CREATE TABLE items(id int primary key, note text); INSERT INTO items SELECT g, repeat('x', 200) FROM generate_series(1, 5000) g;" >/dev/null 2>&1; then
    vfail "could not seed the restorecheck database"
fi
scratch_run scripts/backup --engine pg --db restorecheck >/dev/null 2>&1 || vfail "scripts/backup failed"
dumps="$SCRATCH_DIR/backups"
dump="$(find "$dumps" -maxdepth 1 -name 'pg_restorecheck_*' ! -name '*.sha256' | sort | tail -1)"
[[ -n "$dump" ]] || vfail "no pg_restorecheck dump in $dumps"

# Only this dump in the directory verify-backups reads, so its result is this
# dump's result.
only="$SCRATCH_DIR/verify-only"
mkdir -p "$only"
vb() { scratch_run env MDB_BACKUP_DIR="$only" scripts/verify-backups 2>&1; }

# 1. The intact dump verifies: the check below is about the restore, not setup.
cp "$dump" "$only/"
out="$(vb)" || vfail "verify-backups failed on the intact dump: $out"
[[ "$out" == *"row(s) restored and readable"* ]] || vfail "the intact dump proved no rows: $out"
vinfo "the intact dump restores and proves its rows"

# 2. The same dump cut in half: the restore fails, and verify-backups says so.
rm -f "$only"/*
size="$(wc -c < "$dump" | tr -d ' ')"
head -c $(( size / 2 )) "$dump" > "$only/$(basename "$dump")"
out="$(vb)" && vfail "verify-backups passed a truncated dump: $out"
[[ "$out" == *"restore failed"* ]] \
    || vfail "a truncated dump was not reported as a failed restore: $out"
[[ "$out" == *"was empty; nothing proven"* ]] \
    && vfail "a failed restore was reported as an empty database: $out"
grep -qE 'pg_restore|zstd' <<<"$out" \
    || vfail "the failed restore's own error is not shown: $out"
vinfo "a truncated dump is a failed restore, with the restore's error, not an empty database"
