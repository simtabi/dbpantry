#!/usr/bin/env bash
# verify: certs --list names every dbpantry web CA a machine trusts, and --prune removes all but this home's, only those, and only when confirmed
# tags: fast structure security
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# design.md D-147. A deleted home or a demo leaves its CA trusted for ten
# years, and `certs untrust` finds only the CA of the home it runs in. This
# runs --list and --prune against stand-in stores that hold real certificates:
# this home's, an old home's, and one that copies the name but not the issuer.
# Check 157 does the same in real Linux stores.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-prune.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
stubs="$tmp/bin"; user="$tmp/user"; store="$tmp/store"
mkdir -p "$stubs" "$user" "$store"
export STORE="$store"
new_home() { # DIR PROJECT
    mkdir -p "$1"; grep -v '^COMPOSE_PROJECT_NAME=' .env.example > "$1/.env"
    printf 'COMPOSE_PROJECT_NAME=%s\n' "$2" >> "$1/.env"
    env -i PATH="/usr/bin:/bin" HOME="$user" MDB_HOME="$1" bash scripts/certs >/dev/null 2>&1 || vfail "scripts/certs failed in $1"
}
new_home "$tmp/here" mdb; new_home "$tmp/old" mdbdemo
here="$tmp/here/certs/web/root.crt"; old="$tmp/old/certs/web/root.crt"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -keyout "$tmp/k" -out "$tmp/other.crt" \
    -subj "/O=Someone Else/OU=dbpantry/CN=dbpantry local web CA (mdbdemo)" 2>/dev/null || vfail "could not make the other CA"
fp() { openssl x509 -in "$1" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g'; }
fill() { rm -f "$store"/*; cp "$here" "$store/$(fp "$here")"; cp "$old" "$store/$(fp "$old")"; cp "$tmp/other.crt" "$store/$(fp "$tmp/other.crt")"; }

# The stand-ins keep one PEM per certificate in $STORE, named by fingerprint.
cat > "$stubs/security" <<'STUB'
#!/usr/bin/env bash
case "$1" in
    find-certificate) cat "$STORE"/* ;;
    delete-certificate) [[ -z "${STUB_CANCEL:-}" && "$2 $3" == "-t -Z" ]] && rm "$STORE/$4" ;;
esac
STUB
cat > "$stubs/powershell.exe" <<'STUB'
#!/usr/bin/env bash
for f in "$STORE"/*; do
    grep -q 'O *= *Simtabi LLC' <<<"$(openssl x509 -in "$f" -noout -subject)" || continue
    printf '%s\t%s\r\n' "${f##*/}" "$(openssl x509 -in "$f" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= //p')"
done
STUB
cat > "$stubs/certutil.exe" <<'STUB'
#!/usr/bin/env bash
[[ "$1 $2 $3" == "-user -delstore Root" ]] && rm "$STORE/$4"
STUB
cat > "$stubs/sudo" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -n ]]; then exit "${STUB_SUDO:-0}"; fi
exec "$@"
STUB
# shellcheck disable=SC2016  # expanded in the stub
printf '#!/usr/bin/env bash\nprintf "rebuilt\\n" >> "$STORE.rebuilt"\n' | tee "$stubs/update-ca-certificates" > "$stubs/update-ca-trust"
cat > "$stubs/uname" <<'STUB'
#!/usr/bin/env bash
case "$1" in -s) printf '%s\n' "$STUB_S" ;; -r) printf '%s\n' "${STUB_R:-6.8.0}" ;; esac
STUB
chmod +x "$stubs"/*

n=0
certs() { # HOME ARGS... with STUB_* from the caller's V array
    local h="$1"; shift
    env -i PATH="$stubs:/usr/bin:/bin" HOME="$user" MDB_HOME="$h" STORE="$store" "${V[@]}" bash scripts/certs "$@" 2>&1
}
has() { [[ -e "$store/$(fp "$1")" ]]; }

for platform in macos wsl; do
    V=(STUB_S=Darwin); [[ $platform == wsl ]] && V=(STUB_S=Linux STUB_R=6.6.36-microsoft-standard-WSL2)
    fill
    out="$(certs "$tmp/here" --list)" || vfail "$platform: --list failed: $out"
    grep -q "$(fp "$here")  dbpantry local web CA (mdb)  (this home)" <<<"$out" || vfail "$platform: --list does not mark this home's CA: $out"
    grep -q "$(fp "$old")  dbpantry local web CA (mdbdemo)  (not this home)" <<<"$out" || vfail "$platform: --list misses the old CA: $out"
    grep -q "$(fp "$tmp/other.crt")" <<<"$out" && vfail "$platform: --list claims a CA dbpantry did not make: $out"
    out="$(printf 'no\n' | certs "$tmp/here" --prune)" && vfail "$platform: --prune went on without PRUNE: $out"
    out="$(certs "$tmp/here" --prune </dev/null)" && vfail "$platform: --prune went on with no answer: $out"
    has "$old" || vfail "$platform: an unconfirmed --prune removed the old CA"
    out="$(printf 'PRUNE\n' | certs "$tmp/here" --prune)" || vfail "$platform: --prune failed: $out"
    has "$old" && vfail "$platform: the old CA is still trusted: $out"
    has "$here" || vfail "$platform: --prune removed this home's own CA"
    has "$tmp/other.crt" || vfail "$platform: --prune removed a CA dbpantry did not make"
    out="$(certs "$tmp/here" --prune </dev/null)" || vfail "$platform: a second --prune failed: $out"
    [[ "$out" == *"nothing to remove"* ]] || vfail "$platform: a second --prune did not say there is nothing to remove: $out"
    vinfo "$platform: lists both, removes only the old one, only on PRUNE"
    n=$(( n + 1 ))
done

# A cancelled macOS dialog is a failure, for prune and for untrust.
V=(STUB_S=Darwin STUB_CANCEL=1); fill
out="$(certs "$tmp/here" --prune --yes)" && vfail "a cancelled removal reported success: $out"
[[ "$out" == *"still trusted"* ]] || vfail "a cancelled removal does not say the CA is still trusted: $out"

# Linux, both store layouts.
for dir in usr/local/share/ca-certificates etc/pki/ca-trust/source/anchors; do
    sys="$tmp/sys$n"; mkdir -p "$sys/$dir"; V=(STUB_S=Linux MDB_TRUST_SYSROOT="$sys")
    cp "$here" "$sys/$dir/dbpantry-mdb-web-ca.crt"; cp "$old" "$sys/$dir/dbpantry-mdbdemo-web-ca.crt"
    cp "$tmp/other.crt" "$sys/$dir/dbpantry-other-web-ca.crt"; rm -f "$store.rebuilt"
    out="$(V+=(STUB_SUDO=1); certs "$tmp/here" --prune --yes </dev/null)" && vfail "$dir: --prune reported success with no way to ask for a sudo password: $out"
    [[ "$out" == *"run this in one: dbpantry certs prune"* ]] || vfail "$dir: no terminal: the failure does not say what to run: $out"
    out="$(certs "$tmp/here" --prune --yes </dev/null)" || vfail "$dir: --prune failed: $out"
    left="$(cd "$sys/$dir" && printf '%s ' *)"
    [[ "$left" == "dbpantry-mdb-web-ca.crt dbpantry-other-web-ca.crt " ]] || vfail "$dir: left behind: $left"
    [[ -s "$store.rebuilt" ]] || vfail "$dir: the store was not rebuilt"
    vinfo "Linux ($dir): only the old CA's file goes, and the store is rebuilt"
    n=$(( n + 1 ))
done

# Listing from a home with no certificates creates none.
mkdir -p "$tmp/empty"; cp .env.example "$tmp/empty/.env"; V=(STUB_S=Darwin); fill
certs "$tmp/empty" --list >/dev/null || vfail "--list failed in a home with no certificates"
[[ ! -e "$tmp/empty/certs" ]] || vfail "--list created certificates"
(( n == 4 )) || vfail "only $n platforms were tested"
