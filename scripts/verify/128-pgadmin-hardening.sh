#!/usr/bin/env bash
# verify: pgAdmin runs with the hardening anchor on an unprivileged port that Caddy and its healthcheck use, and in server mode (its own login) under prod
# tags: fast structure ui prod
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-012. pgAdmin was the one Compose service without
# no-new-privileges and cap_drop ALL, because it bound port 80 as uid 5050
# through a file capability on its python3; and it ran in desktop mode under
# prod, where anyone past Caddy's basic auth was logged in to pgAdmin with
# no pgAdmin password. The chart already listened on 5050 in server mode
# (check 101); this brings Compose level with it.
#
# NET_BIND_SERVICE stays in cap_add although 5050 needs no capability: the
# kernel refuses to exec a binary whose file capabilities exceed the bounding
# set, and pgAdmin's python3 carries that one (check 101, 2026-12-02).

block() { awk -v s="  $2:" '$0==s{f=1;next} f&&/^  [a-z0-9-]+:/{exit} f' "$1"; }

pg="$(block docker-compose.yml pgadmin)"
[[ -n "$pg" ]] || vfail "no pgadmin service in docker-compose.yml, so the parse is broken"
grep -qxF '    <<: *hardening' <<< "$pg" || vfail "pgadmin does not use the hardening anchor (no-new-privileges, cap_drop ALL)"
grep -qE '^      PGADMIN_LISTEN_PORT: "5050"$' <<< "$pg" || vfail "pgadmin does not listen on the unprivileged port 5050"
grep -qE ':5050"$' <<< "$pg" || vfail "pgadmin's published port does not map to 5050"
grep -qF 'http://127.0.0.1:5050/misc/ping' <<< "$pg" || vfail "pgadmin's healthcheck does not probe port 5050"
grep -qE '^    cap_add: \[NET_BIND_SERVICE\]$' <<< "$pg" || vfail "pgadmin lost NET_BIND_SERVICE, which its python3's file capability needs to exec"
for t in config/caddy/Caddyfile.tmpl config/caddy/Caddyfile.prod.tmpl; do
    grep -qE 'reverse_proxy pgadmin:5050$' "$t" || vfail "$t does not proxy pgadmin:5050"
    grep -qE 'pgadmin:80$' "$t" && vfail "$t still proxies pgadmin:80"
done

prod="$(block compose.prod.yml pgadmin)"
grep -qE '^      PGADMIN_CONFIG_SERVER_MODE: "True"$' <<< "$prod" \
    || vfail "compose.prod.yml does not put pgAdmin in server mode, so anyone past basic auth is logged in to it"
vinfo "pgAdmin: hardened, on 5050 (Caddy and the healthcheck agree), server mode under prod"
