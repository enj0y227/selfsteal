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
#   - the legacy numeric random pick won (Convertit) instead of a real
#     manifest entry (space-frontier/blockworld/chess-arena) — the default
#     template pick never consulted the manifest at all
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
#     manifest included, exactly as it is right now (space-frontier,
#     blockworld, chess-arena, checkers-arena, slither-arena, neon-racing,
#     tower-defense, in that order — whatever it is, this test follows it rather than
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

suite "Scenario: end-to-end — first install picks a manifest template (space-frontier, blockworld, chess-arena, checkers-arena, slither-arena, neon-racing, tower-defense or storywave) and downloads it cleanly (requirements #2-#6)"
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

# Expected file count per template id, driven by an array so a 5th template
# later only needs one new entry here, not a new or-chain everywhere below.
# Each from-scratch template (chess-arena et al.) now ships 6 files: its
# index.html plus 5 branding assets (favicon.svg, favicon-32.png,
# favicon.ico, apple-touch-icon.png, og-image.png) added for the favicon/SEO
# audit. blockworld adds THIRD_PARTY.md on top of that (7); space-frontier's
# own 2 build assets (JS+CSS) on top of that (8).
declare -A EXPECTED_FILE_COUNT=([space-frontier]=8 [blockworld]=7 [chess-arena]=6 [checkers-arena]=6 [slither-arena]=6 [neon-racing]=6 [tower-defense]=6 [storywave]=5 [moment]=5)
_is_known_template_id(){ local id="$1"; [ -n "${EXPECTED_FILE_COUNT[$id]+set}" ]; }

e2e_selected="$(grep -o 'SELECTED_ID=.*' <<< "$e2e_out" | head -1 | cut -d= -f2)"
assert_success "the first-install random pick is a real manifest id (space-frontier, blockworld, chess-arena, checkers-arena, slither-arena, neon-racing, tower-defense or storywave), not a legacy numeric id like Convertit" \
    _is_known_template_id "$e2e_selected"
assert_contains "$e2e_out" "DOWNLOAD_EXIT=0" "download_selected_template succeeds for the picked template"

file_count="$(find "$HTML_DIR_TEST" -type f | wc -l | tr -d ' ')"
expected_file_count="${EXPECTED_FILE_COUNT[$e2e_selected]:-6}"
assert_eq "$file_count" "$expected_file_count" \
    "the right number of files was installed for whichever template was picked (space-frontier: 8 files incl. build assets; blockworld: 7 incl. THIRD_PARTY.md; chess-arena/checkers-arena/slither-arena/neon-racing/tower-defense: 6, index.html + favicon/OG branding assets) — no 'mkdir: No such file or directory' partial failure"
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

suite "Scenario: repeated run — a second install, back to back, still picks a real manifest template (requirement #7)"
REPEAT_HTML_DIR="$WORK_ROOT/html-repeat"
mkdir -p "$REPEAT_HTML_DIR"
repeat_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-repeat" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    HTML_DIR="'"$REPEAT_HTML_DIR"'"
    templates=("1" "2" "3" "4" "5" "6" "7" "8" "9" "10" "11")
    template_names=("10gag" "Converter" "Convertit" "Downloader" "FileCloud" "Games-site" "ModManager" "SpeedTest" "YouTube" "503 Error v1" "503 Error v2")
    _ensure_installer_libs_available >/dev/null 2>&1
    for run in 1 2; do
        selected_template=""
        selected_name=""
        resolve_random_template_choice
        echo "RUN${run}_ID=$selected_template"
    done
' 2>&1)
run1_id="$(grep -o 'RUN1_ID=.*' <<< "$repeat_out" | head -1 | cut -d= -f2)"
run2_id="$(grep -o 'RUN2_ID=.*' <<< "$repeat_out" | head -1 | cut -d= -f2)"
assert_success "first run of a repeated install picks a real manifest template (space-frontier, blockworld, chess-arena, checkers-arena, slither-arena, neon-racing, tower-defense or storywave)" \
    _is_known_template_id "$run1_id"
assert_success "second (repeated) run also picks a real manifest template — no legacy drift on re-run" \
    _is_known_template_id "$run2_id"
assert_not_contains "$repeat_out" "RUN1_ID=1" "run 1 is never legacy id '1' (10gag)"
assert_not_contains "$repeat_out" "RUN2_ID=3" "run 2 is never legacy id '3' (Convertit)"

suite "Scenario: template_command's interactive menu — 'r' (Random Template) installs a real manifest template, never a legacy id (requirement #3, #7)"
TMPL_APP_DIR="$WORK_ROOT/app-tmpl-r"
TMPL_HTML_DIR="$TMPL_APP_DIR/html"
mkdir -p "$TMPL_HTML_DIR"
r_menu_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-rmenu" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    # docker --version succeeds; "compose ps -q" prints nothing, so
    # running_services=0 and template_command skips BOTH the
    # "continue?" prompt and maybe_restart_webservers restart prompt —
    # keeps the stdin script below to just the menu itself.
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR"'"
    HTML_DIR="'"$TMPL_HTML_DIR"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false  # isolate the "r" menu flow from the separate anti-fingerprint mutation feature
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "r\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_not_contains "$r_menu_out" "Встроенные шаблоны" "the menu itself never lists the legacy 1-11 registry"
assert_contains "$r_menu_out" "LEGACY_DOWNLOAD_CALLED=false" \
    "picking 'r' (Random Template) from the real interactive menu never calls the legacy download_template()"
r_menu_file_count="$(find "$TMPL_HTML_DIR" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_success "'r' installed a real template's full file set through the actual menu, not a placeholder (6 files for chess-arena/checkers-arena/slither-arena/neon-racing/tower-defense, 7 for blockworld, 8 for space-frontier)" \
    bash -c '[ "$1" = "6" ] || [ "$1" = "7" ] || [ "$1" = "8" ]' _ "$r_menu_file_count"
assert_file_exists "$TMPL_HTML_DIR/index.html" "index.html landed via the real 'r' menu flow"

suite "Scenario: template_command's interactive menu — typing '1' selects and installs SPACE FRONTIER (display numbering)"
TMPL_APP_DIR_NUM="$WORK_ROOT/app-tmpl-num"
TMPL_HTML_DIR_NUM="$TMPL_APP_DIR_NUM/html"
mkdir -p "$TMPL_HTML_DIR_NUM"
num_menu_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "1\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out" "1)" \
    "the menu prints space-frontier (manifest entry #1) as display number '1)', not its real id"
assert_not_contains "$num_menu_out" "space-frontier)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '1' never reaches the legacy download_template()"
num_menu_file_count="$(find "$TMPL_HTML_DIR_NUM" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count" "8" \
    "typing '1' installed the real space-frontier build (8 files) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM/index.html" "index.html landed via the real '1' menu flow"

suite "Scenario: template_command's interactive menu — typing '2' selects and installs BLOCKWORLD (display numbering)"
TMPL_APP_DIR_NUM2="$WORK_ROOT/app-tmpl-num2"
TMPL_HTML_DIR_NUM2="$TMPL_APP_DIR_NUM2/html"
mkdir -p "$TMPL_HTML_DIR_NUM2"
num_menu_out2=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu2" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM2"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM2"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "2\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out2" "2)" \
    "the menu prints blockworld (manifest entry #2) as display number '2)', not its real id"
assert_not_contains "$num_menu_out2" "blockworld)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out2" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '2' never reaches the legacy download_template()"
num_menu_file_count2="$(find "$TMPL_HTML_DIR_NUM2" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count2" "7" \
    "typing '2' installed the real blockworld build (7 files, incl. THIRD_PARTY.md) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM2/index.html" "index.html landed via the real '2' menu flow"
assert_file_exists "$TMPL_HTML_DIR_NUM2/THIRD_PARTY.md" "THIRD_PARTY.md landed via the real '2' menu flow (attribution preserved)"

suite "Scenario: template_command's interactive menu — typing '3' selects and installs CHESS ARENA (display numbering)"
TMPL_APP_DIR_NUM3="$WORK_ROOT/app-tmpl-num3"
TMPL_HTML_DIR_NUM3="$TMPL_APP_DIR_NUM3/html"
mkdir -p "$TMPL_HTML_DIR_NUM3"
num_menu_out3=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu3" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM3"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM3"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "3\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out3" "3)" \
    "the menu prints chess-arena (manifest entry #3) as display number '3)', not its real id"
assert_not_contains "$num_menu_out3" "chess-arena)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out3" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '3' never reaches the legacy download_template()"
num_menu_file_count3="$(find "$TMPL_HTML_DIR_NUM3" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count3" "6" \
    "typing '3' installed the real chess-arena build (index.html + favicon/OG branding assets) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM3/index.html" "index.html landed via the real '3' menu flow"

suite "Scenario: template_command's interactive menu — typing '4' selects and installs CHECKERS ARENA (display numbering)"
TMPL_APP_DIR_NUM4="$WORK_ROOT/app-tmpl-num4"
TMPL_HTML_DIR_NUM4="$TMPL_APP_DIR_NUM4/html"
mkdir -p "$TMPL_HTML_DIR_NUM4"
num_menu_out4=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu4" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM4"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM4"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "4\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out4" "4)" \
    "the menu prints checkers-arena (manifest entry #4) as display number '4)', not its real id — proves numbering is generated dynamically from the manifest, not hardcoded"
assert_not_contains "$num_menu_out4" "checkers-arena)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out4" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '4' never reaches the legacy download_template()"
num_menu_file_count4="$(find "$TMPL_HTML_DIR_NUM4" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count4" "6" \
    "typing '4' installed the real checkers-arena build (index.html + favicon/OG branding assets) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM4/index.html" "index.html landed via the real '4' menu flow"

suite "Scenario: template_command's interactive menu — typing '5' selects and installs SLITHER ARENA (display numbering)"
TMPL_APP_DIR_NUM5="$WORK_ROOT/app-tmpl-num5"
TMPL_HTML_DIR_NUM5="$TMPL_APP_DIR_NUM5/html"
mkdir -p "$TMPL_HTML_DIR_NUM5"
num_menu_out5=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu5" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM5"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM5"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "5\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out5" "5)" \
    "the menu prints slither-arena (manifest entry #5) as display number '5)', not its real id — proves numbering is generated dynamically from the manifest, not hardcoded"
assert_not_contains "$num_menu_out5" "slither-arena)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out5" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '5' never reaches the legacy download_template()"
num_menu_file_count5="$(find "$TMPL_HTML_DIR_NUM5" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count5" "6" \
    "typing '5' installed the real slither-arena build (index.html + favicon/OG branding assets) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM5/index.html" "index.html landed via the real '5' menu flow"

suite "Scenario: template_command's interactive menu — typing '6' selects and installs NEON RACING (display numbering)"
TMPL_APP_DIR_NUM6="$WORK_ROOT/app-tmpl-num6"
TMPL_HTML_DIR_NUM6="$TMPL_APP_DIR_NUM6/html"
mkdir -p "$TMPL_HTML_DIR_NUM6"
num_menu_out6=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu6" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM6"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM6"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "6\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out6" "6)" \
    "the menu prints neon-racing (manifest entry #6) as display number '6)', not its real id — proves numbering is generated dynamically from the manifest, not hardcoded"
assert_not_contains "$num_menu_out6" "neon-racing)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out6" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '6' never reaches the legacy download_template()"
num_menu_file_count6="$(find "$TMPL_HTML_DIR_NUM6" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count6" "6" \
    "typing '6' installed the real neon-racing build (index.html + favicon/OG branding assets) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM6/index.html" "index.html landed via the real '6' menu flow"

suite "Scenario: template_command's interactive menu — typing '7' selects and installs TOWER DEFENSE (display numbering)"
TMPL_APP_DIR_NUM7="$WORK_ROOT/app-tmpl-num7"
TMPL_HTML_DIR_NUM7="$TMPL_APP_DIR_NUM7/html"
mkdir -p "$TMPL_HTML_DIR_NUM7"
num_menu_out7=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-nummenu7" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR_NUM7"'"
    HTML_DIR="'"$TMPL_HTML_DIR_NUM7"'"
    WEB_SERVER="caddy"
    RANDOMIZE_TEMPLATE=false
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "7\n\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$num_menu_out7" "7)" \
    "the menu prints tower-defense (manifest entry #7) as display number '7)', not its real id — proves numbering is generated dynamically from the manifest, not hardcoded"
assert_not_contains "$num_menu_out7" "tower-defense)" \
    "...and it does NOT print the raw manifest id as the menu key"
assert_contains "$num_menu_out7" "LEGACY_DOWNLOAD_CALLED=false" \
    "typing '7' never reaches the legacy download_template()"
num_menu_file_count7="$(find "$TMPL_HTML_DIR_NUM7" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$num_menu_file_count7" "6" \
    "typing '7' installed the real tower-defense build (index.html + favicon/OG branding assets) via its display number"
assert_file_exists "$TMPL_HTML_DIR_NUM7/index.html" "index.html landed via the real '7' menu flow"

suite "Scenario: template_command's interactive menu — a display number beyond the current manifest (e.g. '10', with 9 templates listed) is an invalid choice, not a legacy id (requirement #2)"
TMPL_APP_DIR2="$WORK_ROOT/app-tmpl-legacy"
TMPL_HTML_DIR2="$TMPL_APP_DIR2/html"
mkdir -p "$TMPL_HTML_DIR2"
legacy_menu_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-legacymenu" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR2"'"
    HTML_DIR="'"$TMPL_HTML_DIR2"'"
    WEB_SERVER="caddy"
    LEGACY_DOWNLOAD_CALLED=false
    download_template() { LEGACY_DOWNLOAD_CALLED=true; return 1; }
    printf "10\n0\n" | template_command
    echo "LEGACY_DOWNLOAD_CALLED=$LEGACY_DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$legacy_menu_out" "Invalid option" \
    "typing '10' (one past the 9 real manifest entries) at the real menu prompt is an invalid option, not a template choice"
assert_contains "$legacy_menu_out" "LEGACY_DOWNLOAD_CALLED=false" \
    "...and it never reaches download_template() either"
legacy_menu_file_count="$(find "$TMPL_HTML_DIR2" -type f 2>/dev/null | wc -l | tr -d ' ')"
assert_eq "$legacy_menu_file_count" "0" "...nothing at all gets installed for an id the menu no longer recognises"

suite "Scenario: template_command's interactive menu — 'k' (Keep Current) never touches templates at all"
TMPL_APP_DIR3="$WORK_ROOT/app-tmpl-keep"
TMPL_HTML_DIR3="$TMPL_APP_DIR3/html"
mkdir -p "$TMPL_HTML_DIR3"
keep_menu_out=$(env UPDATE_URL="$REPO_SCRIPT_URL" \
    TEMPLATES_GIT_URL="$REPO_DIR" \
    TEMPLATES_RAW_BASE_URL="$(_to_file_url "$REPO_DIR")" \
    TEMPLATES_CACHE_DIR="$WORK_ROOT/tpl-cache-keepmenu" \
    bash -c '
    set -- help
    source "'"$BARE_SCRIPT"'" >/dev/null 2>&1
    set +e
    check_running_as_root() { return 0; }
    docker() {
        case "$1" in
            --version) return 0 ;;
            compose) return 0 ;;
        esac
        return 0
    }
    APP_DIR="'"$TMPL_APP_DIR3"'"
    HTML_DIR="'"$TMPL_HTML_DIR3"'"
    WEB_SERVER="caddy"
    DOWNLOAD_CALLED=false
    download_selected_template() { DOWNLOAD_CALLED=true; return 0; }
    printf "k\n\n0\n" | template_command
    echo "DOWNLOAD_CALLED=$DOWNLOAD_CALLED"
' 2>&1)
assert_contains "$keep_menu_out" "Current template preserved" "'k' shows the keep-current confirmation"
assert_contains "$keep_menu_out" "DOWNLOAD_CALLED=false" "...and never calls any template download function at all"

tests_summary_and_exit
