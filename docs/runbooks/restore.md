# Restore

The runbook for when something is already wrong. Read the first section, then
do exactly what it says.

## Stop and read this first

**Do not restore over a live database while you are guessing.** Two minutes of
diagnosis is cheaper than restoring the wrong dump onto data that was fine.

```bash
make status
scripts/runtime compose logs <engine> --tail 100
```

Establish which of these you have, because the answer changes everything:

| Symptom | This is |
|---|---|
| Engine will not start | an availability problem — restore is probably not the fix |
| Engine is up, data is wrong or missing | a data problem — restore is the fix |
| One table is wrong, everything else is fine | a data problem — restore into a *copy*, not over the original |

## Restore one database

```bash
make restore ENGINE=pg DB=myapp FILE=backups/pg_myapp_20260807T030000Z.dump.zst
```

It shows you what it is about to do — engine, database, file, timestamp — and
requires a typed confirmation. The confirmation is not friction for its own
sake: `restore` drops and recreates the target database, and that is not
recoverable.

Before anything is touched it checks the dump against the `.sha256` that
`make backup` writes beside it. A mismatch is always refused. A dump with no
`.sha256` is refused too, because nothing proves it is whole; for a dump you
made by hand and trust, restore it anyway with
`MDB_RESTORE_ALLOW_UNVERIFIED=yes make restore ...`.

An encrypted dump (`*.age`) is opened with the private key in `keys/backup.age-identity`
(or `MDB_BACKUP_AGE_IDENTITY_FILE`) **before** the database is dropped, so a missing or wrong key
is refused with nothing changed. Restoring on another machine: copy the private key there first,
from wherever you keep it off the server.

`FILE=` is required. `ls backups/` lists the dumps.

## Restore into a copy instead

Almost always the right move when only part of the data is wrong. Restore
beside the original, compare, then move what you need:

```bash
make new-project NAME=myapp_recovery
make restore ENGINE=pg DB=myapp_recovery FILE=backups/pg_myapp_20260807T030000Z.dump.zst
scripts/runtime exec pg psql -U postgres -d myapp_recovery
```

Nothing in production is touched, and if the dump turns out to be wrong too you
have lost nothing.

## Verify the backups instead of trusting them

```bash
make verify-backups
```

Restores the latest dump for every database into throwaway containers and
asserts the object and row counts came back. Run it on a schedule, not in an
emergency — this is how you learn a backup is bad while it still does not matter.

It distinguishes two failures on purpose: a restored database with **tables but
no rows** lost data in transit and is a real failure; one with **no tables at
all** came from an empty source and proves nothing but is not broken.

## When the engine will not start

Restore is not the first move. In order:

```bash
scripts/runtime compose logs <engine> --tail 100     # it will say why
scripts/runtime compose ps -a                        # exit code
df -h                                       # disk full is a common cause
```

Common causes, most likely first:

**Disk full.** Free space, then start. Nothing is corrupted.

**Version changed.** With another `MDB_PG_VERSION`, PostgreSQL starts on that major's
own volume, so your databases look missing. Set the variable (and
`MDB_PG_DATA_MOUNT`) back and they return. See [Upgrade](upgrade.md) to migrate.

**Unclean shutdown.** Databases recover from this themselves on start. Let it
finish; do not interrupt recovery and do not restore over it.

**Actual corruption.** Rare, and the logs say so explicitly. Now restore.

## Restore everything

After losing a machine:

```bash
make init                     # regenerates certs; keeps existing secrets
make up PROFILES=pg,mysql
for db in ...; do make restore ENGINE=pg DB=$db FILE=backups/pg_${db}_<timestamp>.dump.zst; done
```

For PostgreSQL, restore the globals first if you have them
(`backups/pg_globals_<timestamp>.sql.zst`) — they carry roles and grants, which every
per-database dump assumes already exist.

> If `secrets/` was lost with the machine, restored databases keep the passwords
> they had when dumped, which no longer match anything in a fresh `secrets/`.
> Run `make rotate-secrets` after restoring to bring them back into agreement.

## Where backups are

```
backups/<engine>_<database>_<timestamp>.<ext>[.zst][.age]
backups/pg_globals_<timestamp>.sql[.zst][.age]
```

Each has a `.sha256` beside it.

Retention, schedule, compression and encryption are in `.env` under Backup.

The toolkit writes backups to `MDB_BACKUP_DIR`, and copies them to an S3-compatible
store when `MDB_S3_BUCKET` is set ([Operations](operations.md#backups)). Without it,
copying them off the machine is yours to arrange. If you have not done that yet, do it before you need this page again: a backup on the machine
that failed is not a backup.

---

[← Docs index](../../README.md#documentation)
