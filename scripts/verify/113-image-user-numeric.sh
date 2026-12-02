#!/usr/bin/env bash
# verify: every image that a named volume is mounted into sets its USER as a number, so Incus can own the volume without looking a name up (no container)
# tags: images incus fast
# phase: 1

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# incus-compose turns each image into a native Incus image, which keeps no
# user database it can query, and sets a new storage volume's owner from the
# image's USER. A name there ("root") cannot be resolved, so `make up` failed
# for MySQL on Incus with "no such user or group in the image: a native Incus
# image has no OCI user" while PostgreSQL, whose image sets no USER, came up
# (2026-12-02, design.md D-129). USER 0 means the same to Docker and Podman.

cd "$MDB_ROOT" || exit 1

# Exemptions, each with its reason (measured 2026-12-02):
#   cli: mounts no named volume (the mongodb exporter and the tools shell),
#        and Compose runs the exporter as user "0:0" anyway.
exempt() { case "$1" in cli) return 0 ;; esac; return 1; }

n=0 bad=""
for df in images/*/Dockerfile; do
    img="$(basename "$(dirname "$df")")"
    n=$(( n + 1 ))
    while IFS= read -r line; do
        u="${line#USER }"; u="${u%%[[:space:]]*}"
        if [[ ! "$u" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
            exempt "$img" && continue
            bad+="      $df: USER $u"$'\n'
        fi
    done < <(grep -E '^USER[[:space:]]' "$df" || true)
done
(( n >= 8 )) || vfail "inspected only $n Dockerfile(s) under images/; expected at least 8"
[[ -z "$bad" ]] || vfail "an image sets USER by name, which Incus cannot resolve for a volume's owner:
${bad}       use the number (USER 0 for root)"
vinfo "all $n Dockerfiles set USER as a number, or need not (cli)"
