#!/usr/bin/env bash
# verify: a laned run starts no second check that uses the container engine while it answers slowly, goes on once it answers, never stops altogether, and names containers the engine lost track of (a planted harness and a stub engine)
# tags: fast structure
# phase: 1
# alone: times planted checks in wall-clock seconds

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# design.md D-148. On 2026-12-24 `docker ps` took up to five minutes, and four
# lanes went on starting databases on top of it: every check timed out, and the
# engine was left listing containers with no name and nothing behind them.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-slow.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir -p "$tmp/scripts/verify"
cp scripts/verify/run.sh scripts/verify/harness-lib.sh "$tmp/scripts/verify/"
cat > "$tmp/scripts/runtime-lib.sh" <<'STUB'
mdb_ctr() {
    [[ "$1" == ps ]] || return 0
    [[ -e "$STATE/slow" ]] && sleep 20
    [[ "$*" == *"ps -a"* && -e "$STATE/lost" ]] && printf 'abc123||localhost/dbpantry-pg:17\ndef456|kept|postgres:18\n'
    return 0
}
STUB
plant() {
    printf '#!/usr/bin/env bash\n# verify: planted %s\n# tags: %s\n# phase: 1\n%s\n' "$1" "${3:-pg}" "$2" > "$tmp/scripts/verify/$1.sh"
    chmod +x "$tmp/scripts/verify/$1.sh"
}
# shellcheck disable=SC2016  # expanded by the planted check
plant 21-long 'touch "$STATE/21"; for _ in $(seq 150); do [[ -e "$STATE/go" ]] && exit 0; sleep 0.2; done; exit 1'
# shellcheck disable=SC2016
plant 22-next 'touch "$STATE/22"'
# shellcheck disable=SC2016
plant 23-files 'touch "$STATE/23"' structure
export STATE="$tmp/state"
run() {
    NO_COLOR=1 VERIFY_JOBS=2 VERIFY_BUDGET=0 VERIFY_ENGINE_SLOW=1 \
        env -u VERIFY_CHECKS -u VERIFY_TAGS -u VERIFY_LANE bash "$tmp/scripts/verify/run.sh" > "$tmp/out" 2>&1
}
until_there() { local _; for _ in $(seq 75); do [[ -e "$1" ]] && return 0; sleep 0.2; done; return 1; }

# Slow, then answering: the second check waits, then runs beside the first.
mkdir -p "$STATE"; touch "$STATE/slow"
run & runner=$!
add_cleanup "kill $runner"
until_there "$STATE/21" || vfail "the first check never started on a slow engine: $(cat "$tmp/out")"
sleep 4
[[ -e "$STATE/22" ]] && vfail "a second check was started while the engine did not answer"
until_there "$STATE/23" || vfail "a check that never uses the engine was held back with the others: $(cat "$tmp/out")"
rm "$STATE/slow"
until_there "$STATE/22" || vfail "the second check did not start once the engine answered: $(cat "$tmp/out")"
touch "$STATE/go"
wait "$runner" || vfail "the run failed: $(cat "$tmp/out")"
grep -q 'engine answered slowly' "$tmp/out" || vfail "the summary does not say lanes were held: $(cat "$tmp/out")"
grep -q 'without a name' "$tmp/out" && vfail "it reports lost containers where there are none"
vinfo "a second check waits while the engine is slow and starts once it answers; one that only reads files does not wait"

# Slow throughout: one check at a time, and the run still ends.
rm -rf "$STATE"; mkdir -p "$STATE"; touch "$STATE/slow" "$STATE/go"
run || vfail "a run on an engine that stays slow does not finish: $(cat "$tmp/out")"
[[ -e "$STATE/22" ]] || vfail "the held check never ran"
vinfo "an engine that stays slow still gets every check, one at a time"

# What the engine lost track of is named, with what clears it.
rm -rf "$STATE"; mkdir -p "$STATE"; touch "$STATE/lost" "$STATE/go"
run || vfail "the run failed: $(cat "$tmp/out")"
grep -q '1 container(s) without a name.*abc123' "$tmp/out" || vfail "a container listed without a name is not reported: $(cat "$tmp/out")"
grep -q 'engine answered slowly' "$tmp/out" && vfail "it says lanes were held on an engine that answers"
vinfo "containers listed without a name are reported, with what clears them"
