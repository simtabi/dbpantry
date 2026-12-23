#!/usr/bin/env bash
# verify: rotate-secrets says why a MySQL-family password change failed, in the client's own words, without printing any part of the new password (no container)
# tags: fast secrets security
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || vfail "no repository root"

# F-049. The full run of 2026-12-22 failed once in check 99 with "could not
# change the mysql root password" and nothing else: the client's error went to
# /dev/null, so the cause could not be told. The error is now in the message.
# It cannot be printed as it is, because a syntax error quotes the statement
# from where it went wrong (near '...'), and that statement is the ALTER USER
# holding the new password.
#
# The real script runs here, on a backend of this check's own whose "client"
# fails the way $FAKE_MODE says.
d="$(mktemp -d "${TMPDIR:-/tmp}/rot148.XXXXXX")"
add_cleanup "rm -rf '$d'"
mkdir -p "$d/backends" "$d/home/secrets"
cat > "$d/backends/fake148.sh" <<'FAKE'
mdb_backend_register fake148
_mdb_be_fake148_up() { :; }
_mdb_be_fake148_down() { :; }
_mdb_be_fake148_running() { printf 'mysql\n'; }
_mdb_be_fake148_health() { printf 'healthy\n'; }
_mdb_be_fake148_volumes() { :; }
_mdb_be_fake148_secrets_sync() { :; }
_mdb_be_fake148_exec() {
    local sql
    if [[ "$*" == *"SELECT Host"* ]]; then
        case "$FAKE_MODE" in
            down) printf "ERROR 2002 (HY000): Can't connect to local MySQL server through socket '/var/run/mysqld/mysqld.sock' (2)\n" >&2; return 1 ;;
            nohost) return 0 ;;
        esac
        printf 'localhost\n%%\n'
        return 0
    fi
    sql="$(cat)"
    printf '%s' "$sql" > "$FAKE_SQL"
    case "$FAKE_MODE" in
        policy) printf 'mysql: [Warning] a warning that is not the cause\nERROR 1819 (HY000) at line 1: Your password does not satisfy the current policy requirements\n' >&2; return 1 ;;
        syntax) printf "ERROR 1064 (42000) at line 1: You have an error in your SQL syntax; check the manual for the right syntax to use near '%s' at line 1\n" "${sql#*IDENTIFIED BY ????}" >&2; return 1 ;;
        silent) return 1 ;;
    esac
}
FAKE

old="$(openssl rand -hex 12)"
pwfile="$d/home/secrets/mysql_root_password.txt"
printf '%s' "$old" > "$pwfile"
rotate() {   # MODE -- run the script against the fake engine; sets out and rc
    rm -f "$d/sql"
    rc=0
    out="$(env MDB_HOME="$d/home" MDB_BACKEND=fake148 MDB_BACKEND_DIRS="$d/backends" \
        FAKE_MODE="$1" FAKE_SQL="$d/sql" scripts/rotate-secrets --yes --engine mysql 2>&1)" || rc=$?
}

# Control: with a working client the same setup rotates, so a failure below
# comes from the mode and not from the fake.
rotate ok
(( rc == 0 )) || vfail "the fake engine cannot rotate at all, so this check proves nothing: $out"
cur="$(cat "$pwfile")"
[[ "$cur" != "$old" ]] || vfail "the control rotation left the file unchanged"
vinfo "control: with a working client the fake engine rotates"

# MODE TEXT -- rotation fails, leaves the file alone, and says TEXT
fails_with() {
    rotate "$1"
    (( rc != 0 )) || vfail "rotation succeeded in mode $1: $out"
    [[ "$(cat "$pwfile")" == "$cur" ]] || vfail "a failed rotation ($1) changed the password file"
    [[ "$out" == *"could not change the mysql root password"* ]] || vfail "mode $1 failed for another reason: $out"
    [[ "$out" == *"$2"* ]] || vfail "mode $1: the message does not say why (expected: $2): $out"
}
fails_with down "ERROR 2002 (HY000): Can't connect to local MySQL server through socket '/var/run/mysqld/mysqld.sock' (2)"
fails_with policy "ERROR 1819 (HY000) at line 1: Your password does not satisfy the current policy requirements"
fails_with nohost "no such mysql user"
fails_with silent "the client gave no error"
vinfo "an unreachable server, a refused password, a missing user and a silent failure are each named"

# The server's quote starts inside the password here, so removing the whole
# password from the message would not be enough.
fails_with syntax "ERROR 1064 (42000) at line 1: You have an error in your SQL syntax"
new="$(sed -n "s/.*IDENTIFIED BY '\(.*\)';/\1/p" "$d/sql" | head -1)"
(( ${#new} >= 20 )) || vfail "could not read the password the script sent, so the leak test proves nothing"
i=0; n=0
while (( i + 6 <= ${#new} )); do
    [[ "$out" != *"${new:i:6}"* ]] || vfail "the message prints part of the new password"
    i=$(( i + 1 )); n=$(( n + 1 ))
done
(( n >= 15 )) || vfail "compared only $n pieces of the password"
vinfo "a syntax error is reported without any 6-character piece of the new password ($n compared)"
