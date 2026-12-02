#!/usr/bin/env bash
#
# Follows the slow query log onto the container's output (spec section 6:
# every engine logs to stdout), on every runtime.
#
# mysqld writes the slow log by OPENING a path. It used to be /dev/stderr,
# which the official entrypoint then chowned with the rest of /dev, and which
# mysqld, running as mysql, cannot reopen where the container's output is a
# terminal owned by root (Incus: /dev/pts/0, mode 0600), so MySQL exited at
# every start there (design.md D-131, check 115). Now it writes a plain file
# in a directory of its own (20-conf.sh), and this service, as root, follows
# it onto its own stdout, which s6 passes to the container's. The file lives
# on the container's filesystem, so it is emptied past a size limit.
set -u

f=/run/mdb-log/slow.log
max_bytes=$(( 64 * 1024 * 1024 ))

# The slow log is off (MDB_<ENGINE>_SLOW_SECONDS=0): 20-conf.sh made no file.
[[ -e "$f" ]] || exec sleep infinity

tail -n0 -F "$f" &
tailer=$!
trap 'kill "$tailer" 2>/dev/null; exit 0' TERM INT
while kill -0 "$tailer" 2>/dev/null; do
    sleep 60 &
    wait $!
    size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
    (( size > max_bytes )) && : > "$f"
done
