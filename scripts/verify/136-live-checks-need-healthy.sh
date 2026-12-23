#!/usr/bin/env bash
# verify: live checks and new-project tell a running-but-unhealthy engine from a broken provisioning hook
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (full verify, 2026-12-09): the main stack's pg was crash-looping
# (its secrets mount came from another home and was empty), but Compose listed
# it as running. Checks 34 and 107 took "running" as "usable", ran new-project
# against it, and failed with "new-project failed against a running pg";
# new-project itself said "is it running?" about a container that was. Both
# pointed at the provisioning hooks, which were fine: `make down && make up`
# turned both checks green. A live half now asks for the engine's health
# before it provisions, and fails naming that health; new-project names it too.
cd "$MDB_ROOT" || vfail "no repository root"

# A call, not a mention: a comment naming mdb_svc_health gates nothing (audit
# 2026-12-22, F-043). The controls prove the match tells the two apart.
calls_health() { grep -qE '^[^#]*mdb_svc_health' "$@"; }
# shellcheck disable=SC2016  # literal sample lines
calls_health <<<'health="$(mdb_svc_health pg 2>/dev/null || true)"' || vfail "the health-call match misses a real call"
! calls_health <<<'    # we should ask mdb_svc_health here' || vfail "the health-call match counts a comment as a call"

for c in scripts/verify/34-new-project-every-engine.sh scripts/verify/107-pg-creator-role.sh; do
    [[ -f "$c" ]] || vfail "missing $c"
    calls_health "$c" \
        || vfail "$c provisions against a running engine without asking whether it is healthy"
    grep -qE 'vfail "[^"]*(is running but|not healthy)' "$c" \
        || vfail "$c does not fail naming an unhealthy engine's state"
done
vinfo "checks 34 and 107 ask for health before provisioning, and name it when it is wrong"

np=scripts/new-project
[[ -f "$np" ]] || vfail "missing $np"
line="$(grep -n 'provisioning failed on' "$np" | head -1)"
[[ -n "$line" ]] || vfail "$np has no provisioning failure message"
[[ "$line" != *'is it running?'* ]] || vfail "$np asks 'is it running?' whatever the engine's state: ${line#*:}"
calls_health "$np" || vfail "$np does not read the engine's health for its failure message"
vinfo "new-project's failure names the engine's health"
