#!/usr/bin/env bash
# verify: MySQL and MariaDB are healthy only once the real server runs, never on the entrypoint's temporary init server, in the image and in the chart, with a start period that covers a slow first boot
# tags: mysql mariadb
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Escaped bug (F-049; check 99 in the full runs of 2026-12-22 and 2026-12-23).
# On a fresh volume the official entrypoints run a temporary server for
# initdb.d, on the socket the real server uses, and then shut it down. The
# health signal was a ping on that socket, so `up` returned while the
# temporary server was running and the next command met no server at all:
# "Can't connect to local MySQL server through socket". Convergence already
# told the two apart (check 140); the health signal did not.
cd "$MDB_ROOT" || vfail "no repository root"

conv=images/_shared/mysql-family/scripts/50-converge.sh
chart=deploy/helm/dbpantry/values.yaml
budget="$(sed -nE 's/^deadline=\$\(\( SECONDS \+ ([0-9]+) \)\).*/\1/p' "$conv" | head -1)"
[[ -n "$budget" ]] || vfail "$conv no longer has a readiness deadline this check can read"

# The health signal, from the Dockerfile and from the chart.
image_health() { awk '/^HEALTHCHECK/{on=1} on{print} on && !/\\$/{exit}' "images/$1/Dockerfile"; }
chart_health() {
    awk -v e="  $1:" '$0 == e {on=1; next} on && /^  [a-z]/ {exit} on && /^    probe:/ {print; exit}' "$chart" \
        | sed -nE "s/^    probe: \['sh', '-c', '(.*)'\]$/\1/p"
}

tmp="$(mktemp -d)"
add_cleanup "rm -rf '$tmp'"
hold=25
# An init script that keeps the temporary server up, and says so.
printf '#!/bin/sh\necho INITDB-HOLDING\nsleep %s\necho INITDB-RELEASED\n' "$hold" > "$tmp/00-hold.sh"
chmod 0755 "$tmp" "$tmp/00-hold.sh"
printf '%s\n' "$TW_VERIFY" > "$tmp/pw"

check_engine() {
    local engine="$1" prefix="$2" client="$3" admin="$4" img name health cmd probe start saw_probe=0
    img="$(image_name "$engine")"
    need_image "$img"
    health="$(image_health "$engine")"
    cmd="$(tr -d '\\\n' <<< "$health" | sed -nE 's/.*[[:space:]]CMD[[:space:]]+(.*)$/\1/p')"
    probe="$(chart_health "$engine")"
    [[ -n "$cmd" ]] || vfail "could not read the $engine image's HEALTHCHECK command"
    [[ -n "$probe" ]] || vfail "could not read the chart's $engine probe"

    name="mdb-verify-health-$engine-$$"
    track_container "$name"
    mdb_ctr run -d --name "$name" -e "${prefix}_ROOT_PASSWORD_FILE=/run/secrets/pw" \
        -v "$tmp/pw:/run/secrets/pw:ro" \
        -v "$tmp/00-hold.sh:/docker-entrypoint-initdb.d/00-hold.sh:ro" \
        "$img" >/dev/null || vfail "$engine failed to start"

    holding() { mdb_ctr logs "$name" 2>&1 | grep -c INITDB-HOLDING >/dev/null; }
    released() { mdb_ctr logs "$name" 2>&1 | grep -c INITDB-RELEASED >/dev/null; }
    wait_for "$budget" "$engine's temporary server to run initdb.d" holding

    # Control: the temporary server does answer a ping on the socket, so a
    # signal that only pings is fooled here.
    mdb_ctr exec "$name" "$admin" ping -h localhost --protocol=socket >/dev/null 2>&1 \
        || vfail "$engine's temporary server does not answer on the socket, so this check proves nothing"
    for _ in 1 2 3; do
        mdb_ctr exec "$name" sh -c "$cmd" >/dev/null 2>&1 \
            && vfail "$engine's HEALTHCHECK passes on the entrypoint's temporary server"
        mdb_ctr exec "$name" sh -c "$probe" >/dev/null 2>&1 \
            && vfail "the chart's $engine probe passes on the entrypoint's temporary server"
        saw_probe=$(( saw_probe + 1 ))
    done
    released && vfail "$engine left initdb.d before the probes ended, so they may not have met the temporary server"
    vinfo "$engine: a ping reaches the temporary server; the health check and the chart's probe refuse it ($saw_probe tries)"

    # And both pass on the real one, which then takes a login.
    healthy() { mdb_ctr exec "$name" sh -c "$cmd" && mdb_ctr exec "$name" sh -c "$probe"; }
    wait_for "$budget" "$engine to become healthy" healthy
    released || vfail "$engine was healthy before initdb.d had finished"
    # shellcheck disable=SC2016  # expanded by the container's sh
    mdb_ctr exec "$name" sh -c 'MYSQL_PWD="$(cat /run/secrets/pw)" exec "$1" -uroot --protocol=socket -N -B -e "SELECT 1"' sh "$client" >/dev/null 2>&1 \
        || vfail "$engine refused a login right after it became healthy"
    vinfo "$engine: healthy on the real server, which takes a login at once"

    # Healthy now comes later on a first boot than it did, so the start period
    # must cover all of what startup may take, as pg's does (check 134).
    start="$(sed -nE 's/.*--start-period=([0-9]+)s.*/\1/p' <<< "$health")"
    [[ "$start" =~ ^[0-9]+$ ]] || vfail "the $engine HEALTHCHECK has no --start-period in seconds: $health"
    (( start >= budget )) \
        || vfail "the $engine HEALTHCHECK start period is ${start}s, shorter than convergence's ${budget}s readiness deadline: a slow first boot reads as unhealthy"
    vinfo "$engine: start period ${start}s covers the ${budget}s readiness deadline"
}

check_engine mysql MYSQL mysql mysqladmin
check_engine mariadb MARIADB mariadb mariadb-admin
