#!/usr/bin/env bash
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"
# shellcheck source=../lib/caddy_generator.sh
source "$SCRIPT_DIR/../lib/caddy_generator.sh"

suite "caddy_render_caddyfile — automatic SSL"
auto_cf="$(caddy_render_caddyfile false false)"

assert_contains "$auto_cf" $'\ttls {\n\t\tprotocols tls1.2 tls1.3\n\t}' \
    "auto-SSL block has bare 'tls { protocols tls1.2 tls1.3 }'"
assert_contains "$auto_cf" 'Strict-Transport-Security "max-age=31536000; includeSubDomains"' \
    "auto-SSL https block sends HSTS"
assert_contains "$auto_cf" 'https://{$SELF_STEAL_DOMAIN}' \
    "https block present"
assert_contains "$auto_cf" 'admin off' \
    "admin API stays disabled"
assert_contains "$auto_cf" 'default_bind 127.0.0.1' \
    "default_bind preserved"
assert_contains "$auto_cf" 'proxy_protocol' \
    "PROXY protocol listener_wrapper preserved"
assert_contains "$auto_cf" 'https_port {$SELF_STEAL_PORT}' \
    "https_port directive preserved"

# The redirect block (http://) must NEVER carry HSTS — HSTS on an
# unencrypted response is meaningless and the task spec explicitly forbids it.
http_block="$(printf '%s\n' "$auto_cf" | awk '/^http:\/\// {flag=1} /^https:\/\// {flag=0} flag')"
assert_not_contains "$http_block" "Strict-Transport-Security" \
    "HTTP redirect block does NOT send HSTS"

suite "caddy_render_caddyfile — HTTPS block has the requested canonical shape (tls -> encode -> header, HSTS inside header)"
# Isolate just the real HTTPS site block (https://{$SELF_STEAL_DOMAIN} { ... })
# from the rest of the Caddyfile, then check that tls/encode/header appear
# in that exact relative order, and that HSTS specifically lives inside
# the header{} block (not floating elsewhere, not duplicated).
https_block="$(printf '%s\n' "$auto_cf" | awk '/^https:\/\// {flag=1} flag{print} /^:\{\$SELF_STEAL_PORT\}/{exit}')"
tls_line_no=$(printf '%s\n' "$https_block" | grep -n '^	tls {' | head -1 | cut -d: -f1)
encode_line_no=$(printf '%s\n' "$https_block" | grep -n '^	encode gzip' | head -1 | cut -d: -f1)
header_line_no=$(printf '%s\n' "$https_block" | grep -n '^	header {' | head -1 | cut -d: -f1)
hsts_line_no=$(printf '%s\n' "$https_block" | grep -n 'Strict-Transport-Security' | head -1 | cut -d: -f1)
header_close_line_no=$(printf '%s\n' "$https_block" | awk '/^	header \{/{f=1;next} f&&/^	\}/{print NR; exit}')

assert_success "tls{} is present in the HTTPS block" test -n "$tls_line_no"
assert_success "encode gzip is present in the HTTPS block" test -n "$encode_line_no"
assert_success "header{} is present in the HTTPS block" test -n "$header_line_no"
assert_success "tls{} comes before encode gzip" test "$tls_line_no" -lt "$encode_line_no"
assert_success "encode gzip comes before header{}" test "$encode_line_no" -lt "$header_line_no"
assert_success "HSTS line falls between header{} and its closing brace (i.e. actually inside it)" \
    bash -c "[ '$hsts_line_no' -gt '$header_line_no' ] && [ '$hsts_line_no' -lt '$header_close_line_no' ]"

suite "caddy_render_caddyfile — manual SSL"
manual_cf="$(caddy_render_caddyfile true false)"

assert_contains "$manual_cf" 'tls /etc/caddy/ssl/fullchain.crt /etc/caddy/ssl/private.key {' \
    "manual-SSL tls directive keeps explicit cert/key paths"
assert_contains "$manual_cf" $'\t\tprotocols tls1.2 tls1.3' \
    "manual-SSL tls block restricts to TLS 1.2/1.3"
assert_contains "$manual_cf" 'Strict-Transport-Security "max-age=31536000; includeSubDomains"' \
    "manual-SSL https block also sends HSTS"

manual_http_block="$(printf '%s\n' "$manual_cf" | awk '/^http:\/\// {flag=1} /^https:\/\// {flag=0} flag')"
assert_not_contains "$manual_http_block" "Strict-Transport-Security" \
    "manual-SSL HTTP redirect block does NOT send HSTS either"

suite "caddy_render_caddyfile — HTTP/3 toggle"
h3_cf="$(caddy_render_caddyfile false true)"
assert_contains "$h3_cf" 'protocols h1 h2 h3' "enable_h3=true adds h3 to protocols"
no_h3_cf="$(caddy_render_caddyfile false false)"
assert_contains "$no_h3_cf" 'protocols h1 h2' "enable_h3=false keeps TCP-only h1 h2"
assert_not_contains "$no_h3_cf" 'protocols h1 h2 h3' "enable_h3=false never adds h3"

suite "caddy_render_caddyfile — decoy stub port also TLS-hardened"
assert_contains "$auto_cf" 'tls internal {' "decoy :{\$SELF_STEAL_PORT} stub still uses tls internal"

suite "caddy_render_caddyfile — SPACE FRONTIER cover-route API (myfakesite-style extension)"
# Every route from the task's table, with the right path, status, and a
# recognisable fragment of its JSON/text body.
assert_contains "$auto_cf" 'handle /health {' "/health route present"
assert_contains "$auto_cf" 'respond "ok" 200' "/health responds 200 'ok'"
assert_contains "$auto_cf" 'handle /api/status {' "/api/status route present"
assert_contains "$auto_cf" '"status":"online","service":"space-frontier"' "/api/status body shape"
assert_contains "$auto_cf" 'handle /api/game/status {' "/api/game/status route present"
assert_contains "$auto_cf" '"world":"online"' "/api/game/status body shape"
assert_contains "$auto_cf" 'handle /api/news {' "/api/news route present"
assert_contains "$auto_cf" '"news":[' "/api/news body shape"
assert_contains "$auto_cf" 'handle /api/leaderboard {' "/api/leaderboard route present"
assert_contains "$auto_cf" '"leaderboard":[' "/api/leaderboard body shape"
assert_contains "$auto_cf" 'handle /api/servers {' "/api/servers route present"
assert_contains "$auto_cf" '"servers":[' "/api/servers body shape"
assert_contains "$auto_cf" 'handle /api/heartbeat {' "/api/heartbeat route present"
assert_contains "$auto_cf" '"ok":true' "/api/heartbeat body shape"
assert_contains "$auto_cf" 'handle /api/* {' "catch-all /api/* route present for unknown API ids"
assert_contains "$auto_cf" '"error":"not_found"' 'catch-all body shape'
assert_contains "$auto_cf" 'respond `{"error":"not_found"}` 404' "unknown /api/* ids get a 404, not a 200"

# Every API/health handle block sets its own Content-Type and disables
# caching; the catch-all static handle instead allows short-TTL caching.
api_section="$(printf '%s\n' "$auto_cf" | awk '/handle \/health \{/{flag=1} /^\thandle \{$/{flag=0} flag')"
assert_not_contains "$api_section" 'public, max-age' \
    "no API/health route sets a cacheable Cache-Control"
static_section="$(printf '%s\n' "$auto_cf" | awk '/^\thandle \{$/{flag=1} flag')"
assert_contains "$static_section" 'Cache-Control "public, max-age=3600"' \
    "the static/SPA catch-all caches its response"
assert_contains "$static_section" 'root * /var/www/html' \
    "the static/SPA catch-all still serves SPACE FRONTIER from /var/www/html"
assert_contains "$static_section" 'try_files {path} /index.html' \
    "the static/SPA catch-all still has SPA fallback to index.html"

# Request-id placeholder: {http.request.uuid} verified for real against
# the pinned caddy:2.11.4 binary (caddy run + curl) — {http.request_id},
# the first name tried, silently does NOT exist and is sent back as a
# literal unresolved string, so this is pinned on purpose, not a typo.
assert_contains "$auto_cf" 'X-Request-Id {http.request.uuid}' \
    "X-Request-Id uses the confirmed-real {http.request.uuid} placeholder"
assert_not_contains "$auto_cf" '{http.request_id}' \
    "the confirmed-NOT-real {http.request_id} placeholder never reappears"

# Security headers / HSTS (pre-existing) still apply to the WHOLE site,
# API routes included — they live in the shared header{} block, not
# inside any one handle{}.
assert_contains "$auto_cf" 'X-Content-Type-Options "nosniff"' "security headers still present after adding the API routes"
assert_contains "$auto_cf" 'Strict-Transport-Security "max-age=31536000; includeSubDomains"' "HSTS still present after adding the API routes"

suite "caddy_render_caddyfile — rendered Caddyfile is REAL, valid Caddy syntax (optional, needs a caddy binary)"
# CADDY_TEST_BIN lets a CI/dev environment point at a real caddy binary
# without it needing to be on PATH or part of this repo; falls back to
# PATH. This is the strongest check available short of actually running
# the server (done manually once for this change — see the PR/commit
# notes — not automated here to keep this suite fast/dependency-free by
# default).
caddy_bin="${CADDY_TEST_BIN:-$(command -v caddy 2>/dev/null || true)}"
if [ -n "$caddy_bin" ] && [ -x "$caddy_bin" ]; then
    for variant_name in auto manual h3; do
        case "$variant_name" in
            auto)   variant_cf="$auto_cf" ;;
            manual) variant_cf="$(caddy_render_caddyfile true false)" ;;
            h3)     variant_cf="$(caddy_render_caddyfile false true)" ;;
        esac
        tmp_cf="$(mktemp)"
        printf '%s\n' "$variant_cf" > "$tmp_cf"
        assert_success "caddy adapt accepts the rendered Caddyfile ($variant_name variant)" \
            env SELF_STEAL_DOMAIN=example.test SELF_STEAL_PORT=9443 \
            "$caddy_bin" adapt --config "$tmp_cf" --adapter caddyfile
        rm -f "$tmp_cf"
    done
else
    printf '  \033[1;33mSKIP\033[0m  no caddy binary found (set CADDY_TEST_BIN or put one on PATH to run this check)\n'
fi

suite "caddy_render_compose"
compose_auto="$(caddy_render_compose false 2.11.4 selfsteal-caddy sc_caddy /opt/caddy/html)"
assert_contains "$compose_auto" 'image: caddy:2.11.4' "image tag is rendered"
assert_contains "$compose_auto" 'container_name: selfsteal-caddy' "container_name is rendered"
assert_contains "$compose_auto" 'network_mode: "host"' "network_mode: host preserved"
assert_contains "$compose_auto" 'mem_limit: 256m' "memory ceiling present (DoS containment)"
assert_contains "$compose_auto" 'cpus: 1.0' "cpu ceiling present"
assert_not_contains "$compose_auto" '/etc/caddy/ssl' "no ssl volume mount when use_manual_ssl=false"

compose_manual="$(caddy_render_compose true 2.11.4 selfsteal-caddy sc_caddy /opt/caddy/html)"
assert_contains "$compose_manual" './ssl:/etc/caddy/ssl:ro' "ssl volume mount present when use_manual_ssl=true"

suite "docker-compose.yml structural sanity (YAML-shaped, no tabs, parses with docker compose if available)"
tmp_compose="$(mktemp)"
printf '%s\n' "$compose_auto" > "$tmp_compose"
assert_not_contains "$(cat "$tmp_compose")" $'\t' "generated compose file contains no literal tabs"
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    assert_success "docker compose config accepts the generated file" \
        docker compose -f "$tmp_compose" config --quiet
else
    printf '  \033[1;33mSKIP\033[0m  docker/compose not available in this environment\n'
fi
rm -f "$tmp_compose"

suite "caddy_backup_file / caddy_restore_backup"
work_dir="$(mktemp -d)"
target="$work_dir/Caddyfile"
printf 'version-1\n' > "$target"

backup1="$(caddy_backup_file "$target")"
assert_file_exists "$backup1" "first backup file created"
assert_eq "$(cat "$backup1")" "version-1" "backup contains the pre-overwrite content"

printf 'version-2\n' > "$target"
caddy_restore_backup "$backup1" "$target" >/dev/null
assert_eq "$(cat "$target")" "version-1" "restore_backup rolls the file back byte-for-byte"

# First-install case: nothing to back up, restore just removes the bad file.
no_prior="$work_dir/fresh-file"
printf 'should-be-removed\n' > "$no_prior"
caddy_restore_backup "" "$no_prior"
assert_failure "restore with no backup removes the newly-written bad file" test -f "$no_prior"

rm -rf "$work_dir"

suite "caddy_write_caddyfile_safely — validation failure rolls back and does not touch the running config further"
work_dir="$(mktemp -d)"
target="$work_dir/Caddyfile"
printf 'ORIGINAL-WORKING-CONFIG\n' > "$target"

always_fail_validate() { return 1; }
caddy_write_caddyfile_safely "$target" false false "" "" always_fail_validate >/dev/null 2>&1
assert_eq "$(cat "$target")" "ORIGINAL-WORKING-CONFIG" \
    "on validation failure the previous Caddyfile is restored unchanged"

always_pass_validate() { return 0; }
caddy_write_caddyfile_safely "$target" false false "" "" always_pass_validate >/dev/null 2>&1
assert_contains "$(cat "$target")" "https_port" \
    "on validation success the new Caddyfile is installed"
assert_dir_exists "$work_dir/.backups" "a .backups directory is created alongside the config"

rm -rf "$work_dir"

tests_summary_and_exit
