#!/usr/bin/env bash
# Zimbra CLI & REST API wrapper: port auto-detection, secure ZM_ADMIN_AUTH_TOKEN handling,
# RFC-2849 LDIF unfolding + Base64 decoding, metadata export/import, and mailbox .tgz transfer.
# Compatible with Zimbra 8.8.15, 9, and 10 OSE on CentOS/RHEL 7, 8, 9 (Bash 4.2+, curl 7.29+).

ZB_REST_PORT=""
ZB_REST_SCHEME="https"
ZB_AUTH_CFG_FILE=""
ZB_AUTH_TOKEN_TIME=0
ZB_AUTH_TOKEN_USES=0
ZB_LAST_EXPORT_ERR=""
ZB_SOAP_SSL_WARNED=0
ZB_SOAP_SSL_BROKEN="${ZB_SOAP_SSL_BROKEN:-0}"
ZB_SOAP_SSL_CACHE_ALLOW="${ZB_SOAP_SSL_CACHE_ALLOW:-0}"
ZB_ZMPROV_USE_LDAP=0
ZB_PORTS_LOADED=0
ZB_CFG_ADMIN_PORT=""
ZB_CFG_SSL_PORT=""
ZB_CFG_PROXY_SSL_PORT=""
ZB_CFG_HTTP_PORT=""
ZB_CFG_PROXY_HTTP_PORT=""

zb_xml_escape() {
    local s="${1-}"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    s="${s//\"/&quot;}"
    s="${s//\'/&apos;}"
    printf '%s' "$s"
}

# Tracked attributes restored cleanly per account from unfolded LDIF
ZB_ACCOUNT_ATTR_KEYS=(
    displayName
    givenName
    sn
    initials
    company
    title
    description
    zimbraMailQuota
    zimbraAccountStatus
    zimbraPrefFromDisplay
    zimbraPrefMailForwardingAddress
    zimbraMailForwardingAddress
    zimbraPrefMailLocalDeliveryDisabled
    zimbraPrefReplyToAddress
    zimbraPrefTimeZoneId
    zimbraNotes
    zimbraIsAdminAccount
    zimbraIsDelegatedAdminAccount
    zimbraHideInGal
    zimbraPasswordMustChange
    zimbraPasswordLocked
    telephoneNumber
    mobile
    street
    postalCode
    l
    st
    co
    zimbraPrefOutOfOfficeReplyEnabled
    zimbraPrefOutOfOfficeReply
    zimbraPrefOutOfOfficeFromDate
    zimbraPrefOutOfOfficeUntilDate
)

zb_require_zimbra_cli() {
    command -v zmprov >/dev/null 2>&1 || { zb_err "Command 'zmprov' not found in PATH ($PATH)"; return 1; }
    command -v zmmailbox >/dev/null 2>&1 || { zb_err "Command 'zmmailbox' not found in PATH ($PATH)"; return 1; }
    return 0
}

# Load server + global port configuration in a single `zmprov -l -f` batch JVM call
# instead of spawning 5-8 separate `zmprov -l gs/gcf` processes before each backup/restore.
zb_load_zimbra_ports_once() {
    (( ZB_PORTS_LOADED == 1 )) && return 0
    local srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"

    local p_in="" p_out="" parsed_ports=""
    zb_ensure_state_dirs 2>/dev/null || true
    if [[ -d "${ZB_RUN_DIR:-}" && -w "${ZB_RUN_DIR:-}" ]]; then
        p_in="$(mktemp "$ZB_RUN_DIR/.zmp_ports_in.XXXXXX" 2>/dev/null || printf '')"
        p_out="$(mktemp "$ZB_RUN_DIR/.zmp_ports_out.XXXXXX" 2>/dev/null || printf '')"
    fi

    if [[ -n "$p_in" && -n "$p_out" ]]; then
        {
            printf 'gs %s zimbraAdminPort zimbraMailSSLPort zimbraMailPort\n' "$srv_host"
            printf 'gcf zimbraAdminPort zimbraMailSSLPort zimbraMailProxySSLPort zimbraMailPort zimbraMailProxyPort\n'
        } > "$p_in"
        zmprov -l -f "$p_in" </dev/null > "$p_out" 2>/dev/null || true
        if [[ -s "$p_out" ]]; then
            parsed_ports="$(awk '
                {
                    line = $0
                    sub(/\r$/, "", line)
                    sub(/^(prov>[ \t]*)+/, "", line)
                    idx = index(line, ":")
                    if (idx > 1) {
                        k = substr(line, 1, idx - 1)
                        v = substr(line, idx + 1)
                        gsub(/^[ \t]+|[ \t]+$/, "", v)
                        if (v ~ /^[0-9]+$/ && !(k in seen)) {
                            seen[k] = v
                        }
                    }
                }
                END {
                    printf "%s|%s|%s|%s|%s\n",
                        (seen["zimbraAdminPort"] ? seen["zimbraAdminPort"] : ""),
                        (seen["zimbraMailSSLPort"] ? seen["zimbraMailSSLPort"] : ""),
                        (seen["zimbraMailProxySSLPort"] ? seen["zimbraMailProxySSLPort"] : ""),
                        (seen["zimbraMailPort"] ? seen["zimbraMailPort"] : ""),
                        (seen["zimbraMailProxyPort"] ? seen["zimbraMailProxyPort"] : "")
                }
            ' "$p_out" 2>/dev/null || true)"
        fi
        rm -f -- "$p_in" "$p_out"
    else
        rm -f -- "$p_in" "$p_out" 2>/dev/null || true
    fi

    if [[ -n "$parsed_ports" ]]; then
        IFS='|' read -r ZB_CFG_ADMIN_PORT ZB_CFG_SSL_PORT ZB_CFG_PROXY_SSL_PORT ZB_CFG_HTTP_PORT ZB_CFG_PROXY_HTTP_PORT <<< "$parsed_ports"
    fi

    # Fallback if batch output was empty
    if [[ -z "$ZB_CFG_ADMIN_PORT" && -z "$ZB_CFG_SSL_PORT" && -z "$ZB_CFG_HTTP_PORT" ]]; then
        ZB_CFG_ADMIN_PORT="$(zmprov -l gs "$srv_host" zimbraAdminPort 2>/dev/null | awk '/^zimbraAdminPort:/ {print $2; exit}')" || true
        [[ -n "$ZB_CFG_ADMIN_PORT" ]] || ZB_CFG_ADMIN_PORT="$(zmprov -l gcf zimbraAdminPort 2>/dev/null | awk '/^zimbraAdminPort:/ {print $2; exit}')" || true
        ZB_CFG_SSL_PORT="$(zmprov -l gs "$srv_host" zimbraMailSSLPort 2>/dev/null | awk '/^zimbraMailSSLPort:/ {print $2; exit}')" || true
        [[ -n "$ZB_CFG_SSL_PORT" ]] || ZB_CFG_SSL_PORT="$(zmprov -l gcf zimbraMailSSLPort 2>/dev/null | awk '/^zimbraMailSSLPort:/ {print $2; exit}')" || true
        ZB_CFG_PROXY_SSL_PORT="$(zmprov -l gcf zimbraMailProxySSLPort 2>/dev/null | awk '/^zimbraMailProxySSLPort:/ {print $2; exit}')" || true
        ZB_CFG_HTTP_PORT="$(zmprov -l gs "$srv_host" zimbraMailPort 2>/dev/null | awk '/^zimbraMailPort:/ {print $2; exit}')" || true
        [[ -n "$ZB_CFG_HTTP_PORT" ]] || ZB_CFG_HTTP_PORT="$(zmprov -l gcf zimbraMailPort 2>/dev/null | awk '/^zimbraMailPort:/ {print $2; exit}')" || true
        ZB_CFG_PROXY_HTTP_PORT="$(zmprov -l gcf zimbraMailProxyPort 2>/dev/null | awk '/^zimbraMailProxyPort:/ {print $2; exit}')" || true
    fi

    ZB_PORTS_LOADED=1
    return 0
}

zb_detect_admin_port() {
    if [[ -n "${ZB_ADMIN_PORT:-}" ]]; then
        printf '%s' "$ZB_ADMIN_PORT"
        return 0
    fi
    if [[ -n "${ZB_FORCE_ADMIN_PORT:-}" ]]; then
        ZB_ADMIN_PORT="$ZB_FORCE_ADMIN_PORT"
        printf '%s' "$ZB_ADMIN_PORT"
        return 0
    fi

    zb_load_zimbra_ports_once
    ZB_ADMIN_PORT="${ZB_CFG_ADMIN_PORT:-7071}"
    export ZB_ADMIN_PORT
    printf '%s' "$ZB_ADMIN_PORT"
}

# Resolve both ZB_REST_SCHEME (https|http) and ZB_REST_PORT in the caller's shell.
# Probes HTTPS (8443, 443) first, then automatically falls back to plain HTTP (8080, 80)
# for servers running without SSL (zimbraMailMode=http).
zb_resolve_rest_endpoint() {
    if [[ -n "${ZB_REST_PORT:-}" && -n "${ZB_REST_SCHEME:-}" ]]; then
        export ZB_REST_PORT ZB_REST_SCHEME
        return 0
    fi
    if [[ -n "${ZB_FORCE_REST_PORT:-}" ]]; then
        ZB_REST_PORT="$ZB_FORCE_REST_PORT"
        ZB_REST_SCHEME="${ZB_FORCE_REST_SCHEME:-https}"
        export ZB_REST_PORT ZB_REST_SCHEME
        return 0
    fi

    local cand srv_host code="" curl_rc=0 probe_host="127.0.0.1"
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    zb_load_zimbra_ports_once

    local -a https_cands=()
    [[ "$ZB_CFG_SSL_PORT" =~ ^[0-9]+$ ]] && https_cands+=("$ZB_CFG_SSL_PORT")
    https_cands+=("8443")
    [[ "$ZB_CFG_PROXY_SSL_PORT" =~ ^[0-9]+$ ]] && https_cands+=("$ZB_CFG_PROXY_SSL_PORT")
    https_cands+=("443")

    local -a http_cands=()
    [[ "$ZB_CFG_HTTP_PORT" =~ ^[0-9]+$ ]] && http_cands+=("$ZB_CFG_HTTP_PORT")
    http_cands+=("8080")
    [[ "$ZB_CFG_PROXY_HTTP_PORT" =~ ^[0-9]+$ ]] && http_cands+=("$ZB_CFG_PROXY_HTTP_PORT")
    http_cands+=("80")

    local -a probe_hosts=("127.0.0.1")
    if [[ -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
        probe_hosts+=("$srv_host")
    fi

    local fallback_scheme="" fallback_port=""
    for probe_host in "${probe_hosts[@]}"; do
        local -A tried_https=()
        for cand in "${https_cands[@]}"; do
            [[ -z "${tried_https[$cand]:-}" ]] || continue
            tried_https["$cand"]=1
            curl_rc=0
            code="$(curl -k -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
                "https://${probe_host}:${cand}/service/home/" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && code="000"
            if [[ "$code" =~ ^(200|400|401)$ ]]; then
                ZB_REST_SCHEME="https"
                ZB_REST_PORT="$cand"
                export ZB_REST_SCHEME ZB_REST_PORT
                return 0
            fi
            if [[ -z "$fallback_port" && "$code" =~ ^(302|403)$ ]]; then
                fallback_scheme="https"
                fallback_port="$cand"
            fi
        done

        # Fallback: probe plain HTTP endpoints (for HTTP-only servers with no SSL certificate)
        local -A tried_http=()
        for cand in "${http_cands[@]}"; do
            [[ -z "${tried_http[$cand]:-}" ]] || continue
            tried_http["$cand"]=1
            curl_rc=0
            code="$(curl -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
                "http://${probe_host}:${cand}/service/home/" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && code="000"
            if [[ "$code" =~ ^(200|400|401)$ ]]; then
                ZB_REST_SCHEME="http"
                ZB_REST_PORT="$cand"
                export ZB_REST_SCHEME ZB_REST_PORT
                return 0
            fi
            if [[ -z "$fallback_port" && "$code" =~ ^(302|403)$ ]]; then
                fallback_scheme="http"
                fallback_port="$cand"
            fi
        done
    done

    if [[ -n "$fallback_port" ]]; then
        ZB_REST_SCHEME="$fallback_scheme"
        ZB_REST_PORT="$fallback_port"
        export ZB_REST_SCHEME ZB_REST_PORT
        return 0
    fi

    ZB_REST_SCHEME="https"
    ZB_REST_PORT="${ZB_CFG_SSL_PORT:-8443}"
    export ZB_REST_SCHEME ZB_REST_PORT
    return 0
}

zb_detect_rest_port() {
    zb_resolve_rest_endpoint
    printf '%s' "$ZB_REST_PORT"
}

# SSL-resilient wrapper for `zmprov` write commands (cd, ca, ma, aaa, cdl, mdl, adla, adlm, csig, msig).
# Uses normal SOAP mode first; if local SSL cert fails Java PKIX validation (expired/missing/untrusted),
# automatically switches to direct LDAP mode (`zmprov -l`) for the rest of the session.
zb_zmprov_write() {
    if (( ZB_ZMPROV_USE_LDAP == 1 )); then
        zmprov -l "$@" </dev/null >/dev/null 2>&1
        return $?
    fi
    local err_f="" rc=0 err_txt=""
    err_f="$(mktemp "$ZB_RUN_DIR/.zmp_werr.XXXXXX" 2>/dev/null || printf '')"
    if [[ -n "$err_f" ]]; then
        if zmprov "$@" </dev/null >/dev/null 2>"$err_f"; then
            rm -f -- "$err_f"
            return 0
        else
            rc=$?
        fi
        err_txt="$(head -n 3 "$err_f" 2>/dev/null | tr '\r\n' ' ' || true)"
        rm -f -- "$err_f"
        if [[ "$err_txt" == *PKIX* || "$err_txt" == *SSLHandshakeException* || "$err_txt" == *CertPathValidatorException* || "$err_txt" == *CertificateException* || "$err_txt" == *ConnectException* ]]; then
            ZB_ZMPROV_USE_LDAP=1
            zb_log "WARNING: zmprov SOAP failed due to local SSL/PKIX error; switching LDAP restore writes to direct LDAP mode (zmprov -l)."
            zmprov -l "$@" </dev/null >/dev/null 2>&1
            return $?
        fi
        return "$rc"
    fi
    zmprov "$@" </dev/null >/dev/null 2>&1
}

_zb_zmprov_batch_chunk() {
    local chunk_file="$1"
    local chunk_rc=0 err_f="" err_txt=""
    err_f="$(mktemp "$ZB_RUN_DIR/.zmp_berr.XXXXXX" 2>/dev/null || printf '')"

    if (( ZB_ZMPROV_USE_LDAP == 1 )); then
        if [[ -n "$err_f" ]]; then
            zmprov -l -f "$chunk_file" </dev/null >/dev/null 2>"$err_f" || chunk_rc=$?
            if (( chunk_rc == 0 )) && ! grep -qE '^ERROR:|Exception:' "$err_f" 2>/dev/null; then
                rm -f -- "$err_f"
                return 0
            fi
            rm -f -- "$err_f"
        else
            if zmprov -l -f "$chunk_file" </dev/null >/dev/null 2>&1; then
                return 0
            fi
        fi
    else
        if [[ -n "$err_f" ]]; then
            zmprov -f "$chunk_file" </dev/null >/dev/null 2>"$err_f" || chunk_rc=$?
            err_txt="$(head -n 5 "$err_f" 2>/dev/null | tr '\r\n' ' ' || true)"
            if (( chunk_rc == 0 )) && ! grep -qE '^ERROR:|Exception:' "$err_f" 2>/dev/null; then
                rm -f -- "$err_f"
                return 0
            fi
            rm -f -- "$err_f"
            if [[ "$err_txt" == *PKIX* || "$err_txt" == *SSLHandshakeException* || "$err_txt" == *CertPathValidatorException* || "$err_txt" == *CertificateException* || "$err_txt" == *ConnectException* ]]; then
                ZB_ZMPROV_USE_LDAP=1
                zb_log "WARNING: zmprov SOAP batch failed due to local SSL/PKIX error; switching LDAP restore writes to direct LDAP mode (zmprov -l)."
                local ldap_err="" ldap_rc=0
                ldap_err="$(mktemp "$ZB_RUN_DIR/.zmp_berr.XXXXXX" 2>/dev/null || printf '')"
                if [[ -n "$ldap_err" ]]; then
                    zmprov -l -f "$chunk_file" </dev/null >/dev/null 2>"$ldap_err" || ldap_rc=$?
                    if (( ldap_rc == 0 )) && ! grep -qE '^ERROR:|Exception:' "$ldap_err" 2>/dev/null; then
                        rm -f -- "$ldap_err"
                        return 0
                    fi
                    rm -f -- "$ldap_err"
                elif zmprov -l -f "$chunk_file" </dev/null >/dev/null 2>&1; then
                    return 0
                fi
            fi
        else
            if zmprov -f "$chunk_file" </dev/null >/dev/null 2>&1; then
                return 0
            fi
        fi
    fi

    # Per-command fallback if one item in the chunk failed/conflicted
    local b_line="" fail_cnt=0
    local -a b_args=()
    local item_err="" item_rc=0
    item_err="$(mktemp "$ZB_RUN_DIR/.zmp_berr.XXXXXX" 2>/dev/null || printf '')"
    while IFS= read -r b_line || [[ -n "$b_line" ]]; do
        b_line="$(zb_trim "$b_line")"
        [[ -n "$b_line" && "$b_line" != '#'* ]] || continue
        read -r -a b_args <<< "$b_line"
        if (( ${#b_args[@]} > 0 )); then
            item_rc=0
            if [[ -n "$item_err" ]]; then
                : > "$item_err"
                if (( ZB_ZMPROV_USE_LDAP == 1 )); then
                    zmprov -l "${b_args[@]}" </dev/null >/dev/null 2>"$item_err" || item_rc=$?
                else
                    zmprov "${b_args[@]}" </dev/null >/dev/null 2>"$item_err" || item_rc=$?
                fi
                if (( item_rc != 0 )); then
                    case "${b_args[0]}" in
                        ca|cd|cdl|aaa|adla|adlm)
                            if grep -qE 'ALREADY_EXISTS|ACCOUNT_EXISTS|DOMAIN_EXISTS|DISTRIBUTION_LIST_EXISTS' "$item_err" 2>/dev/null; then
                                item_rc=0
                            fi
                            ;;
                    esac
                fi
            else
                zb_zmprov_write "${b_args[@]}" || item_rc=$?
            fi
            if (( item_rc != 0 )); then
                fail_cnt=$((fail_cnt + 1))
                if (( fail_cnt <= 5 )); then
                    local safe_cmd="${b_args[0]} ${b_args[1]:-}"
                    if [[ "${b_args[0]}" != "ca" && "${b_args[2]:-}" != "userPassword" ]]; then
                        safe_cmd="${safe_cmd} ${b_args[2]:-}"
                    fi
                    zb_warn "zmprov batch item failed (${safe_cmd})"
                fi
            fi
        fi
    done < "$chunk_file"
    [[ -n "$item_err" ]] && rm -f -- "$item_err"
    (( fail_cnt == 0 ))
}

# Execute a batch of single-line whitespace-safe `zmprov` write commands (cd, ca, userPassword,
# aaa, cdl, adla, adlm, zimbraIsAdminAccount, zimbraAccountStatus) in bounded chunks (<=200 lines)
# when >=2 commands are queued, automatically handling PKIX fallback and per-line retry on conflict.
zb_zmprov_batch() {
    local batch_file="$1"
    [[ -f "$batch_file" && -s "$batch_file" ]] || return 0

    local line_cnt=0
    line_cnt="$(awk 'NF && $1 !~ /^#/ { c++ } END { print c+0 }' "$batch_file" 2>/dev/null || printf '0')"
    (( line_cnt > 0 )) || return 0

    if (( line_cnt == 1 )); then
        local single_line=""
        local -a single_args=()
        while IFS= read -r single_line || [[ -n "$single_line" ]]; do
            single_line="$(zb_trim "$single_line")"
            [[ -n "$single_line" && "$single_line" != '#'* ]] || continue
            read -r -a single_args <<< "$single_line"
            (( ${#single_args[@]} > 0 )) && zb_zmprov_write "${single_args[@]}"
            return $?
        done < "$batch_file"
        return 0
    fi

    if (( line_cnt <= 200 )); then
        _zb_zmprov_batch_chunk "$batch_file"
        return $?
    fi

    local chunk_tmp="" overall_rc=0 ln="" ln_cnt=0
    chunk_tmp="$(mktemp "$ZB_RUN_DIR/.zmp_chunk.XXXXXX" 2>/dev/null || printf '')"
    if [[ -z "$chunk_tmp" ]]; then
        _zb_zmprov_batch_chunk "$batch_file"
        return $?
    fi

    while IFS= read -r ln || [[ -n "$ln" ]]; do
        [[ -n "$ln" ]] || continue
        printf '%s\n' "$ln" >> "$chunk_tmp"
        ln_cnt=$((ln_cnt + 1))
        if (( ln_cnt >= 200 )); then
            _zb_zmprov_batch_chunk "$chunk_tmp" || overall_rc=1
            : > "$chunk_tmp"
            ln_cnt=0
        fi
    done < "$batch_file"
    if (( ln_cnt > 0 )); then
        _zb_zmprov_batch_chunk "$chunk_tmp" || overall_rc=1
    fi
    rm -f -- "$chunk_tmp"
    return "$overall_rc"
}

# Flush Zimbra mailboxd in-memory LDAP cache over curl -k SOAP 1.1 (no Java PKIX dependency)
# so accounts/domains/statuses modified via `zmprov -l` are immediately visible to mailboxd.
zb_flush_zimbra_cache_soap() {
    local admin_tok=""
    if [[ -n "${ZB_AUTH_CFG_FILE:-}" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        admin_tok="$(awk -F'ZM_ADMIN_AUTH_TOKEN=' 'NF>1 { split($2, a, ";"); gsub(/[" \t\r\n]/, "", a[1]); print a[1]; exit }' "$ZB_AUTH_CFG_FILE" 2>/dev/null || true)"
    fi
    [[ -n "$admin_tok" ]] || admin_tok="$(zb_fetch_raw_admin_token 2>/dev/null || true)"
    [[ -n "$admin_tok" ]] || return 0

    local admin_port srv_host
    admin_port="$(zb_detect_admin_port)"
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    zb_ensure_state_dirs 2>/dev/null || return 0

    local scfg="" sreq=""
    scfg="$(mktemp "$ZB_RUN_DIR/.fc_cfg.XXXXXX" 2>/dev/null || printf '')"
    sreq="$(mktemp "$ZB_RUN_DIR/.fc_req.XXXXXX" 2>/dev/null || printf '')"
    [[ -n "$scfg" && -n "$sreq" ]] || { rm -f -- "$scfg" "$sreq"; return 0; }
    chmod 600 "$scfg" "$sreq"
    {
        printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">'
        printf '<soap:Header><context xmlns="urn:zimbra"><authToken>%s</authToken></context></soap:Header>' "$admin_tok"
        printf '<soap:Body><FlushCacheRequest xmlns="urn:zimbraAdmin"><cache type="account,domain,cos,group"/></FlushCacheRequest></soap:Body>'
        printf '</soap:Envelope>'
    } > "$sreq"
    {
        printf 'insecure\n'
        printf 'silent\n'
        printf 'header = "Host: %s"\n' "$srv_host"
        printf 'header = "Content-Type: text/xml; charset=utf-8"\n'
        printf 'header = "SOAPAction: \"\""\n'
        printf 'data-binary = "@%s"\n' "$sreq"
    } > "$scfg"

    local fresp=""
    fresp="$(curl -K "$scfg" --connect-timeout 5 --max-time 15 \
        "https://127.0.0.1:${admin_port}/service/admin/soap" 2>/dev/null || true)"
    if [[ -z "$fresp" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
        fresp="$(curl -K "$scfg" --connect-timeout 5 --max-time 15 \
            "https://${srv_host}:${admin_port}/service/admin/soap" 2>/dev/null || true)"
    fi
    if [[ -z "$fresp" ]]; then
        curl -K "$scfg" --connect-timeout 5 --max-time 15 \
            "http://127.0.0.1:${admin_port}/service/admin/soap" >/dev/null 2>&1 || true
    fi
    rm -f -- "$scfg" "$sreq"
    return 0
}

# Create destination mailbox subfolder via curl -k SOAP 1.1 CreateFolderRequest (bypasses Java PKIX)
zb_create_mailbox_subfolder_soap() {
    local user_tok="$1" subfolder_path="$2" rest_scheme="$3" port="$4" srv_host="$5"
    [[ -n "$user_tok" && -n "$subfolder_path" ]] || return 1
    zb_ensure_state_dirs 2>/dev/null || return 1

    local parent_id="1" seg esc_seg scfg="" sreq="" resp="" new_id=""
    local -a segs=()
    IFS='/' read -r -a segs <<< "$subfolder_path"
    for seg in "${segs[@]}"; do
        [[ -n "$seg" ]] || continue
        esc_seg="$(zb_xml_escape "$seg")"
        scfg="$(mktemp "$ZB_RUN_DIR/.cf_cfg.XXXXXX" 2>/dev/null || printf '')"
        sreq="$(mktemp "$ZB_RUN_DIR/.cf_req.XXXXXX" 2>/dev/null || printf '')"
        [[ -n "$scfg" && -n "$sreq" ]] || { rm -f -- "$scfg" "$sreq"; return 1; }
        chmod 600 "$scfg" "$sreq"
        {
            printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">'
            printf '<soap:Header><context xmlns="urn:zimbra"><authToken>%s</authToken></context></soap:Header>' "$user_tok"
            printf '<soap:Body><CreateFolderRequest xmlns="urn:zimbraMail"><folder l="%s" name="%s" fie="1"/></CreateFolderRequest></soap:Body>' "$parent_id" "$esc_seg"
            printf '</soap:Envelope>'
        } > "$sreq"
        {
            printf 'insecure\n'
            printf 'silent\n'
            printf 'header = "Host: %s"\n' "$srv_host"
            printf 'header = "Content-Type: text/xml; charset=utf-8"\n'
            printf 'header = "SOAPAction: \"\""\n'
            printf 'data-binary = "@%s"\n' "$sreq"
        } > "$scfg"

        resp="$(curl -K "$scfg" --connect-timeout 5 --max-time 15 \
            "${rest_scheme}://127.0.0.1:${port}/service/soap" 2>/dev/null || true)"
        if [[ -z "$resp" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
            resp="$(curl -K "$scfg" --connect-timeout 5 --max-time 15 \
                "${rest_scheme}://${srv_host}:${port}/service/soap" 2>/dev/null || true)"
        fi
        rm -f -- "$scfg" "$sreq"

        if [[ "$resp" != *"<CreateFolderResponse"* && "$resp" != *"<folder "* && "$resp" != *"ALREADY_EXISTS"* ]]; then
            return 1
        fi

        new_id="$(awk '
            match($0, /<folder[^>]*[ \t]id="[^"]+"/) {
                s = substr($0, RSTART, RLENGTH)
                if (match(s, /[ \t]id="[^"]+"/)) {
                    print substr(s, RSTART + 5, RLENGTH - 6)
                    exit
                }
            }
        ' <<< "$resp" || true)"
        if [[ -n "$new_id" ]]; then
            parent_id="$new_id"
        elif [[ "$resp" == *"ALREADY_EXISTS"* ]]; then
            # Folder already exists on server; check GetFolderRequest to resolve exact id for nested segments
            local gcfg="" greq="" gresp=""
            gcfg="$(mktemp "$ZB_RUN_DIR/.cf_cfg.XXXXXX" 2>/dev/null || printf '')"
            greq="$(mktemp "$ZB_RUN_DIR/.cf_req.XXXXXX" 2>/dev/null || printf '')"
            if [[ -n "$gcfg" && -n "$greq" ]]; then
                chmod 600 "$gcfg" "$greq"
                {
                    printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">'
                    printf '<soap:Header><context xmlns="urn:zimbra"><authToken>%s</authToken></context></soap:Header>' "$user_tok"
                    printf '<soap:Body><GetFolderRequest xmlns="urn:zimbraMail"><folder l="%s"/></GetFolderRequest></soap:Body>' "$parent_id"
                    printf '</soap:Envelope>'
                } > "$greq"
                {
                    printf 'insecure\n'
                    printf 'silent\n'
                    printf 'header = "Host: %s"\n' "$(zb_curl_escape "$srv_host")"
                    printf 'header = "Content-Type: text/xml; charset=utf-8"\n'
                    printf 'header = "SOAPAction: \"\""\n'
                    printf 'data-binary = "@%s"\n' "$(zb_curl_escape "$greq")"
                } > "$gcfg"
                gresp="$(curl -K "$gcfg" --connect-timeout 5 --max-time 15 "${rest_scheme}://127.0.0.1:${port}/service/soap" 2>/dev/null || true)"
                if [[ -z "$gresp" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
                    gresp="$(curl -K "$gcfg" --connect-timeout 5 --max-time 15 "${rest_scheme}://${srv_host}:${port}/service/soap" 2>/dev/null || true)"
                fi
                rm -f -- "$gcfg" "$greq"
                local resolved_id=""
                resolved_id="$(awk -v tgt="$seg" -v pid="$parent_id" '
                    BEGIN { RS="<folder "; FS=">" }
                    {
                        blk = $1
                        if (index(blk, "name=\"" tgt "\"") > 0 && index(blk, "l=\"" pid "\"") > 0 && match(blk, /(^|[ \t])id="[^"]+"/)) {
                            s = substr(blk, RSTART, RLENGTH)
                            sub(/^[ \t]*id="/, "", s)
                            sub(/"$/, "", s)
                            print s
                            exit
                        }
                    }
                ' <<< "$gresp" || true)"
                if [[ -n "$resolved_id" ]]; then
                    parent_id="$resolved_id"
                else
                    return 1
                fi
            else
                rm -f -- "$gcfg" "$greq"
                return 1
            fi
        fi
    done
    return 0
}

zb_is_soap_ssl_broken() {
    [[ "${ZB_SOAP_SSL_BROKEN:-0}" == "1" ]] && return 0
    if [[ "${ZB_SOAP_SSL_CACHE_ALLOW:-0}" == "1" && -n "${ZB_RUN_DIR:-}" && -f "$ZB_RUN_DIR/.soap_ssl_broken" ]]; then
        ZB_SOAP_SSL_BROKEN=1
        export ZB_SOAP_SSL_BROKEN
        return 0
    fi
    return 1
}

zb_cleanup_auth_token() {
    if [[ -n "${ZB_AUTH_CFG_FILE:-}" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        rm -f -- "$ZB_AUTH_CFG_FILE"
    fi
    if (( ${ZB_LOCK_ACQUIRED:-0} == 1 )) && [[ -n "${ZB_RUN_DIR:-}" && -f "$ZB_RUN_DIR/.soap_ssl_broken" ]]; then
        rm -f -- "$ZB_RUN_DIR/.soap_ssl_broken" 2>/dev/null || true
    fi
    ZB_AUTH_CFG_FILE=""
    ZB_AUTH_TOKEN_TIME=0
    ZB_AUTH_TOKEN_USES=0
    ZB_SOAP_SSL_BROKEN=0
    ZB_SOAP_SSL_CACHE_ALLOW=0
}

zb_fetch_raw_admin_token() {
    local token="" zmsoap_err_file="" zmsoap_err=""
    if ! zb_is_soap_ssl_broken && command -v zmsoap >/dev/null 2>&1; then
        zb_ensure_state_dirs 2>/dev/null || true
        zmsoap_err_file="$(mktemp "$ZB_RUN_DIR/.zmsoap_auth_err.XXXXXX" 2>/dev/null || printf '')"
        if [[ -n "$zmsoap_err_file" ]]; then
            token="$(zmsoap -z -v AuthRequest 2>"$zmsoap_err_file" | awk '
                match($0, /<authToken>[^<]+<\/authToken>/) {
                    s = substr($0, RSTART + 11, RLENGTH - 23)
                    print s
                    exit
                }
            ')" || true
            if [[ -z "$token" && -s "$zmsoap_err_file" ]]; then
                zmsoap_err="$(head -n 2 "$zmsoap_err_file" | tr '\r\n' ' ')"
            fi
            rm -f -- "$zmsoap_err_file"
        else
            token="$(zmsoap -z -v AuthRequest 2>/dev/null | awk '
                match($0, /<authToken>[^<]+<\/authToken>/) {
                    s = substr($0, RSTART + 11, RLENGTH - 23)
                    print s
                    exit
                }
            ')" || true
        fi
    fi

    # Fallback: native curl -k SOAP 1.1 AuthRequest using localconfig credentials.
    # Succeeds in ~10ms with 0 JVM and works even when local SSL cert fails Java PKIX validation
    # (e.g. expired or untrusted self-signed certificate on localhost:7071).
    if [[ -z "$token" ]] && command -v zmlocalconfig >/dev/null 2>&1; then
        if [[ -n "$zmsoap_err" ]]; then
            if [[ "$zmsoap_err" == *PKIX* || "$zmsoap_err" == *SSLHandshakeException* || "$zmsoap_err" == *CertPathValidatorException* || "$zmsoap_err" == *CertificateException* || "$zmsoap_err" == *ConnectException* ]]; then
                ZB_SOAP_SSL_BROKEN=1
                export ZB_SOAP_SSL_BROKEN
                local already_warned="$ZB_SOAP_SSL_WARNED"
                if [[ "${ZB_SOAP_SSL_CACHE_ALLOW:-0}" == "1" && -d "${ZB_RUN_DIR:-}" && -w "${ZB_RUN_DIR:-}" ]]; then
                    [[ -f "$ZB_RUN_DIR/.soap_ssl_broken" ]] && already_warned=1
                    : > "$ZB_RUN_DIR/.soap_ssl_broken" 2>/dev/null || true
                fi
                if [[ "$already_warned" == "0" ]]; then
                    ZB_SOAP_SSL_WARNED=1
                    zb_log "WARNING: Local Zimbra SSL certificate failed Java PKIX validation (${zmsoap_err}). Using curl -k SOAP auth; verify/renew certificate with 'zmcertmgr viewdeployedcrt'." >&2
                fi
            fi
        fi

        local lc_user="" lc_pass="" admin_port="" srv_host=""
        lc_user="$(zmlocalconfig -s -m nokey zimbra_ldap_user 2>/dev/null || printf 'zimbra')"
        lc_user="$(zb_trim "$lc_user")"
        [[ -n "$lc_user" ]] || lc_user="zimbra"
        lc_pass="$(zmlocalconfig -s -m nokey zimbra_ldap_password 2>/dev/null || printf '')"
        lc_pass="${lc_pass//$ZB_CR/}"
        lc_pass="${lc_pass//$ZB_NL/}"

        if [[ -n "$lc_pass" ]]; then
            admin_port="$(zb_detect_admin_port)"
            srv_host="${ZB_SERVER_HOST:-}"
            [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
            zb_ensure_state_dirs || return 1

            local auth_cfg="" auth_req=""
            auth_cfg="$(mktemp "$ZB_RUN_DIR/.soap_acfg.XXXXXX" 2>/dev/null || printf '')"
            auth_req="$(mktemp "$ZB_RUN_DIR/.soap_areq.XXXXXX" 2>/dev/null || printf '')"
            if [[ -n "$auth_cfg" && -n "$auth_req" ]]; then
                chmod 600 "$auth_cfg" "$auth_req"
                local esc_user esc_pass
                esc_user="$(zb_xml_escape "$lc_user")"
                esc_pass="$(zb_xml_escape "$lc_pass")"
                {
                    printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">'
                    printf '<soap:Body><AuthRequest xmlns="urn:zimbraAdmin"><name>%s</name><password>%s</password></AuthRequest></soap:Body>' "$esc_user" "$esc_pass"
                    printf '</soap:Envelope>'
                } > "$auth_req"
                {
                    printf 'insecure\n'
                    printf 'silent\n'
                    printf 'header = "Host: %s"\n' "$srv_host"
                    printf 'header = "Content-Type: text/xml; charset=utf-8"\n'
                    printf 'header = "SOAPAction: \"\""\n'
                    printf 'data-binary = "@%s"\n' "$auth_req"
                } > "$auth_cfg"

                local resp=""
                resp="$(curl -K "$auth_cfg" --connect-timeout 5 --max-time 15 \
                    "https://127.0.0.1:${admin_port}/service/admin/soap" 2>/dev/null || true)"
                if [[ -z "$resp" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
                    resp="$(curl -K "$auth_cfg" --connect-timeout 5 --max-time 15 \
                        "https://${srv_host}:${admin_port}/service/admin/soap" 2>/dev/null || true)"
                fi
                if [[ -z "$resp" ]]; then
                    resp="$(curl -K "$auth_cfg" --connect-timeout 5 --max-time 15 \
                        "http://127.0.0.1:${admin_port}/service/admin/soap" 2>/dev/null || true)"
                fi
                rm -f -- "$auth_cfg" "$auth_req"

                token="$(awk '
                    match($0, /<authToken>[^<]+<\/authToken>/) {
                        s = substr($0, RSTART + 11, RLENGTH - 23)
                        print s
                        exit
                    }
                ' <<< "$resp")" || true
            else
                rm -f -- "$auth_cfg" "$auth_req"
            fi
        fi
    fi

    token="$(zb_trim "$token")"
    [[ -n "$token" ]] || return 1
    printf '%s' "$token"
}

# Fetch a delegated user auth token via SOAP DelegateAuthRequest on admin port 7071
# so curl can stream the user's mailbox (/service/home/) natively at wire speed with 0 JVM instances.
# Exit codes: 0 = token emitted, 2 = account does not exist (NO_SUCH_ACCOUNT), 1 = other failure.
zb_fetch_delegated_token() {
    local email="$1"
    local admin_tok="${2:-}"
    if [[ -z "$admin_tok" ]]; then
        admin_tok="$(zb_fetch_raw_admin_token 2>/dev/null || true)"
    fi
    [[ -n "$admin_tok" ]] || return 1

    local admin_port srv_host
    admin_port="$(zb_detect_admin_port)"
    srv_host="${ZB_SERVER_HOST:-}"
    if [[ -z "$srv_host" ]]; then
        srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    fi
    zb_ensure_state_dirs || return 1

    local soap_cfg="" soap_req="" esc_email=""
    esc_email="$(zb_xml_escape "$email")"
    soap_cfg="$(mktemp "$ZB_RUN_DIR/.soap_cfg.XXXXXX" 2>/dev/null || printf '')"
    soap_req="$(mktemp "$ZB_RUN_DIR/.soap_req.XXXXXX" 2>/dev/null || printf '')"
    [[ -n "$soap_cfg" && -n "$soap_req" ]] || {
        rm -f -- "$soap_cfg" "$soap_req"
        return 1
    }
    chmod 600 "$soap_cfg" "$soap_req"

    # Use standard SOAP 1.1 Envelope for Zimbra SoapServlet compatibility
    {
        printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">'
        printf '<soap:Header><context xmlns="urn:zimbra"><authToken>%s</authToken></context></soap:Header>' "$admin_tok"
        printf '<soap:Body><DelegateAuthRequest xmlns="urn:zimbraAdmin"><account by="name">%s</account></DelegateAuthRequest></soap:Body>' "$esc_email"
        printf '</soap:Envelope>'
    } > "$soap_req"

    # Use standard text/xml; charset=utf-8 MIME type with empty SOAPAction header
    {
        printf 'insecure\n'
        printf 'silent\n'
        printf 'header = "Host: %s"\n' "$srv_host"
        printf 'header = "Content-Type: text/xml; charset=utf-8"\n'
        printf 'header = "SOAPAction: \"\""\n'
        printf 'data-binary = "@%s"\n' "$soap_req"
    } > "$soap_cfg"

    local resp=""
    resp="$(curl -K "$soap_cfg" \
        --connect-timeout 5 --max-time 15 \
        "https://127.0.0.1:${admin_port}/service/admin/soap" 2>/dev/null || true)"
    if [[ -z "$resp" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
        resp="$(curl -K "$soap_cfg" \
            --connect-timeout 5 --max-time 15 \
            "https://${srv_host}:${admin_port}/service/admin/soap" 2>/dev/null || true)"
    fi
    if [[ -z "$resp" ]]; then
        resp="$(curl -K "$soap_cfg" \
            --connect-timeout 5 --max-time 15 \
            "http://127.0.0.1:${admin_port}/service/admin/soap" 2>/dev/null || true)"
    fi

    rm -f -- "$soap_cfg" "$soap_req"

    local user_tok=""
    user_tok="$(awk '
        match($0, /<authToken>[^<]+<\/authToken>/) {
            s = substr($0, RSTART + 11, RLENGTH - 23)
            print s
            exit
        }
    ' <<< "$resp")" || true
    user_tok="$(zb_trim "$user_tok")"
    if [[ -n "$user_tok" ]]; then
        printf '%s' "$user_tok"
        return 0
    fi

    # If Zimbra SoapServlet already answered with an explicit SOAP Fault, do NOT waste CPU spawning a Java zmsoap JVM
    if [[ "$resp" == *"NO_SUCH_ACCOUNT"* ]]; then
        return 2
    fi
    if [[ "$resp" == *"Fault>"* || "$resp" == *":Fault"* ]]; then
        return 1
    fi

    # Fallback to zmsoap CLI ONLY if curl could not reach SOAP (empty/non-SOAP response) and SSL is healthy
    if [[ -z "$resp" ]] && ! zb_is_soap_ssl_broken && command -v zmsoap >/dev/null 2>&1; then
        local zmsoap_xml=""
        zmsoap_xml="$(zb_run_jvm_throttled zmsoap -z -v "/DelegateAuthRequest/account@by=name=${email}" 2>/dev/null || true)"
        user_tok="$(awk '
            match($0, /<authToken>[^<]+<\/authToken>/) {
                s = substr($0, RSTART + 11, RLENGTH - 23)
                print s
                exit
            }
        ' <<< "$zmsoap_xml")" || true
        user_tok="$(zb_trim "$user_tok")"
        if [[ -n "$user_tok" ]]; then
            printf '%s' "$user_tok"
            return 0
        fi
    fi

    return 1
}

zb_ensure_auth_cfg() {
    local force="${1:-0}"
    ZB_SOAP_SSL_CACHE_ALLOW=1
    export ZB_SOAP_SSL_CACHE_ALLOW
    local now
    now="$(date +%s)"
    if [[ "$force" != "1" && -n "$ZB_AUTH_CFG_FILE" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        if (( (now - ZB_AUTH_TOKEN_TIME) < 3600 )); then
            ZB_AUTH_TOKEN_USES=$((ZB_AUTH_TOKEN_USES + 1))
            return 0
        fi
    fi

    local token="" srv_host="" new_cfg=""
    if ! token="$(zb_fetch_raw_admin_token)"; then
        # If an existing auth cfg file is still present during a long parallel run (non-forced), keep it and back off 5m
        if [[ "$force" != "1" && -n "${ZB_AUTH_CFG_FILE:-}" && -f "$ZB_AUTH_CFG_FILE" ]]; then
            ZB_AUTH_TOKEN_TIME=$((now - 3300))
            return 0
        fi
        return 1
    fi
    srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    zb_ensure_state_dirs || return 1

    new_cfg="$(mktemp "$ZB_RUN_DIR/.zm_auth.XXXXXX")" || return 1
    chmod 600 "$new_cfg"
    {
        printf 'insecure\n'
        printf 'silent\n'
        printf 'header = "Host: %s"\n' "$(zb_curl_escape "$srv_host")"
        printf 'header = "Cookie: ZM_ADMIN_AUTH_TOKEN=%s; ZM_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$token")" "$(zb_curl_escape "$token")"
    } > "$new_cfg"
    # Note: previous $ZB_AUTH_CFG_FILE is intentionally retained until job exit cleanup
    # (`zb_cleanup_run_dir_temps`) so active parallel workers reading it never hit ENOENT.
    ZB_AUTH_CFG_FILE="$new_cfg"
    ZB_AUTH_TOKEN_TIME="$now"
    ZB_AUTH_TOKEN_USES=1
    return 0
}

# Unfold RFC-2849 LDIF continuation lines AND raw `zmprov -l ga` unindented multiline values.
# Output format: <attrName>\t<mode: plain|b64|nl>\t<payload>
zb_ldif_unfold() {
    local ldif_file="$1"
    awk '
        function is_multiline_attr(a) {
            return (a ~ /^(zimbraMailSieveScript|zimbraMailOutgoingSieveScript|zimbraPrefOutOfOfficeReply|zimbraNotes|zimbraPrefMailSignature|zimbraPrefMailSignatureHTML)$/)
        }
        function is_known_ldap_hdr(line) {
            return (line ~ /^(zimbra[A-Za-z0-9-]+|cn|sn|uid|mail|givenName|displayName|initials|company|title|description|telephoneNumber|mobile|street|postalCode|l|st|co|objectClass|userPassword|createTimestamp|modifyTimestamp|entryUUID|dn|o|ou|c|gn|facsimileTelephoneNumber|homePhone|pager|postalAddress|roomNumber|seeAlso|labeledURI)::?([ \t]|$)/)
        }
        function flush_line(   idx, rest, attr, mode) {
            if (buf == "" || substr(buf, 1, 1) == "#") { buf = ""; cur_attr = ""; is_b64 = 0; has_nl = 0; return }
            idx = index(buf, ":")
            if (idx <= 1) { buf = ""; cur_attr = ""; is_b64 = 0; has_nl = 0; return }
            attr = substr(buf, 1, idx - 1)
            rest = substr(buf, idx + 1)
            if (substr(rest, 1, 1) == ":") {
                mode = "b64"
                rest = substr(rest, 2)
            } else if (has_nl == 1) {
                mode = "nl"
            } else {
                mode = "plain"
            }
            sub(/^[ \t]+/, "", rest)
            print attr "\t" mode "\t" rest
            buf = ""
            cur_attr = ""
            is_b64 = 0
            has_nl = 0
        }
        BEGIN { cur_attr = ""; is_b64 = 0; has_nl = 0; in_members = 0 }
        {
            sub(/\r$/, "")
            if (in_members == 1) next
            if ($0 == "members") {
                flush_line()
                in_members = 1
                next
            }
            if (substr($0, 1, 1) == " ") {
                if (buf != "") {
                    if (is_b64 == 0 && is_multiline_attr(cur_attr)) {
                        buf = buf "__ZB_NL__" $0
                        has_nl = 1
                    } else {
                        buf = buf substr($0, 2)
                    }
                }
                next
            }
            if ($0 ~ /^[A-Za-z][A-Za-z0-9;-]*::?([ \t]|$)/) {
                if (buf != "" && is_b64 == 0 && is_multiline_attr(cur_attr) && !is_known_ldap_hdr($0)) {
                    buf = buf "__ZB_NL__" $0
                    has_nl = 1
                    next
                }
                flush_line()
                buf = $0
                idx0 = index(buf, ":")
                cur_attr = (idx0 > 1 ? substr(buf, 1, idx0 - 1) : "")
                is_b64 = (idx0 > 1 && substr(buf, idx0 + 1, 1) == ":" ? 1 : 0)
                has_nl = 0
                next
            }
            if ($0 ~ /^# name /) {
                flush_line()
                next
            }
            if ($0 == "" || substr($0, 1, 1) == "#") {
                # Real `zmprov -l ga` prints Sieve filters/notes unindented with # comments and blank lines
                if (is_b64 == 0 && is_multiline_attr(cur_attr)) {
                    buf = buf "__ZB_NL__" $0
                    has_nl = 1
                    next
                }
                flush_line()
                next
            }
            if (buf != "") {
                buf = buf "__ZB_NL__" $0
                has_nl = 1
            } else {
                flush_line()
            }
        }
        END { flush_line() }
    ' "$ldif_file"
}

zb_decode_field_to_stdout() {
    local mode="$1" payload="$2"
    if [[ "$mode" == "b64" ]]; then
        printf '%s' "$payload" | base64 -d 2>/dev/null || printf '%s' "$payload" | base64 --decode 2>/dev/null
    elif [[ "$mode" == "nl" ]]; then
        printf '%s' "${payload//__ZB_NL__/$ZB_NL}"
    else
        printf '%s' "$payload"
    fi
}

zb_encode_b64_single_line() {
    base64 2>/dev/null | tr -d '\r\n'
}

# Parse unfolded <email>.ldif and emit normalized restore artifacts:
# - passwords/<email>.shadow
# - aliases/<email>.txt
# - filters/<email>.sieve & filters/<email>.out.sieve
# - attributes/<email>.attrs  (each line: <attrName>\t<base64DecodedThenReencodedSingleLine>)
zb_extract_account_artifacts() {
    local ldif_file="$1" snap_dir="$2" email="$3"
    local out_root="${4:-$snap_dir}"
    zb_mkdir_secure \
        "$out_root/passwords" \
        "$out_root/aliases" \
        "$out_root/filters" \
        "$out_root/attributes" || return 1

    local unfolded
    unfolded="$(mktemp "$ZB_RUN_DIR/.ldif_unfold.XXXXXX")" || return 1
    zb_ldif_unfold "$ldif_file" > "$unfolded"

    local attr mode payload decoded b64_line
    : > "$out_root/aliases/$email.txt"
    : > "$out_root/attributes/$email.attrs"

    while IFS=$'\t' read -r attr mode payload <&3; do
        [[ -n "$attr" ]] || continue
        case "$attr" in
            userPassword)
                decoded="$(zb_decode_field_to_stdout "$mode" "$payload")"
                if [[ -n "$decoded" ]]; then
                    printf '%s\n' "$decoded" > "$out_root/passwords/$email.shadow"
                fi
                ;;
            zimbraMailAlias)
                decoded="$(zb_decode_field_to_stdout "$mode" "$payload")"
                [[ -n "$decoded" ]] && printf '%s\n' "$decoded" >> "$out_root/aliases/$email.txt"
                ;;
            zimbraMailSieveScript)
                zb_decode_field_to_stdout "$mode" "$payload" > "$out_root/filters/$email.sieve"
                ;;
            zimbraMailOutgoingSieveScript)
                zb_decode_field_to_stdout "$mode" "$payload" > "$out_root/filters/$email.out.sieve"
                ;;
            displayName|givenName|sn|initials|company|title|description|zimbraMailQuota|zimbraAccountStatus|zimbraPrefFromDisplay|zimbraPrefMailForwardingAddress|zimbraMailForwardingAddress|zimbraPrefMailLocalDeliveryDisabled|zimbraPrefReplyToAddress|zimbraPrefTimeZoneId|zimbraNotes|zimbraIsAdminAccount|zimbraIsDelegatedAdminAccount|zimbraHideInGal|zimbraPasswordMustChange|zimbraPasswordLocked|telephoneNumber|mobile|street|postalCode|l|st|co|zimbraPrefOutOfOfficeReplyEnabled|zimbraPrefOutOfOfficeReply|zimbraPrefOutOfOfficeFromDate|zimbraPrefOutOfOfficeUntilDate)
                if [[ "$mode" == "b64" ]]; then
                    b64_line="${payload//[[:space:]]/}"
                elif [[ "$mode" == "nl" ]]; then
                    b64_line="$(printf '%s' "${payload//__ZB_NL__/$ZB_NL}" | zb_encode_b64_single_line)"
                else
                    b64_line="$(printf '%s' "$payload" | zb_encode_b64_single_line)"
                fi
                if [[ -n "$b64_line" ]]; then
                    printf '%s\t%s\n' "$attr" "$b64_line" >> "$out_root/attributes/$email.attrs"
                fi
                ;;
        esac
    done 3< "$unfolded"

    rm -f -- "$unfolded"
    [[ -s "$out_root/aliases/$email.txt" ]] || rm -f -- "$out_root/aliases/$email.txt"
    [[ -s "$out_root/attributes/$email.attrs" ]] || rm -f -- "$out_root/attributes/$email.attrs"
    [[ -s "$out_root/passwords/$email.shadow" ]] || rm -f -- "$out_root/passwords/$email.shadow"
    [[ -s "$out_root/filters/$email.sieve" ]] || rm -f -- "$out_root/filters/$email.sieve"
    [[ -s "$out_root/filters/$email.out.sieve" ]] || rm -f -- "$out_root/filters/$email.out.sieve"
    return 0
}

# Parse unfolded <dl>.ldif and emit normalized restore artifacts:
# - dl/<dl>.attrs   (each line: <attrName>\t<base64DecodedThenReencodedSingleLine>)
# - dl/<dl>.aliases (each line: <aliasAddress>)
# - dl/<dl>.members (each line: <memberAddress>)
zb_extract_dl_artifacts() {
    local ldif_file="$1" snap_dir="$2" dl="$3"
    local out_root="${4:-$snap_dir}"
    zb_mkdir_secure "$out_root/dl" || return 1

    [[ -f "$ldif_file" ]] || return 0

    local unfolded
    unfolded="$(mktemp "$ZB_RUN_DIR/.ldif_dl_unfold.XXXXXX")" || return 1
    zb_ldif_unfold "$ldif_file" > "$unfolded"

    local attr mode payload decoded b64_line
    : > "$out_root/dl/${dl}.attrs"
    : > "$out_root/dl/${dl}.aliases"

    local extra_members_file
    extra_members_file="$(mktemp "$ZB_RUN_DIR/.dl_mem.XXXXXX")" || { rm -f -- "$unfolded"; return 1; }

    while IFS=$'\t' read -r attr mode payload <&3; do
        [[ -n "$attr" ]] || continue
        case "$attr" in
            zimbraMailAlias)
                decoded="$(zb_decode_field_to_stdout "$mode" "$payload")"
                decoded="$(zb_trim "$decoded")"
                if [[ -n "$decoded" && "$decoded" != "$dl" ]]; then
                    printf '%s\n' "$decoded" >> "$out_root/dl/${dl}.aliases"
                fi
                ;;
            zimbraMailForwardingAddress)
                decoded="$(zb_decode_field_to_stdout "$mode" "$payload")"
                decoded="$(zb_trim "$decoded")"
                [[ -n "$decoded" ]] && printf '%s\n' "$decoded" >> "$extra_members_file"
                ;;
            displayName|description|zimbraNotes|zimbraMailStatus|zimbraHideInGal|zimbraDistributionListSubscriptionPolicy|zimbraDistributionListUnsubscriptionPolicy|zimbraOwner|zimbraPrefReplyToAddress)
                if [[ "$mode" == "b64" ]]; then
                    b64_line="${payload//[[:space:]]/}"
                elif [[ "$mode" == "nl" ]]; then
                    b64_line="$(printf '%s' "${payload//__ZB_NL__/$ZB_NL}" | zb_encode_b64_single_line)"
                else
                    b64_line="$(printf '%s' "$payload" | zb_encode_b64_single_line)"
                fi
                if [[ -n "$b64_line" ]]; then
                    printf '%s\t%s\n' "$attr" "$b64_line" >> "$out_root/dl/${dl}.attrs"
                fi
                ;;
        esac
    done 3< "$unfolded"

    rm -f -- "$unfolded"

    # Also extract members section if present at bottom of gdl output
    awk '
        BEGIN { in_members = 0 }
        /^members$/ { in_members = 1; next }
        in_members && /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z][A-Za-z]+$/ { print }
    ' "$ldif_file" >> "$extra_members_file" || true

    if [[ -s "$out_root/dl/${dl}.members" ]]; then
        cat "$out_root/dl/${dl}.members" >> "$extra_members_file"
    fi
    if [[ -s "$extra_members_file" ]]; then
        LC_ALL=C sort -u "$extra_members_file" > "$out_root/dl/${dl}.members"
    fi
    rm -f -- "$extra_members_file"

    [[ -s "$out_root/dl/${dl}.aliases" ]] || rm -f -- "$out_root/dl/${dl}.aliases"
    [[ -s "$out_root/dl/${dl}.attrs" ]] || rm -f -- "$out_root/dl/${dl}.attrs"
    return 0
}

# Parse raw `zmprov -l gsig` output file into normalized `signatures/<email>.sigs` format:
# <b64(sigName)>\t<attr: zimbraPrefMailSignatureHTML|zimbraPrefMailSignature>\t<b64(sigContent)>
zb_parse_gsig_raw_file() {
    local raw="$1" out_file="$2"
    [[ -s "$raw" ]] || return 0

    local parsed
    parsed="$(mktemp "$ZB_RUN_DIR/.gsig_parsed.XXXXXX")" || return 1
    awk '
        function emit_entry(   idx, attr, rest, mode) {
            if (buf == "") return
            idx = index(buf, ":")
            if (idx > 1) {
                attr = substr(buf, 1, idx - 1)
                rest = substr(buf, idx + 1)
                if (substr(rest, 1, 1) == ":") { mode = "b64"; rest = substr(rest, 2) }
                else if (has_nl == 1) { mode = "nl" }
                else { mode = "plain" }
                sub(/^[ \t]+/, "", rest)
                print block_id "\t" attr "\t" mode "\t" rest
            }
            buf = ""
            cur_attr = ""
            is_b64 = 0
            has_nl = 0
        }
        BEGIN { block_id = 0; cur_attr = ""; is_b64 = 0; has_nl = 0 }
        {
            sub(/\r$/, "")
            if ($0 ~ /^# name /) {
                emit_entry()
                block_id++
                next
            }
            if (substr($0, 1, 1) == " ") {
                if (buf != "") {
                    if (is_b64 == 0 && cur_attr ~ /^(zimbraPrefMailSignatureHTML|zimbraPrefMailSignature)$/) {
                        buf = buf "__ZB_NL__" $0
                        has_nl = 1
                    } else {
                        buf = buf substr($0, 2)
                    }
                }
                next
            }
            if ($0 ~ /^(zimbraSignatureName|zimbraSignatureId|zimbraPrefMailSignatureHTML|zimbraPrefMailSignature|objectClass|cn)::?([ \t]|$)/) {
                emit_entry()
                buf = $0
                idx0 = index(buf, ":")
                cur_attr = (idx0 > 1 ? substr(buf, 1, idx0 - 1) : "")
                is_b64 = (idx0 > 1 && substr(buf, idx0 + 1, 1) == ":" ? 1 : 0)
                has_nl = 0
                next
            }
            if ($0 == "" || substr($0, 1, 1) == "#") {
                if (is_b64 == 0 && cur_attr ~ /^(zimbraPrefMailSignatureHTML|zimbraPrefMailSignature)$/) {
                    buf = buf "__ZB_NL__" $0
                    has_nl = 1
                    next
                }
                emit_entry()
                next
            }
            if (buf != "") {
                buf = buf "__ZB_NL__" $0
                has_nl = 1
            } else {
                emit_entry()
            }
        }
        END { emit_entry() }
    ' "$raw" > "$parsed"

    : > "$out_file"
    local cur_blk="" sig_name="" html_b64="" text_b64=""
    local blk attr mode payload val_b64
    flush_sig_block() {
        [[ -n "$sig_name" ]] || return 0
        local name_b64
        name_b64="$(printf '%s' "$sig_name" | zb_encode_b64_single_line)"
        if [[ -n "$html_b64" ]]; then
            printf '%s\tzimbraPrefMailSignatureHTML\t%s\n' "$name_b64" "$html_b64" >> "$out_file"
        fi
        if [[ -n "$text_b64" ]]; then
            printf '%s\tzimbraPrefMailSignature\t%s\n' "$name_b64" "$text_b64" >> "$out_file"
        fi
    }

    while IFS=$'\t' read -r blk attr mode payload <&3; do
        [[ -n "$blk" ]] || continue
        if [[ "$blk" != "$cur_blk" ]]; then
            flush_sig_block
            cur_blk="$blk"
            sig_name=""
            html_b64=""
            text_b64=""
        fi
        case "$attr" in
            zimbraSignatureName)
                sig_name="$(zb_decode_field_to_stdout "$mode" "$payload")"
                ;;
            zimbraPrefMailSignatureHTML)
                if [[ "$mode" == "b64" ]]; then
                    val_b64="${payload//[[:space:]]/}"
                elif [[ "$mode" == "nl" ]]; then
                    val_b64="$(printf '%s' "${payload//__ZB_NL__/$ZB_NL}" | zb_encode_b64_single_line)"
                else
                    val_b64="$(printf '%s' "$payload" | zb_encode_b64_single_line)"
                fi
                html_b64="$val_b64"
                ;;
            zimbraPrefMailSignature)
                if [[ "$mode" == "b64" ]]; then
                    val_b64="${payload//[[:space:]]/}"
                elif [[ "$mode" == "nl" ]]; then
                    val_b64="$(printf '%s' "${payload//__ZB_NL__/$ZB_NL}" | zb_encode_b64_single_line)"
                else
                    val_b64="$(printf '%s' "$payload" | zb_encode_b64_single_line)"
                fi
                text_b64="$val_b64"
                ;;
        esac
    done 3< "$parsed"
    flush_sig_block

    rm -f -- "$parsed"
    [[ -s "$out_file" ]] || rm -f -- "$out_file"
    return 0
}

# Export account signatures using `zmprov -l gsig <email>` (NOT `gs` which is getServer!)
zb_export_account_signatures() {
    local email="$1" out_file="$2"
    local raw
    raw="$(mktemp "$ZB_RUN_DIR/.gsig.XXXXXX")" || return 1
    if ! zmprov -l gsig "$email" </dev/null > "$raw" 2>/dev/null || [[ ! -s "$raw" ]]; then
        rm -f -- "$raw"
        return 0
    fi
    zb_parse_gsig_raw_file "$raw" "$out_file"
    rm -f -- "$raw"
    return 0
}

# Batch-export signatures for multiple accounts in a single `zmprov -l -f` JVM invocation
# instead of spawning 1 JVM per account (cuts 350-account signature export from ~35m to ~3s).
zb_export_signatures_batch() {
    local acc_list_file="$1" sig_out_dir="$2"
    [[ -s "$acc_list_file" ]] || return 0
    zb_mkdir_secure "$sig_out_dir" || return 1

    local cnt=0
    cnt="$(wc -l < "$acc_list_file" | awk '{print $1}')"
    if (( cnt <= 1 )); then
        local single_email=""
        read -r single_email < "$acc_list_file" || true
        [[ -n "$single_email" ]] && zb_export_account_signatures "$single_email" "$sig_out_dir/${single_email}.sigs" || true
        return 0
    fi

    local batch_in batch_out raw_dir
    batch_in="$(mktemp "$ZB_RUN_DIR/.gsig_batch.XXXXXX")" || return 1
    batch_out="$(mktemp "$ZB_RUN_DIR/.gsig_bout.XXXXXX")" || { rm -f -- "$batch_in"; return 1; }
    raw_dir="$(mktemp -d "$ZB_RUN_DIR/.gsig_raws.XXXXXX")" || { rm -f -- "$batch_in" "$batch_out"; return 1; }

    awk 'NF { print "ga " $1 " mail\ngsig " $1 }' "$acc_list_file" > "$batch_in"
    zmprov -l -f "$batch_in" </dev/null > "$batch_out" 2>/dev/null || true

    local split_ok=0
    if [[ -s "$batch_out" ]]; then
        local seen_markers=0
        seen_markers="$(awk -v acc_file="$acc_list_file" -v raw_dir="$raw_dir" '
            BEGIN {
                while ((getline a < acc_file) > 0) {
                    sub(/\r$/, "", a)
                    if (a != "") wanted[a] = 1
                }
                close(acc_file)
                cur_out = ""
                in_marker = 0
                pend_hdr = ""
                pend_who = ""
                markers = 0
            }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^(prov>[ \t]*)+/, "", line)
                if (line ~ /^(ga|gsig)[ \t]+/) next
                if (pend_hdr != "") {
                    if (line == "") next
                    if (line ~ /^mail:/) {
                        if (cur_out != "") close(cur_out)
                        cur_out = raw_dir "/" pend_who ".raw"
                        in_marker = 1
                        markers++
                        pend_hdr = ""
                        pend_who = ""
                    } else {
                        if (cur_out != "") print pend_hdr >> cur_out
                        pend_hdr = ""
                        pend_who = ""
                        in_marker = 0
                    }
                }
                if (line ~ /^# name /) {
                    split(line, p, /[ \t]+/)
                    if (p[3] != "" && (p[3] in wanted)) {
                        pend_hdr = line
                        pend_who = p[3]
                        next
                    }
                    in_marker = 0
                }
                if (in_marker == 1) {
                    if (line ~ /^mail:/ || line == "") next
                    in_marker = 0
                }
                if (cur_out != "") print line >> cur_out
            }
            END {
                if (pend_hdr != "" && cur_out != "") print pend_hdr >> cur_out
                if (cur_out != "") close(cur_out)
                print markers
            }
        ' "$batch_out")" || seen_markers=0

        if [[ "$seen_markers" =~ ^[0-9]+$ ]] && (( 10#$seen_markers > 0 )); then
            local had_nullglob=0
            shopt -q nullglob && had_nullglob=1
            shopt -s nullglob
            local -a raw_files=("$raw_dir"/*.raw)
            (( had_nullglob == 1 )) || shopt -u nullglob
            if (( ${#raw_files[@]} > 0 )); then
                local rf em
                for rf in "${raw_files[@]}"; do
                    em="${rf##*/}"
                    em="${em%.raw}"
                    [[ -s "$rf" ]] && zb_parse_gsig_raw_file "$rf" "$sig_out_dir/${em}.sigs" || true
                done
            fi
            split_ok=1
        fi
    fi

    rm -rf -- "$batch_in" "$batch_out" "$raw_dir"

    if (( split_ok == 0 )); then
        local em
        while IFS= read -r em <&3; do
            [[ -n "$em" ]] || continue
            zb_export_account_signatures "$em" "$sig_out_dir/${em}.sigs" || true
        done 3< "$acc_list_file"
    fi
    return 0
}

# List all non-system Zimbra user accounts (including active, locked, lockout, maintenance, closed)
# while excluding internal system/resource accounts (galsync, spam, ham, virus-quarantine, calendar resources).
zb_list_active_accounts() {
    local out_file="$1"
    local raw
    raw="$(mktemp "$ZB_RUN_DIR/.acc_raw.XXXXXX")" || return 1
    if ! zmprov -l sa '(&(objectClass=zimbraAccount)(!(zimbraIsSystemAccount=TRUE))(!(zimbraIsSystemResource=TRUE))(!(objectClass=zimbraCalendarResource)))' > "$raw" 2>/dev/null || [[ ! -s "$raw" ]]; then
        zmprov -l gaa > "$raw" || { rm -f -- "$raw"; return 1; }
    fi
    LC_ALL=C sort -u "$raw" | tr -d '\r' | awk '
        /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z][A-Za-z]+$/ &&
        !/^(galsync\.|spam\.|ham\.|virus-quarantine\.)/ { print }
    ' > "$out_file"
    rm -f -- "$raw"
    return 0
}

# Throttle heavy Java CLI (`zmmailbox`, fallback `zmsoap`) to serialize execution
# (at most 1 JVM at a time) so fallback execution across parallel workers cannot cause CPU spikes.
zb_run_jvm_throttled() {
    if command -v flock >/dev/null 2>&1 && [[ -d "$ZB_RUN_DIR" && ! -L "$ZB_RUN_DIR" ]]; then
        local slot_lock="$ZB_RUN_DIR/.jvm_worker.lock"
        (
            exec 6>"$slot_lock" || exit 1
            flock 6
            "$@"
        )
    else
        "$@"
    fi
}

zb_run_zmmailbox_throttled() {
    zb_run_jvm_throttled zmmailbox "$@"
}

# Export mailbox .tgz for full or incremental mode.
# Returns:
#   0 -> success (either valid .tgz created, or empty-delta marker created when incremental has 0 items)
#   2 -> account no longer exists on server (deleted mid-backup: NO_SUCH_ACCOUNT)
#   1 -> failed after retries
zb_export_mailbox_archive() {
    local email="$1"
    local out_tgz="$2"
    local mode="$3"              # full | incr
    local query_from_epoch="${4:-0}"
    local auth_cfg="${5:-}"      # optional shared curl -K file

    local rest_query="/?fmt=tgz"
    if [[ "$mode" == "incr" ]]; then
        local epoch_ms="${query_from_epoch}000"
        rest_query="/?fmt=tgz&query=after:${epoch_ms}"
    fi

    local port rest_scheme attempt=1 http_code="" ok=0 empty_delta=0 entry_cnt=""
    local cur_auth_cfg="$auth_cfg" priv_auth_cfg="" uauth_cfg=""
    local last_http_code="" last_zmm_err="" zmm_rc=0 del_rc=0
    ZB_LAST_EXPORT_ERR=""
    zb_resolve_rest_endpoint
    port="$ZB_REST_PORT"
    rest_scheme="${ZB_REST_SCHEME:-https}"

    local srv_host="" acct_host="" ldif_hint=""
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    if [[ "$out_tgz" == */mailboxes/*.tgz ]]; then
        ldif_hint="${out_tgz%/mailboxes/*}/accounts/${email}.ldif"
    fi
    if [[ ! -f "$ldif_hint" && -n "${ZB_DELTA_LDIF_DIR:-}" && -f "${ZB_DELTA_LDIF_DIR}/${email}.ldif" ]]; then
        ldif_hint="${ZB_DELTA_LDIF_DIR}/${email}.ldif"
    fi
    if [[ -n "$ldif_hint" && -f "$ldif_hint" ]]; then
        acct_host="$(awk '/^zimbraMailHost:/ { print $2; exit }' "$ldif_hint" 2>/dev/null | tr -d '\r' || true)"
    fi
    local eff_host="$srv_host"
    if [[ -n "$acct_host" && "$acct_host" != "127.0.0.1" && "$acct_host" != "localhost" ]]; then
        eff_host="$acct_host"
    fi

    local admin_tok="" user_tok=""
    if [[ -n "$auth_cfg" && -f "$auth_cfg" ]]; then
        admin_tok="$(awk -F'ZM_ADMIN_AUTH_TOKEN=' 'NF>1 { split($2, a, ";"); gsub(/[" \t\r\n]/, "", a[1]); print a[1]; exit }' "$auth_cfg" 2>/dev/null || true)"
        if [[ -z "$admin_tok" ]]; then
            admin_tok="$(zb_fetch_raw_admin_token 2>/dev/null || true)"
        fi

        if [[ -n "$admin_tok" ]]; then
            del_rc=0
            user_tok="$(zb_fetch_delegated_token "$email" "$admin_tok" 2>/dev/null)" || del_rc=$?
            if (( del_rc == 2 )); then
                if ! zmprov -l ga "$email" zimbraId </dev/null >/dev/null 2>&1; then
                    ZB_LAST_EXPORT_ERR="NO_SUCH_ACCOUNT"
                    return 2
                fi
            fi
        fi

        if [[ -n "$user_tok" ]]; then
            uauth_cfg="$(mktemp "$ZB_RUN_DIR/.uauth.XXXXXX" 2>/dev/null || printf '')"
            if [[ -n "$uauth_cfg" ]]; then
                chmod 600 "$uauth_cfg"
                {
                    printf 'insecure\n'
                    printf 'silent\n'
                    printf 'header = "Host: %s"\n' "$(zb_curl_escape "$eff_host")"
                    printf 'header = "Cookie: ZM_AUTH_TOKEN=%s; ZM_ADMIN_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$user_tok")" "$(zb_curl_escape "$admin_tok")"
                } > "$uauth_cfg"
                cur_auth_cfg="$uauth_cfg"
            fi
        fi
    fi

    local export_max_time
    export_max_time="$(zb_effective_timeout "${ZB_EXPORT_MAX_TIME:-${EXPORT_MAX_TIME:-}}" 7200)"
    local curl_rc=0
    while (( attempt <= 3 )); do
        rm -f -- "$out_tgz"
        http_code=""
        if [[ -n "$cur_auth_cfg" && -f "$cur_auth_cfg" ]]; then
            local target_url_host="127.0.0.1"
            curl_rc=0
            http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                --connect-timeout 30 --max-time "$export_max_time" \
                "${rest_scheme}://${target_url_host}:${port}/service/home/${email}${rest_query}" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && http_code="000"
            [[ -n "$http_code" ]] || http_code="000"

            if [[ "$http_code" == "000" && -n "$eff_host" && "$eff_host" != "127.0.0.1" && "$eff_host" != "localhost" ]]; then
                rm -f -- "$out_tgz"
                target_url_host="$eff_host"
                curl_rc=0
                http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                    --connect-timeout 30 --max-time "$export_max_time" \
                    "${rest_scheme}://${target_url_host}:${port}/service/home/${email}${rest_query}" 2>/dev/null)" || curl_rc=$?
                (( curl_rc != 0 )) && http_code="000"
                [[ -n "$http_code" ]] || http_code="000"
            elif [[ ( "$http_code" == "302" || "$http_code" == "307" || "$http_code" == "404" || "$http_code" == "502" ) && -n "$acct_host" && "$acct_host" != "$srv_host" && "$acct_host" != "127.0.0.1" && "$acct_host" != "localhost" ]]; then
                rm -f -- "$out_tgz"
                target_url_host="$acct_host"
                curl_rc=0
                http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                    --connect-timeout 30 --max-time "$export_max_time" \
                    "${rest_scheme}://${target_url_host}:${port}/service/home/${email}${rest_query}" 2>/dev/null)" || curl_rc=$?
                (( curl_rc != 0 )) && http_code="000"
                [[ -n "$http_code" ]] || http_code="000"
            fi
            if [[ "$http_code" == "404" ]]; then
                if ! zmprov -l ga "$email" zimbraId </dev/null >/dev/null 2>&1; then
                    rm -f -- "$out_tgz"
                    [[ -n "$uauth_cfg" ]] && rm -f -- "$uauth_cfg"
                    [[ -n "$priv_auth_cfg" ]] && rm -f -- "$priv_auth_cfg"
                    ZB_LAST_EXPORT_ERR="NO_SUCH_ACCOUNT"
                    return 2
                fi
            fi
            if [[ "$http_code" == "401" ]]; then
                local fresh_tok=""
                fresh_tok="$(zb_fetch_raw_admin_token 2>/dev/null || true)"
                if [[ -n "$fresh_tok" ]]; then
                    local fresh_user_tok=""
                    fresh_user_tok="$(zb_fetch_delegated_token "$email" "$fresh_tok" 2>/dev/null || true)"
                    [[ -n "$priv_auth_cfg" ]] && rm -f -- "$priv_auth_cfg"
                    priv_auth_cfg="$(mktemp "$ZB_RUN_DIR/.zm_auth_w.XXXXXX" 2>/dev/null || printf '')"
                    if [[ -n "$priv_auth_cfg" ]]; then
                        chmod 600 "$priv_auth_cfg"
                        if [[ -n "$fresh_user_tok" ]]; then
                            {
                                printf 'insecure\n'
                                printf 'silent\n'
                                printf 'header = "Host: %s"\n' "$(zb_curl_escape "$eff_host")"
                                printf 'header = "Cookie: ZM_AUTH_TOKEN=%s; ZM_ADMIN_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$fresh_user_tok")" "$(zb_curl_escape "$fresh_tok")"
                            } > "$priv_auth_cfg"
                        else
                            {
                                printf 'insecure\n'
                                printf 'silent\n'
                                printf 'header = "Host: %s"\n' "$(zb_curl_escape "$eff_host")"
                                printf 'header = "Cookie: ZM_ADMIN_AUTH_TOKEN=%s; ZM_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$fresh_tok")" "$(zb_curl_escape "$fresh_tok")"
                            } > "$priv_auth_cfg"
                        fi
                        cur_auth_cfg="$priv_auth_cfg"
                        rm -f -- "$out_tgz"
                        curl_rc=0
                        http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                            --connect-timeout 30 --max-time "$export_max_time" \
                            "${rest_scheme}://${target_url_host}:${port}/service/home/${email}${rest_query}" 2>/dev/null)" || curl_rc=$?
                        (( curl_rc != 0 )) && http_code="000"
                        [[ -n "$http_code" ]] || http_code="000"
                    fi
                fi
            fi
            last_http_code="$http_code"
            if [[ "$http_code" == "204" && "$mode" == "incr" ]]; then
                rm -f -- "$out_tgz"
                empty_delta=1
                ok=1
                break
            fi
            if [[ "$http_code" == "200" && -f "$out_tgz" ]]; then
                if [[ ! -s "$out_tgz" && "$mode" == "incr" ]]; then
                    rm -f -- "$out_tgz"
                    empty_delta=1
                    ok=1
                    break
                fi
                if gzip -t "$out_tgz" 2>/dev/null; then
                    local sz=0
                    sz="$(wc -c < "$out_tgz" 2>/dev/null || printf '0')"
                    sz="${sz//[[:space:]]/}"
                    if [[ "$mode" == "incr" ]] && [[ "$sz" =~ ^[0-9]+$ ]] && (( sz < 1024 )); then
                        local tar_list="" tar_rc=0
                        tar_list="$(tar -tzf "$out_tgz" 2>/dev/null)" || tar_rc=$?
                        if (( tar_rc == 0 )); then
                            if [[ -z "$tar_list" ]]; then
                                rm -f -- "$out_tgz"
                                empty_delta=1
                            fi
                            ok=1
                            break
                        fi
                    else
                        ok=1
                        break
                    fi
                fi
            fi
        fi

        # Fallback via throttled zmmailbox CLI (serialized to max 1 concurrent JVM)
        rm -f -- "$out_tgz"
        local zmm_err_log=""
        zmm_err_log="$(mktemp "$ZB_RUN_DIR/.zmm_err.XXXXXX" 2>/dev/null || printf '%s/.zmm_err.%s.%s.log' "$ZB_RUN_DIR" "${BASHPID:-$$}" "$attempt")"
        zmm_rc=0
        if zb_run_zmmailbox_throttled -t "$export_max_time" -z -m "$email" getRestURL "$rest_query" > "$out_tgz" 2>"$zmm_err_log"; then
            zmm_rc=0
        else
            zmm_rc=$?
        fi

        if (( zmm_rc == 0 )); then
            if [[ ! -s "$out_tgz" && "$mode" == "incr" ]]; then
                rm -f -- "$out_tgz" "$zmm_err_log"
                empty_delta=1
                ok=1
                break
            fi
            if [[ -f "$out_tgz" ]] && gzip -t "$out_tgz" 2>/dev/null; then
                local sz=0
                sz="$(wc -c < "$out_tgz" 2>/dev/null || printf '0')"
                sz="${sz//[[:space:]]/}"
                if [[ "$mode" == "incr" ]] && [[ "$sz" =~ ^[0-9]+$ ]] && (( sz < 1024 )); then
                    local tar_list="" tar_rc=0
                    tar_list="$(tar -tzf "$out_tgz" 2>/dev/null)" || tar_rc=$?
                    if (( tar_rc == 0 )); then
                        rm -f -- "$zmm_err_log"
                        if [[ -z "$tar_list" ]]; then
                            rm -f -- "$out_tgz"
                            empty_delta=1
                        fi
                        ok=1
                        break
                    fi
                else
                    rm -f -- "$zmm_err_log"
                    ok=1
                    break
                fi
            fi
        elif [[ "$mode" == "incr" ]] && [[ -f "$zmm_err_log" ]] && grep -qiE 'status=204|No Content' "$zmm_err_log"; then
            # zmmailbox treats HTTP 204 (No Content) as a command failure (exit code 2)
            # Recognize this as an empty incremental delta rather than a failed export
            rm -f -- "$out_tgz" "$zmm_err_log"
            empty_delta=1
            ok=1
            break
        elif [[ -f "$zmm_err_log" ]] && grep -qiE 'NO_SUCH_ACCOUNT|no such account' "$zmm_err_log"; then
            if ! zmprov -l ga "$email" zimbraId </dev/null >/dev/null 2>&1; then
                rm -f -- "$out_tgz" "$zmm_err_log"
                [[ -n "$uauth_cfg" ]] && rm -f -- "$uauth_cfg"
                [[ -n "$priv_auth_cfg" ]] && rm -f -- "$priv_auth_cfg"
                ZB_LAST_EXPORT_ERR="NO_SUCH_ACCOUNT"
                return 2
            fi
        fi
        if [[ -s "$zmm_err_log" ]]; then
            last_zmm_err="$(head -n 2 "$zmm_err_log" | tr '\r\n' ' ')"
            last_zmm_err="$(zb_trim "$last_zmm_err")"
            if (( ${#last_zmm_err} > 180 )); then
                last_zmm_err="${last_zmm_err:0:177}..."
            fi
        fi
        rm -f -- "$zmm_err_log"

        attempt=$((attempt + 1))
        (( attempt <= 3 )) && sleep 2
    done

    [[ -n "$uauth_cfg" ]] && rm -f -- "$uauth_cfg"
    [[ -n "$priv_auth_cfg" ]] && rm -f -- "$priv_auth_cfg"

    if (( ok == 0 )); then
        rm -f -- "$out_tgz"
        local err_parts=""
        if [[ -n "$last_http_code" ]]; then
            err_parts="curl HTTP ${last_http_code} (port ${port})"
        else
            err_parts="curl skipped (no auth token)"
        fi
        if [[ -n "$last_zmm_err" ]]; then
            err_parts="${err_parts}; zmmailbox: ${last_zmm_err}"
        else
            err_parts="${err_parts}; zmmailbox rc=${zmm_rc}"
        fi
        ZB_LAST_EXPORT_ERR="$err_parts"
        return 1
    fi
    if (( empty_delta == 1 )); then
        touch "${out_tgz%.tgz}.empty"
    fi
    return 0
}

# Import mailbox .tgz into destination account with conflict handling:
# mode: skip | modify | reset | subfolder
zb_import_mailbox_archive() {
    local dest_email="$1"
    local tgz_file="$2"
    local mode="${3:-skip}"
    local subfolder_name="${4:-}"
    local acct_ldif="${5:-}"

    [[ -f "$tgz_file" ]] || { zb_err "Mailbox archive file not found: $tgz_file"; return 1; }
    if ! gzip -t "$tgz_file" >/dev/null 2>&1; then
        zb_err "Corrupted mailbox archive (gzip validation failed): $tgz_file"
        return 1
    fi

    local port rest_scheme http_code=""
    zb_resolve_rest_endpoint
    port="$ZB_REST_PORT"
    rest_scheme="${ZB_REST_SCHEME:-https}"

    local srv_host="" acct_host="" eff_host=""
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    # Security / DR invariant: NEVER read zimbraMailHost from backup snapshot LDIF during restore.
    # Restoring onto a new DR/migration server must target THIS server (or live destination LDAP on multi-store).
    eff_host="$srv_host"

    local admin_tok="" user_tok="" uauth_cfg=""
    if zb_ensure_auth_cfg 0 && [[ -n "${ZB_AUTH_CFG_FILE:-}" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        admin_tok="$(awk -F'ZM_ADMIN_AUTH_TOKEN=' 'NF>1 { split($2, a, ";"); gsub(/[" \t\r\n]/, "", a[1]); print a[1]; exit }' "$ZB_AUTH_CFG_FILE" 2>/dev/null || true)"
    fi
    user_tok="$(zb_fetch_delegated_token "$dest_email" "$admin_tok" 2>/dev/null || true)"

    local rest_path="/?fmt=tgz&resolve=skip"
    case "$mode" in
        skip) rest_path="/?fmt=tgz&resolve=skip" ;;
        modify) rest_path="/?fmt=tgz&resolve=modify" ;;
        reset) rest_path="/?fmt=tgz&resolve=reset" ;;
        subfolder)
            subfolder_name="${subfolder_name#/}"
            [[ -n "$subfolder_name" ]] || subfolder_name="Restore_$(date +%Y%m%d_%H%M%S)"
            zb_valid_subfolder_name "$subfolder_name" || {
                zb_err "Invalid subfolder name '$subfolder_name' (allowed: letters, digits, '.', '_', '-', '/'; no '..' or query characters)."
                return 1
            }
            local cf_key="${dest_email}:${subfolder_name}"
            local cf_hash=""
            if command -v sha256sum >/dev/null 2>&1; then
                cf_hash="$(printf '%s' "$cf_key" | sha256sum | awk '{print $1}')"
            else
                cf_hash="$(printf '%s' "$cf_key" | cksum | awk '{print $1 "_" $2}')"
            fi
            local cf_marker="$ZB_RUN_DIR/.cf_${BASHPID:-$$}_${cf_hash}"
            if [[ ! -f "$cf_marker" ]]; then
                local cf_ok=0
                if [[ -n "$user_tok" ]] && zb_create_mailbox_subfolder_soap "$user_tok" "$subfolder_name" "$rest_scheme" "$port" "$eff_host"; then
                    cf_ok=1
                else
                    # Fallback to iterative zmmailbox cf per path segment (nested paths fail in single cf call)
                    local -a cf_segs=()
                    local cf_seg="" cf_prefix="" cf_iter_ok=1 cf_err="" cf_rc=0
                    IFS='/' read -r -a cf_segs <<< "$subfolder_name"
                    for cf_seg in "${cf_segs[@]}"; do
                        [[ -n "$cf_seg" ]] || continue
                        cf_prefix="${cf_prefix}/${cf_seg}"
                        cf_rc=0
                        cf_err="$(zb_run_zmmailbox_throttled -z -m "$dest_email" cf "$cf_prefix" </dev/null 2>&1)" || cf_rc=$?
                        if (( cf_rc != 0 )) && [[ "$cf_err" != *"ALREADY_EXISTS"* ]]; then
                            cf_iter_ok=0
                            break
                        fi
                    done
                    (( cf_iter_ok == 1 )) && cf_ok=1
                fi
                (( cf_ok == 1 )) && touch "$cf_marker" 2>/dev/null || true
            fi
            rest_path="/${subfolder_name}?fmt=tgz&resolve=skip"
            ;;
        *)
            zb_err "Invalid mailbox restore mode: $mode"
            return 1
            ;;
    esac

    local import_max_time curl_rc=0 target_url_host="127.0.0.1"
    import_max_time="$(zb_effective_timeout "${ZB_IMPORT_MAX_TIME:-${IMPORT_MAX_TIME:-}}" 10800)"
    if [[ -n "$user_tok" ]]; then
        uauth_cfg="$(mktemp "$ZB_RUN_DIR/.uimport.XXXXXX" 2>/dev/null || printf '')"
        if [[ -n "$uauth_cfg" ]]; then
            chmod 600 "$uauth_cfg"
            {
                printf 'insecure\n'
                printf 'silent\n'
                printf 'header = "Host: %s"\n' "$(zb_curl_escape "$eff_host")"
                printf 'header = "Cookie: ZM_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$user_tok")"
            } > "$uauth_cfg"
            target_url_host="127.0.0.1"
            curl_rc=0
            http_code="$(curl -K "$uauth_cfg" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time "$import_max_time" -X POST -T "$tgz_file" \
                "${rest_scheme}://${target_url_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && http_code="000"
            [[ -n "$http_code" ]] || http_code="000"
            if [[ "$http_code" == "000" || "$http_code" == "302" || "$http_code" == "307" || "$http_code" == "502" ]]; then
                if [[ -z "$acct_host" ]]; then
                    acct_host="$(zmprov -l ga "$dest_email" zimbraMailHost </dev/null 2>/dev/null | awk '/^zimbraMailHost:/ { print $2; exit }' | tr -d '\r' || true)"
                    if [[ "$acct_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$acct_host" != "127.0.0.1" && "$acct_host" != "localhost" ]]; then
                        eff_host="$acct_host"
                        {
                            printf 'insecure\n'
                            printf 'silent\n'
                            printf 'header = "Host: %s"\n' "$(zb_curl_escape "$eff_host")"
                            printf 'header = "Cookie: ZM_AUTH_TOKEN=%s"\n' "$(zb_curl_escape "$user_tok")"
                        } > "$uauth_cfg"
                    else
                        acct_host=""
                    fi
                fi
                if [[ "$eff_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && "$eff_host" != "127.0.0.1" && "$eff_host" != "localhost" ]]; then
                    target_url_host="$eff_host"
                    curl_rc=0
                    http_code="$(curl -K "$uauth_cfg" -w '%{http_code}' -o /dev/null \
                        --connect-timeout 60 --max-time "$import_max_time" -X POST -T "$tgz_file" \
                        "${rest_scheme}://${target_url_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null)" || curl_rc=$?
                    (( curl_rc != 0 )) && http_code="000"
                    [[ -n "$http_code" ]] || http_code="000"
                fi
            fi
            rm -f -- "$uauth_cfg"
            if [[ "$http_code" == "200" || "$http_code" == "204" ]]; then
                return 0
            fi
        fi
    fi

    if zb_ensure_auth_cfg 0; then
        target_url_host="127.0.0.1"
        curl_rc=0
        http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
            --connect-timeout 60 --max-time "$import_max_time" -X POST -T "$tgz_file" \
            "${rest_scheme}://${target_url_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null)" || curl_rc=$?
        (( curl_rc != 0 )) && http_code="000"
        [[ -n "$http_code" ]] || http_code="000"
        if [[ ( "$http_code" == "000" || "$http_code" == "302" || "$http_code" == "307" || "$http_code" == "502" ) && -n "$eff_host" && "$eff_host" != "127.0.0.1" && "$eff_host" != "localhost" ]]; then
            target_url_host="$eff_host"
            curl_rc=0
            http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time "$import_max_time" -X POST -T "$tgz_file" \
                "${rest_scheme}://${target_url_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && http_code="000"
            [[ -n "$http_code" ]] || http_code="000"
        fi
        if [[ "$http_code" == "401" ]] && zb_ensure_auth_cfg 1; then
            curl_rc=0
            http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time "$import_max_time" -X POST -T "$tgz_file" \
                "${rest_scheme}://${target_url_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null)" || curl_rc=$?
            (( curl_rc != 0 )) && http_code="000"
            [[ -n "$http_code" ]] || http_code="000"
        fi
        if [[ "$http_code" == "200" || "$http_code" == "204" ]]; then
            return 0
        fi
        zb_log "WARNING: cURL returned HTTP $http_code for $dest_email, falling back to zmmailbox..."
    fi

    zb_run_zmmailbox_throttled -t "$import_max_time" -z -m "$dest_email" postRestURL "$rest_path" "$tgz_file" </dev/null >/dev/null 2>&1 || {
        zb_err "Mailbox restore failed for account: $dest_email"
        return 1
    }
    return 0
}

# Non-intrusive, 100% read-only diagnostic check of Zimbra connectivity, SSL/HTTP fallback,
# storage safety, /opt/zimbra disk isolation, process scheduling tools, and crontab integrity.
zb_run_doctor() (
    zb_load_settings || { zb_err "Settings could not be validated."; return 1; }
    zb_begin_run_dir || return 1

    local pass_cnt=0 warn_cnt=0 fail_cnt=0
    local cron_tmp=""
    cleanup_doctor() {
        local rc=$?
        trap - EXIT INT TERM HUP
        zb_cleanup_auth_token
        zb_cleanup_run_dir_temps
        return "$rc"
    }
    trap cleanup_doctor EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    _doc_pass() { pass_cnt=$((pass_cnt + 1)); printf '  [PASS] %s\n' "$*"; }
    _doc_warn() { warn_cnt=$((warn_cnt + 1)); printf '  [WARN] %s\n' "$*"; }
    _doc_fail() { fail_cnt=$((fail_cnt + 1)); printf '  [FAIL] %s\n' "$*"; }

    zb_msg "============================================================"
    zb_msg "ZIMBRA-BACKUP SYSTEM & SAFETY HEALTH CHECK (v${ZB_VERSION})"
    zb_msg "Mode: local scratch files and SOAP/REST probes, no Zimbra or cron changes"
    zb_msg "============================================================"

    zb_msg ""
    zb_msg "1. Runtime & Process Priority Isolation:"
    local cur_u
    cur_u="$(id -un 2>/dev/null || printf 'unknown')"
    if [[ "$cur_u" == "$ZB_ZIMBRA_USER" || "${ZB_SKIP_USER_CHECK:-0}" == "1" ]]; then
        _doc_pass "Effective runtime user: ${cur_u}"
    else
        _doc_warn "Effective runtime user is '${cur_u}' (expected '${ZB_ZIMBRA_USER}')"
    fi

    local req_cmd missing_cmds=""
    for req_cmd in zmprov zmmailbox curl tar gzip sha256sum flock awk; do
        if ! command -v "$req_cmd" >/dev/null 2>&1; then
            missing_cmds="${missing_cmds:+$missing_cmds, }${req_cmd}"
        fi
    done
    if [[ -z "$missing_cmds" ]]; then
        _doc_pass "Required CLI binaries present (zmprov, zmmailbox, curl, tar, gzip, sha256sum, flock, awk)"
    else
        _doc_fail "Missing required CLI binaries: ${missing_cmds}"
    fi

    if command -v renice >/dev/null 2>&1 && command -v ionice >/dev/null 2>&1; then
        _doc_pass "CPU & Disk I/O priority throttling available (renice + ionice)"
    else
        _doc_warn "renice or ionice utility not found; process priority lowering may be partial"
    fi

    local doc_sftp_curl="" doc_https_curl=""
    doc_sftp_curl="$(zb_resolve_curl_bin sftp)"
    doc_https_curl="$(zb_resolve_curl_bin https)"
    if [[ -n "$doc_sftp_curl" ]] && "$doc_sftp_curl" --version 2>/dev/null | grep -qiE '^Protocols:.*[[:space:]]sftp([[:space:]]|$)'; then
        _doc_pass "External curl resolved cleanly (SFTP: ${doc_sftp_curl}, HTTPS: ${doc_https_curl})"
    elif [[ -n "$doc_sftp_curl" ]] && ! "$doc_sftp_curl" --version 2>/dev/null | grep -qi '^Protocols:'; then
        _doc_pass "External curl configured (${doc_sftp_curl})"
    else
        _doc_warn "No curl binary with SFTP support found (checked PATH and /usr/bin/curl); FTP/HTTPS unaffected"
    fi

    zb_msg ""
    zb_msg "2. Zimbra SOAP Auth, SSL Certificate & REST Streaming:"
    local srv_host admin_port
    srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    export ZB_SERVER_HOST="$srv_host"
    export ZB_SOAP_SSL_CACHE_ALLOW=1
    zb_load_zimbra_ports_once || true
    admin_port="$(zb_detect_admin_port)"
    export ZB_ADMIN_PORT="$admin_port"
    zb_resolve_rest_endpoint

    if zb_ensure_auth_cfg 1; then
        if zb_is_soap_ssl_broken; then
            _doc_warn "Local SSL certificate failed Java PKIX validation (expired/untrusted); renew with 'zmcertmgr viewdeployedcrt'"
            _doc_pass "Zero-JVM curl -k SOAP fallback active on port ${admin_port} (backup & restore unaffected by SSL)"
        else
            _doc_pass "Admin SOAP Auth (${srv_host}:${admin_port}) healthy with valid SSL certificate"
        fi
    else
        _doc_fail "Could not acquire ZM_ADMIN_AUTH_TOKEN on port ${admin_port} (check mailboxd/zmconfigd status)"
    fi

    local probe_code="" p_curl_rc=0
    if [[ "$ZB_REST_SCHEME" == "https" ]]; then
        probe_code="$(curl -k -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
            "https://127.0.0.1:${ZB_REST_PORT}/service/home/" 2>/dev/null)" || p_curl_rc=$?
    else
        probe_code="$(curl -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
            "http://127.0.0.1:${ZB_REST_PORT}/service/home/" 2>/dev/null)" || p_curl_rc=$?
    fi
    (( p_curl_rc != 0 )) && probe_code="000"
    [[ -n "$probe_code" ]] || probe_code="000"
    if [[ "$probe_code" =~ ^(200|302|400|401|403)$ || -n "${ZB_FORCE_REST_PORT:-}" ]]; then
        _doc_pass "Mailbox REST UserServlet reachable: ${ZB_REST_SCHEME}://127.0.0.1:${ZB_REST_PORT}/service/home/ (HTTP ${probe_code:-forced})"
    else
        _doc_warn "Mailbox REST probe on ${ZB_REST_SCHEME}://127.0.0.1:${ZB_REST_PORT} returned HTTP ${probe_code}"
    fi

    zb_msg ""
    zb_msg "3. Backup Storage & /opt/zimbra Partition Safety:"
    if [[ -L "$DEFAULT_BACKUP_DIR" ]]; then
        _doc_fail "DEFAULT_BACKUP_DIR is a symlink (disallowed): $DEFAULT_BACKUP_DIR"
    elif [[ -d "$DEFAULT_BACKUP_DIR" ]]; then
        if [[ -w "$DEFAULT_BACKUP_DIR" ]]; then
            _doc_pass "Default backup directory exists and is writable: $DEFAULT_BACKUP_DIR"
        else
            _doc_fail "Default backup directory is not writable by '${cur_u}': $DEFAULT_BACKUP_DIR"
        fi
        if [[ "$REQUIRE_MOUNTPOINT" == "yes" ]]; then
            if zb_has_mounted_base "$DEFAULT_BACKUP_DIR"; then
                _doc_pass "Dedicated mountpoint verified for $DEFAULT_BACKUP_DIR"
            else
                _doc_fail "REQUIRE_MOUNTPOINT=yes, but '$DEFAULT_BACKUP_DIR' is not on a dedicated mountpoint"
            fi
        fi
        if zb_same_filesystem "$DEFAULT_BACKUP_DIR" "$ZB_ZIMBRA_HOME"; then
            _doc_warn "Storage '$DEFAULT_BACKUP_DIR' shares the same filesystem as '$ZB_ZIMBRA_HOME' (dedicated disk/NFS recommended)"
        else
            _doc_pass "Storage '$DEFAULT_BACKUP_DIR' is isolated from '$ZB_ZIMBRA_HOME'"
        fi
        if zb_check_disk_space "$DEFAULT_BACKUP_DIR" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB" >/dev/null 2>&1; then
            local df_info
            df_info="$(df -Pm -- "$DEFAULT_BACKUP_DIR" 2>/dev/null | awk 'NR==2 {printf "%s MB free (%s used)", $4, $5}')" || df_info="checked"
            _doc_pass "Free disk space check passed: ${df_info}"
        else
            _doc_fail "Free disk space on '$DEFAULT_BACKUP_DIR' is below minimum threshold (${DISK_MIN_FREE_MB} MB)"
        fi
    else
        _doc_warn "Default backup directory does not exist yet: $DEFAULT_BACKUP_DIR"
    fi

    zb_msg ""
    zb_msg "4. Zimbra Crontab Safety:"
    if command -v crontab >/dev/null 2>&1; then
        cron_tmp="$(mktemp "$ZB_RUN_DIR/.doc_cron.XXXXXX")"
        local cron_read=1
        if ! LC_ALL=C crontab -l > "$cron_tmp" 2>"$ZB_RUN_DIR/cron.err"; then
            cron_read=0
            if [[ ! -s "$cron_tmp" ]] && grep -qi 'no crontab for ' "$ZB_RUN_DIR/cron.err"; then
                _doc_warn "No crontab installed"
            else
                _doc_fail "Cannot read crontab. Schedule not verified."
            fi
        fi
        if (( cron_read == 0 )); then
            : > "$cron_tmp"
        elif awk '
            BEGIN { in_blk = 0; bad = 0 }
            index($0, "# BEGIN zimbra-backup") == 1 { if (in_blk) bad = 1; in_blk = 1; next }
            index($0, "# END zimbra-backup") == 1   { if (!in_blk) bad = 1; in_blk = 0; next }
            in_blk && ($0 ~ /ZIMBRASTART|ZIMBRAEND|\/opt\/zimbra/) { bad = 1 }
            END { exit (in_blk || bad) ? 1 : 0 }
        ' "$cron_tmp"; then
            _doc_pass "Crontab markers balanced and isolated from Zimbra system cron entries"
        else
            _doc_fail "Unbalanced zimbra-backup markers detected in crontab (run: zimbra-backup cron sync)"
        fi
        :
    else
        _doc_warn "Command 'crontab' not installed"
    fi

    zb_msg ""
    local jid job_target req expected pending_status
    while IFS= read -r jid; do
        [[ -n "$jid" ]] || continue
        if ! zb_job_load "$jid" >/dev/null 2>&1; then
            _doc_fail "Invalid job configuration: $jid"
            continue
        fi
        [[ "$ENABLED" == yes ]] || continue
        if [[ "$SCHEDULE_KIND" != off ]]; then
            expected="$CRON_EXPR $ZB_BIN_PATH job run $JOB_ID --cron >/dev/null 2>&1"
            if [[ ! -s "$cron_tmp" ]] || ! grep -Fxq -- "$expected" "$cron_tmp"; then
                _doc_fail "Missing or mismatched schedule: $jid"
            fi
        fi
        job_target="$(zb_job_effective_target_dir)"
        req="$JOB_REQUIRE_MOUNT"
        [[ "$req" != inherit ]] || req="$REQUIRE_MOUNTPOINT"
        if ! zb_check_backup_dir "$job_target" "$req" no >/dev/null 2>&1 ||
           ! zb_check_disk_space "$job_target" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB" >/dev/null 2>&1; then
            _doc_fail "Job storage unavailable or below minimum: $jid"
        fi
        if [[ -d "$(zb_job_storage_root)/.ffi-recovery-$jid" ]]; then
            _doc_fail "Interrupted FFI merge: review recovery directory for $jid"
        fi
    done < <(zb_job_list_ids)
    for pending_status in "$ZB_STATE_DIR"/status-recovery.*; do
        if [[ -s "$pending_status" ]]; then _doc_warn "Check unresolved restore status: $pending_status"; fi
    done
    zb_msg "5. Lock Status, SELinux & Staging Hygiene:"
    if [[ -f "$ZB_LOCK_FILE" ]] && command -v flock >/dev/null 2>&1 && ! ( exec 9<"$ZB_LOCK_FILE" && flock -n 9 ) 2>/dev/null; then
        _doc_warn "operation.lock is currently held (a backup or restore job is actively running)"
    else
        _doc_pass "operation.lock is idle (no conflicting process)"
    fi

    if command -v getenforce >/dev/null 2>&1; then
        local se_mode=""
        se_mode="$(getenforce 2>/dev/null || true)"
        if [[ "$se_mode" == "Enforcing" ]]; then
            local se_ctx=""
            [[ -d "$ZB_LOG_DIR" ]] && se_ctx="$(ls -Zd -- "$ZB_LOG_DIR" 2>/dev/null || true)"
            if [[ "$se_ctx" == *"var_log_t"* ]]; then
                _doc_pass "SELinux Enforcing: log directory labeled var_log_t (${ZB_LOG_DIR})"
            else
                _doc_warn "SELinux is Enforcing and '${ZB_LOG_DIR}' is not labeled var_log_t (logrotate may be denied). Fix: sudo semanage fcontext -a -t var_log_t '${ZB_LOG_DIR}(/.*)?' && sudo restorecon -Rv '${ZB_LOG_DIR}'"
            fi
        fi
    fi

    local pend_cnt=0 jroot
    while IFS= read -r jroot; do
        [[ -n "$jroot" && -d "$jroot" && ! -L "$jroot" ]] || continue
        local c_p
        c_p="$({ find "$jroot" -maxdepth 3 -type d -name '.pending.*' 2>/dev/null || true; } | wc -l | awk '{print $1}')"
        [[ "$c_p" =~ ^[0-9]+$ ]] || c_p=0
        pend_cnt=$((pend_cnt + c_p))
    done < <(zb_list_job_storage_roots "" 1 2>/dev/null || true)
    if (( pend_cnt == 0 )); then
        _doc_pass "No leftover '.pending.*' staging directories found"
    else
        _doc_warn "Found ${pend_cnt} leftover '.pending.*' staging director(ies) (review with: zimbra-backup backup clean-pending --dry-run)"
    fi

    zb_msg ""
    zb_msg "============================================================"
    zb_msg "HEALTH SUMMARY : PASS=${pass_cnt} | WARN=${warn_cnt} | FAIL=${fail_cnt}"
    zb_msg "============================================================"
    (( fail_cnt == 0 ))
)
