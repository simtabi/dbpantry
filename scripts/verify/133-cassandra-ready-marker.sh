#!/usr/bin/env bash
# verify: Cassandra is healthy only once its superuser credential is settled over CQL, in the image and in the chart
# tags: fast structure cassandra
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Escaped bug (live, Incus 7.0.2 + incus-compose 1.4.2, 2026-12-08): the health
# signal was `nodetool status | grep -q '^UN'`, which turns true when the node
# joins the ring, before the native transport opens 9042 and before
# 30-provision.sh rotates the default superuser password. `up` returned with
# every service healthy and the next cqlsh got "Connection refused", so a query,
# `project new` and `backup` right after `up` all failed. Docker's 15s interval
# usually hid the gap. 30-provision.sh now writes /run/mdb/provisioned on each
# path that leaves a working credential, 10-perms.sh clears it at boot (/run
# survives a container restart), and both health signals require it.
cd "$MDB_ROOT" || vfail "no repository root"

marker=/run/mdb/provisioned
df=images/cassandra/Dockerfile
prov=images/cassandra/scripts/30-provision.sh
perms=images/cassandra/scripts/10-perms.sh
chart=deploy/helm/dbpantry/values.yaml
for f in "$df" "$prov" "$perms" "$chart"; do
    [[ -f "$f" ]] || vfail "missing $f"
done

health="$(awk '/^HEALTHCHECK/{on=1} on{print} on && !/\\$/{exit}' "$df")"
[[ -n "$health" ]] || vfail "$df has no HEALTHCHECK"
[[ "$health" == *"test -f $marker"* ]] \
    || vfail "the Cassandra HEALTHCHECK does not require $marker: $health"

probe="$(grep -n "nodetool status" "$chart" || true)"
[[ -n "$probe" ]] || vfail "no Cassandra probe in $chart"
[[ "$probe" == *"test -f $marker"* ]] \
    || vfail "the chart's Cassandra probe does not require $marker: $probe"

# Three ways 30-provision.sh ends with a working credential: no secret mounted
# (nothing to rotate), already rotated on an earlier boot, and rotated now.
writes="$(grep -cF -- ": > $marker" "$prov" || true)"
(( writes >= 3 )) || vfail "$prov writes $marker on $writes path(s), want the 3 that leave a working credential"
verified_line="$(grep -n 'verified )) || die' "$prov" | head -1 | cut -d: -f1)"
[[ -n "$verified_line" ]] || vfail "$prov no longer verifies the rotated password"
late="$(awk -v from="$verified_line" -v m=": > $marker" 'NR > from && index($0, m) {print NR; exit}' "$prov")"
[[ -n "$late" ]] || vfail "$prov does not write $marker after the rotated password is verified"
early="$(grep -nF -- ": > $marker" "$prov" | head -1 | cut -d: -f1)"
rotate_line="$(grep -n 'ALTER ROLE cassandra' "$prov" | head -1 | cut -d: -f1)"
# A write before the rotation is allowed only on the two early-exit paths, each
# immediately followed by exit 0.
while IFS=: read -r n _; do
    (( n < rotate_line )) || continue
    next="$(sed -n "$(( n + 1 ))p" "$prov")"
    [[ "$next" =~ exit\ 0 ]] || vfail "$prov writes $marker at line $n, before the rotation, without exiting"
done < <(grep -nF -- ": > $marker" "$prov")

grep -qE -- "rm -f [\"']?$marker" "$perms" \
    || vfail "$perms does not clear a stale $marker at boot"

vinfo "health requires $marker in the image and the chart; $writes writers in 30-provision.sh (first at line $early); cleared at boot"
