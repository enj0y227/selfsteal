#!/usr/bin/env bash
# Runs every test_*.sh in this directory and exits non-zero if any suite
# reported a failure. Each suite is its own process (`bash "$f"`) so one
# suite's `set -e`/trap/exported-env mutations can never leak into another.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
overall_status=0

for test_file in "$SCRIPT_DIR"/test_*.sh; do
    echo
    echo "################################################################"
    echo "# $(basename "$test_file")"
    echo "################################################################"
    if ! bash "$test_file"; then
        overall_status=1
    fi
done

echo
if [ "$overall_status" -eq 0 ]; then
    echo "ALL SUITES PASSED"
else
    echo "ONE OR MORE SUITES FAILED"
fi
exit "$overall_status"
