#!/usr/bin/env bash
# verify: every healthcheck, in the Compose files and the images, gives its probe at least 30 seconds, so a busy host does not report a working service unhealthy (no container)
# tags: fast structure
# phase: 2

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# A probe is a process the runtime starts in the container, and its timeout
# covers that start. With the host at 20 times its CPUs, starting one took 6 to
# 15 seconds, so 3s and 5s timeouts failed every probe on the machine: pgAdmin
# answered 200 for five minutes and was still called unhealthy, and `make up`
# failed (check 15, 2026-12-23). A longer timeout delays no healthy start.
floor=30
scan() {
    awk -v floor="$floor" '
        FNR == 1 { inside = 0 }
        /^[[:space:]]*#/ { next }
        FILENAME ~ /Dockerfile$/ {
            if (/^HEALTHCHECK/ && !/HEALTHCHECK NONE/) {
                n++; t = 0
                if (match($0, /--timeout=[0-9]+s/)) t = substr($0, RSTART + 10, RLENGTH - 11) + 0
                if (t < floor) print FILENAME ":" FNR ": " t "s"
            }
            next
        }
        { match($0, /^ */); depth = RLENGTH }
        /^ *healthcheck:/ { inside = 1; at = depth; n++; found = 0; line = FNR; next }
        inside && NF && depth <= at { if (!found) print FILENAME ":" line ": no timeout"; inside = 0 }
        inside && /^ *timeout:/ { found = 1; t = $2; if (t !~ /^[0-9]+s$/ || t + 0 < floor) print FILENAME ":" FNR ": " t }
        END { print "#inspected " n + 0 }' "$@"
}

out="$(scan docker-compose.yml compose.ha.yml compose.proxy.yml compose.prod.yml compose.test.yml images/*/Dockerfile)"
n="$(sed -n 's/^#inspected //p' <<<"$out")"
(( n >= 20 )) || vfail "only $n healthchecks found; the scan no longer sees them"
bad="$(grep -v '^#' <<<"$out" || true)"
[[ -z "$bad" ]] || vfail "healthchecks with less than ${floor}s for the probe:
$bad"

# Controls: a short one and a missing one are both reported.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-probes.XXXXXX")"; add_cleanup "rm -rf '$tmp'"
printf 'services:\n  a:\n    healthcheck:\n      test: x\n      timeout: 5s\n    image: a\n  b:\n    healthcheck:\n      test: x\n    image: b\n' > "$tmp/c.yml"
[[ "$(scan "$tmp/c.yml" | grep -vc '^#')" == 2 ]] || vfail "control: a short and a missing timeout were not both reported"
vinfo "$n healthchecks each give their probe ${floor}s or more"
