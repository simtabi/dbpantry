# shellcheck shell=bash
# Backup encryption with age (design.md D-113).
#
# A dump is encrypted to the public key(s) in MDB_BACKUP_AGE_RECIPIENT, which
# are not secret: every place that writes a dump may hold them, and an operator
# may give only their own public key and keep the private one off the server.
# The private key is read only to restore, on the host, from
# MDB_BACKUP_AGE_IDENTITY_FILE (default keys/backup.age-identity in the
# instance home) -- outside secrets/, because the backup sidecars mount all of
# secrets/.
#
# Where age runs: inside a dbpantry image, the image's own (built from its tag
# by images/_shared/gotools). On the host, MDB_BACKUP_AGE_TOOL decides: host
# (the host's age), image (age in the cli image, through the runtime), or auto
# (the host's when it has one, else the image's).
#
# Every function takes the env file to read, so the caller's own .env decides.

# mdb_age_enabled ENV_FILE -- MDB_BACKUP_ENCRYPT=true.
mdb_age_enabled() { [[ "$(mdb_env_get MDB_BACKUP_ENCRYPT "$1")" == true ]]; }

# mdb_age_recipients ENV_FILE -- the recipients, one per line (space or comma
# separated in .env).
mdb_age_recipients() {
    mdb_env_get MDB_BACKUP_AGE_RECIPIENT "$1" | tr -s ', ' '\n' | awk 'NF'
}

# mdb_age_recipients_valid ENV_FILE -- at least one recipient, and every one an
# X25519 age public key (age1 + 58 bech32 characters).
mdb_age_recipients_valid() {
    local r n=0
    while IFS= read -r r; do
        [[ "$r" =~ ^age1[qpzry9x8gf2tvdw0s3jn54khce6mua7l]{58}$ ]] || return 1
        n=$(( n + 1 ))
    done < <(mdb_age_recipients "$1")
    (( n > 0 ))
}

# mdb_age_identity_file ENV_FILE -- the private key's path, absolute.
mdb_age_identity_file() {
    local f
    f="$(mdb_env_get MDB_BACKUP_AGE_IDENTITY_FILE "$1")"
    f="${f:-keys/backup.age-identity}"
    case "$f" in
        /*) printf '%s' "$f" ;;
        *) printf '%s/%s' "$(mdb_instance_dir)" "$f" ;;
    esac
}

# _mdb_age_where ENV_FILE -- native (in a container, or the host's age) or image.
_mdb_age_where() {
    if [[ "${MDB_IN_CONTAINER:-0}" == 1 ]]; then printf native; return; fi
    local tool="${MDB_BACKUP_AGE_TOOL:-$(mdb_env_get MDB_BACKUP_AGE_TOOL "$1")}"
    case "${tool:-auto}" in
        host) printf native ;;
        image) printf image ;;
        *) if command -v age >/dev/null 2>&1; then printf native; else printf image; fi ;;
    esac
}

# _mdb_age_image -- the cli image, which carries age.
_mdb_age_image() { mdb_image cli dev; }

# mdb_age_encrypt ENV_FILE IN OUT -- OUT is IN encrypted; IN is left in place.
mdb_age_encrypt() {
    local env="$1" in="$2" out="$3" r args=()
    while IFS= read -r r; do args+=(-r "$r"); done < <(mdb_age_recipients "$env")
    (( ${#args[@]} )) || { printf 'age: MDB_BACKUP_AGE_RECIPIENT is empty\n' >&2; return 1; }
    if [[ "$(_mdb_age_where "$env")" == native ]]; then
        command -v age >/dev/null 2>&1 || { printf 'age: not installed here\n' >&2; return 1; }
        age "${args[@]}" -o "$out" "$in"
    else
        mdb_ctr run --rm -i --network none --entrypoint age "$(_mdb_age_image)" "${args[@]}" < "$in" > "$out"
    fi
}

# mdb_age_decrypt ENV_FILE IN -- IN decrypted, on stdout. Refuses, naming the
# file, when the private key is missing.
mdb_age_decrypt() {
    local env="$1" in="$2" id
    id="$(mdb_age_identity_file "$env")"
    [[ -s "$id" ]] || { printf 'age: %s is encrypted, and its private key %s is missing (MDB_BACKUP_AGE_IDENTITY_FILE)\n' "$in" "$id" >&2; return 1; }
    if [[ "$(_mdb_age_where "$env")" == native ]]; then
        age -d -i "$id" "$in"
    else
        mdb_ctr run --rm -i --network none -v "$id:/run/age/identity:ro" --entrypoint age \
            "$(_mdb_age_image)" -d -i /run/age/identity < "$in"
    fi
}

# mdb_age_check ENV_FILE IN -- the private key opens IN, checked before anything
# is changed: age reads the header first, so a missing or wrong key fails at
# once, and only the first byte of plaintext is read.
mdb_age_check() {
    local err first
    err="$(mktemp "${TMPDIR:-/tmp}/mdb-age.XXXXXX")" || return 1
    first="$(mdb_age_decrypt "$1" "$2" 2>"$err" | head -c 1 | od -An -tx1 | tr -d ' \n')"
    if [[ -n "$first" ]]; then rm -f "$err"; return 0; fi
    if [[ -s "$err" ]]; then cat "$err" >&2; else printf 'age: could not decrypt %s\n' "$2" >&2; fi
    rm -f "$err"
    return 1
}

# mdb_dump_stream ENV_FILE FILE -- a dump's plain contents on stdout, whatever
# it was written as: .zst.age, .age, .zst or plain.
mdb_dump_stream() {
    case "$2" in
        *.zst.age) mdb_age_decrypt "$1" "$2" | zstd -dc ;;
        *.age)     mdb_age_decrypt "$1" "$2" ;;
        *.zst)     zstd -dc "$2" ;;
        *)         cat "$2" ;;
    esac
}
