#!/usr/bin/env bash
# verify: a backup of an engine that is not running fails and says so, instead of reporting it has no databases (scratch stack, nothing booted)
# tags: backup
# phase: 4

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# scripts/backup listed an engine's databases with `|| true`, because the
# listing also exits non-zero when there are no user databases. So a backup
# of an engine that was down logged "no user databases to dump" and exited 0:
# no dump, no backup.failed alert, and a green scheduled run (found on Incus,
# 2026-12-02, design.md D-129). It must ask the engine first.

need_runtime
scratch_stack "pg"
# Nothing is started: the scratch project has no running service.
# pg and mysql: pg's globals dump happened to fail the run anyway, while
# MySQL, which has none, exited 0.
for eng in pg mysql; do
    out="$(scratch_run scripts/backup --engine "$eng" 2>&1)" && rc=0 || rc=$?
    (( rc != 0 )) || vfail "a backup of $eng, which is not running, exited 0: $out"
    [[ "$out" == *"no user databases"* ]] && vfail "a backup of $eng, which is not running, reported no databases instead of failing: $out"
    [[ "$out" == *"not reachable"* ]] || vfail "the failed backup of $eng does not say the engine was not reachable: $out"
    ls "$SCRATCH_HOME/backups"/"${eng}"_* >/dev/null 2>&1 && vfail "a failed backup of $eng left a dump behind"
done
vinfo "a backup of pg or mysql while it is not running fails, says the engine was not reachable, and leaves no dump"
