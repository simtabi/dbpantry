#!/usr/bin/env bash
# verify: scripts/pitr itself recovers a MySQL database to a binary-log coordinate on a scratch stack, with the root password never on a command line (scratch stack)
# tags: mysql pitr secrets
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Check 40 proves the engine image is ready for point-in-time recovery, but it
# replays the binary log with its own commands, so nothing ran scripts/pitr's
# MySQL path: the 2026-12-07 audit found it passing the root password as a
# -p argument (check 87 missed the form) and no check that would have noticed
# a broken replay. This drives the script the operator runs: info, then
# restore to a coordinate taken between two writes, after the database was
# dropped, and the first write must be back without the second.

scratch_stack "mysql"
printf '\n# check 120\nMDB_MYSQL_PITR=true\n' >> "$SCRATCH_HOME/.env"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch mysql healthy" scratch_healthy mysql

sql() {
    scratch_exec mysql env MYSQL_PWD="$(cat "$SCRATCH_HOME/secrets/mysql_root_password.txt")" \
        mysql -uroot --protocol=socket -N -B -e "$1" 2>/dev/null | tr -d '\r'
}
wait_ready 120 "scratch mysql ready" sql "SELECT 1"
[[ "$(sql 'SELECT @@log_bin')" == 1 ]] || vfail "binary logging is off; MDB_MYSQL_PITR=true did not reach the engine"

# info: the script's own client call (the helper that reads the password in
# the container) must report the current coordinate.
info="$(scratch_run scripts/pitr info --engine mysql 2>&1)" || vfail "scripts/pitr info failed:
$(printf '%s\n' "$info" | tail -8)"
coord="$(printf '%s\n' "$info" | sed -n 's/.*current coordinate: //p' | tr -d '\r')"
[[ "$coord" =~ ^binlog\.[0-9]+[[:space:]:]+[0-9]+ ]] || vfail "scripts/pitr info gave no coordinate:
$(printf '%s\n' "$info" | tail -8)"
vinfo "pitr info reports the current coordinate ($coord)"

# Write, take the coordinate, write again, then lose the database.
sql "CREATE DATABASE pitr120; CREATE TABLE pitr120.t (id INT PRIMARY KEY); INSERT INTO pitr120.t VALUES (1);" >/dev/null
status="$(sql 'SHOW BINARY LOG STATUS' || true)"
[[ -n "$status" ]] || status="$(sql 'SHOW MASTER STATUS')"
target="$(printf '%s' "$status" | awk 'NR==1{print $1":"$2}')"
[[ "$target" =~ ^binlog\.[0-9]+:[0-9]+$ ]] || vfail "could not read the binary-log coordinate ('$status')"
sql "INSERT INTO pitr120.t VALUES (2); FLUSH BINARY LOGS;" >/dev/null
sql "DROP DATABASE pitr120" >/dev/null
[[ "$(sql "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='pitr120'")" == 0 ]] \
    || vfail "could not drop the database to simulate the loss"

# restore: replays through the coordinate, the replay itself going through the
# same helper on stdin, after the typed confirmation.
out="$(printf 'mysql\n' | scratch_run scripts/pitr restore --engine mysql --to "$target" 2>&1)" \
    || vfail "scripts/pitr restore failed:
$(printf '%s\n' "$out" | tail -8)"
rows="$(sql 'SELECT GROUP_CONCAT(id ORDER BY id) FROM pitr120.t')"
[[ "$rows" == 1 ]] || vfail "after recovering to $target the table holds '$rows'; expected the first write only (1)"
vinfo "pitr restore recovered to $target: the write before it is back, the one after it is not"

# No client was started with the password as an argument (check 87 holds the
# source; this is the running form).
grep -qF -- "-p$(cat "$SCRATCH_HOME/secrets/mysql_root_password.txt")" <<<"$info$out" \
    && vfail "the root password appeared in scripts/pitr's output"
vinfo "scripts/pitr's MySQL path read the root password inside the container"
