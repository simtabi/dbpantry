#!/usr/bin/env bash
# verify: make upgrade migrates MariaDB data to the next version and leaves the old volume intact, with the root password read from secrets/ inside the containers (scratch stack)
# tags: versions upgrade mariadb
# phase: 5

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Check 29 proves the PostgreSQL path of `make upgrade`; nothing ran its
# MySQL-family path, which is the one that handles a root password. That path
# put the password on the `docker run` and `docker exec` command lines, in the
# host's process list (docs/roadmap.md; design.md D-123). It now mounts
# secrets/ and reads the file inside the containers, and check 87 forbids the
# old forms. This runs that path for real: MariaDB 11.8 to 12.3, the two
# maintained versions (images/bases.tsv), in a scratch stack with its own
# secrets and volumes.

prefix="$(mdb_image_prefix)"
need_image "$prefix/dbpantry-mariadb:11.8"
need_image "$prefix/dbpantry-mariadb:12.3"

scratch_stack "mariadb"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch mariadb healthy" scratch_healthy mariadb
root_sql() {   # SQL -- as root over the socket, the password read inside the engine
    # shellcheck disable=SC2016  # expanded by the engine's sh
    scratch_exec mariadb sh -c 'MYSQL_PWD="$(cat /run/secrets/mariadb_root_password.txt)" exec mariadb -uroot --protocol=socket -N -B -e "$1"' sh "$1"
}
wait_ready 120 "scratch mariadb ready" root_sql 'SELECT 1'

# An application account too: the upgrade moves accounts separately from the
# databases now, so the account and its grant must arrive. Its password is
# made for this run (testing.md), and goes in on stdin's SQL, not an argument.
app_pw="mdb-throwaway-upg-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
out="$(root_sql "CREATE DATABASE legacy; CREATE TABLE legacy.t(v VARCHAR(20));
    CREATE USER 'legacy_user'@'%' IDENTIFIED BY '$app_pw'; GRANT SELECT ON legacy.* TO 'legacy_user'@'%';
    INSERT INTO legacy.t WITH RECURSIVE s(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM s WHERE n < 250) SELECT CONCAT('row-', n) FROM s;" 2>&1)" \
    || vfail "could not seed the legacy database: $out"
vinfo "seeded MariaDB 11.8 with 250 rows"

vol_from="${SCRATCH_PROJECT}_mariadb11.8_data"
vol_to="${SCRATCH_PROJECT}_mariadb12.3_data"
track_volume "$vol_to"
mdb_ctr volume inspect "$vol_from" >/dev/null 2>&1 || vfail "the scratch stack has no volume $vol_from"
scratch_run make down >/dev/null 2>&1 || vfail "make down failed"

upglog="$SCRATCH_DIR/upgrade.log"
scratch_run env CONFIRM=yes make upgrade ENGINE=mariadb FROM=11.8 TO=12.3 >"$upglog" 2>&1 \
    || { tail -20 "$upglog" >&2; vfail "make upgrade failed"; }
grep -q 'database(s) present on mariadb 12.3' "$upglog" || vfail "make upgrade did not report the databases on 12.3: $(tail -5 "$upglog")"
vinfo "make upgrade ENGINE=mariadb FROM=11.8 TO=12.3 completed"

# rows VOLUME VERSION -- legacy.t's row count on a server started on VOLUME.
rows() {
    local c="mdbscratch-upgchk-$$-${2//./}"
    track_container "$c"
    mdb_ctr run -d --name "$c" -e MARIADB_ROOT_PASSWORD_FILE=/run/secrets/mariadb_root_password.txt \
        -v "$SCRATCH_HOME/secrets:/run/secrets:ro" -v "$1:/var/lib/mysql" "$prefix/dbpantry-mariadb:$2" >/dev/null \
        || { printf 'start failed'; return; }
    local n=""
    for _ in $(seq 1 90); do
        # shellcheck disable=SC2016  # expanded by the container's sh
        n="$(mdb_ctr exec "$c" sh -c 'MYSQL_PWD="$(cat /run/secrets/mariadb_root_password.txt)" exec mariadb -uroot -N -B -e "SELECT count(*) FROM legacy.t"' 2>/dev/null | tr -d ' \r')" || true
        [[ "$n" =~ ^[0-9]+$ ]] && break
        sleep 2
    done
    mdb_ctr rm -f -v "$c" >/dev/null 2>&1 || true
    printf '%s' "$n"
}

n="$(rows "$vol_to" 12.3)"
[[ "$n" == 250 ]] || vfail "MariaDB 12.3 has '$n' rows after the upgrade, expected 250"
vinfo "MariaDB 12.3 has all 250 rows"

# The account came across with its password and grant, and the new server's
# own healthcheck account still works (its container reports healthy).
c="mdbscratch-upgacct-$$"
track_container "$c"
mdb_ctr run -d --name "$c" -e MARIADB_ROOT_PASSWORD_FILE=/run/secrets/mariadb_root_password.txt \
    -v "$SCRATCH_HOME/secrets:/run/secrets:ro" -v "$vol_to:/var/lib/mysql" "$prefix/dbpantry-mariadb:12.3" >/dev/null \
    || vfail "could not start MariaDB 12.3 on the upgraded volume"
login=""
for _ in $(seq 1 90); do
    # shellcheck disable=SC2016  # expanded by the container's sh
    login="$(printf '%s' "$app_pw" | mdb_ctr exec -i "$c" sh -c 'MYSQL_PWD="$(cat)" exec mariadb -ulegacy_user -h127.0.0.1 --protocol=tcp -N -B -e "SELECT count(*) FROM legacy.t"' 2>/dev/null | tr -d ' \r')" || true
    [[ "$login" == 250 ]] && break
    sleep 2
done
[[ "$login" == 250 ]] || vfail "legacy_user could not log in on 12.3 and read legacy.t after the upgrade (got '$login')"
hc=""
for _ in $(seq 1 60); do
    hc="$(mdb_ctr inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$c" 2>/dev/null)" || true
    [[ "$hc" == healthy || -z "$hc" ]] && break
    sleep 2
done
[[ "$hc" == healthy || -z "$hc" ]] || vfail "MariaDB 12.3 on the upgraded volume is not healthy ($hc): its own accounts were overwritten"
mdb_ctr rm -f -v "$c" >/dev/null 2>&1 || true
vinfo "legacy_user logs in on 12.3 with its old password and grant; the server's own accounts are intact"
n="$(rows "$vol_from" 11.8)"
[[ "$n" == 250 ]] || vfail "MariaDB 11.8 has '$n' rows after the upgrade, expected 250: rollback would lose data"
vinfo "MariaDB 11.8 is untouched: rollback is possible"
