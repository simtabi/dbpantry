#!/usr/bin/env bash
# verify: a harness run first removes what the checks of a killed run left (their projects, containers, volumes, networks and scratch trees), and never a running check's or anything without a test name
# tags: structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# A trap cannot run when the machine restarts or the app that owns the terminal
# kills everything in it: 2026-12-23 left eight containers, eight volumes and
# four networks, still using the CPU the next run needed.
grep -q '^sweep_dead_checks' scripts/verify/run.sh || vfail "run.sh does not sweep what a killed run left"
[[ -s "$MDB_ROOT/run/verify-live/$$" ]] || vfail "a check does not record itself in run/verify-live"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-sweep.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir "$tmp/live"
sleep 0 & dead=$!; wait "$dead"
alive="$$"; proj="mdbscratchdead$dead"; keep="mdb-keep-$$-$dead"
add_cleanup "mdb_ctr network rm mdb-verify-sweep-$dead ${proj}_net; mdb_ctr volume rm -f mdb-verify-sweep-$dead ${proj}_data mdb-verify-sweep-$alive"
add_cleanup "mdb_ctr volume rm -f $keep"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mdb-scratch.XXXXXX")"; add_cleanup "rm -rf '$scratch'"; touch "$scratch/f"
other="$tmp/not-a-scratch"; mkdir "$other"

mdb_ctr volume create --label "com.docker.compose.project=$proj" "${proj}_data" >/dev/null || vfail "could not create a volume"
mdb_ctr network create --label "com.docker.compose.project=$proj" "${proj}_net" >/dev/null || vfail "could not create a network"
for v in "mdb-verify-sweep-$dead" "mdb-verify-sweep-$alive"; do mdb_ctr volume create "$v" >/dev/null; done
mdb_ctr volume create --label "com.docker.compose.project=$keep" "$keep" >/dev/null
mdb_ctr network create "mdb-verify-sweep-$dead" >/dev/null

printf 'start Thu Jan  1 00:00:00 1970\nproject %s\nproject %s\ndir %s\ndir %s\n' "$proj" "$keep" "$scratch" "$other" > "$tmp/live/$dead"
cp "$MDB_ROOT/run/verify-live/$$" "$tmp/live/$alive"
sweep_dead_checks "$tmp/live" > "$tmp/out" || vfail "the sweep failed: $(cat "$tmp/out")"

vols="$(mdb_ctr volume ls -q)"; nets="$(mdb_ctr network ls --format '{{.Name}}')"
for gone in "${proj}_data" "mdb-verify-sweep-$dead"; do grep -qx "$gone" <<<"$vols" && vfail "the dead check's volume $gone is still there"; done
for gone in "${proj}_net" "mdb-verify-sweep-$dead"; do grep -qx "$gone" <<<"$nets" && vfail "the dead check's network $gone is still there"; done
[[ ! -e "$scratch" ]] || vfail "the dead check's scratch tree is still there"
[[ ! -e "$tmp/live/$dead" ]] || vfail "the dead check's record is still there"
grep -qx "mdb-verify-sweep-$alive" <<<"$vols" || vfail "the sweep removed a running check's volume"
[[ -e "$tmp/live/$alive" ]] || vfail "the sweep removed a running check's record"
grep -qx "$keep" <<<"$vols" || vfail "the sweep removed a volume without a test name"
[[ -d "$other" ]] || vfail "the sweep removed a directory that is not a scratch tree"
grep -q '1 check' "$tmp/out" || vfail "the sweep does not say what it did: $(cat "$tmp/out")"
vinfo "a dead check's leftovers are removed; a running check's, and anything without a test name, are not"
