#!/usr/bin/env bash
# verify: make init-prod on a host that has not built the Caddy image yet builds it, rather than failing on the UI password hash
# tags: prod
# phase: 4
# alone: runs make in the checkout, which can rebuild build/ and the kit, and builds an image

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# Audit 2026-12-22 (F-048): init-prod hashes the UI password with
# `caddy hash-password` inside our Caddy image, and nothing built it first.
# The runbook's first step on a server is `make init-prod`, before `make up`
# builds anything, so on a fresh host it stopped with "could not compute the
# UI password hash (is docker running?)". Found by check 26 in the full run of
# 2026-12-22, which ran before any check had built the image. An image prefix
# no image exists under stands in for the fresh host.
prefix="localhost/dbpantry-verify-$$"
img="$prefix/dbpantry-caddy:dev"
add_cleanup "mdb_ctr rmi -f '$img'"
# The backup key is made in the cli image where the host has no age, and that
# image does not exist yet either. MDB_BACKUP_AGE_TOOL=image stands in for a
# host without age, so a machine that has it runs the same path (2026-12-26:
# init-prod left the key to `up`, then failed its own check-env, and `up`
# makes the key before it builds anything, so it stopped there too).
cli="$prefix/dbpantry-cli:dev"
add_cleanup "mdb_ctr rmi -f '$cli'"
! mdb_ctr image inspect "$img" >/dev/null 2>&1 || vfail "$img exists before the test"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-initprod.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
out="$(MDB_IMAGE_PREFIX="$prefix" MDB_HOME="$tmp" MDB_BACKUP_AGE_TOOL=image make init-prod ENV_FILE="$tmp/.env.prod" 2>&1)" \
    || vfail "make init-prod failed with no image built: $(tail -8 <<<"$out")"
mdb_ctr image inspect "$img" >/dev/null 2>&1 || vfail "init-prod succeeded but $img does not exist"
# shellcheck disable=SC2016  # a literal bcrypt prefix, not an expansion
grep -qE '^MDB_UI_BASIC_AUTH_HASH=\$2[aby]\$' "$tmp/.env.prod" \
    || vfail "init-prod wrote no bcrypt UI password hash"
vinfo "init-prod built $img when it was missing, and wrote the UI password hash"
mdb_ctr image inspect "$cli" >/dev/null 2>&1 || vfail "init-prod succeeded but $cli does not exist"
grep -qE '^MDB_BACKUP_AGE_RECIPIENT="?age1[a-z0-9]{58}"?$' "$tmp/.env.prod" \
    || vfail "init-prod turned backup encryption on and wrote no public key"
[[ -s "$tmp/keys/backup.age-identity" ]] || vfail "init-prod wrote no backup private key"
vinfo "with no age on the host, it built $cli and made the backup key pair"
