#!/usr/bin/env bash
# verify: rotate-secrets writes each new password beside the file it replaces, inside secrets/, and removes it however the script ends
# tags: fast secrets security
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || vfail "no repository root"

# The 2026-12-07 audit, P16 (F-016). rotate-secrets made each new password with
# a bare mktemp, in the system temp directory, with no trap: an interrupt, or a
# next_value that failed, left a new password there, and the final mv crossed
# filesystems, so it was a copy and a delete rather than an atomic rename.
# New passwords now go through new_secret_tmp, which makes the file inside
# secrets/ (mode 0600, the same filesystem as its destination) and records it
# for an EXIT trap that removes whatever was not renamed into place.
f=scripts/rotate-secrets
[[ -f "$f" ]] || vfail "no $f"

bare="$(grep -nE '\$\(mktemp\)' "$f" || true)"
[[ -z "$bare" ]] || vfail "rotate-secrets still makes a password file with a bare mktemp (system temp dir):
$bare"
n="$(grep -c 'new_secret_tmp' "$f" || true)"
(( n >= 5 )) || vfail "rotate-secrets calls new_secret_tmp $n time(s) (defined once, used at 4 sites); expected at least 5"
# shellcheck disable=SC2016 # literals, as written in the script
grep -qF 'mktemp "$MDB_HOME/secrets/.rotate.XXXXXX"' "$f" \
    || vfail "new_secret_tmp does not make its file inside secrets/"
grep -qE "^trap '.*ROTATE_TMPS.*' EXIT" "$f" \
    || vfail "rotate-secrets has no EXIT trap removing the new-password files it made"
vinfo "new passwords are made in secrets/ by new_secret_tmp ($((n - 1)) call sites) and an EXIT trap removes leftovers"

# The project scan reads secrets/ by suffix, so the temporary name is never
# taken for a project's password file.
grep -q '_user_password.txt"' src/internal/dashboard/snapshot.go \
    || vfail "the dashboard's project scan no longer matches by suffix; check that .rotate.* files are still ignored"
vinfo "the dashboard's project scan ignores .rotate.* files (it matches *_user_password.txt)"
