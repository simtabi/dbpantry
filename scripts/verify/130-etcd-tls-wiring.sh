#!/usr/bin/env bash
# verify: the HA etcd quorum is wired for TLS with client and peer certificate auth, switched by MDB_HA_ETCD_SCHEME alone, with Patroni and the certificates following it
# tags: fast structure ha
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-014: etcd, which holds Patroni's leader lock, served
# plain http with no authentication, so any container on the network could
# rewrite the lock and pick the primary. One setting now switches the whole
# quorum (client and peer URLs, every member and Patroni) to https, and
# check-env requires https under prod with the ha profile (check 26). etcd
# ignores its certificate settings on an http URL, so dev runs unchanged.

f=compose.ha.yml
anchor="$(awk '/^x-etcd: &etcd/{f=1;next} f&&/^[^ ]/{exit} f' "$f")"
[[ -n "$anchor" ]] || vfail "no x-etcd anchor in $f, so the parse is broken"
for kv in 'ETCD_CLIENT_CERT_AUTH: "true"' 'ETCD_PEER_CLIENT_CERT_AUTH: "true"' \
          'ETCD_TRUSTED_CA_FILE: /etc/etcd/tls/ca.crt' 'ETCD_PEER_TRUSTED_CA_FILE: /etc/etcd/tls/ca.crt' \
          'ETCD_CERT_FILE: /etc/etcd/tls/server.crt' 'ETCD_KEY_FILE: /etc/etcd/tls/server.key' \
          'ETCD_PEER_CERT_FILE: /etc/etcd/tls/server.crt' 'ETCD_PEER_KEY_FILE: /etc/etcd/tls/server.key'; do
    grep -qF "    $kv" <<< "$anchor" || vfail "the x-etcd anchor lacks $kv"
done
urls="$(grep -E '^ +ETCD(CTL)?_[A-Z_]*(URLS|CLUSTER|ENDPOINTS):' "$f")"
n="$(grep -c . <<< "$urls")"
(( n >= 14 )) || vfail "found $n etcd URL settings in $f; expected at least 14 (4 per member, the cluster, the healthcheck endpoints)"
plain="$(grep -E '(^|[=,: ])http://' <<< "$urls" || true)"
[[ -z "$plain" ]] || vfail "etcd URLs with a fixed http:// scheme, which MDB_HA_ETCD_SCHEME cannot switch:
$plain"
for m in 1 2 3; do
    svc="$(awk -v s="  etcd$m:" '$0==s{f=1;next} f&&/^  [a-z0-9-]+:/{exit} f' "$f")"
    grep -qF "certs/etcd/etcd$m:/etc/etcd/tls:ro" <<< "$svc" || vfail "etcd$m does not mount its own certificate (certs/etcd/etcd$m)"
done
grep -qE 'MDB_HA_ETCD_SCHEME: \$\{MDB_HA_ETCD_SCHEME:-http\}' "$f" || vfail "Patroni is not told MDB_HA_ETCD_SCHEME"

rp=images/patroni/scripts/run-patroni.sh
grep -qF 'protocol: https' "$rp" || vfail "$rp never configures Patroni's etcd3 client for https"
grep -qF '/certs/etcd/patroni/client.key' "$rp" || vfail "$rp does not stage Patroni's etcd client key"

grep -qE 'issue_etcd_member' scripts/certs || vfail "scripts/certs does not issue the etcd members' certificates"
# shellcheck disable=SC2016 # the literal text of scripts/certs
grep -qF 'issue_client patroni "$CERT_DIR/etcd/patroni"' scripts/certs || vfail "scripts/certs does not issue Patroni's etcd client certificate"
grep -qE '^MDB_HA_ETCD_SCHEME=http$' .env.example || vfail ".env.example does not document MDB_HA_ETCD_SCHEME=http"
vinfo "etcd: $n URL settings follow MDB_HA_ETCD_SCHEME; client and peer cert auth on all 3 members; Patroni and certs follow"

# Patroni copies its etcd client certificate (and the pg pair) when it starts,
# so a renewal reaches it only at its next restart; certs-renew must say so
# when an HA member runs, as it does for pg-pooler (phase 5 review, pass 2).
grep -qE 'running patroni1' scripts/certs-renew \
    || vfail "certs-renew does not tell the operator that a running Patroni keeps its previous certificates until restarted"
vinfo "certs-renew tells the operator a running Patroni needs a restart for renewed certificates"
