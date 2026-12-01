#!/usr/bin/env bash
# verify: an engine certificate near expiry is renewed by dbpantry watch and by certs --heal, from the same CA and served without a restart; with MDB_CERT_AUTO_RENEW=false it is only alerted
# tags: tls certs pg
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
need_dbpantry

# Production readiness phase 4 (.claude/design/dbpantry/prod-ready, design.md
# D-116). Engine certificates last MDB_CERT_DAYS (825) and were renewed only
# by hand: certs --heal on `up` re-issued them when a SAN was missing, never
# when they were about to expire, and `dbpantry watch` could only warn. Now
# both renew a certificate within MDB_CERT_RENEW_DAYS (30) of expiry through
# certs-renew, which keeps the CA and reloads each engine live.
need_image "$(image_name pg)"

scratch_stack "pg"
home="$SCRATCH_HOME"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg
crt="$home/certs/pg/server.crt"
started() { mdb_ctr inspect -f '{{.State.StartedAt}}' "$(scratch_call mdb_compose ps -q pg | head -1)"; }
t0="$(started)"

# shorten -- re-issue pg's certificate from the home's CA with 10 days left,
# and have PostgreSQL serve it.
shorten() {
    openssl req -newkey rsa:2048 -nodes -subj "/CN=pg" \
        -keyout "$home/certs/pg/server.key" -out "$home/certs/pg/server.csr" 2>/dev/null
    openssl x509 -req -in "$home/certs/pg/server.csr" -CA "$home/certs/ca.crt" -CAkey "$home/certs/ca.key" \
        -CAcreateserial -days 10 -extfile <(printf 'subjectAltName=DNS:pg,DNS:localhost,DNS:pgbouncer,DNS:pg-pooler,DNS:postgres,DNS:haproxy\nextendedKeyUsage=serverAuth\n') \
        -out "$crt" 2>/dev/null
    rm -f "$home/certs/pg/server.csr"
    chmod 0600 "$home/certs/pg/server.key"
    # As certs-renew does: the engine copies the mounted pair into place
    # (30-certs.sh), then re-reads it.
    scratch_exec pg /usr/local/lib/mdb/30-certs.sh >/dev/null 2>&1 || true
    scratch_exec pg psql -U postgres -tAc 'SELECT pg_reload_conf()' >/dev/null 2>&1
    if openssl x509 -in "$crt" -noout -checkend $(( 30 * 86400 )) >/dev/null 2>&1; then
        vfail "the test certificate is not near expiry"
    fi
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//'; }
# served -- the fingerprint of the certificate PostgreSQL presents now.
served() {
    scratch_exec pg sh -c 'openssl s_client -connect 127.0.0.1:5432 -starttls postgres </dev/null 2>/dev/null | openssl x509 -noout -fingerprint -sha256' \
        | sed 's/.*=//' | tr -d '\r'
}
watch_run() { scratch_run env MDB_ALERT_DISK_MIN_FREE_PCT=0 "$@" "$DBPANTRY_BIN" watch --plain 2>&1; }

# 1. Auto-renewal off: watch alerts and changes nothing.
shorten
short="$(fp "$crt")"
[[ "$(served)" == "$short" ]] || vfail "PostgreSQL does not serve the shortened certificate (test setup)"
rc=0; out="$(watch_run MDB_CERT_AUTO_RENEW=false)" || rc=$?
(( rc == 1 )) || vfail "watch exited $rc with an expiring certificate and auto-renewal off: $(tail -4 <<< "$out")"
[[ "$out" == *cert.expiring*certs/pg/server.crt* ]] || vfail "watch raised no cert.expiring for certs/pg/server.crt: $(tail -4 <<< "$out")"
[[ "$(fp "$crt")" == "$short" ]] || vfail "watch renewed the certificate with MDB_CERT_AUTO_RENEW=false"
vinfo "auto-renewal off: watch raises cert.expiring and changes nothing"

# 2. Default: watch renews it from the same CA, PostgreSQL serves the new one
# without a restart, and nothing is left to alert.
rc=0; out="$(watch_run)" || rc=$?
(( rc == 0 )) || vfail "watch exited $rc after renewing: $(tail -6 <<< "$out")"
[[ "$(fp "$crt")" != "$short" ]] || vfail "watch did not renew the expiring certificate"
openssl x509 -in "$crt" -noout -checkend $(( 700 * 86400 )) >/dev/null 2>&1 \
    || vfail "the renewed certificate is not valid for MDB_CERT_DAYS"
openssl verify -CAfile "$home/certs/ca.crt" "$crt" >/dev/null 2>&1 || vfail "the renewed certificate is not from the home's CA"
[[ "$(served)" == "$(fp "$crt")" ]] || vfail "PostgreSQL does not serve the renewed certificate"
[[ "$(started)" == "$t0" ]] || vfail "renewal restarted PostgreSQL"
vinfo "watch renewed it from the same CA; PostgreSQL serves it with no restart"

# 3. certs --heal, which up runs, renews an expiring certificate too.
shorten
short="$(fp "$crt")"
scratch_run scripts/certs --heal >/dev/null 2>&1 || vfail "certs --heal failed"
[[ "$(fp "$crt")" != "$short" ]] || vfail "certs --heal did not renew the expiring certificate"
[[ "$(served)" == "$(fp "$crt")" ]] || vfail "PostgreSQL does not serve the certificate certs --heal renewed"
vinfo "certs --heal (dbpantry up) renews an expiring certificate as well"
