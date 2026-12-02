#!/usr/bin/env bash
# verify: the Kubernetes backup bundle carries every file scripts/backup and scripts/verify-backups source or run, so their jobs start from it (no cluster)
# tags: kubernetes backup
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The backup and restore-check CronJobs (design.md D-120) unpack a tar from a
# Secret and run scripts/backup or scripts/verify-backups from it, because no
# image carries the kit. The tar was a hand-written list that went stale when
# backup began sourcing scripts/age-lib.sh (D-113), and never held
# verify-backups at all: on the first run on a cluster (2026-12-02) every
# backup Job failed with "scripts/age-lib.sh: No such file or directory".
# Nothing caught it because only a cluster ever ran the bundle. This builds it
# exactly as the backend does, with no cluster, and checks it two ways.

command -v tar >/dev/null 2>&1 || vfail "tar is required"
work="$(mktemp -d "${TMPDIR:-/tmp}/mdb-bundle-check.XXXXXX")" || vfail "mktemp failed"
add_cleanup "rm -rf '$work'"

# shellcheck disable=SC2016  # expanded by the inner bash
( cd "$MDB_ROOT" && MDB_RT_ROOT="$MDB_ROOT" bash -c '. scripts/backend-lib.sh && . scripts/backends/kubernetes.sh && _mdb_k8s_bundle_tar "$1"' bundle "$work/bundle.tar" ) \
    || vfail "the backend could not build the bundle"
mkdir -p "$work/x"
tar -xf "$work/bundle.tar" -C "$work/x" || vfail "the bundle does not unpack"
n="$(tar -tf "$work/bundle.tar" | grep -c . || true)"
(( n >= 20 )) || vfail "the bundle holds $n entries; expected at least 20 (the scripts, backends, runtimes and engines/)"

# 1. Statically: every kit script or library the entry scripts name, by
# "$ROOT/scripts/NAME" or a sibling *-lib.sh, followed through what those name
# in turn, is in the bundle. alert runs only when something fails, so a run
# that succeeds would never miss it.
declare -A seen=()
# shellcheck disable=SC2016  # a literal $ROOT, matched in the files
refs='\$ROOT/scripts/[A-Za-z0-9_.-]+|/[a-z0-9-]+-lib\.sh'
queue=(scripts/backup scripts/verify-backups)
missing=()
while (( ${#queue[@]} )); do
    f="${queue[0]}"; queue=("${queue[@]:1}")
    [[ -n "${seen[$f]:-}" ]] && continue
    seen[$f]=1
    if [[ ! -f "$work/x/$f" ]]; then
        missing+=("$f")
        continue
    fi
    while IFS= read -r ref; do
        name="${ref##*/}"
        [[ -f "$MDB_ROOT/scripts/$name" ]] && queue+=("scripts/$name")
    done < <(grep -vE '^[[:space:]]*#' "$work/x/$f" | grep -oE "$refs" | sort -u || true)
done
(( ${#seen[@]} >= 6 )) || vfail "followed only ${#seen[@]} file(s) from the entry scripts; the reference pattern stopped matching"
(( ${#missing[@]} == 0 )) || vfail "the bundle lacks file(s) the backup jobs source or run: ${missing[*]}"
vinfo "the bundle holds all ${#seen[@]} scripts the backup and restore-check jobs reach ($n entries)"

# 2. By running them as the jobs do (from the unpacked tree, in a container's
# shoes), with an engine that does not exist and no dumps, so nothing connects
# anywhere: each must get past sourcing its libraries and reach its own error
# (backup refuses the engine; verify-backups finds nothing to verify).
for s in backup verify-backups; do
    out="$(cd "$work/x" && MDB_IN_CONTAINER=1 MDB_BACKUP_DIR="$work/backups" \
        timeout 60 bash "scripts/$s" --engine nosuchengine 2>&1 || true)"
    if [[ "$out" == *"No such file or directory"* ]]; then
        vfail "scripts/$s cannot start from the bundle: $(printf '%s\n' "$out" | grep 'No such file' | head -3)"
    fi
    [[ "$out" == *"[$s] ERROR"* ]] || vfail "scripts/$s did not reach its own checks from the bundle: $(printf '%s\n' "$out" | tail -3)"
done
vinfo "scripts/backup and scripts/verify-backups start from the unpacked bundle and reach their own checks"
