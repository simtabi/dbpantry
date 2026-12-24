#!/usr/bin/env bash
# verify: a subnet moved off an overlapping pool is written only to the env file of the project being started
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# design.md D-103 moves MDB_NETWORK_SUBNET when the configured pool overlaps a
# network that exists, and writes the move to the env file. Check 27 starts a
# throwaway project (COMPOSE_PROJECT_NAME=mdbverifyNNNN) from the operator's
# checkout, so on 2026-11-25 the move landed in the operator's own .env, for a
# project that was not theirs. The move is still made for that run; it is
# written only when the project being started is the env file's own.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-subnet.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/root"
printf 'COMPOSE_PROJECT_NAME=mdb\nMDB_NETWORK_SUBNET=172.28.0.0/16\n' > "$tmp/root/.env"

# ensure <extra env...>: run mdb_network_ensure_subnet against a stub runtime
# where one network ("other") holds 172.28.0.0/16 and no project network
# exists; print the subnet the run exported.
ensure() {
    # shellcheck disable=SC2016  # expanded by the inner bash
    env -i PATH="$PATH" HOME="$HOME" TMPDIR="$tmp" MDB_RT_ROOT="$tmp/root" "$@" bash -c '
        . "$1/scripts/runtime-lib.sh"; . "$1/scripts/network-lib.sh"
        mdb_runtime_init() { return 0; }
        # EXISTING="name=cidr ..." adds networks that exist, as a project network
        # would after an earlier run.
        mdb_ctr() {
            local n="${*: -1}" e
            case "$1 $2" in
                "network ls") echo other; for e in ${EXISTING:-}; do echo "${e%%=*}"; done ;;
                "network inspect")
                    [[ "$n" == other ]] && { echo 172.28.0.0/16; return 0; }
                    for e in ${EXISTING:-}; do [[ "$n" == "${e%%=*}" ]] && { echo "${e#*=}"; return 0; }; done
                    return 1 ;;
            esac
        }
        mdb_network_ensure_subnet 2>/dev/null || exit 1
        printf %s "$MDB_NETWORK_SUBNET"
    ' _ "$MDB_ROOT"
}

before="$(cat "$tmp/root/.env")"
got="$(ensure COMPOSE_PROJECT_NAME=mdbverify1)" || vfail "ensure_subnet failed for a throwaway project"
[[ "$got" == 172.16.0.0/16 ]] || vfail "the throwaway project was not moved off the overlapping pool: [$got]"
[[ "$(cat "$tmp/root/.env")" == "$before" ]] \
    || vfail "a throwaway project's subnet was written into another project's env file: $(grep NETWORK "$tmp/root/.env")"
vinfo "a throwaway project's move is exported for its run, the env file is untouched"

got="$(ensure)" || vfail "ensure_subnet failed for the env file's own project"
[[ "$got" == 172.16.0.0/16 ]] || vfail "the env file's own project was not moved: [$got]"
grep -qx 'MDB_NETWORK_SUBNET=172.16.0.0/16' "$tmp/root/.env" \
    || vfail "the env file's own project's move was not written: $(grep NETWORK "$tmp/root/.env")"
vinfo "the env file's own project still has its move written (D-103)"

# The fixture (dbpantry fixture up) passes its own subnet in the environment
# for project mdb-fixture, and the env file names the stack's. On 2026-12-01
# the file's value won: with mdb-fixture_net already on 172.29 the run
# exported the stack's subnet, so Compose removed the fixture's network and
# failed to recreate it ("Pool overlaps"); a rerun then built the fixture on
# the stack's subnet, outside its pooler addresses. A subnet given in the
# environment wins over the file, and a network that exists keeps its own.
fixture=(COMPOSE_PROJECT_NAME=mdb-fixture MDB_FIXTURE=1 MDB_NETWORK_SUBNET=172.29.0.0/16)
got="$(ensure EXISTING="mdb-fixture_net=172.29.0.0/16" "${fixture[@]}")" \
    || vfail "ensure_subnet failed for the fixture whose network exists"
[[ "$got" == 172.29.0.0/16 ]] || vfail "the fixture's existing network was given another subnet: [$got], want 172.29.0.0/16"
got="$(ensure "${fixture[@]}")" || vfail "ensure_subnet failed for a fresh fixture"
[[ "$got" == 172.29.0.0/16 ]] || vfail "a fresh fixture did not get the subnet it was given: [$got], want 172.29.0.0/16"
vinfo "the fixture keeps the subnet it passes, whether or not its network exists"

# A project whose network exists keeps that network's subnet even when the
# file now names another (a move written after the network was made), so a
# run never changes an existing network's configuration.
printf 'COMPOSE_PROJECT_NAME=mdb\nMDB_NETWORK_SUBNET=172.20.0.0/16\n' > "$tmp/root/.env"
got="$(ensure EXISTING="mdb_net=172.16.0.0/16")" || vfail "ensure_subnet failed for a project whose network exists"
[[ "$got" == 172.16.0.0/16 ]] || vfail "an existing project network was handed another subnet: [$got], want its own 172.16.0.0/16"
vinfo "an existing project network keeps its own subnet"

# A fixture subnet that overlaps a pool is refused, not silently moved: its
# pooler addresses are computed from the subnet before this runs.
if ensure EXISTING="busy=172.29.0.0/16" "${fixture[@]}" >/dev/null; then
    vfail "a fixture subnet that overlaps a pool was moved instead of refused"
fi
vinfo "an overlapping fixture subnet is refused, not moved"

# python3 does the address arithmetic. A host without it (a minimal server, a
# fresh FreeBSD, 2026-12-24) was told its address space was exhausted.
mkdir "$tmp/nopy"
for t in bash env sed grep awk sort tr head cat dirname basename mktemp uname; do ln -s "$(command -v "$t")" "$tmp/nopy/$t"; done
# shellcheck disable=SC2016  # expanded by the inner bash
if out="$(env -i PATH="$tmp/nopy" HOME="$HOME" TMPDIR="$tmp" MDB_RT_ROOT="$tmp/root" bash -c '
        . "$1/scripts/runtime-lib.sh"; . "$1/scripts/network-lib.sh"
        mdb_runtime_init() { return 0; }
        mdb_ctr() { [[ "$1 $2" != "network inspect" ]]; }
        mdb_network_ensure_subnet' _ "$MDB_ROOT" 2>&1)"; then
    vfail "a subnet was picked without python3: $out"
fi
[[ "$out" == *"python3 is required"* && "$out" != *exhausted* ]] || vfail "without python3 the failure does not name it: $out"
vinfo "without python3 the failure names python3"
