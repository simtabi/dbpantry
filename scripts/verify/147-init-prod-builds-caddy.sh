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
! mdb_ctr image inspect "$img" >/dev/null 2>&1 || vfail "$img exists before the test"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-initprod.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
out="$(MDB_IMAGE_PREFIX="$prefix" MDB_HOME="$tmp" make init-prod ENV_FILE="$tmp/.env.prod" 2>&1)" \
    || vfail "make init-prod failed with no Caddy image built: $(tail -4 <<<"$out")"
mdb_ctr image inspect "$img" >/dev/null 2>&1 || vfail "init-prod succeeded but $img does not exist"
# shellcheck disable=SC2016  # a literal bcrypt prefix, not an expansion
grep -qE '^MDB_UI_BASIC_AUTH_HASH=\$2[aby]\$' "$tmp/.env.prod" \
    || vfail "init-prod wrote no bcrypt UI password hash"
vinfo "init-prod built $img when it was missing, and wrote the UI password hash"
