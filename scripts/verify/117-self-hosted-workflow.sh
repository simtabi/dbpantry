#!/usr/bin/env bash
# verify: the self-hosted workflow is opt-in through RUNS_ON (simtabi/ci-vm's switch), never runs a fork's pull request, and keeps a read-only token and a timeout on every job (no container)
# tags: ci fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# .github/workflows/self-hosted.yml sends jobs to a runner on the owner's Mac,
# started by simtabi/ci-vm (design.md D-132). dbpantry is public, so a fork's
# pull request must never reach it: its code would run there. Each job
# therefore carries the same guard: the RUNS_ON variable, ci-vm's documented
# switch, opts the repository in and names the labels, and a pull request runs
# only when its head is this repository.

cd "$MDB_ROOT" || exit 1
wf=.github/workflows/self-hosted.yml
[[ -f "$wf" ]] || vfail "$wf is missing"
optin="vars.RUNS_ON != ''"
forkguard='github.event.pull_request.head.repo.full_name == github.repository'

jobs=0 guarded=0 bad=""
while IFS= read -r job; do
    jobs=$(( jobs + 1 ))
    block="$(awk -v j="  $job:" '$0==j{f=1;next} f&&/^  [A-Za-z0-9_-]+:$/{f=0} f' "$wf")"
    # shellcheck disable=SC2016  # a literal GitHub Actions expression
    grep -qF 'runs-on: ${{ fromJSON(vars.RUNS_ON) }}' <<<"$block" || continue
    guarded=$(( guarded + 1 ))
    grep -qF "$optin" <<<"$block" || bad+="      $job: no opt-in ($optin)"$'\n'
    grep -qF "$forkguard" <<<"$block" || bad+="      $job: no fork guard ($forkguard)"$'\n'
    grep -qE '^    timeout-minutes: [0-9]+' <<<"$block" || bad+="      $job: no timeout-minutes"$'\n'
done < <(awk '/^jobs:/{f=1;next} f&&/^  [A-Za-z0-9_-]+:$/{sub(/^  /,"");sub(/:$/,"");print}' "$wf")
(( jobs >= 1 )) || vfail "found no job in $wf; the scan no longer matches its layout"
[[ -z "$bad" ]] || vfail "a self-hosted job lacks a guard:
${bad}"
if ! grep -qE '^permissions:' "$wf" || ! grep -qE '^  contents: read$' "$wf"; then
    vfail "$wf does not set a read-only top-level token (permissions: contents: read)"
fi
grep -qE '^\s+pull_request_target:' "$wf" && vfail "$wf triggers on pull_request_target, which runs with write scope"
n_co="$(grep -c 'uses: actions/checkout' "$wf")"
n_pc="$(grep -c 'persist-credentials: false' "$wf")"
(( n_co >= 1 && n_pc >= n_co )) || vfail "every checkout in $wf needs persist-credentials: false ($n_pc of $n_co)"
# No other workflow may target a self-hosted runner without the same guard.
for other in .github/workflows/*.yml; do
    [[ "$other" == "$wf" ]] && continue
    grep -qE 'self-hosted|vars\.RUNS_ON' "$other" && vfail "$other targets a self-hosted runner (self-hosted or vars.RUNS_ON); keep them in $wf, under its guard"
done
(( guarded >= 1 )) || vfail "no job in $wf runs on fromJSON(vars.RUNS_ON); the guard inspected nothing"
vinfo "$wf: $guarded of $jobs job(s) on ci-vm's runners, each opt-in through RUNS_ON and closed to forks; read-only token, timeouts set"
