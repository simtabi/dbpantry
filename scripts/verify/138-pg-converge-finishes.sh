#!/usr/bin/env bash
# verify: PostgreSQL's convergence always finishes and writes its marker, within its deadline, when pgBackRest hangs, fails without an ERROR line or fails with one (the real script, stubbed commands, no container)
# tags: fast pg
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (verify, OrbStack, 2026-12-09, check 105's scratch stack "is
# unhealthy" after 413s): 50-converge.sh runs under mdb-lib's `set -euo
# pipefail`, and the first-backup retry read the error with
# `backup_err="$(grep -E 'ERROR' ... | tail -1)"`. A failed backup whose output
# had no ERROR line made that assignment fail, which ended the script there:
# neither /run/mdb/converged nor converge-failed was written, so the healthcheck
# refused for good. And a backup that hung ran past the deadline the
# healthcheck waits for. Static checks (134, 135) read the script; this one
# runs it, with pg_isready, gosu and pgbackrest stubbed and the deadline
# shortened, and asserts it ends with its marker in every case.
cd "$MDB_ROOT" || vfail "no repository root"

conv=images/pg/scripts/50-converge.sh
lib=images/pg/scripts/mdb-lib.sh
for f in "$conv" "$lib"; do [[ -f "$f" ]] || vfail "missing $f"; done

# The image has coreutils' timeout(1); the host running this needs one too.
command -v timeout >/dev/null 2>&1 || vfail "this check runs the script's timeout(1) on the host, and none is on PATH"

work="$(mktemp -d "${TMPDIR:-/tmp}/mdb138.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"

# A short deadline, so a hang costs seconds. Each substitution must match, or
# the run would test the 300s script and hang this check instead.
deadline=12
# shellcheck disable=SC2016  # literal text of the script, not expansions
sed -e "s#/usr/local/lib/mdb/#$MDB_ROOT/images/pg/scripts/#g" \
    -e "s#/run/mdb#$work/run#g" \
    -e "s/SECONDS + 300 ))/SECONDS + $deadline ))/" \
    -e "s/^budget=300\$/budget=$deadline/" \
    -e 's/(( $(left) > 90 ))/(( $(left) > 5 ))/' \
    -e 's/then sleep 30;/then sleep 1;/' \
    -e 's/(( l < 15 ))/(( l < 2 ))/' \
    "$conv" > "$work/conv.sh"
# shellcheck disable=SC2016  # literal text of the script, not expansions
for want in "SECONDS + $deadline ))" "budget=$deadline" '$(left) > 5' 'then sleep 1;' 'l < 2' "$work/run"; do
    grep -qF -- "$want" "$work/conv.sh" \
        || vfail "$conv changed shape: could not shorten it ($want not found after substitution)"
done
# No pooler secret is mounted here, so converge-pooler.sh is not reached; the
# path is mapped to the repository all the same.

printf '#!/bin/bash\nshift; exec "$@"\n' > "$work/bin/gosu"
printf '#!/bin/bash\nexit 0\n' > "$work/bin/pg_isready"
# The backup's behaviour comes from STUB_BACKUP: ok, hang, bare (fails with no
# ERROR line) or error (fails with one).
cat > "$work/bin/pgbackrest" <<'EOF'
#!/bin/bash
case "$*" in
    *stanza-create*) echo "stanza-create command end: completed successfully" ;;
    *info*)          echo "status: error (no valid backups)" ;;
    *--type=full*)
        case "$STUB_BACKUP" in
            ok)    echo "backup command end: completed successfully" ;;
            hang)  sleep 60 ;;
            bare)  echo "something went wrong"; exit 1 ;;
            error) echo "ERROR: [082]: WAL segment 000000010000000000000002 was not archived before the 300000ms timeout"; exit 82 ;;
        esac ;;
    *check*) [[ "$STUB_BACKUP" == hang ]] && sleep 60; exit 0 ;;
esac
EOF
chmod +x "$work/bin/"*

run_case() {
    local mode="$1" want="$2" start out
    rm -rf "$work/run"; mkdir -p "$work/run"
    start=$SECONDS
    out="$(PATH="$work/bin:$PATH" STUB_BACKUP="$mode" MDB_PG_PITR=true \
        with_timeout $(( deadline * 3 )) bash "$work/conv.sh" 2>&1)" || true
    local took=$(( SECONDS - start ))
    [[ -f "$work/run/converged" ]] \
        || vfail "backup '$mode': convergence ended without writing converged, so pg would never be healthy; its log: $(tail -3 <<< "$out" | tr '\n' '|')"
    [[ ! -f "$work/run/converge-failed" ]] || vfail "backup '$mode': convergence wrote converge-failed"
    (( took <= deadline + 3 )) || vfail "backup '$mode': convergence took ${took}s against a ${deadline}s deadline"
    grep -qF -- "$want" <<< "$out" || vfail "backup '$mode': the log does not say '$want': $(tail -3 <<< "$out" | tr '\n' '|')"
    vinfo "backup $mode: converged in ${took}s, logged '$want'"
}

run_case ok    "pgBackRest check passed"
run_case bare  "attempt 3 failed: something went wrong"
run_case error "ERROR: [082]: WAL segment"
run_case hang  "stopped at the ${deadline}s convergence deadline"
