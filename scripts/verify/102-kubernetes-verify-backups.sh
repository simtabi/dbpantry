#!/usr/bin/env bash
# verify: on Kubernetes each backed-up engine gets a scheduled restore check, a CronJob that restores the newest dump into a throwaway server in its own pod, and dbpantry backup verify runs those jobs instead of looking on the host
# tags: fast structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# Production readiness phase 7 (design.md D-120). verify-backups started its
# throwaway server through the host's container runtime and read the host's
# backups/, so on Kubernetes it proved nothing about the dumps in the backup
# claims, and nothing ran it on a schedule. Rendered with helm template, and
# the backend driven through stub kubectl; no cluster is needed.

command -v helm >/dev/null 2>&1 || vskip "helm is not installed; the chart was not rendered"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-k8svb.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
chart=deploy/helm/dbpantry

# 1. helm-values: the backup profile turns the restore check on, on its own
# schedule (MDB_K8S_VERIFY_SCHEDULE overrides it).
printf 'MDB_PROFILES=pg,mysql,backup\n' > "$tmp/env"
hv() { env -i PATH="$PATH" MDB_HELM_ENV_FILE="$tmp/env" bash scripts/helm-values 2>"$tmp/err"; }
out="$(hv)" || vfail "helm-values failed: $(cat "$tmp/err")"
v="$(printf '%s\n' "$out" | sed -n '/^  verify:/,/^  [a-z]/p')"
grep -qx '    enabled: true' <<<"$v" || vfail "the backup profile does not enable backup.verify: [$v]"
grep -qx '    schedule: "30 5 \* \* \*"' <<<"$v" || vfail "the restore check is not daily at 05:30 by default: [$v]"
printf 'MDB_PROFILES=pg,backup\nMDB_K8S_VERIFY_SCHEDULE="15 6 * * 1"\n' > "$tmp/env"
out="$(hv)" || vfail "helm-values failed: $(cat "$tmp/err")"
grep -qx '    schedule: "15 6 \* \* 1"' <<<"$out" || vfail "MDB_K8S_VERIFY_SCHEDULE is not used"
vinfo "helm-values enables the restore check with the backup profile, on its own schedule"

# 2. The CronJobs: one per backed-up engine, not without backups.
base=(--set engines.pg.enabled=true --set engines.mysql.enabled=true --set backup.enabled=true)
helm template r "$chart" "${base[@]}" --set backup.verify.enabled=false >"$tmp/off.yaml" 2>"$tmp/err" \
    || vfail "helm template: $(cat "$tmp/err")"
grep -q 'name: r-verify-backup-' "$tmp/off.yaml" && vfail "a restore check rendered with backup.verify off"
helm template r "$chart" "${base[@]}" >"$tmp/on.yaml" 2>"$tmp/err" || vfail "helm template (verify): $(cat "$tmp/err")"
for e in pg mysql; do
    grep -qx "  name: r-verify-backup-$e" "$tmp/on.yaml" || vfail "no restore check CronJob for $e"
done
grep -qx '  name: r-verify-backup-mariadb' "$tmp/on.yaml" && vfail "a restore check rendered for an engine that is off"
# The rendered document that holds the pg restore check.
doc() { awk -v want="  name: $2" '/^---/{if (index(buf, want "\n")) {printf "%s", buf; exit}; buf=""; next} {buf = buf $0 "\n"} END{if (index(buf, want "\n")) printf "%s", buf}' "$1"; }
job="$(doc "$tmp/on.yaml" r-verify-backup-pg)"
[[ "$job" == *"kind: CronJob"* ]] || vfail "the pg restore check is not a CronJob"
grep -q 'schedule: "30 5 \* \* \*"' <<<"$job" || vfail "the pg restore check is not on its schedule"
grep -q 'concurrencyPolicy: Forbid' <<<"$job" || vfail "restore checks can pile up"

# 3. The pod: a password written to a memory volume first, then the
# throwaway server as a native sidecar (it stops when the check ends), then the
# check itself, which runs the same scripts/verify-backups against it.
grep -q 'name: password' <<<"$job" || vfail "no init container writes the throwaway password"
grep -B1 -A4 'name: server' <<<"$job" | grep -q 'restartPolicy: Always' \
    || vfail "the throwaway server is not a native sidecar (restartPolicy: Always), so the Job would never end"
grep -A1 'name: POSTGRES_PASSWORD_FILE' <<<"$job" | grep -q '/run/verify/password' || vfail "the throwaway server does not read the generated password"
grep -q 'medium: Memory' <<<"$job" || vfail "the throwaway password is not on a memory volume"
grep -q 'scripts/verify-backups --engine pg' <<<"$job" || vfail "the check does not run scripts/verify-backups --engine pg"
# The check's container drops every capability, so tar, running as root,
# cannot give the unpacked files the owner they had in the bundle: it failed
# the job with "Cannot change ownership" on its first run on a cluster
# (2026-12-02, check 109). It must keep the files as its own.
grep -q 'tar --no-same-owner -xf /mdb-bundle/bundle.tar' <<<"$job" \
    || vfail "the restore check unpacks the bundle with tar's default ownership, which a container with no CHOWN refuses"
# /dev/shm sized as the engine's is, from a Compose size: helm-values passes
# MDB_PG_SHM through as written (256m), which Kubernetes reads as 256
# millibytes, so the throwaway server's initdb failed with "could not resize
# shared memory segment ... No space left on device" (check 109, 2026-12-02).
helm template r "$chart" "${base[@]}" --set engines.pg.shm=256m >"$tmp/shm.yaml" 2>/dev/null || vfail "helm template (shm) failed"
doc "$tmp/shm.yaml" r-verify-backup-pg | grep -A3 'name: shm$' | grep -q 'sizeLimit: 256Mi' \
    || vfail "the restore check's /dev/shm takes MDB_PG_SHM=256m as 256 millibytes, not 256Mi"
grep -A1 'name: MDB_VERIFY_SERVER' <<<"$job" | grep -q 'value: local' || vfail "the check is not told the server is in its own pod"
grep -A1 'name: PGHOST' <<<"$job" | grep -q '127.0.0.1' || vfail "the check does not reach the throwaway server on localhost"
grep -q 'claimName: r-backups-pg' <<<"$job" || vfail "the check does not read pg's backup claim"
grep -B1 -A2 'mountPath: /backups' <<<"$job" | grep -q 'readOnly: true' || vfail "the backup claim is mounted writable"
grep -A3 'name: backup-identity' <<<"$job" | grep -q 'optional: true' || vfail "the backup identity Secret is not optional"
grep -qiE 'POSTGRES_PASSWORD: |mdb-throwaway-' <<<"$job" && vfail "a password is written into the manifest"
vinfo "each restore check runs a throwaway server as a native sidecar and verify-backups against it, reading its claim read-only"

# 4. dbpantry backup verify on the Kubernetes backend runs each restore check
# once and reports its result, instead of looking in the host's backups/.
stubs="$tmp/bin"; mkdir -p "$stubs" "$tmp/root"
cat > "$stubs/kubectl" <<'STUB'
#!/usr/bin/env bash
printf 'kubectl %s\n' "$*" >> "$STUB_LOG"
case "$*" in
    *"get cronjob"*) printf 'r-verify-backup-pg\nr-verify-backup-mysql\n' ;;
    # A Job's outcome, as "succeeded failed".
    *"get job "*jsonpath*) if [[ "$*" == *"${STUB_FAIL_JOB:-none}"* ]]; then printf ' 1'; else printf '1 '; fi ;;
    *" logs "*) printf '[verify-backups] pg: 12 row(s) restored and readable\n' ;;
esac
exit 0
STUB
chmod +x "$stubs/kubectl"
log="$tmp/calls.log"
printf 'COMPOSE_PROJECT_NAME=r\nMDB_K8S_CONTEXT=ctx\nMDB_BACKEND=kubernetes\n' > "$tmp/root/.env"
vb() {
    : > "$log"
    env -i PATH="$stubs:/usr/bin:/bin" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" STUB_LOG="$log" \
        MDB_RT_ROOT="$tmp/root" MDB_HOME="$tmp/root" MDB_BACKEND=kubernetes "$@" bash scripts/verify-backups 2>&1
}
out="$(vb)" || vfail "backup verify on Kubernetes failed: $out"
for e in pg mysql; do
    grep -q "kubectl --context ctx --namespace r create job --from=cronjob/r-verify-backup-$e " "$log" \
        || vfail "the $e restore check was not run: $(tr '\n' ';' < "$log")"
done
# Polled for either outcome: kubectl wait --for=condition=complete would sit
# out its whole timeout on a Job that failed.
grep -q 'get job r-verify-backup-pg-.* -o jsonpath' "$log" || vfail "backup verify did not read the jobs' outcome"
[[ "$out" == *"row(s) restored"* ]] || vfail "backup verify does not show the job's result: $out"
grep -qE 'docker|podman|nerdctl' "$log" && vfail "backup verify used a container runtime on Kubernetes"
out="$(vb STUB_FAIL_JOB=verify-backup-mysql)" && vfail "a failed restore check reported success: $out"
vinfo "backup verify on Kubernetes runs each restore check once and fails when one fails"

helm lint "$chart" "${base[@]}" >"$tmp/lint" 2>&1 || vfail "helm lint failed with the restore checks on: $(tail -5 "$tmp/lint")"
