#!/usr/bin/env bash
# verify: PostgreSQL's convergence waits for the real server (the supervised postmaster, ready), never the entrypoint's init server, whatever listen_addresses says, and always finishes and writes its marker, within its deadline, when pgBackRest hangs, fails without an ERROR line or fails with one (the real script, stubbed commands, no container)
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
add_cleanup "rm -rf '$work'"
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
    -e "s#^proc=/proc\$#proc=$work/proc#" \
    "$conv" > "$work/conv.sh"
# shellcheck disable=SC2016  # literal text of the script, not expansions
for want in "SECONDS + $deadline ))" "budget=$deadline" '$(left) > 5' 'then sleep 1;' 'l < 2' "$work/run" "proc=$work/proc"; do
    grep -qF -- "$want" "$work/conv.sh" \
        || vfail "$conv changed shape: could not shorten it ($want not found after substitution)"
done
# The readiness cases below only wait out the deadline, so they get a copy with
# a shorter one: three cases at 12s each were 36s of the run's serial phase.
wait_deadline=3
sed -e "s/SECONDS + $deadline ))/SECONDS + $wait_deadline ))/" -e "s/^budget=$deadline\$/budget=$wait_deadline/" \
    "$work/conv.sh" > "$work/conv-wait.sh"
for want in "SECONDS + $wait_deadline ))" "budget=$wait_deadline"; do
    grep -qF -- "$want" "$work/conv-wait.sh" || vfail "could not give the readiness cases a ${wait_deadline}s deadline ($want not found)"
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
# s6-supervise (process 77) runs mdb-postgres, whose execs end in the real
# postmaster, 1111, so its parent is s6-supervise. The init server, 4242, is
# started in the background by pg_ctl and ends up under PID 1 (s6-svscan).
# postmaster.pid's first line is the postmaster's PID and its eighth its status
# (PostgreSQL 10 on). pm sets the file: real (1111, ready), init (4242, ready),
# starting (1111, starting) or none.
for p in 1111:77 4242:1; do
    mkdir -p "$work/proc/${p%%:*}"
    printf 'Name:\tpostgres\nPid:\t%s\nPPid:\t%s\n' "${p%%:*}" "${p##*:}" > "$work/proc/${p%%:*}/status"
done
mkdir -p "$work/proc/77" "$work/proc/1"
echo s6-supervise > "$work/proc/77/comm"
echo s6-svscan > "$work/proc/1/comm"
chmod +x "$work/bin/"*
pm() {   # $1: real | init | starting | none
    rm -rf "$work/pgdata"; mkdir -p "$work/pgdata"
    case "$1" in
        real)     printf '1111\n%s\n1700000000\n5432\n/var/run/postgresql\n*\n  1234 5678\nready   \n' "$work/pgdata" ;;
        init)     printf '4242\n%s\n1700000000\n5432\n/var/run/postgresql\n\n  1234 5678\nready   \n' "$work/pgdata" ;;
        starting) printf '1111\n%s\n1700000000\n5432\n/var/run/postgresql\n*\n  1234 5678\nstarting\n' "$work/pgdata" ;;
        none)     return 0 ;;
    esac > "$work/pgdata/postmaster.pid"
}

run_case() {
    local mode="$1" want="$2" start out
    rm -rf "$work/run"; mkdir -p "$work/run"
    start=$SECONDS
    pm real
    out="$(PATH="$work/bin:$PATH" PGDATA="$work/pgdata" STUB_BACKUP="$mode" MDB_PG_PITR=true \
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
# The fix that followed asked over TCP on 127.0.0.1 instead, which the init
# server never answers -- but neither does a real server whose mounted
# 90-local.conf sets listen_addresses = '' or leaves 127.0.0.1 out, which
# 20-conf.sh documents as a supported override (review of PR 64, 2026-12-09).
# Readiness is now the supervised postmaster saying ready, which no setting
# changes. Each case: postmaster.pid, TCP, and whether convergence finishes.
wait_case() {   # $1: postmaster.pid (pm), $2: TCP up|down, $3: converges|waits, $4: what it is
    rm -rf "$work/run"; mkdir -p "$work/run"
    pm "$1"
    touch -t "${5:-200001010000}" "$work/run/boot"
    out="$(PATH="$work/bin:$PATH" PGDATA="$work/pgdata" STUB_TCP="$2" STUB_BACKUP=ok MDB_PG_PITR=true \
        with_timeout $(( deadline * 3 )) bash "$work/conv-wait.sh" 2>&1)" || true
    if [[ "$3" == converges ]]; then
        [[ -f "$work/run/converged" ]] || vfail "$4: convergence did not finish: $(tail -3 <<< "$out" | tr '\n' '|')"
        vinfo "$4: converges"
    else
        [[ ! -f "$work/run/converged" ]] || vfail "$4: convergence ran against a server that is not the real one, ready"
        if [[ ! -f "$work/run/converge-failed" ]] || ! grep -qF "not ready after ${wait_deadline}s" <<< "$out"; then
            vfail "$4: convergence did not wait and fail at its deadline: $(tail -3 <<< "$out" | tr '\n' '|')"
        fi
        vinfo "$4: waits for the real server, then fails at its deadline"
    fi
}
wait_case init     down waits     "the init server (another PID, socket only)"
wait_case starting down waits     "the real server, still starting"
wait_case none     down waits     "no postmaster.pid yet"
# Escaped bug (check 15 on Linux, 2026-12-26): a server that was killed leaves
# its postmaster.pid, saying ready. A new container numbers its processes the
# same way, so that PID was already the run script on its way to being the
# postmaster, child of s6-supervise: psql ran before the socket existed, and
# mdb-converge's exit 2 stopped the container. Every start after a crash
# failed. The file counts only if it was written since this boot began.
wait_case real     down waits     "a postmaster.pid left by a killed server, with this boot's PID" 203001010000
wait_case real     down converges "the real server, ready, with listen_addresses = '' (no TCP)"
wait_case real     up   converges "the real server, ready, on TCP too"

run_case ok    "pgBackRest check passed"
run_case bare  "attempt 3 failed: something went wrong"
run_case error "ERROR: [082]: WAL segment"
run_case hang  "stopped at the ${deadline}s convergence deadline"
