#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

suite "bash -n syntax check"
all_sh_files=("$ROOT_DIR/selfsteal.sh")
while IFS= read -r -d '' f; do
    all_sh_files+=("$(cd "$(dirname "$f")" && pwd)/$(basename "$f")")
done < <(find "$SCRIPT_DIR/.." -name '*.sh' -print0 | sort -z)

for f in "${all_sh_files[@]}"; do
    assert_success "bash -n ${f#"$ROOT_DIR"/}" bash -n "$f"
done

suite "ShellCheck (if installed — informational otherwise)"
if command -v shellcheck >/dev/null 2>&1; then
    for f in "$SCRIPT_DIR/../lib/caddy_generator.sh" "$SCRIPT_DIR/../lib/template_loader.sh"; do
        assert_success "shellcheck $(basename "$f") (no errors; warnings tolerated)" \
            bash -c "shellcheck -S error '$f'"
    done
else
    printf '  \033[1;33mSKIP\033[0m  shellcheck is not installed in this environment.\n'
    printf '  \033[1;33mSKIP\033[0m  Install it on the target host (apt install shellcheck /\n'
    printf '  \033[1;33mSKIP\033[0m  https://github.com/koalaman/shellcheck) and re-run this suite\n'
    printf '  \033[1;33mSKIP\033[0m  before trusting a release — this is a real, required check\n'
    printf '  \033[1;33mSKIP\033[0m  that this sandbox simply could not execute.\n'
fi

tests_summary_and_exit
