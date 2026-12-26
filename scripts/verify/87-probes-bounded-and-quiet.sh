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
# Read either way the scripts read one: tr -d '\n' < … or cat …, from the
# checkout (MDB_ROOT), the instance home (MDB_HOME) or a check's scratch home
# (SCRATCH_HOME). scripts/upgrade's `root_pw="$(cat "$MDB_HOME/secrets/…")"`
# went unseen until 2026-12-01, and check 27's read went unseen when it moved
# to a scratch stack (2026-12-02), which left this scan inspecting nothing.
secret_read='([a-z_]+)="\$\((tr -d .\\n. <|cat) "\$(MDB_ROOT|MDB_HOME|SCRATCH_HOME)/secrets/'
leaks=0 checked=0
for f in "${files[@]}"; do
    [[ "$f" == scripts/verify/87-* ]] && continue
    while IFS= read -r var; do
        [[ -n "$var" ]] || continue
        checked=$(( checked + 1 ))
        # -e NAME=$var, and -e "$name_var=$var" where the name is a variable too.
        if grep -nE -- "-e \"?\\\$?[A-Za-z_]+=\"?\\\$\\{?${var}\\b" "$f" >&2; then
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
)
pw_files=()
while IFS= read -r -d '' f; do pw_files+=("$f"); done < <(
    find scripts engines/_family config/proxysql images/_shared images/mysql images/mariadb -type f \( -name '*.sh' -o ! -name '*.*' \) \
        ! -path 'scripts/verify/*' -print0)
(( ${#pw_files[@]} >= 40 )) || vfail "found only ${#pw_files[@]} scripts to scan for -p\"\$password\""
pw_bad=0
for f in "${pw_files[@]}"; do
    # Any expansion after -p: a variable ($pw, ${pw}) or a command
    # substitution ($(cat …)), which the first form of this pattern missed in
    # pitr and rotate-secrets (2026-12-07 audit).
    # Quoted before the dash too ("-p$pw"), as engines/_family/mysql.sh had it
    # for every host-side backup and restore (found 2026-12-26).
    hits="$(grep -cE -- '-p"?\$' "$f" || true)"
    want="${pw_exempt[$f]:-0}"
    if (( hits != want )); then
        grep -nE -- '-p"?\$' "$f" | sed "s#^#      $f:#" >&2 || true
        printf '      %s: %s password argument(s), %s allowed\n' "$f" "$hits" "$want" >&2
        pw_bad=$(( pw_bad + 1 ))
    fi
done
(( pw_bad == 0 )) || vfail "$pw_bad script(s) put a MySQL-family password on a command line (or an exemption's count is stale)"

# The hooks themselves, driven with a stub engine: whatever a hook runs, the root
# password is on no argument, and reaches the client all the same. The scan
# above reads one spelling at a time; this reads what is executed.
hook_pw="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
hook_dir="$MDB_VERIFY_BACKUP_DIR/hooks"
mkdir -p "$hook_dir"
hook_out="$(
    MDB_ENGINE_NAME=mysql MDB_ENGINE_CLIENT=stub-client MDB_ENGINE_DUMP='stub-client --x'
    MDB_ENGINE_ROOT_SECRET=mysql_root_password.txt
    secret() { printf '%s' "$hook_pw"; }
    compress_ext() { printf ''; }
    # The engine's side: record the arguments, then run them with a client that
    # says which password it was given and copies its stdin.
    # shellcheck disable=SC2016  # expanded by the stub
    printf '%s\n' '#!/bin/sh' 'printf "pwd=%s\n" "${MYSQL_PWD:-none}" >> "$HOOK_DIR/got"' \
        'case "$*" in *" -e "*|*"--single-transaction"*) ;; *) cat >> "$HOOK_DIR/stdin" ;; esac' > "$hook_dir/stub-client"
    chmod +x "$hook_dir/stub-client"
    export HOOK_DIR="$hook_dir" PATH="$hook_dir:$PATH"
    engine_exec() { shift; printf '%s\n' "$*" >> "$hook_dir/argv"; "$@"; }
    # shellcheck source=../../engines/_family/mysql.sh
    . "$MDB_ROOT/engines/_family/mysql.sh"
    hook_ping </dev/null; hook_list_databases </dev/null; hook_describe_database shop </dev/null
    hook_dump_database shop "$hook_dir/dump" </dev/null
    hook_recreate_database shop </dev/null; hook_object_count shop </dev/null; hook_row_count shop </dev/null
    printf 'RESTORED-LINE\n' | hook_restore_database shop
    hook_provision_project shop shop_user app-pw "" ro-pw </dev/null
    hook_drop_project shop shop_user </dev/null
    printf 'done'
)" || true
[[ "$hook_out" == *done ]] || vfail "the MySQL-family hooks did not run against a stub engine: $hook_out"
argv_n="$(wc -l < "$hook_dir/argv" | tr -d ' ')"
(( argv_n >= 10 )) || vfail "only $argv_n client call(s) recorded from the MySQL-family hooks"
if grep -qF -- "$hook_pw" "$hook_dir/argv"; then
    vfail "a MySQL-family hook puts the root password on a command line ($(grep -cF -- "$hook_pw" "$hook_dir/argv") of $argv_n calls)"
fi
[[ "$(sort -u "$hook_dir/got")" == "pwd=$hook_pw" ]] || vfail "a MySQL-family hook's client did not get the root password in MYSQL_PWD"
grep -qx 'RESTORED-LINE' "$hook_dir/stdin" || vfail "a restore's dump did not reach the client whole"
grep -q 'CREATE DATABASE' "$hook_dir/stdin" || vfail "provisioning's SQL did not reach the client"
if grep -qF -- "$hook_pw" "$hook_dir/stdin"; then vfail "the root password reached the client as SQL"; fi
vinfo "$argv_n MySQL-family client calls: the root password is on none of their arguments"

# The same scripts must not hand a secret to a container as `-e NAME=$secret`
# either: that is the `docker run` command line. scripts/upgrade started its
# throwaway MySQL-family servers with -e "$pw_env=$root_pw" (found 2026-12-01).
env_bad=0
for f in "${pw_files[@]}"; do
    while IFS= read -r var; do
        [[ -n "$var" ]] || continue
        if grep -nE -- "-e \"?\\\$?[A-Za-z_]+=\"?\\\$\\{?${var}\\b" "$f" | sed "s#^#      $f:#" >&2; then
            printf '      %s: %s, read from secrets/, is passed to a container on its command line\n' "$f" "$var" >&2
            env_bad=$(( env_bad + 1 ))
        fi
    done < <(grep -oE "$secret_read" "$f" | sed -E 's/=.*//')
done
(( env_bad == 0 )) || vfail "$env_bad secret(s) passed to a container with -e, visible in the process list"
vinfo "${#pw_files[@]} scripts: no MySQL-family password on a command line beyond the ${#pw_exempt[@]} counted exemptions"

# The Makefile reads no secret. make mysql, mariadb, mongo and cassandra used
# to `cat` the root password from secrets/ into the exec's command line on the
# host (found 2026-12-01); each client now reads it inside its container
# (scripts/client, the family's hook_client).
grep -q '^psql:' Makefile || vfail "no psql target in the Makefile: is this the Makefile?"
if grep -nE 'secrets/[A-Za-z0-9_]+\.txt|\$\$\(cat ' Makefile | sed 's#^#      Makefile:#' >&2; then
    vfail "the Makefile reads a secret file"
fi
for fam in engines/_family/*.sh; do
    if declare_line="$(grep -n '^hook_client()' "$fam")"; then
        body="$(sed -n "${declare_line%%:*},/^}/p" "$fam")"
        # shellcheck disable=SC2016  # a literal $(cat ...) in the hook's text
        [[ "$body" != *'/run/secrets/'* || "$body" == *'$(cat /run/secrets/'* ]] \
            || vfail "$fam's hook_client names a secret without reading it in the container"
    fi
done
vinfo "the Makefile reads no secret; each engine client reads its password inside its container"
