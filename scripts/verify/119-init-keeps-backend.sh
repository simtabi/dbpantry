#!/usr/bin/env bash
# verify: `MDB_BACKEND=<backend> make init` writes the backend into the new .env, and a plain init leaves the template's default (no container)
# tags: incus kubernetes fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# docs/guides/incus.md names `MDB_BACKEND=incus make init` as one way to pick
# the backend, but init only copied .env.example, so the next `make up` (which
# reads the backend from .env) ran on Docker instead. Seen 2026-12-02 in a live
# Incus run: the stack came up healthy under Docker and no Incus instance
# existed (design.md D-131).

cd "$MDB_ROOT" || exit 1
home="$(mktemp -d "${TMPDIR:-/tmp}/mdb-init-backend.XXXXXX")" || vfail "mktemp failed"
add_cleanup "rm -rf '$home'"

# init ends with check-env, which may refuse on this host's ports; the .env is
# written before it, and the .env is what this check reads.
MDB_HOME="$home/incus" MDB_BACKEND=incus scripts/init >"$home/incus.log" 2>&1 || true
[[ -s "$home/incus/.env" ]] || vfail "init wrote no .env in a fresh home: $(tail -3 "$home/incus.log")"
got="$(mdb_env_get MDB_BACKEND "$home/incus/.env")"
[[ "$got" == incus ]] || vfail "MDB_BACKEND=incus make init left MDB_BACKEND as '${got:-unset}' in .env, so make up runs on Compose"
n="$(grep -cE '^MDB_BACKEND=' "$home/incus/.env")"
(( n == 1 )) || vfail "init wrote $n active MDB_BACKEND lines; expected exactly one"

# Without the variable the template is copied as it is: the backend stays the
# commented-out default, so nothing is chosen for the operator.
( unset MDB_BACKEND; MDB_HOME="$home/plain" scripts/init >"$home/plain.log" 2>&1 || true )
[[ -s "$home/plain/.env" ]] || vfail "a plain init wrote no .env: $(tail -3 "$home/plain.log")"
[[ -z "$(mdb_env_get MDB_BACKEND "$home/plain/.env")" ]] || vfail "a plain init set MDB_BACKEND although none was asked for"

# An unknown backend is refused, not written.
MDB_HOME="$home/bad" MDB_BACKEND=nosuch scripts/init >"$home/bad.log" 2>&1 && vfail "init accepted MDB_BACKEND=nosuch"
[[ -z "$(mdb_env_get MDB_BACKEND "$home/bad/.env" 2>/dev/null)" ]] || vfail "init wrote MDB_BACKEND=nosuch into .env"

vinfo "init writes MDB_BACKEND=incus when asked, leaves the default otherwise, and refuses an unknown backend"
