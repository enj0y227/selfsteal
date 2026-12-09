#!/usr/bin/env bash
# ============================================================================
# test_selfsteal_integration.sh — stage 3: exercises the REAL selfsteal.sh
# (not a copy, not a reimplementation) with the new modules wired in.
#
# selfsteal.sh is a top-level script, not a library — it parses $@ into a
# COMMAND and dispatches at the very bottom of the file. To call its
# functions directly (create_caddy_config, download_selected_template, ...)
# from a test, it is `source`d with a harmless COMMAND ("help": prints
# usage, never `exit`s, never touches the filesystem destructively) so
# every function becomes available in this process without running a real
# install. docker is NOT available in this sandbox (checked: `command -v
# docker` fails), so the real validate_caddyfile / docker_compose_validate
# (both shell out to `docker`) are swapped for injectable fakes here — the
# exact same dependency-injection pattern installer/lib/caddy_generator.sh
# itself is tested with. Everything else (the actual Caddyfile/compose
# rendering, backup/rollback, template dispatch, manifest fetch/download)
# runs for real.
# ============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
FIXTURE_SRC_DIR="$(cd "$SCRIPT_DIR/fixtures/local_repo" && pwd)"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

if ! command -v git >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    echo "SKIP: this suite needs git, curl and openssl on PATH."
    exit 0
fi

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

# --- Source the REAL selfsteal.sh, from a DIFFERENT cwd than its own,
#     proving requirement #1 (works regardless of working directory). ----
WORK_ROOT="$(mktemp -d)"
cd /tmp || exit 1
set -- help
# shellcheck disable=SC1091
source "$ROOT_DIR/selfsteal.sh" > /dev/null
# selfsteal.sh runs under `set -euo pipefail`, and sourcing it imports that
# into THIS shell too — every assertion below relies on a failing command
# being reported (FAIL) rather than silently killing the whole test
# process. Drop back to this file's own `set -uo pipefail` (no -e),
# matching every other suite in this directory.
set +e
cd "$WORK_ROOT" || exit 1

cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

# installer/tests/fixtures/local_repo ships as plain files (no committed
# .git) so a plain checkout of this repo never contains a nested git repo.
# The real git-clone path exercised below needs an actual repo to clone
# from, so build one here, in a throwaway copy, fresh for every test run.
LOCAL_REPO_DIR="$WORK_ROOT/local_repo"
cp -r "$FIXTURE_SRC_DIR" "$LOCAL_REPO_DIR"
(cd "$LOCAL_REPO_DIR" && git init -q -b main && git add -A \
    && git -c user.name=test -c user.email=test@test.local commit -q -m "fixture init")

suite "Path-independent sourcing (requirement #1)"
assert_eq "$TEMPLATE_LOADER_AVAILABLE" "true" "template_loader.sh was found and sourced from a different cwd"
assert_eq "$CADDY_GENERATOR_AVAILABLE" "true" "caddy_generator.sh was found and sourced from a different cwd"
assert_success "declare -F create_caddy_config" declare -F create_caddy_config
assert_success "declare -F caddy_render_caddyfile is visible after sourcing selfsteal.sh" declare -F caddy_render_caddyfile
assert_success "declare -F tpl_download is visible after sourcing selfsteal.sh" declare -F tpl_download

# --- Fake, injectable validators (docker is not available here) ---------
FAKE_VALIDATE_CADDYFILE_RESULT=0
_caddy_validate_wrapper() { return "$FAKE_VALIDATE_CADDYFILE_RESULT"; }
FAKE_VALIDATE_COMPOSE_RESULT=0
docker_compose_validate() { return "$FAKE_VALIDATE_COMPOSE_RESULT"; }

# --- Sandbox a fake "installation" (never touches /opt) ------------------
APP_DIR="$WORK_ROOT/app"
HTML_DIR="$APP_DIR/html"
CONTAINER_NAME="test-caddy-selfsteal"
VOLUME_PREFIX="test_caddy"
CADDY_VERSION="2.11.4"
NODE_IP="203.0.113.10"
WEB_SERVER="caddy"
ENABLE_H3=false
MANUAL_SSL_CERT=""
MANUAL_SSL_KEY=""
mkdir -p "$APP_DIR" "$HTML_DIR"

suite "create_caddy_config — automatic SSL, via the real integrated function"
assert_success "create_caddy_config succeeds (auto SSL)" create_caddy_config "example.test" "9443"
auto_cf="$(cat "$APP_DIR/Caddyfile" 2>/dev/null || true)"
assert_contains "$auto_cf" 'tls {' "generated Caddyfile (via selfsteal.sh) has the bare auto-SSL tls block"
assert_contains "$auto_cf" 'protocols tls1.2 tls1.3' "generated Caddyfile restricts to TLS 1.2/1.3"
assert_contains "$auto_cf" 'Strict-Transport-Security "max-age=31536000; includeSubDomains"' \
    "generated Caddyfile sends HSTS"
assert_contains "$auto_cf" 'default_bind 127.0.0.1' "default_bind preserved through the integration"
assert_contains "$auto_cf" 'proxy_protocol' "PROXY protocol listener_wrapper preserved through the integration"
assert_contains "$auto_cf" 'https_port {$SELF_STEAL_PORT}' "https_port placeholder preserved through the integration"
compose_auto="$(cat "$APP_DIR/docker-compose.yml" 2>/dev/null || true)"
assert_contains "$compose_auto" 'network_mode: "host"' "docker-compose.yml keeps network_mode: host"
assert_contains "$compose_auto" "container_name: $CONTAINER_NAME" "docker-compose.yml uses the real CONTAINER_NAME"
assert_not_contains "$compose_auto" '/etc/caddy/ssl' "no ssl volume for automatic SSL"
env_content="$(cat "$APP_DIR/.env" 2>/dev/null || true)"
assert_contains "$env_content" "SELF_STEAL_DOMAIN=example.test" ".env has the right domain"
assert_contains "$env_content" "SELF_STEAL_PORT=9443" ".env has the right port"

suite "create_caddy_config — manual SSL, via the real integrated function"
ssl_src="$WORK_ROOT/src-ssl"
mkdir -p "$ssl_src"
# On Git-Bash/MSYS, a single leading "/" in -subj gets misread as a
# Windows-path conversion target; "//CN=..." (doubled slash) is MSYS's own
# documented escape for "this is not a path", and is accepted by openssl
# identically to "/CN=..." on real Linux — portable either way.
openssl req -x509 -newkey rsa:2048 -keyout "$ssl_src/key.pem" -out "$ssl_src/cert.pem" \
    -days 1 -nodes -subj "//CN=manual.test" >/dev/null 2>&1 || true
MANUAL_SSL_CERT="$ssl_src/cert.pem"
MANUAL_SSL_KEY="$ssl_src/key.pem"
assert_success "create_caddy_config succeeds (manual SSL)" create_caddy_config "manual.test" "9443"
manual_cf="$(cat "$APP_DIR/Caddyfile" 2>/dev/null || true)"
assert_contains "$manual_cf" 'tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key {' \
    "manual-SSL Caddyfile keeps explicit cert/key paths"
assert_contains "$manual_cf" 'protocols tls1.2 tls1.3' "manual-SSL Caddyfile also restricts to TLS 1.2/1.3"
assert_contains "$manual_cf" 'Strict-Transport-Security' "manual-SSL Caddyfile also sends HSTS"
assert_file_exists "$APP_DIR/ssl/fullchain.crt" "manual SSL cert was copied into place"
assert_file_exists "$APP_DIR/ssl/private.key" "manual SSL key was copied into place"
compose_manual="$(cat "$APP_DIR/docker-compose.yml" 2>/dev/null || true)"
assert_contains "$compose_manual" './ssl:/etc/caddy/ssl:ro' "docker-compose.yml mounts ./ssl for manual SSL"
MANUAL_SSL_CERT=""
MANUAL_SSL_KEY=""

suite "backup -> validate -> rollback through the real integration (requirement #9/#10/#11)"
good_caddyfile="$(cat "$APP_DIR/Caddyfile")"
FAKE_VALIDATE_CADDYFILE_RESULT=1   # force the next write to fail validation
assert_failure "create_caddy_config fails when the (fake) validator rejects the new Caddyfile" \
    create_caddy_config "broken.test" "9443"
after_failed_write="$(cat "$APP_DIR/Caddyfile")"
assert_eq "$after_failed_write" "$good_caddyfile" \
    "the previously-good Caddyfile was restored byte-for-byte after a failed validation"
assert_dir_exists "$APP_DIR/.backups" "a .backups directory exists next to the Caddyfile"
FAKE_VALIDATE_CADDYFILE_RESULT=0
# Nothing destructive happened: no docker volume, no cert, no html content
# was touched by any of this.
assert_dir_exists "$HTML_DIR" "HTML_DIR untouched by a failed/rolled-back Caddyfile write"

suite "repeated run (idempotent reinstall) at the config-generation layer"
# Establish a clean, known baseline for THIS suite — the Caddyfile on disk
# at this point is still whatever the previous (manual-SSL) suite left
# behind, which is a different SSL mode and would make run1 vs run2 an
# apples-to-oranges comparison.
create_caddy_config "example.test" "9443" >/dev/null 2>&1
run1_caddyfile="$(cat "$APP_DIR/Caddyfile")"
assert_success "running create_caddy_config again (simulating a reinstall) succeeds" \
    create_caddy_config "example.test" "9443"
run2_caddyfile="$(cat "$APP_DIR/Caddyfile")"
assert_eq "$run2_caddyfile" "$run1_caddyfile" \
    "re-running config generation with the same inputs produces the same single Caddyfile (no duplication)"
backup_count=$(find "$APP_DIR/.backups" -name 'Caddyfile.*.bak' | wc -l | tr -d ' ')
assert_success "at least one backup accumulated across the repeated runs" test "$backup_count" -ge 1

suite "template dispatch compatibility — legacy numeric vs manifest id (requirement #4)"
LEGACY_CALLED=false
download_template() { LEGACY_CALLED=true; return 0; }
assert_success "download_selected_template routes a legacy numeric id to the legacy downloader" \
    download_selected_template "5"
assert_eq "$LEGACY_CALLED" "true" "the legacy download_template() was actually invoked for id '5'"

suite "template dispatch — manifest id against the real local_repo fixture (no real GitHub)"
TEMPLATES_GIT_URL="$LOCAL_REPO_DIR"
TEMPLATES_RAW_BASE_URL="$(_to_file_url "$LOCAL_REPO_DIR")"
# local_repo keeps its manifest at its own root (manifest.json), unlike the
# real repo's installer/templates/manifest.json — override to match it.
TEMPLATES_MANIFEST_PATH="manifest.json"
TEMPLATES_CACHE_DIR="$WORK_ROOT/templates-cache"
TEMPLATES_MANIFEST_FILE=""
_TEMPLATES_READY_CHECKED=false

if command -v jq >/dev/null 2>&1; then
    assert_success "fetch_templates_manifest succeeds against the local_repo fixture" fetch_templates_manifest
    LEGACY_CALLED=false
    assert_success "download_selected_template installs a real manifest template end-to-end" \
        download_selected_template "fixture-one"
    assert_eq "$LEGACY_CALLED" "false" "the manifest path did NOT fall through to the legacy downloader"
    assert_file_exists "$HTML_DIR/index.html" "manifest template's index.html landed in HTML_DIR"
    assert_contains "$(cat "$HTML_DIR/index.html")" "Fixture One" \
        "HTML_DIR now holds the real fixture-one content"

    name="$(template_display_name "fixture-one")"
    assert_eq "$name" "Fixture One" "template_display_name resolves a manifest id's real name"
    legacy_name="$(template_display_name "5")"
    assert_contains "$legacy_name" "FileCloud" "template_display_name still resolves legacy numeric ids from the registry"
else
    printf '  \033[1;33mSKIP\033[0m  jq not installed in this shell — manifest dispatch needs it\n'
fi

suite "CLI flag compatibility — subprocess invocation of the real script"
assert_success "--template 5 --version is accepted (legacy numeric)" \
    bash "$ROOT_DIR/selfsteal.sh" --template 5 --version
assert_success "--template fixture-one --version is accepted (manifest-shaped id)" \
    bash "$ROOT_DIR/selfsteal.sh" --template fixture-one --version
assert_failure "--template with a shell-metacharacter value is rejected" \
    bash "$ROOT_DIR/selfsteal.sh" --template 'rm;-rf' --version
assert_success "--templates-repo/--templates-ref/--templates-manifest are accepted" \
    bash "$ROOT_DIR/selfsteal.sh" --templates-repo "owner/repo" --templates-ref "dev" \
        --templates-manifest "catalog.json" --version
assert_success "every pre-existing command name is still recognised" \
    bash "$ROOT_DIR/selfsteal.sh" --help

suite "CLI compatibility — full command/flag matrix (requirement: stage 5 §5)"
# Commands that require root: non-root invocation must fail with the
# EXPECTED "must be root" guard, not a parse error or "Unknown command" —
# proves the command name itself is still recognised and dispatched
# correctly even though we can't exercise the privileged body here.
for cmd in install uninstall update template edit; do
    out="$(bash "$ROOT_DIR/selfsteal.sh" "$cmd" 2>&1)"
    assert_not_contains "$out" "Unknown command" "'$cmd' is still a recognised command name"
    assert_contains "$out" "root" "'$cmd' (non-root) fails on the expected root guard, not a dispatch error"
done

assert_success "--caddy --version is accepted" bash "$ROOT_DIR/selfsteal.sh" --caddy --version
assert_success "--nginx --version is accepted" bash "$ROOT_DIR/selfsteal.sh" --nginx --version
assert_success "--ssl-cert/--ssl-key are accepted at parse time (validated later, at install)" \
    bash "$ROOT_DIR/selfsteal.sh" --ssl-cert /no/such/cert.pem --ssl-key /no/such/key.pem --version
assert_success "--force/-f is accepted" bash "$ROOT_DIR/selfsteal.sh" --force --version
assert_success "--port is accepted" bash "$ROOT_DIR/selfsteal.sh" --port 8443 --version
assert_success "--domain is accepted" bash "$ROOT_DIR/selfsteal.sh" --domain example.test --version
assert_success "combining --caddy + --ssl-cert + --ssl-key + --template <manifest id> all together still parses" \
    bash "$ROOT_DIR/selfsteal.sh" --caddy --ssl-cert /no/such/cert.pem --ssl-key /no/such/key.pem \
        --template fixture-one --version
assert_failure "a genuinely unknown flag is still rejected" bash "$ROOT_DIR/selfsteal.sh" --not-a-real-flag
assert_failure "a genuinely unknown command is still rejected" bash "$ROOT_DIR/selfsteal.sh" not-a-real-command

suite "manual SSL certificate transactionality (requirement: stage 4 §3)"
ssl_pair_a="$WORK_ROOT/ssl-a"
ssl_pair_b="$WORK_ROOT/ssl-b"
ssl_app="$WORK_ROOT/ssl-app"
mkdir -p "$ssl_pair_a" "$ssl_pair_b" "$ssl_app/ssl"
openssl req -x509 -newkey rsa:2048 -keyout "$ssl_pair_a/key.pem" -out "$ssl_pair_a/cert.pem" \
    -days 1 -nodes -subj "//CN=match.test" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -keyout "$ssl_pair_b/key.pem" -out "$ssl_pair_b/cert.pem" \
    -days 1 -nodes -subj "//CN=other.test" >/dev/null 2>&1

assert_success "declare -F _install_manual_ssl_certs" declare -F _install_manual_ssl_certs
assert_success "a genuinely matching cert/key pair installs" \
    _install_manual_ssl_certs "$ssl_pair_a/cert.pem" "$ssl_pair_a/key.pem" "$ssl_app/ssl" "match.test"
assert_file_exists "$ssl_app/ssl/fullchain.crt" "cert landed at fullchain.crt"
assert_file_exists "$ssl_app/ssl/private.key" "key landed at private.key"
installed_before="$(cat "$ssl_app/ssl/fullchain.crt")"

assert_failure "a mismatched cert/key pair is rejected" \
    _install_manual_ssl_certs "$ssl_pair_a/cert.pem" "$ssl_pair_b/key.pem" "$ssl_app/ssl" "match.test"
assert_eq "$(cat "$ssl_app/ssl/fullchain.crt")" "$installed_before" \
    "a rejected mismatched pair leaves the previously-installed good cert untouched"

echo "not a certificate" > "$WORK_ROOT/garbage.crt"
assert_failure "a non-certificate file is rejected" \
    _install_manual_ssl_certs "$WORK_ROOT/garbage.crt" "$ssl_pair_a/key.pem" "$ssl_app/ssl" "match.test"
assert_failure "a missing certificate file is rejected" \
    _install_manual_ssl_certs "$WORK_ROOT/does-not-exist.crt" "$ssl_pair_a/key.pem" "$ssl_app/ssl" "match.test"

# Requirement: never print private key material anywhere.
output="$(_install_manual_ssl_certs "$ssl_pair_a/cert.pem" "$ssl_pair_a/key.pem" "$ssl_app/ssl" "match.test" 2>&1)"
key_body="$(grep -v -- '-----' "$ssl_pair_a/key.pem" | tr -d '[:space:]')"
assert_not_contains "$output" "$key_body" "the private key's base64 body never appears in _install_manual_ssl_certs output"

suite "SSL: partial-pair failure (cert mv succeeds, key mv fails) rolls BOTH back — requirement: stage 5 §1"
# mv is a plain external command the function calls unqualified — bash
# resolves simple-command names against shell functions before PATH, so
# defining one here deterministically forces exactly the second mv (the
# key) to fail, which chmod-based sandboxing could not reliably do on
# this filesystem (see installer/docs/AUDIT.md "known limitations").
ssl_pair_c="$WORK_ROOT/ssl-c"
ssl_app2="$WORK_ROOT/ssl-app2"
mkdir -p "$ssl_pair_c" "$ssl_app2/ssl"
openssl req -x509 -newkey rsa:2048 -keyout "$ssl_pair_c/key.pem" -out "$ssl_pair_c/cert.pem" \
    -days 1 -nodes -subj "//CN=partial.test" >/dev/null 2>&1
_install_manual_ssl_certs "$ssl_pair_c/cert.pem" "$ssl_pair_c/key.pem" "$ssl_app2/ssl" "partial.test" >/dev/null 2>&1
good_cert_before="$(cat "$ssl_app2/ssl/fullchain.crt")"
good_key_before="$(cat "$ssl_app2/ssl/private.key")"

openssl req -x509 -newkey rsa:2048 -keyout "$ssl_pair_c/key2.pem" -out "$ssl_pair_c/cert2.pem" \
    -days 1 -nodes -subj "//CN=partial2.test" >/dev/null 2>&1

mv() {
    # $2 is the SOURCE here (mv -f SRC DST) — the staged temp file is named
    # "private.key.XXXXXX", so it CONTAINS private.key, it doesn't end with
    # it.
    if [[ "$2" == *private.key* ]]; then
        return 1
    fi
    command mv "$@"
}
assert_failure "the install fails when the key's mv is forced to fail" \
    _install_manual_ssl_certs "$ssl_pair_c/cert2.pem" "$ssl_pair_c/key2.pem" "$ssl_app2/ssl" "partial2.test"
unset -f mv
assert_eq "$(cat "$ssl_app2/ssl/fullchain.crt")" "$good_cert_before" \
    "the cert (whose mv DID succeed) was rolled back too — no orphaned new cert with the old key"
assert_eq "$(cat "$ssl_app2/ssl/private.key")" "$good_key_before" \
    "the key was never replaced either — the pair stays fully consistent"

suite "library API version compatibility gate (requirement: stage 4 §7)"
VER_SANDBOX="$WORK_ROOT/ver-sandbox"
mkdir -p "$VER_SANDBOX/installer/lib"
cp "$ROOT_DIR/selfsteal.sh" "$VER_SANDBOX/selfsteal.sh"
cp "$ROOT_DIR/installer/lib/caddy_generator.sh" "$VER_SANDBOX/installer/lib/caddy_generator.sh"
cp "$ROOT_DIR/installer/lib/template_loader.sh" "$VER_SANDBOX/installer/lib/template_loader.sh"
# Simulate an out-of-sync library: bump its reported API version so it no
# longer matches what this copy of selfsteal.sh requires.
sed -i 's/^TEMPLATE_LOADER_API_VERSION=.*/TEMPLATE_LOADER_API_VERSION=999/' \
    "$VER_SANDBOX/installer/lib/template_loader.sh"

ver_stderr="$(bash "$VER_SANDBOX/selfsteal.sh" --version 2>&1 1>/dev/null)"
assert_contains "$ver_stderr" "API version" \
    "a version-mismatched template_loader.sh produces an explicit API-version warning"
assert_success "--version still succeeds even with a mismatched library (degrades, doesn't crash)" \
    bash "$VER_SANDBOX/selfsteal.sh" --version

ver_check="$(bash -c '
    set -- help
    source "'"$VER_SANDBOX"'/selfsteal.sh" >/dev/null 2>&1
    echo "TEMPLATE_LOADER_AVAILABLE=$TEMPLATE_LOADER_AVAILABLE"
')"
assert_contains "$ver_check" "TEMPLATE_LOADER_AVAILABLE=false" \
    "the manifest subsystem is disabled (not run with a mismatched library) on version mismatch"

suite "pick_random_template — MANIFEST-ONLY, wired into BOTH install_command's default path AND template_command's r)"
assert_success "declare -F pick_random_template" declare -F pick_random_template
assert_success "declare -F resolve_random_template_choice" declare -F resolve_random_template_choice
# Counting every textual mention is too brittle (breaks on any new
# comment, and comments here quote the exact call syntax as an example)
# — instead extract resolve_random_template_choice's own body and
# confirm the ACTUAL call lives there, plus confirm install_command
# routes both its random-pick sites through that resolver.
resolver_body="$(awk '/^resolve_random_template_choice\(\) \{/{flag=1} flag{print} /^\}/{if(flag) exit}' "$ROOT_DIR/selfsteal.sh")"
assert_contains "$resolver_body" 'pick_random_template)"' \
    "resolve_random_template_choice actually calls pick_random_template"
install_calls="$(grep -cE '(^|[^_a-zA-Z])resolve_random_template_choice(;|\s*$)' "$ROOT_DIR/selfsteal.sh")"
assert_eq "$install_calls" "2" \
    "resolve_random_template_choice is called from exactly 2 sites in install_command (no --template, and invalid/unresolvable --template)"
# The interactive r) menu case in template_command NOW also goes through
# pick_random_template (manifest-only) — per explicit instruction, it no
# longer has its own legacy-only $((RANDOM % 11 + 1)) pick at all.
r_case_block="$(grep -A 12 'r|R)' "$ROOT_DIR/selfsteal.sh" | sed -n '1,/;;/p')"
assert_contains "$r_case_block" "pick_random_template" \
    "template_command's r) case now calls pick_random_template (manifest-only)"
assert_not_contains "$r_case_block" 'RANDOM % 11 + 1' \
    "template_command's r) case no longer has its own legacy-only random pick"

# With a reachable manifest that has enabled templates, EVERY pick must
# be a manifest id — there is no legacy fallback left to occasionally
# fall through to.
TEMPLATES_MANIFEST_FILE=""
_TEMPLATES_READY_CHECKED=false
TEMPLATES_GIT_URL="$LOCAL_REPO_DIR"
TEMPLATES_RAW_BASE_URL="$(_to_file_url "$LOCAL_REPO_DIR")"
TEMPLATES_MANIFEST_PATH="manifest.json"
all_manifest_ids=true
for _ in 1 2 3 4 5 6 7 8 9 10; do
    pick="$(pick_random_template)"
    if [ -z "$pick" ] || tpl_is_legacy_choice "$pick"; then
        all_manifest_ids=false
        break
    fi
done
assert_eq "$all_manifest_ids" "true" \
    "with a reachable, non-empty manifest, EVERY pick_random_template call returns a manifest id — never empty, never a legacy numeric id"

# With the manifest subsystem unavailable, pick_random_template must
# fail cleanly (empty output, non-zero exit) — NEVER a legacy 1-11 id.
# This is the exact behaviour change requested after 10gag/Convertit
# still got picked on a real VPS where the manifest wasn't reachable.
TEMPLATES_MANIFEST_FILE=""
_TEMPLATES_READY_CHECKED=false
save_loader_available="$TEMPLATE_LOADER_AVAILABLE"
TEMPLATE_LOADER_AVAILABLE=false
SELFSTEAL_DISABLE_LIBS_SELF_HEAL=true  # don't let the self-heal fetch a real one and undo this simulation
no_fallback_pick="$(pick_random_template)"
no_fallback_rc=$?
SELFSTEAL_DISABLE_LIBS_SELF_HEAL=false
assert_eq "$no_fallback_pick" "" \
    "with the manifest subsystem unavailable, pick_random_template prints nothing (no silent legacy fallback)"
assert_eq "$no_fallback_rc" "1" \
    "...and reports failure (non-zero exit), so callers can tell it apart from a real pick"
TEMPLATE_LOADER_AVAILABLE="$save_loader_available"

suite "resolve_random_template_choice / show_template_options — hard stop, no legacy fallback, when manifest is unavailable"
TEMPLATES_MANIFEST_FILE=""
_TEMPLATES_READY_CHECKED=false
save_loader_available2="$TEMPLATE_LOADER_AVAILABLE"
TEMPLATE_LOADER_AVAILABLE=false
SELFSTEAL_DISABLE_LIBS_SELF_HEAL=true

selected_template="PRE-EXISTING"
selected_name="PRE-EXISTING"
# NOT run via $(...) — resolve_random_template_choice sets selected_template/
# selected_name as plain (non-local) variables in the CALLER's shell, so
# capturing its own stdout/stderr must not put the call itself in a
# subshell, or those assignments would be lost (same class of bug fixed
# earlier this session in pick_random_template's own caller).
tmp_resolve_out="$(mktemp)"
resolve_random_template_choice > "$tmp_resolve_out" 2>&1
resolve_rc=$?
resolve_out="$(cat "$tmp_resolve_out")"
rm -f "$tmp_resolve_out"

assert_eq "$resolve_rc" "1" "resolve_random_template_choice fails (non-zero) when the manifest is unavailable"
assert_eq "$selected_template" "" "...and clears selected_template rather than leaving a stale/legacy value"
assert_eq "$selected_name" "" "...and clears selected_name too"
assert_not_contains "$resolve_out" "10gag" "no legacy template name ever appears while resolving with no manifest"
assert_not_contains "$resolve_out" "Convertit" "...Convertit specifically either (the exact id seen on the real VPS report)"

tmp_options_out="$(mktemp)"
show_template_options > "$tmp_options_out" 2>&1
options_rc=$?
options_out="$(cat "$tmp_options_out")"
rm -f "$tmp_options_out"

assert_eq "$options_rc" "1" "show_template_options also fails (non-zero) when the manifest is unavailable"
assert_not_contains "$options_out" "Встроенные шаблоны" "the legacy 1-11 registry is never listed in the menu any more"
assert_not_contains "$options_out" "10gag" "...and 10gag by name specifically never appears"

SELFSTEAL_DISABLE_LIBS_SELF_HEAL=false
TEMPLATE_LOADER_AVAILABLE="$save_loader_available2"

tests_summary_and_exit
