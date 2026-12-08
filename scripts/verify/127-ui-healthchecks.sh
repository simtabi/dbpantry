#!/usr/bin/env bash
# verify: every service in docker-compose.yml has a healthcheck, and Caddy's probes a loopback-only listener in both Caddyfiles
# tags: fast structure ui
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-013: the three UIs and Caddy had no healthcheck,
# so `compose up --wait` called them ready the moment they started and
# `dbpantry status` could not tell a crash-looping pgAdmin from a working
# one. Engines and poolers are generated with theirs (compose.engines.yml);
# this covers the hand-written services. Caddy runs with `admin off`, so its
# probe is a site of its own on 127.0.0.1, never a published port.

f=docker-compose.yml
rows="$(awk '/^services:/{s=1;next} s&&/^[^ #]/{s=0}
    s&&/^  [a-z0-9-]+:$/{if(n)print n, h; n=$1; sub(":","",n); h=0}
    s&&/^    healthcheck:/{h=1} END{if(n)print n, h}' "$f")"
total="$(grep -c . <<< "$rows")"
(( total >= 10 )) || vfail "found $total services in $f; expected at least 10, so the parse is broken"
missing="$(awk '$2==0{print "       " $1}' <<< "$rows")"
[[ -z "$missing" ]] || vfail "services in $f with no healthcheck:
$missing"

for t in config/caddy/Caddyfile.tmpl config/caddy/Caddyfile.prod.tmpl; do
    grep -qE '^http://127\.0\.0\.1:2080 \{' "$t" || vfail "$t has no loopback health site (http://127.0.0.1:2080)"
    awk '/^http:\/\/127\.0\.0\.1:2080 \{/{f=1} f&&/^\}/{exit} f' "$t" | grep -qE '^[[:space:]]+bind 127\.0\.0\.1$' \
        || vfail "$t: the health site must bind 127.0.0.1 only"
done
grep -qF 'http://127.0.0.1:2080/' "$f" || vfail "caddy's healthcheck does not probe the loopback health site"
vinfo "all $total services in $f have a healthcheck; Caddy's is a loopback-only site in both Caddyfiles"
