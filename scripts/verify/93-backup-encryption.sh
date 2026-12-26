#!/usr/bin/env bash
# verify: with MDB_BACKUP_ENCRYPT=true every dump is age ciphertext with no plaintext beside it, restores only with the private key, and the key never reaches a container
# tags: backup security pg
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
need_dbpantry

# Production readiness phase 1 (.claude/design/dbpantry/prod-ready, design.md
# D-113). MDB_BACKUP_ENCRYPT was reserved and did nothing: dumps and their S3
# copies were plaintext. Now each dump is encrypted with age to the public key
# in MDB_BACKUP_AGE_RECIPIENT; the private key lives in keys/, which no
# container mounts, and only restore and verify-backups read it, on the host.
# Both ways of reaching age are run: the host's own binary and the cli image.
need_image "$(image_name pg)"
need_image "$(image_name cli)"

scratch_stack "pg,backup"
home="$SCRATCH_HOME"
dumps="$home/backups"
id_file="$home/keys/backup.age-identity"

# 1. check-env refuses encryption with no public key, or a malformed one.
printf '\n# check 93\nMDB_BACKUP_ENCRYPT=true\n' >> "$home/.env"
scratch_run scripts/check-env --quiet >/dev/null 2>&1 \
    && vfail "check-env accepted MDB_BACKUP_ENCRYPT=true with no MDB_BACKUP_AGE_RECIPIENT"
printf 'MDB_BACKUP_AGE_RECIPIENT="age1notakey"\n' >> "$home/.env"
scratch_run scripts/check-env --quiet >/dev/null 2>&1 \
    && vfail "check-env accepted a malformed MDB_BACKUP_AGE_RECIPIENT"
sed -i.bak '/^MDB_BACKUP_AGE_RECIPIENT=/d' "$home/.env" && rm -f "$home/.env.bak"
vinfo "check-env refuses encryption without a valid public key"

# 2. dbpantry backup key makes the pair: the identity 0600 in a 0700 keys/,
# the recipient in .env, and it never overwrites an identity.
out="$(scratch_run "$DBPANTRY_BIN" backup key --plain 2>&1)" || vfail "dbpantry backup key failed: $(tail -5 <<< "$out")"
[[ -s "$id_file" ]] || vfail "backup key wrote no identity at keys/backup.age-identity"
[[ "$(file_mode "$id_file")" == 600 && "$(file_mode "$home/keys")" == 700 ]] \
    || vfail "the identity is $(file_mode "$id_file") in a $(file_mode "$home/keys") directory, not 600 in 700"
recipient="$(mdb_env_get MDB_BACKUP_AGE_RECIPIENT "$home/.env")"
[[ "$recipient" == age1* ]] || vfail "backup key did not set MDB_BACKUP_AGE_RECIPIENT (got '$recipient')"
before="$(cksum < "$id_file")"
scratch_run "$DBPANTRY_BIN" backup key --plain >/dev/null 2>&1 \
    && vfail "a second backup key succeeded instead of refusing to replace the identity"
[[ "$(cksum < "$id_file")" == "$before" ]] || vfail "a second backup key changed the identity"
scratch_run scripts/check-env --quiet >/dev/null 2>&1 || vfail "check-env refuses a valid recipient: $(scratch_run scripts/check-env 2>&1 | tail -3)"
vinfo "backup key wrote the identity (600 in 700) and the recipient, and refuses to replace it"

scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg
seed() {
    scratch_exec pg psql -U postgres -q -c "DROP DATABASE IF EXISTS $1;" >/dev/null 2>&1 || true
    scratch_exec pg psql -U postgres -q -c "CREATE DATABASE $1;" >/dev/null 2>&1
    scratch_exec pg psql -U postgres -d "$1" -q -c \
        "CREATE TABLE items(id serial primary key, name text); INSERT INTO items(name) SELECT 'secretrow-' || g FROM generate_series(1,200) g;" \
        >/dev/null 2>&1 || vfail "could not seed $1"
}
rows() { scratch_exec pg psql -U postgres -d "$1" -tAc "SELECT count(*) FROM items" 2>/dev/null | tr -d ' \r'; }
latest() { find "$dumps" -maxdepth 1 -name "pg_$1_*" -type f ! -name '*.sha256' | sort | tail -1; }

# assert_encrypted DB -- the newest dump of DB is ciphertext only.
assert_encrypted() {
    local f; f="$(latest "$1")"
    [[ "$f" == *.age ]] || vfail "the dump of $1 is not encrypted: ${f:-none}"
    [[ -s "$f.sha256" ]] || vfail "no checksum beside $(basename "$f")"
    grep -q "$(basename "$f")" "$f.sha256" || vfail "the checksum does not name the encrypted file"
    [[ -e "${f%.age}" ]] && vfail "the plaintext ${f%.age} was left beside the encrypted dump"
    head -c 32 "$f" | grep -q 'age-encryption.org/v1' || vfail "$(basename "$f") is not an age file"
    zstd -dc < "$f" >/dev/null 2>&1 && vfail "$(basename "$f") decompresses without the key"
    grep -aq 'secretrow-' "$f" && vfail "row data is readable in $(basename "$f")"
    printf '%s' "$f"
}

# 3. A dump from the host (make backup), with the host's age and with the cli image's.
# On a host without age, asking for the host's is refused with the reason, and
# leaves no plaintext dump behind (2026-12-26: this half assumed age installed).
for tool in host image; do
    db="enc_$tool"
    seed "$db"
    if [[ "$tool" == host ]] && ! command -v age >/dev/null 2>&1; then
        if out="$(scratch_run env MDB_BACKUP_AGE_TOOL=host make backup ENGINE=pg DB="$db" 2>&1)"; then
            vfail "make backup with MDB_BACKUP_AGE_TOOL=host succeeded on a host without age"
        fi
        [[ "$out" == *"age: not installed here"* ]] || vfail "the refusal does not say age is missing: $(tail -3 <<< "$out")"
        left="$(find "$dumps" -maxdepth 1 -name "pg_${db}_*")"
        [[ -z "$left" ]] || vfail "a backup refused for want of age left files behind: $left"
        vinfo "host age: not installed here, so the backup is refused, says so and leaves nothing"
        continue
    fi
    scratch_run env MDB_BACKUP_AGE_TOOL="$tool" make backup ENGINE=pg DB="$db" >/dev/null 2>&1 \
        || vfail "make backup with MDB_BACKUP_AGE_TOOL=$tool failed"
    f="$(assert_encrypted "$db")"
    # Ciphertext stays readable to the backup sidecar, which pushes the whole
    # directory as the engine's uid (F-007); only plaintext dumps are 0600.
    for g in "$f" "$f.sha256"; do
        [[ "$(file_mode "$g")" == 644 ]] || vfail "the encrypted host dump $(basename "$g") is mode $(file_mode "$g"), expected 644"
    done
    scratch_exec pg psql -U postgres -q -c "DROP DATABASE $db;" >/dev/null 2>&1 || true
    scratch_run env MDB_BACKUP_AGE_TOOL="$tool" make restore ENGINE=pg DB="$db" FILE="$f" CONFIRM=yes >/dev/null 2>&1 \
        || vfail "make restore of an encrypted dump with MDB_BACKUP_AGE_TOOL=$tool failed"
    [[ "$(rows "$db")" == 200 ]] || vfail "restored $(rows "$db") rows from the encrypted dump ($tool), expected 200"
    vinfo "$tool age: encrypted dump, ciphertext only, restored 200 rows"
done

# 4. A dump written inside the backup sidecar (the scheduled path), which holds
# the public key only.
seed enc_sidecar
out="$(scratch_exec backup-pg /mdb/scripts/backup --engine pg --db enc_sidecar 2>&1)" \
    || vfail "a backup inside the sidecar failed: $(tail -5 <<< "$out")"
f="$(assert_encrypted enc_sidecar)"
# Everything the sidecar mounts that could hold a key: its secrets, the dumps,
# the .env, and any keys/ directory. Not /mdb/scripts, which names the key
# format in its own source.
if scratch_exec backup-pg sh -c 'grep -rlsq "AGE-SECRET-KEY-" /run/secrets /backups /mdb/.env || ls -d /mdb/keys /keys 2>/dev/null | grep -q .'; then
    vfail "the backup sidecar can read an age private key"
fi
vinfo "the sidecar wrote ciphertext with the public key only; no private key is visible to it"

# 5. Without the private key, restore refuses and says which file it needs.
mv "$id_file" "$id_file.away"
add_cleanup "mv -f '$id_file.away' '$id_file' 2>/dev/null || true"
if out="$(scratch_run make restore ENGINE=pg DB=enc_sidecar FILE="$f" CONFIRM=yes 2>&1)"; then
    vfail "a restore of an encrypted dump succeeded with no private key"
fi
[[ "$out" == *backup.age-identity* ]] || vfail "the refusal does not name the private key file: $(tail -3 <<< "$out")"
# The key is checked before the database is dropped: it must be untouched.
[[ "$(rows enc_sidecar)" == 200 ]] \
    || vfail "a restore refused for a missing key still changed the database ($(rows enc_sidecar) rows, expected 200)"
mv "$id_file.away" "$id_file"
vinfo "restore without the private key refuses before touching the database, and names keys/backup.age-identity"

# 6. verify-backups restores the encrypted dumps into throwaway containers. It
# proves the newest dump of each engine, and refuses one of an empty database;
# the scheduled sidecar dumps the empty postgres database at start, so those
# scratch dumps go first.
find "$dumps" -maxdepth 1 -name 'pg_postgres_*' -delete
out="$(scratch_run make verify-backups 2>&1)" || vfail "verify-backups failed on encrypted dumps: $(tail -8 <<< "$out")"
vinfo "verify-backups restores the encrypted dumps"
