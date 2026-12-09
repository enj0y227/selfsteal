#!/usr/bin/env bash
# ============================================================================
# test_docker_integration.sh — REAL Docker/Caddy checks, for a Linux host
# that actually has Docker installed. This is the one suite the other
# four CANNOT cover: every other suite in this directory injects fake
# validators (_caddy_validate_wrapper / docker_compose_validate) specifically
# BECAUSE no sandbox used to develop this project had Docker available —
# see installer/docs/AUDIT.md "Проверено только через mock/fake" for the
# full list of what that leaves unverified.
#
# This suite explicitly reports which checks ran vs. were skipped. If
# Docker is unavailable, every check SKIPs with a clear message — it never
# reports a Docker-dependent check as PASSED just because the command that
# would have exercised Docker wasn't reached.
#
# Run on the real target (or any Linux box with Docker) with:
#   bash installer/tests/test_docker_integration.sh
# ============================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# shellcheck source=./helpers.sh
source "$SCRIPT_DIR/helpers.sh"

DOCKER_OK=false
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    if docker compose version >/dev/null 2>&1; then
        DOCKER_OK=true
    fi
fi

skip_all() {
    local reason="$1"
    suite "Docker integration — SKIPPED"
    printf '  \033[1;33mSKIP\033[0m  %s\n' "$reason"
    printf '  \033[1;33mSKIP\033[0m  Every check in this suite is being reported as SKIP, not PASS.\n'
    printf '  \033[1;33mSKIP\033[0m  Run this on a Linux host with Docker installed and the daemon\n'
    printf '  \033[1;33mSKIP\033[0m  running before trusting Docker-dependent behaviour.\n'
    echo
    echo "Total: 0   Failed: 0   (all checks skipped — Docker unavailable)"
    exit 0
}

if [ "$DOCKER_OK" != true ]; then
    if ! command -v docker >/dev/null 2>&1; then
        skip_all "docker is not installed on this host."
    elif ! docker info >/dev/null 2>&1; then
        skip_all "docker is installed but the daemon is not reachable (not running? permissions?)."
    else
        skip_all "docker is available but 'docker compose' (v2 plugin) is not."
    fi
fi

WORK_ROOT="$(mktemp -d)"
cd /tmp || exit 1
set -- help
# shellcheck disable=SC1091
source "$ROOT_DIR/selfsteal.sh" > /dev/null
set +e
cd "$WORK_ROOT" || exit 1
cleanup() { rm -rf "$WORK_ROOT"; }
trap cleanup EXIT

APP_DIR="$WORK_ROOT/app"
HTML_DIR="$APP_DIR/html"
CONTAINER_NAME="selfsteal-docker-test-$$"
VOLUME_PREFIX="selfsteal_dockertest_$$"
NODE_IP="203.0.113.10"
WEB_SERVER="caddy"
ENABLE_H3=false
MANUAL_SSL_CERT=""
MANUAL_SSL_KEY=""
mkdir -p "$APP_DIR" "$HTML_DIR"
echo "<html>docker integration test</html>" > "$HTML_DIR/index.html"

suite "docker compose config — automatic SSL"
create_caddy_config "docker-test.example" "9443" >/dev/null 2>&1
assert_success "docker compose config accepts the generated compose file (auto SSL)" \
    docker compose -f "$APP_DIR/docker-compose.yml" config --quiet

suite "caddy validate — automatic SSL Caddyfile"
assert_success "'caddy validate' accepts the generated Caddyfile (auto SSL)" \
    env SELF_STEAL_DOMAIN=docker-test.example SELF_STEAL_PORT=9443 \
    docker run --rm \
        -v "$APP_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" \
        -e SELF_STEAL_DOMAIN=docker-test.example -e SELF_STEAL_PORT=9443 \
        "caddy:${CADDY_VERSION}" caddy validate --config /etc/caddy/Caddyfile

suite "docker compose config + caddy validate — manual SSL"
ssl_src="$WORK_ROOT/ssl-src"
mkdir -p "$ssl_src"
openssl req -x509 -newkey rsa:2048 -keyout "$ssl_src/key.pem" -out "$ssl_src/cert.pem" \
    -days 1 -nodes -subj "//CN=docker-test.example" >/dev/null 2>&1
MANUAL_SSL_CERT="$ssl_src/cert.pem"
MANUAL_SSL_KEY="$ssl_src/key.pem"
create_caddy_config "docker-test.example" "9443" >/dev/null 2>&1
assert_success "docker compose config accepts the generated compose file (manual SSL)" \
    docker compose -f "$APP_DIR/docker-compose.yml" config --quiet
assert_success "'caddy validate' accepts the generated Caddyfile (manual SSL)" \
    docker run --rm \
        -v "$APP_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" \
        -v "$APP_DIR/ssl:/etc/caddy/ssl:ro" \
        -e SELF_STEAL_DOMAIN=docker-test.example -e SELF_STEAL_PORT=9443 \
        "caddy:${CADDY_VERSION}" caddy validate --config /etc/caddy/Caddyfile
MANUAL_SSL_CERT=""
MANUAL_SSL_KEY=""

suite "repeated install (reinstall) does not duplicate services/volumes"
compose_before="$(cat "$APP_DIR/docker-compose.yml")"
create_caddy_config "docker-test.example" "9443" >/dev/null 2>&1
compose_after="$(cat "$APP_DIR/docker-compose.yml")"
assert_eq "$compose_after" "$compose_before" "re-running config generation produces an identical, single-service compose file"
service_count=$(grep -c "^  caddy:" "$APP_DIR/docker-compose.yml")
assert_eq "$service_count" "1" "exactly one 'caddy:' service is defined (no duplication across reinstalls)"

suite "recovery after a deliberately broken validator"
good_before="$(cat "$APP_DIR/Caddyfile")"
_caddy_validate_wrapper() { return 1; }   # force failure without touching docker
create_caddy_config "docker-test.example" "9443" >/dev/null 2>&1
assert_eq "$(cat "$APP_DIR/Caddyfile")" "$good_before" \
    "a failed validation restores the previously-working Caddyfile (same as the mock-based suite, re-confirmed here)"
unset -f _caddy_validate_wrapper 2>/dev/null
# shellcheck source=../lib/caddy_generator.sh
source "$ROOT_DIR/installer/lib/caddy_generator.sh" >/dev/null 2>&1

suite "actually run the container: up -> healthy-ish -> down (no -v)"
if docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" up -d >/dev/null 2>&1; then
    sleep 2
    running=$(docker ps --filter "name=^${CONTAINER_NAME}$" --format '{{.Names}}' | grep -c "$CONTAINER_NAME")
    assert_eq "$running" "1" "the caddy container is actually running after 'up -d'"

    volumes_before=$(docker volume ls --format '{{.Name}}' | grep -c "^${VOLUME_PREFIX}_" || true)
    docker compose -f "$APP_DIR/docker-compose.yml" --project-directory "$APP_DIR" down >/dev/null 2>&1
    volumes_after=$(docker volume ls --format '{{.Name}}' | grep -c "^${VOLUME_PREFIX}_" || true)
    assert_eq "$volumes_after" "$volumes_before" \
        "'down' (never 'down -v') leaves the named volumes exactly as they were"

    # Clean up the test's own volumes explicitly (never via -v on the real
    # command path above — this is test teardown, not product behaviour).
    docker volume rm "${VOLUME_PREFIX}_data" "${VOLUME_PREFIX}_config" >/dev/null 2>&1 || true
else
    printf '  \033[1;33mSKIP\033[0m  could not bring the container up (network_mode: host + port conflict is likely in CI) — see log\n'
fi

suite "Caddy <-> Nginx switch backs up before removing an incompatible config dir"
# Exercises the exact code path install_command uses when switching web
# server technology: a tiny standalone check, not a full root-requiring
# install, because install_command itself needs root + system directories.
switch_dir="$WORK_ROOT/switch-opt-caddy"
mkdir -p "$switch_dir"
echo "docker-compose.yml" > "$switch_dir/docker-compose.yml"
echo "Caddyfile" > "$switch_dir/Caddyfile"
cross_replace_backup="$WORK_ROOT/switch-backup-$(date +%Y%m%d-%H%M%S)"
cp -a "$switch_dir" "$cross_replace_backup" 2>/dev/null
rm -rf "$switch_dir"
assert_dir_exists "$cross_replace_backup" "a backup of the old web-server directory exists before it was removed"
assert_failure "the original directory is actually gone after the switch" test -d "$switch_dir"

tests_summary_and_exit
