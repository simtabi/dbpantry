#!/usr/bin/env bash
# verify: scripts/build and the Compose backend's up stop before work when the container engine is not answering, naming every installed engine and its state, and a build that runs out of disk says where the engine's disk is and how to grow or reclaim it (stubbed adapters, no container)
# tags: fast runtime
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bugs (Podman machine and OrbStack, 2026-12-09):
#   1. With the Podman machine stopped and OrbStack not running, auto-detection
#      kept the first installed CLI (docker) and `make build` failed on its
#      first image with "Cannot connect to the Docker daemon at
#      unix://…/.orbstack/run/docker.sock", which names neither Podman nor
#      what to start.
#   2. The Podman machine's root filesystem was 9.5G after `podman machine set
#      --disk-size 150`, and the rclone stage failed hundreds of lines deep
#      with "no space left on device". Nothing said it was the engine's disk,
#      not the Mac's, or how to look at it.
cd "$MDB_ROOT" || vfail "no repository root"

# shellcheck source=../runtime-lib.sh
. scripts/runtime-lib.sh

# Stub adapters: present and reachable come from these variables, nothing runs.
for rt in docker podman nerdctl; do
    eval "_mdb_rt_${rt}_present()   { [[ \" \$STUB_PRESENT \" == *\" $rt \"* ]]; }"
    eval "_mdb_rt_${rt}_reachable() { [[ \" \$STUB_UP \" == *\" $rt \"* ]]; }"
done
_mdb_rt_docker_provider() { printf 'orbstack\n'; }
_mdb_rt_podman_provider() { printf 'podman-machine\n'; }

require() {
    ( unset MDB_RUNTIME MDB_CTR_CMD MDB_COMPOSE_CMD
      MDB_RUNTIME="$1" MDB_CTR_CMD="$1" MDB_COMPOSE_CMD="$1 compose"
      export MDB_RUNTIME MDB_CTR_CMD MDB_COMPOSE_CMD
      mdb_runtime_require_reachable ) 2>&1
}

declare -F mdb_runtime_require_reachable >/dev/null \
    || vfail "scripts/runtime-lib.sh has no mdb_runtime_require_reachable"

out="$(STUB_PRESENT="docker podman" STUB_UP="" require docker)" && vfail "an engine that does not answer passed: $out"
[[ "$out" == *"docker (orbstack): not answering"* && "$out" == *"podman (podman-machine): not answering"* ]] \
    || vfail "with nothing answering, the error does not name each installed engine and its state: $out"
[[ "$out" == *"podman machine start"* ]] || vfail "the error does not say how to start Podman: $out"
vinfo "nothing answering: $(head -1 <<< "$out")"

out="$(STUB_PRESENT="docker podman" STUB_UP="podman" require docker)" && vfail "a forced engine that does not answer passed: $out"
[[ "$out" == *"podman (podman-machine): answering"* && "$out" == *CONTAINER_RUNTIME* ]] \
    || vfail "with CONTAINER_RUNTIME on a stopped engine and another answering, the error does not point at the one that answers: $out"
vinfo "a stopped forced engine names the one that answers"

out="$(STUB_PRESENT="docker podman" STUB_UP="docker" require docker)" || vfail "an answering engine was refused: $out"
[[ -z "$out" ]] || vfail "an answering engine printed something: $out"
vinfo "an answering engine passes silently"

# Disk: each built-in adapter says where its disk is; the core falls back.
declare -F mdb_runtime_disk_hint >/dev/null || vfail "scripts/runtime-lib.sh has no mdb_runtime_disk_hint"
for rt in docker podman nerdctl; do
    grep -qE "^_mdb_rt_${rt}_disk_hint\(\)" "scripts/runtimes/"*"-$rt.sh" \
        || vfail "the $rt adapter defines no disk_hint hook"
done
hint="$(MDB_RUNTIME=podman mdb_runtime_disk_hint)"
[[ "$hint" == *"podman machine ssh df -h /"* ]] || vfail "Podman's disk hint does not show how to read the machine's free space: $hint"
hint="$(MDB_RUNTIME=docker mdb_runtime_disk_hint)"
[[ "$hint" == *"system df"* ]] || vfail "Docker's disk hint does not name system df: $hint"

log="$(mktemp "${TMPDIR:-/tmp}/mdb139.XXXXXX")"; add_cleanup "rm -f '$log'"
printf 'go: downloading x\nmkdir /tmp/go-build1/b966/: no space left on device\n' > "$log"
out="$(MDB_RUNTIME=podman mdb_build_explain "$log" 2>&1)"
[[ "$out" == *"ran out of disk"* && "$out" == *"podman machine ssh df -h /"* ]] \
    || vfail "a build log with 'no space left on device' is not explained: $out"
printf 'ERROR: some other failure\n' > "$log"
out="$(MDB_RUNTIME=podman mdb_build_explain "$log" 2>&1)"
[[ -z "$out" ]] || vfail "a build that failed for another reason got a disk hint: $out"
vinfo "a full disk is explained per engine; other failures are not"

# scripts/build asks before its first build, and explains every build it runs.
first_build="$(grep -nE '^[^#]*\bmdb_build\b|^[^#]*\bbuild_image\b' scripts/build | head -1 | cut -d: -f1)"
req="$(grep -nE '^[^#]*mdb_runtime_require_reachable' scripts/build | head -1 | cut -d: -f1 || true)"
if [[ -z "$req" ]] || (( req > first_build )); then
    vfail "scripts/build does not call mdb_runtime_require_reachable before its first build (line ${first_build:-?})"
fi
# build_image's own call is the one that may name mdb_build: it tees the log.
# shellcheck disable=SC2016  # literal text of scripts/build
direct="$(grep -nE '^[[:space:]]*mdb_build[[:space:]]' scripts/build | grep -vF 'tee "$build_log"' || true)"
[[ -z "$direct" ]] || vfail "scripts/build calls mdb_build without build_image, so a full disk goes unexplained: $direct"
n="$(grep -cE '^[[:space:]]*build_image[[:space:]]' scripts/build)"
(( n >= 4 )) || vfail "scripts/build runs build_image $n time(s), want the 4 image kinds (engines, pgbouncer, caddy, patroni)"
vinfo "scripts/build checks the engine first and explains all $n builds"

# up, the same (owner, 2026-12-09: "Yes, add it"): the Compose backend's up
# asks before anything else, so a stopped engine is named before the
# another-home probe or Compose's own error.
up_body="$(awk '/^_mdb_be_compose_up\(\)/{on=1} on{print} on && /^}/{exit}' scripts/backends/compose.sh)"
[[ -n "$up_body" ]] || vfail "no _mdb_be_compose_up in scripts/backends/compose.sh"
first="$(awk 'NR > 1 && !/^[[:space:]]*(#|$)/{print; exit}' <<< "$up_body")"
[[ "$first" == *mdb_runtime_require_reachable* ]] \
    || vfail "the Compose backend's up does not ask whether the engine answers first: $first"
vinfo "up on Compose checks the engine before anything else"

# Escaped bug (2026-12-09): the Podman hint said `xfs_growfs /`, and growing
# /sysroot directly failed "Read-only file system": Fedora CoreOS mounts it
# read-only. The documented way remounts it read-write inside a private mount
# namespace first. The hint and the guide must both say so.
for f in scripts/runtimes/20-podman.sh docs/guides/runtime-podman.md; do
    if ! grep -qF 'unshare --mount' "$f" || ! grep -qF 'remount,rw /sysroot' "$f"; then
        vfail "$f does not grow the machine's root filesystem the way Fedora CoreOS needs (remount /sysroot rw inside unshare --mount)"
    fi
    if grep -qE 'xfs_growfs /([^s]|$)' "$f"; then vfail "$f still says xfs_growfs on a mount Fedora CoreOS keeps read-only"; fi
done
vinfo "the Podman disk hint and guide grow /sysroot inside a private, read-write mount namespace"
