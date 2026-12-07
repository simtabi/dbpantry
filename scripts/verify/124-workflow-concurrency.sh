#!/usr/bin/env bash
# verify: every workflow a pull request starts cancels its superseded runs (a concurrency group with cancel-in-progress), and the release workflow never cancels one
# tags: fast structure ci
# phase: 3

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

cd "$MDB_ROOT" || exit 1

# The 2026-12-07 audit, F-001: lint.yml had no concurrency group, so every push
# to a pull request left the previous static-analysis run going (ci.md: cancel
# superseded runs). release.yml is the opposite case: cancelling a release
# half-way could leave a tag with half its assets, so it must not cancel.

files=()
while IFS= read -r f; do files+=("$f"); done < <(find .github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
(( ${#files[@]} >= 4 )) || vfail "found ${#files[@]} workflow files; expected at least 4, so the search is broken"

pr=0 bad=""
for f in "${files[@]}"; do
    block="$(awk '/^concurrency:/{f=1;print;next} f&&/^[^ ]/{exit} f' "$f")"
    if grep -qE '^  pull_request(_target)?:' "$f"; then
        pr=$((pr + 1))
        grep -qE '^  group: ' <<< "$block" && grep -qE '^  cancel-in-progress: true' <<< "$block" \
            || bad="${bad}
       $f: a pull_request workflow without a concurrency group that cancels in progress"
    fi
    if [[ "$(basename "$f")" == release.y*ml ]]; then
        grep -qE '^  cancel-in-progress: false' <<< "$block" \
            || bad="${bad}
       $f: the release workflow must set cancel-in-progress: false"
    fi
done
(( pr >= 3 )) || vfail "only $pr workflows run on pull_request; expected at least 3, so the trigger match is broken"
[[ -z "$bad" ]] || vfail "workflow concurrency:$bad"
vinfo "${#files[@]} workflows: the $pr run on pull requests cancel superseded runs; release never cancels"
