#!/usr/bin/env bash
# ============================================================================
# test_integration_local_repo.sh — runs the REAL network-facing code paths
# (_tpl_http_get, _tpl_download_via_git, _tpl_download_via_api) against a
# real local git repository and real file:// URLs. Nothing here is stubbed:
# this is the concrete evidence that the loader is "доведён до рабочего
# состояния", not just unit-tested against mocks.
#
# Target repo: installer/tests/fixtures/local_repo — a small, dedicated
# git fixture (committed as a real repo on a `main` branch specifically so
# this test can clone it) kept separate from the real, published
# installer/templates/ (which only has to carry the one real template
# that's actually shipped — see installer/templates/README.md). Having
# two enabled templates + one disabled one here keeps full coverage of
# the git path, the API-fallback path, and the enabled/disabled gate
# without needing the real template set to grow just to satisfy tests.
# ============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIXTURES="$SCRIPT_DIR/fixtures"
FIXTURE_SRC_DIR="$SCRIPT_DIR/fixtures/local_repo"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    echo "SKIP: this integration suite needs both git and curl on PATH."
    exit 0
fi

# installer/tests/fixtures/local_repo ships as plain files (no committed
# .git) so a plain checkout of this repo never contains a nested git repo.
# The real git-clone/sparse-checkout path needs an actual repo to clone
# from, so build one here, in a throwaway copy, fresh for every test run.
LOCAL_REPO_DIR="$(mktemp -d)/local_repo"
cp -r "$FIXTURE_SRC_DIR" "$LOCAL_REPO_DIR"
(cd "$LOCAL_REPO_DIR" && git init -q -b main && git add -A \
    && git -c user.name=test -c user.email=test@test.local commit -q -m "fixture init")

# file:// needs an absolute, forward-slashed, drive-letter-prefixed path on
# Windows (git-bash gives us /c/Users/..., curl's file:// handler wants
# file:///C:/Users/...). On a real Linux host LOCAL_REPO_DIR is already
# /abs/path and this produces the equally-valid file:///abs/path.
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
REPO_FILE_URL="$(_to_file_url "$LOCAL_REPO_DIR")"

CACHE_ROOT="$(mktemp -d)"
export TEMPLATES_REPO="unused/unused"          # overridden below; kept non-empty only to pass tpl_init's sanity check
export TEMPLATES_REPO_REF="main"
export TEMPLATES_MANIFEST_PATH="manifest.json"
export TEMPLATES_CACHE_DIR="$CACHE_ROOT"
export TEMPLATES_CACHE_TTL_SECONDS=86400
export TEMPLATES_MAX_RETRIES=1
export TEMPLATES_RETRY_DELAY=0
export TEMPLATES_GIT_URL="$LOCAL_REPO_DIR"
export TEMPLATES_RAW_BASE_URL="$REPO_FILE_URL"

# shellcheck source=../lib/template_loader.sh
source "$SCRIPT_DIR/../lib/template_loader.sh"

cleanup() { rm -rf "$CACHE_ROOT" "$(dirname "$LOCAL_REPO_DIR")"; }
trap cleanup EXIT

if ! _tpl_have_jq; then
    echo "SKIP: this integration suite requires jq."
    exit 0
fi

suite "tpl_init against the real local_repo override URLs"
assert_success "tpl_init succeeds with TEMPLATES_GIT_URL/_RAW_BASE_URL pointed at local_repo" tpl_init

suite "tpl_fetch_manifest — real curl file:// GET, real validation, no stub"
manifest_path="$(tpl_fetch_manifest)"
assert_file_exists "$manifest_path" "manifest fetched from file:// and cached"
listed="$(tpl_list "$manifest_path")"
assert_contains "$listed" "fixture-one" "real manifest.json lists fixture-one"
assert_contains "$listed" "fixture-two" "real manifest.json lists fixture-two"
assert_not_contains "$listed" "fixture-disabled" "real manifest.json hides the disabled fixture-disabled entry"

suite "tpl_download via the REAL git sparse-checkout path"
dest_git="$(mktemp -d)/html"
assert_success "tpl_download installs fixture-one via a real 'git clone --sparse'" \
    tpl_download "$manifest_path" fixture-one "$dest_git"
assert_file_exists "$dest_git/index.html" "index.html present after real git download"
assert_contains "$(cat "$dest_git/index.html")" "Fixture One" \
    "installed index.html is the real file content, not a placeholder"

suite "tpl_download via the REAL GitHub-Trees-API-shaped path (git path forced to fail)"
# Point TEMPLATES_GIT_URL at a location with no git repo so
# _tpl_download_via_git genuinely fails, then let tpl_download fall
# through to _tpl_download_via_api against a real (fixture) tree response
# and real file:// raw-file fetches — no function is stubbed here either.
TEMPLATES_GIT_URL="$(mktemp -d)"
export TEMPLATES_GIT_URL
TEMPLATES_API_TREE_URL="$(_to_file_url "$FIXTURES")/github_tree_response.json"
export TEMPLATES_API_TREE_URL

dest_api="$(mktemp -d)/html"
assert_success "tpl_download installs fixture-two via the real API-tree + raw-fetch path" \
    tpl_download "$manifest_path" fixture-two "$dest_api"
assert_file_exists "$dest_api/index.html" "index.html present after real API-path download"
assert_file_exists "$dest_api/assets/style.css" "assets/style.css present after real API-path download"
assert_contains "$(cat "$dest_api/index.html")" "Fixture Two" \
    "installed index.html is the real file content (API path)"
# The disabled template isn't even listed in the tree fixture here (it has
# no real files to fetch), but tpl_resolve must still gate on the
# manifest regardless of what the tree contains.
assert_failure "tpl_download still refuses the disabled fixture-disabled id" \
    tpl_download "$manifest_path" fixture-disabled "$(mktemp -d)/html"

rm -rf "$(dirname "$dest_git")" "$(dirname "$dest_api")"

suite "adding a template to the manifest requires zero loader code changes"
# Prove requirement #5 concretely: copy the real manifest, append a BRAND
# NEW id the loader has never seen, and confirm tpl_list/tpl_resolve pick
# it up purely from data — nothing in template_loader.sh knows this id's
# name.
new_manifest="$(mktemp)"
jq '.templates += [{"id":"freshly-added","name":"Freshly Added","description":"Proves no code change is needed.","path":"templates/fixture-two","version":"1.0.0","enabled":true}]' \
    "$manifest_path" > "$new_manifest"
assert_success "the manifest + one new entry still validates with no loader changes" tpl_validate_manifest "$new_manifest"
assert_success "the brand-new id resolves immediately" tpl_resolve "$new_manifest" freshly-added
listed_new="$(tpl_list "$new_manifest")"
assert_contains "$listed_new" "freshly-added" "the brand-new id shows up in tpl_list"
rm -f "$new_manifest"

tests_summary_and_exit
