#!/usr/bin/env bash
# ============================================================================
# test_install_scenario.sh — reproduces, end-to-end against REAL code (no
# mocks for the core logic), the exact production bug reported after
# publishing Selfsteal as a single repo:
#
#   - /usr/local/bin/selfsteal existed, /usr/local/bin/installer/ did not
#     (install_management_script only ever copied a LOCAL installer/ next
#     to the invocation — a bare single-file curl|bash/`bash selfsteal.sh`
#     run has none, so nothing was ever installed for future runs)
#   - "installer/lib/caddy_generator.sh not found alongside this script"
#     -> fell back to the legacy inline Caddy generator
#   - the legacy numeric random pick won (Convertit) instead of the
#     manifest's only entry (space-frontier) — the default template pick
#     never consulted the manifest at all
#   - the download then failed with "mkdir: No such file or directory" /
#     "Failed to create directory: assets" (a stale-cwd bug in
#     download_via_git left the shell sitting inside a directory it had
#     just rm -rf'd), papered over by a silently-created fallback page
#
# SELFSTEAL_INSTALL_TARGET (a test-only override added alongside this fix
# — see install_management_script) stands in for /usr/local/bin so this
# needs no root and touches nothing on the real system. A real local git
# repo, built from this project's own current tree, stands in for
# github.com/enj0y227/selfsteal so the git/API/raw code paths run for
# real, exactly like test_integration_local_repo.sh does for the loader
# alone.
# ============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    echo "SKIP: this suite needs both git and curl on PATH."
    exit 0
fi
if ! command -v jq >/dev/null 2>&1; then
    echo "SKIP: this suite needs jq (manifest-driven template subsystem) on PATH."
    exit 0
fi

_to_file_url() {
    local p="$1"
    if command -v cygpath >/dev/null 2>&1; then
        printf 'file:///%s' "$(cygpath -m "$p")"
    else
        printf 'file://%s' "$p"
    fi
}

WORK_ROOT="$(mktemp -d)"
cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

# --- Build a real git repo standing in for github.com/enj0y227/selfsteal,
#     from THIS project's own current tree: selfsteal.sh + installer/,
#     manifest included, exactly as it is right now (space-frontier only,
#     per this task — whatever it is, this test follows it rather than
#     hardcoding a duplicate copy that could drift out of sync). ---------
REPO_DIR="$WORK_ROOT/repo"
mkdir -p "$REPO_DIR"
cp "$ROOT_DIR/selfsteal.sh" "$REPO_DIR/selfsteal.sh"
cp -r "$ROOT_DIR/installer" "$REPO_DIR/installer"
rm -rf "$REPO_DIR/installer/tests"   # irrelevant to what's fetched/cloned; keeps the repo small
(
    cd "$REPO_DIR" && git init -q -b main && git add -A \
        && git -c user.name=test -c user.email=test@test.local commit -q -m init
)
REPO_SCRIPT_URL="$(_to_file_url "$REPO_DIR/selfsteal.sh")"

# The "single downloaded file" — no installer/ next to it at all, exactly
# the `curl -fsSL "$UPDATE_URL" | bash` / `curl ... -o selfsteal.sh &&
# bash selfsteal.sh` scenario that triggered the bug.
BARE_SCRIPT="$WORK_ROOT/bare/selfsteal.sh"
mkdir -p "$(dirname "$BARE_SCRIPT")"
cp "$REPO_DIR/selfsteal.sh" "$BARE_SCRIPT"

suite "Scenario: fresh single-file install creates /usr/local/bin/installer/ (requirement #1)"
INSTALL_DIR="$WORK_ROOT/usr-local-bin"
mkdir -p "$INSTALL_DIR"
install_out1=$(env UPDATE_URL="$REPO_SCRIPT_URL" SELFSTEAL_INSTALL_TARGET="$INSTALL_DIR/selfsteal" bash -c '
    script="$1"
    set -- help
    source "$script" >/dev/null 2>&1
    set +e
    install_management_script
    echo "INSTALL_MGMT_EXIT=$?"
' "$BARE_SCRIPT" "$BARE_SCRIPT" 2>&1)

assert_contains "$install_out1" "INSTALL_MGMT_EXIT=0" \
    "install_management_script reports success for a fresh single-file install"
assert_file_exists "$INSTALL_DIR/selfsteal" "the management script itself was installed"
assert_dir_exists "$INSTALL_DIR/installer" \
    "installer/ now exists next to the installed script (was previously missing — the reported bug)"
assert_file_exists "$INSTALL_DIR/installer/lib/caddy_generator.sh" "caddy_generator.sh was synced"
assert_file_exists "$INSTALL_DIR/installer/lib/template_loader.sh" "template_loader.sh was synced"

suite "Scenario: the INSTALLED script finds caddy_generator.sh on its own next run"
resource_out=$(bash -c '
    set -- help
    source "'"$INSTALL_DIR/selfsteal"'" >/dev/null 2>&1
    echo "CADDY_GENERATOR_AVAILABLE=$CADDY_GENERATOR_AVAILABLE"
    echo "TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
' 2>&1)
assert_contains "$resource_out" "CADDY_GENERATOR_AVAILABLE=true" \
    "re-running the INSTALLED script (not the original bare file) finds and sources caddy_generator.sh — no more 'not found alongside this script'"
assert_contains "$resource_out" "TEMPLATE_LOADER_AVAILABLE=true" \
    "re-running the INSTALLED script also finds and sources template_loader.sh"

suite "Scenario: a bare single-file run also fetches the libs for ITSELF, not just for next time"
bootstrap_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    echo "BEFORE_TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
    _ensure_installer_libs_available
    echo "ENSURE_EXIT=$?"
    echo "AFTER_TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
    echo "AFTER_CADDY_GENERATOR_AVAILABLE=$CADDY_GENERATOR_AVAILABLE"
' 2>&1)
assert_contains "$bootstrap_out" "BEFORE_TEMPLATE_LOADER_AVAILABLE=false" \
    "confirms the bug precondition: a bare single-file run starts with the manifest subsystem unavailable"
assert_contains "$bootstrap_out" "ENSURE_EXIT=0" "_ensure_installer_libs_available succeeds"
assert_contains "$bootstrap_out" "AFTER_TEMPLATE_LOADER_AVAILABLE=true" \
    "...and makes the manifest subsystem available for THIS run, before any template is picked"
assert_contains "$bootstrap_out" "AFTER_CADDY_GENERATOR_AVAILABLE=true" \
    "...and the Caddy generator too"

suite "Scenario: end-to-end — first install picks SPACE FRONTIER and downloads it cleanly (requirements #2-#6)"
HTML_DIR_TEST="$WORK_ROOT/html"
mkdir -p "$HTML_DIR_TEST"
e2e_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    HTML_DIR="'"$HTML_DIR_TEST"'"
    # Isolate the DOWNLOAD step itself from the separate, pre-existing
    # anti-fingerprint mutation feature (randomize_template), which runs
    # right after a successful download and deliberately ADDS/renames
    # files on purpose — unrelated to whether the download itself
    # succeeded cleanly, which is what this scenario is checking.
    RANDOMIZE_TEMPLATE=false
    templates=("1" "2" "3" "4" "5" "6" "7" "8" "9" "10" "11")
    template_names=("10gag" "Converter" "Convertit" "Downloader" "FileCloud" "Games-site" "ModManager" "SpeedTest" "YouTube" "503 Error v1" "503 Error v2")
    selected_template=""
    selected_name=""
    _ensure_installer_libs_available >/dev/null 2>&1
    resolve_random_template_choice
    echo "SELECTED_ID=$selected_template"
    echo "SELECTED_NAME=$selected_name"
    download_selected_template "$selected_template"
    echo "DOWNLOAD_EXIT=$?"
' 2>&1)

assert_contains "$e2e_out" "SELECTED_ID=space-frontier" \
    "the first-install random pick is space-frontier — the manifest catalog's only (and now primary) entry, not a legacy numeric id like Convertit"
assert_contains "$e2e_out" "DOWNLOAD_EXIT=0" "download_selected_template succeeds for the picked template"

file_count="$(find "$HTML_DIR_TEST" -type f | wc -l | tr -d ' ')"
assert_eq "$file_count" "3" \
    "exactly 3 files were installed (index.html + 2 assets) — matches the real space-frontier build, no 'mkdir: No such file or directory' partial failure"
assert_file_exists "$HTML_DIR_TEST/index.html" "index.html landed in HTML_DIR"
assert_not_contains "$(cat "$HTML_DIR_TEST/index.html" 2>/dev/null)" "Service Ready" \
    "no fallback/placeholder page (create_fallback_html's marker text) was installed in place of the real template"
assert_not_contains "$e2e_out" "Creating fallback template" \
    "download_template's own fallback-creation path never fires on a successful download"

suite "Scenario: a genuinely failed download is reported clearly, with NO fallback page (requirement #3)"
# Legacy id '3' (Convertit, folder 'converter') has no hosting at
# installer/templates/templates/converter in the new single repo — every
# one of download_via_git/_api/_curl_fallback must fail to find it, and
# download_template must say so clearly instead of writing a fallback
# page over the empty HTML_DIR.
FAIL_HTML_DIR="$WORK_ROOT/html-fail"
mkdir -p "$FAIL_HTML_DIR"
fail_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    HTML_DIR="'"$FAIL_HTML_DIR"'"
    download_template "3"
    echo "DOWNLOAD_EXIT=$?"
' 2>&1)
assert_not_contains "$fail_out" "DOWNLOAD_EXIT=0" "download_template reports failure when no method can find the legacy folder"
assert_contains "$fail_out" "none found files" "the failure reason is spelled out, not just a generic 'failed'"
assert_dir_exists "$FAIL_HTML_DIR" "HTML_DIR itself still exists"
fail_file_count="$(find "$FAIL_HTML_DIR" -type f | wc -l | tr -d ' ')"
assert_eq "$fail_file_count" "0" \
    "NOTHING was written into HTML_DIR on failure — no fallback/placeholder page masking the error"

suite "Scenario: rollback — a verified installer/ that can't be swapped in leaves the OLD one untouched (requirement #1 safety)"
ROLLBACK_TARGET="$WORK_ROOT/rollback-target/installer"
mkdir -p "$ROLLBACK_TARGET/lib"
printf '#!/usr/bin/env bash\n# OLD-GOOD-MARKER\n' > "$ROLLBACK_TARGET/lib/template_loader.sh"
printf '#!/usr/bin/env bash\n# OLD-GOOD-MARKER\n' > "$ROLLBACK_TARGET/lib/caddy_generator.sh"

rollback_out=$(bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    # Force the atomic-replace step to fail deterministically (a chmod-
    # based read-only directory is unreliable across filesystems — same
    # reasoning as the mv-shadowing trick in
    # test_selfsteal_integration.sh'"'"'s SSL partial-failure scenario:
    # bash resolves an unqualified simple command against shell
    # functions before PATH, so this intercepts ONLY the one `mv` call
    # that lands the new installer/ into place, after rm -rf and the
    # backup have already happened).
    mv() {
        if [ "$2" = "'"$ROLLBACK_TARGET"'" ]; then
            return 1
        fi
        command mv "$@"
    }
    _install_installer_dir_safely "'"$REPO_DIR"'/installer" "'"$ROLLBACK_TARGET"'"
    echo "SAFE_INSTALL_EXIT=$?"
' 2>&1)

assert_not_contains "$rollback_out" "SAFE_INSTALL_EXIT=0" \
    "_install_installer_dir_safely reports failure when the atomic replace step cannot complete"
assert_contains "$(cat "$ROLLBACK_TARGET/lib/template_loader.sh" 2>/dev/null)" "OLD-GOOD-MARKER" \
    "the old installer/ survives completely untouched — no half-replaced state"
assert_contains "$(cat "$ROLLBACK_TARGET/lib/caddy_generator.sh" 2>/dev/null)" "OLD-GOOD-MARKER" \
    "...on both files, not just one"

tests_summary_and_exit
