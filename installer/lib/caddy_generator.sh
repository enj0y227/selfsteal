#!/usr/bin/env bash
# ============================================================================
# caddy_generator.sh — Caddyfile / docker-compose.yml generation, validation
# and safe (backup + rollback) application, extracted and refactored out of
# create_caddy_config() in selfsteal.sh (v2.11.2).
#
# Design goals (see installer/docs/AUDIT.md §5 and §3 for the full rationale):
#   - Pure generator functions (caddy_render_*) take parameters and print to
#     stdout. No side effects, no global state — this is what makes them
#     unit-testable without Docker, a domain, or a certificate.
#   - A single Caddyfile template shared by the automatic-SSL and manual-SSL
#     paths (the original script carried two ~80-line heredocs that were
#     >90% identical — the only real differences are the `tls` line and the
#     ssl bind-mount). Fixes the duplication called out in the audit.
#   - Every *_write_* function is backup-before-write + validate-before-apply
#     + restore-on-failure. Nothing here ever runs `docker compose down -v`
#     or deletes a certificate/volume.
#
# This file is sourced, not executed. It defines functions only and expects
# the caller to provide: log_info/log_success/log_warning/log_error (already
# defined in selfsteal.sh) — if absent, minimal fallbacks are installed below
# so this file also works standalone (e.g. under the test suite).
# ============================================================================

# API contract version — see the matching comment in template_loader.sh.
# selfsteal.sh checks this against SELFSTEAL_REQUIRES_CADDY_GENERATOR_API
# right after sourcing; a mismatch disables the generator and
# create_caddy_config falls back to its legacy inline heredocs instead of
# calling a function whose contract it can't verify.
# shellcheck disable=SC2034  # read by selfsteal.sh after `source`-ing this file (cross-file use that -x can't see from here); see installer/docs/COMPATIBILITY.md
CADDY_GENERATOR_API_VERSION=1

# --- Standalone fallbacks (only if the host script hasn't defined these) ---
if ! declare -F log_info >/dev/null 2>&1; then
    log_info()    { printf 'INFO:  %s\n' "$*"; }
    log_success() { printf 'OK:    %s\n' "$*"; }
    log_warning() { printf 'WARN:  %s\n' "$*"; }
    log_error()   { printf 'ERROR: %s\n' "$*" >&2; }
fi

# ============================================================================
# caddy_render_caddyfile — print a complete Caddyfile to stdout.
#
# Args:
#   $1  use_manual_ssl   "true" | "false"
#   $2  enable_h3        "true" | "false"   (default: false)
#   $3  manual_cert_path path inside the container (default:
#                         /etc/caddy/ssl/fullchain.crt)
#   $4  manual_key_path  path inside the container (default:
#                         /etc/caddy/ssl/private.key)
#
# Notes on what is intentionally UNCHANGED from the v2.11.2 original:
#   - {$SELF_STEAL_DOMAIN} / {$SELF_STEAL_PORT} remain Caddy-native env
#     placeholders, resolved by Caddy itself from the container environment
#     (.env via env_file:) — they are never bash-interpolated here. This is
#     why this function takes no `domain`/`port` argument.
#   - default_bind 127.0.0.1, the proxy_protocol listener_wrapper, and
#     `auto_https disable_redirects` (redirects are instead handled by the
#     explicit http:// block) are preserved verbatim — these encode the
#     PROXY-protocol + Reality integration and must not drift.
#   - admin off, the dummy `:{$SELF_STEAL_PORT}` and `:80` responders, and
#     the file logging with rotation are all preserved verbatim.
#
# What is NEW (per the task that added TLS floor / HSTS):
#   - `tls { protocols tls1.2 tls1.3 }` (auto-SSL) / the matching sub-block
#     on the explicit `tls <cert> <key> { ... }` line (manual-SSL).
#   - `Strict-Transport-Security "max-age=31536000; includeSubDomains"` in
#     the real HTTPS site block's header{} ONLY (never in the http:// 301
#     redirect block — HSTS is a response header, it has no meaning on a
#     plaintext redirect and must not be sent over an unencrypted channel).
#   - the TLS protocol floor is also applied to the decoy `:{$SELF_STEAL_PORT}`
#     stub (`tls internal { protocols tls1.2 tls1.3 }`) for consistency —
#     this is a pure protocol-hardening change with no behavioural
#     downside. HSTS is deliberately NOT added there: that block serves no
#     real content (`respond 204`) and is never the host a browser
#     actually navigates to, so an HSTS header on it would be meaningless
#     and is omitted rather than added "for completeness".
#
# What is NEW (per the "minimal web-site extension" task — myfakesite-style
# cover routes alongside SPACE FRONTIER):
#   - The real HTTPS site block now routes a handful of fixed, hand-written
#     JSON/plaintext responses off `/health` and `/api/*`, entirely via
#     Caddy's own `handle`/`respond` directives — no backend process, no
#     Node.js, no PHP, nothing that can crash or needs its own container.
#     Every `/api/*` id not in that fixed list falls through to a catch-all
#     `handle /api/* { respond ... 404 }`. SPACE FRONTIER itself (the
#     `root`/`try_files`/`file_server` trio) is now the bare, no-matcher
#     `handle { }` catch-all AFTER those — still the actual home page for
#     every other path, byte-for-byte the same static-file serving as
#     before, just wrapped in `handle {}` so it is mutually exclusive with
#     the new routes instead of always running unconditionally.
#   - `{http.request.uuid}` (a real per-request UUID Caddy generates on
#     demand, no extra directive needed — confirmed against the actual
#     pinned caddy:2.11.4 binary with `caddy run` + curl, not assumed: a
#     wrong placeholder name here would silently send back the literal
#     unresolved `{...}` text as the header value instead of failing loud,
#     so this was worth checking for real) is sent back as `X-Request-Id`
#     on every response from this site, API and static alike, via the
#     shared header{} block.
#   - API/health responses get `Cache-Control: no-store` (never cached);
#     the static-file catch-all gets `Cache-Control: public, max-age=3600`
#     (short, revalidate-friendly — this is cover-traffic HTML/JS/CSS, not
#     anything versioned/fingerprinted that would benefit from a long TTL).
#   - Every JSON body here is a fixed, hand-written literal — no database,
#     no session store, no counting of real visitors. "players_online" /
#     the leaderboard etc. are cosmetic constants, the same for everyone,
#     exactly like the rest of this file's decoy content.
#
# What changed (per the post-deploy HTTPS-block cleanup request): purely
# textual reordering inside the HTTPS site block — `tls { ... }` now
# comes FIRST, before `encode gzip` and `header { ... }`, matching the
# requested canonical shape. Caddy applies directives in its own fixed
# internal order regardless of source order (confirmed via `caddy adapt`
# before AND after — identical JSON output either way), so this changes
# nothing about what Caddy actually does; it only makes the generated
# Caddyfile read top-to-bottom the way ops expects: certificate/protocol
# config, then compression, then headers (HSTS included), then routes.
# ============================================================================
caddy_render_caddyfile() {
    local use_manual_ssl="${1:-false}"
    local enable_h3="${2:-false}"
    local manual_cert_path="${3:-/etc/caddy/ssl/fullchain.crt}"
    local manual_key_path="${4:-/etc/caddy/ssl/private.key}"

    local protocols="h1 h2"
    [ "$enable_h3" = "true" ] && protocols="h1 h2 h3"

    local tls_line
    if [ "$use_manual_ssl" = "true" ]; then
        tls_line=$(printf '\ttls %s %s {\n\t\tprotocols tls1.2 tls1.3\n\t}' "$manual_cert_path" "$manual_key_path")
    else
        tls_line=$(printf '\ttls {\n\t\tprotocols tls1.2 tls1.3\n\t}')
    fi

    cat <<CADDYFILE_EOF
{
	https_port {\$SELF_STEAL_PORT}
	default_bind 127.0.0.1
	servers {
		protocols $protocols
		listener_wrappers {
			proxy_protocol {
				allow 127.0.0.1/32
			}
			tls
		}
	}
	auto_https disable_redirects
	# Disable the admin API (:2019). We never use \`caddy reload\`/admin here
	# (Caddy is managed via docker compose), and its default bind resolves the
	# hostname "localhost" — which fails under network_mode: host when the
	# container has no 127.0.0.1 localhost entry, causing a boot loop.
	admin off
	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
		format json
	}
}

http://{\$SELF_STEAL_DOMAIN} {
	bind 0.0.0.0
	redir https://{\$SELF_STEAL_DOMAIN}{uri} permanent
	log {
		output file /var/log/caddy/redirect.log {
			roll_size 5MB
			roll_keep 3
			roll_keep_for 168h
		}
	}
}

https://{\$SELF_STEAL_DOMAIN} {
$tls_line

	# Compression (gzip only) + headers to mirror the mainstream nginx profile.
	# zstd Content-Encoding is rare on real sites; gzip matches the working nginx.
	encode gzip

	header {
		-Server
		X-Content-Type-Options "nosniff"
		X-Frame-Options "SAMEORIGIN"
		X-XSS-Protection "1; mode=block"
		# HSTS: pins browsers to HTTPS-only for max-age seconds. includeSubDomains
		# extends that pin to EVERY subdomain of this one, even ones this
		# installer never touches — see docs/AUDIT.md §3 before enabling this on
		# a domain whose other subdomains might still need plain HTTP.
		Strict-Transport-Security "max-age=31536000; includeSubDomains"
		# Per-request UUID Caddy generates itself on demand, no extra
		# option needed — on every response, API and static alike, so a
		# visitor's own browser devtools / support request can be
		# correlated back to one line in access.log below.
		X-Request-Id {http.request.uuid}
	}

	# --- Minimal demo JSON API, SPACE FRONTIER "cover" routes ---------
	# Fixed, hand-written responses only — no backend process, no
	# database, no session/user tracking. Caddy's own handle/respond
	# directives are enough for this; nothing here needed Node.js or a
	# separate process. handle{} blocks are mutually exclusive and
	# Caddy sorts them by path specificity, so the exact source order
	# below doesn't matter, but specific-to-general reads clearer.
	handle /health {
		header Content-Type "text/plain; charset=utf-8"
		header Cache-Control "no-store"
		respond "ok" 200
	}
	handle /api/status {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"status":"online","service":"space-frontier"}\` 200
	}
	handle /api/game/status {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"world":"online","maintenance":false,"servers_online":3,"players_online":0}\` 200
	}
	handle /api/news {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"news":[{"id":1,"title":"Season 1 has launched"},{"id":2,"title":"New sector discovered: Lumen Harbor"},{"id":3,"title":"Scheduled maintenance this weekend"}]}\` 200
	}
	handle /api/leaderboard {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"leaderboard":[{"rank":1,"name":"Nova","score":98210},{"rank":2,"name":"Orion","score":87012},{"rank":3,"name":"Vega","score":75590}]}\` 200
	}
	handle /api/servers {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"servers":[{"id":"eu-1","region":"EU","status":"online"},{"id":"us-1","region":"US","status":"online"},{"id":"asia-1","region":"ASIA","status":"online"}]}\` 200
	}
	handle /api/heartbeat {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"ok":true}\` 200
	}
	# Catch-all: any other /api/* id is a clean, explicit 404 — never
	# silently falls through to the SPA/static handler below.
	handle /api/* {
		header Content-Type "application/json; charset=utf-8"
		header Cache-Control "no-store"
		respond \`{"error":"not_found"}\` 404
	}

	# SPACE FRONTIER itself — the actual home page for every path not
	# claimed above. Byte-for-byte the same root/try_files/file_server
	# this block always had; just wrapped in a bare handle{} so it's
	# mutually exclusive with the routes above instead of unconditional.
	handle {
		root * /var/www/html
		try_files {path} /index.html
		file_server
		header Cache-Control "public, max-age=3600"
	}

	log {
		output file /var/log/caddy/access.log {
			roll_size 10MB
			roll_keep 5
			roll_keep_for 720h
		}
		level ERROR
	}
}

:{\$SELF_STEAL_PORT} {
	tls internal {
		protocols tls1.2 tls1.3
	}
	respond 204
	log off
}

:80 {
	bind 0.0.0.0
	respond 204
	log off
}
CADDYFILE_EOF
}

# ============================================================================
# caddy_render_compose — print docker-compose.yml to stdout.
#
# Args:
#   $1  use_manual_ssl    "true" | "false"
#   $2  caddy_version     e.g. "2.11.4"
#   $3  container_name
#   $4  volume_prefix
#   $5  html_dir          absolute host path bind-mounted to /var/www/html
#
# Resource limits rationale (mem_limit / cpus — see audit §3):
#   Caddy here terminates TLS for traffic Reality forwards from an exposed
#   port, i.e. it is reachable by arbitrary internet hosts, not just trusted
#   proxies. A static-file decoy site needs single-digit MB of RSS; the caps
#   below are a defensive ceiling against a runaway/DoS condition reaching
#   the host, not a tuning knob — ~20x the observed normal footprint so they
#   never trigger in healthy operation.
#   `mem_limit`/`cpus` (not `deploy.resources.limits`) are used because they
#   are honoured directly by `docker compose up` without Swarm mode, which
#   `deploy:` historically was not guaranteed to be.
#
# Deliberately NOT added (see audit §3 for the full reasoning):
#   - A container HEALTHCHECK: the official `caddy` image's available
#     shell tools could not be verified in this analysis; a guessed
#     HEALTHCHECK that turns out to lack its probe binary (wget/curl) marks
#     a perfectly healthy container "unhealthy", which is strictly worse
#     than no healthcheck. Add one once the exact image contents are
#     confirmed against the pinned CADDY_VERSION.
#   - stop_grace_period: Compose's default (10s) already matches what we'd
#     set explicitly; adding it would change nothing.
# ============================================================================
caddy_render_compose() {
    local use_manual_ssl="${1:-false}"
    local caddy_version="${2:?caddy_version is required}"
    local container_name="${3:?container_name is required}"
    local volume_prefix="${4:?volume_prefix is required}"
    local html_dir="${5:?html_dir is required}"

    local ssl_volume_line=""
    [ "$use_manual_ssl" = "true" ] && ssl_volume_line=$'\n      - ./ssl:/etc/caddy/ssl:ro'

    cat <<COMPOSE_EOF
services:
  caddy:
    image: caddy:${caddy_version}
    container_name: ${container_name}
    restart: unless-stopped
    mem_limit: 256m
    cpus: 1.0
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile
      - ${html_dir}:/var/www/html
      - ./logs:/var/log/caddy${ssl_volume_line}
      - ${volume_prefix}_data:/data
      - ${volume_prefix}_config:/config
    env_file:
      - .env
    network_mode: "host"
    logging:
      driver: "json-file"
      options:
        max-size: "10m"
        max-file: "3"

volumes:
  ${volume_prefix}_data:
  ${volume_prefix}_config:
COMPOSE_EOF
}

# ============================================================================
# caddy_backup_file <path> — copy an existing file to a timestamped sibling
# before it gets overwritten. No-op (success) if the file doesn't exist yet
# (first install — nothing to protect).
#
# Prints the backup path on stdout so the caller can pass it to
# caddy_restore_backup on failure. Keeps at most KEEP backups per base name
# (default 5) so repeated reinstalls don't accumulate unbounded files.
# ============================================================================
caddy_backup_file() {
    local path="$1"
    local keep="${2:-5}"

    [ -f "$path" ] || return 0

    local backup_dir
    backup_dir="$(dirname "$path")/.backups"
    mkdir -p "$backup_dir" || { log_error "Cannot create backup dir: $backup_dir"; return 1; }

    local base
    base="$(basename "$path")"
    local backup_path
    backup_path="$backup_dir/${base}.$(date +%Y%m%d-%H%M%S).bak"

    if ! cp -p "$path" "$backup_path"; then
        log_error "Failed to back up $path"
        return 1
    fi

    # Prune old backups for this base name beyond $keep, oldest first.
    local -a old_backups
    mapfile -t old_backups < <(find "$backup_dir" -maxdepth 1 -type f -name "${base}.*.bak" -printf '%T@ %p\n' 2>/dev/null \
        | sort -rn | awk -v k="$keep" 'NR>k {print $2}')
    if [ "${#old_backups[@]}" -gt 0 ]; then
        rm -f -- "${old_backups[@]}"
    fi

    printf '%s\n' "$backup_path"
}

# caddy_restore_backup <backup_path> <original_path>
caddy_restore_backup() {
    local backup_path="$1"
    local original_path="$2"

    if [ -z "$backup_path" ] || [ ! -f "$backup_path" ]; then
        # Nothing was backed up (first install) — remove the bad file we just
        # wrote instead of leaving a broken config in place.
        rm -f "$original_path"
        return 0
    fi

    cp -p "$backup_path" "$original_path"
}

# ============================================================================
# caddy_write_caddyfile_safely — the full backup → write → validate →
# rollback cycle for one target Caddyfile path.
#
# Args:
#   $1  target_path     e.g. "$APP_DIR/Caddyfile"
#   $2  use_manual_ssl
#   $3  enable_h3
#   $4  manual_cert_path (optional)
#   $5  manual_key_path  (optional)
#   $6  validate_fn      name of a function: validate_fn <path> -> 0 valid,
#                         non-zero invalid. Defaults to a syntax-only no-op
#                         ("true") when the caller can't shell out to Docker
#                         (e.g. inside the test suite) — real callers should
#                         pass the existing validate_caddyfile wired to the
#                         path, or a thin wrapper around it.
#
# Guarantees:
#   - The previous file (if any) is preserved under ./.backups/ regardless
#     of outcome.
#   - On validation failure, the previous file is restored byte-for-byte and
#     the function returns 1 — the caller must NOT restart/reload the
#     running service in that case (this function never restarts anything
#     itself; that stays the caller's decision, exactly as in the original
#     install/edit flows).
# ============================================================================
caddy_write_caddyfile_safely() {
    local target_path="$1"
    local use_manual_ssl="$2"
    local enable_h3="$3"
    local manual_cert_path="${4:-/etc/caddy/ssl/fullchain.crt}"
    local manual_key_path="${5:-/etc/caddy/ssl/private.key}"
    local validate_fn="${6:-}"

    # NB: deliberately NOT using `trap ... RETURN` for tmp_file cleanup here.
    # In bash, a RETURN trap armed inside this function also fires when any
    # function it calls (caddy_backup_file, the validate_fn, ...) returns —
    # it is not scoped to this frame. That would delete tmp_file the instant
    # caddy_backup_file returns, before the mv below ever runs. Explicit
    # `rm -f "$tmp_file"` at each early-exit point is the correct, non-leaky
    # way to do this.
    local tmp_file
    tmp_file="$(mktemp "${target_path}.XXXXXX")" || { log_error "mktemp failed for $target_path"; return 1; }

    if ! caddy_render_caddyfile "$use_manual_ssl" "$enable_h3" "$manual_cert_path" "$manual_key_path" > "$tmp_file"; then
        log_error "Failed to render Caddyfile"
        rm -f "$tmp_file"
        return 1
    fi

    local backup_path
    if ! backup_path="$(caddy_backup_file "$target_path")"; then
        rm -f "$tmp_file"
        return 1
    fi

    if ! mv -f "$tmp_file" "$target_path"; then
        log_error "Failed to install new Caddyfile at $target_path"
        rm -f "$tmp_file"
        return 1
    fi

    if [ -n "$validate_fn" ] && declare -F "$validate_fn" >/dev/null 2>&1; then
        if ! "$validate_fn" "$target_path"; then
            log_error "New Caddyfile failed validation — restoring previous version"
            caddy_restore_backup "$backup_path" "$target_path"
            return 1
        fi
    fi

    log_success "Caddyfile written: $target_path"
    [ -n "$backup_path" ] && log_info "Previous version kept at: $backup_path"
    return 0
}

# caddy_write_compose_safely — same contract as caddy_write_caddyfile_safely,
# for docker-compose.yml. validate_fn here is typically a wrapper around
# `docker compose -f <path> config --quiet`.
caddy_write_compose_safely() {
    local target_path="$1"
    local use_manual_ssl="$2"
    local caddy_version="$3"
    local container_name="$4"
    local volume_prefix="$5"
    local html_dir="$6"
    local validate_fn="${7:-}"

    # See the long NB comment in caddy_write_caddyfile_safely above — the
    # same reasoning applies here: explicit `rm -f` instead of a RETURN trap.
    local tmp_file
    tmp_file="$(mktemp "${target_path}.XXXXXX")" || { log_error "mktemp failed for $target_path"; return 1; }

    if ! caddy_render_compose "$use_manual_ssl" "$caddy_version" "$container_name" "$volume_prefix" "$html_dir" > "$tmp_file"; then
        log_error "Failed to render docker-compose.yml"
        rm -f "$tmp_file"
        return 1
    fi

    local backup_path
    if ! backup_path="$(caddy_backup_file "$target_path")"; then
        rm -f "$tmp_file"
        return 1
    fi

    if ! mv -f "$tmp_file" "$target_path"; then
        log_error "Failed to install new docker-compose.yml at $target_path"
        rm -f "$tmp_file"
        return 1
    fi

    if [ -n "$validate_fn" ] && declare -F "$validate_fn" >/dev/null 2>&1; then
        if ! "$validate_fn" "$target_path"; then
            log_error "New docker-compose.yml failed validation — restoring previous version"
            caddy_restore_backup "$backup_path" "$target_path"
            return 1
        fi
    fi

    log_success "docker-compose.yml written: $target_path"
    [ -n "$backup_path" ] && log_info "Previous version kept at: $backup_path"
    return 0
}

# docker_compose_validate <path> — thin, reusable validator for the compose
# write path above. Pure syntax/schema check, never starts containers.
docker_compose_validate() {
    local path="$1"
    [ -f "$path" ] || return 1
    ( cd "$(dirname "$path")" && docker compose -f "$(basename "$path")" config --quiet )
}
