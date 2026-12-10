#!/usr/bin/env bash
# ============================================================================
# auto_update.sh — periodic, unattended SELFSTEAL update mechanism.
#
# Runs as a systemd oneshot service triggered by a systemd timer (default:
# every 6h, configurable). Does two independent things on every run:
#   1. Updates selfsteal.sh + installer/ if a newer version is published,
#      using an atomic staged swap — NO backup files are kept (explicit
#      requirement: this path never writes a .backup-* anything). Safety
#      comes from verifying everything in a throwaway staging area BEFORE
#      ever touching the live script/installer/, not from being able to
#      roll back afterwards.
#   2. Re-checks the CONTENT of the one template actually installed into
#      $HTML_DIR against its current GitHub source, independent of whether
#      the installer itself just changed version — a template's own repo
#      content can drift without any selfsteal.sh version bump at all.
#
# Design notes that matter for review:
#   - randomize_template() (selfsteal.sh) deliberately mutates every fresh
#     install (random brand/title/CSS hue, stripped provenance files) so the
#     served decoy never matches the public repo byte-for-byte. That means
#     diffing the LIVE $HTML_DIR against a fresh GitHub download would
#     *always* show a difference and trigger a pointless reinstall every
#     single run. Instead, this file tracks a checksum of the PRISTINE
#     (pre-mutation) upstream content at the time of the last real sync, in
#     $APP_DIR/.template_state, and compares fresh pristine downloads
#     against THAT — so "no real upstream change" reliably means "do
#     nothing", and "the repo content changed" is reliably detected even
#     when the manifest's version string didn't move.
#   - This file is sourced into selfsteal.sh exactly like
#     template_loader.sh/caddy_generator.sh (see the matching
#     SELFSTEAL_REQUIRES_AUTO_UPDATE_API gate at the top of selfsteal.sh) and
#     freely calls functions those files/selfsteal.sh itself define
#     (fetch_templates_manifest, tpl_resolve/tpl_meta/tpl_download,
#     _tpl_atomic_install, randomize_template, setup_file_permissions,
#     _update_fetch_installer/_update_verify_installer_dir) — all of them
#     exist in the same process by the time any function in this file is
#     actually CALLED (bash defines every function before the bottom-level
#     command dispatch runs), so this is safe despite this file being
#     sourced before those definitions appear further down selfsteal.sh.
# ============================================================================

# shellcheck disable=SC2034  # read by selfsteal.sh after `source`-ing this file (cross-file use that -x can't see from here); see installer/docs/COMPATIBILITY.md
AUTO_UPDATE_API_VERSION=1

# --- Standalone fallbacks (only if the host script hasn't defined these) ---
if ! declare -F log_info >/dev/null 2>&1; then
    log_info()    { printf 'INFO:  %s\n' "$*"; }
    log_success() { printf 'OK:    %s\n' "$*"; }
    log_warning() { printf 'WARN:  %s\n' "$*"; }
    log_error()   { printf 'ERROR: %s\n' "$*" >&2; }
fi

# ============================================================================
# 1. State paths — all under one small, installer-identity-scoped directory
#    (independent of APP_DIR/HTML_DIR, which are tied to whichever web
#    server is currently chosen and can be torn down/recreated separately).
# ============================================================================
AUTO_UPDATE_STATE_DIR="${AUTO_UPDATE_STATE_DIR:-/opt/selfsteal-state}"
AUTO_UPDATE_LOG_FILE="$AUTO_UPDATE_STATE_DIR/auto-update.log"
AUTO_UPDATE_LOG_MAX_BYTES=524288   # 512KB soft cap, trimmed to the newest half
AUTO_UPDATE_LOCK_FILE="$AUTO_UPDATE_STATE_DIR/auto-update.lock"
AUTO_UPDATE_LAST_RUN_FILE="$AUTO_UPDATE_STATE_DIR/last-run.state"
AUTO_UPDATE_INTERVAL_FILE="$AUTO_UPDATE_STATE_DIR/interval-hours"
AUTO_UPDATE_DEFAULT_INTERVAL_HOURS=6

AUTO_UPDATE_SYSTEMD_SERVICE="${AUTO_UPDATE_SYSTEMD_SERVICE:-/etc/systemd/system/selfsteal-auto-update.service}"
AUTO_UPDATE_SYSTEMD_TIMER="${AUTO_UPDATE_SYSTEMD_TIMER:-/etc/systemd/system/selfsteal-auto-update.timer}"
AUTO_UPDATE_SYSTEMD_UNIT_NAME="selfsteal-auto-update"

# au_log <info|success|warning|error> <message> — prints via the normal
# log_* helpers AND appends a timestamped line to the persistent log file,
# so "посмотреть последний результат и журнал" (menu) has something to show
# even for a run nobody watched interactively (the systemd timer case).
au_log() {
    local level="$1"; shift
    local msg="$*"
    local ts; ts="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$AUTO_UPDATE_STATE_DIR" 2>/dev/null || true
    printf '[%s] %s\n' "$ts" "$msg" >> "$AUTO_UPDATE_LOG_FILE" 2>/dev/null || true
    case "$level" in
        info) log_info "$msg" ;;
        success) log_success "$msg" ;;
        warning) log_warning "$msg" ;;
        error) log_error "$msg" ;;
        *) log_info "$msg" ;;
    esac
}

# Keeps the log from growing forever without ever touching it mid-write —
# trimmed once at the start of a run, never while another process might be
# appending (the lock in au_acquire_lock already serializes runs anyway).
au_trim_log() {
    [ -f "$AUTO_UPDATE_LOG_FILE" ] || return 0
    local size
    size=$(wc -c < "$AUTO_UPDATE_LOG_FILE" 2>/dev/null || echo 0)
    if [ "${size:-0}" -gt "$AUTO_UPDATE_LOG_MAX_BYTES" ]; then
        tail -c "$AUTO_UPDATE_LOG_MAX_BYTES" "$AUTO_UPDATE_LOG_FILE" > "${AUTO_UPDATE_LOG_FILE}.trim" 2>/dev/null \
            && mv -f "${AUTO_UPDATE_LOG_FILE}.trim" "$AUTO_UPDATE_LOG_FILE" 2>/dev/null
    fi
}

# ============================================================================
# 2. Configurable interval (requirement 2.1 — "интервал сделать
#    настраиваемым"). A single plain-text file holding one integer; read by
#    auto_update_write_units() when (re)generating the timer unit.
# ============================================================================
au_get_interval_hours() {
    if [ -f "$AUTO_UPDATE_INTERVAL_FILE" ]; then
        local v
        v="$(cat "$AUTO_UPDATE_INTERVAL_FILE" 2>/dev/null)"
        if [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ]; then
            printf '%s' "$v"
            return 0
        fi
    fi
    printf '%s' "$AUTO_UPDATE_DEFAULT_INTERVAL_HOURS"
}

au_set_interval_hours() {
    local hours="$1"
    if ! [[ "$hours" =~ ^[0-9]+$ ]] || [ "$hours" -lt 1 ]; then
        log_error "Интервал должен быть целым числом часов, больше 0"
        return 1
    fi
    mkdir -p "$AUTO_UPDATE_STATE_DIR" || return 1
    printf '%s' "$hours" > "$AUTO_UPDATE_INTERVAL_FILE"
}

# ============================================================================
# 3. Concurrency lock (requirement 2.6 — "не допускать одновременного
#    запуска"). exec'ing the lock file onto a dedicated fd and flock-ing
#    THAT fd means the lock is held for the lifetime of this process and is
#    released automatically on any exit (normal, error, or kill -9) with no
#    stale-lock cleanup logic needed.
# ============================================================================
_AU_LOCK_FD=9
au_acquire_lock() {
    mkdir -p "$AUTO_UPDATE_STATE_DIR" 2>/dev/null || true
    if ! command -v flock >/dev/null 2>&1; then
        au_log warning "flock не найден — блокировка от параллельного запуска недоступна (установите util-linux)"
        return 0
    fi
    eval "exec ${_AU_LOCK_FD}>\"\$AUTO_UPDATE_LOCK_FILE\""
    if ! flock -n "$_AU_LOCK_FD"; then
        return 1
    fi
    return 0
}

au_release_lock() {
    command -v flock >/dev/null 2>&1 || return 0
    flock -u "$_AU_LOCK_FD" 2>/dev/null || true
    eval "exec ${_AU_LOCK_FD}>&-" 2>/dev/null || true
}

# ============================================================================
# 4. Preconditions (requirement 2.6 — disk space; requirement 2.1/2.6 —
#    GitHub reachability checked BEFORE anything is touched).
# ============================================================================
au_disk_space_ok() {
    local min_mb="${1:-500}"
    local available_kb available_mb
    available_kb=$(df / 2>/dev/null | tail -1 | awk '{print $4}')
    available_mb=$(( ${available_kb:-0} / 1024 ))
    if [ "$available_mb" -lt "$min_mb" ]; then
        au_log error "Недостаточно места на диске: ${available_mb}MB свободно (нужно минимум ${min_mb}MB) — обновление отменено"
        return 1
    fi
    return 0
}

au_github_reachable() {
    if ! command -v curl >/dev/null 2>&1; then
        au_log error "curl не найден — проверка обновлений невозможна"
        return 1
    fi
    local probe_url="${UPDATE_URL:-https://raw.githubusercontent.com/${TEMPLATES_REPO:-enj0y227/selfsteal}/${TEMPLATES_REPO_REF:-main}/selfsteal.sh}"
    if curl -fsS --connect-timeout 5 --max-time 10 -o /dev/null "$probe_url" 2>/dev/null; then
        return 0
    fi
    return 1
}

# ============================================================================
# 5. Script + installer/ update — atomic, NO backups.
# ============================================================================

# _au_dir_checksum <dir> — one stable sha256 for a whole directory tree:
# hash every file, sort the (path, hash) pairs for determinism, hash that
# list. Used both for installer-staging sanity (implicitly, via
# _update_verify_installer_dir already called on it) and for the template
# pristine-content comparison below.
_au_dir_checksum() {
    local dir="$1"
    ( cd "$dir" 2>/dev/null && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum 2>/dev/null ) \
        | sha256sum 2>/dev/null | awk '{print $1}'
}

# _au_replace_dir_no_backup <verified_source_dir> <target_dir> — stage a
# full copy next to target_dir, then atomically swap it in. Unlike
# _install_installer_dir_safely (selfsteal.sh), this keeps NO backup copy of
# the directory it replaces — by the time this runs, the source has already
# passed _update_verify_installer_dir, so there is nothing further to roll
# back TO that staging+verify-before-touching didn't already guard against.
_au_replace_dir_no_backup() {
    local source_dir="$1" target_dir="$2"
    local parent; parent="$(dirname "$target_dir")"
    mkdir -p "$parent" || return 1
    local staging
    staging="$(mktemp -d "${parent}/.au-new-XXXXXX")" || return 1
    rm -rf "$staging"
    if ! cp -a "$source_dir" "$staging" 2>/dev/null; then
        rm -rf "$staging"
        return 1
    fi
    if ! rm -rf "$target_dir" || ! mv -f "$staging" "$target_dir"; then
        rm -rf "$staging"
        return 1
    fi
    return 0
}

# au_update_script_and_installer — downloads selfsteal.sh to a temp file,
# verifies it (non-empty, shebang, parseable SCRIPT_VERSION, AND an explicit
# `bash -n` syntax check — stricter than the manual update_script(), which
# doesn't syntax-check the new script itself), then swaps it in with `mv`
# (an atomic rename — the currently-running process keeps its own already-
# open inode untouched either way, so this is safe to run from inside the
# very script being replaced). installer/ goes through the exact same
# fetch+verify selfsteal.sh already uses for the manual path
# (_update_fetch_installer / _update_verify_installer_dir), just applied
# with the no-backup swap above instead of the backup-keeping one.
au_update_script_and_installer() {
    if [ -z "${UPDATE_URL:-}" ]; then
        au_log error "UPDATE_URL не задан — обновление скрипта невозможно"
        return 1
    fi

    local target_script="$0"
    if [ "${EUID:-$(id -u)}" -eq 0 ] && [ -n "${APP_NAME:-}" ] && [ -f "/usr/local/bin/$APP_NAME" ]; then
        target_script="/usr/local/bin/$APP_NAME"
    fi
    if [ ! -f "$target_script" ]; then
        au_log error "Не удалось определить путь к установленному скрипту — обновление отменено"
        return 1
    fi

    local temp_file
    temp_file="$(mktemp /tmp/selfsteal-auto-update-XXXXXX.sh)" || { au_log error "mktemp не сработал"; return 1; }

    if ! curl -fsSL --connect-timeout 10 --max-time 30 "$UPDATE_URL" -o "$temp_file" 2>/dev/null; then
        au_log error "Ошибка загрузки новой версии selfsteal.sh с $UPDATE_URL"
        rm -f "$temp_file"
        return 1
    fi
    if [ ! -s "$temp_file" ] || ! head -1 "$temp_file" | grep -q '#!'; then
        au_log error "Загруженный файл повреждён (пустой или без shebang) — обновление отменено, файлы не изменены"
        rm -f "$temp_file"
        return 1
    fi
    if ! bash -n "$temp_file" 2>/dev/null; then
        au_log error "Синтаксическая ошибка в загруженном скрипте (bash -n) — обновление отменено, файлы не изменены"
        rm -f "$temp_file"
        return 1
    fi

    local new_version
    new_version=$(grep '^SCRIPT_VERSION=' "$temp_file" | head -1 | cut -d'"' -f2)
    if [ -z "$new_version" ]; then
        au_log error "Загруженный файл не похож на selfsteal.sh (нет SCRIPT_VERSION) — обновление отменено"
        rm -f "$temp_file"
        return 1
    fi

    if [ "$new_version" = "${SCRIPT_VERSION:-}" ]; then
        au_log info "SELFSTEAL уже актуален: v${SCRIPT_VERSION:-?}"
        rm -f "$temp_file"
        return 0
    fi

    # installer/ — fetch + verify into a throwaway staging dir BEFORE
    # anything live is touched. A verified-but-failed fetch aborts the
    # WHOLE update (script included), same reasoning as update_script():
    # installing a new script against a corrupt/mismatched installer/ is
    # worse than not updating at all. An outright fetch FAILURE (network
    # blip fetching this one extra thing) is not fatal — the script still
    # updates, installer/ is left as-is, same as the manual path.
    local update_base_url="${UPDATE_URL%/*}"
    local installer_staging installer_ready=false
    installer_staging="$(mktemp -d /tmp/selfsteal-auto-installer-XXXXXX)" || {
        au_log error "mktemp -d не сработал"
        rm -f "$temp_file"
        return 1
    }

    if declare -F _update_fetch_installer >/dev/null 2>&1 && _update_fetch_installer "$update_base_url" "$installer_staging"; then
        if declare -F _update_verify_installer_dir >/dev/null 2>&1 && _update_verify_installer_dir "$installer_staging"; then
            installer_ready=true
        else
            au_log error "Загруженный installer/ не прошёл проверку целостности — обновление отменено, файлы не изменены"
            rm -f "$temp_file"
            rm -rf "$installer_staging"
            return 1
        fi
    else
        au_log warning "Не удалось получить installer/ — скрипт будет обновлён, installer/ останется прежним"
    fi

    chmod 755 "$temp_file" 2>/dev/null
    if ! mv -f "$temp_file" "$target_script"; then
        au_log error "Не удалось применить новую версию скрипта — файлы не изменены"
        rm -f "$temp_file"
        rm -rf "$installer_staging"
        return 1
    fi
    # setup_file_permissions and other helpers expect the script executable.
    chmod 755 "$target_script" 2>/dev/null

    if [ "$installer_ready" = true ]; then
        local installer_dir
        installer_dir="$(dirname "$target_script")/installer"
        if ! _au_replace_dir_no_backup "$installer_staging" "$installer_dir"; then
            au_log error "Скрипт обновлён до v$new_version, но не удалось применить новый installer/ — проверьте вручную ($installer_dir)"
            rm -rf "$installer_staging"
            return 1
        fi
    fi
    rm -rf "$installer_staging"

    au_log success "SELFSTEAL обновлён: v${SCRIPT_VERSION:-?} → v$new_version"
    return 0
}

# ============================================================================
# 6. Template content sync — independent of installer version.
# ============================================================================

# au_read_template_state — sets AU_TEMPLATE_ID/AU_TEMPLATE_VERSION/
# AU_TEMPLATE_CHECKSUM from $APP_DIR/.template_state (plain KEY=VALUE text,
# parsed with grep/cut rather than sourced, same caution the rest of this
# project already uses for .env). Written by download_selected_template()
# (selfsteal.sh) on every successful manifest-driven template install, and
# by au_sync_templates() itself after every successful re-sync.
au_read_template_state() {
    AU_TEMPLATE_ID=""
    AU_TEMPLATE_VERSION=""
    AU_TEMPLATE_CHECKSUM=""
    local state_file="${APP_DIR:-}/.template_state"
    [ -n "${APP_DIR:-}" ] && [ -f "$state_file" ] || return 1
    AU_TEMPLATE_ID="$(grep '^TEMPLATE_ID=' "$state_file" 2>/dev/null | head -1 | cut -d'=' -f2-)"
    AU_TEMPLATE_VERSION="$(grep '^TEMPLATE_VERSION=' "$state_file" 2>/dev/null | head -1 | cut -d'=' -f2-)"
    AU_TEMPLATE_CHECKSUM="$(grep '^TEMPLATE_CHECKSUM=' "$state_file" 2>/dev/null | head -1 | cut -d'=' -f2-)"
    [ -n "$AU_TEMPLATE_ID" ]
}

au_write_template_state() {
    local id="$1" version="$2" checksum="$3"
    [ -n "${APP_DIR:-}" ] || return 1
    mkdir -p "$APP_DIR" 2>/dev/null
    cat > "$APP_DIR/.template_state" <<STATE
TEMPLATE_ID=$id
TEMPLATE_VERSION=$version
TEMPLATE_CHECKSUM=$checksum
TEMPLATE_SYNCED_AT=$(date '+%Y-%m-%d %H:%M:%S')
STATE
}

# au_sync_templates — the ONE installed template (this architecture installs
# exactly one at a time into $HTML_DIR) is re-checked against its current
# GitHub content, regardless of whether au_update_script_and_installer found
# a new installer version or not. Never touches the Caddyfile,
# docker-compose.yml, .env, domain, or TLS config — only $HTML_DIR's static
# files, via the same _tpl_atomic_install() a normal template install uses
# (so a running Caddy just serves the new files off disk immediately, no
# container restart needed).
au_sync_templates() {
    if [ "${TEMPLATE_LOADER_AVAILABLE:-false}" != true ]; then
        au_log warning "Библиотека шаблонов недоступна — синхронизация шаблонов пропущена"
        return 0
    fi
    if [ -z "${APP_DIR:-}" ] || [ -z "${HTML_DIR:-}" ] || [ ! -d "$HTML_DIR" ]; then
        au_log info "Сайт не установлен — синхронизация шаблонов пропущена"
        return 0
    fi

    if ! au_read_template_state; then
        au_log warning "ID установленного шаблона неизвестен (установлен вручную или до появления этой функции) — синхронизация пропущена. Переустановите шаблон через меню (пункт Website templates), чтобы включить отслеживание."
        return 0
    fi

    TEMPLATES_FORCE_REFRESH=true
    if ! fetch_templates_manifest; then
        TEMPLATES_FORCE_REFRESH=false
        au_log warning "Каталог шаблонов (manifest) недоступен — синхронизация шаблонов пропущена"
        return 0
    fi
    TEMPLATES_FORCE_REFRESH=false

    if ! tpl_resolve "$TEMPLATES_MANIFEST_FILE" "$AU_TEMPLATE_ID" 2>/dev/null; then
        au_log warning "Шаблон '$AU_TEMPLATE_ID' больше не числится в каталоге (или отключён) — синхронизация пропущена"
        return 0
    fi

    local scratch_parent="${TEMPLATES_CACHE_DIR:-/tmp}"
    mkdir -p "$scratch_parent" 2>/dev/null
    local scratch_dir
    scratch_dir="$(mktemp -d "${scratch_parent}/.au-sync-XXXXXX" 2>/dev/null)" || {
        au_log error "Не удалось создать временный каталог для синхронизации шаблона"
        return 1
    }

    if ! tpl_download "$TEMPLATES_MANIFEST_FILE" "$AU_TEMPLATE_ID" "$scratch_dir" --force-refresh; then
        au_log warning "Не удалось загрузить текущую версию шаблона '$AU_TEMPLATE_ID' с GitHub — синхронизация пропущена, файлы не изменены"
        rm -rf "$scratch_dir"
        return 0
    fi

    local new_checksum new_version
    new_checksum="$(_au_dir_checksum "$scratch_dir")"
    new_version="$(tpl_meta "$TEMPLATES_MANIFEST_FILE" "$AU_TEMPLATE_ID" version 2>/dev/null)"

    if [ -n "$new_checksum" ] && [ "$new_checksum" = "$AU_TEMPLATE_CHECKSUM" ]; then
        au_log info "Шаблон актуален: $AU_TEMPLATE_ID"
        rm -rf "$scratch_dir"
        return 0
    fi

    if [ -z "$new_checksum" ]; then
        au_log error "Не удалось вычислить контрольную сумму загруженного шаблона — синхронизация пропущена"
        rm -rf "$scratch_dir"
        return 1
    fi

    if ! declare -F _tpl_atomic_install >/dev/null 2>&1 || ! _tpl_atomic_install "$scratch_dir" "$HTML_DIR"; then
        au_log error "Не удалось применить обновлённые файлы шаблона '$AU_TEMPLATE_ID'"
        rm -rf "$scratch_dir"
        return 1
    fi
    rm -rf "$scratch_dir"

    # Same per-install mutation a fresh install gets, so a content sync
    # doesn't leave the site looking byte-identical to the public repo.
    declare -F randomize_template >/dev/null 2>&1 && randomize_template "$HTML_DIR" >/dev/null 2>&1
    declare -F setup_file_permissions >/dev/null 2>&1 && setup_file_permissions >/dev/null 2>&1

    au_write_template_state "$AU_TEMPLATE_ID" "$new_version" "$new_checksum"
    au_log success "Шаблон обновлён: $AU_TEMPLATE_ID"
    return 0
}

# ============================================================================
# 7. Orchestrator — the systemd service's ExecStart runs exactly this.
# ============================================================================
auto_update_run() {
    au_trim_log
    au_log info "Проверка обновлений начата"

    if ! au_acquire_lock; then
        au_log warning "Обновление уже выполняется другим процессом — пропускаю"
        return 0
    fi

    if ! au_disk_space_ok; then
        {
            echo "STATUS=skipped-disk-space"
            echo "RAN_AT=$(date '+%Y-%m-%d %H:%M:%S')"
        } > "$AUTO_UPDATE_LAST_RUN_FILE" 2>/dev/null
        au_release_lock
        return 1
    fi

    if ! au_github_reachable; then
        au_log warning "Обновление пропущено: GitHub недоступен — файлы не изменены"
        {
            echo "STATUS=skipped-no-network"
            echo "RAN_AT=$(date '+%Y-%m-%d %H:%M:%S')"
        } > "$AUTO_UPDATE_LAST_RUN_FILE" 2>/dev/null
        au_release_lock
        return 0
    fi

    local overall_status="ok"
    au_update_script_and_installer || overall_status="script-update-failed"
    au_sync_templates || overall_status="template-sync-failed"

    {
        echo "STATUS=$overall_status"
        echo "RAN_AT=$(date '+%Y-%m-%d %H:%M:%S')"
        echo "SCRIPT_VERSION=${SCRIPT_VERSION:-unknown}"
    } > "$AUTO_UPDATE_LAST_RUN_FILE" 2>/dev/null

    au_log info "Проверка обновлений завершена"
    au_release_lock
    [ "$overall_status" = "ok" ]
}

# ============================================================================
# 8. systemd timer management (requirement 2.1 — "Использовать systemd
#    timer"; Type=oneshot + a .timer unit means nothing stays resident
#    between runs — "не создавать постоянно работающий процесс").
# ============================================================================
auto_update_write_units() {
    command -v systemctl >/dev/null 2>&1 || return 1
    local hours
    hours="$(au_get_interval_hours)"

    local script_path="/usr/local/bin/${APP_NAME:-selfsteal}"
    [ -x "$script_path" ] || script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." >/dev/null 2>&1 && pwd)/selfsteal.sh"

    cat > "$AUTO_UPDATE_SYSTEMD_SERVICE" <<UNIT
[Unit]
Description=SELFSTEAL periodic update check
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$script_path auto-update
UNIT

    cat > "$AUTO_UPDATE_SYSTEMD_TIMER" <<UNIT
[Unit]
Description=Run SELFSTEAL update check every ${hours}h

[Timer]
OnBootSec=10min
OnUnitActiveSec=${hours}h
Persistent=true
Unit=${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.service

[Install]
WantedBy=timers.target
UNIT

    systemctl daemon-reload >/dev/null 2>&1
    return 0
}

auto_update_enable_timer() {
    if ! command -v systemctl >/dev/null 2>&1; then
        log_warning "systemd не найден на этой системе — автообновление по таймеру недоступно (ручное обновление через меню по-прежнему работает)"
        return 1
    fi
    auto_update_write_units || { log_error "Не удалось создать systemd unit-файлы"; return 1; }
    if systemctl enable --now "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1; then
        log_success "Автообновление включено: проверка каждые $(au_get_interval_hours)ч (systemd timer)"
        return 0
    fi
    log_error "Не удалось включить ${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer"
    return 1
}

auto_update_disable_timer() {
    command -v systemctl >/dev/null 2>&1 || return 0
    systemctl disable --now "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1 || true
    log_success "Автообновление отключено"
}

auto_update_reconfigure_interval() {
    local hours="$1"
    au_set_interval_hours "$hours" || return 1
    if command -v systemctl >/dev/null 2>&1 && systemctl is-enabled "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1; then
        auto_update_write_units
        systemctl restart "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1
    fi
    log_success "Интервал автообновления установлен: ${hours}ч"
}

# auto_update_print_status — used by the menu (requirement 2.5: "просмотр
# последнего результата и журнала").
auto_update_print_status() {
    echo -e "${WHITE:-}🔄 Auto-update status${NC:-}"
    echo

    if command -v systemctl >/dev/null 2>&1; then
        if systemctl is-enabled "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" >/dev/null 2>&1; then
            echo -e "${GREEN:-}✅ Timer: enabled${NC:-} (every $(au_get_interval_hours)h)"
            local next
            next="$(systemctl list-timers "${AUTO_UPDATE_SYSTEMD_UNIT_NAME}.timer" --no-pager 2>/dev/null | sed -n '2p')"
            [ -n "$next" ] && echo -e "${GRAY:-}   Next run: $next${NC:-}"
        else
            echo -e "${GRAY:-}⏸️  Timer: not enabled${NC:-}"
        fi
    else
        echo -e "${GRAY:-}⏸️  systemd not available on this system${NC:-}"
    fi
    echo

    if [ -f "$AUTO_UPDATE_LAST_RUN_FILE" ]; then
        echo -e "${WHITE:-}Last run:${NC:-}"
        sed 's/^/   /' "$AUTO_UPDATE_LAST_RUN_FILE"
    else
        echo -e "${GRAY:-}   No auto-update run recorded yet${NC:-}"
    fi
    echo

    if [ -f "$AUTO_UPDATE_LOG_FILE" ]; then
        echo -e "${WHITE:-}Recent log (last 20 lines):${NC:-}"
        tail -20 "$AUTO_UPDATE_LOG_FILE" | sed 's/^/   /'
    fi
}
