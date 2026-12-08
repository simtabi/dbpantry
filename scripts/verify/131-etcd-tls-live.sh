#!/usr/bin/env bash
# verify: with MDB_HA_ETCD_SCHEME=https the HA stack elects a leader over TLS, and etcd refuses plain http and any client without a certificate from the toolkit CA
# tags: ha
# phase: 7

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-014. Check 130 holds the wiring; this boots it. A
# scratch stack of its own, as check 27's, with the one setting prod uses.

scratch_stack "ha"
printf '\nMDB_HA_ETCD_SCHEME=https\n' >> "$SCRATCH_HOME/.env"
[[ -s "$SCRATCH_HOME/certs/etcd/etcd1/server.crt" && -s "$SCRATCH_HOME/certs/etcd/patroni/client.key" ]] \
    || vfail "scripts/init issued no etcd certificates in the scratch home"

if ! scratch_up PROFILES=ha; then
    for s in etcd1 patroni1; do
        printf '      ----- %s -----\n' "$s" >&2
        mdb_ctr logs "${SCRATCH_PROJECT}-$s" 2>&1 | tail -25 | sed 's/^/      /' >&2 || true
    done
    vfail "make up PROFILES=ha with MDB_HA_ETCD_SCHEME=https failed (logs above)"
fi
# shellcheck disable=SC2016  # evaluated by the subshell, not here
wait_for 240 "the Patroni cluster to elect a leader over TLS" bash -c \
    '[[ -n $(cd "$SCRATCH_DIR" && env -u COMPOSE_PROJECT_NAME MDB_RT_ROOT="$SCRATCH_DIR" scripts/ha leader 2>/dev/null) ]]'
vinfo "Patroni elected $(scratch_run scripts/ha leader 2>/dev/null) with etcd over https"

etcd_image="$(awk '/^x-etcd: &etcd/{f=1} f&&/^  image:/{print $2; exit}' compose.ha.yml)"
[[ -n "$etcd_image" ]] || vfail "no etcd image in compose.ha.yml"
net="${SCRATCH_PROJECT}_net"
# etcdctl ARGS... from a container on the stack's network, with Patroni's
# client certificate mounted at /c.
ctl() {
    mdb_ctr run --rm --network "$net" -v "$SCRATCH_HOME/certs/etcd/patroni:/c:ro" \
        --entrypoint etcdctl "$etcd_image" --dial-timeout=5s --command-timeout=10s "$@" 2>&1
}
out="$(ctl --endpoints=https://etcd1:2379 --cacert=/c/ca.crt --cert=/c/client.crt --key=/c/client.key \
    member list -w simple)" || vfail "Patroni's client certificate was refused: $out"
peers="$(grep -c 'https://etcd[123]:2380' <<< "$out" || true)"
(( peers == 3 )) || vfail "expected 3 members with https peer URLs, found $peers: $out"
vinfo "Patroni's certificate is accepted; all 3 members peer over https"

if out="$(ctl --endpoints=http://etcd1:2379 endpoint health)"; then
    vfail "etcd answered plain http: $out"
fi
if out="$(ctl --endpoints=https://etcd1:2379 --cacert=/c/ca.crt endpoint health)"; then
    vfail "etcd answered a TLS client with no certificate: $out"
fi
vinfo "etcd refuses plain http and a TLS client without a certificate"
