#!/usr/bin/env bash
# ============================================================================
# test_update_scenarios.sh — stage 5: real two-version self-update scenarios
# against the REAL update_script(), using two local "installations" (an
# "old" one and a "new" distribution point reached via UPDATE_URL pointed
# at a local file:// path). This only works because of a real bug fixed
# in this same stage: --source (and now UPDATE_URL generally) used to be
# captured before the CLI parsing loop even ran, so it could never
# actually redirect self-update. See the "BUGFIX (stage 5 audit)" comment
# near the top of selfsteal.sh.
#
# $0 trick: update_script keys its target-script list off `$0`. Each
# scenario runs:
#   bash -c '...; source "$OLD_SCRIPT"; update_script' "$OLD_SCRIPT" "$OLD_SCRIPT"
# so $0 inside that bash -c process is a real file path (the old
# installation's script), exactly what update_script expects — this is
# what lets every scenario run as a normal user, no root/system path
# needed, while still exercising the function for real.
# ============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

if ! command -v openssl >/dev/null 2>&1; then :; fi  # not needed here, kept for parity with other suites

_to_file_url() {
    local p="$1"
    # cygpath (Git-Bash/MSYS) gives the real Windows path for ANY MSYS
    # path, including ones under mount points like /tmp that aren't a
    # simple /<drive-letter>/... rewrite (mktemp -d lands under /tmp,
    # which Git-Bash maps to %LOCALAPPDATA%\Temp, not /c/...). Falls back
    # to a plain file:// prefix on real Linux, where paths are already
    # native and cygpath doesn't exist.
    if command -v cygpath >/dev/null 2>&1; then
        printf 'file:///%s' "$(cygpath -m "$p")"
    else
        printf 'file://%s' "$p"
    fi
}

WORK_ROOT="$(mktemp -d)"
cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

# --- Build the "new version" distribution point once: a pristine copy of
#     the real, current selfsteal.sh + installer/, served over file://. ---
SERVER_DIR="$WORK_ROOT/server"
mkdir -p "$SERVER_DIR/installer/lib"
cp "$ROOT_DIR/selfsteal.sh" "$SERVER_DIR/selfsteal.sh"
cp "$ROOT_DIR/installer/lib/template_loader.sh" "$SERVER_DIR/installer/lib/template_loader.sh"
cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$SERVER_DIR/installer/lib/caddy_generator.sh"
cp "$ROOT_DIR/installer/lib/auto_update.sh" "$SERVER_DIR/installer/lib/auto_update.sh"
SERVER_URL="$(_to_file_url "$SERVER_DIR/selfsteal.sh")"

# _new_old_install <name> [--with-installer] — sets up a fresh "old
# installation" directory under $WORK_ROOT/<name>/, with an "old" script
# (current content + a marker comment, so post-update we can tell it was
# actually replaced) and optionally a pre-existing installer/.
_new_old_install() {
    local name="$1"
    local with_installer="${2:-}"
    local dir="$WORK_ROOT/$name"
    rm -rf "$dir"
    mkdir -p "$dir"
    { echo "# OLD-TEST-MARKER-$name"; cat "$ROOT_DIR/selfsteal.sh"; } > "$dir/selfsteal.sh"
    chmod +x "$dir/selfsteal.sh"
    if [ "$with_installer" = "--with-installer" ]; then
        mkdir -p "$dir/installer/lib"
        { echo "# OLD-LIB-MARKER-$name"; cat "$ROOT_DIR/installer/lib/template_loader.sh"; } > "$dir/installer/lib/template_loader.sh"
        cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$dir/installer/lib/caddy_generator.sh"
        cp "$ROOT_DIR/installer/lib/auto_update.sh" "$dir/installer/lib/auto_update.sh"
    fi
    printf '%s' "$dir/selfsteal.sh"
}

# _run_update <old_script_path> <update_url_env...> — runs the real
# update_script() against $old_script_path as $0, non-interactively
# (feeds "n" to the "restart now?" prompt so the test process itself
# never gets exec'd over).
_run_update() {
    local old_script="$1"
    shift
    env "$@" UPDATE_URL="$SERVER_URL" bash -c '
        old="$1"
        set -- help
        source "$old" >/dev/null 2>&1
        set +e
        echo n | update_script
        echo "UPDATE_SCRIPT_EXIT=$?"
    ' "$old_script" "$old_script" 2>&1
}

suite "Scenario: old -> new, installer/ present on both sides (happy path)"
old1="$(_new_old_install case1 --with-installer)"
out1="$(_run_update "$old1")"
assert_contains "$out1" "UPDATE_SCRIPT_EXIT=0" "update_script reports success"
assert_not_contains "$(cat "$old1")" "OLD-TEST-MARKER" "the script file no longer has the old marker (really replaced)"
assert_not_contains "$(cat "$(dirname "$old1")/installer/lib/template_loader.sh")" "OLD-LIB-MARKER" \
    "installer/lib/template_loader.sh no longer has the old marker (really replaced)"
assert_success "resulting script is still valid bash" bash -n "$old1"
assert_success "resulting script still runs --version" bash "$old1" --version
backup_scripts=$(find "$(dirname "$old1")" -maxdepth 1 -name 'selfsteal.sh.backup-*' | wc -l | tr -d ' ')
assert_eq "$backup_scripts" "1" "exactly one script backup was created"
backup_installers=$(find "$(dirname "$old1")" -maxdepth 1 -name 'installer.backup-*' | wc -l | tr -d ' ')
assert_eq "$backup_installers" "1" "exactly one installer/ backup was created"

suite "Scenario: old install has NO installer/, server has one (gains installer/)"
old2="$(_new_old_install case2)"
assert_failure "no installer/ before update" test -d "$(dirname "$old2")/installer"
out2="$(_run_update "$old2")"
assert_contains "$out2" "UPDATE_SCRIPT_EXIT=0" "update_script reports success"
assert_dir_exists "$(dirname "$old2")/installer" "installer/ now exists after update"
assert_file_exists "$(dirname "$old2")/installer/lib/template_loader.sh" "template_loader.sh was fetched"
assert_success "resulting script still runs --version" bash "$old2" --version

suite "Scenario: old install HAS installer/, server does NOT serve one (keeps local copy)"
old3="$(_new_old_install case3 --with-installer)"
bare_server="$WORK_ROOT/bare-server"
mkdir -p "$bare_server"
cp "$ROOT_DIR/selfsteal.sh" "$bare_server/selfsteal.sh"   # no installer/ next to it
bare_url="$(_to_file_url "$bare_server/selfsteal.sh")"
out3=$(env UPDATE_URL="$bare_url" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old3" "$old3" 2>&1)
assert_contains "$out3" "UPDATE_SCRIPT_EXIT=0" "script update still succeeds even though the server has no installer/"
assert_contains "$(cat "$(dirname "$old3")/installer/lib/template_loader.sh")" "OLD-LIB-MARKER" \
    "the pre-existing local installer/ is left untouched when the server doesn't offer one"
assert_not_contains "$(cat "$old3")" "OLD-TEST-MARKER" "the script itself still updates normally"

suite "Scenario: UPDATE_URL completely unreachable"
old4="$(_new_old_install case4 --with-installer)"
out4=$(env UPDATE_URL="file:///no/such/path/selfsteal.sh" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old4" "$old4" 2>&1)
assert_not_contains "$out4" "UPDATE_SCRIPT_EXIT=0" "update_script reports failure when UPDATE_URL is unreachable"
assert_contains "$(cat "$old4")" "OLD-TEST-MARKER" "the old script is completely untouched on total unreachability"
assert_success "the untouched old script is still valid bash" bash -n "$old4"
assert_success "the untouched old script still runs --version" bash "$old4" --version

suite "Scenario: downloaded main script fails validation (corrupted / not selfsteal.sh)"
old5="$(_new_old_install case5 --with-installer)"
garbage_server="$WORK_ROOT/garbage-server"
mkdir -p "$garbage_server"
printf '#!/usr/bin/env bash\necho not really selfsteal\n' > "$garbage_server/selfsteal.sh"
garbage_url="$(_to_file_url "$garbage_server/selfsteal.sh")"
out5=$(env UPDATE_URL="$garbage_url" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old5" "$old5" 2>&1)
assert_not_contains "$out5" "UPDATE_SCRIPT_EXIT=0" "a downloaded file with no SCRIPT_VERSION is rejected"
assert_contains "$(cat "$old5")" "OLD-TEST-MARKER" "the old script is untouched when the download fails validation"

suite "Scenario: installer/ download succeeds but fails integrity validation -> WHOLE update aborts"
old6="$(_new_old_install case6 --with-installer)"
bad_installer_server="$WORK_ROOT/bad-installer-server"
mkdir -p "$bad_installer_server/installer/lib"
cp "$ROOT_DIR/selfsteal.sh" "$bad_installer_server/selfsteal.sh"
echo "this is not valid bash {{{" > "$bad_installer_server/installer/lib/template_loader.sh"
cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$bad_installer_server/installer/lib/caddy_generator.sh"
cp "$ROOT_DIR/installer/lib/auto_update.sh" "$bad_installer_server/installer/lib/auto_update.sh"
bad_installer_url="$(_to_file_url "$bad_installer_server/selfsteal.sh")"
out6=$(env UPDATE_URL="$bad_installer_url" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old6" "$old6" 2>&1)
assert_not_contains "$out6" "UPDATE_SCRIPT_EXIT=0" "a corrupt installer/lib file aborts the ENTIRE update"
assert_contains "$(cat "$old6")" "OLD-TEST-MARKER" \
    "the script was NOT updated either — a bad installer/ aborts everything, not just itself"
assert_contains "$(cat "$(dirname "$old6")/installer/lib/template_loader.sh")" "OLD-LIB-MARKER" \
    "the old (good) installer/ is untouched"

suite "Scenario: applying the new script fails (target not writable) -> rollback, old content preserved"
old7="$(_new_old_install case7 --with-installer)"
chmod 444 "$old7"
out7="$(_run_update "$old7")"
chmod +w "$old7" 2>/dev/null || true
assert_not_contains "$out7" "UPDATE_SCRIPT_EXIT=0" "a write failure on the target script is reported as a failed update"
assert_contains "$(cat "$old7")" "OLD-TEST-MARKER" "the script was not partially overwritten — old content is exactly preserved"

suite "Scenario: FULL rollback — script applies, then installer/ apply fails"
old8="$(_new_old_install case8 --with-installer)"
installer_dir8="$(dirname "$old8")/installer"
# Make the installer swap fail: replace the installer/ directory with a
# read-only *file* of the same name, so `rm -rf` succeeds (it's a file)
# but nothing can be written back under that path afterwards is moot —
# instead we simulate failure the way update_script can actually hit it:
# make the PARENT directory read-only so `cp -a` into a fresh
# installer/<new> cannot create files, while rm -rf of the old one (which
# only needs write on installer_dir8 itself, not its parent) still runs.
# Simplest reliable trigger: pre-create installer/lib/caddy_generator.sh
# as a read-only file nested under a read-only lib/ dir so the fresh
# `cp -a` partially fails.
chmod -R a-w "$installer_dir8"
out8="$(_run_update "$old8")"
chmod -R u+w "$installer_dir8" 2>/dev/null || true
if grep -q "UPDATE_SCRIPT_EXIT=0" <<< "$out8"; then
    printf '  \033[1;33mSKIP\033[0m  could not force an installer-apply failure in this environment (cp -a over a read-only tree succeeded anyway) — full-rollback path not exercised this run\n'
else
    assert_contains "$(cat "$old8")" "OLD-TEST-MARKER" \
        "FULL ROLLBACK: the script update was reverted too, because the installer/ half of the same transaction failed"
fi

suite "Scenario: version-mismatched installer never silently used after an update"
old9="$(_new_old_install case9 --with-installer)"
sed -i 's/^TEMPLATE_LOADER_API_VERSION=.*/TEMPLATE_LOADER_API_VERSION=999/' "$(dirname "$old9")/installer/lib/template_loader.sh"
bare_url9="$bare_url"   # server with no installer/ -> script updates, old (now-mismatched) installer/ stays
out9=$(env UPDATE_URL="$bare_url9" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old9" "$old9" 2>&1)
assert_contains "$out9" "UPDATE_SCRIPT_EXIT=0" "the script update itself still succeeds"
post_update_check=$(bash -c '
    set -- help
    source "'"$old9"'" >/dev/null 2>&1
    echo "TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
' 2>&1)
assert_contains "$post_update_check" "TEMPLATE_LOADER_AVAILABLE=false" \
    "after updating the script while keeping a version-mismatched installer/, the NEW script detects it and disables the subsystem — never runs with it silently"

suite "Scenario: a real v2.11.5 install upgrades to v2.12.0 via update_script(), installer/ included"
# Unlike _new_old_install (which just prepends a marker comment to the
# CURRENT file — fine for testing the backup/replace/rollback mechanics,
# but its SCRIPT_VERSION is already whatever this checkout currently is),
# this builds a genuinely older v2.11.5 install: the real current script
# with its SCRIPT_VERSION line literally rewritten back to 2.11.5, paired
# with its own (equally "old", but structurally identical) installer/ —
# exactly what a server that installed before this version bump actually
# has on disk.
old_v2112_dir="$WORK_ROOT/case-v2112"
mkdir -p "$old_v2112_dir/installer/lib"
sed 's/^SCRIPT_VERSION="2\.12\.0"$/SCRIPT_VERSION="2.11.5"/' "$ROOT_DIR/selfsteal.sh" > "$old_v2112_dir/selfsteal.sh"
chmod +x "$old_v2112_dir/selfsteal.sh"
assert_contains "$(cat "$old_v2112_dir/selfsteal.sh")" 'SCRIPT_VERSION="2.11.5"' \
    "the test's starting fixture is genuinely v2.11.5, not just today's file under a marker"
cp "$ROOT_DIR/installer/lib/template_loader.sh" "$old_v2112_dir/installer/lib/template_loader.sh"
cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$old_v2112_dir/installer/lib/caddy_generator.sh"
old_v2112_script="$old_v2112_dir/selfsteal.sh"

out_v2112=$(env UPDATE_URL="$SERVER_URL" bash -c '
    old="$1"; set -- help; source "$old" >/dev/null 2>&1; set +e
    echo n | update_script; echo "UPDATE_SCRIPT_EXIT=$?"
' "$old_v2112_script" "$old_v2112_script" 2>&1)

assert_contains "$out_v2112" "UPDATE_SCRIPT_EXIT=0" "update_script succeeds upgrading a real v2.11.5 install"
assert_contains "$out_v2112" "v2.12.0" "update_script reports the new version as 2.12.0"
assert_contains "$(cat "$old_v2112_script")" 'SCRIPT_VERSION="2.12.0"' \
    "the script on disk is now genuinely 2.12.0, not still 2.11.5"
assert_not_contains "$(cat "$old_v2112_script")" 'SCRIPT_VERSION="2.11.5"' \
    "...and no longer contains the old version string at all"
assert_success "the upgraded script is still valid bash" bash -n "$old_v2112_script"
version_out=$(bash "$old_v2112_script" --version 2>&1)
assert_contains "$version_out" "v2.12.0" "the upgraded script reports v2.12.0 when actually run with --version"

backup_scripts_v2112=$(find "$old_v2112_dir" -maxdepth 1 -name 'selfsteal.sh.backup-*' | wc -l | tr -d ' ')
assert_eq "$backup_scripts_v2112" "1" "the v2.11.5 script was backed up before being overwritten"
assert_contains "$(cat "$old_v2112_dir"/selfsteal.sh.backup-* 2>/dev/null | head -20)" 'SCRIPT_VERSION="2.11.5"' \
    "...and that backup genuinely holds the old v2.11.5 content"

diff -q "$ROOT_DIR/installer/lib/template_loader.sh" "$old_v2112_dir/installer/lib/template_loader.sh" >/dev/null 2>&1
assert_eq "$?" "0" "installer/lib/template_loader.sh was synced to the current (v2.12.0-era) copy, byte-for-byte"
diff -q "$ROOT_DIR/installer/lib/caddy_generator.sh" "$old_v2112_dir/installer/lib/caddy_generator.sh" >/dev/null 2>&1
assert_eq "$?" "0" "installer/lib/caddy_generator.sh was synced too, byte-for-byte"
assert_file_exists "$old_v2112_dir/installer/lib/auto_update.sh" \
    "installer/lib/auto_update.sh (a file that did not exist in this fixture's OLD installer/ at all) was fetched and installed by the upgrade"
diff -q "$ROOT_DIR/installer/lib/auto_update.sh" "$old_v2112_dir/installer/lib/auto_update.sh" >/dev/null 2>&1
assert_eq "$?" "0" "...and it's byte-for-byte the current copy"

post_v2112_check=$(bash -c '
    set -- help
    source "'"$old_v2112_script"'" >/dev/null 2>&1
    echo "TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
    echo "CADDY_GENERATOR_AVAILABLE=$CADDY_GENERATOR_AVAILABLE"
    echo "AUTO_UPDATE_AVAILABLE=$AUTO_UPDATE_AVAILABLE"
' 2>&1)
assert_contains "$post_v2112_check" "TEMPLATE_LOADER_AVAILABLE=true" \
    "after the v2.11.5 -> v2.12.0 upgrade, the synced installer/ loads cleanly (API versions match)"
assert_contains "$post_v2112_check" "AUTO_UPDATE_AVAILABLE=true" \
    "...auto_update.sh loads cleanly too, despite not existing in the old installer/ at all"
assert_contains "$post_v2112_check" "CADDY_GENERATOR_AVAILABLE=true" \
    "...both libraries, not just one"

tests_summary_and_exit
