#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES="$SCRIPT_DIR/fixtures"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

CACHE_ROOT="$(mktemp -d)"
export TEMPLATES_REPO="example-owner/example-templates-repo"   # fixture value, never dereferenced over the network in these tests
export TEMPLATES_REPO_REF="main"
export TEMPLATES_MANIFEST_PATH="manifest.json"
export TEMPLATES_CACHE_DIR="$CACHE_ROOT"
export TEMPLATES_CACHE_TTL_SECONDS=86400
export TEMPLATES_MAX_RETRIES=2
export TEMPLATES_RETRY_DELAY=0

# shellcheck source=../lib/template_loader.sh
source "$SCRIPT_DIR/../lib/template_loader.sh"

JQ_AVAILABLE=false
command -v jq >/dev/null 2>&1 && JQ_AVAILABLE=true

cleanup() { rm -rf "$CACHE_ROOT"; }
trap cleanup EXIT

suite "tpl_init — configuration guard"
assert_failure "tpl_init refuses to run with TEMPLATES_REPO unset" bash -c '
    source "'"$SCRIPT_DIR"'/../lib/template_loader.sh" 2>/dev/null
    TEMPLATES_REPO="" tpl_init
'
assert_success "tpl_init accepts a well-formed owner/repo" tpl_init

suite "_tpl_ensure_jq — hard-dependency auto-install decision logic"
# These run in a nested bash with a PATH stripped of both jq (installed via
# a side-loaded node-jq binary in this sandbox, not on the system PATH) and
# every package manager the real installer would try, so both failure
# branches are exercised for real rather than mocked.
BARE_PATH="/usr/bin:/bin"
assert_failure "jq missing + not root -> clear failure, no install attempted" \
    env -i PATH="$BARE_PATH" bash -c '
        source "'"$SCRIPT_DIR"'/../lib/template_loader.sh" 2>/dev/null
        _tpl_is_root() { return 1; }
        _tpl_ensure_jq
    '
assert_failure "jq missing + root but no known package manager -> clear failure" \
    env -i PATH="$BARE_PATH" bash -c '
        source "'"$SCRIPT_DIR"'/../lib/template_loader.sh" 2>/dev/null
        _tpl_is_root() { return 0; }
        _tpl_ensure_jq
    '
assert_success "jq already present -> returns immediately, no install attempted" _tpl_ensure_jq

suite "tpl_is_legacy_choice — legacy/manifest id namespaces stay disjoint"
assert_success "'7' is classified as a legacy numeric choice" tpl_is_legacy_choice "7"
assert_success "'11' is classified as a legacy numeric choice" tpl_is_legacy_choice "11"
assert_failure "'example-speedtest' is NOT a legacy choice" tpl_is_legacy_choice "example-speedtest"
assert_failure "a manifest entry with a purely-numeric id is rejected at validation time" \
    tpl_validate_manifest "$FIXTURES/manifest_numeric_id.json"

suite "tpl_validate_manifest — valid manifest"
assert_success "a well-formed manifest validates" tpl_validate_manifest "$FIXTURES/manifest_valid.json"

suite "tpl_validate_manifest — malformed JSON is rejected"
assert_failure "invalid JSON (unbalanced brackets) is rejected" tpl_validate_manifest "$FIXTURES/manifest_invalid_json.txt"

suite "tpl_validate_manifest — missing required field is rejected"
assert_failure "a manifest entry missing 'description' is rejected" tpl_validate_manifest "$FIXTURES/manifest_missing_field.json"

suite "tpl_validate_manifest — path traversal is rejected"
assert_failure "a manifest entry with '../' in path is rejected" tpl_validate_manifest "$FIXTURES/manifest_path_traversal.json"

suite "_tpl_safe_relative_path / _tpl_safe_id — direct unit checks"
assert_success "'templates/foo' is a safe relative path" _tpl_safe_relative_path "templates/foo"
assert_failure "'../etc/passwd' is rejected" _tpl_safe_relative_path "../etc/passwd"
assert_failure "'/etc/passwd' (absolute) is rejected" _tpl_safe_relative_path "/etc/passwd"
assert_failure "'templates/../../etc' (embedded ..) is rejected" _tpl_safe_relative_path "templates/../../etc"
assert_failure "empty path is rejected" _tpl_safe_relative_path ""
assert_success "'my-template_v2' is a safe id" _tpl_safe_id "my-template_v2"
assert_failure "'../evil' is not a safe id" _tpl_safe_id "../evil"
assert_failure "'foo/bar' is not a safe id (no slashes allowed in an id)" _tpl_safe_id "foo/bar"

if [ "$JQ_AVAILABLE" = true ]; then
    suite "tpl_list / tpl_meta / tpl_resolve (requires jq)"
    listed="$(tpl_list "$FIXTURES/manifest_valid.json")"
    assert_contains "$listed" "fixture-one" "tpl_list includes an enabled template"
    assert_not_contains "$listed" "fixture-disabled" "tpl_list excludes a disabled template"

    assert_eq "$(tpl_meta "$FIXTURES/manifest_valid.json" fixture-two version)" "2.0.0" \
        "tpl_meta reads the version field of the right entry"
    assert_eq "$(tpl_meta "$FIXTURES/manifest_valid.json" fixture-two path)" "templates/fixture-two" \
        "tpl_meta reads the path field"

    assert_success "tpl_resolve accepts an enabled, existing id" tpl_resolve "$FIXTURES/manifest_valid.json" fixture-one
    assert_failure "tpl_resolve rejects a disabled id" tpl_resolve "$FIXTURES/manifest_valid.json" fixture-disabled
    assert_failure "tpl_resolve rejects an unknown id" tpl_resolve "$FIXTURES/manifest_valid.json" does-not-exist
    assert_failure "tpl_resolve rejects an id with path-traversal syntax outright (before even reading the manifest)" \
        tpl_resolve "$FIXTURES/manifest_valid.json" "../etc"
else
    printf '  \033[1;33mSKIP\033[0m  jq not installed — tpl_list/tpl_meta/tpl_resolve exercised only in reduced mode elsewhere\n'
fi

suite "tpl_fetch_manifest — GitHub reachable, returns + caches a valid manifest"
_tpl_http_get() { cp "$FIXTURES/manifest_valid.json" "$2"; }   # stub: "network" = local fixture
manifest_path="$(tpl_fetch_manifest)"
assert_eq "$manifest_path" "$TEMPLATES_CACHE_DIR/manifest.json" "fetch_manifest returns the cache path"
assert_file_exists "$manifest_path" "manifest is cached on disk"
assert_file_exists "$TEMPLATES_CACHE_DIR/manifest.json.fetched_at" "fetch timestamp is recorded"

suite "tpl_fetch_manifest — GitHub returns garbage, cache is NOT poisoned"
rm -f "$TEMPLATES_CACHE_DIR/manifest.json" "$TEMPLATES_CACHE_DIR/manifest.json.fetched_at"
_tpl_http_get() { cp "$FIXTURES/manifest_invalid_json.txt" "$2"; }
assert_failure "a malformed remote manifest with no prior cache fails closed" tpl_fetch_manifest
assert_failure "no bad manifest is left behind in the cache" test -f "$TEMPLATES_CACHE_DIR/manifest.json"

suite "tpl_fetch_manifest — GitHub unreachable, falls back to a valid local cache"
_tpl_http_get() { cp "$FIXTURES/manifest_valid.json" "$2"; }
tpl_fetch_manifest >/dev/null                      # warm the cache first
_tpl_http_get() { return 1; }                       # now simulate "GitHub unreachable"
fallback_path="$(tpl_fetch_manifest)"
assert_eq "$fallback_path" "$TEMPLATES_CACHE_DIR/manifest.json" \
    "when GitHub is unreachable, a valid cached manifest is offered instead of failing"

suite "tpl_fetch_manifest — GitHub unreachable AND no cache -> clear failure"
rm -f "$TEMPLATES_CACHE_DIR/manifest.json" "$TEMPLATES_CACHE_DIR/manifest.json.fetched_at"
_tpl_http_get() { return 1; }
assert_failure "with no network and no cache, fetch_manifest fails (no silent success)" tpl_fetch_manifest

suite "tpl_fetch_manifest — --force bypasses a fresh cache"
_tpl_http_get() { cp "$FIXTURES/manifest_valid.json" "$2"; }
tpl_fetch_manifest >/dev/null
calls=0
_tpl_http_get() { calls=$((calls + 1)); cp "$FIXTURES/manifest_valid.json" "$2"; }
tpl_fetch_manifest >/dev/null                      # fresh cache — should NOT call _tpl_http_get again
assert_eq "$calls" "0" "a fresh cache is reused without a new network call"
tpl_fetch_manifest --force >/dev/null
assert_eq "$calls" "1" "--force re-fetches even though the cache was fresh"

suite "_tpl_atomic_install — fresh install, update, and failure safety"
install_src="$(mktemp -d)"
install_dest="$(mktemp -d)/html"
echo "v1" > "$install_src/index.html"

assert_success "fresh install into a non-existent dest succeeds" _tpl_atomic_install "$install_src" "$install_dest"
assert_eq "$(cat "$install_dest/index.html")" "v1" "fresh install has the right content"

echo "v2" > "$install_src/index.html"
assert_success "re-install over an existing dest succeeds (update path)" _tpl_atomic_install "$install_src" "$install_dest"
assert_eq "$(cat "$install_dest/index.html")" "v2" "update path replaced the content"

assert_failure "installing from a non-existent source fails safely" _tpl_atomic_install "/no/such/dir" "$install_dest"
assert_eq "$(cat "$install_dest/index.html")" "v2" "a failed install leaves the previous content untouched"

rm -rf "$install_src" "$(dirname "$install_dest")"

suite "tpl_download — end to end against the local fixture repo (git/API fetchers stubbed out)"
# _tpl_download_via_git/_tpl_download_via_api are the only functions that
# actually touch git/GitHub; stubbing the first one to "clone" from the
# local fixture repo instead exercises every bit of orchestration around it
# (manifest resolution, caching, traversal re-check, atomic install) with
# zero network access.
_tpl_download_via_git() {
    local rel_path="$1" work_dir="$2"
    local source="$FIXTURES/local_repo/$rel_path"
    [ -d "$source" ] || return 1
    cp -R "$source"/. "$work_dir"/
}

if [ "$JQ_AVAILABLE" = true ]; then
    dest="$(mktemp -d)/html"
    assert_success "tpl_download installs fixture-one into dest" \
        tpl_download "$FIXTURES/manifest_valid.json" fixture-one "$dest"
    assert_file_exists "$dest/index.html" "fixture-one's index.html landed in dest"
    assert_dir_exists "$(tpl_cache_path fixture-one 1.0.0)" "fixture-one is now cached under its id+version"

    assert_failure "tpl_download refuses a disabled template id" \
        tpl_download "$FIXTURES/manifest_valid.json" fixture-disabled "$dest"

    # Second call must reuse the cache rather than calling the fetcher again.
    git_calls=0
    _tpl_download_via_git() { git_calls=$((git_calls + 1)); return 1; }
    tpl_download "$FIXTURES/manifest_valid.json" fixture-one "$dest" >/dev/null
    assert_eq "$git_calls" "0" "a cached template is reused without re-downloading"

    rm -rf "$(dirname "$dest")"
else
    printf '  \033[1;33mSKIP\033[0m  jq not installed — tpl_download requires jq for manifest lookups in this stage\n'
fi

tests_summary_and_exit
