#!/usr/bin/env bash
# verify: PostgreSQL's convergence waits for the real server, never the entrypoint's socket-only init server, and always finishes and writes its marker, within its deadline, when pgBackRest hangs, fails without an ERROR line or fails with one (the real script, stubbed commands, no container)
# tags: fast pg
# phase: 1
# alone: times the convergence deadline in wall-clock seconds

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
# The official entrypoint first runs a temporary server for initdb.d with
# listen_addresses='' (docker-entrypoint.sh, docker_temp_server_start): it
# answers on the Unix socket and never on TCP, then shuts down. With
# STUB_TCP=down this stub answers the same way.
cat > "$work/bin/pg_isready" <<'EOF'
#!/bin/bash
host=""
while (( $# )); do
    case "$1" in -h) host="$2"; shift ;; --host=*) host="${1#--host=}" ;; esac
    shift
done
[[ -z "$host" || "$host" == /* ]] && exit 0
[[ "${STUB_TCP:-up}" == down ]] && exit 2
exit 0
EOF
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

# Escaped bug (full verify, OrbStack, 2026-12-09, check 15 "pg-1 is
# unhealthy" after 416s): the readiness probe asked over the socket, so it
# took the init server for the real one; psql then met "the database system
# is shutting down", mdb-converge exited 2 and no marker was ever written.
rm -rf "$work/run"; mkdir -p "$work/run"
out="$(PATH="$work/bin:$PATH" STUB_TCP=down STUB_BACKUP=ok MDB_PG_PITR=true \
    with_timeout $(( deadline * 3 )) bash "$work/conv.sh" 2>&1)" || true
[[ ! -f "$work/run/converged" ]] \
    || vfail "convergence took the socket-only init server for the real one and ran against it (wrote converged with TCP down)"
if [[ ! -f "$work/run/converge-failed" ]] || ! grep -qF "not ready after ${deadline}s" <<< "$out"; then
    vfail "with only the init server answering, convergence did not wait for the real server and fail at its deadline: $(tail -3 <<< "$out" | tr '\n' '|')"
fi
vinfo "the socket-only init server is not taken for the real server: convergence waits for TCP"

run_case ok    "pgBackRest check passed"
run_case bare  "attempt 3 failed: something went wrong"
run_case error "ERROR: [082]: WAL segment"
run_case hang  "stopped at the ${deadline}s convergence deadline"
