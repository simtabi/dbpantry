#!/usr/bin/env bash
# verify: the off-site push skips, and names, dumps the pushing user cannot read, instead of failing the whole push; check-env warns when plaintext dumps meet an S3 push
# tags: fast backup security
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-007. A host `make backup` writes plaintext dumps 0600
# (private to the operator), into the same directory the backup sidecar pushes
# to S3 as the engine's uid. On Linux the sidecar cannot read them, and before
# this, one unreadable file failed the whole push. mdb_backup_unreadable lists
# them as rclone filter rules, so the push copies everything else and names
# what it left to the host's own push.

# shellcheck source=../env-lib.sh
. scripts/env-lib.sh
declare -F mdb_backup_unreadable >/dev/null \
    || vfail "scripts/env-lib.sh has no mdb_backup_unreadable"

if [[ "$(id -u)" == 0 ]]; then
    vskip "running as root, which reads a mode-000 file; the filter cannot be exercised"
fi

dir="$(mktemp -d "${TMPDIR:-/tmp}/mdb-unreadable.XXXXXX")" || vfail "mktemp failed"
trap 'chmod -R u+rwx "$dir" 2>/dev/null; rm -rf "$dir"' EXIT
printf 'x' > "$dir/pg_app_20261207T000000Z.dump.zst"
printf 'x' > "$dir/pg_app_20261207T000000Z.dump.zst.sha256"
printf 'x' > "$dir/pg_secret_20261207T000000Z.dump.zst"
printf 'x' > "$dir/pg_odd[1]_20261207T000000Z.dump.zst"
chmod 000 "$dir/pg_secret_20261207T000000Z.dump.zst" "$dir/pg_odd[1]_20261207T000000Z.dump.zst"

out="$(mdb_backup_unreadable "$dir")" || vfail "mdb_backup_unreadable failed"
n="$(grep -c . <<< "$out" || true)"
[[ "$n" == 2 ]] || vfail "expected 2 filter rules for the 2 unreadable files, got $n:
$out"
grep -qxF -- '- /pg_secret_20261207T000000Z.dump.zst' <<< "$out" \
    || vfail "the unreadable dump is not excluded: $out"
grep -qxF -- '- /pg_odd\[1\]_20261207T000000Z.dump.zst' <<< "$out" \
    || vfail "a name with glob characters is not escaped for rclone: $out"
grep -q 'pg_app_' <<< "$out" && vfail "a readable dump was excluded: $out"
vinfo "4 files: the 2 unreadable ones become rclone exclude rules, glob characters escaped"

# A directory the pushing user cannot enter is excluded whole: find cannot
# list it, so without a rule rclone fails on it (found in the phase 5 review).
mkdir "$dir/locked"
printf 'x' > "$dir/locked/pg_x_20261207T000000Z.dump.zst"
chmod 000 "$dir/locked"
out="$(mdb_backup_unreadable "$dir")" || vfail "mdb_backup_unreadable failed with an unreadable directory"
grep -qxF -- '- /locked/**' <<< "$out" || vfail "an unreadable directory is not excluded: $out"
chmod 700 "$dir/locked"
vinfo "an unreadable directory becomes one exclude rule for everything under it"

# A backups directory a host run creates while dumps are encrypted is one the
# sidecar can enter (0755); with encryption off it stays 0700.
# shellcheck disable=SC2016 # a literal $BACKUP_DIR, as written in scripts/backup
grep -qF '(umask 022; mkdir -p "$BACKUP_DIR")' scripts/backup \
    || vfail "scripts/backup creates the backups directory 0700 even when dumps are encrypted, so the sidecar cannot list it"

# The push uses it, says what it skipped, and still fails on any other error.
grep -q 'mdb_backup_unreadable' scripts/backup || vfail "scripts/backup does not filter unreadable files"
grep -qE 'rclone copy .*--filter-from' scripts/backup || vfail "the rclone push does not read the filter"
grep -q 'not readable' scripts/backup || vfail "the push does not name the files it skipped"
grep -q 'the off-site push FAILED' scripts/backup || vfail "a failed push no longer fails"

# check-env warns about the combination that leaves files for the host push.
grep -q 'skips plaintext host dumps' scripts/check-env \
    || vfail "check-env does not warn that plaintext host dumps are skipped by the sidecar's push"
vinfo "scripts/backup pushes with the filter and names what it skipped; check-env warns"

# The filter file is removed however the script ends: a die after the push,
# an error, or Ctrl-C all leave through the EXIT trap (F-037).
grep -qE "^trap '.*rm -f \"\\\$\{PUSH_FILTER:-\}\".*' EXIT" scripts/backup \
    || vfail "the EXIT trap does not remove the push filter file, so a die or an interrupt leaves it in \$TMPDIR"
# shellcheck disable=SC2016 # a literal $(mktemp, as written in scripts/backup
grep -qF 'PUSH_FILTER="$(mktemp' scripts/backup || vfail "the push filter is not recorded in PUSH_FILTER for the EXIT trap"
vinfo "the push filter file is removed by the EXIT trap"
