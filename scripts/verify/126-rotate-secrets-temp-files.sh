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
n="$(grep -cE '^[[:space:]]*new_secret_tmp(;|$)' "$f" || true)"
(( n >= 4 )) || vfail "rotate-secrets calls new_secret_tmp at $n site(s); expected the 4 (pg and mysql-family, superuser and projects)"
# In a $( ) the helper runs in a subshell and the trap never learns the name.
# shellcheck disable=SC2016 # a literal, as written in the script
sub="$(grep -nF '$(new_secret_tmp)' "$f" | grep -v '^[0-9]*:[[:space:]]*#' || true)"
[[ -z "$sub" ]] || vfail "new_secret_tmp is called in a command substitution, so the EXIT trap cannot see its file:
$sub"
# shellcheck disable=SC2016 # literals, as written in the script
grep -qF 'mktemp "$MDB_HOME/secrets/.rotate.XXXXXX"' "$f" \
    || vfail "new_secret_tmp does not make its file inside secrets/"
# The trap is a function (rotate_cleanup, below) so it can spare one file.
if ! grep -qE "^trap rotate_cleanup EXIT$" "$f" || ! sed -n '/^rotate_cleanup()/,/^}/p' "$f" | grep -q 'ROTATE_TMPS'; then
    vfail "rotate-secrets has no EXIT trap removing the new-password files it made"
fi
vinfo "new passwords are made in secrets/ by new_secret_tmp ($n call sites) and an EXIT trap removes leftovers"

# Once an ALTER has been sent, the server may hold the new password even if
# the script dies before the rename, so the trap must keep that file (the
# phase 5 review of pass 2): deleting it would lock the role out, its only
# copy gone. Each ALTER is preceded by rotate_altering "$tmp", and the trap
# leaves that one file in place and names it.
# shellcheck disable=SC2016 # literals, as written in the script
a="$(grep -cE '^[[:space:]]*rotate_altering "\$tmp"$' "$f" || true)"
(( a >= 4 )) || vfail "rotate-secrets marks $a ALTER site(s) with rotate_altering \"\$tmp\"; expected the 4"
grep -qE "^trap rotate_cleanup EXIT$" "$f" \
    || vfail "rotate-secrets' EXIT trap is not rotate_cleanup, which keeps a file whose ALTER was sent"
body="$(sed -n '/^rotate_cleanup()/,/^}/p' "$f")"
[[ "$body" == *ROTATE_ALTERING* ]] \
    || vfail "rotate_cleanup does not spare the file named by ROTATE_ALTERING"
# Behaviour: run the two helpers on their own and interrupt between ALTER and mv.
d="$(mktemp -d "${TMPDIR:-/tmp}/rot126.XXXXXX")"
add_cleanup "rm -rf '$d'"
mkdir -p "$d/secrets"
out="$(MDB_HOME="$d" bash -c '
    die() { echo "$*" >&2; exit 1; }
    log() { echo "$*" >&2; }
    eval "$(sed -n "/^ROTATE_TMPS=()/,/^trap rotate_cleanup EXIT$/p" "$1")"
    new_secret_tmp; spare="$tmp"
    new_secret_tmp; rotate_altering "$tmp"; kept="$tmp"
    printf "PATHS %s %s\n" "$spare" "$kept"
    exit 3' bash "$f" 2>&1 || true)"
spare="$(printf '%s\n' "$out" | sed -n 's/^PATHS //p' | awk '{print $1}')"
kept="$(printf '%s\n' "$out" | sed -n 's/^PATHS //p' | awk '{print $2}')"
[[ -n "$spare" && -n "$kept" ]] || vfail "could not run new_secret_tmp and rotate_altering on their own: $out"
[[ ! -e "$spare" ]] || vfail "the trap left $spare, whose ALTER was never sent"
[[ -e "$kept" ]] || vfail "the trap removed the file whose ALTER was sent; the role would be locked out"
grep -qF "$kept" <<<"$(printf '%s\n' "$out" | grep -v '^PATHS ')" || vfail "the trap kept the file but did not name it"
vinfo "an interrupt after an ALTER keeps that new password in secrets/ and names it; any other leftover is removed"

# The project scan reads secrets/ by suffix, so the temporary name is never
# taken for a project's password file.
grep -q '_user_password.txt"' src/internal/dashboard/snapshot.go \
    || vfail "the dashboard's project scan no longer matches by suffix; check that .rotate.* files are still ignored"
vinfo "the dashboard's project scan ignores .rotate.* files (it matches *_user_password.txt)"
