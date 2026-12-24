#!/usr/bin/env bash
# verify: stopping the Kubernetes backend's port-forward stops kubectl itself, and no check leaves one running (a stub kubectl, no cluster)
# tags: fast k8s structure
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# `function port-forward ... & kill $!` stops the subshell the function runs in
# and leaves kubectl to init. Ten were still running after the live Kubernetes
# checks (2026-12-23), and `dbpantry` had the same line. Bash 5 replaces the
# subshell in simple cases and hides it; macOS's own 3.2 never does, so both run.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mdb-forward.XXXXXX")"
add_cleanup "rm -rf '$tmp'"
mkdir "$tmp/bin"
# shellcheck disable=SC2016  # expanded by the stub
printf '#!/usr/bin/env bash\ncase " $* " in *" port-forward "*) echo $$ >> "$FWD_PIDS"; exec sleep 60 ;; *) printf 5432 ;; esac\n' > "$tmp/bin/kubectl"
chmod +x "$tmp/bin/kubectl"

for shell in bash /bin/bash; do
: > "$tmp/pids"
# shellcheck disable=SC2016  # expanded by the inner bash
PATH="$tmp/bin:$PATH" FWD_PIDS="$tmp/pids" "$shell" -c '
    . scripts/backend-lib.sh; . scripts/backends/kubernetes.sh
    _mdb_be_kubernetes_running() { printf "pg\nmysql\n"; }
    _mdb_k8s_pod() { printf "%s-0" "$1"; }; _mdb_k8s_ctx() { printf stub; }; _mdb_k8s_ns() { printf stub; }
    _mdb_be_kubernetes_forward' > "$tmp/out" 2>&1 &
fwd=$!
wait_for 20 "both stub port-forwards to start" eval "[[ \$(grep -c . '$tmp/pids' 2>/dev/null) == 2 ]]"
kill -TERM "$fwd"; wait "$fwd" 2>/dev/null || true
sleep 1
left=0
while read -r pid; do
    if kill -0 "$pid" 2>/dev/null; then left=$(( left + 1 )); kill -KILL "$pid" 2>/dev/null; fi
done < "$tmp/pids"
(( left == 0 )) || vfail "$left of 2 kubectl port-forward processes were still running after the command was stopped ($shell): $(cat "$tmp/out")"
done
vinfo "stopping the backend's forward stops every kubectl"

files=0; bad=""
for f in scripts/verify/[0-9]*.sh; do
    [[ "$f" == */155-* ]] && continue
    grep -q 'port-forward.*&[[:space:]]*$' "$f" || continue
    files=$(( files + 1 ))
    while IFS= read -r line; do
        [[ "$line" =~ ^[0-9]+:[[:space:]]*kubectl\  ]] || bad+="      ${f##*/}:$line"$'\n'
    done < <(grep -n 'port-forward.*&[[:space:]]*$' "$f")
done
(( files >= 3 )) || vfail "only $files checks with a background port-forward found; the scan no longer sees them"
[[ -z "$bad" ]] || vfail "a background port-forward through a function, which kill cannot stop:
${bad%$'\n'}"
vinfo "$files checks start kubectl port-forward directly, so their cleanup stops it"
