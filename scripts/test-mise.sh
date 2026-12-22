#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 2 || ! $1 =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ || ! $2 =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo 'Usage: bash scripts/test-mise.sh OWNER/REPO vMAJOR.MINOR.PATCH' >&2
  exit 2
fi

mise=$(type -P mise) || { echo 'Expected mise on PATH.' >&2; exit 1; }
# Do not pass the runner's tokens, Mise settings, shims or CLI search path to the test.
exec /usr/bin/env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /usr/bin/python3 -IS \
  "$(dirname "$0")/mise-fixture.py" "$mise" "$1" "$2"
