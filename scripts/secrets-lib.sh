#!/usr/bin/env bash
# shellcheck shell=bash
#
# External secret sources (design.md D-118). $MDB_HOME/secrets.refs names, for
# a file in secrets/, where its value lives:
#
#   pg_superuser_password.txt   op://Prod/pg/password
#   alert_webhook_token.txt     vault://secret/dbpantry/alerts#token
#   pgadmin_password.txt        sops://secrets.sops.yaml#pgadmin
#
#   op://VAULT/ITEM/[SECTION/]FIELD   1Password CLI 2.18+: op read --no-newline
#                                     (sign in, or OP_SERVICE_ACCOUNT_TOKEN)
#   vault://MOUNT/PATH#FIELD          HashiCorp Vault KV: vault kv get -mount -field
#                                     (VAULT_ADDR and a token, as vault reads them)
#   sops://FILE#KEY                   SOPS: sops decrypt --extract '["KEY"]' FILE,
#                                     FILE relative to the home
#
# Every consumer keeps reading secrets/; a reference only says where the file's
# value comes from. A value reaches the file through a pipe or a builtin,
# never as a command's argument. dbpantry never writes to a store.
#
# Sourced by scripts/secrets-pull, scripts/init and scripts/rotate-secrets.
# Needs MDB_HOME.

# The modes init gives the files: pgAdmin reads its own as uid 5050 (init),
# and an engine that runs its upstream image reads its root password as its own
# user (engine_unprivileged_secrets, design.md D-131).
mdb_secret_mode() {
    case "$1" in
        pgadmin_password.txt) printf '0644'; return ;;
    esac
    local lib unprivileged
    lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/engine-lib.sh"
    # shellcheck source=engine-lib.sh
    unprivileged="$( ( . "$lib" && engine_unprivileged_secrets ) 2>/dev/null || true)"
    if grep -qxF -- "$1" <<<"$unprivileged"; then
        printf '0644'
    else
        printf '0600'
    fi
}

mdb_secret_refs_file() { printf '%s/secrets.refs' "$MDB_HOME"; }

# Prints "FILE<TAB>REF" for each reference. A line starting with # is a
# comment; there are no trailing comments, since # also separates a vault or
# sops field. Returns 2, naming the line, for a file name outside secrets/ or a
# scheme it does not know, so nothing is fetched from a file it cannot read.
mdb_secret_refs() {
    local refs n=0 file ref extra
    refs="$(mdb_secret_refs_file)"
    [[ -f "$refs" ]] || return 0
    while read -r file ref extra || [[ -n "$file" ]]; do
        n=$(( n + 1 ))
        [[ -z "$file" || "$file" == \#* ]] && continue
        [[ -n "$ref" && -z "$extra" ]] || { printf 'secrets.refs line %d: expected FILE REFERENCE\n' "$n" >&2; return 2; }
        [[ "$file" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\.txt$ && "$file" != *..* ]] \
            || { printf 'secrets.refs line %d: %s is not a file name in secrets/\n' "$n" "$file" >&2; return 2; }
        case "$ref" in
            op://?*/?*/?*) ;;
            vault://?*/?*\#?*) ;;
            sops://?*\#?*) ;;
            *) printf 'secrets.refs line %d: %s is not an op://, vault:// or sops:// reference\n' "$n" "$ref" >&2; return 2 ;;
        esac
        printf '%s\t%s\n' "$file" "$ref"
    done < "$refs"
}

# The reference for one file, or nothing.
mdb_secret_ref() {
    local f r
    while IFS=$'\t' read -r f r; do
        [[ "$f" == "$1" ]] && { printf '%s' "$r"; return 0; }
    done < <(mdb_secret_refs 2>/dev/null)
    return 1
}

# Whether two secret files hold the same value. A trailing newline is not part
# of a value: init writes one after each password and the stores return none,
# and engines and clients read the files with it stripped. Read into the shell,
# never passed to a command.
mdb_secret_same() {
    local a b
    a="$(cat "$1")" && b="$(cat "$2")" && [[ "$a" == "$b" ]]
}

# Writes REF's value to OUT (no trailing newline), or returns non-zero and
# leaves OUT empty. Errors from the store's CLI go to stderr.
mdb_secret_fetch() {
    local ref="$1" out="$2" value rest mount path field file key
    case "$ref" in
        op://*)
            command -v op >/dev/null 2>&1 || { printf 'op (1Password CLI) is not installed\n' >&2; return 1; }
            value="$(op read --no-newline "$ref")" || return 1 ;;
        vault://*)
            command -v vault >/dev/null 2>&1 || { printf 'vault is not installed\n' >&2; return 1; }
            rest="${ref#vault://}"; field="${rest##*#}"; rest="${rest%#*}"
            mount="${rest%%/*}"; path="${rest#*/}"
            value="$(vault kv get -mount="$mount" -field="$field" "$path")" || return 1 ;;
        sops://*)
            command -v sops >/dev/null 2>&1 || { printf 'sops is not installed\n' >&2; return 1; }
            rest="${ref#sops://}"; key="${rest##*#}"; file="${rest%#*}"
            [[ "$file" == /* ]] || file="$MDB_HOME/$file"
            [[ -f "$file" ]] || { printf '%s does not exist\n' "$file" >&2; return 1; }
            value="$(sops decrypt --extract "[\"$key\"]" "$file")" || return 1 ;;
        *) return 2 ;;
    esac
    [[ -n "$value" ]] || { printf '%s is empty\n' "$ref" >&2; return 1; }
    printf '%s' "$value" > "$out"
}
