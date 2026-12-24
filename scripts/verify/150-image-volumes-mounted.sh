#!/usr/bin/env bash
# verify: every path an image declares as a VOLUME is mounted by the service that runs it, for PostgreSQL 17 and 18, so no start creates an anonymous volume that make down leaves behind
# tags: structure versions ha
# phase: 2

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
cd "$MDB_ROOT" || exit 1

# Docker gives a declared VOLUME with no mount an anonymous volume on every
# start, and `compose down` keeps it. Check 41 compared one path per engine, so
# MongoDB's /data/configdb and Patroni's /var/lib/postgresql/data were missed:
# 133 orphans in a day of harness runs (2026-12-23). For PostgreSQL 18 it was
# worse, because the unmounted path is where the data goes (check 151).
need_image "$(mdb_image pg 17)"
need_image "$(mdb_image pg 18)"

tmpbase="${TMPDIR:-/tmp}"
s="$(mktemp -d "${tmpbase%/}/mdb-volumes.XXXXXX")"
add_cleanup "rm -rf '$s'"
rsync -a --exclude /.git --exclude /run --exclude /backups --exclude /secrets --exclude /certs --exclude /.env \
    --exclude /.env.prod --exclude /keys --exclude /build --exclude /overrides/local "$MDB_ROOT/" "$s/"
( cd "$s" && MDB_HOME="$s" MDB_RT_ROOT="$s" scripts/gen-compose >/dev/null 2>&1 ) || vfail "gen-compose failed in the scratch copy"

# uncovered RENDERED-JSON: SERVICE PATH for each declared volume nothing mounts,
# then "#inspected SERVICE..." for the services whose image is on this host.
uncovered() {
    local svc img paths mounts p seen=""
    while IFS=$'\t' read -r svc img mounts; do
        # shellcheck disable=SC2016  # a Go template
        paths="$(mdb_ctr image inspect --format '{{range $p, $_ := .Config.Volumes}}{{$p}} {{end}}' "$img" 2>/dev/null)" || continue
        seen+=" $svc"
        for p in $paths; do
            [[ " $mounts " == *" ${p%/} "* ]] || printf '%s %s\n' "$svc" "$p"
        done
    done < <(python3 - "$1" <<'PY'
import json, sys
for name, d in sorted(json.load(open(sys.argv[1]))["services"].items()):
    mounts = [v["target"].rstrip("/") for v in d.get("volumes") or [] if v.get("source") or v.get("type") == "tmpfs"]
    mounts += [t.split(":")[0].rstrip("/") for t in d.get("tmpfs") or []]
    print(name, d.get("image", ""), " ".join(mounts), sep="\t")
PY
)
    printf '#inspected%s\n' "$seen"
}

bad=""
for v in 17 18; do
    mount=/var/lib/postgresql/data
    [[ "$v" == 18 ]] && mount=/var/lib/postgresql
    sed -E "s|^MDB_PG_VERSION=.*|MDB_PG_VERSION=$v|; s|^MDB_PG_DATA_MOUNT=.*|MDB_PG_DATA_MOUNT=$mount|" .env.example > "$s/.env"
    ( cd "$s" && unset COMPOSE_FILE COMPOSE_PROFILES && mdb_compose --project-directory "$s" --env-file "$s/.env" \
        -f docker-compose.yml -f compose.engines.yml -f compose.proxy.yml -f compose.ha.yml --profile '*' \
        config --format json ) > "$s/$v.json" 2> "$s/$v.err" || vfail "compose config failed for pg $v: $(tail -3 "$s/$v.err")"
    out="$(uncovered "$s/$v.json")"
    inspected="$(grep '^#inspected' <<<"$out") "
    [[ "$inspected" == *" pg "* ]] || vfail "pg $v's image was not inspected:$inspected"
    if [[ "$v" == 17 ]]; then
        for svc in mongodb patroni1 mysql mariadb cassandra pgadmin; do
            [[ "$inspected" == *" $svc "* ]] || vinfo "$svc is not covered here: its image is not on this host"
        done
    fi
    while read -r line; do [[ -n "$line" ]] && bad+="      pg $v: $line"$'\n'; done < <(grep -v '^#' <<<"$out" || true)
done

# Control: with the data mount taken away, pg must be reported.
python3 - "$s/17.json" "$s/control.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
d["services"]["pg"]["volumes"] = []
json.dump(d, open(sys.argv[2], "w"))
PY
grep -q '^pg /var/lib/postgresql/data' <<<"$(uncovered "$s/control.json")" || vfail "control: a service with no data mount was not reported"

[[ -z "$bad" ]] || vfail "a declared volume is not mounted, so each start leaves an anonymous one:
${bad%$'\n'}"
vinfo "every volume the images declare is mounted, for PostgreSQL 17 and 18"
