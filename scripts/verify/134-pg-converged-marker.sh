#!/usr/bin/env bash
# verify: PostgreSQL is healthy only once its convergence (pooler objects, PITR stanza and first full backup) has finished, in the image and in the chart
# tags: fast structure pg
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (live, Incus 7.0.2 + incus-compose 1.4.2, 2026-12-08): the health
# signal was `pg_isready` plus the converge-failed marker, which turns true as
# soon as the server accepts connections. 50-converge.sh runs after that, in the
# background, and with PITR on it creates the stanza and takes the first full
# backup. `up` returned with pg healthy, and `pitr backup` straight after failed
# with "unable to acquire lock ... is another pgBackRest process running?"
# while that first backup was still at work. The same window let a pooler
# connect before its role existed. 50-converge.sh now writes /run/mdb/converged
# when it has finished, both health signals require it, and it is cleared at
# boot (/run survives a container restart) and when convergence starts. The
# Patroni image, built FROM this one without the converge stage, declares its
# own healthcheck so it does not inherit a marker nothing writes there.
cd "$MDB_ROOT" || vfail "no repository root"

marker=/run/mdb/converged
df=images/pg/Dockerfile
conv=images/pg/scripts/50-converge.sh
perms=images/pg/scripts/10-perms.sh
chart=deploy/helm/dbpantry/values.yaml
patroni=images/patroni/Dockerfile
for f in "$df" "$conv" "$perms" "$chart" "$patroni"; do
    [[ -f "$f" ]] || vfail "missing $f"
done

health="$(awk '/^HEALTHCHECK/{on=1} on{print} on && !/\\$/{exit}' "$df")"
[[ -n "$health" ]] || vfail "$df has no HEALTHCHECK"
[[ "$health" == *"test -f $marker"* ]] || vfail "the pg HEALTHCHECK does not require $marker: $health"

probe="$(grep -n 'pg_isready' "$chart" || true)"
[[ -n "$probe" ]] || vfail "no pg probe in $chart"
[[ "$probe" == *"test -f $marker"* ]] || vfail "the chart's pg probe does not require $marker: $probe"

# Two ways 50-converge.sh finishes well: nothing to converge (an early exit 0),
# and the end of the script. The timeout path writes converge-failed instead.
mapfile -t writes < <(grep -nF -- ": > $marker" "$conv" | cut -d: -f1)
(( ${#writes[@]} == 2 )) || vfail "$conv writes $marker on ${#writes[@]} path(s), want 2 (nothing to converge, and done)"
early_exit="$(sed -n "$(( writes[0] + 1 ))p" "$conv")"
[[ "$early_exit" =~ exit\ 0 ]] || vfail "$conv's first $marker write at line ${writes[0]} is not the nothing-to-converge exit"
last_code="$(grep -nvE '^[[:space:]]*(#|$)' "$conv" | tail -1 | cut -d: -f1)"
# shellcheck disable=SC2016  # a literal from the script, not an expansion
pitr_check="$(grep -n 'stanza="$stanza" check' "$conv" | tail -1 | cut -d: -f1)"
[[ -n "$pitr_check" ]] || vfail "$conv no longer runs pgbackrest check"
(( writes[1] > pitr_check )) || vfail "$conv writes $marker at line ${writes[1]}, before PITR is set up (line $pitr_check)"
(( writes[1] == last_code )) || vfail "$conv writes $marker at line ${writes[1]}, not as its last command (line $last_code)"
clear="$(grep -nE -- "rm -f [^#]*$marker" "$conv" | head -1 | cut -d: -f1)"
if [[ -z "$clear" ]] || (( clear > writes[0] )); then
    vfail "$conv does not clear $marker before it can write it"
fi
failed_line="$(grep -nF -- ': > /run/mdb/converge-failed' "$conv" | head -1 | cut -d: -f1)"
[[ "$(sed -n "$(( failed_line + 1 ))p" "$conv")" =~ exit\ 0 ]] \
    || vfail "$conv's timeout path does not exit right after converge-failed"

grep -qE -- "rm -f [^#]*$marker" "$perms" || vfail "$perms does not clear a stale $marker at boot"

phealth="$(awk '/^HEALTHCHECK/{on=1} on{print} on && !/\\$/{exit}' "$patroni")"
[[ -n "$phealth" ]] || vfail "$patroni has no HEALTHCHECK of its own, so it inherits pg's, which waits for a marker its image never writes"
[[ "$phealth" != *"$marker"* ]] || vfail "$patroni's HEALTHCHECK reads $marker, which nothing writes there: $phealth"

vinfo "health requires $marker in the image and the chart; written at lines ${writes[*]} of $conv; cleared at boot; Patroni has its own healthcheck"
