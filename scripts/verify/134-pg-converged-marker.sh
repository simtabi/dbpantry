#!/usr/bin/env bash
# verify: PostgreSQL is healthy only once its convergence (pooler objects, PITR stanza and first full backup) has finished, in the image and in the chart, with a start period that covers it and no convergence step that can outlast it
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

# Escaped bug (verify under full-suite load, OrbStack and Podman, 2026-12-09):
# requiring the marker moved "healthy" from the temporary init server to the
# end of convergence, but the start period stayed 60s. Failures inside it do
# not count; after it, five 10s failures mark the container unhealthy, so a
# first boot that converged after about 110s made `up` fail with "container
# ... is unhealthy" (checks 28, 103 and 105) while it was still working. The
# start period covers what convergence may take before it gives up (its
# readiness deadline), and matches the chart's startupProbe budget, so Compose
# and Kubernetes wait the same time for the same thing. A success inside the
# period still turns the container healthy at once, so a fast boot is not
# slowed.
start="$(sed -nE 's/.*--start-period=([0-9]+)s.*/\1/p' <<< "$health")"
[[ -n "$start" ]] || vfail "the pg HEALTHCHECK has no --start-period in seconds: $health"
budget="$(sed -nE 's/^deadline=\$\(\( SECONDS \+ ([0-9]+) \)\).*/\1/p' "$conv" | head -1)"
[[ -n "$budget" ]] || vfail "$conv no longer has a readiness deadline this check can read"
chart_start="$(grep -A3 'pg_isready' "$chart" | sed -nE 's/^[[:space:]]*startupSeconds:[[:space:]]*([0-9]+).*/\1/p' | head -1)"
[[ -n "$chart_start" ]] || vfail "no startupSeconds beside the pg probe in $chart"
(( start >= budget )) \
    || vfail "the pg HEALTHCHECK start period is ${start}s, shorter than convergence's ${budget}s readiness deadline: a slow first boot reads as unhealthy"
(( start == chart_start )) \
    || vfail "the pg HEALTHCHECK start period is ${start}s and the chart's startupSeconds is ${chart_start}s; they budget the same boot"
vinfo "start period ${start}s covers the ${budget}s readiness deadline and matches the chart"

# Escaped bug (verify, OrbStack, 2026-12-09, check 105's scratch stack "is
# unhealthy" after 413s): the readiness wait was the only step bounded by the
# deadline. Stanza-create, up to three first-backup attempts (each waiting up to
# pgBackRest's 300s archive-timeout for a WAL segment) and the final check ran
# after it unbounded, so one slow segment held convergence past the start
# period and the retries, and `up` failed on a container that was still at
# work. The deadline is now one budget for all of convergence: every
# pgBackRest call goes through one wrapper that stops it at the deadline, and
# a retry waits only while time is left.
mapfile -t calls < <(grep -nE '(^|[^-[:alnum:]_])pgbackrest[[:space:]]' "$conv" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
(( ${#calls[@]} == 1 )) \
    || vfail "$conv runs pgbackrest directly on ${#calls[@]} line(s), want 1 (the bounded wrapper): $(printf '%s; ' "${calls[@]}")"
[[ "${calls[0]}" == *'timeout "$'* ]] \
    || vfail "$conv's one pgbackrest call is not stopped at the deadline by timeout: ${calls[0]}"
# The function whose body holds that call: awk alone, no early-exiting grep in
# a pipe (check 118).
wrapper="$(awk '/^[a-z_]+\(\) \{/{fn=$1; sub(/\(\).*/, "", fn)} /^}/{fn=""}
    fn != "" && /(^|[^-[:alnum:]_])pgbackrest[[:space:]]/ && !/^[[:space:]]*#/{print fn; exit}' "$conv")"
[[ -n "$wrapper" ]] || vfail "$conv's pgbackrest call is not inside a function every step can use"
uses="$(grep -cE "^[^#]*\\b$wrapper\\b" "$conv")"
(( uses >= 4 )) || vfail "$conv uses $wrapper on $uses line(s); stanza-create, info, the first backup and check all need it"
retry_sleep="$(grep -nE '^[^#]*sleep 30' "$conv" || true)"
[[ -z "$retry_sleep" || "$retry_sleep" =~ \$\(left\)\ \>.*then\ sleep\ 30 ]] \
    || vfail "$conv sleeps between backup attempts without asking how much of the deadline is left: $retry_sleep"
vinfo "every pgBackRest step runs through $wrapper, stopped at the ${budget}s deadline"

phealth="$(awk '/^HEALTHCHECK/{on=1} on{print} on && !/\\$/{exit}' "$patroni")"
[[ -n "$phealth" ]] || vfail "$patroni has no HEALTHCHECK of its own, so it inherits pg's, which waits for a marker its image never writes"
[[ "$phealth" != *"$marker"* ]] || vfail "$patroni's HEALTHCHECK reads $marker, which nothing writes there: $phealth"

vinfo "health requires $marker in the image and the chart; written at lines ${writes[*]} of $conv; cleared at boot; Patroni has its own healthcheck"
