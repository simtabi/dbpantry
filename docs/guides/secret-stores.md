# Secret stores

Take the stack's passwords from 1Password, HashiCorp Vault or SOPS instead of keeping them only as files on the host.

## How it works

Every part of the stack reads its passwords from files in `secrets/` under the instance home, and that does not change. A file named in `$MDB_HOME/secrets.refs` gets its value from a store:

```text
# file                        reference
pg_superuser_password.txt     op://Prod/pg/password
mysql_root_password.txt       vault://secret/dbpantry/mysql#root
alert_webhook_token.txt       sops://secrets.sops.yaml#alert_token
```

| Reference | Read with | Needs |
|---|---|---|
| `op://VAULT/ITEM/[SECTION/]FIELD` | `op read --no-newline` | 1Password CLI 2.18 or later, signed in or with `OP_SERVICE_ACCOUNT_TOKEN` set |
| `vault://MOUNT/PATH#FIELD` | `vault kv get -mount=MOUNT -field=FIELD PATH` | `vault`, with `VAULT_ADDR` and a token as it reads them |
| `sops://FILE#KEY` | `sops decrypt --extract '["KEY"]' FILE` | `sops` and the key it decrypts with; `FILE` is relative to the home |

Lines starting with `#` are comments. A file not listed keeps working as before. dbpantry reads from stores and never writes to them; a value goes from the store's CLI into the file without passing through any command's arguments.

## Setting it up

1. Put each value in the store.
2. Write `secrets.refs` in the home: the checkout, or `~/.config/dbpantry` when you run the binary alone. `--home` names another.
3. On a new home, run `dbpantry init`: it fetches the listed secrets and generates the rest. A listed secret the store cannot give fails `init` rather than being generated.
4. On an existing home, run `dbpantry secrets pull`. It writes only files that are missing (see below).

`dbpantry up` runs `secrets pull --heal` first, so a home rebuilt from the store gets its passwords back before anything starts.

## Changing a password

A store value that differs from the file is never written over it: the database still holds the file's value, and replacing the file would lock the stack out of its own data. `secrets pull` reports the file and exits 3; `up` prints a warning and carries on.

To apply the store's new value, run:

```bash
dbpantry secrets rotate --engine pg
```

For a listed file, `rotate` takes the store's value instead of generating one, changes it in the database first and writes the file second. A listed secret whose store still holds the current value is skipped with a note. If the store cannot be read, that secret is changed nowhere.

## When the store is down

`up` keeps the existing files and warns. Only a listed file that is missing, and cannot be fetched, stops it. The units `dbpantry install` writes run without your shell's sign-in, so on a server use a non-interactive credential the store's CLI reads from its environment or config: a 1Password service account, a Vault token or agent, or a SOPS age key file.

---

[← Docs index](../../README.md#documentation)
