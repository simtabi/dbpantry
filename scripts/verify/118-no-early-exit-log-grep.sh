#!/usr/bin/env bash
# verify: no check pipes a container's logs, a file it prints with cat, or a page it fetched with curl, into an early-exiting grep, which under pipefail reads a found line as missing (no container)
# tags: structure fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The harness runs with pipefail. `mdb_ctr logs NAME | grep -q PATTERN` stops
# reading at its first match, the logs command then takes SIGPIPE, and the
# pipeline fails although the line was there. A check that requires the line
# then fails at random on a long log (check 16 on MariaDB, 2026-12-02), and a
# check that forbids it passes when it should not (check 10). Capture the
# output first, then match it, as checks 16 and 35 do.

cd "$MDB_ROOT/scripts/verify" || exit 1
n=0 bad=""
for f in [0-9]*.sh; do
    n=$(( n + 1 ))
    [[ "$f" == "${BASH_SOURCE[0]##*/}" ]] && continue
    while IFS= read -r hit; do
        bad+="      $f:$hit"$'\n'
    done < <(grep -nE '(logs|_logs)[^|#]*\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*[qm]' "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
done
(( n >= 100 )) || vfail "inspected only $n checks; the glob no longer finds the harness"
[[ -z "$bad" ]] || vfail "a check pipes container logs into an early-exiting grep (-q or -m), which pipefail turns into a missed match:
${bad}       capture the logs into a variable first, then match"
vinfo "$n checks inspected: none pipes container logs into grep -q or -m"

# The same trap, one step removed: a page fetched into a variable and then
# printed into `grep -q`. printf takes the SIGPIPE once the page is larger than
# the pipe holds, so check 24 reported an exporter that was serving pg_up as
# not serving it (full run, 2026-12-23). Small outputs fit in the pipe and are
# safe; what curl returns has no such bound.
page_pipes() {   # FILE -- LINE:TEXT for each fetched variable piped into grep -q or -m
    awk '
        /^[[:space:]]*#/ { next }
        match($0, /[A-Za-z_][A-Za-z0-9_]*="?\$\(.*curl/) {
            v = substr($0, RSTART); sub(/=.*/, "", v); fetched[v] = 1
        }
        /\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*[qm]/ {
            for (v in fetched)
                if ($0 ~ ("(printf|echo)[^|]*[$][{]?" v "[^A-Za-z0-9_][^|]*[|]")) { print FNR ":" $0; break }
        }' "$1"
}

# Controls: the pattern must find the trap and leave the safe forms alone.
t="$(mktemp -d "${TMPDIR:-/tmp}/pages118.XXXXXX")"
add_cleanup "rm -rf '$t'"
# shellcheck disable=SC2016  # literals: the planted scripts
{
    printf '%s\n' 'm="$(mdb_ctr exec x curl -sf http://127.0.0.1/metrics)"' > "$t/bad.sh"
    printf '%s\n' 'm="$(curl -sf http://127.0.0.1/metrics)"' 'small="$(id)"' > "$t/good.sh"
    printf '%s\n' "printf '%s' \"\$m\" | grep -q '^pg_up'" >> "$t/bad.sh"
    printf '%s\n' "grep -q '^pg_up' <<<\"\$m\"" "printf '%s' \"\$small\" | grep -q uid" >> "$t/good.sh"
}
[[ "$(page_pipes "$t/bad.sh")" == 2:* ]] || vfail "control: a fetched page piped into grep -q was not found"
[[ -z "$(page_pipes "$t/good.sh")" ]] || vfail "control: a safe match was reported: $(page_pipes "$t/good.sh")"

bad="" fetchers=0
for f in [0-9]*.sh; do
    [[ "$f" == "${BASH_SOURCE[0]##*/}" ]] && continue
    grep -qE '=.*\$\(.*curl' "$f" && fetchers=$(( fetchers + 1 ))
    while IFS= read -r hit; do bad+="      $f:$hit"$'\n'; done < <(page_pipes "$f")
done
(( fetchers >= 3 )) || vfail "found only $fetchers checks that fetch a page into a variable; the pattern no longer finds them"
[[ -z "$bad" ]] || vfail "a check pipes a fetched page into an early-exiting grep (-q or -m), which pipefail turns into a missed match:
${bad%$'\n'}
       match it with a here-string: grep -q PATTERN <<<\"\$page\""
vinfo "$fetchers checks fetch a page into a variable: none pipes it into grep -q or -m"

# And a file printed by cat, on its own or as a check's helper function. Not
# every cat hands a small file over in one write: on Ubuntu 26.04 it writes
# again after grep has left, takes the SIGPIPE, and a third of check 97's runs
# under load read a call that was logged as missing (2026-12-26). A line that
# forbids a call passed when it should not.
cat_pipes() {   # FILE -- LINE:TEXT for each cat, or function that is one, piped into grep -q or -m
    awk '
        /^[[:space:]]*#/ { next }
        match($0, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{[[:space:]]*cat[[:space:]]/) {
            v = $0; sub(/^[[:space:]]*/, "", v); sub(/\(.*/, "", v); cats[v] = 1
        }
        /\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*[qm]/ {
            if ($0 ~ /(^|[^A-Za-z0-9_-])cat[[:space:]][^|]*[|][[:space:]]*grep/) { print FNR ":" $0; next }
            for (v in cats)
                if ($0 ~ ("(^|[^A-Za-z0-9_-])" v "[[:space:]]*[|][[:space:]]*grep")) { print FNR ":" $0; break }
        }' "$1"
}
# shellcheck disable=SC2016  # literals: the planted scripts
{
    printf '%s\n' 'calls() { cat "$log"; }' 'calls | grep -q sudo' 'cat "$log" | grep -qx y' > "$t/bad.sh"
    printf '%s\n' 'calls() { cat "$log"; }' 'grep -q sudo <<<"$(calls)"' 'calls | grep -c sudo' > "$t/good.sh"
}
[[ "$(cat_pipes "$t/bad.sh" | cut -d: -f1 | tr '\n' ' ')" == "2 3 " ]] || vfail "control: a cat piped into grep -q was not found"
[[ -z "$(cat_pipes "$t/good.sh")" ]] || vfail "control: a safe match was reported: $(cat_pipes "$t/good.sh")"
bad="" n=0
for f in [0-9]*.sh; do
    [[ "$f" == "${BASH_SOURCE[0]##*/}" ]] && continue
    n=$(( n + 1 ))
    while IFS= read -r hit; do bad+="      $f:$hit"$'\n'; done < <(cat_pipes "$f")
done
(( n >= 100 )) || vfail "inspected only $n checks for cat pipes"
[[ -z "$bad" ]] || vfail "a check pipes cat into an early-exiting grep (-q or -m), which pipefail turns into a missed match:
${bad%$'\n'}
       match it with a here-string: grep -q PATTERN <<<\"\$(cat FILE)\""
vinfo "$n checks inspected: none pipes cat into grep -q or -m"
