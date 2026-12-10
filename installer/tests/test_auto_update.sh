#!/usr/bin/env bash
# ============================================================================
# test_auto_update.sh — the periodic/systemd-timer auto-update mechanism
# (installer/lib/auto_update.sh), exercised against REAL code: a real local
# git repo stands in for github.com/enj0y227/selfsteal (same technique as
# test_install_scenario.sh), and every scenario calls the real functions
# (auto_update_run, au_update_script_and_installer, au_sync_templates,
# au_acquire_lock, auto_update_write_units) — nothing here is mocked except
# `systemctl`/`docker`, which would otherwise touch the real host.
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

# --- A real git repo standing in for github.com/enj0y227/selfsteal, built
#     from this project's own current tree (same technique as
#     test_install_scenario.sh). ------------------------------------------
REPO_DIR="$WORK_ROOT/repo"
mkdir -p "$REPO_DIR"
cp "$ROOT_DIR/selfsteal.sh" "$REPO_DIR/selfsteal.sh"
cp -r "$ROOT_DIR/installer" "$REPO_DIR/installer"
rm -rf "$REPO_DIR/installer/tests"
(
    cd "$REPO_DIR" && git init -q -b main && git add -A \
        && git -c user.name=test -c user.email=test@test.local commit -q -m init
)
REPO_SCRIPT_URL="$(_to_file_url "$REPO_DIR/selfsteal.sh")"
REPO_RAW_BASE="$(_to_file_url "$REPO_DIR")"

# _new_old_install <name> — a fresh "old installation" dir: current
# selfsteal.sh + installer/lib, with SCRIPT_VERSION rewritten down to a
# clearly-older fake version so au_update_script_and_installer's
# version-equality short-circuit doesn't skip the update in these tests.
_new_old_install() {
    local name="$1"
    local dir="$WORK_ROOT/$name"
    rm -rf "$dir"
    mkdir -p "$dir/installer/lib"
    sed 's/^SCRIPT_VERSION=".*"$/SCRIPT_VERSION="0.0.1"/' "$ROOT_DIR/selfsteal.sh" > "$dir/selfsteal.sh"
    chmod +x "$dir/selfsteal.sh"
    cp "$ROOT_DIR/installer/lib/template_loader.sh" "$dir/installer/lib/template_loader.sh"
    cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$dir/installer/lib/caddy_generator.sh"
    cp "$ROOT_DIR/installer/lib/auto_update.sh" "$dir/installer/lib/auto_update.sh"
    printf '%s' "$dir/selfsteal.sh"
}

# ============================================================================
suite "auto_update.sh — API loads cleanly and is wired into selfsteal.sh"
# ============================================================================
api_check=$(bash -c '
    set -- help
    source "'"$ROOT_DIR/selfsteal.sh"'" >/dev/null 2>&1
    echo "AUTO_UPDATE_AVAILABLE=$AUTO_UPDATE_AVAILABLE"
    echo "FN_RUN=$(declare -F auto_update_run >/dev/null 2>&1 && echo yes || echo no)"
    echo "FN_CMD=$(declare -F auto_update_command >/dev/null 2>&1 && echo yes || echo no)"
' 2>&1)
assert_contains "$api_check" "AUTO_UPDATE_AVAILABLE=true" "selfsteal.sh loads installer/lib/auto_update.sh and considers its API compatible"
assert_contains "$api_check" "FN_RUN=yes" "auto_update_run is defined"
assert_contains "$api_check" "FN_CMD=yes" "auto_update_command is defined"

# ============================================================================
suite "Scenario: script + installer/ update — no backup files are ever created"
# ============================================================================
old1="$(_new_old_install case1)"
old1_dir="$(dirname "$old1")"
out1=$(env UPDATE_URL="$REPO_SCRIPT_URL" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    au_update_script_and_installer; echo "EXIT=$?"
' "$old1" "$old1" 2>&1)
assert_contains "$out1" "EXIT=0" "au_update_script_and_installer succeeds"
assert_not_contains "$(cat "$old1")" 'SCRIPT_VERSION="0.0.1"' "the script on disk was actually replaced (old fake version gone)"
assert_success "the updated script is still valid bash" bash -n "$old1"
diff -q "$ROOT_DIR/installer/lib/template_loader.sh" "$old1_dir/installer/lib/template_loader.sh" >/dev/null 2>&1
assert_eq "$?" "0" "installer/lib/template_loader.sh was synced byte-for-byte"

backup_count1=$(find "$old1_dir" -maxdepth 3 -iname '*.backup-*' -o -iname '*backup*' 2>/dev/null | wc -l | tr -d ' ')
assert_eq "$backup_count1" "0" "no .backup-* (or any backup-named) file/dir was created anywhere — this path never keeps old-version copies"

# ============================================================================
suite "Scenario: template content changed on GitHub, installer version UNCHANGED — sync still detects and applies it"
# ============================================================================
old2="$(_new_old_install case2)"
app_dir2="$WORK_ROOT/app2"
html_dir2="$app_dir2/html"
mkdir -p "$html_dir2"

# Install chess-arena for real (via tpl_download, exactly like a real
# install would), then deliberately mark the stored "last known" checksum
# as stale (simulating "this content was fine at a PAST sync, but GitHub's
# copy has since changed") — the manifest's version field is NOT touched,
# matching the task's explicit "a template can change without the
# installer's version changing at all".
setup2=$(env TEMPLATES_GIT_URL="$REPO_DIR" TEMPLATES_RAW_BASE_URL="$REPO_RAW_BASE" bash -c '
    old="$1"; app_dir="$2"; html_dir="$3"
    set -- help; source "$old" >/dev/null 2>&1; set +e
    TEMPLATES_CACHE_DIR="'"$WORK_ROOT"'/tpl-cache2"
    APP_DIR="$app_dir"; HTML_DIR="$html_dir"
    fetch_templates_manifest || { echo "MANIFEST_FAIL"; exit 1; }
    tpl_download "$TEMPLATES_MANIFEST_FILE" "chess-arena" "$HTML_DIR" || { echo "DOWNLOAD_FAIL"; exit 1; }
    real_checksum="$(_au_dir_checksum "$HTML_DIR")"
    au_write_template_state "chess-arena" "1.0.0" "stale-checksum-simulating-upstream-drift"
    echo "REAL_CHECKSUM=$real_checksum"
' _ "$old2" "$app_dir2" "$html_dir2" 2>&1)
assert_contains "$setup2" "REAL_CHECKSUM=" "setup: chess-arena installed for real and its pristine checksum computed"
real_checksum2=$(sed -n 's/^REAL_CHECKSUM=//p' <<< "$setup2" | tail -1)

out2=$(env UPDATE_URL="$REPO_SCRIPT_URL" TEMPLATES_GIT_URL="$REPO_DIR" TEMPLATES_RAW_BASE_URL="$REPO_RAW_BASE" bash -c '
    old="$1"; app_dir="$2"; html_dir="$3"
    set -- help; source "$old" >/dev/null 2>&1; set +e
    TEMPLATES_CACHE_DIR="'"$WORK_ROOT"'/tpl-cache2"
    APP_DIR="$app_dir"; HTML_DIR="$html_dir"
    au_sync_templates; echo "EXIT=$?"
' _ "$old2" "$app_dir2" "$html_dir2" 2>&1)
assert_contains "$out2" "EXIT=0" "au_sync_templates succeeds"

state2="$app_dir2/.template_state"
assert_success "the stored checksum was corrected to the real pristine content hash" \
    grep -q "TEMPLATE_CHECKSUM=$real_checksum2" "$state2"
assert_not_contains "$(cat "$state2")" "stale-checksum-simulating-upstream-drift" \
    "...the stale/fake checksum is gone, replaced by the real one"
assert_file_exists "$html_dir2/index.html" "chess-arena's index.html is still present after the (re-)sync"

# ============================================================================
suite "Scenario: checksum matches — sync makes NO changes at all"
# ============================================================================
old3="$(_new_old_install case3)"
app_dir3="$WORK_ROOT/app3"
html_dir3="$app_dir3/html"
mkdir -p "$html_dir3"

setup3=$(env TEMPLATES_GIT_URL="$REPO_DIR" TEMPLATES_RAW_BASE_URL="$REPO_RAW_BASE" bash -c '
    old="$1"; app_dir="$2"; html_dir="$3"
    set -- help; source "$old" >/dev/null 2>&1; set +e
    TEMPLATES_CACHE_DIR="'"$WORK_ROOT"'/tpl-cache3"
    APP_DIR="$app_dir"; HTML_DIR="$html_dir"
    fetch_templates_manifest || exit 1
    tpl_download "$TEMPLATES_MANIFEST_FILE" "chess-arena" "$HTML_DIR" || exit 1
    real_checksum="$(_au_dir_checksum "$HTML_DIR")"
    au_write_template_state "chess-arena" "1.0.0" "$real_checksum"
    echo "REAL_CHECKSUM=$real_checksum"
' _ "$old3" "$app_dir3" "$html_dir3" 2>&1)
real_checksum3=$(sed -n 's/^REAL_CHECKSUM=//p' <<< "$setup3" | tail -1)
assert_success "setup: real checksum captured" bash -c '[ -n "$1" ]' _ "$real_checksum3"

state3="$app_dir3/.template_state"
mtime_before3=$(stat -c %Y "$state3" 2>/dev/null || stat -f %m "$state3" 2>/dev/null)
index_hash_before3=$(sha256sum "$html_dir3/index.html" | awk '{print $1}')
sleep 1

out3=$(env UPDATE_URL="$REPO_SCRIPT_URL" TEMPLATES_GIT_URL="$REPO_DIR" TEMPLATES_RAW_BASE_URL="$REPO_RAW_BASE" bash -c '
    old="$1"; app_dir="$2"; html_dir="$3"
    set -- help; source "$old" >/dev/null 2>&1; set +e
    TEMPLATES_CACHE_DIR="'"$WORK_ROOT"'/tpl-cache3"
    APP_DIR="$app_dir"; HTML_DIR="$html_dir"
    au_sync_templates; echo "EXIT=$?"
' _ "$old3" "$app_dir3" "$html_dir3" 2>&1)
assert_contains "$out3" "EXIT=0" "au_sync_templates succeeds when already up to date"

index_hash_after3=$(sha256sum "$html_dir3/index.html" | awk '{print $1}')
assert_eq "$index_hash_after3" "$index_hash_before3" \
    "index.html content is byte-identical — a matching checksum means NO reinstall/mutation happened"
mtime_after3=$(stat -c %Y "$state3" 2>/dev/null || stat -f %m "$state3" 2>/dev/null)
assert_eq "$mtime_after3" "$mtime_before3" \
    "...the state file itself was not even rewritten (truly a no-op, not just a no-visible-change)"

# ============================================================================
suite "Scenario: GitHub unreachable — nothing is changed, run is skipped cleanly"
# ============================================================================
old4="$(_new_old_install case4)"
old4_dir="$(dirname "$old4")"
app_dir4="$WORK_ROOT/app4"
html_dir4="$app_dir4/html"
mkdir -p "$html_dir4"
echo "<html>unchanged sentinel</html>" > "$html_dir4/index.html"
echo "TEMPLATE_ID=chess-arena" > "$app_dir4/.template_state"
echo "TEMPLATE_CHECKSUM=whatever" >> "$app_dir4/.template_state"

script_before4="$(cat "$old4")"
unreachable_url="$(_to_file_url "$WORK_ROOT/does-not-exist-at-all/selfsteal.sh")"

out4=$(env UPDATE_URL="$unreachable_url" AUTO_UPDATE_STATE_DIR="$WORK_ROOT/au-state4" bash -c '
    old="$1"; app_dir="$2"; html_dir="$3"
    set -- help; source "$old" >/dev/null 2>&1; set +e
    APP_DIR="$app_dir"; HTML_DIR="$html_dir"
    auto_update_run; echo "EXIT=$?"
' _ "$old4" "$app_dir4" "$html_dir4" 2>&1)
assert_contains "$out4" "EXIT=0" "auto_update_run itself reports a clean (non-error) skip, not a crash"
assert_eq "$(cat "$old4")" "$script_before4" "the script file is byte-identical — unreachable GitHub touched nothing"
assert_eq "$(cat "$html_dir4/index.html")" "<html>unchanged sentinel</html>" "the template file is untouched too"
assert_contains "$(cat "$WORK_ROOT/au-state4/last-run.state" 2>/dev/null)" "STATUS=skipped-no-network" \
    "last-run status correctly records why nothing happened"

# ============================================================================
suite "Scenario: parallel run protection (flock)"
# ============================================================================
if command -v flock >/dev/null 2>&1; then
    lock_dir5="$WORK_ROOT/au-state5"
    mkdir -p "$lock_dir5"
    lock_file5="$lock_dir5/auto-update.lock"
    exec 8>"$lock_file5"
    flock -n 8   # hold the lock in THIS test process, simulating a run already in progress

    old5="$(_new_old_install case5)"
    out5=$(env AUTO_UPDATE_STATE_DIR="$lock_dir5" bash -c '
        old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
        au_acquire_lock; echo "LOCK_EXIT=$?"
    ' "$old5" "$old5" 2>&1)
    assert_contains "$out5" "LOCK_EXIT=1" "a second process cannot acquire the lock while the first still holds it"

    flock -u 8
    exec 8>&-
else
    echo "  SKIP  flock not installed — parallel-run protection scenario not exercised"
fi

# ============================================================================
suite "Scenario: systemd timer unit — correct oneshot service + configurable interval"
# ============================================================================
old6="$(_new_old_install case6)"
units_dir6="$WORK_ROOT/systemd-units6"
mkdir -p "$units_dir6"

out6=$(env AUTO_UPDATE_STATE_DIR="$WORK_ROOT/au-state6" \
    AUTO_UPDATE_SYSTEMD_SERVICE="$units_dir6/svc.service" \
    AUTO_UPDATE_SYSTEMD_TIMER="$units_dir6/svc.timer" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    systemctl() { return 0; }   # stub: never touch the real systemd on the test host
    auto_update_write_units; echo "EXIT=$?"
' "$old6" "$old6" 2>&1)
assert_contains "$out6" "EXIT=0" "auto_update_write_units succeeds"
assert_file_exists "$units_dir6/svc.service" "the .service unit file was written"
assert_file_exists "$units_dir6/svc.timer" "the .timer unit file was written"
assert_contains "$(cat "$units_dir6/svc.service")" "Type=oneshot" \
    "the service is Type=oneshot — nothing stays resident between runs"
assert_contains "$(cat "$units_dir6/svc.service")" "auto-update" \
    "ExecStart invokes the auto-update subcommand"
assert_contains "$(cat "$units_dir6/svc.timer")" "OnUnitActiveSec=6h" \
    "default interval is 6 hours, as required"

out6b=$(env AUTO_UPDATE_STATE_DIR="$WORK_ROOT/au-state6" \
    AUTO_UPDATE_SYSTEMD_SERVICE="$units_dir6/svc.service" \
    AUTO_UPDATE_SYSTEMD_TIMER="$units_dir6/svc.timer" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    systemctl() { return 0; }
    au_set_interval_hours 3
    auto_update_write_units; echo "EXIT=$?"
' "$old6" "$old6" 2>&1)
assert_contains "$out6b" "EXIT=0" "regenerating units after changing the interval succeeds"
assert_contains "$(cat "$units_dir6/svc.timer")" "OnUnitActiveSec=3h" \
    "the interval is genuinely configurable — now reflects the new value"

tests_summary_and_exit
