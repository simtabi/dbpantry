#!/usr/bin/env bash
# verify: every engine, pooler and backup service stops when asked, and none has to be killed at the end of the grace period
# tags: compose lifecycle pg mysql backup
# phase: 2

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# Escaped bug (Linux, 2026-12-26): seven services ended every `make down` with
# exit 137, for three reasons (design.md D-156): no KILL capability for the
# engines' supervisor, a shell as PID 1 with no trap (ProxySQL), and an
# inherited SIGINT that bash holds back during a sleep (backup-pg). A killed
# database recovers on its next start, so nothing else ever failed.
scratch_stack "pg,mysql,mariadb,cassandra,pooler,backup"
scratch_up || vfail "make up failed"

svcs="$(scratch_call mdb_compose ps --services 2>/dev/null | sort)"
for want in pg mysql mariadb cassandra pg-pooler mysql-pooler mariadb-pooler backup-pg backup-mysql backup-mariadb; do
    grep -qx -- "$want" <<< "$svcs" || vfail "$want is not running, so this check cannot judge it; running: $(tr '\n' ' ' <<< "$svcs")"
done

# By name: a bare `stop` passes over every service that is in a profile.
names=()
while IFS= read -r svc; do names+=("$svc"); done <<< "$svcs"
start=$SECONDS
scratch_call mdb_compose stop "${names[@]}" >/dev/null 2>&1 || vfail "stop failed"
took=$(( SECONDS - start ))

killed="" judged=0
while IFS= read -r svc; do
    id="$(scratch_call mdb_compose ps -aq "$svc" 2>/dev/null)"
    code="$(mdb_ctr inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$id" 2>/dev/null)" || vfail "could not inspect $svc"
    [[ "$code" == exited\ * ]] || vfail "$svc is '$code' after stop"
    judged=$(( judged + 1 ))
    [[ "$code" != 'exited 137' ]] || killed+=" $svc"
done <<< "$svcs"
[[ -z "$killed" ]] || vfail "killed at the end of the grace period (stop took ${took}s):$killed"
vinfo "$judged service(s) stopped by themselves in ${took}s, none killed"
