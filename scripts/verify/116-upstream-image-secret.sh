#!/usr/bin/env bash
# verify: an engine that runs its upstream image reads its root password from a file it can open as its own user (0644, mounted as a Compose secret), and an older 0600 file is healed on up (scratch home, nothing booted)
# tags: mongodb secrets incus fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# dbpantry's own images read their secrets as root and then drop to the
# engine's user. An engine that runs its upstream image (MDB_ENGINE_PUBLISH=
# reference: MongoDB) does not: the official mongo entrypoint drops to uid 999
# before it reads MONGO_INITDB_ROOT_PASSWORD_FILE, from a 0600 file in a 0700
# secrets/ owned by the operator. On Incus MongoDB stopped with "Permission
# denied" (2026-12-02, design.md D-131); Docker on a Linux host fails the same
# way, and Docker Desktop and OrbStack hid it by ignoring the permissions.
# pgAdmin's fix applies: the file 0644, mounted on its own as a Compose secret,
# so the 0700 directory is never traversed.

cd "$MDB_ROOT" || exit 1
scratch_stack "pg"

# The engines that run an upstream image, from the descriptors.
# shellcheck disable=SC2016  # expanded by the inner bash
upstream="$(bash -c '. scripts/engine-lib.sh; for e in $(engine_list); do (engine_load "$e" >/dev/null 2>&1 && engine_implemented && [ "${MDB_ENGINE_PUBLISH:-derive}" = reference ] && printf "%s %s %s\n" "$e" "$MDB_ENGINE_ROOT_SECRET" "$MDB_ENGINE_ROOT_PW_ENV") || true; done')"
[[ -n "$upstream" ]] || vfail "no implemented engine runs an upstream image; this check would inspect nothing"
compose="$SCRATCH_HOME/compose.engines.yml"
[[ -s "$compose" ]] || vfail "the scratch home has no generated compose.engines.yml"

n=0
while read -r eng secret envvar; do
    n=$(( n + 1 ))
    f="$SCRATCH_HOME/secrets/$secret"
    [[ "$(stat -f '%Lp' "$f" 2>/dev/null || stat -c '%a' "$f")" == 644 ]] \
        || vfail "init wrote $secret with mode $(stat -f '%Lp' "$f" 2>/dev/null || stat -c '%a' "$f"); $eng's upstream image reads it as its own user"
    svc="$(awk -v s="  $eng:" '$0==s{f=1;next} f&&/^  [a-z0-9-]+:$/{exit} f' "$compose")"
    printf '%s\n' "$svc" | grep -qE "^      $envvar: /run/mdb-secrets/$secret$" \
        || vfail "$eng's $envvar does not point at its own secret mount: $(printf '%s\n' "$svc" | grep "$envvar")"
    printf '%s\n' "$svc" | grep -A1 -E "^      - source: ${eng}_root_password$" | grep -qE "target: /run/mdb-secrets/$secret$" \
        || vfail "$eng's root password is not mounted as a Compose secret at /run/mdb-secrets/$secret"
    # Compose's default mode for a secret is 0400. Docker bind-mounts the file
    # as it is (0644), but incus-compose 1.4.2 writes it into the instance
    # owned by root at that mode, so mongod's uid 999 was refused it
    # (2026-12-02, design.md D-131). The mode is therefore stated.
    printf '%s\n' "$svc" | grep -A2 -E "^      - source: ${eng}_root_password$" | grep -qE "^        mode: 0444$" \
        || vfail "$eng's root password secret does not set mode: 0444, so incus-compose writes it 0400 and root-owned"
    awk '/^secrets:$/{s=1;next} s&&/^[a-z]/{s=0} s' "$compose" | grep -A1 -E "^  ${eng}_root_password:$" \
        | grep -qF "file: \${MDB_HOME:-.}/secrets/$secret" \
        || vfail "compose.engines.yml declares no secret ${eng}_root_password from secrets/$secret"
    # An older home keeps 0600 (init never runs twice): render-config heals it.
    chmod 0600 "$f"
    scratch_run scripts/render-config >/dev/null 2>&1 || vfail "render-config failed in the scratch home"
    [[ "$(stat -f '%Lp' "$f" 2>/dev/null || stat -c '%a' "$f")" == 644 ]] || vfail "render-config did not heal $secret back to 0644"
    # shellcheck disable=SC2016  # expanded by the inner bash
    [[ "$(scratch_run bash -c '. scripts/secrets-lib.sh && mdb_secret_mode "$1"' x "$secret")" == 0644 ]] \
        || vfail "secrets-lib would rewrite $secret as 0600 on rotation or pull"
done <<<"$upstream"
(( n >= 1 )) || vfail "inspected no upstream engine"

# A derived engine keeps the 0600 file behind the 0700 directory.
[[ "$(stat -f '%Lp' "$SCRATCH_HOME/secrets/pg_superuser_password.txt" 2>/dev/null || stat -c '%a' "$SCRATCH_HOME/secrets/pg_superuser_password.txt")" == 600 ]] \
    || vfail "pg's root password, which its own image reads as root, is no longer 0600"
vinfo "$n upstream engine(s) read their root password from a 0644 file mounted as a Compose secret; render-config heals an older 0600; derived engines keep 0600"
