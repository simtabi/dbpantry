#!/usr/bin/env bash
# verify: up refuses to take over a Compose project that another home is running
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (full verify, 2026-12-09): project mdb's pg was running with its
# secrets, certs and config mounted from /tmp/mdb-live while the checkout's .env
# named the same project. Its secrets directory was empty, so pg crash-looped
# on "/run/secrets/pg_superuser_password.txt: No such file", and checks 34 and
# 107 failed against it until `make down && make up` from the checkout. Two
# homes that share a project name share its containers and volumes: whichever
# runs `up` last recreates the other's containers on its own mounts. `up` now
# reads where the project's running containers mount /run/secrets from and
# refuses when that is not this home's secrets directory.
#
# Driven with stubbed runtime calls, so it needs no container engine: one
# container mounting this home's secrets, one mounting another's, and none.
cd "$MDB_ROOT" || vfail "no repository root"

grep -qE '^mdb_project_other_home\(\)' scripts/runtime-lib.sh \
    || vfail "scripts/runtime-lib.sh has no mdb_project_other_home"
up_body="$(awk '/^_mdb_be_compose_up\(\)/{on=1} on{print} on && /^}/{exit}' scripts/backends/compose.sh)"
[[ "$up_body" == *mdb_project_other_home* ]] \
    || vfail "the compose backend's up does not check for a project run from another home"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-v137.XXXXXX")" || vfail "mktemp failed"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/home/secrets" "$tmp/other/secrets"
other_real="$(cd "$tmp/other" && pwd -P)"   # reported resolved (/tmp is /private/tmp on macOS)

probe() {   # $1: the /run/secrets source the stub container reports ("" = no container)
    MDB_HOME="$tmp/home" STUB_SRC="$1" bash -c '
        . "$1/scripts/runtime-lib.sh"
        mdb_runtime_init() { return 0; }
        mdb_compose() { [[ -n "$STUB_SRC" ]] && printf "c1\n"; return 0; }
        mdb_ctr() { printf "%s\n" "$STUB_SRC"; }
        mdb_project_other_home
    ' probe "$MDB_ROOT"
}

out="$(probe "$tmp/other/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ "$out" == "$other_real" ]] || vfail "a container mounting another home's secrets was not reported (got '$out', want '$other_real')"
vinfo "another home's container is reported: ${out##*/}"

out="$(probe "$tmp/home/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "this home's own container was reported as another home's: '$out'"
out="$(probe "")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "a project with no containers was reported as run from '$out'"
vinfo "this home's own containers, and none, are not"
