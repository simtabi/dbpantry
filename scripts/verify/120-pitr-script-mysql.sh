#!/usr/bin/env bash
# verify: scripts/pitr itself recovers a MySQL and a MariaDB database to a binary-log coordinate on a scratch stack, with the root password never on a command line (scratch stack)
# tags: mysql mariadb pitr secrets
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Check 40 proves the engine image is ready for point-in-time recovery, but it
# replays the binary log with its own commands, so nothing ran scripts/pitr's
# MySQL path: the 2026-12-07 audit found it passing the root password as a
# -p argument (check 87 missed the form) and no check that would have noticed
# a broken replay. This drives the script the operator runs: info, then
# restore to a coordinate taken between two writes, after the database was
# dropped, and the first write must be back without the second. It covers
# both engines of the family: the 2026-12-07 audit (F-028) found it drove
# MySQL only, while MariaDB's client (mariadb), replay tool (mariadb-binlog)
# and coordinate statement differ.

scratch_stack "mysql,mariadb"
printf '\n# check 120\nMDB_MYSQL_PITR=true\nMDB_MARIADB_PITR=true\n' >> "$SCRATCH_HOME/.env"
scratch_up || vfail "make up failed in the scratch stack"

pitr_round_trip() {
    local engine="$1" client="$2" db="pitr120"
    wait_for 180 "scratch $engine healthy" scratch_healthy "$engine"
    sql() {
        scratch_exec "$engine" env MYSQL_PWD="$(cat "$SCRATCH_HOME/secrets/${engine}_root_password.txt")" \
            "$client" -uroot --protocol=socket -N -B -e "$1" 2>/dev/null | tr -d '\r'
    }
    wait_ready 120 "scratch $engine ready" sql "SELECT 1"
    [[ "$(sql 'SELECT @@log_bin')" == 1 ]] || vfail "$engine: binary logging is off; MDB_${engine^^}_PITR=true did not reach the engine"

    # info: the script's own client call (the helper that reads the password
    # in the container) must report the current coordinate.
    local info coord status target out rows stmt
    info="$(scratch_run scripts/pitr info --engine "$engine" 2>&1)" || vfail "$engine: scripts/pitr info failed:
$(printf '%s\n' "$info" | tail -8)"
    coord="$(printf '%s\n' "$info" | sed -n 's/.*current coordinate: //p' | tr -d '\r')"
    [[ "$coord" =~ ^binlog\.[0-9]+[[:space:]:]+[0-9]+ ]] || vfail "$engine: scripts/pitr info gave no coordinate:
$(printf '%s\n' "$info" | tail -8)"
    vinfo "$engine: pitr info reports the current coordinate ($coord)"

    # Write, take the coordinate, write again, then lose the database. The
    # statement was renamed differently by each engine; try them in order,
    # as scripts/pitr does.
    sql "CREATE DATABASE $db; CREATE TABLE $db.t (id INT PRIMARY KEY); INSERT INTO $db.t VALUES (1);" >/dev/null
    status=""
    for stmt in "SHOW BINARY LOG STATUS" "SHOW BINLOG STATUS" "SHOW MASTER STATUS"; do
        status="$(sql "$stmt" || true)"
        [[ -n "$status" ]] && break
    done
    target="$(printf '%s' "$status" | awk 'NR==1{print $1":"$2}')"
    [[ "$target" =~ ^binlog\.[0-9]+:[0-9]+$ ]] || vfail "$engine: could not read the binary-log coordinate ('$status')"
    sql "INSERT INTO $db.t VALUES (2); FLUSH BINARY LOGS;" >/dev/null
    sql "DROP DATABASE $db" >/dev/null
    [[ "$(sql "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='$db'")" == 0 ]] \
        || vfail "$engine: could not drop the database to simulate the loss"

    # restore: replays through the coordinate, the replay itself going
    # through the same helper on stdin, after the typed confirmation.
    out="$(printf '%s\n' "$engine" | scratch_run scripts/pitr restore --engine "$engine" --to "$target" 2>&1)" \
        || vfail "$engine: scripts/pitr restore failed:
$(printf '%s\n' "$out" | tail -8)"
    rows="$(sql "SELECT GROUP_CONCAT(id ORDER BY id) FROM $db.t")"
    [[ "$rows" == 1 ]] || vfail "$engine: after recovering to $target the table holds '$rows'; expected the first write only (1)"
    vinfo "$engine: pitr restore recovered to $target: the write before it is back, the one after it is not"

    # No client was started with the password as an argument (check 87
    # holds the source; this is the running form).
    grep -qF -- "-p$(cat "$SCRATCH_HOME/secrets/${engine}_root_password.txt")" <<<"$info$out" \
        && vfail "$engine: the root password appeared in scripts/pitr's output"
    vinfo "$engine: scripts/pitr read the root password inside the container"
}

pitr_round_trip mysql mysql
pitr_round_trip mariadb mariadb
