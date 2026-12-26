#!/usr/bin/env bash
#
# Stage 1: ownership and permissions.
#
# This must run before certificates are placed: PostgreSQL refuses to start if
# a server key is group- or world-readable, so the order in the s6 dependency
# graph is not cosmetic.

MDB_STAGE=mdb-perms
export MDB_STAGE
# The absolute path is correct inside the image; this tells shellcheck where
# to find the same file in the repository.
# shellcheck source=mdb-lib.sh
source /usr/local/lib/mdb/mdb-lib.sh

stage "fixing ownership and permissions"

install -d -o postgres -g postgres -m 0775 /var/run/postgresql
install -d -o postgres -g postgres -m 0700 "$MDB_CERT_DIR"
install -d -m 0755 "$MDB_CONF_DIR"
# /run survives a container restart: this start's convergence writes it again
# once it has finished (50-converge.sh, check 134).
rm -f /run/mdb/converged
# When this boot began, before PostgreSQL starts: 50-converge.sh takes no
# postmaster.pid older than it for this boot's (check 138).
install -d -m 0755 /run/mdb
: > /run/mdb/boot
install -d -m 0755 "$MDB_INITDB_DIR"

# The data directory itself is created and chmodded by the official entrypoint
# on first run. On subsequent runs we only correct the parent, never PGDATA, so
# we cannot fight the upstream initdb behaviour.
if [[ -d "$(dirname "$PGDATA_DIR")" ]]; then
    chown postgres:postgres "$(dirname "$PGDATA_DIR")" 2>/dev/null || true
fi

if pgdata_initialised; then
    stage "existing data directory detected at $PGDATA_DIR"
else
    stage "no data directory yet; the official entrypoint will run initdb"
fi
