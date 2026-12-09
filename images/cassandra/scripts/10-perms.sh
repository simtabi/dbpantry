#!/usr/bin/env bash
MDB_STAGE=mdb-perms
export MDB_STAGE
# shellcheck source=mdb-lib.sh
source /usr/local/lib/mdb/mdb-lib.sh

stage "fixing ownership and permissions"
install -d -o cassandra -g cassandra -m 0700 "$MDB_DATA_DIR"
install -d -m 0755 /run/mdb
# /run survives a container restart: a marker from the last boot would make the
# node healthy before this boot's credential is settled (30-provision.sh).
rm -f /run/mdb/provisioned
# /mdb/overrides is an input: a read-only mount (the Compose bind mount, a
# Kubernetes ConfigMap) or the image's own empty directory. Never chmod it; on
# a read-only mount that fails and stops the container.
[ -d /mdb/overrides ] || install -d -m 0755 /mdb/overrides
