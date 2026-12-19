#!/usr/bin/env bash
# Notification helpers: Telegram Bot API and optional Email alerts with hostname context.
# Compatible with Bash 4.2+.

zb_send_telegram() {
    [[ "${TELEGRAM_ENABLED:-no}" == "yes" && -n "${TELEGRAM_TOKEN:-}" && -n "${TELEGRAM_CHAT_ID:-}" ]] || return 0
    local text="$1"
    ZB_LAST_TELEGRAM_ERR=""
    zb_ensure_state_dirs || { ZB_LAST_TELEGRAM_ERR="Cannot initialize state directory"; return 1; }

    local cfg="" msg_tmp=""
    cfg="$(mktemp "$ZB_RUN_DIR/.tg_curl.XXXXXX")" || { ZB_LAST_TELEGRAM_ERR="Cannot create temp curl config"; return 1; }
    msg_tmp="$(mktemp "$ZB_RUN_DIR/.tg_msg.XXXXXX")" || { rm -f -- "$cfg" 2>/dev/null || true; ZB_LAST_TELEGRAM_ERR="Cannot create temp message file"; return 1; }
    chmod 600 "$cfg" "$msg_tmp"

    # Truncate cleanly under Telegram's 4096-character limit so large failure alerts are never rejected
    if (( ${#text} > 3950 )); then
        text="${text:0:3900}${ZB_NL}... [truncated - see server log for full details]"
    fi
    printf '%s' "$text" > "$msg_tmp"

    # Hide bot token URL from process table (ps aux) via curl -K config file
    printf 'url = "https://api.telegram.org/bot%s/sendMessage"\n' "$(zb_curl_escape "$TELEGRAM_TOKEN")" > "$cfg"

    local -a args=(--silent --show-error --connect-timeout 8 --max-time 20 -K "$cfg" --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" --data-urlencode "text@${msg_tmp}")
    if [[ -n "${TELEGRAM_THREAD_ID:-}" ]]; then
        args+=(--data-urlencode "message_thread_id=$TELEGRAM_THREAD_ID")
    fi

    local tg_curl rc=0 tg_resp=""
    tg_curl="$(zb_resolve_curl_bin https)"
    tg_resp="$(
        trap 'rm -f -- "${cfg:-}" "${msg_tmp:-}" 2>/dev/null || true' EXIT INT TERM HUP
        "$tg_curl" "${args[@]}" 2>&1
    )" || rc=$?
    rm -f -- "$cfg" "$msg_tmp" 2>/dev/null || true
    tg_resp="${tg_resp//"$TELEGRAM_TOKEN"/<REDACTED>}"

    if (( rc != 0 )); then
        local err_msg="Network/curl error (code $rc): ${tg_resp:-connection failed}"
        ZB_LAST_TELEGRAM_ERR="$err_msg"
        zb_log "WARNING: Failed to send Telegram alert: $err_msg"
        return 1
    elif ! [[ "$tg_resp" =~ \"ok\"[[:space:]]*:[[:space:]]*true ]]; then
        local desc=""
        if [[ "$tg_resp" =~ \"description\":\"([^\"]+)\" ]]; then
            desc="${BASH_REMATCH[1]}"
        else
            desc="$tg_resp"
        fi
        ZB_LAST_TELEGRAM_ERR="Telegram API error: $desc"
        zb_log "WARNING: Failed to send Telegram alert: Telegram API error: $desc"
        return 1
    fi
    return 0
}

zb_send_email_alert() {
    [[ "${EMAIL_ALERT_ENABLED:-no}" == "yes" && -n "${EMAIL_ALERT_TO:-}" ]] || return 0
    local subject="$1"
    local body="$2"
    ZB_LAST_EMAIL_ERR=""
    local sm_bin="" host_from
    # Prefer Zimbra's bundled Postfix sendmail (system sendmail is often absent on Zimbra hosts)
    if [[ -x "$ZB_ZIMBRA_HOME/common/sbin/sendmail" ]]; then
        sm_bin="$ZB_ZIMBRA_HOME/common/sbin/sendmail"
    elif command -v sendmail >/dev/null 2>&1; then
        sm_bin="$(command -v sendmail)"
    else
        ZB_LAST_EMAIL_ERR="'sendmail' binary not found on server"
        zb_log "WARNING: 'sendmail' binary not found for email alerts."
        return 1
    fi
    host_from="$(zb_host_label)"
    local mail_from_domain="$host_from"
    # Ensure From domain is a valid FQDN (never an IPv4/IPv6 literal or label with underscores)
    if ! zb_valid_domain "$mail_from_domain"; then
        local cand=""
        if [[ -x "$ZB_ZIMBRA_BIN/zmhostname" ]]; then
            cand="$("$ZB_ZIMBRA_BIN/zmhostname" 2>/dev/null || true)"
        fi
        [[ -n "$cand" ]] || cand="$(hostname -f 2>/dev/null || hostname 2>/dev/null || true)"
        cand="$(zb_trim "$cand")"
        if zb_valid_domain "$cand"; then
            mail_from_domain="$cand"
        else
            mail_from_domain="localhost"
        fi
    fi
    local norm_to
    norm_to="$(zb_normalize_email_list "$EMAIL_ALERT_TO")"
    [[ -n "$norm_to" ]] || norm_to="$EMAIL_ALERT_TO"
    # Prevent SMTP header injection by stripping CR/LF from header fields (Bash 4.2 safe)
    subject="${subject//$ZB_CR/}"
    subject="${subject//$ZB_NL/ }"
    norm_to="${norm_to//$ZB_CR/}"
    norm_to="${norm_to//$ZB_NL/}"
    mail_from_domain="${mail_from_domain//$ZB_CR/}"
    mail_from_domain="${mail_from_domain//$ZB_NL/}"
    if (( ${#body} > 65536 )); then
        body="${body:0:65000}${ZB_NL}... [truncated - see server log for full details]"
    fi
    local sm_err="" sm_rc=0
    sm_err="$({
        printf 'From: zimbra-backup <%s@%s>\n' "$ZB_ZIMBRA_USER" "$mail_from_domain"
        printf 'To: %s\n' "$norm_to"
        printf 'Subject: %s\n' "$subject"
        printf 'Date: %s\n' "$(LC_ALL=C date -R 2>/dev/null || LC_ALL=C date)"
        printf 'MIME-Version: 1.0\n'
        printf 'Content-Type: text/plain; charset=UTF-8\n\n'
        printf '%s\n' "$body"
    } | "$sm_bin" -t -i 2>&1)" || sm_rc=$?
    ZB_LAST_EMAIL_ERR="$sm_err"
    if (( sm_rc != 0 )); then
        zb_log "WARNING: Failed to send email alert to $norm_to via $sm_bin (exit code=$sm_rc): $sm_err"
        return 1
    fi
    return 0
}

zb_test_email() {
    [[ "${EMAIL_ALERT_ENABLED:-no}" == "yes" && -n "${EMAIL_ALERT_TO:-}" ]] || {
        zb_err "Email alerts are not enabled or EMAIL_ALERT_TO is not set."
        return 1
    }
    local norm_to
    norm_to="$(zb_normalize_email_list "$EMAIL_ALERT_TO")"
    [[ -n "$norm_to" ]] || norm_to="$EMAIL_ALERT_TO"
    local host
    host="$(zb_host_label)"
    local subject="[TEST] Zimbra Backup (${host}): Email notification test"
    local body="[TEST] [${host}] Email notification test
============================================================
Event      : Email Alert Delivery Test
Server     : ${host}
Recipient  : ${norm_to}
Alert Level: ${EMAIL_ALERT_LEVEL:-all}
Status     : OK
Timestamp  : $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)
Engine     : zimbra-backup v${ZB_VERSION}
------------------------------------------------------------
If you received this email, email notifications for
Zimbra Backup are configured and functioning properly.
============================================================"
    zb_info "Dispatching test email to $norm_to..."
    if zb_send_email_alert "$subject" "$body"; then
        zb_info "Test email sent successfully to $norm_to."
        return 0
    else
        zb_err "Failed to dispatch test email to $norm_to: ${ZB_LAST_EMAIL_ERR:-check sendmail / Postfix logs}."
        return 1
    fi
}

zb_test_telegram() {
    if [[ "${TELEGRAM_ENABLED:-no}" != "yes" || -z "${TELEGRAM_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then
        zb_err "Telegram alerts are not enabled or token/chat ID is missing."
        return 1
    fi
    local host
    host="$(zb_host_label)"
    zb_info "Sending test Telegram message to chat ${TELEGRAM_CHAT_ID}..."
    local test_msg="[OK] [${host}] Test notification from zimbra-backup v${ZB_VERSION}
============================================================
Event      : Telegram Alert Delivery Test
Server     : ${host}
Chat ID    : ${TELEGRAM_CHAT_ID}
Status     : OK
Timestamp  : $(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)
Engine     : zimbra-backup v${ZB_VERSION}
------------------------------------------------------------
If you received this message, Telegram notifications
for Zimbra Backup are configured and functioning properly.
============================================================"
    if zb_send_telegram "$test_msg"; then
        zb_info "Test Telegram message sent successfully to chat ${TELEGRAM_CHAT_ID}."
        return 0
    else
        zb_err "Failed to send Telegram message: ${ZB_LAST_TELEGRAM_ERR:-check token, chat ID, bot permissions in group, and network connectivity}."
        return 1
    fi
}

zb_test_ftp() (
    local target_job="${1:-}"
    if [[ -n "$target_job" ]]; then
        if ! zb_job_load "$target_job"; then
            zb_err "Cannot load job '$target_job' for FTP test."
            return 1
        fi
    fi
    if [[ -z "${FTP_HOST:-}" || -z "${FTP_USER:-}" ]]; then
        zb_err "Remote storage is not configured (missing FTP_HOST or FTP_USER). Specify a job: zimbra-backup notify test-ftp <job_id>"
        return 1
    fi
    local proto="${FTP_PROTOCOL:-ftp}"
    local port="${FTP_PORT:-21}"
    if [[ "$proto" == "sftp" && "$port" == "21" ]]; then
        port="22"
    fi
    zb_info "Testing remote $proto connection to $FTP_HOST:$port (user: $FTP_USER)..."

    local cfg=""
    _zb_test_ftp_cleanup() {
        local rc=$?
        rm -f -- "${cfg:-}" 2>/dev/null || true
        return "$rc"
    }
    trap _zb_test_ftp_cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    zb_ensure_state_dirs || return 1
    cfg="$(mktemp "$ZB_RUN_DIR/.ftp_test.XXXXXX")" || return 1
    chmod 600 "$cfg"
    # Technical Invariant #2: Hide credentials from process table
    printf 'user = "%s:%s"\n' "$(zb_curl_escape "$FTP_USER")" "$(zb_curl_escape "$FTP_PASSWORD")" > "$cfg"

    local remote_path="${FTP_REMOTE_DIR:-/}"
    [[ "$remote_path" == /* ]] || remote_path="/$remote_path"
    [[ "$remote_path" == */ ]] || remote_path="$remote_path/"
    local encoded_remote_path
    encoded_remote_path="$(zb_url_encode_path "$remote_path")"

    local -a curl_args=(
        --fail --silent --show-error --globoff
        --connect-timeout 10 --max-time 30
        -K "$cfg"
    )

    local target_url=""
    if [[ "$proto" == "sftp" ]]; then
        target_url="sftp://${FTP_HOST}:${port}${encoded_remote_path}"
        if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
            curl_args+=(--insecure)
        fi
    else
        target_url="ftp://${FTP_HOST}:${port}${encoded_remote_path}"
        if [[ "${FTP_SSL:-no}" == "yes" ]]; then
            curl_args+=(--ssl-reqd)
            if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
                curl_args+=(--insecure)
            fi
        fi
    fi

    # Single curl call capturing stderr without discarding $cfg beforehand
    local curl_proto="$proto" curl_bin curl_out="" curl_rc=0
    [[ "$proto" == "ftp" && "${FTP_SSL:-no}" == "yes" ]] && curl_proto="ftps"
    curl_bin="$(zb_resolve_curl_bin "$curl_proto")"
    curl_out="$(zb_curl_retry_transient "$curl_bin" "${curl_args[@]}" "$target_url" 2>&1 >/dev/null)" || curl_rc=$?
    rm -f -- "$cfg" 2>/dev/null || true
    cfg=""
    if [[ -n "${FTP_PASSWORD:-}" ]]; then
        curl_out="${curl_out//"$FTP_PASSWORD"/<REDACTED>}"
    fi

    if (( curl_rc == 0 )); then
        zb_info "Connection test SUCCESSFUL to $proto://$FTP_HOST:$port$remote_path"
        return 0
    else
        zb_err "Connection test FAILED to $proto://$FTP_HOST:$port (curl exit code=$curl_rc): $curl_out"
        return 1
    fi
)

zb_notify() {
    local status_tag="$1"
    local title="$2"
    local details="$3"
    local host icon
    host="$(zb_host_label)"
    case "$status_tag" in
        ok) icon="[OK]" ;;
        warn) icon="[WARN]" ;;
        *) icon="[ERROR]" ;;
    esac
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date)"

    local full_msg="${icon} [${host}] ${title}
============================================================
${details}
------------------------------------------------------------
Server         : ${host}
Timestamp      : ${ts}
Engine         : zimbra-backup v${ZB_VERSION}
============================================================"
    zb_send_telegram "$full_msg" || zb_warn "Notification failure: Telegram"
    local send_email=0
    if [[ "${EMAIL_ALERT_ENABLED:-no}" == "yes" && -n "${EMAIL_ALERT_TO:-}" ]]; then
        if [[ "${EMAIL_ALERT_LEVEL:-all}" == "all" ]]; then
            send_email=1
        elif [[ "$status_tag" != "ok" ]]; then
            send_email=1
        fi
    fi
    if (( send_email == 1 )); then
        zb_send_email_alert "${icon} Zimbra Backup (${host}): ${title}" "$full_msg" || zb_warn "Notification failure: email"
    fi
}
