#!/usr/bin/env bash
# verify: every psql probe in the harness has a connect timeout, and no operator secret is put on a command line
# tags: fast structure security
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The full make verify of 2026-11-25 hung for 40 minutes in check 27: after the
# leader was killed, a psql probe through HAProxy connected to a backend that
# would never answer, and libpq waits for ever without connect_timeout. The
# same probe passed the operator's PostgreSQL superuser password through -e
# with its value written out, which any process can read in the process list.
# A conninfo names connect_timeout; a secret from secrets/ reaches a container
# as `-e NAME` with the value in the environment, never on the command line.

files=(scripts/verify/*.sh)
(( ${#files[@]} >= 80 )) || vfail "found only ${#files[@]} checks to inspect"

# psql conninfo strings: "... host=... port=..." handed to psql, wherever
# connect_timeout sits in them.
n=0 bad=0
while IFS= read -r hit; do
    n=$(( n + 1 ))
    if [[ "$hit" != *connect_timeout=* ]]; then
        printf '      %s\n' "${hit:0:160}" >&2
        bad=$(( bad + 1 ))
    fi
done < <(grep -nE '"[^"]*host=[^"]*port=' "${files[@]}" | grep -v '^scripts/verify/87-')
(( n >= 6 )) || vfail "found only $n psql conninfo strings; the scan inspected too little"
(( bad == 0 )) || vfail "$bad of $n psql conninfo strings have no connect_timeout, so a probe can hang the run"
vinfo "all $n psql conninfo strings carry a connect_timeout"

# A variable filled from the operator's secrets/ must not reach a command line.
# shellcheck disable=SC2016  # a literal $( and $MDB_ROOT in the pattern
secret_read='([a-z_]+)="\$\(tr -d .\\n. < "\$MDB_ROOT/secrets/'
leaks=0 checked=0
for f in "${files[@]}"; do
    [[ "$f" == scripts/verify/87-* ]] && continue
    while IFS= read -r var; do
        [[ -n "$var" ]] || continue
        checked=$(( checked + 1 ))
        if grep -nE -- "-e [A-Z_]+=\"?\\\$\\{?${var}\\b" "$f" >&2; then
            printf '      %s: %s, read from secrets/, is passed on a command line\n' "$f" "$var" >&2
            leaks=$(( leaks + 1 ))
        fi
    done < <(grep -oE "$secret_read" "$f" | sed -E 's/=.*//')
done
(( checked >= 1 )) || vfail "found no variable read from the operator's secrets/ to inspect"
(( leaks == 0 )) || vfail "$leaks operator secret(s) reach a command line, visible in the process list"
vinfo "no operator secret ($checked inspected) is put on a command line"

# A MySQL-family password as a client argument (-p"$pw") is in the process list
# of the host, for a `docker exec`, and of the container. certs-renew did this
# for every renewal, and renewal now runs unattended (design.md D-116), so the
# scripts that run the clients are scanned too. Each exemption is a measured
# count, a ceiling that fails if it grows and fails if it is fixed and not
# lowered, so it cannot quietly cover something new.
declare -A pw_exempt=(
    ["scripts/upgrade"]=5                                   # runs once per major upgrade; docs/reference/follow-ups.md
    ["images/_shared/mysql-family/scripts/50-converge.sh"]=2 # in the engine at start; docs/reference/follow-ups.md
)
pw_files=()
while IFS= read -r -d '' f; do pw_files+=("$f"); done < <(
    find scripts images/_shared images/mysql images/mariadb -type f \( -name '*.sh' -o ! -name '*.*' \) \
        ! -path 'scripts/verify/*' -print0)
(( ${#pw_files[@]} >= 40 )) || vfail "found only ${#pw_files[@]} scripts to scan for -p\"\$password\""
pw_bad=0
for f in "${pw_files[@]}"; do
    hits="$(grep -cE -- '-p"\$\{?[A-Za-z_]+' "$f" || true)"
    want="${pw_exempt[$f]:-0}"
    if (( hits != want )); then
        grep -nE -- '-p"\$\{?[A-Za-z_]+' "$f" | sed "s#^#      $f:#" >&2 || true
        printf '      %s: %s password argument(s), %s allowed\n' "$f" "$hits" "$want" >&2
        pw_bad=$(( pw_bad + 1 ))
    fi
done
(( pw_bad == 0 )) || vfail "$pw_bad script(s) put a MySQL-family password on a command line (or an exemption's count is stale)"
vinfo "${#pw_files[@]} scripts: no MySQL-family password on a command line beyond the ${#pw_exempt[@]} counted exemptions"
