#!/usr/bin/env bash
# verify: failed and scheduled backups, low disk, stale backups, expiring certificates and stopped services raise an alert to MDB_ALERT_WEBHOOK_URL, with its token never on a command line
# tags: backup alerts pg
# phase: 4
# alone: stops scheduled backups host-wide with pkill -f

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

need_runtime
need_dbpantry

# Production readiness phase 2 (.claude/design/dbpantry/prod-ready, design.md
# D-114). A failed backup was reported only by an EXIT trap posting to
# MDB_BACKUP_NOTIFY_URL, and the scheduled sidecar never exits, so a failing
# nightly backup was logged and retried and nobody was told. Nothing watched
# for a backup that stopped arriving, a filling disk, an expiring certificate
# or a stopped engine. Every one of them now goes through scripts/alert.
command -v python3 >/dev/null 2>&1 || vfail "python3 is required for the test receiver"
need_image "$(image_name pg)"

# A receiver on the host that records each request as one JSON line.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-alerts.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
got="$tmp/received.jsonl"
cat > "$tmp/receiver.py" <<'PY'
import http.server, json, sys
out = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(out, "a") as f:
            f.write(json.dumps({"path": self.path, "auth": self.headers.get("Authorization", ""),
                                "body": json.loads(body or b"{}")}) + "\n")
        self.send_response(204); self.end_headers()
    def log_message(self, *a): pass
srv = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port))
srv.serve_forever()
PY
python3 "$tmp/receiver.py" "$tmp/port" "$got" &
rpid=$!
add_cleanup "kill $rpid 2>/dev/null || true"
for _ in $(seq 1 50); do [[ -s "$tmp/port" ]] && break; sleep 0.1; done
port="$(cat "$tmp/port")"
[[ -n "$port" ]] || vfail "the test receiver did not start"

scratch_stack "pg"
home="$SCRATCH_HOME"
printf '\n# check 94\nMDB_ALERT_WEBHOOK_URL=http://127.0.0.1:%s/hook\n' "$port" >> "$home/.env"
token="$(tr -d '\n' < "$home/secrets/alert_webhook_token.txt" 2>/dev/null || true)"
[[ ${#token} -ge 32 ]] || vfail "init generated no alert token (secrets/alert_webhook_token.txt)"

# received EVENT -- the alerts received for EVENT so far.
received() { [[ -f "$got" ]] && grep -c "\"event\": \"$1\"" "$got" || printf 0; }
await() {
    local i
    for (( i = 0; i < ${2:-30}; i++ )); do (( $(received "$1") > 0 )) && return 0; sleep 1; done
    vfail "no $1 alert reached the receiver: $(cat "$got" 2>/dev/null | tail -3)"
}

# 1. scripts/alert: JSON with event, summary, Slack-style text, host and
# project, and the token as a bearer header -- read by curl from a file.
scratch_run scripts/alert check.test "a test alert" >/dev/null 2>&1 || vfail "scripts/alert failed"
await check.test 10
line="$(grep '"event": "check.test"' "$got" | tail -1)"
[[ "$line" == *"\"auth\": \"Bearer $token\""* ]] || vfail "the alert did not carry the bearer token"
for f in summary text host project time; do
    [[ "$line" == *"\"$f\": "* ]] || vfail "the alert body has no $f: $line"
done
grep -nE 'curl[^#]*(Authorization|Bearer)[^@]*\$' "$MDB_ROOT/scripts/alert" \
    && vfail "scripts/alert puts the token on curl's command line instead of in a header file"
vinfo "scripts/alert posts JSON with a bearer token read from a header file"

scratch_up || vfail "make up failed in the scratch stack"
wait_for 180 "scratch pg healthy" scratch_healthy pg
scratch_exec pg psql -U postgres -q -c "CREATE DATABASE alertdb;" >/dev/null 2>&1 || true
scratch_exec pg psql -U postgres -d alertdb -q -c "CREATE TABLE t(i int); INSERT INTO t VALUES (1);" >/dev/null 2>&1

# 2. A failed backup from the host.
scratch_run make backup ENGINE=pg DB=nosuchdb >/dev/null 2>&1 && vfail "a backup of a missing database succeeded"
await backup.failed 20
vinfo "a failed backup raises backup.failed"

# 3. A failed SCHEDULED backup: the loop never exits, so an EXIT trap never
# fired. The dump directory is made unwritable for one run.
before="$(received backup.failed)"
chmod 0555 "$home/backups"
( scratch_run env MDB_BACKUP_INTERVAL_SECONDS=3600 scripts/backup --engine pg --schedule >"$tmp/sched.log" 2>&1 ) &
spid=$!
# The loop's own sleep goes first: once the loop has died it belongs to init, and
# it lasted a day.
add_cleanup "for p in \$(pgrep -f 'backup --engine pg --schedule'); do pkill -P \$p sleep; done; kill $spid 2>/dev/null || true; pkill -f 'backup --engine pg --schedule' 2>/dev/null || true; chmod 0755 '$home/backups' 2>/dev/null || true"
for _ in $(seq 1 60); do (( $(received backup.failed) > before )) && break; sleep 1; done
chmod 0755 "$home/backups"
(( $(received backup.failed) > before )) || vfail "a failed scheduled backup raised no alert: $(tail -5 "$tmp/sched.log")"
vinfo "a failed scheduled backup raises backup.failed, though the loop goes on"

# 4. Low disk after a backup: every disk is "low" at a 100% floor.
scratch_run env MDB_ALERT_DISK_MIN_FREE_PCT=100 make backup ENGINE=pg DB=alertdb >/dev/null 2>&1 \
    || vfail "make backup of alertdb failed"
await disk.low 20
vinfo "a backup on a disk below MDB_ALERT_DISK_MIN_FREE_PCT raises disk.low"

# 5. dbpantry watch: quiet and exit 0 when all is well. The disk floor is 0
# here: disk.low is step 4's, and this host's disk is not this check's to
# judge (it was 99% full when the check was written, and watch said so).
: > "$got"
out="$(scratch_run env MDB_ALERT_DISK_MIN_FREE_PCT=0 "$DBPANTRY_BIN" watch --plain 2>&1)" || vfail "watch failed on a healthy stack: $(tail -5 <<< "$out")"
[[ ! -s "$got" ]] || vfail "watch raised an alert on a healthy stack: $(cat "$got")"
vinfo "watch is quiet on a healthy stack"

# 6. watch finds a stale backup, an expiring certificate and a stopped engine,
# and exits 1.
find "$home/backups" -type f -exec touch -t 202001010000 {} +
printf 'MDB_ALERT_BACKUP_MAX_AGE_HOURS=1\nMDB_ALERT_CERT_DAYS=5000\n' >> "$home/.env"
scratch_call mdb_compose stop pg >/dev/null 2>&1 || vfail "could not stop pg"
rc=0; out="$(scratch_run env MDB_ALERT_DISK_MIN_FREE_PCT=0 "$DBPANTRY_BIN" watch --plain 2>&1)" || rc=$?
(( rc == 1 )) || vfail "watch exited $rc with problems to report, not 1: $(tail -5 <<< "$out")"
for e in backup.stale cert.expiring service.down; do
    (( $(received "$e") > 0 )) || vfail "watch raised no $e alert: $(cat "$got")"
done
vinfo "watch raises backup.stale, cert.expiring and service.down, and exits 1"

# 7. A verification that proves nothing is a failure and an alert, not a log
# line on a schedule nobody reads.
mv "$home/backups" "$home/backups.away" && mkdir "$home/backups"
add_cleanup "rm -rf '$home/backups'; mv '$home/backups.away' '$home/backups' 2>/dev/null || true"
scratch_run make verify-backups >/dev/null 2>&1 && vfail "verify-backups with no dumps succeeded"
await backup.verify_failed 20
vinfo "a verify-backups run that proves nothing raises backup.verify_failed"
