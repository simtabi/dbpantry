#!/usr/bin/env bash
# verify: certs --trust installs only the web CA's root in each platform's store, finds it again by fingerprint, and never hands over a key
# tags: fast structure security
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# design.md D-112. Browsers refused every UI because Caddy's CA lived in its
# volume, which no host trust store knew. scripts/certs now generates a web CA
# in the home and `dbpantry certs trust` (scripts/certs --trust) installs its
# root. This runs that against stub system tools -- no real keychain, store or
# sudo is touched -- and asserts, per platform, the exact commands, that a
# second run is a no-op where the store can say so, that removal finds the
# certificate by fingerprint, and that no key file is ever passed to a tool.

tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-trust.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
home="$tmp/home"; stubs="$tmp/bin"; fakehome="$tmp/user"; log="$tmp/calls.log"
mkdir -p "$home" "$stubs" "$fakehome"
cp .env.example "$home/.env"
env -i PATH="/usr/bin:/bin" HOME="$fakehome" MDB_HOME="$home" bash scripts/certs >/dev/null 2>&1 \
    || vfail "scripts/certs failed in a scratch home"
root="$home/certs/web/root.crt"
[[ -s "$root" && -s "$home/certs/web/intermediate.crt" ]] || vfail "scripts/certs wrote no web CA"
fp="$(openssl x509 -in "$root" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g')"

for t in security sudo update-ca-certificates update-ca-trust certutil certutil.exe; do
    # shellcheck disable=SC2016  # $* and $STUB_LOG expand in the stub, not here
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "%s" "$*" >> "$STUB_LOG"\n' "$t" > "$stubs/$t"
done
# security find-certificate reports the root as present only when asked to.
cat > "$stubs/security" <<'STUB'
#!/usr/bin/env bash
printf 'security %s\n' "$*" >> "$STUB_LOG"
# STUB_KC, when set, holds the keychain's state: "cert" once the certificate is
# in it, "trusted" once its trust settings are too. As on macOS 27, a cancelled
# dialog (STUB_CANCEL) leaves the certificate there with no trust settings.
have="${STUB_HAVE:-}"
[[ -n "${STUB_KC:-}" && -s "$STUB_KC" ]] && have="$STUB_FP"
case "$1" in
    find-certificate) [[ -n "$have" ]] && printf 'SHA-1 hash: %s\n' "$have" ;;
    verify-cert) [[ -n "${STUB_HAVE:-}" ]] || grep -q trusted "${STUB_KC:-/dev/null}"; exit $? ;;
    add-trusted-cert)
        [[ -n "${STUB_KC:-}" ]] || exit 0
        printf 'cert\n' > "$STUB_KC"
        [[ -z "${STUB_CANCEL:-}" ]] || exit 1
        printf 'trusted\n' > "$STUB_KC" ;;
    delete-certificate) [[ -z "${STUB_KC:-}" ]] || : > "$STUB_KC" ;;
esac
exit 0
STUB
cat > "$stubs/uname" <<'STUB'
#!/usr/bin/env bash
case "$1" in -s) printf '%s\n' "$STUB_S" ;; -r) printf '%s\n' "${STUB_R:-6.8.0}" ;; esac
STUB
cat > "$stubs/wslpath" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' 'C:\dbp\root.crt'
STUB
chmod +x "$stubs"/*

# trust OS MODE [VAR=VALUE...] -- run scripts/certs --MODE on a stub platform;
# prints its output; the calls it made are in $log. Counted in a file, since
# most calls run in a $(...) subshell.
trust() {
    local os="$1" mode="$2"; shift 2
    : > "$log"
    printf '%s %s\n' "$os" "$mode" >> "$tmp/scenarios"
    env -i PATH="$stubs:/usr/bin:/bin" HOME="$fakehome" MDB_HOME="$home" STUB_LOG="$log" STUB_S="$os" "$@" \
        bash scripts/certs "--$mode" 2>&1
}
calls() { cat "$log"; }
# Matched with a here-string: a cat piped into `grep -q` can lose a match (check 118).
called() { grep "$@" <<<"$(calls)"; }

# --- macOS ----------------------------------------------------------------------
out="$(trust Darwin trust)"
kc="$fakehome/Library/Keychains/login.keychain-db"
called -qxF "security add-trusted-cert -r trustRoot -p ssl -k $kc $root" \
    || vfail "macOS: the root was not added to the login keychain as a trusted TLS root: $(calls | tr '\n' ';') / $out"
out="$(trust Darwin trust STUB_HAVE="$fp")"
called -q 'add-trusted-cert' && vfail "macOS: a second trust added the root again"
[[ "$out" == *"already in the login keychain"* ]] || vfail "macOS: a second trust did not say it was already trusted: $out"
# A cancelled password dialog is a failure that leaves nothing behind, and a
# certificate left in the keychain without trust (older versions did that) is
# trusted by the next run instead of passing as "already" there (D-149).
state="$tmp/keychain"; : > "$state"
out="$(trust Darwin trust STUB_KC="$state" STUB_FP="$fp" STUB_CANCEL=1)" && vfail "macOS: a cancelled dialog reported success: $out"
[[ ! -s "$state" ]] || vfail "macOS: a cancelled dialog left the root in the keychain, untrusted: $out"
[[ "$out" == *"not trusted"* ]] || vfail "macOS: a cancelled dialog does not say the CA is not trusted: $out"
printf 'cert\n' > "$state"
out="$(trust Darwin trust STUB_KC="$state" STUB_FP="$fp")" || vfail "macOS: trusting a root left untrusted in the keychain failed: $out"
grep -q trusted "$state" || vfail "macOS: a root in the keychain without trust passed as trusted: $out"
trust Darwin untrust >/dev/null
called -qxF "security delete-certificate -t -Z $fp $kc" || vfail "macOS: untrust did not delete the certificate and its trust settings (-t) by fingerprint: $(calls)"
vinfo "macOS: added to the login keychain as a trusted TLS root once, removed by fingerprint"

# --- Linux, Debian family, with a browser NSS database ------------------------------
sys="$tmp/sys-deb"; mkdir -p "$sys/usr/local/share/ca-certificates" "$fakehome/.pki/nssdb"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null
dst="$sys/usr/local/share/ca-certificates/dbpantry-mdb-web-ca.crt"
called -qxF "sudo cp $root $dst" || vfail "Debian: the root was not copied into the store: $(calls | tr '\n' ';')"
called -qxF "sudo update-ca-certificates" || vfail "Debian: update-ca-certificates did not run"
called -qxF "certutil -d sql:$fakehome/.pki/nssdb -A -t C,, -n dbpantry-mdb-web-ca -i $root -f /dev/null" \
    || vfail "Debian: the browsers' NSS database was not updated: $(calls | tr '\n' ';')"
trust Linux untrust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "sudo rm -f $dst" || vfail "Debian: untrust did not remove the store file"
rm -rf "$fakehome/.pki"
vinfo "Linux (Debian): system store and NSS database, through sudo"

# --- Linux, Chrome's store ------------------------------------------------------------
# design.md D-150. Chrome does not read the system store. It reads ~/.pki/nssdb
# when that exists and the XDG data directory's pki/nssdb otherwise, which is
# where a new installation makes it.
sys="$tmp/sys-chrome"; mkdir -p "$sys/usr/local/share/ca-certificates" "$sys/usr/bin"
xdg="$fakehome/.local/share/pki/nssdb"; mkdir -p "$xdg"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "certutil -d sql:$xdg -A -t C,, -n dbpantry-mdb-web-ca -i $root -f /dev/null" \
    || vfail "Chrome: the store it makes in ~/.local/share/pki was not updated: $(calls | tr '\n' ';')"
trust Linux untrust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "certutil -d sql:$xdg -D -n dbpantry-mdb-web-ca -f /dev/null" \
    || vfail "Chrome: untrust left the CA in ~/.local/share/pki: $(calls | tr '\n' ';')"
rm -rf "$fakehome/.local"
# Installed and never started, so it has no store yet: make the one every version reads.
printf '#!/bin/sh\n' > "$sys/usr/bin/google-chrome"; chmod +x "$sys/usr/bin/google-chrome"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "certutil -d sql:$fakehome/.pki/nssdb -N --empty-password" \
    || vfail "Chrome, never started: no store was made for it: $(calls | tr '\n' ';')"
called -qxF "certutil -d sql:$fakehome/.pki/nssdb -A -t C,, -n dbpantry-mdb-web-ca -i $root -f /dev/null" \
    || vfail "Chrome, never started: the CA was not added to its new store: $(calls | tr '\n' ';')"
rm -rf "$fakehome/.pki"
# Without certutil, as Ubuntu comes, Chrome cannot be told: say so and fail.
nocert="$tmp/nocert"; mkdir -p "$nocert"
ln -s /usr/bin/* /bin/* "$nocert/" 2>/dev/null || true
rm -f "$nocert/certutil"; for f in "$stubs"/*; do [[ "${f##*/}" == certutil ]] || ln -sf "$f" "$nocert/"; done
if out="$(trust Linux trust MDB_TRUST_SYSROOT="$sys" PATH="$nocert")"; then
    vfail "Chrome with no certutil: trust reported success while Chrome still refuses the pages: $out"
fi
grep -q 'libnss3-tools' <<<"$out" || vfail "Chrome with no certutil: the message does not name the package to install: $out"
called -qxF "sudo update-ca-certificates" || vfail "Chrome with no certutil: the system store was not updated"
rm -f "$sys/usr/bin/google-chrome"
trust Linux trust MDB_TRUST_SYSROOT="$sys" PATH="$nocert" >/dev/null \
    || vfail "a machine with no browser failed for want of certutil"
vinfo "Linux (Chrome): its own store in either place, made when missing; no certutil is a failure that names the package"

# --- Linux, every other browser -------------------------------------------------------
# design.md D-158. Firefox keeps a store in each profile, and a browser from a
# snap or a flatpak has a home directory of its own, so neither reads the two
# stores above. Each kind of place gets the root, and untrust takes it back.
sys="$tmp/sys-all"; mkdir -p "$sys/usr/local/share/ca-certificates" "$sys/snap/bin" "$sys/usr/bin"
stores=(
    "$fakehome/.mozilla/firefox/ab12.default-release"
    "$fakehome/.mozilla/firefox/cd34.work profile"
    "$fakehome/.config/mozilla/firefox/ef56.default"
    "$fakehome/.librewolf/gh78.default"
    "$fakehome/snap/firefox/common/.mozilla/firefox/ij90.default"
    "$fakehome/.var/app/org.mozilla.firefox/.mozilla/firefox/kl12.default"
    "$fakehome/.var/app/org.mozilla.firefox/config/mozilla/firefox/mn34.default"
    "$tmp/elsewhere/profile"
    "$fakehome/snap/chromium/current/.pki/nssdb"
    "$fakehome/snap/chromium/current/.local/share/pki/nssdb"
    "$fakehome/.var/app/com.brave.Browser/.pki/nssdb"
    "$fakehome/.var/app/org.chromium.Chromium/data/pki/nssdb"
)
for d in "${stores[@]}"; do mkdir -p "$d"; : > "$d/cert9.db"; done
# A profile kept outside Firefox's directory is named in full in profiles.ini.
printf '[Profile0]\nIsRelative=1\nPath=ab12.default-release\n[Profile1]\nIsRelative=0\nPath=%s\n' "$tmp/elsewhere/profile" \
    > "$fakehome/.mozilla/firefox/profiles.ini"
# Not a profile: Firefox keeps these beside them, with no certificate store.
mkdir -p "$fakehome/.mozilla/firefox/Crash Reports"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null || vfail "every browser: trust failed: $(calls | tr '\n' ';')"
for d in "${stores[@]}"; do
    called -qxF "certutil -d sql:$d -A -t C,, -n dbpantry-mdb-web-ca -i $root -f /dev/null" || vfail "a browser's store was not updated: $d"
done
(( $(called -c '^certutil .* -A ') == ${#stores[@]} )) || vfail "stores written: $(called -c '^certutil .* -A '), expected ${#stores[@]}: $(calls | tr '\n' ';')"
trust Linux untrust MDB_TRUST_SYSROOT="$sys" >/dev/null
for d in "${stores[@]}"; do
    called -qxF "certutil -d sql:$d -D -n dbpantry-mdb-web-ca -f /dev/null" || vfail "untrust left the CA in a browser's store: $d"
done
# One store that refuses (a Firefox primary password locks it) fails the run and
# is named, and the others still get the root.
cp "$stubs/certutil" "$tmp/certutil.held"
cat >> "$stubs/certutil" <<'STUB'
[[ "$*" == *ab12* && "$*" == *" -A "* ]] && exit 255
exit 0
STUB
out="$(trust Linux trust MDB_TRUST_SYSROOT="$sys")" && vfail "a store that refused the root passed as trusted: $out"
grep -q "ab12.default-release): could not write" <<<"$out" || vfail "the store that refused the root is not named: $out"
for d in "${stores[@]:1}"; do
    called -qF "certutil -d sql:$d -A" || vfail "one store that refused stopped the others: $d"
done
called -qF "certutil -d sql:${stores[0]} -D" || vfail "the store that refused keeps the root, untrusted"
cp "$tmp/certutil.held" "$stubs/certutil"
# A root imported by hand has the name Firefox gave it. It is trusted already,
# so nothing is added (a locked store would refuse it), and untrust finds it.
hand="dbpantry local web CA (mdb) - Simtabi LLC"
cat >> "$stubs/certutil" <<STUB
case "\$*" in
    *"ab12"*" -L") printf '%-60s %s\n' "$hand" "\${STUB_FLAGS:-CT,,}" ;;
    *"ab12"*" -L -n $hand -a") cat "$root" ;;
esac
STUB
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null || vfail "a root imported by hand: trust failed"
called -qF "certutil -d sql:${stores[0]} -A" && vfail "a root imported by hand was added again"
trust Linux trust MDB_TRUST_SYSROOT="$sys" STUB_FLAGS=",," >/dev/null || vfail "a root imported without trust: trust failed"
called -qF "certutil -d sql:${stores[0]} -A" || vfail "a root imported by hand without trust passed as trusted"
trust Linux untrust MDB_TRUST_SYSROOT="$sys" >/dev/null && vfail "untrust passed while the store still lists the root"
called -qxF "certutil -d sql:${stores[0]} -D -n $hand -f /dev/null" || vfail "untrust did not find a root imported by hand: $(calls | grep ab12)"
mv "$tmp/certutil.held" "$stubs/certutil"
# Firefox alone, with no certutil: a failure too, not a silent success.
rm -rf "$fakehome/snap" "$fakehome/.var" "$fakehome/.config" "$fakehome/.librewolf"
out="$(trust Linux trust MDB_TRUST_SYSROOT="$sys" PATH="$nocert")" && vfail "Firefox with no certutil: trust reported success: $out"
grep -q 'libnss3-tools' <<<"$out" || vfail "Firefox with no certutil: the message does not name the package: $out"
# Installed and never started, it has no profile to write: say so, but Ubuntu
# ships Firefox, so that is no failure for someone who uses another browser.
rm -rf "$fakehome/.mozilla"
printf '#!/bin/sh\n' > "$sys/snap/bin/firefox"; chmod +x "$sys/snap/bin/firefox"
out="$(trust Linux trust MDB_TRUST_SYSROOT="$sys")" || vfail "a Firefox that was never started failed trust: $out"
grep -q 'firefox has not been started.*run this again' <<<"$out" || vfail "a Firefox that was never started is not mentioned: $out"
# Brave reads the same store as Chrome, so it is prepared the same way.
rm -f "$sys/snap/bin/firefox"; printf '#!/bin/sh\n' > "$sys/usr/bin/brave-browser"; chmod +x "$sys/usr/bin/brave-browser"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "certutil -d sql:$fakehome/.pki/nssdb -A -t C,, -n dbpantry-mdb-web-ca -i $root -f /dev/null" \
    || vfail "Brave, never started: no store was made for it: $(calls | tr '\n' ';')"
rm -rf "$fakehome/.pki"
vinfo "Linux (every browser): ${#stores[@]} stores of Firefox, its forks, snaps and flatpaks written and cleaned; one that refuses is named and fails"

# --- Linux, Fedora family -------------------------------------------------------------
sys="$tmp/sys-rh"; mkdir -p "$sys/etc/pki/ca-trust/source/anchors"
trust Linux trust MDB_TRUST_SYSROOT="$sys" >/dev/null
called -qxF "sudo cp $root $sys/etc/pki/ca-trust/source/anchors/dbpantry-mdb-web-ca.crt" \
    || vfail "Fedora: the root was not copied into the anchors: $(calls | tr '\n' ';')"
called -qxF "sudo update-ca-trust" || vfail "Fedora: update-ca-trust did not run"
called -q certutil && vfail "Fedora: certutil ran with no NSS database"
vinfo "Linux (Fedora): anchors and update-ca-trust; no NSS database, no certutil"

# --- Linux with no known store: a clear failure, not a silent success -------------------
if out="$(trust Linux trust MDB_TRUST_SYSROOT="$tmp/sys-none")"; then
    vfail "a Linux system with no trust store reported success: $out"
fi
[[ "$out" == *"no system trust store found"* ]] || vfail "no store: the failure does not say why: $out"

# --- Debian without the ca-certificates package: the directory exists, the tool does not --
sys="$tmp/sys-bare"; mkdir -p "$sys/usr/local/share/ca-certificates"
mv "$stubs/update-ca-certificates" "$tmp/held"
if out="$(trust Linux trust MDB_TRUST_SYSROOT="$sys")"; then
    vfail "Debian without update-ca-certificates reported success: $out"
fi
called -q '^sudo' && vfail "Debian without update-ca-certificates: the root was copied into a store nothing rebuilds: $(calls | tr '\n' ';')"
[[ "$out" == *"no system trust store found"* ]] || vfail "Debian without update-ca-certificates: the failure does not say why: $out"
mv "$tmp/held" "$stubs/update-ca-certificates"

# --- WSL: the Windows user store ------------------------------------------------------
trust Linux trust STUB_R="6.6.36-microsoft-standard-WSL2" >/dev/null
called -qxF 'certutil.exe -user -addstore Root C:\dbp\root.crt' \
    || vfail "WSL: the root was not added to the Windows user Root store: $(calls | tr '\n' ';')"
called -q '^sudo' && vfail "WSL: sudo ran, but the browsers are Windows'"
trust Linux untrust STUB_R="6.6.36-microsoft-standard-WSL2" >/dev/null
called -qxF "certutil.exe -user -delstore Root $fp" || vfail "WSL: untrust did not delete by fingerprint"
vinfo "WSL: the Windows user Root store, removed by fingerprint"

# --- Anything else: refused, with the file to import by hand ------------------------------
out="$(trust FreeBSD trust)" && vfail "an unsupported system reported success: $out"
[[ "$out" == *"$root"* ]] || vfail "an unsupported system was not told which file to import: $out"

# No platform is ever handed a key.
for k in root.key intermediate.key; do
    [[ -s "$home/certs/web/$k" ]] || vfail "the web CA has no $k to guard"
done
trust Darwin trust >/dev/null
called -qE '\.key( |$)' && vfail "a key file was passed to a trust tool: $(calls)"
scenarios="$(grep -c . "$tmp/scenarios")"
(( scenarios >= 28 )) || vfail "only $scenarios trust scenarios ran"
vinfo "$scenarios scenarios: no key is ever handed to a trust store"
