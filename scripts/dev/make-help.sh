#!/usr/bin/env bash
#
# Print the make targets and their "## " descriptions: `make help`.
#
# Usage: scripts/dev/make-help.sh MAKEFILE...

set -euo pipefail

printf 'dbpantry — make targets\n\n'
grep -hE '^[a-zA-Z_-]+:.*?## .*$' "$@" \
    | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-18s\033[0m %s\n", $1, $2}'
printf '\nProfiles: make up PROFILES=pg,mysql,ui\n'
