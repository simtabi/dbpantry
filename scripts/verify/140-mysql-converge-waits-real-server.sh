#!/usr/bin/env bash
# verify: MySQL and MariaDB convergence waits for the real server, never the entrypoint's temporary init server, which answers on the same socket with networking off (the script's own readiness loop, stubbed client, no container)
# tags: fast mysql mariadb
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug's twin (full verify, OrbStack, 2026-12-09): pg's convergence
# took the entrypoint's socket-only init server for the real one, ran psql
# against it while it shut down and exited with no marker, so check 15's pg
# stayed unhealthy (check 138). The official MySQL and MariaDB entrypoints do
# the same: docker_temp_server_start runs "--skip-networking --socket=$SOCKET",
# the socket the real server uses, and its root password is set before
# initdb.d runs. A loop that only asks "SELECT 1" as root over the socket
# passes against that server. The real one runs with networking on, so the
# loop must wait for @@skip_networking = 0.
cd "$MDB_ROOT" || vfail "no repository root"

conv=images/_shared/mysql-family/scripts/50-converge.sh
[[ -f "$conv" ]] || vfail "missing $conv"

work="$(mktemp -d "${TMPDIR:-/tmp}/mdb140.XXXXXX")"
add_cleanup "rm -rf '$work'"
mkdir -p "$work/run"

# The readiness loop, from its deadline to its `done`, with the deadline
# shortened and the marker moved; each substitution must match.
loop="$(awk '/^deadline=\$\(\( SECONDS \+ 300 \)\)/{on=1} on{print} on && /^done$/{exit}' "$conv")"
[[ -n "$loop" ]] || vfail "$conv has no readiness loop starting 'deadline=\$(( SECONDS + 300 ))'"
loop="${loop//SECONDS + 300/SECONDS + 3}"
loop="${loop//\/run\/mdb/$work/run}"
loop="${loop//sleep 2/sleep 1}"
[[ "$loop" == *"SECONDS + 3"* && "$loop" == *"$work/run"* ]] || vfail "$conv's readiness loop changed shape: could not shorten it"

# A client that is the init server (STUB=init: logs in, networking off) or the
# real one (STUB=real: networking on). Any query but @@skip_networking succeeds.
cat > "$work/client" <<'EOF'
#!/bin/bash
case "$*" in
    *skip_networking*) [[ "$STUB" == init ]] && echo 1 || echo 0 ;;
    *) : ;;
esac
exit 0
EOF
chmod +x "$work/client"

run_loop() {
    STUB="$1" MDB_CLIENT="$work/client" root_pw=unused bash -c '
        stage() { printf "%s\n" "$*"; }
        '"$loop"'
        echo LOOP-ENDED' 2>&1
}

rm -f "$work/run/converge-failed"
out="$(with_timeout 20 run_loop init)" || true
[[ -f "$work/run/converge-failed" ]] \
    || vfail "against the init server (networking off) the readiness loop went on as if the real server were up: $(tail -2 <<< "$out" | tr '\n' '|')"
vinfo "the init server, answering on the socket with networking off, is not taken for the real server"

rm -f "$work/run/converge-failed"
out="$(with_timeout 20 run_loop real)" || true
[[ "$out" == *LOOP-ENDED* && ! -f "$work/run/converge-failed" ]] \
    || vfail "against the real server the readiness loop did not end ready: $(tail -2 <<< "$out" | tr '\n' '|')"
vinfo "the real server (networking on) ends the wait at once"
