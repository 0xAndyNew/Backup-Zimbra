#!/usr/bin/env bash
# Core utilities, configuration parser, privilege switching, locking, and storage guards.
# Compatible with Bash 4.2+ (CentOS/RHEL 7, 8, 9) and Bash 5.2+ (Ubuntu 24.04, RHEL 10).

# Disable Bash 5.2+ patsub_replacement so '&' and '\\' in ${var//pat/repl} stay literal
# across Bash 4.2 through 5.3+ (prevents XML/curl escaping corruption).
shopt -u patsub_replacement 2>/dev/null || true

# Portable newline/CR constants (avoids Bash 4.2 compat42 bug with $'\n' inside "${...//...}")
ZB_NL=$'\n'
ZB_CR=$'\r'

ZB_VERSION="0.3.37"
ZB_PKG_RELEASE="1"
ZB_STATE_DIR="${ZB_STATE_DIR:-/var/lib/zimbra-backup}"
ZB_SETTINGS_FILE="$ZB_STATE_DIR/settings.conf"
ZB_JOBS_DIR="$ZB_STATE_DIR/jobs"
ZB_LOG_DIR="$ZB_STATE_DIR/logs"
ZB_RUN_DIR="$ZB_STATE_DIR/run"
ZB_LOCK_FILE="$ZB_STATE_DIR/operation.lock"
ZB_CRON_LOCK_FILE="$ZB_STATE_DIR/cron.lock"

ZB_ZIMBRA_HOME="${ZB_ZIMBRA_HOME:-/opt/zimbra}"
ZB_ZIMBRA_BIN="${ZB_ZIMBRA_BIN:-$ZB_ZIMBRA_HOME/bin}"
ZB_ZIMBRA_USER="${ZB_ZIMBRA_USER:-zimbra}"
ZB_SKIP_USER_CHECK="${ZB_SKIP_USER_CHECK:-0}"
ZB_SKIP_ZMSHUTIL="${ZB_SKIP_ZMSHUTIL:-0}"
ZB_BIN_PATH="${ZB_BIN_PATH:-/usr/bin/zimbra-backup}"

# Global settings defaults
DEFAULT_BACKUP_DIR="/home/backup"
CUSTOM_RESTORE_DIR=""
REQUIRE_MOUNTPOINT="no"
DISK_WARN_PERCENT="85"
DISK_MIN_FREE_MB="1024"
TELEGRAM_ENABLED="no"
TELEGRAM_TOKEN=""
TELEGRAM_CHAT_ID=""
TELEGRAM_THREAD_ID=""
EMAIL_ALERT_ENABLED="no"
EMAIL_ALERT_TO=""
EMAIL_ALERT_LEVEL="all"
HOST_LABEL=""
FTP_ENABLED="no"
FTP_PROTOCOL="ftp"
FTP_HOST=""
FTP_PORT="21"
FTP_USER=""
FTP_PASSWORD=""
FTP_REMOTE_DIR="/"
FTP_SSL="no"
FTP_VERIFY_SSL="no"
EXPORT_MAX_TIME=""
IMPORT_MAX_TIME=""
FTP_MAX_TIME=""

# Shadow snapshot of global FTP settings so zb_job_load() never overwrites settings.conf values
GLOBAL_FTP_ENABLED="no"
GLOBAL_FTP_PROTOCOL="ftp"
GLOBAL_FTP_HOST=""
GLOBAL_FTP_PORT="21"
GLOBAL_FTP_USER=""
GLOBAL_FTP_PASSWORD=""
GLOBAL_FTP_REMOTE_DIR="/"
GLOBAL_FTP_SSL="no"
GLOBAL_FTP_VERIFY_SSL="no"

ZB_CURRENT_LOG=""
ZB_LOCK_ACQUIRED=0
ZB_LOG_ACTIVE=0
ZB_LOG_TEE_PID=""

zb_msg() { printf '%s\n' "$*"; }
zb_info() { printf '[INFO] %s\n' "$*"; }
zb_warn() { printf '[WARN] %s\n' "$*" >&2; }
zb_err() { printf '[ERROR] %s\n' "$*" >&2; return 1; }
zb_log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

zb_pause() {
    if [[ -t 0 ]]; then
        read -r -p 'Press Enter to continue... ' _ || true
    fi
}

zb_prompt_yesno() {
    local prompt_text="$1"
    local default_yn="${2:-yes}" # yes | no
    local hint="[Y/n]"
    [[ "$default_yn" == "no" ]] && hint="[y/N]"
    local ans=""
    while true; do
        read -r -p "${prompt_text} ${hint}: " ans || return 1
        ans="$(zb_trim "$ans")"
        if [[ -z "$ans" ]]; then
            printf '%s' "$default_yn"
            return 0
        fi
        case "${ans,,}" in
            y|yes) printf 'yes'; return 0 ;;
            n|no) printf 'no'; return 0 ;;
            *) zb_warn "Please enter y (yes) or n (no)." ;;
        esac
    done
}

zb_trim() {
    local s="${1-}"
    s="${s//$ZB_CR/}"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

zb_sanitize_line() {
    local s="${1-}"
    s="${s//$ZB_CR/}"
    s="${s//$ZB_NL/ }"
    printf '%s' "$s"
}

zb_curl_escape() {
    local s="${1-}"
    s="${s//$ZB_CR/}"
    s="${s//$ZB_NL/}"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# Percent-encode unsafe URL path characters while preserving '/' and safe filename characters.
# Pure Bash/awk compatible with Bash 4.2 and mawk.
zb_url_encode_path() {
    local raw="${1-}"
    if [[ "$raw" =~ ^[A-Za-z0-9._/@+~:-]*$ ]]; then
        printf '%s' "$raw"
        return 0
    fi
    LC_ALL=C awk -v s="$raw" 'BEGIN {
        for (i = 0; i < 256; i++) ord[sprintf("%c", i)] = i
        out = ""
        n = length(s)
        for (i = 1; i <= n; i++) {
            c = substr(s, i, 1)
            if (c ~ /^[A-Za-z0-9._\/@+~:-]$/) out = out c
            else out = out sprintf("%%%02X", ord[c])
        }
        printf "%s", out
    }'
}

zb_human_bytes() {
    local bytes="${1:-0}"
    [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    awk -v b="$bytes" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ")
        i = 1
        while (b >= 1024 && i < 5) { b = b / 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]
        else printf "%.2f %s", b, u[i]
    }'
}

zb_host_label() {
    if [[ -n "${HOST_LABEL:-}" ]]; then
        printf '%s' "$HOST_LABEL"
        return 0
    fi
    hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'zimbra-host'
}

zb_ensure_utf8_ctype() {
    local cur_ctype="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    case "$cur_ctype" in
        *[Uu][Tt][Ff]-8*|*[Uu][Tt][Ff]8*) return 0 ;;
    esac
    if [[ -n "${LC_ALL:-}" ]]; then
        export LANG="${LANG:-$LC_ALL}"
        unset LC_ALL
    fi
    if command -v locale >/dev/null 2>&1; then
        local avail pick=""
        avail="$(locale -a 2>/dev/null || true)"
        if grep -Eixq 'C\.utf-?8' <<< "$avail"; then
            pick="C.UTF-8"
        elif grep -Eixq 'en_US\.utf-?8' <<< "$avail"; then
            pick="en_US.UTF-8"
        else
            pick="$({ grep -Ei '\.utf-?8$' <<< "$avail" || true; } | head -n 1 || true)"
        fi
        if [[ -n "$pick" ]]; then
            export LC_CTYPE="$pick"
        fi
    fi
}

zb_load_zimbra_env() {
    zb_ensure_utf8_ctype
    local zb_p
    for zb_p in "$ZB_ZIMBRA_HOME/libexec" "$ZB_ZIMBRA_HOME/common/sbin" "$ZB_ZIMBRA_HOME/common/bin" "$ZB_ZIMBRA_BIN"; do
        if [[ ":$PATH:" != *":$zb_p:"* ]]; then
            PATH="${zb_p}:${PATH}"
        fi
    done
    export PATH
    if [[ "$ZB_SKIP_ZMSHUTIL" != "1" && -f "$ZB_ZIMBRA_BIN/zmshutil" ]]; then
        # zmshutil references positional args without default; guard against set -u.
        set +u +e
        # shellcheck disable=SC1090,SC1091
        . "$ZB_ZIMBRA_BIN/zmshutil" >/dev/null 2>&1
        if declare -F zmsetvars >/dev/null 2>&1; then
            zmsetvars >/dev/null 2>&1
        fi
        set -eu
    fi
    zb_ensure_utf8_ctype
}

zb_require_zimbra() {
    if [[ "$ZB_SKIP_USER_CHECK" == "1" ]]; then
        zb_load_zimbra_env
        return 0
    fi
    local cur_user
    cur_user="$(id -un 2>/dev/null || printf '')"
    if [[ "$cur_user" == "$ZB_ZIMBRA_USER" ]]; then
        export HOME="$ZB_ZIMBRA_HOME"
        zb_load_zimbra_env
        return 0
    fi
    if (( EUID == 0 )); then
        id "$ZB_ZIMBRA_USER" >/dev/null 2>&1 || { zb_err "System user '$ZB_ZIMBRA_USER' not found (install Zimbra first)."; return 1; }
        local self_abs="$0"
        if [[ "$self_abs" != /* ]]; then
            if [[ "$self_abs" == */* ]]; then
                self_abs="$(cd "$(dirname "$self_abs")" && pwd)/$(basename "$self_abs")"
            else
                self_abs="$(command -v "$self_abs" 2>/dev/null || printf '%s' "$ZB_BIN_PATH")"
            fi
        fi
        cd "$ZB_ZIMBRA_HOME" 2>/dev/null || cd /
        if command -v runuser >/dev/null 2>&1; then
            exec runuser -u "$ZB_ZIMBRA_USER" -- env -u TMPDIR -u XDG_RUNTIME_DIR \
                HOME="$ZB_ZIMBRA_HOME" USER="$ZB_ZIMBRA_USER" LOGNAME="$ZB_ZIMBRA_USER" \
                "$self_abs" "$@"
        else
            local quoted_cmd
            quoted_cmd="$(printf '%q ' "$self_abs" "$@")"
            exec su - "$ZB_ZIMBRA_USER" -c "$quoted_cmd"
        fi
    fi
    zb_err "Please run this command as root or user '$ZB_ZIMBRA_USER'."
}

zb_mkdir_secure() {
    ( umask 077 && mkdir -p -- "$@" ) || return 1
    chmod 700 -- "$@" 2>/dev/null || true
    return 0
}

zb_ensure_state_dirs() {
    umask 077
    zb_mkdir_secure "$ZB_STATE_DIR" "$ZB_JOBS_DIR" "$ZB_LOG_DIR" "$ZB_RUN_DIR" || {
        zb_err "Failed to initialize state directory: $ZB_STATE_DIR"
        return 1
    }
}

zb_normalize_dir_input() {
    local p
    p="$(zb_trim "${1:-}")"
    while [[ "$p" != "/" && "$p" == */ ]]; do
        p="${p%/}"
    done
    printf '%s' "$p"
}

zb_valid_safe_path() {
    local p="${1-}"
    [[ -n "$p" && "$p" =~ ^/[A-Za-z0-9._@+/-]+$ && "$p" != "/" && "$p" != *//* && "$p" != */ && "$p" != *..* ]]
}

zb_valid_subfolder_name() {
    local s="${1-}"
    [[ -n "$s" && "$s" =~ ^[A-Za-z0-9._/-]{1,128}$ && "$s" != /* && "$s" != */ && "$s" != *//* && "$s" != *..* && "$s" != "." && "$s" != ./* && "$s" != */. && "$s" != */./* ]]
}

zb_same_filesystem() {
    local p1="${1-}" p2="${2-}"
    [[ -e "$p1" && -e "$p2" ]] || return 1
    local d1="" d2=""
    if command -v stat >/dev/null 2>&1; then
        d1="$(stat -c '%d' -- "$p1" 2>/dev/null || true)"
        d2="$(stat -c '%d' -- "$p2" 2>/dev/null || true)"
        if [[ "$d1" =~ ^[0-9]+$ && "$d2" =~ ^[0-9]+$ ]]; then
            [[ "$d1" == "$d2" ]]
            return $?
        fi
    fi
    d1="$(df -P -- "$p1" 2>/dev/null | awk 'NR==2 {print $1}')" || return 1
    d2="$(df -P -- "$p2" 2>/dev/null | awk 'NR==2 {print $1}')" || return 1
    [[ -n "$d1" && "$d1" == "$d2" ]]
}

zb_valid_slug() {
    local s="${1-}"
    [[ "$s" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$ && "$s" != *..* && "$s" != *. ]]
}

zb_valid_email() {
    local e="${1-}"
    [[ "$e" =~ ^[A-Za-z0-9_][A-Za-z0-9._%+-]*@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

zb_valid_email_list() {
    local raw="${1-}"
    [[ -n "$raw" ]] || return 1
    raw="${raw//;/,}"
    local -a arr=()
    IFS=',' read -r -a arr <<< "$raw"
    (( ${#arr[@]} > 0 )) || return 1
    local email trimmed count=0
    for email in "${arr[@]}"; do
        trimmed="$(zb_trim "$email")"
        [[ -n "$trimmed" ]] || continue
        zb_valid_email "$trimmed" || return 1
        count=$((count + 1))
    done
    (( count > 0 )) || return 1
    return 0
}

zb_normalize_email_list() {
    local raw="${1-}"
    raw="${raw//;/,}"
    local -a arr=()
    IFS=',' read -r -a arr <<< "$raw"
    local email trimmed
    local -a clean=()
    if (( ${#arr[@]} > 0 )); then
        for email in "${arr[@]}"; do
            trimmed="$(zb_trim "$email")"
            [[ -n "$trimmed" ]] || continue
            clean+=("$trimmed")
        done
    fi
    local out=""
    local first=1
    if (( ${#clean[@]} > 0 )); then
        for email in "${clean[@]}"; do
            if (( first == 1 )); then
                out="$email"
                first=0
            else
                out="${out}, ${email}"
            fi
        done
    fi
    printf '%s' "$out"
}

zb_valid_domain() {
    local d="${1-}"
    [[ ! "$d" =~ ^[0-9.]+$ ]] || return 1
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*\.[A-Za-z][A-Za-z0-9-]*[A-Za-z0-9]$ ]]
}

zb_valid_cron_field() {
    local field="${1-}" min_v="${2:-0}" max_v="${3:-59}"
    [[ -n "$field" && "$field" =~ ^[0-9*,/-]+$ ]] || return 1
    [[ "$field" != ,* && "$field" != *, && "$field" != *,,* ]] || return 1
    local part base step lo hi
    local -a parts=()
    IFS=',' read -r -a parts <<< "$field"
    (( ${#parts[@]} > 0 )) || return 1
    for part in "${parts[@]}"; do
        [[ -n "$part" ]] || return 1
        step=""
        base="$part"
        if [[ "$part" == */* ]]; then
            base="${part%/*}"
            step="${part#*/}"
            [[ "$step" =~ ^[1-9][0-9]*$ ]] || return 1
            (( 10#$step <= max_v )) || return 1
        fi
        if [[ "$base" == "*" ]]; then
            continue
        elif [[ "$base" =~ ^[0-9]+$ ]]; then
            # Vixie cron (Ubuntu/Debian) rejects single-value step syntax like '5/2'
            [[ -z "$step" ]] || return 1
            (( 10#$base >= min_v && 10#$base <= max_v )) || return 1
        elif [[ "$base" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            lo="${BASH_REMATCH[1]}"
            hi="${BASH_REMATCH[2]}"
            (( 10#$lo >= min_v && 10#$hi <= max_v && 10#$lo <= 10#$hi )) || return 1
        else
            return 1
        fi
    done
    return 0
}

zb_valid_cron_expr() {
    local expr="${1-}"
    local -a f=()
    IFS=' ' read -r -a f <<< "$expr"
    [[ "${#f[@]}" -eq 5 ]] || return 1
    zb_valid_cron_field "${f[0]}" 0 59 || return 1
    zb_valid_cron_field "${f[1]}" 0 23 || return 1
    zb_valid_cron_field "${f[2]}" 1 31 || return 1
    zb_valid_cron_field "${f[3]}" 1 12 || return 1
    zb_valid_cron_field "${f[4]}" 0 7 || return 1
    return 0
}

zb_is_initialized() {
    [[ -f "$ZB_SETTINGS_FILE" ]]
}

zb_reset_settings_defaults() {
    DEFAULT_BACKUP_DIR="/home/backup"
    CUSTOM_RESTORE_DIR=""
    REQUIRE_MOUNTPOINT="no"
    DISK_WARN_PERCENT="85"
    DISK_MIN_FREE_MB="1024"
    TELEGRAM_ENABLED="no"
    TELEGRAM_TOKEN=""
    TELEGRAM_CHAT_ID=""
    TELEGRAM_THREAD_ID=""
    EMAIL_ALERT_ENABLED="no"
    EMAIL_ALERT_TO=""
    EMAIL_ALERT_LEVEL="all"
    HOST_LABEL=""
    FTP_ENABLED="no"
    FTP_PROTOCOL="ftp"
    FTP_HOST=""
    FTP_PORT="21"
    FTP_USER=""
    FTP_PASSWORD=""
    FTP_REMOTE_DIR="/"
    FTP_SSL="no"
    FTP_VERIFY_SSL="no"
    EXPORT_MAX_TIME=""
    IMPORT_MAX_TIME=""
    FTP_MAX_TIME=""
    GLOBAL_FTP_ENABLED="no"
    GLOBAL_FTP_PROTOCOL="ftp"
    GLOBAL_FTP_HOST=""
    GLOBAL_FTP_PORT="21"
    GLOBAL_FTP_USER=""
    GLOBAL_FTP_PASSWORD=""
    GLOBAL_FTP_REMOTE_DIR="/"
    GLOBAL_FTP_SSL="no"
    GLOBAL_FTP_VERIFY_SSL="no"
}

zb_validate_settings() {
    zb_valid_safe_path "$DEFAULT_BACKUP_DIR" || { zb_err "Invalid default backup directory path: $DEFAULT_BACKUP_DIR"; return 1; }
    if [[ -n "$CUSTOM_RESTORE_DIR" ]]; then
        zb_valid_safe_path "$CUSTOM_RESTORE_DIR" || { zb_err "Invalid custom restore directory path: $CUSTOM_RESTORE_DIR"; return 1; }
    fi
    [[ "$REQUIRE_MOUNTPOINT" == "yes" || "$REQUIRE_MOUNTPOINT" == "no" ]] || { zb_err "REQUIRE_MOUNTPOINT must be yes or no"; return 1; }
    [[ "$DISK_WARN_PERCENT" =~ ^([1-9]|[1-9][0-9])$ ]] || { zb_err "DISK_WARN_PERCENT must be between 1 and 99"; return 1; }
    [[ "$DISK_MIN_FREE_MB" =~ ^(0|[1-9][0-9]{0,7})$ ]] || { zb_err "Invalid DISK_MIN_FREE_MB value"; return 1; }
    [[ "$TELEGRAM_ENABLED" == "yes" || "$TELEGRAM_ENABLED" == "no" ]] || { zb_err "TELEGRAM_ENABLED must be yes or no"; return 1; }
    [[ "$TELEGRAM_TOKEN" =~ ^[A-Za-z0-9_:-]*$ ]] || { zb_err "TELEGRAM_TOKEN contains invalid characters"; return 1; }
    [[ "$TELEGRAM_CHAT_ID" =~ ^(-?[0-9]+)?$ ]] || { zb_err "Invalid TELEGRAM_CHAT_ID"; return 1; }
    [[ "$TELEGRAM_THREAD_ID" =~ ^[0-9]*$ ]] || { zb_err "Invalid TELEGRAM_THREAD_ID"; return 1; }
    [[ "$EMAIL_ALERT_ENABLED" == "yes" || "$EMAIL_ALERT_ENABLED" == "no" ]] || { zb_err "EMAIL_ALERT_ENABLED must be yes or no"; return 1; }
    [[ "$EMAIL_ALERT_LEVEL" == "all" || "$EMAIL_ALERT_LEVEL" == "failure" ]] || { zb_err "EMAIL_ALERT_LEVEL must be all or failure"; return 1; }
    if [[ -n "$EMAIL_ALERT_TO" ]]; then
        EMAIL_ALERT_TO="$(zb_normalize_email_list "$EMAIL_ALERT_TO")"
        zb_valid_email_list "$EMAIL_ALERT_TO" || { zb_err "Invalid alert email address: $EMAIL_ALERT_TO"; return 1; }
    fi
    if [[ "$TELEGRAM_ENABLED" == "yes" ]]; then
        [[ -n "$TELEGRAM_TOKEN" && -n "$TELEGRAM_CHAT_ID" ]] || { zb_err "TELEGRAM_ENABLED=yes requires both TELEGRAM_TOKEN and TELEGRAM_CHAT_ID"; return 1; }
    fi
    if [[ "$EMAIL_ALERT_ENABLED" == "yes" ]]; then
        [[ -n "$EMAIL_ALERT_TO" ]] || { zb_err "EMAIL_ALERT_ENABLED=yes requires EMAIL_ALERT_TO"; return 1; }
    fi
    [[ "$HOST_LABEL" =~ ^[A-Za-z0-9._-]*$ ]] || { zb_err "HOST_LABEL only allows letters, digits, dots, underscores, and hyphens"; return 1; }
    [[ "$FTP_ENABLED" == "yes" || "$FTP_ENABLED" == "no" ]] || { zb_err "FTP_ENABLED must be yes or no"; return 1; }
    [[ "$FTP_PROTOCOL" == "ftp" || "$FTP_PROTOCOL" == "sftp" ]] || { zb_err "FTP_PROTOCOL must be ftp or sftp"; return 1; }
    [[ "$FTP_PORT" =~ ^[0-9]{1,5}$ ]] && (( 10#$FTP_PORT >= 1 && 10#$FTP_PORT <= 65535 )) || { zb_err "FTP_PORT must be between 1 and 65535"; return 1; }
    [[ "$FTP_SSL" == "yes" || "$FTP_SSL" == "no" ]] || { zb_err "FTP_SSL must be yes or no"; return 1; }
    [[ "${FTP_VERIFY_SSL:-no}" == "yes" || "${FTP_VERIFY_SSL:-no}" == "no" ]] || { zb_err "FTP_VERIFY_SSL must be yes or no"; return 1; }
    [[ "$FTP_PASSWORD" != *"$ZB_NL"* && "$FTP_PASSWORD" != *"$ZB_CR"* ]] || { zb_err "FTP_PASSWORD cannot contain newlines"; return 1; }
    if [[ "$FTP_ENABLED" == "yes" ]]; then
        [[ -n "$FTP_HOST" ]] || { zb_err "FTP_ENABLED=yes requires FTP_HOST"; return 1; }
        [[ "$FTP_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || { zb_err "FTP_HOST contains invalid characters"; return 1; }
        [[ -n "$FTP_USER" ]] || { zb_err "FTP_ENABLED=yes requires FTP_USER"; return 1; }
        [[ "$FTP_USER" =~ ^[A-Za-z0-9._%@+-]+$ ]] || { zb_err "FTP_USER contains invalid characters"; return 1; }
        [[ -n "$FTP_REMOTE_DIR" ]] || { zb_err "FTP_ENABLED=yes requires FTP_REMOTE_DIR"; return 1; }
        [[ "$FTP_REMOTE_DIR" =~ ^[A-Za-z0-9._/-]+$ && "$FTP_REMOTE_DIR" != *..* ]] || { zb_err "FTP_REMOTE_DIR contains invalid characters"; return 1; }
    fi
    local _t_key _t_val
    for _t_key in EXPORT_MAX_TIME IMPORT_MAX_TIME FTP_MAX_TIME; do
        _t_val="${!_t_key:-}"
        if [[ -n "$_t_val" ]]; then
            [[ "$_t_val" =~ ^[1-9][0-9]*$ ]] && (( 10#$_t_val >= 60 && 10#$_t_val <= 604800 )) || {
                zb_err "${_t_key} must be an integer between 60 and 604800 seconds (got: $_t_val)"
                return 1
            }
        fi
    done
    return 0
}

# Migrate legacy v0.1.0 /var/lib/zimbra-backup/settings automatically if settings.conf not created yet.
zb_load_settings() {
    zb_reset_settings_defaults
    local cfg_file="$ZB_SETTINGS_FILE"
    if [[ ! -f "$cfg_file" && -f "$ZB_STATE_DIR/settings" ]]; then
        cfg_file="$ZB_STATE_DIR/settings"
    fi
    [[ -f "$cfg_file" ]] || return 0

    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$ZB_CR/}"
        [[ -z "$line" || "$line" == '#'* ]] && continue
        [[ "$line" == *=* ]] || { zb_err "Malformed configuration line: $line"; return 1; }
        key="${line%%=*}"
        value="${line#*=}"
        case "$key" in
            DEFAULT_BACKUP_DIR) DEFAULT_BACKUP_DIR="$value" ;;
            STORE_ROOT) DEFAULT_BACKUP_DIR="$value" ;; # legacy key alias
            CUSTOM_RESTORE_DIR|REQUIRE_MOUNTPOINT|DISK_WARN_PERCENT|DISK_MIN_FREE_MB|TELEGRAM_ENABLED|TELEGRAM_TOKEN|TELEGRAM_CHAT_ID|TELEGRAM_THREAD_ID|EMAIL_ALERT_ENABLED|EMAIL_ALERT_TO|EMAIL_ALERT_LEVEL|HOST_LABEL|FTP_ENABLED|FTP_PROTOCOL|FTP_HOST|FTP_PORT|FTP_USER|FTP_PASSWORD|FTP_REMOTE_DIR|FTP_SSL|FTP_VERIFY_SSL|EXPORT_MAX_TIME|IMPORT_MAX_TIME|FTP_MAX_TIME)
                printf -v "$key" '%s' "$value"
                ;;
            KEEP_FULL_COUNT|FULL_SCHEDULE|FULL_DAY|FULL_HOUR|FULL_MINUTE)
                # Ignore legacy v0.1.0 single-job keys safely
                ;;
            *)
                zb_err "Disallowed configuration key in $cfg_file: $key"
                return 1
                ;;
        esac
    done < "$cfg_file"
    zb_validate_settings || return 1
    GLOBAL_FTP_ENABLED="$FTP_ENABLED"
    GLOBAL_FTP_PROTOCOL="$FTP_PROTOCOL"
    GLOBAL_FTP_HOST="$FTP_HOST"
    GLOBAL_FTP_PORT="$FTP_PORT"
    GLOBAL_FTP_USER="$FTP_USER"
    GLOBAL_FTP_PASSWORD="$FTP_PASSWORD"
    GLOBAL_FTP_REMOTE_DIR="$FTP_REMOTE_DIR"
    GLOBAL_FTP_SSL="$FTP_SSL"
    GLOBAL_FTP_VERIFY_SSL="${FTP_VERIFY_SSL:-no}"
}

zb_save_settings() {
    zb_ensure_state_dirs || return 1
    zb_validate_settings || return 1
    local tmp
    tmp="$(mktemp "$ZB_STATE_DIR/.settings.XXXXXX")" || return 1
    if ! {
        printf '# Zimbra Backup Global Configuration\n'
        printf 'DEFAULT_BACKUP_DIR=%s\n' "$DEFAULT_BACKUP_DIR"
        printf 'CUSTOM_RESTORE_DIR=%s\n' "$CUSTOM_RESTORE_DIR"
        printf 'REQUIRE_MOUNTPOINT=%s\n' "$REQUIRE_MOUNTPOINT"
        printf 'DISK_WARN_PERCENT=%s\n' "$DISK_WARN_PERCENT"
        printf 'DISK_MIN_FREE_MB=%s\n' "$DISK_MIN_FREE_MB"
        printf 'TELEGRAM_ENABLED=%s\n' "$TELEGRAM_ENABLED"
        printf 'TELEGRAM_TOKEN=%s\n' "$TELEGRAM_TOKEN"
        printf 'TELEGRAM_CHAT_ID=%s\n' "$TELEGRAM_CHAT_ID"
        printf 'TELEGRAM_THREAD_ID=%s\n' "$TELEGRAM_THREAD_ID"
        printf 'EMAIL_ALERT_ENABLED=%s\n' "$EMAIL_ALERT_ENABLED"
        printf 'EMAIL_ALERT_TO=%s\n' "$EMAIL_ALERT_TO"
        printf 'EMAIL_ALERT_LEVEL=%s\n' "$EMAIL_ALERT_LEVEL"
        printf 'HOST_LABEL=%s\n' "$HOST_LABEL"
        printf 'FTP_ENABLED=%s\n' "$FTP_ENABLED"
        printf 'FTP_PROTOCOL=%s\n' "$FTP_PROTOCOL"
        printf 'FTP_HOST=%s\n' "$FTP_HOST"
        printf 'FTP_PORT=%s\n' "$FTP_PORT"
        printf 'FTP_USER=%s\n' "$FTP_USER"
        printf 'FTP_PASSWORD=%s\n' "$FTP_PASSWORD"
        printf 'FTP_REMOTE_DIR=%s\n' "$FTP_REMOTE_DIR"
        printf 'FTP_SSL=%s\n' "$FTP_SSL"
        printf 'FTP_VERIFY_SSL=%s\n' "${FTP_VERIFY_SSL:-no}"
        if [[ -n "${EXPORT_MAX_TIME:-}" ]]; then printf 'EXPORT_MAX_TIME=%s\n' "$EXPORT_MAX_TIME"; fi
        if [[ -n "${IMPORT_MAX_TIME:-}" ]]; then printf 'IMPORT_MAX_TIME=%s\n' "$IMPORT_MAX_TIME"; fi
        if [[ -n "${FTP_MAX_TIME:-}" ]]; then printf 'FTP_MAX_TIME=%s\n' "$FTP_MAX_TIME"; fi
    } > "$tmp" || ! chmod 600 "$tmp" || ! mv -f -- "$tmp" "$ZB_SETTINGS_FILE"; then
        rm -f -- "$tmp" 2>/dev/null || true
        zb_err "Failed saving global configuration to $ZB_SETTINGS_FILE"
        return 1
    fi
    GLOBAL_FTP_ENABLED="$FTP_ENABLED"
    GLOBAL_FTP_PROTOCOL="$FTP_PROTOCOL"
    GLOBAL_FTP_HOST="$FTP_HOST"
    GLOBAL_FTP_PORT="$FTP_PORT"
    GLOBAL_FTP_USER="$FTP_USER"
    GLOBAL_FTP_PASSWORD="$FTP_PASSWORD"
    GLOBAL_FTP_REMOTE_DIR="$FTP_REMOTE_DIR"
    GLOBAL_FTP_SSL="$FTP_SSL"
    GLOBAL_FTP_VERIFY_SSL="${FTP_VERIFY_SSL:-no}"
}

zb_check_no_symlinks() {
    local target="$1"
    local cur="$target"
    while [[ -n "$cur" && "$cur" != "/" ]]; do
        if [[ -L "$cur" ]]; then
            zb_err "Symlinks are not allowed in backup path: $cur"
            return 1
        fi
        cur="${cur%/*}"
    done
    return 0
}

zb_has_mounted_base() {
    local target="$1"
    local cur="$target"
    while [[ -n "$cur" && "$cur" != "/" ]]; do
        if [[ -d "$cur" ]] && mountpoint -q -- "$cur" 2>/dev/null; then
            return 0
        fi
        cur="${cur%/*}"
    done
    return 1
}

zb_check_backup_dir() {
    local dir="$1"
    local req_mount="${2:-$REQUIRE_MOUNTPOINT}"
    local create_if_missing="${3:-no}"

    zb_valid_safe_path "$dir" || { zb_err "Invalid backup directory path: $dir"; return 1; }
    zb_check_no_symlinks "$dir" || return 1

    if [[ "$req_mount" == "yes" ]]; then
        zb_has_mounted_base "$dir" || {
            zb_err "Backup path '$dir' (or its parent) is not a dedicated mountpoint. Mount the external disk/NFS first, or set REQUIRE_MOUNTPOINT=no for local folders."
            return 1
        }
    fi

    if [[ ! -d "$dir" ]]; then
        if [[ "$create_if_missing" == "yes" ]]; then
            zb_mkdir_secure "$dir" || { zb_err "Failed to create backup directory: $dir"; return 1; }
        else
            zb_err "Backup directory does not exist: $dir"
            return 1
        fi
    fi

    [[ ! -L "$dir" ]] || { zb_err "Backup directory must not be a symlink: $dir"; return 1; }
    [[ -w "$dir" ]] || { zb_err "User '$ZB_ZIMBRA_USER' does not have write permission on: $dir (run: chown zimbra:zimbra $dir)"; return 1; }
    return 0
}

zb_check_disk_space() {
    local dir="$1"
    local warn_pct="${2:-$DISK_WARN_PERCENT}"
    local min_mb="${3:-$DISK_MIN_FREE_MB}"

    local df_line="" total_mb="" avail_mb="" used_pct=""
    df_line="$(df -Pm -- "$dir" 2>/dev/null | awk 'END { print }')" || {
        zb_err "Failed checking free disk space on '$dir' (df error or unreachable mount)."
        return 1
    }
    [[ -n "$df_line" ]] || {
        zb_err "Failed checking free disk space on '$dir' (empty df output)."
        return 1
    }
    # Parse from right so filesystem sources containing spaces (e.g. CIFS/FUSE) remain accurate
    total_mb="$(awk 'NF >= 6 { print $(NF-4) }' <<< "$df_line")"
    avail_mb="$(awk 'NF >= 6 { print $(NF-2) }' <<< "$df_line")"
    used_pct="$(awk 'NF >= 6 { v = $(NF-1); gsub("%", "", v); print v }' <<< "$df_line")"

    if [[ ! "$avail_mb" =~ ^[0-9]+$ || ! "$total_mb" =~ ^[0-9]+$ ]]; then
        zb_err "Unable to parse disk space output for '$dir': $df_line"
        return 1
    fi

    # Extra safety guard when backup storage shares the live /opt/zimbra partition on a real server:
    # reserve at least 2048 MB (2 GB) so Postfix, MariaDB, and OpenLDAP never stall due to 0 free space.
    if [[ -d "$ZB_ZIMBRA_HOME/store" ]] && zb_same_filesystem "$dir" "$ZB_ZIMBRA_HOME"; then
        local safe_floor="${ZB_ZIMBRA_MIN_FREE_MB:-2048}"
        if [[ "$total_mb" =~ ^[0-9]+$ && "$min_mb" =~ ^[0-9]+$ && "$safe_floor" =~ ^[0-9]+$ ]]; then
            if (( 10#$total_mb >= 20480 && 10#$min_mb < 10#$safe_floor )); then
                min_mb="$safe_floor"
            fi
        fi
    fi

    if [[ "$used_pct" =~ ^[0-9]+$ && "$warn_pct" =~ ^[0-9]+$ ]] && (( 10#$used_pct >= 10#$warn_pct )); then
        zb_log "WARNING: Filesystem for '$dir' is ${used_pct}% full (warning threshold: ${warn_pct}%)."
    fi
    if [[ "$avail_mb" =~ ^[0-9]+$ && "$min_mb" =~ ^[0-9]+$ ]] && (( 10#$avail_mb < 10#$min_mb )); then
        zb_err "Insufficient free disk space on '$dir': ${avail_mb} MB available (minimum required: $((10#$min_mb)) MB)."
        return 1
    fi
    return 0
}

# Remove transient helper/marker files & dirs in $ZB_RUN_DIR when the exclusive operation.lock holder exits.
# Note: Never delete .cron_* / .tg_* / .ftp_test.* here because cron sync and notify run outside operation.lock
# and clean up their own temp files via dedicated traps.
zb_cleanup_run_dir_temps() {
    [[ -d "$ZB_RUN_DIR" && ! -L "$ZB_RUN_DIR" ]] || return 0
    if (( ZB_LOCK_ACQUIRED == 1 )); then
        rm -rf -- \
            "$ZB_RUN_DIR"/.cf_* \
            "$ZB_RUN_DIR"/.jvm_worker.lock \
            "$ZB_RUN_DIR"/.soap_* \
            "$ZB_RUN_DIR"/.uauth.* \
            "$ZB_RUN_DIR"/.uimport.* \
            "$ZB_RUN_DIR"/.zm_auth* \
            "$ZB_RUN_DIR"/.zmsoap_auth_err.* \
            "$ZB_RUN_DIR"/.zmprov_ga_out.* \
            "$ZB_RUN_DIR"/.zmprov_ga_batch.* \
            "$ZB_RUN_DIR"/.zmm_err* \
            "$ZB_RUN_DIR"/.zmp_* \
            "$ZB_RUN_DIR"/.fc_* \
            "$ZB_RUN_DIR"/.ftp_up.* \
            "$ZB_RUN_DIR"/.ftp_prune.* \
            "$ZB_RUN_DIR"/.ftp_rest.* \
            "$ZB_RUN_DIR"/.ftp_mf.* \
            "$ZB_RUN_DIR"/.verify_sha* \
            "$ZB_RUN_DIR"/.cat_sort.* \
            "$ZB_RUN_DIR"/.ldif_* \
            "$ZB_RUN_DIR"/.dl_mem.* \
            "$ZB_RUN_DIR"/.dl_batch.* \
            "$ZB_RUN_DIR"/.dl_bout.* \
            "$ZB_RUN_DIR"/.dls.* \
            "$ZB_RUN_DIR"/.doms.* \
            "$ZB_RUN_DIR"/.dom_batch.* \
            "$ZB_RUN_DIR"/.dom_bout.* \
            "$ZB_RUN_DIR"/.all_acc.* \
            "$ZB_RUN_DIR"/.filtered_acc.* \
            "$ZB_RUN_DIR"/.valid_accs.* \
            "$ZB_RUN_DIR"/.sig_accs.* \
            "$ZB_RUN_DIR"/.chain_arch_accs.* \
            "$ZB_RUN_DIR"/.gone_accs.* \
            "$ZB_RUN_DIR"/.kept_accs.* \
            "$ZB_RUN_DIR"/.synth_accs.* \
            "$ZB_RUN_DIR"/.incr_ff_accs.* \
            "$ZB_RUN_DIR"/.gsig* \
            "$ZB_RUN_DIR"/.acc_raw.* \
            "$ZB_RUN_DIR"/.workers_fail.* \
            "$ZB_RUN_DIR"/.synth_fail.* \
            "$ZB_RUN_DIR"/.b_* \
            "$ZB_RUN_DIR"/.rest_* \
            "$ZB_RUN_DIR"/.st_* \
            "$ZB_RUN_DIR"/.raw_* \
            "$ZB_RUN_DIR"/.exist_* \
            "$ZB_RUN_DIR"/.deferred_status.* 2>/dev/null || true
    fi
    return 0
}

zb_acquire_lock() {
    zb_ensure_state_dirs || return 1
    local lock_file="${1:-$ZB_LOCK_FILE}"
    command -v flock >/dev/null 2>&1 || { zb_err "Command 'flock' not found (install util-linux)."; return 1; }
    if [[ -L "$lock_file" ]]; then
        zb_err "Security error: lock file cannot be a symlink ($lock_file)."
        return 1
    fi
    exec 9>"$lock_file" || { zb_err "Cannot open lock file: $lock_file"; return 1; }
    if ! flock -n 9; then
        exec 9>&- 2>/dev/null || true
        zb_err "Another backup or restore process is currently running (lock: $lock_file)."
        return 1
    fi
    ZB_LOCK_ACQUIRED=1
}

zb_start_run_log() {
    local prefix="${1:-run}"
    zb_ensure_state_dirs || return 1
    if [[ -d "$ZB_LOG_DIR" && ! -L "$ZB_LOG_DIR" ]]; then
        find "$ZB_LOG_DIR" -maxdepth 1 -type f \( -name '*.log' -o -name '*.log.*' -o -name '*.gz' \) -mtime +90 -delete 2>/dev/null || true
    fi
    ZB_CURRENT_LOG="$ZB_LOG_DIR/${prefix}_$(date +%Y%m%d_%H%M%S)_$$.log"
    touch "$ZB_CURRENT_LOG"
    chmod 600 "$ZB_CURRENT_LOG"
    exec 7>&1 8>&2
    ZB_LOG_ACTIVE=1
    # Close lock/saved FDs inside tee subshell so operation.lock (FD 9) is never inherited by tee
    exec > >(exec 9>&- 7>&- 8>&-; exec tee -a "$ZB_CURRENT_LOG")
    if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
        ZB_LOG_TEE_PID="${!:-}"
    else
        ZB_LOG_TEE_PID=""
    fi
    exec 2>&1
}

zb_close_run_log() {
    if [[ "${ZB_LOG_ACTIVE:-0}" == "1" ]]; then
        ZB_LOG_ACTIVE=0
        exec 1>&7 2>&8 7>&- 8>&- 2>/dev/null || true
        if [[ -n "${ZB_LOG_TEE_PID:-}" ]]; then
            local w_try=0
            while (( w_try < 5 )) && kill -0 "$ZB_LOG_TEE_PID" 2>/dev/null; do
                sleep 0.02 2>/dev/null || break
                w_try=$((w_try + 1))
            done
            ZB_LOG_TEE_PID=""
        fi
    fi
}

# Lower CPU and I/O scheduling priority (nice 19, ionice class 2 priority 7)
# for background backup and restore operations so production services (mailboxd, slapd, postfix)
# never suffer from CPU or disk starvation.
zb_lower_process_priority() {
    local pid="${BASHPID:-$$}"
    if command -v renice >/dev/null 2>&1; then
        renice -n 19 -p "$pid" >/dev/null 2>&1 || true
    fi
    if command -v ionice >/dev/null 2>&1; then
        ionice -c 2 -n 7 -p "$pid" >/dev/null 2>&1 || true
    fi
}

# Return a validated transfer timeout in seconds (60..604800) or the given default.
zb_effective_timeout() {
    local val="${1:-}" def="${2:-7200}"
    if [[ "$val" =~ ^[1-9][0-9]*$ ]] && (( 10#$val >= 60 && 10#$val <= 604800 )); then
        printf '%s' "$((10#$val))"
    else
        printf '%s' "$def"
    fi
}

# Resolve a curl binary that supports the requested protocol (sftp, https, ftps).
# Under user 'zimbra', PATH puts /opt/zimbra/common/bin/curl ahead of /usr/bin/curl;
# Zimbra's bundled curl is compiled without libssh (no sftp) and ships an older
# OpenSSL/CA bundle, whereas OS /usr/bin/curl supports sftp, modern TLS, and OS CAs.
zb_resolve_curl_bin() {
    local proto="${1:-}"
    local cur_curl=""
    cur_curl="$(command -v curl 2>/dev/null || true)"
    local cand_list="${ZB_SYSTEM_CURL_CANDIDATES:-/usr/bin/curl /usr/local/bin/curl /bin/curl}"
    local cand=""
    if [[ "$proto" == "sftp" ]]; then
        local ver_out=""
        [[ -n "$cur_curl" ]] && ver_out="$("$cur_curl" --version 2>/dev/null || true)"
        if printf '%s\n' "$ver_out" | grep -qiE '^Protocols:.*[[:space:]]sftp([[:space:]]|$)'; then
            printf '%s\n' "$cur_curl"
            return 0
        fi
        # Only fall back to system curl when the active curl is a real binary that
        # explicitly advertises Protocols: without sftp (or lives under /opt/zimbra/),
        # so mocked 'curl' shims in unit tests are never bypassed.
        if [[ "$cur_curl" == /opt/zimbra/* ]] || printf '%s\n' "$ver_out" | grep -qi '^Protocols:'; then
            for cand in $cand_list; do
                if [[ -x "$cand" && "$cand" != "$cur_curl" ]]; then
                    if "$cand" --version 2>/dev/null | grep -qiE '^Protocols:.*[[:space:]]sftp([[:space:]]|$)'; then
                        printf '%s\n' "$cand"
                        return 0
                    fi
                fi
            done
        fi
    elif [[ "$proto" == "https" || "$proto" == "ftps" ]]; then
        # For external HTTPS (Telegram, GitHub update) and FTPS, prefer OS system curl
        # when PATH points to Zimbra's bundled curl so up-to-date OS CA certs and TLS 1.2/1.3 are used.
        if [[ "$cur_curl" == /opt/zimbra/* || "${ZB_PREFER_SYSTEM_CURL:-0}" == "1" ]]; then
            local req_pat="https"
            [[ "$proto" == "ftps" ]] && req_pat="ftps?"
            for cand in $cand_list; do
                if [[ -x "$cand" && "$cand" != "$cur_curl" ]]; then
                    if "$cand" --version 2>/dev/null | grep -qiE "^Protocols:.*[[:space:]]${req_pat}([[:space:]]|$)"; then
                        printf '%s\n' "$cand"
                        return 0
                    fi
                fi
            done
        fi
    fi
    printf '%s\n' "${cur_curl:-curl}"
    return 0
}

