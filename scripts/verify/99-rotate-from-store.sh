#!/usr/bin/env bash
# verify: a secret secrets.refs manages rotates to its store's value, engine first and file second, and is left alone while the store still holds the current value (scratch stack, pg)
# tags: security
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime

# design.md D-118. secrets-pull never writes a store's new value over a file the
# engine still matches; rotate-secrets is what applies it. Without this,
# rotation generated its own password for a managed file, which the store then
# contradicted: the next host built from the store would be locked out.

scratch_stack "pg"
[[ "$SCRATCH_DIR/secrets" != "$MDB_ROOT/secrets" ]] || vfail "refusing: scratch secrets are the operator's"
scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg

stubs="$SCRATCH_DIR/.stubs"; store="$SCRATCH_DIR/.store"
mkdir -p "$stubs" "$store"
cat > "$stubs/op" <<'STUB'
#!/usr/bin/env bash
[[ "$1" == read && "$2" == --no-newline ]] || exit 9
k="${3//\//_}"; [[ -f "$STUB_STORE/$k" ]] || exit 1
cat "$STUB_STORE/$k"
STUB
chmod +x "$stubs/op"
printf 'pg_superuser_password.txt  op://Prod/pg/password\n' > "$SCRATCH_HOME/secrets.refs"
pwfile="$SCRATCH_HOME/secrets/pg_superuser_password.txt"
key="op:__Prod_pg_password"

login() {   # PASSWORD -- a TCP login as postgres
    scratch_exec pg env PGPASSWORD="$1" psql -h 127.0.0.1 -U postgres -tAc 'SELECT 1' 2>/dev/null | grep -qx 1
}
rotate() {
    scratch_run env PATH="$stubs:$PATH" STUB_STORE="$store" scripts/rotate-secrets --yes --engine pg 2>&1
}

old="$(cat "$pwfile")"
login "$old" || vfail "the scratch superuser password does not log in before rotation"

# 1. The store still holds the current value: nothing to rotate.
printf '%s' "$old" > "$store/$key"
out="$(rotate)" || vfail "rotate failed with the store unchanged: $out"
[[ "$(cat "$pwfile")" == "$old" ]] || vfail "rotate replaced a managed secret the store had not changed"
[[ "$out" == *"unchanged in op://Prod/pg/password"* ]] || vfail "rotate did not say the store is unchanged: $out"
vinfo "with the store unchanged, the managed superuser password is left alone"

# 2. A new value in the store: the engine takes it, then the file.
new="$(openssl rand -hex 20)"
printf '%s' "$new" > "$store/$key"
out="$(rotate)" || vfail "rotate failed with a new store value: $out"
[[ "$(cat "$pwfile")" == "$new" ]] || vfail "the file does not hold the store's new value after rotation"
login "$new" || vfail "the store's new value does not log in after rotation"
login "$old" && vfail "the old password still logs in after rotation"
scratch_run env PATH="$stubs:$PATH" STUB_STORE="$store" scripts/secrets-pull >/dev/null 2>&1 \
    || vfail "secrets-pull reports drift after rotating to the store's value"
vinfo "rotate applied the store's new value to PostgreSQL, then to the file; pull is in sync"

# 3. An unreadable store changes nothing.
rm -f "$store/$key"
rotate >/dev/null && vfail "rotate succeeded with the store unreadable"
[[ "$(cat "$pwfile")" == "$new" ]] || vfail "an unreadable store changed the file"
login "$new" || vfail "an unreadable store changed the password"
vinfo "an unreadable store changes neither the engine nor the file"
