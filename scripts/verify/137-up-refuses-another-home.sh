#!/usr/bin/env bash
# verify: up refuses to take over a Compose project another existing home runs, recognises this home's own containers under the engine's translated paths, and takes over, saying so, a project whose home has been deleted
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

probe() {   # $1: the /run/secrets source the stub container reports ("" = no container); stderr to $tmp/err
    MDB_HOME="$tmp/home" STUB_SRC="$1" bash -c '
        . "$1/scripts/runtime-lib.sh"
        mdb_runtime_init() { return 0; }
        mdb_compose() { [[ -n "$STUB_SRC" ]] && printf "c1\n"; return 0; }
        mdb_ctr() { printf "%s\n" "$STUB_SRC"; }
        mdb_project_other_home
    ' probe "$MDB_ROOT" 2>"$tmp/err"
}

out="$(probe "$tmp/other/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ "$out" == "$other_real" ]] || vfail "a container mounting another home's secrets was not reported (got '$out', want '$other_real')"
vinfo "another home's container is reported: ${out##*/}"

out="$(probe "$tmp/home/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "this home's own container was reported as another home's: '$out'"
out="$(probe "")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "a project with no containers was reported as run from '$out'"
vinfo "this home's own containers, and none, are not"

# Review of PR 64 (2026-12-09). A home deleted without `down` leaves its
# containers behind, mounting a secrets directory that no longer exists. Those
# containers were reported as another home's, and `up` refused with "run down
# from that home first", which cannot be done. Its containers are now taken
# over, as Compose would recreate them anyway, and `up` says so.
out="$(probe "$tmp/deleted/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "a container whose home no longer exists blocked up as another home's: '$out'"
grep -q 'no longer exists' "$tmp/err" || vfail "taking over a deleted home's project was not reported: $(cat "$tmp/err")"
grep -qF "$tmp/deleted" "$tmp/err" || vfail "the notice does not name the deleted home: $(cat "$tmp/err")"
vinfo "a deleted home's containers are taken over, with a notice naming it"

# Docker Desktop for Mac reports a bind mount's source under /host_mnt. This
# home's own containers must still read as this home's, and another existing
# home's as that home.
home_real="$(cd "$tmp/home" && pwd -P)"
out="$(probe "/host_mnt$home_real/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ -z "$out" ]] || vfail "this home's container, reported under /host_mnt, was taken for another home's: '$out'"
out="$(probe "/host_mnt$other_real/secrets")" || vfail "mdb_project_other_home failed: $out"
[[ "$out" == "$other_real" ]] || vfail "another home's container, reported under /host_mnt, was not reported as $other_real (got '$out')"
vinfo "sources under Docker Desktop's /host_mnt resolve to the host path"
