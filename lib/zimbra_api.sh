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
ZB_ZMPROV_USE_LDAP=0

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

    local srv_host pa0 pa1
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    pa0="$(zmprov -l gs "$srv_host" zimbraAdminPort 2>/dev/null | awk '/^zimbraAdminPort:/ {print $2; exit}')" || true
    pa1="$(zmprov -l gcf zimbraAdminPort 2>/dev/null | awk '/^zimbraAdminPort:/ {print $2; exit}')" || true
    ZB_ADMIN_PORT="${pa0:-${pa1:-7071}}"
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

    local p0 p1 p2 hp0 hp1 hp2 cand srv_host code
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    # Mailbox REST UserServlet (/service/home/) is hosted on zimbraMailSSLPort (default 8443)
    # or zimbraMailProxySSLPort (default 443), or HTTP zimbraMailPort (8080) / zimbraMailProxyPort (80).
    p0="$(zmprov -l gs "$srv_host" zimbraMailSSLPort 2>/dev/null | awk '/^zimbraMailSSLPort:/ {print $2; exit}')" || true
    p1="$(zmprov -l gcf zimbraMailSSLPort 2>/dev/null | awk '/^zimbraMailSSLPort:/ {print $2; exit}')" || true
    p2="$(zmprov -l gcf zimbraMailProxySSLPort 2>/dev/null | awk '/^zimbraMailProxySSLPort:/ {print $2; exit}')" || true

    local -a https_cands=()
    [[ "$p0" =~ ^[0-9]+$ ]] && https_cands+=("$p0")
    [[ "$p1" =~ ^[0-9]+$ ]] && https_cands+=("$p1")
    https_cands+=("8443")
    [[ "$p2" =~ ^[0-9]+$ ]] && https_cands+=("$p2")
    https_cands+=("443")

    local fallback_scheme="" fallback_port=""
    for cand in "${https_cands[@]}"; do
        code="$(curl -k -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
            "https://127.0.0.1:${cand}/service/home/" 2>/dev/null || printf '000')"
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
    hp0="$(zmprov -l gs "$srv_host" zimbraMailPort 2>/dev/null | awk '/^zimbraMailPort:/ {print $2; exit}')" || true
    hp1="$(zmprov -l gcf zimbraMailPort 2>/dev/null | awk '/^zimbraMailPort:/ {print $2; exit}')" || true
    hp2="$(zmprov -l gcf zimbraMailProxyPort 2>/dev/null | awk '/^zimbraMailProxyPort:/ {print $2; exit}')" || true

    local -a http_cands=()
    [[ "$hp0" =~ ^[0-9]+$ ]] && http_cands+=("$hp0")
    [[ "$hp1" =~ ^[0-9]+$ ]] && http_cands+=("$hp1")
    http_cands+=("8080")
    [[ "$hp2" =~ ^[0-9]+$ ]] && http_cands+=("$hp2")
    http_cands+=("80")

    for cand in "${http_cands[@]}"; do
        code="$(curl -s --connect-timeout 3 --max-time 6 -H "Host: ${srv_host}" -o /dev/null -w '%{http_code}' \
            "http://127.0.0.1:${cand}/service/home/" 2>/dev/null || printf '000')"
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

    if [[ -n "$fallback_port" ]]; then
        ZB_REST_SCHEME="$fallback_scheme"
        ZB_REST_PORT="$fallback_port"
        export ZB_REST_SCHEME ZB_REST_PORT
        return 0
    fi

    ZB_REST_SCHEME="https"
    ZB_REST_PORT="${p0:-${p1:-8443}}"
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
        curl -K "$scfg" --connect-timeout 5 --max-time 15 \
            "https://${srv_host}:${admin_port}/service/admin/soap" >/dev/null 2>&1 || true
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

        new_id="$(awk '
            match($0, /<folder[^>]*id="[^"]+"/) {
                s = substr($0, RSTART, RLENGTH)
                if (match(s, /id="[^"]+"/)) {
                    print substr(s, RSTART + 4, RLENGTH - 5)
                    exit
                }
            }
        ' <<< "$resp" || true)"
        [[ -n "$new_id" ]] && parent_id="$new_id"
    done
    return 0
}

zb_cleanup_auth_token() {
    if [[ -n "${ZB_AUTH_CFG_FILE:-}" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        rm -f -- "$ZB_AUTH_CFG_FILE"
    fi
    ZB_AUTH_CFG_FILE=""
    ZB_AUTH_TOKEN_TIME=0
    ZB_AUTH_TOKEN_USES=0
}

zb_fetch_raw_admin_token() {
    local token="" zmsoap_err_file="" zmsoap_err=""
    if command -v zmsoap >/dev/null 2>&1; then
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
        if [[ -n "$zmsoap_err" && "$ZB_SOAP_SSL_WARNED" == "0" ]]; then
            if [[ "$zmsoap_err" == *PKIX* || "$zmsoap_err" == *SSLHandshakeException* || "$zmsoap_err" == *CertPathValidatorException* ]]; then
                ZB_SOAP_SSL_WARNED=1
                zb_log "WARNING: Local Zimbra SSL certificate failed Java PKIX validation (${zmsoap_err}). Using curl -k SOAP auth; verify/renew certificate with 'zmcertmgr viewdeployedcrt'." >&2
            fi
        fi

        local lc_user="" lc_pass="" admin_port="" srv_host=""
        lc_user="$(zmlocalconfig -s -m nokey zimbra_ldap_user 2>/dev/null || printf 'zimbra')"
        lc_user="$(zb_trim "$lc_user")"
        [[ -n "$lc_user" ]] || lc_user="zimbra"
        lc_pass="$(zmlocalconfig -s -m nokey zimbra_ldap_password 2>/dev/null || printf '')"
        lc_pass="${lc_pass//$'\r'/}"
        lc_pass="${lc_pass//$'\n'/}"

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

    local soap_cfg="" soap_req=""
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
        printf '<soap:Body><DelegateAuthRequest xmlns="urn:zimbraAdmin"><account by="name">%s</account></DelegateAuthRequest></soap:Body>' "$email"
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

    # Fallback to zmsoap CLI if curl to SOAP port was blocked or timed out
    if command -v zmsoap >/dev/null 2>&1; then
        local zmsoap_xml=""
        zmsoap_xml="$(zmsoap -z -v "/DelegateAuthRequest/account@by=name=${email}" 2>/dev/null || true)"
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
    local now
    now="$(date +%s)"
    if [[ "$force" != "1" && -n "$ZB_AUTH_CFG_FILE" && -f "$ZB_AUTH_CFG_FILE" ]]; then
        if (( (now - ZB_AUTH_TOKEN_TIME) < 3600 )); then
            ZB_AUTH_TOKEN_USES=$((ZB_AUTH_TOKEN_USES + 1))
            return 0
        fi
    fi

    zb_cleanup_auth_token
    local token srv_host
    token="$(zb_fetch_raw_admin_token)" || return 1
    srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    zb_ensure_state_dirs || return 1

    ZB_AUTH_CFG_FILE="$(mktemp "$ZB_RUN_DIR/.zm_auth.XXXXXX")" || return 1
    chmod 600 "$ZB_AUTH_CFG_FILE"
    {
        printf 'insecure\n'
        printf 'silent\n'
        printf 'header = "Host: %s"\n' "$srv_host"
        printf 'header = "Cookie: ZM_ADMIN_AUTH_TOKEN=%s; ZM_AUTH_TOKEN=%s"\n' "$token" "$token"
    } > "$ZB_AUTH_CFG_FILE"
    ZB_AUTH_TOKEN_TIME="$now"
    ZB_AUTH_TOKEN_USES=1
    return 0
}

# Unfold RFC-2849 LDIF continuation lines (leading single space) into one record per line:
# Output format: <attrName>\t<mode: plain|b64>\t<rawOrBase64Value>
zb_ldif_unfold() {
    local ldif_file="$1"
    awk '
        function flush_line(   idx, rest, attr, mode) {
            if (buf == "" || substr(buf, 1, 1) == "#") { buf = ""; return }
            idx = index(buf, ":")
            if (idx <= 1) { buf = ""; return }
            attr = substr(buf, 1, idx - 1)
            rest = substr(buf, idx + 1)
            if (substr(rest, 1, 1) == ":") {
                mode = "b64"
                rest = substr(rest, 2)
            } else {
                mode = "plain"
            }
            sub(/^[[:space:]]+/, "", rest)
            print attr "\t" mode "\t" rest
            buf = ""
        }
        {
            sub(/\r$/, "")
            if ($0 == "") {
                flush_line()
                next
            }
            if (substr($0, 1, 1) == " ") {
                buf = buf substr($0, 2)
            } else {
                flush_line()
                buf = $0
            }
        }
        END { flush_line() }
    ' "$ldif_file"
}

zb_decode_field_to_stdout() {
    local mode="$1" payload="$2"
    if [[ "$mode" == "b64" ]]; then
        printf '%s' "$payload" | base64 -d 2>/dev/null || printf '%s' "$payload" | base64 --decode 2>/dev/null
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
    mkdir -p -m 700 -- \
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
                zb_decode_field_to_stdout "$mode" "$payload" > "$out_root/passwords/$email.shadow"
                printf '\n' >> "$out_root/passwords/$email.shadow"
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
    mkdir -p -m 700 -- "$out_root/dl" || return 1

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
                else { mode = "plain" }
                sub(/^[[:space:]]+/, "", rest)
                print block_id "\t" attr "\t" mode "\t" rest
            }
            buf = ""
        }
        BEGIN { block_id = 0 }
        {
            sub(/\r$/, "")
            if ($0 ~ /^# name /) {
                emit_entry()
                block_id++
                next
            }
            if ($0 == "" || substr(buf, 1, 1) == "#") {
                emit_entry()
                next
            }
            if (substr($0, 1, 1) == " ") {
                buf = buf substr($0, 2)
            } else {
                emit_entry()
                buf = $0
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
                else
                    val_b64="$(printf '%s' "$payload" | zb_encode_b64_single_line)"
                fi
                html_b64="$val_b64"
                ;;
            zimbraPrefMailSignature)
                if [[ "$mode" == "b64" ]]; then
                    val_b64="${payload//[[:space:]]/}"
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
    mkdir -p -m 700 -- "$sig_out_dir" || return 1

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
        awk -v acc_file="$acc_list_file" -v raw_dir="$raw_dir" '
            BEGIN {
                while ((getline a < acc_file) > 0) {
                    sub(/\r$/, "", a)
                    if (a != "") wanted[a] = 1
                }
                close(acc_file)
                cur_out = ""
                in_marker = 0
            }
            {
                line = $0
                sub(/\r$/, "", line)
                sub(/^(prov>[[:space:]]*)+/, "", line)
                if (line ~ /^(ga|gsig)[[:space:]]+/) next
                if (line ~ /^# name /) {
                    split(line, p, /[[:space:]]+/)
                    if (p[3] != "" && (p[3] in wanted)) {
                        if (cur_out != "") close(cur_out)
                        cur_out = raw_dir "/" p[3] ".raw"
                        in_marker = 1
                        next
                    }
                    in_marker = 0
                }
                if (in_marker == 1) {
                    if (line ~ /^mail:/ || line == "") next
                    in_marker = 0
                }
                if (cur_out != "") print line > cur_out
            }
            END {
                if (cur_out != "") close(cur_out)
            }
        ' "$batch_out"

        shopt -s nullglob
        local -a raw_files=("$raw_dir"/*.raw)
        shopt -u nullglob
        if (( ${#raw_files[@]} > 0 )); then
            local rf em
            for rf in "${raw_files[@]}"; do
                em="${rf##*/}"
                em="${em%.raw}"
                [[ -s "$rf" ]] && zb_parse_gsig_raw_file "$rf" "$sig_out_dir/${em}.sigs" || true
            done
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

# Throttle heavy Java CLI `zmmailbox` fallback to serialize execution (at most 1 JVM at a time)
# so fallback execution across parallel workers cannot cause CPU load spikes on the server.
zb_run_zmmailbox_throttled() {
    if command -v flock >/dev/null 2>&1 && [[ -d "$ZB_RUN_DIR" && ! -L "$ZB_RUN_DIR" ]]; then
        local slot_lock="$ZB_RUN_DIR/.jvm_worker.lock"
        (
            exec 6>"$slot_lock" || exit 1
            flock 6
            zmmailbox "$@"
        )
    else
        zmmailbox "$@"
    fi
}

# Export mailbox .tgz for full or incremental mode.
# Returns:
#   0 -> success (either valid .tgz created, or empty-delta marker created when incremental has 0 items)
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
    local last_http_code="" last_zmm_err="" zmm_rc=0
    ZB_LAST_EXPORT_ERR=""
    zb_resolve_rest_endpoint
    port="$ZB_REST_PORT"
    rest_scheme="${ZB_REST_SCHEME:-https}"

    local srv_host=""
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"

    local admin_tok="" user_tok=""
    if [[ -n "$auth_cfg" && -f "$auth_cfg" ]]; then
        admin_tok="$(awk -F'ZM_ADMIN_AUTH_TOKEN=' 'NF>1 { split($2, a, ";"); gsub(/[" \t\r\n]/, "", a[1]); print a[1]; exit }' "$auth_cfg" 2>/dev/null || true)"
        if [[ -z "$admin_tok" ]]; then
            admin_tok="$(zb_fetch_raw_admin_token 2>/dev/null || true)"
        fi

        if [[ -n "$admin_tok" ]]; then
            user_tok="$(zb_fetch_delegated_token "$email" "$admin_tok" 2>/dev/null || true)"
        fi

        if [[ -n "$user_tok" ]]; then
            uauth_cfg="$(mktemp "$ZB_RUN_DIR/.uauth.XXXXXX" 2>/dev/null || printf '')"
            if [[ -n "$uauth_cfg" ]]; then
                chmod 600 "$uauth_cfg"
                {
                    printf 'insecure\n'
                    printf 'silent\n'
                    printf 'header = "Host: %s"\n' "$srv_host"
                    printf 'header = "Cookie: ZM_AUTH_TOKEN=%s; ZM_ADMIN_AUTH_TOKEN=%s"\n' "$user_tok" "$admin_tok"
                } > "$uauth_cfg"
                cur_auth_cfg="$uauth_cfg"
            fi
        fi
    fi

    while (( attempt <= 3 )); do
        rm -f -- "$out_tgz"
        http_code=""
        if [[ -n "$cur_auth_cfg" && -f "$cur_auth_cfg" ]]; then
            http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                --connect-timeout 30 --max-time 7200 \
                "${rest_scheme}://127.0.0.1:${port}/service/home/${email}${rest_query}" 2>/dev/null || printf '000')"
            if [[ "$http_code" == "000" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
                rm -f -- "$out_tgz"
                http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                    --connect-timeout 30 --max-time 7200 \
                    "${rest_scheme}://${srv_host}:${port}/service/home/${email}${rest_query}" 2>/dev/null || printf '000')"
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
                                printf 'header = "Host: %s"\n' "$srv_host"
                                printf 'header = "Cookie: ZM_AUTH_TOKEN=%s; ZM_ADMIN_AUTH_TOKEN=%s"\n' "$fresh_user_tok" "$fresh_tok"
                            } > "$priv_auth_cfg"
                        else
                            {
                                printf 'insecure\n'
                                printf 'silent\n'
                                printf 'header = "Host: %s"\n' "$srv_host"
                                printf 'header = "Cookie: ZM_ADMIN_AUTH_TOKEN=%s; ZM_AUTH_TOKEN=%s"\n' "$fresh_tok" "$fresh_tok"
                            } > "$priv_auth_cfg"
                        fi
                        cur_auth_cfg="$priv_auth_cfg"
                        rm -f -- "$out_tgz"
                        http_code="$(curl -K "$cur_auth_cfg" -w '%{http_code}' -o "$out_tgz" \
                            --connect-timeout 30 --max-time 7200 \
                            "${rest_scheme}://127.0.0.1:${port}/service/home/${email}${rest_query}" 2>/dev/null || printf '000')"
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
                local sz=0
                sz="$(wc -c < "$out_tgz" 2>/dev/null || printf '0')"
                sz="${sz//[[:space:]]/}"
                if [[ "$mode" == "incr" ]] && [[ "$sz" =~ ^[0-9]+$ ]] && (( sz < 1024 )); then
                    entry_cnt="$(set -o pipefail; tar -tzf "$out_tgz" 2>/dev/null | awk 'END { print NR }')" || true
                    if [[ "$entry_cnt" == "0" ]]; then
                        rm -f -- "$out_tgz"
                        empty_delta=1
                        ok=1
                        break
                    fi
                fi
                if gzip -t "$out_tgz" 2>/dev/null; then
                    ok=1
                    break
                fi
            fi
        fi

        # Fallback via throttled zmmailbox CLI (serialized to max 1 concurrent JVM)
        rm -f -- "$out_tgz"
        local zmm_err_log=""
        zmm_err_log="$(mktemp "$ZB_RUN_DIR/.zmm_err.XXXXXX" 2>/dev/null || printf '%s/.zmm_err.%s.%s.log' "$ZB_RUN_DIR" "${BASHPID:-$$}" "$attempt")"
        zmm_rc=0
        if zb_run_zmmailbox_throttled -t 0 -z -m "$email" getRestURL "$rest_query" > "$out_tgz" 2>"$zmm_err_log"; then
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
            local sz=0
            sz="$(wc -c < "$out_tgz" 2>/dev/null || printf '0')"
            sz="${sz//[[:space:]]/}"
            if [[ "$mode" == "incr" ]] && [[ "$sz" =~ ^[0-9]+$ ]] && (( sz < 1024 )); then
                entry_cnt="$(set -o pipefail; tar -tzf "$out_tgz" 2>/dev/null | awk 'END { print NR }')" || true
                if [[ "$entry_cnt" == "0" ]]; then
                    rm -f -- "$out_tgz" "$zmm_err_log"
                    empty_delta=1
                    ok=1
                    break
                fi
            fi
            if [[ -f "$out_tgz" ]] && gzip -t "$out_tgz" 2>/dev/null; then
                rm -f -- "$zmm_err_log"
                ok=1
                break
            fi
        elif [[ "$mode" == "incr" ]] && [[ -f "$zmm_err_log" ]] && grep -qiE 'status=204|No Content' "$zmm_err_log"; then
            # zmmailbox treats HTTP 204 (No Content) as a command failure (exit code 2)
            # Recognize this as an empty incremental delta rather than a failed export
            rm -f -- "$out_tgz" "$zmm_err_log"
            empty_delta=1
            ok=1
            break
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
        sleep 2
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

    [[ -f "$tgz_file" ]] || { zb_err "Mailbox archive file not found: $tgz_file"; return 1; }
    if ! gzip -t "$tgz_file" >/dev/null 2>&1; then
        zb_err "Corrupted mailbox archive (gzip validation failed): $tgz_file"
        return 1
    fi

    local port rest_scheme http_code=""
    zb_resolve_rest_endpoint
    port="$ZB_REST_PORT"
    rest_scheme="${ZB_REST_SCHEME:-https}"

    local srv_host=""
    srv_host="${ZB_SERVER_HOST:-}"
    [[ -n "$srv_host" ]] || srv_host="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"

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
            local cf_marker="$ZB_RUN_DIR/.cf_${dest_email//[^A-Za-z0-9]/_}_${subfolder_name//[^A-Za-z0-9]/_}"
            if [[ ! -f "$cf_marker" ]]; then
                if ! zb_run_zmmailbox_throttled -z -m "$dest_email" cf "/$subfolder_name" </dev/null >/dev/null 2>&1; then
                    zb_create_mailbox_subfolder_soap "$user_tok" "$subfolder_name" "$rest_scheme" "$port" "$srv_host" || true
                fi
                touch "$cf_marker" 2>/dev/null || true
            fi
            rest_path="/${subfolder_name}?fmt=tgz&resolve=skip"
            ;;
        *)
            zb_err "Invalid mailbox restore mode: $mode"
            return 1
            ;;
    esac

    if [[ -n "$user_tok" ]]; then
        uauth_cfg="$(mktemp "$ZB_RUN_DIR/.uimport.XXXXXX" 2>/dev/null || printf '')"
        if [[ -n "$uauth_cfg" ]]; then
            chmod 600 "$uauth_cfg"
            {
                printf 'insecure\n'
                printf 'silent\n'
                printf 'header = "Host: %s"\n' "$srv_host"
                printf 'header = "Cookie: ZM_AUTH_TOKEN=%s"\n' "$user_tok"
            } > "$uauth_cfg"
            http_code="$(curl -K "$uauth_cfg" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time 10800 -X POST -T "$tgz_file" \
                "${rest_scheme}://127.0.0.1:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null || printf '000')"
            if [[ "$http_code" == "000" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
                http_code="$(curl -K "$uauth_cfg" -w '%{http_code}' -o /dev/null \
                    --connect-timeout 60 --max-time 10800 -X POST -T "$tgz_file" \
                    "${rest_scheme}://${srv_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null || printf '000')"
            fi
            rm -f -- "$uauth_cfg"
            if [[ "$http_code" == "200" || "$http_code" == "204" ]]; then
                return 0
            fi
        fi
    fi

    if zb_ensure_auth_cfg 0; then
        http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
            --connect-timeout 60 --max-time 10800 -X POST -T "$tgz_file" \
            "${rest_scheme}://127.0.0.1:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null || printf '000')"
        if [[ "$http_code" == "000" && -n "$srv_host" && "$srv_host" != "127.0.0.1" && "$srv_host" != "localhost" ]]; then
            http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time 10800 -X POST -T "$tgz_file" \
                "${rest_scheme}://${srv_host}:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null || printf '000')"
        fi
        if [[ "$http_code" == "401" ]] && zb_ensure_auth_cfg 1; then
            http_code="$(curl -K "$ZB_AUTH_CFG_FILE" -w '%{http_code}' -o /dev/null \
                --connect-timeout 60 --max-time 10800 -X POST -T "$tgz_file" \
                "${rest_scheme}://127.0.0.1:${port}/service/home/${dest_email}${rest_path}" 2>/dev/null || printf '000')"
        fi
        if [[ "$http_code" == "200" || "$http_code" == "204" ]]; then
            return 0
        fi
        zb_log "WARNING: cURL returned HTTP $http_code for $dest_email, falling back to zmmailbox..."
    fi

    zb_run_zmmailbox_throttled -t 10800 -z -m "$dest_email" postRestURL "$rest_path" "$tgz_file" </dev/null >/dev/null 2>&1 || {
        zb_err "Mailbox restore failed for account: $dest_email"
        return 1
    }
    return 0
}
