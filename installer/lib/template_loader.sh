#!/usr/bin/env bash
# ============================================================================
# template_loader.sh — manifest-driven SNI decoy template loader.
#
# Replaces the hardcoded TEMPLATE_FOLDERS / TEMPLATE_NAMES registry (ids
# 1..11, selfsteal.sh v2.11.2 lines ~115-141) and the three-tier
# download_via_git / download_via_api / download_via_curl_fallback chain
# with a single, repo-agnostic pipeline driven by a JSON manifest:
#
#   tpl_fetch_manifest  -> validate -> cache
#   tpl_list / tpl_meta -> read the cached manifest
#   tpl_download <id>   -> fetch just that one template's subtree, verify,
#                           atomically install into the destination
#
# STATUS: this file is a real, working, testable implementation, now wired
# to the project's own repo (enj0y227/selfsteal — it hosts both the
# installer and its template manifest side by side, see
# installer/templates/). Nothing in here invents a URL, branch, or path.
#
# Two independent levels of testing exist, both in installer/tests/:
#   - test_template_loader.sh stubs _tpl_http_get to replay local fixtures —
#     fast, isolated, exercises validation/caching/traversal logic.
#   - test_integration_local_repo.sh runs the REAL git/curl code paths
#     (_tpl_download_via_git, _tpl_download_via_api) against a real local
#     git repository and real file:// URLs — installer/tests/fixtures/local_repo
#     — with nothing stubbed. This is what "доведён до рабочего состояния"
#     means concretely: the git-clone/sparse-checkout and the GitHub-Trees-
#     API-shaped raw-file-walk both genuinely run, just against a stand-in
#     host instead of github.com.
#
# Adding a new template to the real repo needs no code change here — only
# a new entry in installer/templates/manifest.json (see
# installer/templates/README.md).
# ============================================================================

# API contract version — bumped ONLY when a function this file exposes to
# selfsteal.sh changes name/signature/semantics in a way that would break
# the caller (NOT on every release). selfsteal.sh checks this against
# SELFSTEAL_REQUIRES_TEMPLATE_LOADER_API right after sourcing and disables
# the whole manifest subsystem (falling back to the legacy registry) on a
# mismatch, rather than running with a library it can't safely assume the
# shape of. See installer/docs/COMPATIBILITY.md §"Version compatibility".
# shellcheck disable=SC2034  # read by selfsteal.sh after `source`-ing this file (cross-file use that -x can't see from here); see installer/docs/COMPATIBILITY.md
TEMPLATE_LOADER_API_VERSION=1

if ! declare -F log_info >/dev/null 2>&1; then
    log_info()    { printf 'INFO:  %s\n' "$*"; }
    log_success() { printf 'OK:    %s\n' "$*"; }
    log_warning() { printf 'WARN:  %s\n' "$*"; }
    log_error()   { printf 'ERROR: %s\n' "$*" >&2; }
fi

# ============================================================================
# Configuration — every value here is overridable by exporting the variable
# before sourcing this file (the test suite does exactly that).
# ============================================================================

# Defaults to this project's own repo — it hosts both the installer and
# its template manifest side by side (installer/templates/manifest.json).
# Override to point at a different templates source entirely.
TEMPLATES_REPO="${TEMPLATES_REPO:-enj0y227/selfsteal}"

# Branch or tag to pull the manifest/templates from.
# TEMPLATES_REF is accepted as an alias (the --templates-ref CLI flag maps
# to this variable, and "TEMPLATES_REF" is the name that naturally follows
# from that flag — see installer/docs/COMPATIBILITY.md). An explicit
# TEMPLATES_REPO_REF always wins if both are set.
TEMPLATES_REPO_REF="${TEMPLATES_REPO_REF:-${TEMPLATES_REF:-main}}"

# Path to the manifest file inside the repo.
TEMPLATES_MANIFEST_PATH="${TEMPLATES_MANIFEST_PATH:-installer/templates/manifest.json}"

# Local cache. Survives between runs; `--refresh-templates` / tpl_fetch_manifest
# force=true bypasses it.
#
# TTL defaults to 0: every run re-checks GitHub for the latest manifest
# (a manifest fetch costs one small HTTP request, so there's no real cost
# to always revalidating). The cached copy is NOT deleted on a successful
# refetch, though — it stays on disk purely as a fallback for
# tpl_fetch_manifest to serve when GitHub is unreachable, so an outage
# doesn't brick installs. Previously this defaulted to 86400 (24h), which
# meant a manifest version bump (e.g. a template content fix) silently had
# no effect on already-provisioned servers until the stale cache expired.
TEMPLATES_CACHE_DIR="${TEMPLATES_CACHE_DIR:-/opt/selfsteal/cache/templates}"
TEMPLATES_CACHE_TTL_SECONDS="${TEMPLATES_CACHE_TTL_SECONDS:-0}"

# Network behaviour (requirement: timeouts + bounded retries on every fetch).
TEMPLATES_CONNECT_TIMEOUT="${TEMPLATES_CONNECT_TIMEOUT:-10}"
TEMPLATES_MAX_TIME="${TEMPLATES_MAX_TIME:-30}"
TEMPLATES_MAX_RETRIES="${TEMPLATES_MAX_RETRIES:-3}"
TEMPLATES_RETRY_DELAY="${TEMPLATES_RETRY_DELAY:-2}"

# Advanced override knobs. Set one of these instead of relying on the
# github.com default if your templates live behind a mirror, a GitHub
# Enterprise host, or (for local testing/CI) a plain filesystem path. Every
# function in this file reaches GitHub ONLY through _tpl_raw_base/
# _tpl_api_tree/_tpl_git_clone below — pointing these three at something
# else is a complete, code-free relocation of the whole subsystem.
TEMPLATES_GIT_URL="${TEMPLATES_GIT_URL:-}"
TEMPLATES_RAW_BASE_URL="${TEMPLATES_RAW_BASE_URL:-}"
TEMPLATES_API_TREE_URL="${TEMPLATES_API_TREE_URL:-}"

# Derived URLs. Centralised here so the rest of the file never builds a
# GitHub URL inline — one place to audit, one place to point at a mirror.
_tpl_raw_base()  { printf '%s' "${TEMPLATES_RAW_BASE_URL:-https://raw.githubusercontent.com/$TEMPLATES_REPO/$TEMPLATES_REPO_REF}"; }
_tpl_api_tree()  { printf '%s' "${TEMPLATES_API_TREE_URL:-https://api.github.com/repos/$TEMPLATES_REPO/git/trees/$TEMPLATES_REPO_REF?recursive=1}"; }
_tpl_git_clone() { printf '%s' "${TEMPLATES_GIT_URL:-https://github.com/$TEMPLATES_REPO.git}"; }

# _tpl_is_root — separated out so tests can force the "not root" branch of
# _tpl_ensure_jq regardless of the privilege the test runner actually has.
_tpl_is_root() { [ "$(id -u)" = "0" ]; }

# ============================================================================
# _tpl_ensure_jq — jq is a hard dependency of the template subsystem (not of
# the rest of selfsteal.sh): manifest JSON is arbitrary, repo-owner-supplied
# data, and a dependency-free parser for arbitrary JSON is not something to
# hand-roll. If jq is missing, attempt an automatic install (mirrors the
# existing `install_docker` auto-install pattern in selfsteal.sh) before
# giving up.
# ============================================================================
_tpl_ensure_jq() {
    _tpl_have_jq && return 0

    log_warning "jq is required for template selection and is not installed — attempting automatic installation"

    if ! _tpl_is_root; then
        log_error "jq is missing and this process is not root — cannot auto-install."
        log_error "Install it manually: apt-get install -y jq | dnf install -y jq | apk add jq | pacman -S jq"
        return 1
    fi

    local install_cmd=""
    if command -v apt-get >/dev/null 2>&1; then
        install_cmd="apt-get update -qq && apt-get install -y -qq jq"
    elif command -v dnf >/dev/null 2>&1; then
        install_cmd="dnf install -y -q jq"
    elif command -v yum >/dev/null 2>&1; then
        install_cmd="yum install -y -q jq"
    elif command -v apk >/dev/null 2>&1; then
        install_cmd="apk add --no-cache jq"
    elif command -v pacman >/dev/null 2>&1; then
        install_cmd="pacman -Sy --noconfirm jq"
    else
        log_error "No supported package manager found (apt-get/dnf/yum/apk/pacman)."
        log_error "Install jq manually and re-run."
        return 1
    fi

    log_info "Installing jq: $install_cmd"
    if bash -c "$install_cmd" >/dev/null 2>&1 && _tpl_have_jq; then
        log_success "jq installed successfully"
        return 0
    fi

    log_error "Automatic jq installation failed — install it manually and retry."
    return 1
}

# ============================================================================
# tpl_init — validate configuration, ensure jq, prepare the cache directory.
# Call once before any other tpl_* function.
# ============================================================================
tpl_init() {
    if [ -z "$TEMPLATES_REPO" ] && [ -z "$TEMPLATES_GIT_URL" ]; then
        log_error "Templates source is not configured."
        log_error "Set TEMPLATES_REPO=\"<owner>/<repo>\" (and optionally"
        log_error "TEMPLATES_REPO_REF / TEMPLATES_MANIFEST_PATH), or set the"
        log_error "advanced TEMPLATES_GIT_URL / _RAW_BASE_URL / _API_TREE_URL"
        log_error "overrides directly — see the top of this file."
        return 1
    fi

    if [ -n "$TEMPLATES_REPO" ] && { [[ "$TEMPLATES_REPO" != */* ]] || [[ "$TEMPLATES_REPO" == *..* ]]; }; then
        log_error "TEMPLATES_REPO must look like 'owner/repo': got '$TEMPLATES_REPO'"
        return 1
    fi

    mkdir -p "$TEMPLATES_CACHE_DIR" || { log_error "Cannot create cache dir: $TEMPLATES_CACHE_DIR"; return 1; }

    _tpl_ensure_jq || return 1
    return 0
}

# ============================================================================
# HTTP layer — the ONLY function that talks to the network. Every retry/
# timeout/HTTP-code rule lives here, in one place, and it's the one function
# the test suite overrides to replay fixtures instead of hitting GitHub.
#
# _tpl_http_get <url> <output_file>
#   Returns 0 and writes the body to <output_file> only on HTTP 200.
#   Returns 1 on any other outcome (non-200, timeout, DNS failure, curl
#   missing, retries exhausted) — the caller decides what "unavailable"
#   means for its context (manifest vs. a single template file).
#
#   `file://` is the one deliberate exception to "only HTTP 200 counts":
#   curl has no HTTP status to report for a local file (it always prints
#   "000" via %{http_code}), so curl's own exit status is the success
#   signal there instead. This is never reachable from the default
#   github.com-derived URLs — only when an operator explicitly points
#   TEMPLATES_RAW_BASE_URL/_GIT_URL/_API_TREE_URL at a file:// path, which
#   is exactly what the local-repository integration test
#   (installer/tests/test_integration_local_repo.sh) does to exercise this
#   real function end-to-end without a network dependency.
# ============================================================================
_tpl_http_get() {
    local url="$1"
    local output_file="$2"

    if ! command -v curl >/dev/null 2>&1; then
        log_error "curl is required to download templates"
        return 1
    fi

    local attempt=1
    local http_code
    local tmp_out
    tmp_out="$(mktemp)" || return 1

    while [ "$attempt" -le "$TEMPLATES_MAX_RETRIES" ]; do
        if [[ "$url" == file://* ]]; then
            if curl -fsS \
                --connect-timeout "$TEMPLATES_CONNECT_TIMEOUT" \
                --max-time "$TEMPLATES_MAX_TIME" \
                -o "$tmp_out" \
                "$url" 2>/dev/null; then
                mv -f "$tmp_out" "$output_file"
                return 0
            fi
            log_warning "GET $url -> local file fetch failed (attempt $attempt/$TEMPLATES_MAX_RETRIES)"
        else
            http_code=$(curl -fsS \
                --connect-timeout "$TEMPLATES_CONNECT_TIMEOUT" \
                --max-time "$TEMPLATES_MAX_TIME" \
                -w '%{http_code}' \
                -o "$tmp_out" \
                "$url" 2>/dev/null) || http_code="000"

            if [ "$http_code" = "200" ]; then
                mv -f "$tmp_out" "$output_file"
                return 0
            fi

            log_warning "GET $url -> HTTP ${http_code:-000} (attempt $attempt/$TEMPLATES_MAX_RETRIES)"
        fi

        attempt=$((attempt + 1))
        [ "$attempt" -le "$TEMPLATES_MAX_RETRIES" ] && sleep "$TEMPLATES_RETRY_DELAY"
    done

    rm -f "$tmp_out"
    return 1
}

# ============================================================================
# JSON handling. Prefers jq (robust, handles any valid JSON shape). Falls
# back to a deliberately narrow pure-bash/grep parser that only understands
# the flat manifest shape documented in installer/templates/manifest.schema.json
# (a top-level `templates` array of flat objects — no nested objects/arrays
# inside a template entry). The fallback is clearly logged as reduced
# robustness so it's never mistaken for full JSON support.
# ============================================================================
_tpl_have_jq() { command -v jq >/dev/null 2>&1; }

# _tpl_json_is_valid <file> — syntactic validity only.
_tpl_json_is_valid() {
    local file="$1"
    [ -s "$file" ] || return 1

    if _tpl_have_jq; then
        jq empty "$file" >/dev/null 2>&1
        return $?
    fi

    log_warning "jq not found — using reduced JSON validation (brace/quote balance only)"
    # Minimal sanity check: balanced braces/brackets and it parses as at
    # least starting/ending with an object or array. Not a real JSON
    # validator — genuinely malformed-but-balanced input can slip through,
    # which is exactly why the required-fields check downstream is mandatory
    # regardless of which path validated the syntax.
    local content
    content="$(cat "$file")"
    [[ "$content" =~ ^[[:space:]]*\{.*\}[[:space:]]*$ ]] || return 1
    local open_braces close_braces
    open_braces=$(tr -cd '{' <<<"$content" | wc -c)
    close_braces=$(tr -cd '}' <<<"$content" | wc -c)
    [ "$open_braces" -eq "$close_braces" ] || return 1
    return 0
}

# _tpl_json_get <file> <jq-path> — returns raw-text value, or empty string.
# Only used on the jq path; the no-jq fallback parser (below) is used for
# everything else when jq is absent.
_tpl_json_get() {
    local file="$1" path="$2"
    _tpl_jqr "$path // \"\"" "$file" 2>/dev/null
}

# _tpl_jqr <jq args...> — exactly `jq -r "$@"`, with any stray trailing \r
# stripped from every output line. jq itself never emits \r on Linux; this
# exists because a Windows-native jq build (used as a jq stand-in while
# developing/testing this file on Windows) does, and every value read here
# ends up as a filesystem path or a manifest id — a trailing \r there is
# the kind of bug that fails confusingly three call-frames away. A no-op on
# any real target host.
_tpl_jqr() {
    jq -r "$@" | tr -d '\r'
}

# ============================================================================
# Manifest validation.
#
# Required fields per entry (per task spec): id, name, description, path,
# version, enabled. `preview` is optional. Rejects:
#   - invalid JSON
#   - missing `templates` array
#   - any entry missing a required field
#   - any `id` or `path` containing path-traversal or absolute-path tokens
# ============================================================================

# _tpl_safe_relative_path <value> — 0 if safe, 1 otherwise. A path is unsafe
# if it is empty, absolute, contains a literal ".." segment, or contains a
# backslash (Windows-style traversal / mixed separators some archivers
# mis-handle).
_tpl_safe_relative_path() {
    local value="$1"
    [ -n "$value" ] || return 1
    [[ "$value" == /* ]] && return 1
    [[ "$value" == *$'\\'* ]] && return 1
    local IFS='/'
    # Intentionally unquoted: IFS='/' above makes this split $value into
    # path segments on purpose — quoting it (the usual fix) would disable
    # splitting entirely and break the ".." segment check below.
    # shellcheck disable=SC2206
    local -a parts=($value)
    local part
    for part in "${parts[@]}"; do
        [ "$part" = ".." ] && return 1
    done
    return 0
}

# _tpl_safe_id <value> — ids become directory/cache-key components, so they
# are restricted to a conservative slug charset (defence in depth on top of
# the path check — an id is never interpolated into a path unescaped).
_tpl_safe_id() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]
}

# _tpl_id_is_legacy_numeric <value> — true for ids that are nothing but
# digits ("1".."11", "42", ...). Manifest ids must never look like this —
# see tpl_is_legacy_choice below for why.
_tpl_id_is_legacy_numeric() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

# ============================================================================
# tpl_is_legacy_choice <value> — compatibility boundary with the OLD
# hardcoded TEMPLATE_FOLDERS/TEMPLATE_NAMES interface (selfsteal.sh
# v2.11.2, still in place — see installer/docs/COMPATIBILITY.md).
#
# The old `--template <N>` flag and interactive menu only ever produced
# pure-digit choices "1".."11". A future dispatcher that supports BOTH the
# old registry and a manifest-driven repo at the same time needs a quick,
# unambiguous way to tell "this looks like an old numeric choice" from
# "this is a manifest id" — hence manifest ids are rejected outright if
# they are purely numeric (enforced in tpl_validate_manifest below), which
# makes the two namespaces disjoint by construction: nothing a manifest can
# legally publish will ever collide with a legacy numeric selection.
# ============================================================================
tpl_is_legacy_choice() {
    _tpl_id_is_legacy_numeric "$1"
}

# tpl_validate_manifest <file> — prints nothing, returns 0/1.
tpl_validate_manifest() {
    local file="$1"

    if [ ! -f "$file" ]; then
        log_error "Manifest not found: $file"
        return 1
    fi

    if ! _tpl_json_is_valid "$file"; then
        log_error "Manifest is not valid JSON: $file"
        return 1
    fi

    if _tpl_have_jq; then
        if ! jq -e '.templates and (.templates | type == "array")' "$file" >/dev/null 2>&1; then
            log_error "Manifest has no top-level 'templates' array"
            return 1
        fi

        local count required_ok=true
        count=$(jq '.templates | length' "$file")
        local i field value
        for ((i = 0; i < count; i++)); do
            for field in id name description path version; do
                value=$(_tpl_jqr ".templates[$i].$field // \"\"" "$file")
                if [ -z "$value" ]; then
                    log_error "Manifest entry #$i is missing required field '$field'"
                    required_ok=false
                fi
            done
            if ! jq -e ".templates[$i] | has(\"enabled\")" "$file" >/dev/null 2>&1; then
                log_error "Manifest entry #$i is missing required field 'enabled'"
                required_ok=false
            fi

            local id path
            id=$(_tpl_jqr ".templates[$i].id // \"\"" "$file")
            path=$(_tpl_jqr ".templates[$i].path // \"\"" "$file")
            if [ -n "$id" ] && ! _tpl_safe_id "$id"; then
                log_error "Manifest entry #$i has an unsafe id: '$id'"
                required_ok=false
            fi
            if [ -n "$id" ] && _tpl_id_is_legacy_numeric "$id"; then
                log_error "Manifest entry #$i has a purely numeric id ('$id') — reserved for the legacy --template <N> selector, not allowed in a manifest"
                required_ok=false
            fi
            if [ -n "$path" ] && ! _tpl_safe_relative_path "$path"; then
                log_error "Manifest entry #$i has an unsafe path: '$path'"
                required_ok=false
            fi
        done

        [ "$required_ok" = true ] || return 1
        return 0
    fi

    # --- no-jq fallback: grep-based, flat-object-only validation ----------
    log_warning "jq not found — using reduced manifest validation"
    if ! grep -q '"templates"[[:space:]]*:[[:space:]]*\[' "$file"; then
        log_error "Manifest has no top-level 'templates' array (reduced check)"
        return 1
    fi
    # Without jq we cannot safely split entries from the array, so the
    # reduced path only enforces field *presence* document-wide. This is
    # intentionally conservative: install_docs / audit must tell the
    # operator to install jq for the full guarantee. See manifest.schema.json.
    local field
    for field in '"id"' '"name"' '"description"' '"path"' '"version"' '"enabled"'; do
        if ! grep -q "${field}[[:space:]]*:" "$file"; then
            log_error "Manifest appears to be missing field $field anywhere (reduced check)"
            return 1
        fi
    done
    return 0
}

# ============================================================================
# tpl_fetch_manifest [--force] — download, validate, cache the manifest.
# On any failure where a previously cached (and still valid) manifest
# exists, offers it instead of failing outright (requirement: "при наличии
# подходящей локальной копии предлагать использовать её").
#
# Prints the path to a valid, cached manifest file on stdout on success.
# ============================================================================
tpl_fetch_manifest() {
    local force=false
    [ "${1:-}" = "--force" ] && force=true

    local cached="$TEMPLATES_CACHE_DIR/manifest.json"
    local cached_meta="$TEMPLATES_CACHE_DIR/manifest.json.fetched_at"

    if [ "$force" = false ] && [ -f "$cached" ] && [ -f "$cached_meta" ]; then
        local fetched_at now age
        fetched_at=$(cat "$cached_meta" 2>/dev/null || echo 0)
        now=$(date +%s)
        age=$((now - fetched_at))
        if [ "$age" -lt "$TEMPLATES_CACHE_TTL_SECONDS" ] && tpl_validate_manifest "$cached" >/dev/null 2>&1; then
            printf '%s\n' "$cached"
            return 0
        fi
    fi

    local url tmp_manifest
    url="$(_tpl_raw_base)/$TEMPLATES_MANIFEST_PATH"
    tmp_manifest="$(mktemp)" || return 1

    if _tpl_http_get "$url" "$tmp_manifest"; then
        if tpl_validate_manifest "$tmp_manifest"; then
            mkdir -p "$TEMPLATES_CACHE_DIR"
            mv -f "$tmp_manifest" "$cached"
            date +%s > "$cached_meta"
            printf '%s\n' "$cached"
            return 0
        fi
        log_error "Downloaded manifest failed validation — discarding it"
        rm -f "$tmp_manifest"
    else
        log_error "Could not reach $TEMPLATES_REPO (manifest fetch failed after $TEMPLATES_MAX_RETRIES attempts)"
        rm -f "$tmp_manifest"
    fi

    if [ -f "$cached" ] && tpl_validate_manifest "$cached" >/dev/null 2>&1; then
        log_warning "GitHub is unreachable — using cached manifest from $(stat -c %y "$cached" 2>/dev/null || echo 'unknown time')"
        printf '%s\n' "$cached"
        return 0
    fi

    log_error "No usable manifest: GitHub unreachable and no valid local cache"
    return 1
}

# ============================================================================
# Query helpers — read from an already-fetched/validated manifest file.
# ============================================================================

# tpl_count <manifest_file>
tpl_count() {
    local file="$1"
    if _tpl_have_jq; then
        jq '.templates | length' "$file"
    else
        grep -o '"id"[[:space:]]*:' "$file" | wc -l
    fi
}

# tpl_list <manifest_file> — prints "id<TAB>name<TAB>description" for every
# ENABLED template, one per line, in manifest order. This is what the
# interactive menu and `--template <id>` resolution both iterate over.
tpl_list() {
    local file="$1"
    if _tpl_have_jq; then
        _tpl_jqr '.templates[] | select(.enabled == true) | [.id, .name, .description] | @tsv' "$file"
        return
    fi

    log_warning "jq not found — template listing unavailable in reduced mode"
    log_warning "Install jq for full template-selection support."
    return 1
}

# tpl_meta <manifest_file> <id> <field> — read one field of one template.
tpl_meta() {
    local file="$1" id="$2" field="$3"
    _tpl_have_jq || { log_error "jq is required for tpl_meta"; return 1; }
    _tpl_jqr --arg id "$id" --arg field "$field" \
        '.templates[] | select(.id == $id) | .[$field] // ""' "$file"
}

# tpl_resolve <manifest_file> <id> — 0 if the id exists AND is enabled.
tpl_resolve() {
    local file="$1" id="$2"
    _tpl_safe_id "$id" || { log_error "Invalid template id: '$id'"; return 1; }
    _tpl_have_jq || { log_error "jq is required to resolve a template id"; return 1; }

    local enabled
    enabled=$(_tpl_jqr --arg id "$id" '.templates[] | select(.id == $id) | .enabled' "$file")
    if [ -z "$enabled" ]; then
        log_error "Unknown template id: '$id'"
        return 1
    fi
    if [ "$enabled" != "true" ]; then
        log_error "Template '$id' exists but is disabled in the manifest"
        return 1
    fi
    return 0
}

# ============================================================================
# tpl_cache_path <id> <version> — deterministic local cache directory for
# one (id, version) pair. Versioning the cache path means a bumped
# `version` in the manifest naturally invalidates old cached copies without
# any explicit cache-busting logic.
# ============================================================================
tpl_cache_path() {
    local id="$1" version="$2"
    _tpl_safe_id "$id" || return 1
    printf '%s/%s/%s\n' "$TEMPLATES_CACHE_DIR" "$id" "${version:-unversioned}"
}

# ============================================================================
# tpl_download <manifest_file> <id> <dest_dir> [--force-refresh]
#
# Downloads exactly the one template's subtree (never the whole repo blob
# history), verifies every path inside it, and atomically replaces
# <dest_dir> with the result. On any failure, <dest_dir> is left untouched.
#
# Download strategy (first that works wins — mirrors the original script's
# git -> API -> raw-curl fallback chain, but scoped to one `path` instead of
# a fixed `sni-templates/<folder>`):
#   1. git sparse-checkout (cheapest for the server, needs `git`)
#   2. GitHub Trees API + raw.githubusercontent.com per file (needs `curl`,
#      walks the real file list — no guessing filenames)
# A bare curl/wget "known filenames" fallback (the original script's third
# tier) is intentionally NOT reintroduced here: it only worked because the
# old registry's templates all shared the same handful of filenames. A
# manifest-driven, arbitrary-repo loader cannot assume that, and silently
# fetching an incomplete template is worse than failing loudly.
# ============================================================================
tpl_download() {
    local manifest_file="$1" id="$2" dest_dir="$3"
    local force_refresh=false
    [ "${4:-}" = "--force-refresh" ] && force_refresh=true

    tpl_resolve "$manifest_file" "$id" || return 1

    local rel_path version
    rel_path=$(tpl_meta "$manifest_file" "$id" "path")
    version=$(tpl_meta "$manifest_file" "$id" "version")

    if ! _tpl_safe_relative_path "$rel_path"; then
        log_error "Template '$id' has an unsafe path in the manifest: '$rel_path'"
        return 1
    fi

    local cache_dir
    cache_dir="$(tpl_cache_path "$id" "$version")" || return 1

    if [ "$force_refresh" = true ]; then
        rm -rf "$cache_dir"
    fi

    if [ ! -d "$cache_dir" ] || [ -z "$(ls -A "$cache_dir" 2>/dev/null)" ]; then
        local work_dir
        work_dir="$(mktemp -d "${TEMPLATES_CACHE_DIR}/.download-XXXXXX")" || return 1
        # Deliberately NOT using `trap ... EXIT` here: this file is sourced
        # into a larger script (selfsteal.sh) that installs its own EXIT
        # trap (cleanup_on_error). A function-local `trap ... EXIT` would
        # silently replace that handler for the rest of the process, since
        # bash only keeps one handler per signal — there is no stacking.
        # Explicit `rm -rf "$work_dir"` on every exit path is the safe
        # equivalent here and touches nothing outside this function.

        if _tpl_download_via_git "$rel_path" "$work_dir" \
            || _tpl_download_via_api "$rel_path" "$work_dir"; then
            if ! _tpl_verify_no_traversal "$work_dir"; then
                log_error "Downloaded template '$id' contains unsafe paths — aborting"
                rm -rf "$work_dir"
                return 1
            fi
            mkdir -p "$(dirname "$cache_dir")"
            rm -rf "$cache_dir"
            mv -f "$work_dir" "$cache_dir"
        else
            rm -rf "$work_dir"
            log_error "Failed to download template '$id' from $TEMPLATES_REPO"
            return 1
        fi
    else
        log_info "Using cached copy of '$id' ($version): $cache_dir"
    fi

    _tpl_atomic_install "$cache_dir" "$dest_dir"
}

# _tpl_download_via_git <rel_path> <work_dir> — sparse-checkout just rel_path.
_tpl_download_via_git() {
    local rel_path="$1" work_dir="$2"
    command -v git >/dev/null 2>&1 || return 1

    local tmp_clone
    tmp_clone="$(mktemp -d)" || return 1

    if ! git clone --quiet --filter=blob:none --sparse --branch "$TEMPLATES_REPO_REF" --depth 1 \
        "$(_tpl_git_clone)" "$tmp_clone" >/dev/null 2>&1; then
        rm -rf "$tmp_clone"
        return 1
    fi

    (cd "$tmp_clone" && git sparse-checkout set "$rel_path" >/dev/null 2>&1)

    local source_path="$tmp_clone/$rel_path"
    if [ -d "$source_path" ] && [ -n "$(ls -A "$source_path" 2>/dev/null)" ]; then
        cp -R "$source_path"/. "$work_dir"/
        rm -rf "$tmp_clone"
        return 0
    fi

    rm -rf "$tmp_clone"
    return 1
}

# _tpl_download_via_api <rel_path> <work_dir> — GitHub Trees API + raw fetch
# of every blob under rel_path. No filename guessing.
_tpl_download_via_api() {
    local rel_path="$1" work_dir="$2"
    command -v curl >/dev/null 2>&1 || return 1

    local tree_file
    tree_file="$(mktemp)" || return 1
    if ! _tpl_http_get "$(_tpl_api_tree)" "$tree_file"; then
        rm -f "$tree_file"
        return 1
    fi

    if ! _tpl_json_is_valid "$tree_file"; then
        rm -f "$tree_file"
        return 1
    fi

    local -a files=()
    if _tpl_have_jq; then
        mapfile -t files < <(_tpl_jqr --arg p "$rel_path/" \
            '.tree[] | select(.type == "blob") | select(.path | startswith($p)) | .path' "$tree_file")
    else
        mapfile -t files < <(grep -o '"path":[^,]*' "$tree_file" | sed 's/"path":"//; s/"$//' | grep "^${rel_path}/")
    fi
    rm -f "$tree_file"

    [ "${#files[@]}" -gt 0 ] || return 1

    local f relative file_dir ok=true
    for f in "${files[@]}"; do
        relative="${f#"$rel_path"/}"
        if ! _tpl_safe_relative_path "$relative"; then
            log_error "Refusing unsafe path from repo listing: '$f'"
            ok=false
            continue
        fi
        file_dir="$(dirname "$relative")"
        [ "$file_dir" != "." ] && mkdir -p "$work_dir/$file_dir"
        if ! _tpl_http_get "$(_tpl_raw_base)/$f" "$work_dir/$relative"; then
            log_error "Failed to fetch $f"
            ok=false
        fi
    done

    [ "$ok" = true ]
}

# _tpl_verify_no_traversal <dir> — defence in depth: even though every path
# is checked before use above, re-walk the final tree and confirm nothing
# escaped it (catches bugs in this file, not just a malicious manifest/repo).
_tpl_verify_no_traversal() {
    local dir="$1"
    local real_dir
    real_dir="$(cd "$dir" && pwd -P)" || return 1

    local f real_f
    while IFS= read -r -d '' f; do
        real_f="$(cd "$(dirname "$f")" && pwd -P)/$(basename "$f")"
        case "$real_f" in
            "$real_dir"/*) ;;
            *) log_error "Path escapes template directory: $f"; return 1 ;;
        esac
    done < <(find "$dir" -type f -print0)
    return 0
}

# _tpl_atomic_install <source_dir> <dest_dir> — swap dest_dir's contents for
# source_dir's, keeping the previous contents recoverable until the swap is
# confirmed. `cp` (not `mv`) from the cache so the cache entry survives for
# reuse/force-refresh semantics.
_tpl_atomic_install() {
    local source_dir="$1" dest_dir="$2"

    [ -d "$source_dir" ] || { log_error "Source not found: $source_dir"; return 1; }
    [ -n "$(ls -A "$source_dir" 2>/dev/null)" ] || { log_error "Source is empty: $source_dir"; return 1; }

    local parent
    parent="$(dirname "$dest_dir")"
    mkdir -p "$parent" || return 1

    local staging
    staging="$(mktemp -d "${parent}/.install-XXXXXX")" || return 1
    cp -R "$source_dir"/. "$staging"/ || { rm -rf "$staging"; return 1; }

    local previous=""
    if [ -d "$dest_dir" ]; then
        previous="$(mktemp -d "${parent}/.previous-XXXXXX")" || { rm -rf "$staging"; return 1; }
        if ! mv -f "$dest_dir" "$previous/old"; then
            rm -rf "$staging" "$previous"
            return 1
        fi
    fi

    if ! mv -f "$staging" "$dest_dir"; then
        log_error "Failed to install template into $dest_dir"
        if [ -n "$previous" ] && [ -d "$previous/old" ]; then
            mv -f "$previous/old" "$dest_dir"
            rm -rf "$previous"
        fi
        rm -rf "$staging"
        return 1
    fi

    [ -n "$previous" ] && rm -rf "$previous"
    log_success "Template installed into $dest_dir"
    return 0
}
