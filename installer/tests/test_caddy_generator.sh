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
