#!/usr/bin/env bash
# The PWA shares its arithmetic with the CLI. This runs the browser-side
# implementation against the same golden cases the shell test reads, so the two
# cannot drift apart silently. Node is the only requirement, and the suite is
# skipped rather than failed when it is absent.
set -uo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)

if ! command -v node >/dev/null 2>&1; then
    printf '  skip  the PWA arithmetic (node not installed)\n'
    exit 0
fi

node "$ROOT/tests/cost/web.test.mjs" "$ROOT/tests/cost/cases.tsv"
