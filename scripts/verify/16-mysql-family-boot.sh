#!/usr/bin/env bash
# verify: MySQL and MariaDB boot standalone, configured, and run concurrently
# tags: mysql mariadb standalone
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# SPEC section 18: "Both MySQL and MariaDB run concurrently". They use the same
# internal port, so this also proves the port-mapping contract in section 7.
#
# design.md D-17: these two images do NOT share a base OS (MySQL is Oracle
# Linux 9, MariaDB is Ubuntu 24.04), so each is checked on its own terms.

check_engine() {
    local engine="$1" pw_env="$2" client="$3" img name
    img="$(image_name "$engine")"
    need_image "$img"

    name="mdb-verify-$engine-$$"
    track_container "$name"

    mdb_ctr run -d --name "$name" -e "$pw_env=${TW_VERIFY}" "$img" >/dev/null \
        || vfail "$engine failed to start with only $pw_env set"

    # The image's own health signal, for as long as startup may take: a login
    # over the socket also succeeds on the temporary init server (check 149).
    wait_for 300 "$engine's real server" mdb_ctr exec "$name" /usr/local/lib/mdb/healthy.sh
    mdb_ctr exec "$name" "$client" -uroot -p"${TW_VERIFY}" -e "SELECT 1" >/dev/null 2>&1 \
        || vfail "$engine refused root right after it became healthy"

    # Baked defaults from SPEC section 6 must actually be in effect.
    local charset collation sql_mode
    charset="$(mdb_ctr exec "$name" "$client" -uroot -p"${TW_VERIFY}" -N -B \
        -e "SELECT @@character_set_server" 2>/dev/null | tr -d ' \r')"
    [[ "$charset" == "utf8mb4" ]] || vfail "$engine character_set_server is '$charset', expected utf8mb4"

    collation="$(mdb_ctr exec "$name" "$client" -uroot -p"${TW_VERIFY}" -N -B \
        -e "SELECT @@collation_server" 2>/dev/null | tr -d ' \r')"
    [[ "$collation" == utf8mb4_unicode_ci* ]] \
        || vfail "$engine collation_server is '$collation', expected utf8mb4_unicode_ci"

    sql_mode="$(mdb_ctr exec "$name" "$client" -uroot -p"${TW_VERIFY}" -N -B \
        -e "SELECT @@sql_mode" 2>/dev/null | tr -d ' \r')"
    [[ -n "$sql_mode" ]] || vfail "$engine has an empty sql_mode; SPEC section 6 requires it explicit"

    vinfo "$engine: utf8mb4 / $collation, sql_mode set"

    # The error log is the container's output (check 115): `log_error =
    # stderr` once sent it to ./stderr.err in the data directory, where no
    # one reading the container's logs saw it (design.md D-131).
    # Polled: SELECT 1 can already succeed against the entrypoint's
    # temporary init server, before the final server prints its own line.
    # The output is captured whole before it is searched: under pipefail,
    # `logs | grep -q` fails when grep exits on the first match and the logs
    # command takes SIGPIPE, which read a found line as missing.
    local i=0 out
    until out="$(mdb_ctr logs "$name" 2>&1)" && [[ "$out" == *'ready for connections'* ]]; do
        (( ++i <= 60 )) || vfail "$engine's container output has no 'ready for connections' after 60s; its error log is going to a file"
        sleep 1
    done
    # Only stderr.err is the defect. The official entrypoint's temporary init
    # server runs with --daemonize and may write <hostname>.err once, on first
    # initialisation (seen on Incus); the running server logs to the output.
    mdb_ctr exec "$name" test -e /var/lib/mysql/stderr.err \
        && vfail "$engine wrote its error log to /var/lib/mysql/stderr.err: log_error is set again"

    # The baked tool suite (SPEC 6.1).
    local tool
    for tool in zstd rclone; do
        mdb_ctr exec "$name" sh -c "command -v $tool" >/dev/null 2>&1 \
            || vfail "$engine image is missing $tool"
    done

    # Returned through a global rather than stdout: vinfo writes to stdout too,
    # so command substitution would capture the whole running commentary along
    # with the container name.
    CHECKED_CONTAINER="$name"
}

CHECKED_CONTAINER=""
check_engine mysql MYSQL_ROOT_PASSWORD mysql
mysql_c="$CHECKED_CONTAINER"
check_engine mariadb MARIADB_ROOT_PASSWORD mariadb
mariadb_c="$CHECKED_CONTAINER"

# Both must be alive at the same time.
mdb_ctr exec "$mysql_c" mysql -uroot -p"${TW_VERIFY}" -e "SELECT 1" >/dev/null 2>&1 \
    || vfail "MySQL stopped responding once MariaDB was up"
mdb_ctr exec "$mariadb_c" mariadb -uroot -p"${TW_VERIFY}" -e "SELECT 1" >/dev/null 2>&1 \
    || vfail "MariaDB stopped responding once MySQL was up"

vinfo "MySQL and MariaDB run concurrently"
