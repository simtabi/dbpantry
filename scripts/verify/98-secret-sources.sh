#!/usr/bin/env bash
# verify: secrets.refs fills secrets/ from 1Password, Vault or SOPS with no value on a command line, never overwrites a value the engines may hold, and init takes managed secrets from the store instead of generating them
# tags: fast structure security
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Production readiness phase 6 (.claude/design/dbpantry/prod-ready, design.md
# D-118). Secrets existed only as files init generated on the host, so losing
# the host lost them, and a team kept them in a password manager by copying.
# $MDB_HOME/secrets.refs names a store reference per file; scripts/secrets-pull
# fills secrets/ from it. Run here against stub op, vault and sops that serve a
# scratch store and log their arguments, so no real store is touched.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-secrefs.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
tmp="$(cd "$tmp" && pwd)"
stubs="$tmp/bin" store="$tmp/store" home="$tmp/home" log="$tmp/argv.log"
mkdir -p "$stubs" "$store" "$home/secrets"
chmod 0700 "$home/secrets"

# Each stub prints the value stored under a key derived from its arguments, as
# the real CLI prints the secret (op and vault with no trailing newline, sops
# with one), and logs its arguments so the check can prove no value was passed.
cat > "$stubs/op" <<'STUB'
#!/usr/bin/env bash
printf 'op %s\n' "$*" >> "$STUB_LOG"
[[ "$1" == read && "$2" == --no-newline ]] || exit 9
[[ -z "${STUB_DOWN:-}" ]] || { echo "connecting to 1Password: offline" >&2; exit 1; }
k="${3//\//_}"; [[ -f "$STUB_STORE/$k" ]] || { echo "item not found" >&2; exit 1; }
cat "$STUB_STORE/$k"
STUB
cat > "$stubs/vault" <<'STUB'
#!/usr/bin/env bash
printf 'vault %s\n' "$*" >> "$STUB_LOG"
[[ "$1 $2" == "kv get" ]] || exit 9
mount="${3#-mount=}" field="${4#-field=}" path="$5"
k="vault_${mount}_${path//\//_}_${field}"; [[ -f "$STUB_STORE/$k" ]] || exit 2
cat "$STUB_STORE/$k"
STUB
cat > "$stubs/sops" <<'STUB'
#!/usr/bin/env bash
printf 'sops %s\n' "$*" >> "$STUB_LOG"
[[ "$1 $2" == "decrypt --extract" ]] || exit 9
key="${3#\[\"}"; key="${key%\"\]}"
k="sops_$(basename "$4")_$key"; [[ -f "$4" && -f "$STUB_STORE/$k" ]] || exit 1
cat "$STUB_STORE/$k"; printf '\n'
STUB
chmod +x "$stubs"/*

put() { printf '%s' "$2" > "$store/$1"; }
val() { openssl rand -hex 20; }
pg_val="$(val)" tok_val="$(val)" ui_val="$(val)"
put "op:__Prod_pg_password" "$pg_val"
put "vault_secret_dbpantry_alerts_token" "$tok_val"
put "sops_secrets.sops.yaml_pgadmin" "$ui_val"
printf 'encrypted\n' > "$home/secrets.sops.yaml"
cat > "$home/secrets.refs" <<'REFS'
# file                        reference
pg_superuser_password.txt     op://Prod/pg/password
alert_webhook_token.txt       vault://secret/dbpantry/alerts#token
pgadmin_password.txt          sops://secrets.sops.yaml#pgadmin
REFS

pull() {
    : > "$log"
    env PATH="$stubs:/usr/bin:/bin" HOME="$tmp" MDB_HOME="$home" STUB_LOG="$log" STUB_STORE="$store" \
        STUB_DOWN="${STUB_DOWN:-}" bash scripts/secrets-pull "$@" 2>&1
}
mode() { stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1"; }

# 1. An empty secrets/ is filled with each store's value, exactly, and no value
# appears among any command's arguments.
out="$(pull)" || vfail "secrets-pull failed on an empty secrets/: $out"
[[ "$(cat "$home/secrets/pg_superuser_password.txt")" == "$pg_val" ]] || vfail "the 1Password value was not written exactly"
[[ "$(cat "$home/secrets/alert_webhook_token.txt")" == "$tok_val" ]] || vfail "the Vault value was not written exactly"
[[ "$(cat "$home/secrets/pgadmin_password.txt")" == "$ui_val" ]] || vfail "the SOPS value was not written exactly"
[[ "$(wc -c < "$home/secrets/pgadmin_password.txt" | tr -d ' ')" == 40 ]] || vfail "the SOPS value kept its trailing newline"
[[ "$(mode "$home/secrets/pg_superuser_password.txt")" == 600 ]] || vfail "a pulled secret is not 0600"
[[ "$(mode "$home/secrets/pgadmin_password.txt")" == 644 ]] || vfail "pgadmin_password.txt is not 0644 (pgAdmin reads it as uid 5050, as init writes it)"
grep -q 'op read --no-newline op://Prod/pg/password' "$log" || vfail "op was not asked with op read: $(tr '\n' ';' < "$log")"
grep -q 'vault kv get -mount=secret -field=token dbpantry/alerts' "$log" || vfail "vault was not asked with kv get -mount -field"
grep -q "sops decrypt --extract \[\"pgadmin\"\] $home/secrets.sops.yaml" "$log" || vfail "sops was not asked with decrypt --extract against the home's file"
for v in "$pg_val" "$tok_val" "$ui_val"; do
    grep -qF "$v" "$log" && vfail "a secret value reached a command line"
done
vinfo "secrets.refs filled secrets/ from op, vault and sops; values exact, modes kept, no value on a command line"

# 2. Pulling again changes nothing.
before="$(cat "$home"/secrets/* | cksum)"
out="$(pull)" || vfail "a second pull failed: $out"
[[ "$(cat "$home"/secrets/* | cksum)" == "$before" ]] || vfail "a second pull changed secrets/"

# 2b. A file init wrote ends in a newline; the store's value does not. That is
# the same value, not drift.
printf '%s\n' "$pg_val" > "$home/secrets/pg_superuser_password.txt"
out="$(pull)" || vfail "a file with a trailing newline was reported as differing from the store: $out"

# 3. A value that changed in the store is never written over the file: the
# engine still holds the old one, and replacing the file would lock the stack
# out. The pull says so and how to apply it, and exits 3.
put "op:__Prod_pg_password" "$(val)"
rc=0; out="$(pull)" || rc=$?
(( rc == 3 )) || vfail "a store value that differs did not exit 3 (rc=$rc): $out"
[[ "$(cat "$home/secrets/pg_superuser_password.txt")" == "$pg_val" ]] || vfail "a changed store value replaced the file the engine still matches"
[[ "$out" == *pg_superuser_password.txt* && "$out" == *"secrets rotate"* ]] || vfail "the drift does not name the file and dbpantry secrets rotate: $out"
vinfo "a changed store value is reported (exit 3) and not written"

# 4. --heal (run by up) tolerates drift and an unreachable store when the file
# exists, and fails only when a managed file is missing and cannot be fetched.
out="$(pull --heal)" || vfail "--heal failed on drift: $out"
out="$(STUB_DOWN=1 pull --heal)" || vfail "--heal failed with the store down but every file present: $out"
[[ "$out" == *unavailable* || "$out" == *"could not"* ]] || vfail "--heal said nothing about an unreachable store: $out"
rm -f "$home/secrets/pg_superuser_password.txt"
STUB_DOWN=1 pull --heal >/dev/null && vfail "--heal succeeded with a managed file missing and the store down"
[[ ! -e "$home/secrets/pg_superuser_password.txt" ]] || vfail "a failed fetch left a file behind"
vinfo "--heal tolerates drift and an outage, and fails on a missing managed file"

# 5. A reference it cannot read is refused before anything is fetched.
cp "$home/secrets.refs" "$tmp/refs.keep"
printf 'pg_superuser_password.txt  https://example.com/pw\n' > "$home/secrets.refs"
rc=0; out="$(pull)" || rc=$?
(( rc == 2 )) || vfail "an unknown reference scheme was not refused with exit 2 (rc=$rc): $out"
printf '../escape.txt  op://Prod/pg/password\n' > "$home/secrets.refs"
rc=0; out="$(pull)" || rc=$?
(( rc == 2 )) || vfail "a file name outside secrets/ was not refused (rc=$rc)"
[[ ! -e "$home/escape.txt" ]] || vfail "a reference wrote outside secrets/"
cp "$tmp/refs.keep" "$home/secrets.refs"
vinfo "unknown schemes and file names outside secrets/ are refused"

# 6. init takes a managed secret from the store instead of generating it.
ihome="$tmp/ihome"; mkdir -p "$ihome"; chmod 0700 "$ihome"
cp "$home/secrets.refs" "$home/secrets.sops.yaml" "$ihome/"
put "op:__Prod_pg_password" "$pg_val"
env PATH="$stubs:/usr/bin:/bin:/usr/sbin:/sbin" HOME="$tmp" MDB_HOME="$ihome" STUB_LOG="$log" STUB_STORE="$store" \
    bash scripts/init >"$tmp/init.out" 2>&1 || true
[[ "$(cat "$ihome/secrets/pg_superuser_password.txt" 2>/dev/null)" == "$pg_val" ]] \
    || vfail "init generated pg_superuser_password.txt instead of taking it from the store: $(tail -5 "$tmp/init.out")"
[[ -s "$ihome/secrets/mysql_root_password.txt" ]] || vfail "init stopped generating the secrets nothing manages"
vinfo "init fills managed secrets from the store and generates the rest"
