#!/usr/bin/env bash
# verify: certs --trust makes a real Debian and a real Oracle Linux trust store accept the UIs' certificates, for their names only, --untrust takes it back, and --prune removes only another home's
# tags: security
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# design.md D-146. Check 92 proves which commands run, against stubs. This runs
# the distributions' own tools, in images the toolkit already builds, and asks
# what a user cares about: does an HTTPS client that is told nothing about our
# CA accept the certificate? The containers run as root, so sudo is a shim.

# shellcheck disable=SC2016  # expanded in the container
inner='
set -euo pipefail
mkdir -p /tmp/bin /tmp/home; cp /src/.env.example /tmp/home/.env; cd /tmp
printf "#!/bin/sh\n[ \"\$1\" = -n ] && shift\nexec \"\$@\"\n" > /tmp/bin/sudo; chmod +x /tmp/bin/sudo
export PATH="/tmp/bin:$PATH" MDB_HOME=/tmp/home
certs() { bash /src/scripts/certs "$@" > /tmp/out 2>&1 || { echo "certs $* failed:"; tail -5 /tmp/out; exit 1; }; }
certs
web=/tmp/home/certs/web
serve() { # NAME PORT: a server certificate for NAME from the intermediate, as Caddy issues them
    openssl req -newkey rsa:2048 -nodes -keyout "$2.key" -subj "/CN=$1" -out "$2.csr" 2>/dev/null
    openssl x509 -req -in "$2.csr" -CA $web/intermediate.crt -CAkey $web/intermediate.key -CAcreateserial \
        -extfile <(printf "subjectAltName=DNS:%s\n" "$1") -days 30 -out "$2.crt" 2>/dev/null
    openssl s_server -accept "$2" -cert "$2.crt" -key "$2.key" -cert_chain $web/intermediate.crt -www >/dev/null 2>&1 &
    for _ in $(seq 50); do curl -sk -o /dev/null --resolve "$1:$2:127.0.0.1" "https://$1:$2/" && return 0; sleep 0.2; done
    echo "no server for $1"; exit 1
}
accepts() { curl -s -o /dev/null --resolve "$1:$2:127.0.0.1" "https://$1:$2/"; }
serve adminer.db.localhost 8443; serve bank.example.com 8444
accepts adminer.db.localhost 8443 && { echo "accepted before trust"; exit 1; }
certs --trust; certs --trust
accepts adminer.db.localhost 8443 || { echo "refused after trust"; exit 1; }
accepts bank.example.com 8444 && { echo "a name outside the constraints was accepted"; exit 1; }
certs --untrust
accepts adminer.db.localhost 8443 && { echo "still accepted after untrust"; exit 1; }
# certs --prune (D-147): a CA another home left behind goes, this home keeps its own.
certs --trust
mkdir -p /tmp/old; sed "s/^COMPOSE_PROJECT_NAME=.*//" /src/.env.example > /tmp/old/.env; echo COMPOSE_PROJECT_NAME=olddemo >> /tmp/old/.env
MDB_HOME=/tmp/old certs; MDB_HOME=/tmp/old certs --trust
certs --list; grep -q "(olddemo)  (not this home)" /tmp/out || { echo "list misses the old CA:"; cat /tmp/out; exit 1; }
certs --prune --yes
certs --list; grep -q olddemo /tmp/out && { echo "the old CA is still trusted"; exit 1; }
accepts adminer.db.localhost 8443 || { echo "prune removed this home CA too"; exit 1; }
. /etc/os-release; echo "ok: $PRETTY_NAME"
'
prefix="$(mdb_image_prefix)"
seen=0
for img in "$prefix/dbpantry-pg:17" "$prefix/dbpantry-mysql:8.4"; do
    engine="${img##*dbpantry-}"; engine="${engine%%:*}"
    need_image "$img"
    name="mdb-verify-trust-$engine-$$"
    track_container "$name"
    out="$(mdb_ctr run --rm --name "$name" --user 0 --network none -v "$MDB_ROOT:/src:ro" \
        --entrypoint bash "$img" -c "$inner" 2>&1)" || vfail "$engine: $out"
    [[ "$out" == *"ok: "* ]] || vfail "$engine: the container ended without a verdict: $out"
    vinfo "${out##*ok: }: accepted after trust, for its own names only, refused after untrust; prune removed only the old CA"
    seen=$(( seen + 1 ))
done
(( seen == 2 )) || vfail "only $seen stores were tested"
