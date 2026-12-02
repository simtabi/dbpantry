#!/usr/bin/env bash
# verify: no MySQL-family file setting points into /dev, so the official entrypoint never chowns /dev (no container)
# tags: mysql mariadb incus fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The official MySQL and MariaDB entrypoints collect the directory of each
# file setting (general-log-file, slow-query-log-file, pid-file, ...) and,
# running as root, `find DIR ! -user mysql -exec chown mysql`. dbpantry set
# slow_query_log_file = /dev/stderr, so DIR was /dev: under Docker that quietly
# handed /dev/null, /dev/tty and the rest to the mysql user; in an
# unprivileged Incus container the chown failed and the entrypoint restarted
# for ever (2026-12-02, design.md D-131). Nor may it be a symlink to
# /dev/stderr: mysqld reopens the path as mysql, and where the container's
# output is a terminal owned by root (Incus) it cannot, and exits. The slow log
# is a plain file that the mdb-slowlog service follows onto the output.

cd "$MDB_ROOT" || exit 1
conf=images/_shared/mysql-family/scripts/20-conf.sh
[[ -f "$conf" ]] || vfail "$conf is missing"
n=0 bad=""
while IFS= read -r line; do
    n=$(( n + 1 ))
    if [[ "$line" =~ _(file|dir|socket)[[:space:]]*=[[:space:]]*/dev/ ]]; then
        bad+="      $line"$'\n'
    fi
done < <(grep -E "printf '[a-z_-]+(_file|_dir|socket)[[:space:]]*=" "$conf" || true)
(( n >= 1 )) || vfail "found no file setting in $conf; the scan no longer matches how it writes them"
[[ -z "$bad" ]] || vfail "a MySQL-family file setting points into /dev, which the official entrypoint then chowns:
${bad}       point it at a file of its own, which mdb-slowlog follows onto the output"
grep -q '/dev/stderr' <(grep -v '^[[:space:]]*#' "$conf") && vfail "$conf still sends a log to /dev/stderr by path"
# Nor may the error log name a destination by a bare word. MySQL reads
# `log_error = stderr` as a file name, ./stderr.err in the data directory, so
# the error log (and its "ready for connections") never reached the container's
# output, under Docker or Incus (found 2026-12-02 on Incus, design.md D-131).
# Left unset, both engines write it to the stderr they inherit.
grep -E "printf '[[:space:]]*log_error[[:space:]]*=" "$conf" >/dev/null \
    && vfail "$conf sets log_error, which MySQL takes as a file name in the data directory; leave it unset so the error log goes to the inherited stderr"
s6=images/_shared/mysql-family/s6/mdb-slowlog
[[ -f "$s6/run" && "$(cat "$s6/type")" == longrun ]] || vfail "no mdb-slowlog longrun follows the slow log onto the container's output"
[[ -e images/_shared/mysql-family/user-bundles.d/user/contents.d/mdb-slowlog ]] || vfail "mdb-slowlog is not in the user bundle, so s6 never starts it"
grep -qF 'tail -n0 -F' images/_shared/mysql-family/scripts/run-slowlog.sh || vfail "run-slowlog.sh does not follow the slow log"
for df in images/mysql/Dockerfile images/mariadb/Dockerfile; do
    grep -q 's6-rc.d/mdb-slowlog/run' "$df" || vfail "$df does not make mdb-slowlog's run executable"
done
vinfo "no MySQL-family file setting points into /dev ($n inspected); log_error is unset; the slow log is a file the mdb-slowlog service follows onto the output"
