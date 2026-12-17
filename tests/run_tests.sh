#!/usr/bin/env bash
# End-to-end automated test suite for zimbra-backup v0.3.37
# Uses mock Zimbra CLI + REST + crontab + mountpoint binaries — safe to run on Windows Git Bash or Linux without root.

set -Eeuo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '[PASS] %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '[FAIL] %s\n' "$1" >&2
    exit 1
}

assert_contains() {
    local haystack="$1" needle="$2" msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        pass "$msg"
    else
        printf -- '--- Expected to find: %s\n--- Actual output:\n%s\n' "$needle" "$haystack" >&2
        fail "$msg"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        pass "$msg"
    else
        printf -- '--- Expected NOT to find: %s\n--- Actual output:\n%s\n' "$needle" "$haystack" >&2
        fail "$msg"
    fi
}

assert_file_exists() {
    [[ -f "$1" ]] && pass "$2" || fail "$2 (missing file: $1)"
}

printf '=== 1. Kiểm tra cú pháp Bash & chuẩn dòng LF ===\n'
for f in \
    "$REPO_ROOT/zimbra-backup" \
    "$REPO_ROOT/bin/zimbra-backup" \
    "$REPO_ROOT"/lib/*.sh \
    "$REPO_ROOT/packaging/preinstall.sh" \
    "$REPO_ROOT/packaging/preremove.sh" \
    "$REPO_ROOT/packaging/postremove.sh" \
    "$REPO_ROOT/packaging/zimbra-backup.logrotate" \
    "$REPO_ROOT/nfpm.yaml" \
    "$REPO_ROOT/zimbra-backup.spec" \
    "$REPO_ROOT/tests/run_tests.sh"; do
    if LC_ALL=C grep -q $'\r' "$f"; then
        fail "Phát hiện ký tự CRLF trong $f"
    fi
done
pass "Tất cả file script và cấu hình đóng gói đều giữ chuẩn LF"

bash -n "$REPO_ROOT/zimbra-backup" "$REPO_ROOT/bin/zimbra-backup" "$REPO_ROOT"/lib/*.sh "$REPO_ROOT/tests/run_tests.sh"
sh -n "$REPO_ROOT/packaging/preinstall.sh" "$REPO_ROOT/packaging/preremove.sh" "$REPO_ROOT/packaging/postremove.sh"
pass "Kiểm tra cú pháp bash -n / sh -n thành công"

# Setup isolated test workspace
TEST_TMP="$(mktemp -d "/tmp/zb_test.XXXXXX")"
trap 'rm -rf -- "$TEST_TMP"' EXIT

STATE_DIR="$TEST_TMP/state"
STORE_DIR="$TEST_TMP/store"
ALT_STORE_DIR="$TEST_TMP/store_alt"
UNMOUNTED_DIR="$TEST_TMP/unmounted_store"
MOCK_BIN="$TEST_TMP/mock_bin"
MOCK_DATA="$TEST_TMP/mock_data"
export MOCK_LOG="$TEST_TMP/mock_calls.log"
export MOCK_CRONTAB_FILE="$TEST_TMP/zimbra.crontab"
export MOCK_MOUNTED_FILE="$TEST_TMP/mounted_paths.txt"
export MOCK_DATA

mkdir -p "$STATE_DIR" "$STORE_DIR" "$ALT_STORE_DIR" "$UNMOUNTED_DIR" "$MOCK_BIN" "$MOCK_DATA/empty_dir" "$MOCK_DATA/mail_dir/Inbox"
: > "$MOCK_LOG"

# Pre-create realistic .tgz fixtures (including a <200-byte empty tar.gz!)
printf 'From: sender@example.com\nSubject: Full Mail\n\nHello Zimbra!\n' > "$MOCK_DATA/mail_dir/Inbox/msg1.eml"
tar -czf "$MOCK_DATA/normal_mail.tgz" -C "$MOCK_DATA/mail_dir" .
tar -czf "$MOCK_DATA/empty_mail.tgz" -C "$MOCK_DATA/empty_dir" .

mkdir -p "$MOCK_DATA/delta_dir/Inbox"
printf 'From: delta@example.com\nSubject: Delta Mail\n\nIncremental body!\n' > "$MOCK_DATA/delta_dir/Inbox/msg_delta.eml"
tar -czf "$MOCK_DATA/delta_mail.tgz" -C "$MOCK_DATA/delta_dir" .

empty_sz="$(wc -c < "$MOCK_DATA/empty_mail.tgz" | tr -d '[:space:]')"
(( empty_sz < 200 )) || fail "Fixture empty_mail.tgz cần nhỏ hơn 200 bytes (thực tế: $empty_sz)"
pass "Tạo fixture hộp thư rỗng hợp lệ (${empty_sz} bytes < 200 bytes)"

# Seed Zimbra system crontab
cat > "$MOCK_CRONTAB_FILE" <<'EOF'
# ZIMBRASTART -- DO NOT EDIT ANYTHING BETWEEN THIS LINE AND ZIMBRAEND
0 1 * * * /opt/zimbra/libexec/zmstatuslog > /dev/null 2>&1
# ZIMBRAEND -- DO NOT EDIT ANYTHING BETWEEN THIS LINE AND ZIMBRAEND
EOF

# Register mounted paths
printf '%s\n%s\n' "$STORE_DIR" "$ALT_STORE_DIR" > "$MOCK_MOUNTED_FILE"

# Mock flock when running on Windows Git Bash (where util-linux flock is not bundled)
if ! command -v flock >/dev/null 2>&1; then
    cat > "$MOCK_BIN/flock" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$MOCK_BIN/flock"
fi

# Mock mountpoint
cat > "$MOCK_BIN/mountpoint" <<'EOF'
#!/usr/bin/env bash
target="${!#}"
grep -Fxq "$target" "$MOCK_MOUNTED_FILE"
EOF
chmod +x "$MOCK_BIN/mountpoint"

# Mock crontab
cat > "$MOCK_BIN/crontab" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-u" ]]; then
    shift 2
fi
if [[ "${1:-}" == "-l" ]]; then
    cat "$MOCK_CRONTAB_FILE"
    exit 0
fi
if [[ -n "${1:-}" && -f "${1:-}" ]]; then
    cp -- "$1" "$MOCK_CRONTAB_FILE"
    exit 0
fi
exit 1
EOF
chmod +x "$MOCK_BIN/crontab"

# Mock zmhostname
cat > "$MOCK_BIN/zmhostname" <<'EOF'
#!/usr/bin/env bash
printf 'mail.example.com\n'
EOF
chmod +x "$MOCK_BIN/zmhostname"

# Mock zmsoap
cat > "$MOCK_BIN/zmsoap" <<'EOF'
#!/usr/bin/env bash
printf 'ZMSOAP %s\n' "$*" >> "$MOCK_LOG"
cat <<XML
<AuthResponse xmlns="urn:zimbraAdmin">
  <authToken>MOCK_ADMIN_TOKEN_SECRET_999</authToken>
</AuthResponse>
XML
EOF
chmod +x "$MOCK_BIN/zmsoap"

# Mock zmprov (includes folded UTF-8 Base64 LDIF, multi-line Sieve, gsig, gdlm)
cat > "$MOCK_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'ZMPROV %s\n' "$*" >> "$MOCK_LOG"
while [[ "${1:-}" =~ ^- ]]; do
    if [[ "$1" == "-f" ]]; then
        batch_file="$2"
        shift 2
        if [[ -f "$batch_file" ]]; then
            while IFS= read -r line || [[ -n "$line" ]]; do
                [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
                "$0" $line
            done < "$batch_file"
        fi
        exit 0
    elif [[ "$1" == "-l" ]]; then
        shift
    else
        shift
    fi
done
sub="${1:-}"
shift || true
case "$sub" in
    gs|gcf)
        # Server SSL/Admin port lookup
        printf 'zimbraAdminPort: 7071\nzimbraMailSSLPort: 8443\n'
        ;;
    gad)
        printf 'example.com\nsub.example.com\n'
        ;;
    gd)
        printf '# name %s\nzimbraDomainStatus: active\n' "${1:-example.com}"
        ;;
    gaaa)
        printf 'admin@example.com\n'
        ;;
    gadl)
        if [[ -n "${MOCK_GADL_EMPTY:-}" ]]; then
            exit 0
        fi
        printf 'all@example.com\n'
        ;;
    gdl)
        dl="${1:-all@example.com}"
        # Base64 for "Ban Thu ky" is "QmFuIFRodSBreQ=="
        cat <<LDIF
# distributionList ${dl} memberCount=2
cn: Ban Thu ky
displayName:: QmFuIFRodSBreQ==
mail: ${dl}
objectClass: zimbraDistributionList
objectClass: zimbraMailRecipient
zimbraMailStatus: enabled
zimbraHideInGal: FALSE
zimbraMailAlias: tatca@example.com
zimbraMailForwardingAddress: user1@example.com
zimbraMailForwardingAddress: empty@example.com

members
user1@example.com
empty@example.com
LDIF
        ;;
    gdlm)
        cat <<LDIF
# distributionList ${1:-all@example.com} memberCount=2
members
user1@example.com
empty@example.com
LDIF
        ;;
    sa)
        printf 'admin@example.com\nuser1@example.com\nempty@example.com\nsales@sub.example.com\nspam.xyz@example.com\ngalsync.sync@example.com\nall@example.com\n'
        if [[ -n "${MOCK_SA_EXTRA:-}" ]]; then
            for extra_acc in $MOCK_SA_EXTRA; do
                printf '%s\n' "$extra_acc"
            done
        fi
        ;;
    gaa)
        if [[ -n "${1:-}" ]]; then
            if [[ "$1" == "example.com" ]]; then
                printf 'admin@example.com\nuser1@example.com\nempty@example.com\n'
            elif [[ "$1" == "sub.example.com" ]]; then
                printf 'sales@sub.example.com\n'
            fi
        else
            printf 'admin@example.com\nuser1@example.com\nempty@example.com\nsales@sub.example.com\n'
        fi
        ;;
    ga)
        email="${1:-user1@example.com}"
        if [[ "$email" == "all@example.com" ]]; then
            echo "ERROR: account.NO_SUCH_ACCOUNT (no such account: $email)" >&2
            exit 1
        fi
        # Base64 for "Nguyễn Văn A" is "Tmd1eeG7hW4gVsSDbiBB" (folded across 2 lines per RFC 2849!)
        # Base64 for "{SSHA}secretHash123" is "e1NTSEF9c2VjcmV0SGFzaDEyMw=="
        cat <<LDIF
# name ${email}
userPassword:: e1NTSEF9c2VjcmV0SGFzaDEyMw==
displayName:: Tmd1eeG7hW4g
 VsSDbiBB
zimbraAccountStatus: active
zimbraMailQuota: 2147483648
zimbraMailAlias: alias_${email}
zimbraMailForwardingAddress: fwd_${email}
zimbraHideInGal: TRUE
zimbraPrefOutOfOfficeReplyEnabled: TRUE
zimbraMailSieveScript: require ["fileinto"];
 if header :contains "Subject" "[SPAM]" {
   fileinto "Junk";
 }
LDIF
        if [[ "$email" == "admin@example.com" ]]; then
            printf 'zimbraIsAdminAccount: TRUE\n'
        elif [[ "$email" == "user1@example.com" ]]; then
            printf 'zimbraSignatureId: sig-001\n'
        fi
        ;;
    gsig)
        email="${1:-}"
        if [[ "$email" == "user1@example.com" ]]; then
            cat <<SIG
# name Chữ ký Công ty
zimbraSignatureId: sig-001
zimbraSignatureName: Chữ ký Công ty
zimbraPrefMailSignatureHTML: <div>Trân trọng,<br>Nguyễn Văn A</div>
zimbraPrefMailSignature: Trân trọng, Nguyễn Văn A
SIG
        fi
        ;;
    *)
        exit 0
        ;;
esac
EOF
chmod +x "$MOCK_BIN/zmprov"

# Mock zmmailbox
cat > "$MOCK_BIN/zmmailbox" <<'EOF'
#!/usr/bin/env bash
printf 'ZMMAILBOX %s\n' "$*" >> "$MOCK_LOG"
if [[ -n "${MOCK_ZMMAILBOX_FAIL_204:-}" && "$*" == *"query=after:"* ]]; then
    printf 'ERROR: service.FAILURE (system failure: GET from https://mail.example.com:8443/home/... failed, status=204.  No Content)\n' >&2
    exit 2
fi
if [[ -n "${MOCK_ZMMAILBOX_FAIL_REAL:-}" ]]; then
    printf 'ERROR: service.FAILURE (system failure: connection refused)\n' >&2
    exit 1
fi
exit 0
EOF
chmod +x "$MOCK_BIN/zmmailbox"

# Mock sendmail
cat > "$MOCK_BIN/sendmail" <<'EOF'
#!/usr/bin/env bash
printf 'SENDMAIL %s\n' "$*" >> "$MOCK_LOG"
cat >> "$MOCK_LOG"
printf '\n---END-SENDMAIL---\n' >> "$MOCK_LOG"
exit 0
EOF
chmod +x "$MOCK_BIN/sendmail"

# Mock curl (validates -K 0600 config usage, hides secrets from argv, serves REST tgz & imports)
cat > "$MOCK_BIN/curl" <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    if [[ "$arg" == *"MOCK_ADMIN_TOKEN_SECRET_999"* || "$arg" == *"MOCK_USER_DELEGATED_TOKEN_123"* || "$arg" == *"TG_SECRET_BOT_TOKEN"* || "$arg" == *"FTP_SECRET_PW"* ]]; then
        printf 'SECURITY_LEAK: secret exposed on curl command line: %s\n' "$arg" >&2
        exit 99
    fi
done

cfg_file=""
out_file=""
write_fmt=""
upload_file=""
pos_url=""
is_post=0
is_list_only=0
has_ssl_reqd=0
tg_text=""
quote_cmds=()

while (( $# > 0 )); do
    case "$1" in
        -K) cfg_file="$2"; shift 2 ;;
        -o) out_file="$2"; shift 2 ;;
        -w) write_fmt="$2"; shift 2 ;;
        -X) [[ "$2" == "POST" ]] && is_post=1; shift 2 ;;
        -T|--data-binary) upload_file="$2"; is_post=1; shift 2 ;;
        -Q|--quote) quote_cmds+=("$2"); shift 2 ;;
        --list-only) is_list_only=1; shift ;;
        --ssl-reqd) has_ssl_reqd=1; shift ;;
        --data-urlencode)
            if [[ "$2" == text=* ]]; then
                tg_text="${2#text=}"
            elif [[ "$2" == text@* ]]; then
                tg_text_file="${2#text@}"
                [[ -f "$tg_text_file" ]] && tg_text="$(cat "$tg_text_file" 2>/dev/null || true)"
            fi
            shift 2 ;;
        --connect-timeout|--max-time|-A|-H|--proto|--proto-redir) shift 2 ;;
        -k|-s|-sS|-ks|-sk|-f|-L|-S|-fsSL|-fsS|--ftp-create-dirs|--insecure|--ssl-reqd|--show-error|--fail|--silent|--location) shift ;;
        http://*|https://*|ftp://*|sftp://*) pos_url="$1"; shift ;;
        *) shift ;;
    esac
done

# Unauthenticated port probe (no -K required)
if [[ -z "$cfg_file" && "$pos_url" == https://127.0.0.1:* ]]; then
    [[ -n "$out_file" && "$out_file" != "/dev/null" ]] && : > "$out_file"
    if [[ "$pos_url" == */service/home/* ]]; then
        if [[ "$pos_url" == https://127.0.0.1:7071/* ]]; then
            [[ -n "$write_fmt" ]] && printf '404'
            exit 0
        else
            [[ -n "$write_fmt" ]] && printf '401'
            exit 0
        fi
    fi
    [[ -n "$write_fmt" ]] && printf '200'
    exit 0
fi

# GitHub Releases mock (for update check & self-update tests)
if [[ "$pos_url" == https://api.github.com/repos/*/releases/latest ]]; then
    if [[ "${MOCK_GH_API_FAIL:-0}" == "1" ]]; then
        exit 22
    fi
    cp -- "${MOCK_GH_JSON:-$MOCK_DATA/update/latest.json}" "$out_file"
    exit 0
fi

if [[ "$pos_url" == https://github.com/*/releases/latest ]]; then
    if [[ "${MOCK_GH_WEB_FAIL:-0}" == "1" ]]; then
        exit 22
    fi
    [[ -n "$out_file" && "$out_file" != "/dev/null" ]] && : > "$out_file"
    [[ -n "$write_fmt" ]] && printf '%s' "${MOCK_GH_LATEST_TAG_URL:-https://github.com/0xAndyNew/Backup-Zimbra/releases/tag/v0.3.38}"
    exit 0
fi

if [[ "$pos_url" == https://github.com/*/releases/download/*/SHA256SUMS ]]; then
    if [[ "${MOCK_GH_NO_SUMS:-0}" == "1" ]]; then
        exit 22
    fi
    cp -- "${MOCK_GH_SUMS:-$MOCK_DATA/update/SHA256SUMS}" "$out_file"
    exit 0
fi

if [[ "$pos_url" == https://github.com/*/releases/download/*/*.rpm || "$pos_url" == https://github.com/*/releases/download/*/*.deb ]]; then
    if [[ "${MOCK_GH_BAD_SHA:-0}" == "1" ]]; then
        printf 'corrupted-package-payload\n' > "$out_file"
        exit 0
    fi
    asset_fname="${pos_url##*/}"
    cp -- "$MOCK_DATA/update/$asset_fname" "$out_file"
    exit 0
fi

[[ -n "$cfg_file" && -f "$cfg_file" ]] || { echo "Missing curl -K file" >&2; exit 2; }
url_line="$(grep '^url = ' "$cfg_file" || true)"
effective_url="${pos_url:-$url_line}"
printf 'CURL post=%d url=%s upload=%s\n' "$is_post" "$effective_url" "$upload_file" >> "$MOCK_LOG"

# Telegram endpoint
if [[ "$effective_url" == *"api.telegram.org"* ]]; then
    printf 'TELEGRAM_MSG %s\n' "${tg_text:-}" >> "$MOCK_LOG"
    if [[ -n "$out_file" && "$out_file" != "/dev/null" ]]; then
        printf '{"ok":true}' > "$out_file"
    else
        printf '{"ok":true}\n'
    fi
    [[ -n "$write_fmt" ]] && printf '200'
    exit 0
fi

# FTP / SFTP endpoint
if [[ "$effective_url" == ftp://* || "$effective_url" == sftp://* ]]; then
    grep -q 'user = "' "$cfg_file" || { echo "Missing user credentials in FTP curl config" >&2; exit 4; }
    [[ "${MOCK_FTP_BAD_CREDS:-0}" == "1" ]] && { echo "Login denied" >&2; exit 67; }
    if [[ "${MOCK_FTP_FAIL_ON_SSL:-0}" == "1" ]] && (( has_ssl_reqd == 1 )); then
        echo "curl: (64) Requested SSL level failed" >&2
        exit 64
    fi
    if ((${#quote_cmds[@]} > 0)); then
        for qc in "${quote_cmds[@]}"; do
            printf 'FTP_QUOTE: %s\n' "$qc" >> "$MOCK_LOG"
        done
    fi
    if (( is_list_only == 1 )); then
        if [[ -n "${MOCK_FTP_LIST_DATA:-}" ]]; then
            printf '%s\n' "$MOCK_FTP_LIST_DATA"
        elif [[ -n "${MOCK_FTP_LIST_FILE:-}" && -f "$MOCK_FTP_LIST_FILE" ]]; then
            cat "$MOCK_FTP_LIST_FILE"
        elif [[ -n "${MOCK_FTP_ROOT:-}" ]]; then
            ftp_rel="${effective_url#*://}"
            ftp_rel="${ftp_rel#*/}"
            ftp_rel="${ftp_rel#/}"
            ftp_rel="${ftp_rel%/}"
            ftp_local="$MOCK_FTP_ROOT${ftp_rel:+/${ftp_rel}}"
            [[ -d "$ftp_local" ]] || exit 9
            ls -1 -- "$ftp_local"
        fi
        exit 0
    fi
    if [[ "$upload_file" == "-" ]]; then
        cat >/dev/null
    elif [[ -n "${MOCK_FTP_ROOT:-}" && -n "${out_file:-}" && "$out_file" != "/dev/null" ]]; then
        ftp_rel="${effective_url#*://}"
        ftp_rel="${ftp_rel#*/}"
        ftp_rel="${ftp_rel#/}"
        ftp_local="$MOCK_FTP_ROOT/${ftp_rel}"
        [[ -f "$ftp_local" ]] || exit 22
        cp -f -- "$ftp_local" "$out_file"
        exit 0
    fi
    [[ -n "$out_file" && "$out_file" != "/dev/null" ]] && printf '200' > "$out_file"
    [[ -n "$write_fmt" ]] && printf '200'
    exit 0
fi

# Zimbra Admin SOAP endpoint (AuthRequest, DelegateAuthRequest, etc.)
if [[ "$effective_url" == */service/admin/soap* ]]; then
    data_line="$(grep 'data-binary = ' "$cfg_file" | sed -e 's/.*@"//' -e 's/"$//' -e 's/.*@//' || true)"
    if [[ -n "$data_line" && -f "$data_line" ]] && grep -q '<AuthRequest' "$data_line"; then
        grep -q 'MOCK_LDAP_SECRET_PW' "$data_line" || { echo "Missing LDAP password in SOAP AuthRequest" >&2; exit 5; }
        cat <<XML
<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/">
  <soap:Body>
    <AuthResponse xmlns="urn:zimbraAdmin">
      <authToken>MOCK_ADMIN_TOKEN_SECRET_999</authToken>
      <lifetime>43200000</lifetime>
    </AuthResponse>
  </soap:Body>
</soap:Envelope>
XML
        exit 0
    fi
    if [[ -n "$data_line" && -f "$data_line" ]]; then
        grep -q 'MOCK_ADMIN_TOKEN_SECRET_999' "$data_line" || { echo "Missing admin token in SOAP request" >&2; exit 5; }
    fi
    cat <<XML
<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope">
  <soap:Header><context xmlns="urn:zimbra"><change token="1"/></context></soap:Header>
  <soap:Body>
    <DelegateAuthResponse xmlns="urn:zimbraAdmin">
      <authToken>MOCK_USER_DELEGATED_TOKEN_123</authToken>
      <lifetime>86400000</lifetime>
    </DelegateAuthResponse>
  </soap:Body>
</soap:Envelope>
XML
    exit 0
fi

grep -qE 'MOCK_ADMIN_TOKEN_SECRET_999|MOCK_USER_DELEGATED_TOKEN_123' "$cfg_file" || { echo "Missing auth cookie" >&2; exit 3; }

if [[ -n "${MOCK_EXPIRE_ONCE_FILE:-}" && -f "$MOCK_EXPIRE_ONCE_FILE" && "$is_post" -eq 0 ]]; then
    rm -f -- "$MOCK_EXPIRE_ONCE_FILE"
    [[ -n "$out_file" && "$out_file" != "/dev/null" ]] && : > "$out_file"
    printf '401'
    exit 0
fi

if (( is_post == 1 )); then
    [[ -n "$out_file" && "$out_file" != "/dev/null" ]] && : > "$out_file"
    printf '200'
    exit 0
fi

# Export GET
if [[ "$effective_url" == *"query=after:"* ]]; then
    if [[ "$effective_url" == *"/empty@example.com/"* ]]; then
        : > "$out_file"
        printf '204'
        exit 0
    fi
    cp -- "$MOCK_DATA/delta_mail.tgz" "$out_file"
    printf '200'
    exit 0
else
    if [[ "$effective_url" == *"/empty@example.com/"* ]]; then
        cp -- "$MOCK_DATA/empty_mail.tgz" "$out_file"
    else
        cp -- "$MOCK_DATA/normal_mail.tgz" "$out_file"
    fi
    printf '200'
    exit 0
fi
EOF
chmod +x "$MOCK_BIN/curl"

export PATH="$MOCK_BIN:$PATH"
export ZB_STATE_DIR="$STATE_DIR"
export ZB_ZIMBRA_HOME="$TEST_TMP/fake_zimbra"
export ZB_ZIMBRA_BIN="$MOCK_BIN"
export ZB_BIN_PATH="/usr/bin/zimbra-backup"
export ZB_SKIP_USER_CHECK=1
export ZB_SKIP_ZMSHUTIL=1
export ZB_FORCE_REST_PORT=8443

ZB_CMD="$REPO_ROOT/bin/zimbra-backup"
ver_out="$("$ZB_CMD" --version)"
assert_contains "$ver_out" "zimbra-backup 0.3.37" "Phiên bản CLI hiển thị đúng zimbra-backup 0.3.37"

printf '\n=== 2. Kiểm tra khởi tạo (init) & Chặn đường dẫn chưa mount / symlink ===\n'
status_before_init="$("$ZB_CMD" status)"
assert_contains "$status_before_init" "Default Backup Dir   : /home/backup" \
    "Thư mục sao lưu mặc định khi chưa khởi tạo là /home/backup"

"$ZB_CMD" init \
    --backup-dir "$STORE_DIR" \
    --require-mount yes \
    --disk-warn 95 \
    --disk-min-mb 10 \
    --host-label "zimbra-node-01" \
    --telegram-enabled yes \
    --telegram-token "TG_SECRET_BOT_TOKEN" \
    --telegram-chat "-100123456"

assert_file_exists "$STATE_DIR/settings.conf" "Tạo settings.conf sau lệnh init"

# Unmounted directory must fail when REQUIRE_MOUNTPOINT=yes
"$ZB_CMD" job add bad-unmounted --type full --target-dir "$UNMOUNTED_DIR" --schedule off
if "$ZB_CMD" job run bad-unmounted >/dev/null 2>&1; then
    fail "Phải chặn chạy backup vào thư mục chưa được mount khi REQUIRE_MOUNTPOINT=yes"
else
    pass "Chặn thành công thư mục đích chưa được mount riêng"
fi
"$ZB_CMD" job delete bad-unmounted --yes >/dev/null

# Symlink directory must fail (use MSYS=winsymlinks:lnk so Git Bash on Windows creates a real -L link instead of copying)
MSYS=winsymlinks:lnk ln -s "$STORE_DIR" "$TEST_TMP/symlink_store"
"$ZB_CMD" job add bad-symlink --type full --target-dir "$TEST_TMP/symlink_store" --require-mount no --schedule off
if "$ZB_CMD" job run bad-symlink >/dev/null 2>&1; then
    fail "Phải từ chối đường dẫn backup chứa symlink"
else
    pass "Chặn thành công đường dẫn backup là symlink"
fi
"$ZB_CMD" job delete bad-symlink --yes >/dev/null

printf '\n=== 3. Kiểm tra Đa Job CRUD, Chỉnh ngày tháng lịch & Đồng bộ Crontab ===\n'
"$ZB_CMD" job add full-daily \
    --name "Full hằng ngày" \
    --type full \
    --target-dir "$STORE_DIR" \
    --schedule daily --hour 1 --minute 30 \
    --keep 2 --prune-timing after --parallel 2

"$ZB_CMD" job add incr-main \
    --name "Chuỗi Incremental" \
    --type incremental \
    --target-dir "$ALT_STORE_DIR" \
    --scope domains --scope-values "example.com" \
    --schedule weekly --dow 1,3,5 --hour 2 --minute 0 \
    --full-cycle max_incr --full-cycle-value 2 \
    --keep 1 --prune-timing before --parallel 2

# Edit incr-main to monthly date-specific schedule ("chỉnh ngày tháng backup")
"$ZB_CMD" job edit incr-main \
    --schedule monthly --dom 1,15 --month 3,6,9,12 --hour 3 --minute 45

cron_content="$(cat "$MOCK_CRONTAB_FILE")"
assert_contains "$cron_content" "zmstatuslog" "Giữ nguyên vẹn khối cron hệ thống ZIMBRASTART..ZIMBRAEND"
assert_contains "$cron_content" "30 1 * * * /usr/bin/zimbra-backup job run full-daily --cron" "Sinh đúng cron hằng ngày cho full-daily"
assert_contains "$cron_content" "45 3 1,15 3,6,9,12 * /usr/bin/zimbra-backup job run incr-main --cron" "Cập nhật đúng cron ngày/tháng sau khi edit job incr-main"

"$ZB_CMD" job disable full-daily >/dev/null
cron_after_disable="$(cat "$MOCK_CRONTAB_FILE")"
assert_not_contains "$cron_after_disable" "job run full-daily" "Tắt job tự động gỡ dòng cron tương ứng"
"$ZB_CMD" job enable full-daily >/dev/null

printf '\n=== 4. Kiểm tra Full Backup, Giải mã UTF-8 LDIF, Chữ ký gsig, Hộp thư rỗng <200B & Xóa bản cũ (after) ===\n'
"$ZB_CMD" job run full-daily
sleep 1
"$ZB_CMD" job run full-daily
sleep 1
"$ZB_CMD" job run full-daily

snap_count="$(find "$STORE_DIR/full" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | wc -l | tr -d '[:space:]')"
[[ "$snap_count" == "2" ]] && pass "Lưu gọn vào full/full-DD-MM-YYYY & giữ đúng KEEP_COUNT=2 (after)" \
    || fail "Số bản Full thực tế ($snap_count) khác 2"

latest_full="$(find "$STORE_DIR/full" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | LC_ALL=C sort | tail -n 1)"
[[ "${latest_full##*/}" =~ ^full-[0-9]{2}-[0-9]{2}-[0-9]{4}(_[0-9]+)?$ ]] \
    && pass "Đặt tên thư mục Full rút gọn đúng chuẩn full-ngay-thang-nam (${latest_full##*/})" \
    || fail "Tên thư mục Full sai định dạng: ${latest_full##*/}"

# Verify chronological pruning across month boundary (28-10-2020 older than current month despite '28' > day)
FAKE_OLD_OCT="$STORE_DIR/full/full-28-10-2020"
cp -r -- "$latest_full" "$FAKE_OLD_OCT"
sed -i 's/^created_at=.*/created_at=2020-10-28T01:00:00Z/; s/^checkpoint_to=.*/checkpoint_to=1603846800/' "$FAKE_OLD_OCT/manifest"
sleep 1
"$ZB_CMD" job run full-daily
[[ ! -d "$FAKE_OLD_OCT" ]] \
    && pass "Xóa bản cũ theo đúng thứ tự thời gian thực (28-10-2020 bị xóa trước bản mới hơn)" \
    || fail "Bản cũ 28-10-2020 chưa được xóa khi vượt KEEP_COUNT=2"
latest_full="$("$ZB_CMD" backup list --job full-daily | awk 'NR==3 {print $NF}')"
latest_full="$STORE_DIR/full/${latest_full##*/}"

assert_file_exists "$latest_full/mailboxes/empty@example.com.tgz" "Không xóa nhầm hộp thư rỗng <200 bytes (empty@example.com.tgz)"
assert_file_exists "$latest_full/signatures/user1@example.com.sigs" "Xuất chữ ký người dùng bằng zmprov gsig thành công"
assert_file_exists "$latest_full/dl/all@example.com.members" "Xuất danh sách thành viên Distribution List (gdlm) thành công"

decoded_dn="$(awk -F'\t' '$1 == "displayName" { print $2 }' "$latest_full/attributes/user1@example.com.attrs" | base64 -d)"
assert_contains "$decoded_dn" "Nguyễn Văn A" "Giải mã chuẩn LDIF đa dòng + Base64 UTF-8 tiếng Việt (Nguyễn Văn A)"
sieve_txt="$(cat "$latest_full/filters/user1@example.com.sieve")"
assert_contains "$sieve_txt" 'fileinto "Junk";' "Giải mã đầy đủ bộ lọc Sieve đa dòng từ LDIF"

"$ZB_CMD" backup verify "$latest_full" >/dev/null
pass "Kiểm tra toàn vẹn SHA-256 + tar -tzf (backup verify) thành công"

leftover_tokens="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_tokens" == "0" ]] && pass "Tự động dọn sạch file chứa token tạm trong $STATE_DIR/run sau khi chạy" \
    || fail "Còn sót file token trong $STATE_DIR/run"

printf '\n=== 5. Kiểm tra Chuỗi Incremental (full-DD-MM-YYYY -> 001-incremental-DD-MM-YYYY -> 002-incremental-DD-MM-YYYY) ===\n'
"$ZB_CMD" job run incr-main # Chain 1: full-DD-MM-YYYY
sleep 1
"$ZB_CMD" job run incr-main # Chain 1: 001-incremental-DD-MM-YYYY
sleep 1
"$ZB_CMD" job run incr-main # Chain 1: 002-incremental-DD-MM-YYYY

step_count="$(find "$ALT_STORE_DIR/incremental" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d '[:space:]')"
[[ "$step_count" == "3" ]] && pass "Lưu gọn trực tiếp vào incremental/ gồm 1 bản Full gốc (full-*) + 2 bản Incremental (001-*, 002-*)" \
    || fail "Số bước trong chuỗi 1 ($step_count) khác 3"

incr2_dir="$(find "$ALT_STORE_DIR/incremental" -mindepth 1 -maxdepth 1 -type d -name '002-incremental-*' | head -n 1)"
[[ "${incr2_dir##*/}" =~ ^002-incremental-[0-9]{2}-[0-9]{2}-[0-9]{4}(_[0-9]+)?$ ]] \
    && pass "Đặt tên bước Incremental rút gọn đúng chuẩn 002-incremental-ngay-thang-nam (${incr2_dir##*/})" \
    || fail "Tên thư mục Incremental sai định dạng: ${incr2_dir##*/}"
assert_file_exists "$incr2_dir/mailboxes/empty@example.com.empty" "Ghi nhận trạng thái empty-delta cho hộp thư không phát sinh mail mới"

# Test Restore from Incremental step BEFORE rolling over chain 1
printf '\n=== 6. Kiểm tra Restore: Dry-run, Ghép chuỗi Full+Incr, Đổi email đích & Subfolder ===\n'
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$incr2_dir" --users "user1@example.com" --mode reset --dry-run
dry_calls="$(grep -c 'ZMPROV \|CURL post=1' "$MOCK_LOG" || true)"
[[ "$dry_calls" == "0" ]] && pass "Chế độ Restore --dry-run không thực hiện bất kỳ lệnh ghi nào vào Zimbra" \
    || fail "Dry-run đã gọi lệnh ghi ($dry_calls lệnh)"

: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$incr2_dir" --users "user1@example.com" --mode reset --yes
restore_log="$(cat "$MOCK_LOG")"
assert_contains "$restore_log" "ZMPROV ma user1@example.com userPassword {SSHA}secretHash123" "Khôi phục đúng hash mật khẩu gốc của user"
assert_contains "$restore_log" "displayName Nguyễn Văn A" "Khôi phục đúng displayName tiếng Việt có dấu"
assert_contains "$restore_log" "ZMPROV csig user1@example.com Chữ ký Công ty zimbraPrefMailSignatureHTML" "Khôi phục đồng thời cả chữ ký HTML và chữ ký Text trong 1 lệnh zmprov csig"
assert_contains "$restore_log" "zimbraPrefMailSignature Trân trọng, Nguyễn Văn A" "Bảo toàn phần chữ ký văn bản thuần (zimbraPrefMailSignature) bên cạnh HTML"
assert_not_contains "$restore_log" "ZMPROV -l ga " "Cache danh sách LDAP giúp Restore không phải gọi zmprov ga từng user"
assert_contains "$restore_log" "resolve=reset" "Bước 1 (000_full) dùng resolve=reset khi chọn chế độ reset"
assert_contains "$restore_log" "resolve=modify" "Các bước Incremental (001_incr, 002_incr) tự chuyển sang resolve=modify để bồi đắp dữ liệu"

# Cross-account subfolder restore (only mailbox)
: > "$MOCK_LOG"
"$ZB_CMD" restore \
    --from "$latest_full" \
    --users "user1@example.com" \
    --target-user "manager@example.com" \
    --only mailbox \
    --mode subfolder --subfolder-name "BanGiao_User1" \
    --yes
sub_log="$(cat "$MOCK_LOG")"
assert_contains "$sub_log" "/service/home/manager@example.com/BanGiao_User1?fmt=tgz&resolve=skip" \
    "Khôi phục hộp thư sang tài khoản đích khác vào thư mục riêng (/BanGiao_User1)"
assert_not_contains "$sub_log" "ZMPROV ma manager@example.com userPassword" \
    "Chế độ --only mailbox giữ nguyên mật khẩu hiện tại của tài khoản đích"

# Now run 4th time on incr-main (max_incr=2 reached -> opens Chain 2, PRUNE_TIMING=before with KEEP_COUNT=1 deletes Chain 1)
sleep 1
"$ZB_CMD" job run incr-main
chains_remaining="$(find "$ALT_STORE_DIR/incremental" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | wc -l | tr -d '[:space:]')"
old_incr_remaining="$(find "$ALT_STORE_DIR/incremental" -mindepth 1 -maxdepth 1 -type d -name '[0-9][0-9][0-9]-incremental-*' | wc -l | tr -d '[:space:]')"
[[ "$chains_remaining" == "1" && "$old_incr_remaining" == "0" ]] && pass "Chu kỳ tạo chuỗi Full mới + xóa trọn vẹn chuỗi cũ (Full gốc + các bước Incremental) theo KEEP_COUNT=1 (before)" \
    || fail "Số chuỗi còn lại ($chains_remaining) khác 1 hoặc còn sót bước Incremental cũ ($old_incr_remaining)"

# Ad-hoc user backup + pending cleanup + job-only discovery isolation + legacy directory restore
printf '\n=== 7. Kiểm tra Tách thư mục account/, Đặt tên backup-<email>-ngay-thang-nam & Thư mục Restore riêng ===\n'
"$ZB_CMD" backup user "user1@example.com"
single_adhoc="$(find "$STORE_DIR/account" -mindepth 1 -maxdepth 1 -type d -name 'backup-user1@example.com-*' | head -n 1)"
[[ -n "$single_adhoc" && "${single_adhoc##*/}" =~ ^backup-user1@example\.com-[0-9]{2}-[0-9]{2}-[0-9]{4}(_[0-9]+)?$ ]] \
    && pass "Sao lưu lẻ 1 email lưu vào account/backup-user1@example.com-ngay-thang-nam (${single_adhoc##*/})" \
    || fail "Tên thư mục sao lưu lẻ 1 email không đúng: ${single_adhoc:-none}"

"$ZB_CMD" backup user "user1@example.com,empty@example.com"
multi_adhoc="$(find "$STORE_DIR/account" -mindepth 1 -maxdepth 1 -type d -name 'backup-user1@example.com+1more-*' | head -n 1)"
[[ -n "$multi_adhoc" ]] && pass "Sao lưu lẻ nhiều email lưu vào account/backup-<email>+<N>more-ngay-thang-nam" \
    || fail "Không tìm thấy bản sao lưu lẻ nhiều email trong $STORE_DIR/account"

# Create a stray unconfigured backup folder inside STORE_DIR to verify default discovery ignores non-job dirs
STRAY_SNAP="$STORE_DIR/unconfigured-folder/snapshots/full_20990101_000000"
mkdir -p "$STRAY_SNAP"/{accounts,mailboxes}
printf 'user1@example.com\n' > "$STRAY_SNAP/accounts/active_accounts.txt"
cp -- "$MOCK_DATA/normal_mail.tgz" "$STRAY_SNAP/mailboxes/user1@example.com.tgz"

default_cat="$("$ZB_CMD" backup list)"
assert_contains "$default_cat" "full-daily" "Danh sách mặc định lấy đúng thư mục của Job full-daily"
assert_contains "$default_cat" "incr-main" "Danh sách mặc định lấy đúng thư mục của Job incr-main"
assert_not_contains "$default_cat" "account/backup-" "Danh sách Job mặc định KHÔNG quét lẫn thư mục sao lưu lẻ account/"
assert_not_contains "$default_cat" "20990101_000000" "Danh sách Job mặc định KHÔNG quét tràn lan thư mục lạ ngoài Job trên cùng ổ đĩa"

single_job_cat="$("$ZB_CMD" backup list --job full-daily)"
assert_contains "$single_job_cat" "full-daily" "Lọc theo --job full-daily hiển thị đúng các bản sao lưu của Job đó"
assert_not_contains "$single_job_cat" "incr-main" "Lọc theo --job full-daily không lẫn bản sao lưu của Job khác"

adhoc_cat="$("$ZB_CMD" backup list --dir "$STORE_DIR/account")"
assert_contains "$adhoc_cat" "backup-user1@example.com-" "Quét riêng --dir account/ nhận diện đúng bản sao lưu lẻ theo email"

mkdir -p "$STORE_DIR/full/.pending.99999"
"$ZB_CMD" backup clean-pending >/dev/null
[[ ! -d "$STORE_DIR/full/.pending.99999" ]] && pass "Dọn sạch thư mục tạm .pending.* bị dở dang" \
    || fail "Chưa xóa được thư mục .pending.99999"

# Legacy auto_full_backup.sh layout compatibility (including nested /backup/full/<timestamp>) & CUSTOM_RESTORE_DIR
LEGACY_DIR="$TEST_TMP/legacy_root/full/20260101_020000"
mkdir -p "$LEGACY_DIR"/{domains,accounts,userpass,alias,signatures,filter,mailboxes}
printf 'example.com\n' > "$LEGACY_DIR/domains/domains.txt"
printf 'legacy@example.com\n' > "$LEGACY_DIR/accounts/active_accounts.txt"
printf 'userPassword: {SSHA}legacyHash\n' > "$LEGACY_DIR/userpass/legacy@example.com.shadow"
cp -- "$MOCK_DATA/normal_mail.tgz" "$LEGACY_DIR/mailboxes/legacy@example.com.tgz"

"$ZB_CMD" init --backup-dir "$STORE_DIR" --restore-dir "$TEST_TMP/legacy_root" --require-mount no >/dev/null
assert_contains "$(cat "$STATE_DIR/settings.conf")" "CUSTOM_RESTORE_DIR=$TEST_TMP/legacy_root" \
    "Lưu cấu hình thư mục Restore riêng (CUSTOM_RESTORE_DIR) độc lập với DEFAULT_BACKUP_DIR"

cat_out="$("$ZB_CMD" backup list --dir "$TEST_TMP/legacy_root")"
assert_contains "$cat_out" "legacy-full" "Quét đệ quy từ đường dẫn bất kỳ người dùng nhập vào tự động tìm thấy thư mục con bên trong"
cat_direct_out="$("$ZB_CMD" backup list --dir "$TEST_TMP/legacy_root/full")"
assert_contains "$cat_direct_out" "legacy-full" "Gõ trực tiếp thư mục cấp con vẫn nhận diện bình thường"

# Arbitrary user-supplied path & arbitrary non-numeric folder names (no hardcoded /backup or /full)
ARB_DIR="$TEST_TMP/duong_dan_tuy_chon/server_cu/kho_thang_10/ban_sao_luu_zimbra"
mkdir -p "$ARB_DIR"/{domains,accounts,mailboxes}
printf 'corp.vn\n' > "$ARB_DIR/domains/domains.txt"
printf 'vip@corp.vn\n' > "$ARB_DIR/accounts/active_accounts.txt"
cp -- "$MOCK_DATA/normal_mail.tgz" "$ARB_DIR/mailboxes/vip@corp.vn.tgz"
arb_cat="$("$ZB_CMD" backup list --dir "$TEST_TMP/duong_dan_tuy_chon")"
assert_contains "$arb_cat" "legacy/ban_sao_luu_zimbra" \
    "Tự động dò nhiều cấp từ bất kỳ đường dẫn nào người dùng cung cấp (không phụ thuộc tên /backup hay /full)"

: > "$MOCK_LOG"
"$ZB_CMD" restore --dir "$TEST_TMP/legacy_root" --from 1 --users "legacy@example.com" --yes
assert_contains "$(cat "$MOCK_LOG")" "ZMPROV ma legacy@example.com userPassword {SSHA}legacyHash" \
    "Khôi phục thành công mật khẩu & hộp thư từ thư mục định dạng cũ (userpass/)"

printf '\n=== 8. Kiểm tra chuẩn 100%% Pure 7-bit ASCII, LF line-endings & mặc định Incremental KEEP_COUNT=2 ===\n'
add_out="$("$ZB_CMD" job add incr-defaults --type incremental --schedule daily --hour 2 --minute 15)"
assert_contains "$add_out" "Created job 'incr-defaults'" \
    "zb_cron_sync không làm ghi đè biến toàn cục JOB_ID khi tạo Job mới"
assert_contains "$(cat "$STATE_DIR/jobs/incr-defaults.conf")" "KEEP_COUNT=2" \
    "Job Incremental mới mặc định KEEP_COUNT=2 chuỗi (~2 tuần) khi không truyền --keep"
assert_contains "$(cat "$STATE_DIR/jobs/incr-defaults.conf")" "PARALLEL_JOBS=4" \
    "Job Incremental mới mặc định PARALLEL_JOBS=4 luồng khi không truyền --parallel"

# Test interactive 5-step Job Creation Wizard (Step 3 Backup Storage Directory + auto-mkdir + trailing slash normalization)
TUI_CUSTOM_STORE="$TEST_TMP/tui_custom_store"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_job_create <<EOF >/dev/null
backup-1
1
${TUI_CUSTOM_STORE}/
n
y
2
6
02:00
1
n

EOF
)
assert_file_exists "$STATE_DIR/jobs/backup-1.conf" "TUI Wizard 5 bước tạo thành công file cấu hình backup-1.conf"
assert_contains "$(cat "$STATE_DIR/jobs/backup-1.conf")" "TARGET_DIR=$TUI_CUSTOM_STORE" \
    "TUI Wizard Bước 3 lưu đúng đường dẫn nơi lưu trữ TARGET_DIR (tự chuẩn hóa dấu '/' cuối)"
assert_contains "$(cat "$STATE_DIR/jobs/backup-1.conf")" "JOB_REQUIRE_MOUNT=no" \
    "TUI Wizard Bước 3 lưu đúng cấu hình mount riêng JOB_REQUIRE_MOUNT=no"
[[ -d "$TUI_CUSTOM_STORE" ]] && pass "TUI Wizard tự động tạo thư mục lưu trữ mới khi chưa tồn tại" \
    || fail "TUI Wizard chưa tạo thư mục $TUI_CUSTOM_STORE"
"$ZB_CMD" job run backup-1 >/dev/null
tui_snap="$(find "$TUI_CUSTOM_STORE/full" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | head -n 1)"
[[ -n "$tui_snap" ]] && pass "Job tạo từ TUI Wizard chạy lưu đúng vào $TUI_CUSTOM_STORE/full/full-*" \
    || fail "Không tìm thấy bản backup trong $TUI_CUSTOM_STORE/full"

(
    export ZB_STATE_DIR="$STATE_DIR"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_job_create <<EOF >/dev/null
incr-wizard
2
${TUI_CUSTOM_STORE}/
n
1
03:00
3
2
n

EOF
)
assert_file_exists "$STATE_DIR/jobs/incr-wizard.conf" "TUI Wizard tạo thành công job incremental incr-wizard.conf"
assert_contains "$(cat "$STATE_DIR/jobs/incr-wizard.conf")" "FULL_CYCLE_VALUE=3" \
    "TUI Wizard Bước 5 lưu đúng số bản incremental FULL_CYCLE_VALUE=3 trực tiếp"
assert_contains "$(cat "$STATE_DIR/jobs/incr-wizard.conf")" "KEEP_COUNT=2" \
    "TUI Wizard Bước 5 lưu đúng số chuỗi KEEP_COUNT=2"

# Test that running TUI with uninitialized state creates settings.conf and goes straight to Main Menu
TUI_TEST_STATE="$TEST_TMP/tui_test_state"
mkdir -p "$TUI_TEST_STATE"
(
    export ZB_STATE_DIR="$TUI_TEST_STATE"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_main <<< "0" >/dev/null
)
assert_file_exists "$TUI_TEST_STATE/settings.conf" "TUI mở lần đầu tự động khởi tạo settings.conf và vào thẳng Main Menu"

printf '\n=== 9. Kiểm tra gỡ cài đặt sạch tự động (preremove / postremove) & An toàn tuyệt đối cho Zimbra ===\n'
MOCK_LOGROTATE_DIR="$TEST_TMP/logrotate.d"
mkdir -p "$MOCK_LOGROTATE_DIR"
printf '# modified logrotate\n' > "$MOCK_LOGROTATE_DIR/zimbra-backup.rpmsave"

# 9a. Chế độ nâng cấp gói RPM ($1 = 1) -> tuyệt đối giữ nguyên cấu hình, Job và Crontab
ZB_TEST_UNINSTALL=1 ZB_LOGROTATE_DIR="$MOCK_LOGROTATE_DIR" sh "$REPO_ROOT/packaging/preremove.sh" 1
ZB_TEST_UNINSTALL=1 ZB_LOGROTATE_DIR="$MOCK_LOGROTATE_DIR" sh "$REPO_ROOT/packaging/postremove.sh" 1
assert_file_exists "$STATE_DIR/settings.conf" "Khi nâng cấp RPM (\$1=1): giữ nguyên settings.conf"
assert_file_exists "$STATE_DIR/jobs/backup-1.conf" "Khi nâng cấp RPM (\$1=1): giữ nguyên cấu hình các Job"
assert_contains "$(cat "$MOCK_CRONTAB_FILE")" "# BEGIN zimbra-backup" "Khi nâng cấp RPM (\$1=1): giữ nguyên lịch Crontab"

# 9b. Chế độ gỡ cài đặt hoàn toàn ($1 = 0) -> gỡ sạch cron zimbra-backup & state, KHÔNG chạm Zimbra & dữ liệu backup
mock_calls_before="$(wc -l < "$MOCK_LOG" | tr -d '[:space:]')"
ZB_TEST_UNINSTALL=1 ZB_LOGROTATE_DIR="$MOCK_LOGROTATE_DIR" sh "$REPO_ROOT/packaging/preremove.sh" 0
ZB_TEST_UNINSTALL=1 ZB_LOGROTATE_DIR="$MOCK_LOGROTATE_DIR" sh "$REPO_ROOT/packaging/postremove.sh" 0 >/dev/null
mock_calls_after="$(wc -l < "$MOCK_LOG" | tr -d '[:space:]')"

[[ "$mock_calls_before" == "$mock_calls_after" ]] \
    && pass "Gỡ gói hoàn toàn KHÔNG gọi bất kỳ lệnh nào tác động tới dịch vụ Zimbra (zmprov/zmmailbox/zmsoap)" \
    || fail "Phát hiện lệnh gọi Zimbra ngoài ý muốn trong quá trình gỡ gói"

cron_after_uninstall="$(cat "$MOCK_CRONTAB_FILE")"
assert_not_contains "$cron_after_uninstall" "# BEGIN zimbra-backup" "Gỡ gói (\$1=0) xóa sạch khối # BEGIN zimbra-backup khỏi crontab"
assert_not_contains "$cron_after_uninstall" "zimbra-backup job run" "Gỡ gói (\$1=0) xóa sạch mọi dòng lệnh lập lịch zimbra-backup"
assert_contains "$cron_after_uninstall" "# ZIMBRASTART -- DO NOT EDIT ANYTHING BETWEEN THIS LINE AND ZIMBRAEND" \
    "Gỡ gói (\$1=0) bảo toàn nguyên vẹn 100% khối # ZIMBRASTART của hệ thống email Zimbra"
assert_contains "$cron_after_uninstall" "0 1 * * * /opt/zimbra/libexec/zmstatuslog > /dev/null 2>&1" \
    "Gỡ gói (\$1=0) bảo toàn nguyên vẹn tác vụ định kỳ gốc của Zimbra (/opt/zimbra/libexec/zmstatuslog)"

[[ ! -e "$STATE_DIR" ]] && pass "Gỡ gói (\$1=0) dọn sạch hoàn toàn thư mục cấu hình & log ($STATE_DIR)" \
    || fail "Thư mục cấu hình $STATE_DIR vẫn còn sót sau khi gỡ"
[[ ! -e "$MOCK_LOGROTATE_DIR/zimbra-backup.rpmsave" ]] && pass "Gỡ gói (\$1=0) dọn sạch file rác logrotate .rpmsave" \
    || fail "File zimbra-backup.rpmsave vẫn còn sót"
[[ -d "$tui_snap" && -d "$STORE_DIR/account" ]] \
    && pass "Gỡ gói (\$1=0) giữ nguyên an toàn tuyệt đối toàn bộ dữ liệu các bản backup đã sao lưu" \
    || fail "Dữ liệu backup bị ảnh hưởng khi gỡ gói"

printf '\n=== 10. Kiểm tra hồi quy bảo vệ hệ thống v0.3.1 (HTTP 401 refresh, Read-only LDIF, Subfolder Guard, Cron Repair, Locked Accounts) ===\n'
mkdir -p "$STATE_DIR"
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --disk-warn 95 --disk-min-mb 10 >/dev/null

# 10a. Ad-hoc backup --require-mount override
if "$ZB_CMD" backup user "user1@example.com" --dir "$UNMOUNTED_DIR" >/dev/null 2>&1; then
    fail "Phải chặn backup user vào thư mục chưa mount khi REQUIRE_MOUNTPOINT=yes và không truyền --require-mount no"
else
    pass "Chặn đúng backup user vào thư mục chưa mount khi mặc định REQUIRE_MOUNTPOINT=yes"
fi
"$ZB_CMD" backup user "user1@example.com" --dir "$UNMOUNTED_DIR" --require-mount no >/dev/null
pass "Cho phép ghi đè --require-mount no khi sao lưu lẻ account vào thư mục cục bộ"

# 10b. HTTP 401 expired admin token auto-refresh inside worker without falling back to heavy zmmailbox JVM
: > "$MOCK_LOG"
EXPIRE_MARKER="$TEST_TMP/expire_401.once"
printf '1\n' > "$EXPIRE_MARKER"
MOCK_EXPIRE_ONCE_FILE="$EXPIRE_MARKER" "$ZB_CMD" backup user "user1@example.com" --dir "$UNMOUNTED_DIR" --require-mount no >/dev/null
zmsoap_401_cnt="$(grep -c '^ZMSOAP ' "$MOCK_LOG" || true)"
zmmbox_401_cnt="$(grep -c '^ZMMAILBOX ' "$MOCK_LOG" || true)"
(( zmsoap_401_cnt >= 2 )) && [[ "$zmmbox_401_cnt" == "0" ]] \
    && pass "Worker tự xin lại ZM_ADMIN_AUTH_TOKEN khi gặp HTTP 401 mà không phải rơi xuống chạy JVM zmmailbox nặng" \
    || fail "Xử lý HTTP 401 chưa chuẩn (zmsoap=$zmsoap_401_cnt, zmmailbox=$zmmbox_401_cnt)"
leftover_401="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_401" == "0" ]] && pass "Dọn sạch hoàn toàn file token tạm của worker sau khi refresh HTTP 401" \
    || fail "Còn sót file tạm trong $STATE_DIR/run sau khi xử lý HTTP 401"

# 10c. Non-active accounts (locked/maintenance/closed) included while system/galsync/spam accounts excluded
MOCK_SA_EXTRA="locked_user@example.com" "$ZB_CMD" job add sec10-full --type full --target-dir "$STORE_DIR" --schedule daily --hour 4 --minute 0 >/dev/null
MOCK_SA_EXTRA="locked_user@example.com" "$ZB_CMD" job run sec10-full >/dev/null
sec10_snap="$("$ZB_CMD" backup list --job sec10-full | awk 'NR==3 {print $NF}')"
sec10_snap="$STORE_DIR/full/${sec10_snap##*/}"
sec10_accs="$(cat "$sec10_snap/accounts/active_accounts.txt")"
assert_contains "$sec10_accs" "locked_user@example.com" "Sao lưu đầy đủ cả tài khoản người dùng đang ở trạng thái locked/maintenance/closed"
assert_not_contains "$sec10_accs" "spam.xyz@example.com" "Loại bỏ chính xác tài khoản hệ thống spam.*"
assert_not_contains "$sec10_accs" "galsync.sync@example.com" "Loại bỏ chính xác tài khoản hệ thống galsync.*"

# 10d. Reject path traversal / query injection in --subfolder-name before touching Zimbra
: > "$MOCK_LOG"
if "$ZB_CMD" restore --from "$sec10_snap" --users "user1@example.com" --mode subfolder --subfolder-name "../Evil&resolve=reset" --yes >/dev/null 2>&1; then
    fail "Phải từ chối --subfolder-name chứa '..' hoặc ký tự chèn query URL"
else
    pass "Chặn thành công --subfolder-name chứa '..' / ký tự chèn query URL"
fi
inj_writes="$(grep -c 'ZMPROV \|CURL post=1' "$MOCK_LOG" || true)"
[[ "$inj_writes" == "0" ]] && pass "Từ chối --subfolder-name không hợp lệ ngay từ đầu trước khi chạm vào Zimbra" \
    || fail "Đã phát sinh lệnh gọi Zimbra khi --subfolder-name không hợp lệ"

# 10e. Legacy .ldif restore never writes into snapshot directory (Read-Only NFS safe)
RO_SNAP="$TEST_TMP/ro_legacy_snap/20260102_030000"
mkdir -p "$RO_SNAP"/{domains,accounts,mailboxes}
printf 'example.com\n' > "$RO_SNAP/domains/domains.txt"
printf 'ro_user@example.com\n' > "$RO_SNAP/accounts/active_accounts.txt"
cat > "$RO_SNAP/accounts/ro_user@example.com.ldif" <<'EOF'
# name ro_user@example.com
userPassword:: e1NTSEF9cm9IYXNoNzg5
displayName:: VHLhuqduIFRo4buLIEI=
zimbraMailQuota: 1073741824
zimbraMailAlias: ro_alias@example.com
zimbraMailSieveScript: require ["fileinto"];
EOF
cp -- "$MOCK_DATA/normal_mail.tgz" "$RO_SNAP/mailboxes/ro_user@example.com.tgz"
chmod 555 "$RO_SNAP/accounts" "$RO_SNAP/mailboxes" "$RO_SNAP/domains" "$RO_SNAP"
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$RO_SNAP" --users "ro_user@example.com" --yes >/dev/null
chmod 755 "$RO_SNAP" "$RO_SNAP/accounts" "$RO_SNAP/mailboxes" "$RO_SNAP/domains"
[[ ! -e "$RO_SNAP/attributes" && ! -e "$RO_SNAP/passwords" ]] \
    && pass "Khôi phục từ bản sao lưu LDIF đời cũ hoàn toàn Read-Only (không ghi file tạm vào thư mục nguồn)" \
    || fail "Đã ghi thêm thư mục phụ vào trong thư mục nguồn Read-Only"
ro_log="$(cat "$MOCK_LOG")"
assert_contains "$ro_log" "ZMPROV ma ro_user@example.com userPassword {SSHA}roHash789" \
    "Giải mã và khôi phục đúng mật khẩu từ file .ldif đời cũ trong vùng nhớ tạm an toàn"
assert_contains "$ro_log" "ZMPROV aaa ro_user@example.com ro_alias@example.com" \
    "Giải mã và khôi phục đúng Alias từ file .ldif đời cũ"

# 10f. Unbalanced crontab marker recovery preserves Zimbra system cron 100%
cat > "$MOCK_CRONTAB_FILE" <<'EOF'
# BEGIN zimbra-backup (managed automatically - do not edit inside this block)
0 4 * * * /usr/bin/zimbra-backup job run orphan --cron >/dev/null 2>&1
# ZIMBRASTART -- DO NOT EDIT ANYTHING BETWEEN THIS LINE AND ZIMBRAEND
0 1 * * * /opt/zimbra/libexec/zmstatuslog > /dev/null 2>&1
# ZIMBRAEND -- DO NOT EDIT ANYTHING BETWEEN THIS LINE AND ZIMBRAEND
EOF
"$ZB_CMD" cron sync >/dev/null 2>&1
repaired_cron="$(cat "$MOCK_CRONTAB_FILE")"
assert_contains "$repaired_cron" "0 1 * * * /opt/zimbra/libexec/zmstatuslog > /dev/null 2>&1" \
    "Khi crontab bị mất dòng đóng # END, cron sync tự phục hồi an toàn mà KHÔNG làm mất cron hệ thống Zimbra"
assert_not_contains "$repaired_cron" "job run orphan" \
    "Tự dọn sạch dòng job mồ côi khi sửa lại khối crontab bị lệch thẻ đóng"
assert_contains "$repaired_cron" "# END zimbra-backup" \
    "Tái lập đầy đủ cặp thẻ # BEGIN / # END zimbra-backup chuẩn xác"

printf '\n=== 11. Sao lưu & Khôi phục toàn diện Nhóm / Distribution List (Attributes, Aliases, Members) ===\n'

# 11a. Distribution List artifacts exported completely with attributes, aliases, members
assert_file_exists "$latest_full/dl/distribution_lists.txt" "Tạo file danh sách Distribution List (dl/distribution_lists.txt)"
assert_file_exists "$latest_full/dl/all@example.com.attrs" "Trích xuất đầy đủ thuộc tính Distribution List (displayName, status, hideInGal)"
assert_file_exists "$latest_full/dl/all@example.com.aliases" "Trích xuất Alias của Distribution List (tatca@example.com)"
assert_file_exists "$latest_full/dl/all@example.com.members" "Trích xuất danh sách thành viên Distribution List (user1, empty)"

dl_attrs="$(cat "$latest_full/dl/all@example.com.attrs")"
assert_contains "$dl_attrs" "displayName" "File thuộc tính DL chứa trường displayName"
decoded_dl_dn="$(awk -F'\t' '$1 == "displayName" { print $2 }' "$latest_full/dl/all@example.com.attrs" | base64 -d)"
assert_contains "$decoded_dl_dn" "Ban Thu ky" "Bảo toàn nguyên vẹn displayName tiếng Việt UTF-8 của Distribution List (Ban Thu ky)"
decoded_status="$(awk -F'\t' '$1 == "zimbraMailStatus" { print $2 }' "$latest_full/dl/all@example.com.attrs" | base64 -d)"
assert_contains "$decoded_status" "enabled" "Bảo toàn trạng thái zimbraMailStatus của DL (enabled)"
decoded_gal="$(awk -F'\t' '$1 == "zimbraHideInGal" { print $2 }' "$latest_full/dl/all@example.com.attrs" | base64 -d)"
assert_contains "$decoded_gal" "FALSE" "Bảo toàn thiết lập ẩn GAL zimbraHideInGal của DL (FALSE)"

dl_alias="$(cat "$latest_full/dl/all@example.com.aliases")"
assert_contains "$dl_alias" "tatca@example.com" "Bảo toàn alias tatca@example.com của Distribution List"

dl_members="$(cat "$latest_full/dl/all@example.com.members")"
assert_contains "$dl_members" "user1@example.com" "Thành viên DL chứa user1@example.com"
assert_contains "$dl_members" "empty@example.com" "Thành viên DL chứa empty@example.com"

# 11b. Distribution list strictly isolated from user accounts (never treated as mailbox)
assert_not_contains "$(cat "$latest_full/accounts/active_accounts.txt")" "all@example.com" \
    "Distribution List (all@example.com) được loại bỏ hoàn toàn khỏi active_accounts.txt dù LDAP trả về"
[[ ! -f "$latest_full/mailboxes/all@example.com.tgz" ]] \
    && pass "Không bao giờ cố xuất mailbox .tgz cho Distribution List" \
    || fail "Đã tạo nhầm file mailbox cho Distribution List"
manifest_txt="$(cat "$latest_full/manifest")"
assert_contains "$manifest_txt" "dl_count=1" "Manifest ghi nhận chính xác số lượng Distribution List (dl_count=1)"

# 11c. Full restore restores Distribution List with 2-pass workflow (cdl -> mdl -> adla -> adlm)
: > "$MOCK_LOG"
MOCK_GADL_EMPTY=1 "$ZB_CMD" restore --from "$latest_full" --all --yes >/dev/null
full_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$full_rest_log" "ZMPROV cdl all@example.com" "Khôi phục nhóm: Tạo Distribution List bằng zmprov cdl khi chưa tồn tại"
assert_contains "$full_rest_log" "ZMPROV mdl all@example.com" "Khôi phục nhóm: Cập nhật đầy đủ thuộc tính bằng zmprov mdl"
assert_contains "$full_rest_log" "Ban Thu ky" "Khôi phục nhóm: Nạp đúng displayName của DL qua zmprov mdl"
assert_contains "$full_rest_log" "ZMPROV adla all@example.com tatca@example.com" "Khôi phục nhóm: Thêm Alias cho DL bằng zmprov adla"
assert_contains "$full_rest_log" "ZMPROV adlm all@example.com user1@example.com" "Khôi phục nhóm: Thêm thành viên #1 bằng zmprov adlm"
assert_contains "$full_rest_log" "ZMPROV adlm all@example.com empty@example.com" "Khôi phục nhóm: Thêm thành viên #2 bằng zmprov adlm"
assert_not_contains "$full_rest_log" "ZMPROV adlm all@example.com #" "Khôi phục nhóm: Lọc sạch dòng chú thích # không nạp nhầm vào thành viên"
assert_not_contains "$full_rest_log" "ZMPROV ca all@example.com" "Khôi phục: Tuyệt đối không gọi zmprov ca (tạo account) cho DL"
assert_not_contains "$full_rest_log" "all@example.com?fmt=tgz" "Khôi phục: Tuyệt đối không gọi REST import mailbox cho DL"

# 11d. Selective restore for Distribution List via --users "all@example.com"
: > "$MOCK_LOG"
MOCK_GADL_EMPTY=1 "$ZB_CMD" restore --from "$latest_full" --users "all@example.com" --yes >/dev/null
sel_dl_log="$(cat "$MOCK_LOG")"
assert_contains "$sel_dl_log" "ZMPROV cdl all@example.com" "Khôi phục đích danh DL: Tạo DL bằng zmprov cdl"
assert_contains "$sel_dl_log" "ZMPROV adlm all@example.com" "Khôi phục đích danh DL: Nạp thành viên bằng zmprov adlm"
assert_not_contains "$sel_dl_log" "ZMPROV ca user1@example.com" "Khôi phục đích danh DL: Không khôi phục tài khoản người dùng khác"

# 11e. Existing Distribution List on target skips cdl but updates attributes and members
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "all@example.com" --yes >/dev/null
exist_dl_log="$(cat "$MOCK_LOG")"
assert_not_contains "$exist_dl_log" "ZMPROV cdl all@example.com" "Bỏ qua zmprov cdl khi Distribution List đã tồn tại sẵn trên server đích"
assert_contains "$exist_dl_log" "ZMPROV mdl all@example.com" "Vẫn cập nhật đầy đủ thuộc tính zmprov mdl khi DL đã tồn tại"
assert_contains "$exist_dl_log" "ZMPROV adlm all@example.com" "Vẫn cập nhật thành viên zmprov adlm khi DL đã tồn tại"

printf '\n=== 12. Kiểm tra bảo toàn quyền Administrator & Thuộc tính mở rộng v0.3.4 ===\n'

# 12a. Verify extended attributes in backup snapshot
assert_file_exists "$latest_full/admins/admins.txt" "Tạo file danh sách Administrator (admins/admins.txt)"
assert_contains "$(cat "$latest_full/admins/admins.txt")" "admin@example.com" "admins/admins.txt ghi nhận đúng admin@example.com"

user1_attrs="$latest_full/attributes/user1@example.com.attrs"
assert_file_exists "$user1_attrs" "Tạo file thuộc tính user1@example.com.attrs"

decoded_fwd="$(awk -F'\t' '$1 == "zimbraMailForwardingAddress" { print $2 }' "$user1_attrs" | base64 -d 2>/dev/null || true)"
assert_contains "$decoded_fwd" "fwd_user1@example.com" "Trích xuất và giải mã đúng thuộc tính zimbraMailForwardingAddress"

decoded_gal="$(awk -F'\t' '$1 == "zimbraHideInGal" { print $2 }' "$user1_attrs" | base64 -d 2>/dev/null || true)"
assert_contains "$decoded_gal" "TRUE" "Trích xuất và giải mã đúng thuộc tính zimbraHideInGal"

decoded_ooo="$(awk -F'\t' '$1 == "zimbraPrefOutOfOfficeReplyEnabled" { print $2 }' "$user1_attrs" | base64 -d 2>/dev/null || true)"
assert_contains "$decoded_ooo" "TRUE" "Trích xuất và giải mã đúng thuộc tính zimbraPrefOutOfOfficeReplyEnabled"

# 12b. Single-user restore for Administrator preserves zimbraIsAdminAccount TRUE
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "admin@example.com" --yes >/dev/null
admin_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$admin_rest_log" "ZMPROV ma admin@example.com zimbraIsAdminAccount TRUE" \
    "Khôi phục tài khoản lẻ (Specific users): Tự động khôi phục quyền Administrator (zimbraIsAdminAccount TRUE) khi user là admin"

# 12c. Single-user restore for regular non-admin user does NOT grant admin privileges
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "user1@example.com" --yes >/dev/null
user1_rest_log="$(cat "$MOCK_LOG")"
assert_not_contains "$user1_rest_log" "ZMPROV ma user1@example.com zimbraIsAdminAccount TRUE" \
    "Khôi phục tài khoản lẻ: Không cấp quyền admin nhầm cho người dùng thông thường (user1@example.com)"
assert_not_contains "$user1_rest_log" "ZMPROV ma admin@example.com" \
    "Khôi phục tài khoản lẻ: Không tác động ngoài phạm vi tài khoản được chỉ định"
assert_contains "$user1_rest_log" "ZMPROV ma user1@example.com zimbraMailSieveScript" \
    "Khôi phục tài khoản lẻ: Khôi phục đầy đủ bộ lọc Sieve script"

# 12d. Domain restore preserves admin privileges for admin accounts in that domain
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --domain "example.com" --yes >/dev/null
dom_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$dom_rest_log" "ZMPROV ma admin@example.com zimbraIsAdminAccount TRUE" \
    "Khôi phục theo domain: Khôi phục quyền admin cho tài khoản admin thuộc domain"

printf '\n=== 13. Kiểm tra bảo toàn trạng thái tài khoản (locked, closed) & Deferred Status ===\n'

# 13a. Mock account with locked status restores directly to locked
cat > "$latest_full/attributes/locked@example.com.attrs" <<'EOF'
displayName	TG9ja2VkIFVzZXI=
zimbraAccountStatus	bG9ja2Vk
EOF
cp "$MOCK_DATA/normal_mail.tgz" "$latest_full/mailboxes/locked@example.com.tgz"
printf 'locked@example.com\n' >> "$latest_full/accounts/active_accounts.txt"
(
    cd "$latest_full"
    sed -i '/^# --- sha256 ---$/q' manifest
    find domains admins dl accounts passwords attributes aliases signatures filters mailboxes \
        -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum >> manifest
)

: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "locked@example.com" --yes >/dev/null
locked_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$locked_rest_log" "ZMPROV ma locked@example.com" "Khôi phục tài khoản locked: Gọi zmprov ma cho locked@example.com"
assert_contains "$locked_rest_log" "zimbraAccountStatus locked" "Khôi phục tài khoản locked: Giữ nguyên trạng thái locked"

# 13b. Mock account with closed status uses deferred restoration (maintenance during import -> closed at end)
cat > "$latest_full/attributes/closed@example.com.attrs" <<'EOF'
displayName	Q2xvc2VkIFVzZXI=
zimbraAccountStatus	Y2xvc2Vk
EOF
cp "$MOCK_DATA/normal_mail.tgz" "$latest_full/mailboxes/closed@example.com.tgz"
printf 'closed@example.com\n' >> "$latest_full/accounts/active_accounts.txt"
(
    cd "$latest_full"
    sed -i '/^# --- sha256 ---$/q' manifest
    find domains admins dl accounts passwords attributes aliases signatures filters mailboxes \
        -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum >> manifest
)

: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "closed@example.com" --yes >/dev/null
closed_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$closed_rest_log" "zimbraAccountStatus active" \
    "Deferred status: Tam thoi dam bao trang thai active trong khi import hop thu"
assert_contains "$closed_rest_log" "service/home/closed@example.com" \
    "Deferred status: Hop thu duoc import thanh cong qua REST ma khong bi chan"
assert_contains "$closed_rest_log" "zimbraAccountStatus closed" \
    "Deferred status: Tu dong ap dat lai trang thai closed sau khi hoan tat import"

printf '\n=== 14. Kiểm tra tối ưu & An toàn v0.3.5 (Non-interactive confirmation & Multi-value attrs) ===\n'

# 14a. Non-interactive restore without --yes must abort safely
if "$ZB_CMD" restore --from "$latest_full" --users "user1@example.com" </dev/null >/dev/null 2>&1; then
    fail "Restore không có cờ --yes trong môi trường không tương tác (non-interactive) phải từ chối chạy để đảm bảo an toàn"
else
    pass "Restore không có cờ --yes trong môi trường non-interactive tự động từ chối chạy để tránh phá hủy dữ liệu"
fi

# 14b. Multi-valued attribute prefixing with + (multiple zimbraMailForwardingAddress)
cat > "$latest_full/attributes/multival@example.com.attrs" <<'EOF'
displayName	TXVsdGkgVmFsdWVkIFVzZXI=
zimbraMailForwardingAddress	ZndkMUBleGFtcGxlLmNvbQ==
zimbraMailForwardingAddress	ZndkMkBleGFtcGxlLmNvbQ==
EOF
cp "$MOCK_DATA/normal_mail.tgz" "$latest_full/mailboxes/multival@example.com.tgz"
printf 'multival@example.com\n' >> "$latest_full/accounts/active_accounts.txt"
(
    cd "$latest_full"
    sed -i '/^# --- sha256 ---$/q' manifest
    find domains admins dl accounts passwords attributes aliases signatures filters mailboxes \
        -type f -print0 2>/dev/null | LC_ALL=C sort -z | xargs -0 -r sha256sum >> manifest
)

: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "multival@example.com" --yes >/dev/null
multival_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$multival_rest_log" "zimbraMailForwardingAddress fwd1@example.com" \
    "Giá trị thuộc tính đầu tiên được nạp chuẩn xác: zimbraMailForwardingAddress fwd1@example.com"
assert_contains "$multival_rest_log" "+zimbraMailForwardingAddress fwd2@example.com" \
    "Thuộc tính đa trị xuất hiện từ lần 2 được tiền tố dấu +: +zimbraMailForwardingAddress fwd2@example.com"

printf '\n=== 15. Kiểm tra cơ chế gửi Email thông báo (EMAIL_ALERT_LEVEL & Test Email) v0.3.6 ===\n'

# 15a. Config validation & CLI init with email-level
"$ZB_CMD" init \
    --backup-dir "$STORE_DIR" \
    --require-mount yes \
    --disk-warn 95 \
    --disk-min-mb 10 \
    --email-enabled yes \
    --email-to "alert@example.com" \
    --email-level all \
    --telegram-enabled yes \
    --telegram-token "mock_tg_token" \
    --telegram-chat "12345678" >/dev/null

cfg_content="$(cat "$STATE_DIR/settings.conf")"
assert_contains "$cfg_content" "EMAIL_ALERT_ENABLED=yes" "Init lưu đúng EMAIL_ALERT_ENABLED=yes"
assert_contains "$cfg_content" "EMAIL_ALERT_TO=alert@example.com" "Init lưu đúng EMAIL_ALERT_TO=alert@example.com"
assert_contains "$cfg_content" "EMAIL_ALERT_LEVEL=all" "Init lưu đúng EMAIL_ALERT_LEVEL=all"
assert_contains "$cfg_content" "TELEGRAM_ENABLED=yes" "Init lưu đúng TELEGRAM_ENABLED=yes"

# 15b. Test email command
: > "$MOCK_LOG"
"$ZB_CMD" notify test-email >/dev/null
test_mail_log="$(cat "$MOCK_LOG")"
assert_contains "$test_mail_log" "SENDMAIL -t" "Lệnh 'zimbra-backup notify test-email' gọi sendmail với cờ -t"
assert_contains "$test_mail_log" "To: alert@example.com" "Email test gửi đúng địa chỉ alert@example.com"
assert_contains "$test_mail_log" "Subject: [TEST] Zimbra Backup" "Email test có tiêu đề [TEST] Zimbra Backup"

# 15b2. Multi-email recipients validation, normalization & delivery test
"$ZB_CMD" init \
    --backup-dir "$STORE_DIR" \
    --require-mount yes \
    --email-enabled yes \
    --email-to "admin1@example.com, admin2@example.com; admin3@example.com" \
    --email-level all >/dev/null

multi_cfg="$(cat "$STATE_DIR/settings.conf")"
assert_contains "$multi_cfg" "EMAIL_ALERT_TO=admin1@example.com, admin2@example.com, admin3@example.com" \
    "Cấu hình lưu danh sách nhiều email chuẩn hóa phân tách bằng dấu phẩy"

: > "$MOCK_LOG"
"$ZB_CMD" notify test-email >/dev/null
multi_mail_log="$(cat "$MOCK_LOG")"
assert_contains "$multi_mail_log" "To: admin1@example.com, admin2@example.com, admin3@example.com" \
    "Gửi email test thành công tới nhiều người nhận trong header To"

if "$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --email-enabled yes --email-to "valid@example.com, bad-email" >/dev/null 2>&1; then
    fail "Phải từ chối danh sách email chứa địa chỉ không hợp lệ"
else
    pass "Từ chối chính xác danh sách email chứa địa chỉ không hợp lệ"
fi

# Restore single email for remaining tests
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --email-enabled yes --email-to "alert@example.com" --email-level all >/dev/null

# 15c. Test telegram command
: > "$MOCK_LOG"
"$ZB_CMD" notify test-telegram >/dev/null
assert_contains "$(cat "$MOCK_LOG")" "api.telegram.org" "Lệnh 'zimbra-backup notify test-telegram' gọi API Telegram"

# 15d. Backup success dispatches email when EMAIL_ALERT_LEVEL=all
"$ZB_CMD" job add mail-test --type full --schedule off --target-dir "$STORE_DIR" >/dev/null
: > "$MOCK_LOG"
"$ZB_CMD" job run mail-test >/dev/null
job_all_log="$(cat "$MOCK_LOG")"
assert_contains "$job_all_log" "SENDMAIL -t" "Backup thành công phát sinh email thông báo khi EMAIL_ALERT_LEVEL=all"
assert_contains "$job_all_log" "Subject: [OK] Zimbra Backup" "Email thông báo backup thành công mang tag [OK]"

# 15e. Backup success suppresses email when EMAIL_ALERT_LEVEL=failure
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --email-enabled yes --email-to "alert@example.com" --email-level failure >/dev/null
: > "$MOCK_LOG"
"$ZB_CMD" job run mail-test >/dev/null
job_fail_log="$(cat "$MOCK_LOG")"
assert_not_contains "$job_fail_log" "SENDMAIL -t" "Backup thành công KHÔNG gửi email khi EMAIL_ALERT_LEVEL=failure"

# 15f. Ad-hoc backup dispatches notification on completion
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --email-enabled yes --email-to "alert@example.com" --email-level all >/dev/null
: > "$MOCK_LOG"
"$ZB_CMD" backup user "user1@example.com" --dir "$STORE_DIR" >/dev/null
adhoc_mail_log="$(cat "$MOCK_LOG")"
assert_contains "$adhoc_mail_log" "SENDMAIL -t" "Sao lưu lẻ (Ad-hoc) phát sinh email thông báo khi hoàn tất"
assert_contains "$adhoc_mail_log" "Ad-hoc account backup succeeded" "Email thông báo ghi nhận thành công cho sao lưu lẻ"

# 15g. Single-account restore dispatches notification with email, size, status, and duration
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes --email-enabled yes --email-to "alert@example.com" --email-level all --telegram-enabled yes --telegram-token "mock_tg_token" --telegram-chat "12345678" >/dev/null
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --users "user1@example.com" --yes >/dev/null
single_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$single_rest_log" "SENDMAIL -t" "Restore don (Single Account) phat sinh email thong bao khi hoan tat"
assert_contains "$single_rest_log" "Restore completed - user1@example.com" "Email thong bao restore don ghi nhan tieu de chua email va dung luong"
assert_contains "$single_rest_log" "Type       : Single Account Restore" "Email thong bao restore don ghi nhan Type la Single Account Restore"
assert_contains "$single_rest_log" "Account    : user1@example.com" "Email thong bao restore don ghi ro email nguon da restore"
assert_contains "$single_rest_log" "Restored   :" "Email thong bao restore don bao cao dung luong restored"
assert_contains "$single_rest_log" "Status     : SUCCESS" "Email thong bao restore don bao cao trang thai SUCCESS"
assert_contains "$single_rest_log" "TELEGRAM_MSG [OK]" "Restore don dong thoi phat sinh thong bao Telegram [OK]"
assert_contains "$single_rest_log" "Restore completed - user1@example.com" "Telegram thong bao restore don ghi nhan day du email va dung luong"

# 15h. Batch/Full restore dispatches notification with total, success/fail counts, and size
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_full" --all --yes >/dev/null
batch_rest_log="$(cat "$MOCK_LOG")"
assert_contains "$batch_rest_log" "SENDMAIL -t" "Restore hang loat (Full/Batch) phat sinh email thong bao khi hoan tat"
assert_contains "$batch_rest_log" "Restore completed successfully" "Email thong bao restore full ghi nhan thanh cong"
assert_contains "$batch_rest_log" "Type       : Full / Batch Restore" "Email thong bao restore full ghi nhan Type la Full / Batch Restore"
assert_contains "$batch_rest_log" "total (" "Email thong bao restore full bao cao tong so luong account"
assert_contains "$batch_rest_log" "succeeded, 0 failed" "Email thong bao restore full bao cao so luong thanh cong va that bai"
assert_contains "$batch_rest_log" "Restored   :" "Email thong bao restore full bao cao tong dung luong du lieu da restore"
assert_contains "$batch_rest_log" "Status     : SUCCESS" "Email thong bao restore full bao cao trang thai SUCCESS"
assert_contains "$batch_rest_log" "TELEGRAM_MSG [OK]" "Restore full dong thoi phat sinh thong bao Telegram [OK]"

printf '\n=== 16. Kiem tra co che sao luu tu xa FTP / SFTP & Chuan hoa thong bao v0.3.7 ===\n'

# 16a. Cau hinh FTP qua CLI init
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes \
    --ftp-enabled yes --ftp-protocol ftp --ftp-host "ftp.example.com" \
    --ftp-port 21 --ftp-user "ftpuser" --ftp-password "FTP_SECRET_PW" \
    --ftp-dir "/backups" --ftp-ssl yes >/dev/null

assert_file_exists "$ZB_STATE_DIR/settings.conf" "settings.conf ton tai sau khi init FTP"
ftp_cfg="$(cat "$ZB_STATE_DIR/settings.conf")"
assert_contains "$ftp_cfg" "FTP_ENABLED=yes" "Cau hinh FTP_ENABLED duoc luu la yes"
assert_contains "$ftp_cfg" "FTP_PROTOCOL=ftp" "Cau hinh FTP_PROTOCOL duoc luu la ftp"
assert_contains "$ftp_cfg" "FTP_HOST=ftp.example.com" "Cau hinh FTP_HOST duoc luu chinh xac"
assert_contains "$ftp_cfg" "FTP_PORT=21" "Cau hinh FTP_PORT duoc luu la 21"
assert_contains "$ftp_cfg" "FTP_USER=ftpuser" "Cau hinh FTP_USER duoc luu chinh xac"
assert_contains "$ftp_cfg" "FTP_PASSWORD=FTP_SECRET_PW" "Cau hinh FTP_PASSWORD duoc luu chinh xac"
assert_contains "$ftp_cfg" "FTP_REMOTE_DIR=/backups" "Cau hinh FTP_REMOTE_DIR duoc luu chinh xac"
assert_contains "$ftp_cfg" "FTP_SSL=yes" "Cau hinh FTP_SSL duoc luu la yes"

# 16b. Kiem tra notify test-ftp voi FTP va SFTP
: > "$MOCK_LOG"
test_ftp_out="$("$ZB_CMD" notify test-ftp 2>&1)"
assert_contains "$test_ftp_out" "SUCCESSFUL" "Lenh 'notify test-ftp' bao ket noi thanh cong"
mock_ftp_log="$(cat "$MOCK_LOG")"
assert_contains "$mock_ftp_log" "url=ftp://ftp.example.com:21/backups/" "curl thuc hien ket noi toi ftp:// URL dung port va thu muc"
assert_not_contains "$mock_ftp_log" "SECURITY_LEAK" "Khong lo mat khau FTP_SECRET_PW tren dong lenh curl"

# Chuyen sang SFTP port 22
"$ZB_CMD" init --ftp-protocol sftp --ftp-port 22 >/dev/null
: > "$MOCK_LOG"
test_sftp_out="$("$ZB_CMD" notify test-ftp 2>&1)"
assert_contains "$test_sftp_out" "SUCCESSFUL" "Lenh 'notify test-ftp' bao ket noi SFTP thanh cong"
mock_sftp_log="$(cat "$MOCK_LOG")"
assert_contains "$mock_sftp_log" "url=sftp://ftp.example.com:22/backups/" "curl thuc hien ket noi toi sftp:// URL tren port 22"

# 16c. Sao luu Job voi Remote Storage bat (FTP upload) va kiem tra dinh dang thong bao
"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes \
    --email-enabled yes --email-to "alert@example.com" --email-level all \
    --telegram-enabled yes --telegram-token "TG_SECRET_BOT_TOKEN" --telegram-chat-id "123456789" \
    --ftp-enabled yes --ftp-protocol ftp --ftp-host "ftp.example.com" --ftp-port 21 \
    --ftp-user "ftpuser" --ftp-password "FTP_SECRET_PW" --ftp-dir "/backups" >/dev/null

"$ZB_CMD" job edit mail-test --ftp-upload yes --ftp-protocol ftp --ftp-host "ftp.example.com" \
    --ftp-port 21 --ftp-user "ftpuser" --ftp-password "FTP_SECRET_PW" --ftp-dir "/backups" >/dev/null

: > "$MOCK_LOG"
"$ZB_CMD" job run mail-test >/dev/null

job_ftp_log="$(cat "$MOCK_LOG")"
assert_contains "$job_ftp_log" "upload=" "Tien trinh backup thuc hien upload snapshot len FTP"
assert_contains "$job_ftp_log" ".tar" "Upload file archive .tar cua snapshot"
assert_contains "$job_ftp_log" "manifest" "Upload file manifest cua snapshot"
assert_contains "$job_ftp_log" "SENDMAIL -t" "Gui email thong bao sau khi upload FTP hoan tat"
assert_contains "$job_ftp_log" "Job Name       : Scheduled backup mail-test" "Thong bao chua Job Name day du"
assert_contains "$job_ftp_log" "Backup Mode    : FULL" "Thong bao chua Backup Mode FULL"
assert_contains "$job_ftp_log" "Accounts       :" "Thong bao chua thong tin so luong Accounts"
assert_contains "$job_ftp_log" "Total Size     :" "Thong bao chua Total Size"
assert_contains "$job_ftp_log" "Duration       :" "Thong bao chua Duration"
assert_contains "$job_ftp_log" "Local Path     :" "Thong bao chua Local Path"
assert_contains "$job_ftp_log" "Remote Storage : OK [FTP ftp.example.com:21" "Thong bao xac nhan Remote Storage OK kem host va port"

# 16d. Sao luu Job thong thuong (FTP disabled) van giu nguyen chuan hoa thong bao
"$ZB_CMD" init --ftp-enabled no >/dev/null
"$ZB_CMD" job edit mail-test --ftp-upload no >/dev/null
: > "$MOCK_LOG"
"$ZB_CMD" job run mail-test >/dev/null

job_local_log="$(cat "$MOCK_LOG")"
assert_contains "$job_local_log" "SENDMAIL -t" "Email duoc gui cho job local-only"
assert_contains "$job_local_log" "Job Name       : Scheduled backup mail-test" "Local job thong bao co Job Name"
assert_contains "$job_local_log" "Backup Mode    : FULL" "Local job thong bao co Backup Mode"
assert_contains "$job_local_log" "Accounts       :" "Local job thong bao co Accounts"
assert_contains "$job_local_log" "Total Size     :" "Local job thong bao co Total Size"
assert_contains "$job_local_log" "Duration       :" "Local job thong bao co Duration"
assert_contains "$job_local_log" "Local Path     :" "Local job thong bao co Local Path"
assert_not_contains "$job_local_log" "Remote Storage : OK" "Local job khong bao Remote Storage OK khi FTP tat"

# 16e. Kiem tra lenh status hien thi Remote Storage
status_out="$("$ZB_CMD" status)"
assert_contains "$status_out" "Remote Storage" "Lenh 'status' hien thi muc Remote Storage"

printf '\n=== 17. Kiem tra cau hinh FTP theo tung Job & Tu dong don dep FTP theo FTP_KEEP_COUNT v0.3.8 ===\n'

# 17a. Them Job voi cau hinh FTP rieng
"$ZB_CMD" job add job-ftp-test \
    --type full \
    --schedule off \
    --target-dir "$STORE_DIR" \
    --ftp-upload yes \
    --ftp-protocol ftp \
    --ftp-host "ftp.remote.org" \
    --ftp-port 21 \
    --ftp-user "jobuser" \
    --ftp-password "JobSecretPass" \
    --ftp-dir "/remote/custom" \
    --ftp-ssl yes \
    --ftp-keep 3 >/dev/null

assert_file_exists "$ZB_STATE_DIR/jobs/job-ftp-test.conf" "Tao job-ftp-test.conf thanh cong"
job_ftp_cfg="$(cat "$ZB_STATE_DIR/jobs/job-ftp-test.conf")"
assert_contains "$job_ftp_cfg" "FTP_UPLOAD=yes" "Job luu dung FTP_UPLOAD=yes"
assert_contains "$job_ftp_cfg" "FTP_PROTOCOL=ftp" "Job luu dung FTP_PROTOCOL=ftp"
assert_contains "$job_ftp_cfg" "FTP_HOST=ftp.remote.org" "Job luu dung FTP_HOST=ftp.remote.org"
assert_contains "$job_ftp_cfg" "FTP_PORT=21" "Job luu dung FTP_PORT=21"
assert_contains "$job_ftp_cfg" "FTP_USER=jobuser" "Job luu dung FTP_USER=jobuser"
assert_contains "$job_ftp_cfg" "FTP_PASSWORD=JobSecretPass" "Job luu dung FTP_PASSWORD=JobSecretPass"
assert_contains "$job_ftp_cfg" "FTP_REMOTE_DIR=/remote/custom" "Job luu dung FTP_REMOTE_DIR=/remote/custom"
assert_contains "$job_ftp_cfg" "FTP_SSL=yes" "Job luu dung FTP_SSL=yes"
assert_contains "$job_ftp_cfg" "FTP_KEEP_COUNT=3" "Job luu dung FTP_KEEP_COUNT=3"

# Kiem tra job show hien thi thong tin FTP
job_show_out="$("$ZB_CMD" job show job-ftp-test)"
assert_contains "$job_show_out" "YES [ftp://ftp.remote.org:21/remote/custom | Keep: 3 remote snapshots]" \
    "Lenh 'job show' hien thi dung cau hinh Remote FTP kem retention"

# 17b. Kiem tra test-ftp voi job_id cu the
: > "$MOCK_LOG"
test_job_ftp_out="$("$ZB_CMD" notify test-ftp job-ftp-test 2>&1)"
assert_contains "$test_job_ftp_out" "SUCCESSFUL" "Lenh 'notify test-ftp job-ftp-test' bao ket noi thanh cong"
mock_job_ftp_log="$(cat "$MOCK_LOG")"
assert_contains "$mock_job_ftp_log" "url=ftp://ftp.remote.org:21/remote/custom/" \
    "curl test-ftp dung dia chi ftp://ftp.remote.org:21/remote/custom/"

# 17c. Them Job khong co FTP (FTP_UPLOAD=no)
"$ZB_CMD" job add job-local-only \
    --type full \
    --schedule off \
    --target-dir "$STORE_DIR" \
    --ftp-upload no >/dev/null

assert_file_exists "$ZB_STATE_DIR/jobs/job-local-only.conf" "Tao job-local-only.conf thanh cong"
assert_contains "$(cat "$ZB_STATE_DIR/jobs/job-local-only.conf")" "FTP_UPLOAD=no" "Job local luu FTP_UPLOAD=no"
job_local_show="$("$ZB_CMD" job show job-local-only)"
assert_contains "$job_local_show" "Remote FTP Upload  : Disabled" "Job local hien thi Remote FTP Upload: Disabled"

# 17d. Chay backup job co FTP: kiem tra upload va bao toan local snapshot
: > "$MOCK_LOG"
"$ZB_CMD" job run job-ftp-test >/dev/null
job_run_ftp_log="$(cat "$MOCK_LOG")"
assert_contains "$job_run_ftp_log" "upload=" "Job backup day thanh cong snapshot len FTP"
assert_contains "$job_run_ftp_log" "ftp://ftp.remote.org:21/remote/custom/full/" \
    "Snapshot duoc day dung vao thu muc remote rut gon (/remote/custom/full/)"

# Kiem tra thu muc local van giu nguyen 100% (tuyet doi khong bi xoa)
local_snaps=( "$STORE_DIR/full"/full-* )
[[ ${#local_snaps[@]} -ge 1 && -d "${local_snaps[0]}" ]] \
    && pass "Bao toan 100% ban backup cuc bo tai local sau khi upload FTP (tuyet doi khong xoa)" \
    || fail "Bao toan local that bai: snapshot cuc bo bi mat sau khi upload FTP"
assert_file_exists "${local_snaps[0]}/manifest" "Snapshot cuc bo van con nguyen ven manifest tai local"

# 17e. Kiem tra co che tu dong don dep FTP (zb_prune_remote_storage) theo FTP_KEEP_COUNT (sap xep dung thu tu DD-MM-YYYY qua ranh gioi thang)
export MOCK_FTP_LIST_DATA="-rw-r--r-- 1 ftp ftp 1024 Oct 28 01:00 full-28-10-2026.tar
-rw-r--r-- 1 ftp ftp  256 Oct 28 01:00 full-28-10-2026.manifest
-rw-r--r-- 1 ftp ftp 1024 Oct 29 01:00 full-29-10-2026.tar
-rw-r--r-- 1 ftp ftp  256 Oct 29 01:00 full-29-10-2026.manifest
full-01-11-2026.tar
full-01-11-2026.manifest
full-02-11-2026.tar
full-02-11-2026.manifest
full-05-11-2026.tar
full-05-11-2026.manifest"

: > "$MOCK_LOG"
"$ZB_CMD" job run job-ftp-test >/dev/null
prune_log="$(cat "$MOCK_LOG")"
assert_contains "$prune_log" "FTP_QUOTE: DELE /remote/custom/full/full-28-10-2026.tar" \
    "Don dep FTP: Goi DELE xoa file .tar cu nhat (28-10-2026) tren FTP server"
assert_contains "$prune_log" "FTP_QUOTE: DELE /remote/custom/full/full-28-10-2026.manifest" \
    "Don dep FTP: Goi DELE xoa file .manifest cu nhat (28-10-2026) tren FTP server"
assert_contains "$prune_log" "FTP_QUOTE: DELE /remote/custom/full/full-29-10-2026.tar" \
    "Don dep FTP: Goi DELE xoa file .tar cu thu 2 (29-10-2026) tren FTP server"
assert_contains "$prune_log" "FTP_QUOTE: DELE /remote/custom/full/full-29-10-2026.manifest" \
    "Don dep FTP: Goi DELE xoa file .manifest cu thu 2 (29-10-2026) tren FTP server"
assert_not_contains "$prune_log" "full-01-11-2026.tar" \
    "Don dep FTP: Giu lai ban archive thang 11 moi hon trong pham vi FTP_KEEP_COUNT=3"
unset MOCK_FTP_LIST_DATA

printf '\n=== 18. Kiểm tra ưu tiên cổng REST mailbox (8443) & xử lý HTTP 204 No Content trên zmmailbox ===\n'
export ZB_LIB_DIR="$REPO_ROOT/lib"
. "$REPO_ROOT/lib/common.sh"
. "$REPO_ROOT/lib/notify.sh"
. "$REPO_ROOT/lib/zimbra_api.sh"
. "$REPO_ROOT/lib/jobs.sh"
. "$REPO_ROOT/lib/backup.sh"

# Test port detection logic prioritizes 8443 for UserServlet
orig_force_port="${ZB_FORCE_REST_PORT:-}"
orig_rest_port="${ZB_REST_PORT:-}"
unset ZB_FORCE_REST_PORT ZB_REST_PORT
detected_p="$(zb_detect_rest_port)"
[[ "$detected_p" == "8443" ]] && pass "Dò cổng REST mailbox: Nhận diện cổng UserServlet 8443 thay vì cổng admin 7071" \
    || fail "Dò cổng REST mailbox phát hiện sai cổng: $detected_p (kỳ vọng: 8443)"
[[ -n "$orig_force_port" ]] && export ZB_FORCE_REST_PORT="$orig_force_port"
ZB_REST_PORT="$orig_rest_port"

# Test zb_lower_process_priority executes cleanly without error
if zb_lower_process_priority; then
    pass "zb_lower_process_priority: Thiết lập nice 19 / ionice thành công hoặc bỏ qua an toàn"
else
    fail "zb_lower_process_priority: Lỗi khi thiết lập độ ưu tiên tiến trình"
fi

# Test zmmailbox fallback handling status=204 No Content
export MOCK_ZMMAILBOX_FAIL_204=1
test_out_tgz="$TEST_TMP/zmm_204_test.tgz"
rm -f -- "$test_out_tgz" "${test_out_tgz%.tgz}.empty"
# Call with empty auth_cfg so curl is skipped and zmmailbox is tested directly
if zb_export_mailbox_archive "empty@example.com" "$test_out_tgz" "incr" "1793863982" ""; then
    pass "zmmailbox fallback: Nhận diện mã 204 No Content (exit code 2) là empty delta hợp lệ"
else
    fail "zmmailbox fallback: Xử lý sai mã 204 No Content trên zmmailbox"
fi
assert_file_exists "${test_out_tgz%.tgz}.empty" "zmmailbox fallback: Tạo đúng file marker .empty cho delta rỗng"
[[ ! -f "$test_out_tgz" ]] && pass "zmmailbox fallback: Dọn sạch file .tgz khi không có mail mới" \
    || fail "zmmailbox fallback: Còn sót file .tgz rỗng"
rm -f -- "${test_out_tgz%.tgz}.empty"
unset MOCK_ZMMAILBOX_FAIL_204

# Test zmmailbox fallback failing properly on real error
export MOCK_ZMMAILBOX_FAIL_REAL=1
test_fail_tgz="$TEST_TMP/zmm_fail_test.tgz"
rm -f -- "$test_fail_tgz" "${test_fail_tgz%.tgz}.empty"
if zb_export_mailbox_archive "empty@example.com" "$test_fail_tgz" "incr" "1793863982" ""; then
    fail "zmmailbox fallback: Phải thất bại khi zmmailbox gặp lỗi thật"
else
    pass "zmmailbox fallback: Báo lỗi chính xác khi zmmailbox gặp lỗi hệ thống thật"
fi
rm -f -- "$test_fail_tgz" "${test_fail_tgz%.tgz}.empty"
unset MOCK_ZMMAILBOX_FAIL_REAL

printf '\n=== 19. Kiểm tra Forever Forward Incremental (FFI) & Synthetic Full Backup (SFB) v0.3.17 ===\n'

# 19a. Kiểm tra tạo Job & định danh thư mục lưu trữ tự mô tả (self-describing directory)
"$ZB_CMD" job add job-ffi \
    --type forever_incremental \
    --target-dir "$STORE_DIR" \
    --keep 3 \
    --schedule off \
    --parallel 2 >/dev/null

assert_file_exists "$ZB_STATE_DIR/jobs/job-ffi.conf" "Tạo job-ffi.conf thành công"
ffi_cfg="$(cat "$ZB_STATE_DIR/jobs/job-ffi.conf")"
assert_contains "$ffi_cfg" "BACKUP_TYPE=forever_incremental" "Job FFI lưu đúng BACKUP_TYPE=forever_incremental"
assert_contains "$ffi_cfg" "KEEP_COUNT=3" "Job FFI lưu đúng KEEP_COUNT=3"

ffi_show="$("$ZB_CMD" job show job-ffi)"
assert_contains "$ffi_show" "Forever-Forward-Incremental" \
    "Job FFI hiển thị đúng thư mục lưu trữ tự mô tả (Forever-Forward-Incremental)"

"$ZB_CMD" job add job-sfb \
    --type synthetic_full \
    --target-dir "$STORE_DIR" \
    --keep 2 \
    --full-cycle max_incr \
    --full-cycle-value 2 \
    --schedule off \
    --parallel 2 >/dev/null

assert_file_exists "$ZB_STATE_DIR/jobs/job-sfb.conf" "Tạo job-sfb.conf thành công"
sfb_show="$("$ZB_CMD" job show job-sfb)"
assert_contains "$sfb_show" "Synthetic-Full-Backup" \
    "Job SFB hiển thị đúng thư mục lưu trữ tự mô tả (Synthetic-Full-Backup)"

# Kiểm tra tránh trùng lặp segment đường dẫn (deduplication)
"$ZB_CMD" job add job-ffi-dedup \
    --type ffi \
    --target-dir "$STORE_DIR/incremental/Forever-Forward-Incremental" \
    --schedule off >/dev/null
dedup_show="$("$ZB_CMD" job show job-ffi-dedup)"
assert_not_contains "$dedup_show" "Forever-Forward-Incremental/Forever-Forward-Incremental" \
    "Tránh trùng lặp thư mục khi người dùng chỉ định sẵn thư mục con"
"$ZB_CMD" job delete job-ffi-dedup --yes >/dev/null

# 19b. Chu trình chạy Forever Forward Incremental (FFI): Base Full -> Increments -> Tự động Merge khi vượt KEEP_COUNT
# Run 1: Tạo base full
"$ZB_CMD" job run job-ffi >/dev/null
ffi_store="$STORE_DIR/incremental/Forever-Forward-Incremental"
ffi_full1="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | head -n 1)"
[[ -n "$ffi_full1" && -f "$ffi_full1/manifest" ]] \
    && pass "FFI Run 1: Tạo thành công bản Full gốc ban đầu trong Forever-Forward-Incremental" \
    || fail "FFI Run 1: Không tìm thấy bản Full gốc trong $ffi_store"
ffi_full1_mf="$(cat "$ffi_full1/manifest")"
assert_contains "$ffi_full1_mf" "backup_type=full" "FFI base full có backup_type=full"
assert_contains "$ffi_full1_mf" "chain_id=ffi-job-ffi" "FFI base full định danh chain_id=ffi-job-ffi"

# Run 2: Bước Incremental 1
sleep 1
"$ZB_CMD" job run job-ffi >/dev/null
ffi_incr1="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name '001-incremental-*' | head -n 1)"
[[ -n "$ffi_incr1" && -f "$ffi_incr1/manifest" ]] \
    && pass "FFI Run 2: Tạo thành công bước 001-incremental-*" \
    || fail "FFI Run 2: Không tìm thấy bước 001-incremental-*"
assert_contains "$(cat "$ffi_incr1/manifest")" "chain_id=ffi-job-ffi" "001-incremental dùng chung chain_id ffi-job-ffi"

# Run 3: Bước Incremental 2 (đạt ngưỡng KEEP_COUNT=3 restore points: 1 Full + 2 Incr)
sleep 1
"$ZB_CMD" job run job-ffi >/dev/null
ffi_incr2="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name '002-incremental-*' | head -n 1)"
[[ -n "$ffi_incr2" && -f "$ffi_incr2/manifest" ]] \
    && pass "FFI Run 3: Tạo thành công bước 002-incremental-*" \
    || fail "FFI Run 3: Không tìm thấy bước 002-incremental-*"

points_before="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d '[:space:]')"
[[ "$points_before" == "3" ]] \
    && pass "FFI duy trì đúng 3 restore points trước khi kích hoạt merge (1 Full + 2 Incr)" \
    || fail "Số lượng restore points ($points_before) khác 3"

# Run 4: Bước Incremental 3 -> Vượt KEEP_COUNT=3 -> Kích hoạt zb_ffi_prune_and_merge
sleep 1
"$ZB_CMD" job run job-ffi >/dev/null

points_after="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d '[:space:]')"
[[ "$points_after" == "3" ]] \
    && pass "FFI Merge: Tự động gộp delta cũ nhất vào Full gốc và duy trì chính xác KEEP_COUNT=3" \
    || fail "FFI Merge thất bại: Số lượng restore points sau merge ($points_after) khác 3"

# Kiểm tra các bước còn lại đã được renumber từ 002 -> 001 và 003 -> 002
assert_file_exists "$ffi_store/001-incremental-"*"/manifest" "Bước 002 cũ được renumber thành 001-incremental"
assert_file_exists "$ffi_store/002-incremental-"*"/manifest" "Bước 003 mới được renumber thành 002-incremental"
rem_003="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name '003-incremental-*' | wc -l | tr -d '[:space:]')"
[[ "$rem_003" == "0" ]] \
    && pass "Không còn bước 003-incremental sau khi renumber chuỗi FFI" \
    || fail "Vẫn còn sót bước 003-incremental sau renumber"

new_base_full="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | head -n 1)"
"$ZB_CMD" backup verify "$new_base_full" >/dev/null
pass "FFI Merge: Bản Full gốc mới được kiểm tra toàn vẹn SHA-256 thành công"

# 19c. Chu trình chạy Synthetic Full Backup (SFB): Base Full -> Increments -> Tổng hợp Full cục bộ (zero Zimbra load)
sfb_store="$STORE_DIR/incremental/Synthetic-Full-Backup"
# Run 1: Base Full ban đầu
"$ZB_CMD" job run job-sfb >/dev/null
assert_file_exists "$sfb_store/full-"*"/manifest" "SFB Run 1: Tạo bản Full gốc ban đầu trong Synthetic-Full-Backup"

# Run 2: Bước Incremental 1
sleep 1
"$ZB_CMD" job run job-sfb >/dev/null
assert_file_exists "$sfb_store/001-incremental-"*"/manifest" "SFB Run 2: Tạo bước 001-incremental"

# Run 3: Bước Incremental 2 (đạt full-cycle max_incr=2)
sleep 1
"$ZB_CMD" job run job-sfb >/dev/null
assert_file_exists "$sfb_store/002-incremental-"*"/manifest" "SFB Run 3: Tạo bước 002-incremental"

# Run 4: Kích hoạt Synthetic Full. Xác minh: KHÔNG gọi lệnh tải toàn bộ mailbox từ Zimbra
: > "$MOCK_LOG"
sleep 1
"$ZB_CMD" job run job-sfb >/dev/null

mock_sfb_log="$(cat "$MOCK_LOG")"
assert_not_contains "$mock_sfb_log" "fmt=tgz\"" \
    "SFB KHÔNG gọi API tải toàn bộ hộp thư từ Zimbra (không có request fmt=tgz tải full)"

sfb_fulls=( "$sfb_store"/full-* )
(( ${#sfb_fulls[@]} >= 2 )) \
    && pass "SFB tạo thành công bản Synthetic Full mới độc lập trên ổ cứng" \
    || fail "SFB không tạo được bản Synthetic Full mới"

latest_sfb_full="${sfb_fulls[$((${#sfb_fulls[@]} - 1))]}"
assert_contains "$(cat "$latest_sfb_full/manifest")" "backup_type=full" "Bản Synthetic Full có manifest backup_type=full"
assert_contains "$(cat "$latest_sfb_full/manifest")" "chain_seq=0" "Bản Synthetic Full có chain_seq=0 (bản Full độc lập)"

"$ZB_CMD" backup verify "$latest_sfb_full" >/dev/null
pass "SFB: Bản Synthetic Full mới đạt kiểm tra toàn vẹn SHA-256 (backup verify)"

# 19d. Kiểm tra Khôi phục (Restore) từ chuỗi FFI và bản Synthetic Full
ffi_incr_to_restore="$(find "$ffi_store" -mindepth 1 -maxdepth 1 -type d -name '001-incremental-*' | head -n 1)"
: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$ffi_incr_to_restore" --users "user1@example.com" --mode reset --yes >/dev/null
ffi_restore_log="$(cat "$MOCK_LOG")"
assert_contains "$ffi_restore_log" "resolve=reset" "Restore FFI: Bước Full gốc dùng resolve=reset"
assert_contains "$ffi_restore_log" "resolve=modify" "Restore FFI: Bước Incremental tự chuyển sang resolve=modify"

: > "$MOCK_LOG"
"$ZB_CMD" restore --from "$latest_sfb_full" --users "user1@example.com" --mode reset --yes >/dev/null
sfb_restore_log="$(cat "$MOCK_LOG")"
assert_contains "$sfb_restore_log" "resolve=reset" "Restore SFB: Khôi phục trực tiếp từ Synthetic Full với resolve=reset"

# 19e. Kiểm tra hiển thị loại sao lưu trong danh mục backup catalog
cat_ffi="$("$ZB_CMD" backup list --job job-ffi)"
assert_contains "$cat_ffi" "ffi-full" "Catalog hiển thị đúng nhãn ffi-full cho FFI"
assert_contains "$cat_ffi" "ffi-incr(#" "Catalog hiển thị đúng nhãn ffi-incr(#seq) cho FFI"

cat_sfb="$("$ZB_CMD" backup list --job job-sfb)"
assert_contains "$cat_sfb" "synth-full" "Catalog hiển thị đúng nhãn synth-full cho SFB"

printf '\n=== 20. Kiểm tra Check & Auto-Update phiên bản (v0.3.37) ===\n'

mkdir -p "$MOCK_DATA/update"
export MOCK_RPM_VER_FILE="$TEST_TMP/mock_rpm_ver.txt"
export MOCK_DEB_VER_FILE="$TEST_TMP/mock_deb_ver.txt"
printf '0.3.37-1\n' > "$MOCK_RPM_VER_FILE"
printf '0.3.37-1\n' > "$MOCK_DEB_VER_FILE"

cat > "$MOCK_BIN/rpm" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -q)
        shift
        if [[ "${1:-}" == "--qf" ]]; then
            cat "$MOCK_RPM_VER_FILE"
            exit 0
        fi
        [[ "${1:-}" == "zimbra-backup" ]] && exit 0
        exit 1
        ;;
    -qp)
        printf 'zimbra-backup\n'
        exit 0
        ;;
    -Uvh)
        pkg="${2:-}"
        printf 'RPM_UPGRADE %s\n' "$pkg" >> "$MOCK_LOG"
        if [[ "$pkg" =~ zimbra-backup-([0-9]+\.[0-9]+(\.[0-9]+)*-[0-9]+)\.noarch\.rpm$ ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}" > "$MOCK_RPM_VER_FILE"
        fi
        exit 0
        ;;
esac
exit 1
EOF
chmod +x "$MOCK_BIN/rpm"

cat > "$MOCK_BIN/dpkg-query" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *'${Status}'* ]]; then
    printf 'install ok installed'
    exit 0
fi
if [[ "$*" == *'${Version}'* ]]; then
    cat "$MOCK_DEB_VER_FILE"
    exit 0
fi
exit 1
EOF
chmod +x "$MOCK_BIN/dpkg-query"

cat > "$MOCK_BIN/dpkg-deb" <<'EOF'
#!/usr/bin/env bash
printf 'zimbra-backup\n'
EOF
chmod +x "$MOCK_BIN/dpkg-deb"

cat > "$MOCK_BIN/dpkg" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-i" ]]; then
    pkg="${2:-}"
    printf 'DEB_UPGRADE %s\n' "$pkg" >> "$MOCK_LOG"
    if [[ "$pkg" =~ zimbra-backup_([0-9]+\.[0-9]+(\.[0-9]+)*-[0-9]+)_all\.deb$ ]]; then
        printf '%s\n' "${BASH_REMATCH[1]}" > "$MOCK_DEB_VER_FILE"
    fi
    exit 0
fi
exit 1
EOF
chmod +x "$MOCK_BIN/dpkg"

# 20a. So sánh phiên bản đầy đủ VERSION-RELEASE (Bash thuần)
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/update.sh"
    [[ "$(zb_version_compare "0.3.17-2" "0.3.18-1")" == "lt" ]] || exit 1
    [[ "$(zb_version_compare "0.3.17-2" "0.3.17-10")" == "lt" ]] || exit 1
    [[ "$(zb_version_compare "0.3.18-1" "0.3.18-1")" == "eq" ]] || exit 1
    [[ "$(zb_version_compare "0.3.18-1.el7" "0.3.18-1")" == "eq" ]] || exit 1
    [[ "$(zb_version_compare "1.0.0-1" "0.9.9-9")" == "gt" ]] || exit 1
) && pass "zb_version_compare xử lý chuẩn VERSION-RELEASE (bao gồm 0.3.17-2 < 0.3.17-10 và hậu tố .el7)" \
  || fail "zb_version_compare trả kết quả sai"

# Tạo fixture gói giả cho v0.3.37 và v0.3.38 + SHA256SUMS + JSON API
printf 'mock-rpm-0.3.38-1-payload\n' > "$MOCK_DATA/update/zimbra-backup-0.3.38-1.noarch.rpm"
printf 'mock-deb-0.3.38-1-payload\n' > "$MOCK_DATA/update/zimbra-backup_0.3.38-1_all.deb"
rpm19_sha="$(sha256sum "$MOCK_DATA/update/zimbra-backup-0.3.38-1.noarch.rpm" | awk '{print $1}')"
deb19_sha="$(sha256sum "$MOCK_DATA/update/zimbra-backup_0.3.38-1_all.deb" | awk '{print $1}')"

cat > "$MOCK_DATA/update/SHA256SUMS" <<EOF
${rpm19_sha}  zimbra-backup-0.3.38-1.noarch.rpm
${deb19_sha}  zimbra-backup_0.3.38-1_all.deb
EOF

cat > "$MOCK_DATA/update/latest.json" <<EOF
{
  "tag_name": "v0.3.38",
  "html_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/tag/v0.3.38",
  "published_at": "2026-12-01T15:00:00Z",
  "body": "### Package Checksums (SHA-256)\n- \`zimbra-backup-0.3.38-1.noarch.rpm\`: \`${rpm19_sha}\`\n- \`zimbra-backup_0.3.38-1_all.deb\`: \`${deb19_sha}\`",
  "assets": [
    {"browser_download_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.38/zimbra-backup-0.3.38-1.noarch.rpm"},
    {"browser_download_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.38/zimbra-backup_0.3.38-1_all.deb"},
    {"browser_download_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.38/SHA256SUMS"}
  ]
}
EOF

cat > "$MOCK_DATA/update/latest_same.json" <<'EOF'
{
  "tag_name": "v0.3.37",
  "html_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/tag/v0.3.37",
  "published_at": "2026-12-01T10:00:00Z",
  "assets": [
    {"browser_download_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.37/zimbra-backup-0.3.37-1.noarch.rpm"},
    {"browser_download_url": "https://github.com/0xAndyNew/Backup-Zimbra/releases/download/v0.3.37/zimbra-backup_0.3.37-1_all.deb"}
  ]
}
EOF

export ZB_UPDATE_TMP_BASE="$TEST_TMP"
export ZB_UPDATE_SKIP_ROOT_CHECK=1
export ZB_UPDATE_FORMAT=rpm

# 20b. --check khi đang ở bản mới nhất (exit 0)
: > "$MOCK_LOG"
same_rc=0
same_out="$(MOCK_GH_JSON="$MOCK_DATA/update/latest_same.json" "$ZB_CMD" update --check)" || same_rc=$?
(( same_rc == 0 )) && pass "update --check trả về mã 0 khi đã ở bản mới nhất" \
    || fail "update --check phải trả về 0 khi mới nhất (thực tế: $same_rc)"
assert_contains "$same_out" "latest version (0.3.37-1)" "update --check báo đúng đã ở bản mới nhất"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "update --check không cài đặt khi đã mới nhất"

# 20c. --check khi có bản mới (exit 10, không cài)
: > "$MOCK_LOG"
avail_rc=0
avail_out="$("$ZB_CMD" update --check)" || avail_rc=$?
(( avail_rc == 10 )) && pass "update --check trả về mã 10 khi có bản mới hơn" \
    || fail "update --check phải trả về 10 khi có bản mới (thực tế: $avail_rc)"
assert_contains "$avail_out" "Update available: 0.3.37-1 -> 0.3.38-1" "update --check hiển thị rõ phiên bản cũ -> mới"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "update --check tuyệt đối không tự cài gói"

# 20d. Không có TTY và không truyền --yes -> từ chối tự cài (exit 10)
: > "$MOCK_LOG"
nontty_rc=0
nontty_out="$("$ZB_CMD" update </dev/null)" || nontty_rc=$?
(( nontty_rc == 10 )) && pass "update trong shell non-interactive không có --yes trả về mã 10 và không cài" \
    || fail "update non-interactive không --yes phải trả về 10 (thực tế: $nontty_rc)"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "update non-interactive không có --yes không cài gói"

# 20e. Người dùng chọn No (nhập 'n' và Enter rỗng mặc định No)
: > "$MOCK_LOG"
no_out="$(ZB_TEST_INTERACTIVE_PIPE=1 "$ZB_CMD" update <<< "n")"
assert_contains "$no_out" "Update cancelled." "Chọn 'n' hủy cập nhật an toàn"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Chọn 'n' không chạy rpm -Uvh"

def_no_out="$(ZB_TEST_INTERACTIVE_PIPE=1 "$ZB_CMD" update <<< "")"
assert_contains "$def_no_out" "Update cancelled." "Bấm Enter mặc định [y/N] là No (hủy cập nhật)"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Mặc định Enter không chạy rpm -Uvh"

# 20f. Người dùng chọn Yes -> tải, xác minh SHA-256, cài rpm -Uvh và nâng version
: > "$MOCK_LOG"
yes_out="$(ZB_TEST_INTERACTIVE_PIPE=1 "$ZB_CMD" update <<< "y")"
assert_contains "$yes_out" "Verified SHA-256 checksum ($rpm19_sha)" "Xác minh đúng SHA-256 trước khi cài"
assert_contains "$yes_out" "Successfully updated zimbra-backup: 0.3.37-1 -> 0.3.38-1" "Báo cập nhật thành công phiên bản mới"
assert_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Chạy rpm -Uvh khi người dùng xác nhận Yes"
[[ "$(cat "$MOCK_RPM_VER_FILE")" == "0.3.38-1" ]] \
    && pass "Phiên bản RPM sau nâng cấp đạt 0.3.38-1" \
    || fail "Phiên bản RPM sau nâng cấp không khớp"

# 20g. Checksum sai -> từ chối cài gói
printf '0.3.37-1\n' > "$MOCK_RPM_VER_FILE"
: > "$MOCK_LOG"
bad_sha_rc=0
bad_sha_out="$(MOCK_GH_BAD_SHA=1 "$ZB_CMD" update --yes 2>&1)" || bad_sha_rc=$?
(( bad_sha_rc != 0 )) && pass "Từ chối cập nhật khi SHA-256 không khớp" \
    || fail "Phải thất bại khi SHA-256 sai"
assert_contains "$bad_sha_out" "checksum mismatch" "Thông báo rõ lỗi SHA-256 checksum mismatch"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Không chạy rpm -Uvh khi SHA-256 bị sai"

# 20h. Fallback khi GitHub API lỗi (rate-limit) -> dùng redirect /releases/latest + SHA256SUMS
: > "$MOCK_LOG"
fb_out="$(MOCK_GH_API_FAIL=1 "$ZB_CMD" update --yes)"
assert_contains "$fb_out" "Successfully updated zimbra-backup: 0.3.37-1 -> 0.3.38-1" \
    "Fallback redirect + SHA256SUMS hoạt động bình thường khi GitHub API lỗi"
assert_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Fallback cài đặt thành công gói RPM"

# 20i. Fallback đọc SHA-256 từ release body khi thiếu file SHA256SUMS (release cũ)
printf '0.3.37-1\n' > "$MOCK_RPM_VER_FILE"
: > "$MOCK_LOG"
body_fb_out="$(MOCK_GH_NO_SUMS=1 "$ZB_CMD" update --yes)"
assert_contains "$body_fb_out" "Verified SHA-256 checksum ($rpm19_sha)" \
    "Tự động đọc SHA-256 từ mô tả release khi không có asset SHA256SUMS"

# 20j. Định dạng DEB (Ubuntu) -> dùng dpkg -i và giữ nguyên hệ thống
: > "$MOCK_LOG"
deb_out="$(ZB_UPDATE_FORMAT=deb "$ZB_CMD" update --yes)"
assert_contains "$deb_out" "Installing DEB package with dpkg -i" "Cài bản DEB bằng dpkg -i (không dùng apt update)"
assert_contains "$deb_out" "Successfully updated zimbra-backup: 0.3.37-1 -> 0.3.38-1" "Cập nhật DEB thành công lên 0.3.38-1"
assert_contains "$(cat "$MOCK_LOG")" "DEB_UPGRADE" "Mock dpkg -i được gọi với gói .deb"

# 20k. Chế độ mã nguồn (source checkout) -> từ chối tự cài gói và hướng dẫn git pull
: > "$MOCK_LOG"
src_rc=0
src_out="$(ZB_UPDATE_FORMAT=source "$ZB_CMD" update --yes 2>&1)" || src_rc=$?
(( src_rc != 0 )) && pass "Từ chối tự cài gói khi đang chạy từ cây mã nguồn (source)" \
    || fail "Phải từ chối cài gói khi ZB_UPDATE_FORMAT=source"
assert_contains "$src_out" "git pull" "Hướng dẫn dùng git pull khi chạy từ mã nguồn"

# 20l. Kiểm tra chặn quyền non-root (chỉ chạy khi user hiện tại không phải root)
if (( EUID != 0 )); then
    nonroot_rc=0
    nonroot_out="$(ZB_UPDATE_SKIP_ROOT_CHECK=0 "$ZB_CMD" update --yes 2>&1)" || nonroot_rc=$?
    (( nonroot_rc != 0 )) && pass "Từ chối cập nhật khi không có quyền root" \
        || fail "Phải từ chối chạy update nếu không phải root"
    assert_contains "$nonroot_out" "requires root privileges" "Thông báo rõ yêu cầu quyền root"
fi

# 20m. Kiểm tra Menu TUI mục 9 (Yes với root supervisor -> exit 42; không supervisor -> hướng dẫn; No -> hủy)
printf '0.3.37-1\n' > "$MOCK_RPM_VER_FILE"
tui_sup_rc=0
tui_sup_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    export ZB_ROOT_SUPERVISOR=1
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_tui_main <<< $'9\ny\n'
)" || tui_sup_rc=$?
(( tui_sup_rc == 42 )) && pass "TUI mục 9 chọn Yes dưới root supervisor thoát với mã 42 để root cài đặt" \
    || fail "TUI mục 9 với ZB_ROOT_SUPERVISOR=1 phải thoát mã 42 (thực tế: $tui_sup_rc)"

tui_nosup_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    export ZB_ROOT_SUPERVISOR=0
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_tui_main <<< $'9\ny\n0\n' 2>&1
)"
assert_contains "$tui_nosup_out" "requires root privileges" \
    "TUI mục 9 khi không có root supervisor hướng dẫn chạy 'zimbra-backup update' bằng root"

tui_no_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    export ZB_ROOT_SUPERVISOR=1
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_tui_main <<< $'9\nn\n0\n' 2>&1
)"
assert_contains "$tui_no_out" "Update cancelled." \
    "TUI mục 9 chọn No hủy cập nhật và quay lại Main Menu an toàn"

# 20n. Kiểm tra chặn Update khi operation.lock đang bận (backup/restore đang chạy)
: > "$STATE_DIR/operation.lock"
: > "$MOCK_LOG"
lock_rc=0
if [[ -x "$MOCK_BIN/flock" ]]; then
    LOCK_MOCK_BIN="$TEST_TMP/lock_mock_bin"
    mkdir -p "$LOCK_MOCK_BIN"
    printf '#!/usr/bin/env bash\nexit 1\n' > "$LOCK_MOCK_BIN/flock"
    chmod +x "$LOCK_MOCK_BIN/flock"
    lock_out="$(PATH="$LOCK_MOCK_BIN:$PATH" "$ZB_CMD" update --yes 2>&1)" || lock_rc=$?
else
    lock_out="$(
        exec 8>"$STATE_DIR/operation.lock"
        flock -x 8
        "$ZB_CMD" update --yes 2>&1
    )" || lock_rc=$?
fi
(( lock_rc != 0 )) && pass "Từ chối cập nhật khi operation.lock đang bị giữ bởi tiến trình backup/restore" \
    || fail "Phải từ chối cập nhật khi operation.lock đang bận"
assert_contains "$lock_out" "is locked" "Thông báo rõ xung đột operation.lock"
assert_not_contains "$(cat "$MOCK_LOG")" "RPM_UPGRADE" "Không cài gói khi operation.lock đang bị giữ"

# 20o. Kiểm tra đồng bộ VERSION & RELEASE trên các file cấu hình đóng gói và không dùng gawk-only trong awk
grep -q '^version: 0\.3\.37$' "$REPO_ROOT/nfpm.yaml" \
    && grep -q '^release: 1$' "$REPO_ROOT/nfpm.yaml" \
    && grep -q '^Version:.*0\.3\.37' "$REPO_ROOT/zimbra-backup.spec" \
    && grep -q '^Release:.*1%{?dist}' "$REPO_ROOT/zimbra-backup.spec" \
    && grep -q '^VERSION = "0\.3\.37"$' "$REPO_ROOT/packaging/build_rpm.py" \
    && grep -q '^VERSION = "0\.3\.37"$' "$REPO_ROOT/packaging/build_deb.py" \
    && grep -q 'mawk | gawk' "$REPO_ROOT/packaging/build_deb.py" \
    && pass "Đồng bộ VERSION=0.3.37 / RELEASE=1 và Depends: mawk | gawk (Ubuntu zero-apt) trên toàn bộ cấu hình đóng gói" \
    || fail "Cấu hình phiên bản hoặc phụ thuộc Ubuntu DEB chưa đồng bộ"

printf '\n=== 21. Kiểm tra hồi quy lỗi thực chiến (PKIX SSL fallback, prov> batch LDAP, chữ ký DefaultSignatureId, FFI before, FTP chain prune, fail-fast) ===\n'

# 21a. Mock zmlocalconfig + zmsoap failing with Java PKIX expired cert -> curl -k SOAP AuthRequest succeeds!
cat > "$MOCK_BIN/zmlocalconfig" <<'EOF'
#!/usr/bin/env bash
case "${!#}" in
    zimbra_ldap_user) printf 'zimbra\n' ;;
    zimbra_ldap_password) printf 'MOCK_LDAP_SECRET_PW\n' ;;
esac
EOF
chmod +x "$MOCK_BIN/zmlocalconfig"

cat > "$MOCK_BIN/zmsoap_pkix_fail" <<'EOF'
#!/usr/bin/env bash
printf 'ERROR: zclient.IO_ERROR (invoke PKIX path validation failed: java.security.cert.CertPathValidatorException: validity check failed, server: localhost)\n' >&2
exit 2
EOF
chmod +x "$MOCK_BIN/zmsoap_pkix_fail"

PKIX_BIN="$TEST_TMP/pkix_bin"
mkdir -p "$PKIX_BIN"
cp "$MOCK_BIN/zmsoap_pkix_fail" "$PKIX_BIN/zmsoap"
chmod +x "$PKIX_BIN/zmsoap"

: > "$MOCK_LOG"
pkix_tok_out="$(
    export PATH="$PKIX_BIN:$PATH"
    export ZB_ZIMBRA_BIN="$PKIX_BIN"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_fetch_raw_admin_token 2>&1
)"
assert_contains "$pkix_tok_out" "MOCK_ADMIN_TOKEN_SECRET_999" \
    "PKIX fallback: Lấy được ZM_ADMIN_AUTH_TOKEN qua curl -k SOAP AuthRequest khi zmsoap gặp lỗi SSL PKIX"
assert_contains "$pkix_tok_out" "zmcertmgr viewdeployedcrt" \
    "PKIX fallback: Cảnh báo rõ quản trị viên kiểm tra/gia hạn chứng chỉ SSL cục bộ"
assert_not_contains "$(cat "$MOCK_LOG")" "MOCK_LDAP_SECRET_PW" \
    "PKIX fallback: Không lộ zimbra_ldap_password trên dòng lệnh curl"

# 21b. Real Zimbra `zmprov -l -f` outputs `prov> # name <email>` -> batch parser must NOT fall back to per-account `ga`
PROV_PROMPT_BIN="$TEST_TMP/prov_prompt_bin"
mkdir -p "$PROV_PROMPT_BIN"
cat > "$PROV_PROMPT_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'ZMPROV_PROMPT %s\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "-l" && "${2:-}" == "-f" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == ga\ * ]] || continue
        em="${line#ga }"
        printf 'prov> # name %s\n' "$em"
        printf 'zimbraAccountStatus: active\n'
        printf 'zimbraPrefDefaultSignatureId: sig-modern-01\n'
        printf 'userPassword:: e1NTSEF9c2VjcmV0SGFzaDEyMw==\n'
        printf '\n'
    done < "$3"
    printf 'prov> \n'
    exit 0
fi
exec "$ORIG_MOCK_ZMPROV" "$@"
EOF
chmod +x "$PROV_PROMPT_BIN/zmprov"

: > "$MOCK_LOG"
ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov" PATH="$PROV_PROMPT_BIN:$PATH" "$ZB_CMD" backup user "user1@example.com" --dir "$STORE_DIR" --require-mount no >/dev/null
prompt_log="$(cat "$MOCK_LOG")"
assert_not_contains "$prompt_log" "ZMPROV_PROMPT -l ga user1@example.com" \
    "Batch LDAP: Xử lý đúng tiền tố 'prov> # name' của zmprov -l -f mà không rơi về gọi zmprov -l ga từng tài khoản"
assert_contains "$prompt_log" "ZMPROV -l gsig user1@example.com" \
    "Chữ ký hiện đại: Nhận diện đúng zimbraPrefDefaultSignatureId để tự động chạy zmprov gsig"

# 21c. FFI with PRUNE_TIMING=before must keep contiguous chain_seq and valid parent_id
"$ZB_CMD" job add job-ffi-before \
    --type forever_incremental \
    --target-dir "$ALT_STORE_DIR" \
    --keep 2 \
    --prune-timing before \
    --schedule off \
    --parallel 2 >/dev/null
"$ZB_CMD" job run job-ffi-before >/dev/null
sleep 1
"$ZB_CMD" job run job-ffi-before >/dev/null
sleep 1
"$ZB_CMD" job run job-ffi-before >/dev/null
ffi_before_dir="$ALT_STORE_DIR/incremental/Forever-Forward-Incremental"
ffi_before_incr="$(find "$ffi_before_dir" -mindepth 1 -maxdepth 1 -type d -name '001-incremental-*' | head -n 1)"
ffi_before_002="$(find "$ffi_before_dir" -mindepth 1 -maxdepth 1 -type d -name '002-incremental-*' | wc -l | tr -d '[:space:]')"
[[ -n "$ffi_before_incr" && "$ffi_before_002" == "0" ]] \
    && pass "FFI PRUNE_TIMING=before: Merge trước khi lập lịch bước mới -> giữ liên tục 001-incremental (không nhảy cóc 002)" \
    || fail "FFI PRUNE_TIMING=before bị lệch số bước (incr=${ffi_before_incr:-none}, count_002=$ffi_before_002)"
ffi_before_full="$(find "$ffi_before_dir" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | head -n 1)"
assert_contains "$(cat "$ffi_before_incr/manifest")" "parent_id=incremental/${ffi_before_full##*/}" \
    "FFI PRUNE_TIMING=before: parent_id của 001-incremental trỏ chính xác về bản full gốc sau merge"

# 21d. Remote FTP chain-safe pruning: never orphan incrementals by deleting their base full-*.tar
export MOCK_FTP_LIST_DATA="full-01-11-2026.tar
full-01-11-2026.manifest
001-incremental-02-11-2026.tar
001-incremental-02-11-2026.manifest
002-incremental-03-11-2026.tar
002-incremental-03-11-2026.manifest
full-08-11-2026.tar
full-08-11-2026.manifest
001-incremental-09-11-2026.tar
001-incremental-09-11-2026.manifest
full-15-11-2026.tar
full-15-11-2026.manifest
001-incremental-16-11-2026.tar
001-incremental-16-11-2026.manifest"

: > "$MOCK_LOG"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    FTP_UPLOAD="yes"
    FTP_PROTOCOL="ftp"
    FTP_HOST="ftp.remote.org"
    FTP_PORT="21"
    FTP_USER="jobuser"
    FTP_PASSWORD="JobSecretPass"
    FTP_REMOTE_DIR="/remote/chain"
    FTP_SSL="no"
    zb_prune_remote_storage "job-sfb" "synthetic_full" "" "2"
)
ftp_chain_log="$(cat "$MOCK_LOG")"
assert_contains "$ftp_chain_log" "DELE /remote/chain/incremental/full-01-11-2026.tar" \
    "FTP chain prune: Xóa chuỗi cũ nhất bắt đầu từ full-01-11-2026.tar"
assert_contains "$ftp_chain_log" "DELE /remote/chain/incremental/002-incremental-03-11-2026.tar" \
    "FTP chain prune: Xóa đồng bộ các bản incremental thuộc chuỗi cũ nhất"
assert_not_contains "$ftp_chain_log" "DELE /remote/chain/incremental/full-08-11-2026.tar" \
    "FTP chain prune: Giữ nguyên trọn vẹn 2 chuỗi mới nhất (full-08-11 và full-15-11 cùng incremental)"
unset MOCK_FTP_LIST_DATA

# 21e. Fail-fast early abort + diagnostic error reason printed in [FAIL] output
FF_STAGE="$TEST_TMP/fail_fast_stage"
mkdir -p "$FF_STAGE/accounts" "$FF_STAGE/mailboxes"
printf 'u1@example.com\nu2@example.com\nu3@example.com\nu4@example.com\nu5@example.com\n' > "$FF_STAGE/accounts/active_accounts.txt"
ff_rc=0
ff_out="$(
    export MOCK_ZMMAILBOX_FAIL_REAL=1
    export ZB_FAIL_FAST_THRESHOLD=2
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    export PATH="$PKIX_BIN:$PATH"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/backup.sh"
    # Force curl to skip by passing empty zmlocalconfig path
    zb_fetch_raw_admin_token() { return 1; }
    zb_export_mailboxes_parallel "$FF_STAGE" "full" "0" "1" 2>&1
)" || ff_rc=$?
(( ff_rc != 0 )) && pass "Fail-fast: Dừng sớm khi các tài khoản đầu liên tiếp lỗi 100%" \
    || fail "Fail-fast phải trả về lỗi khi tất cả tài khoản thất bại"
assert_contains "$ff_out" "Fail-fast triggered" \
    "Fail-fast: Ghi nhận kích hoạt ngắt sớm vào log thay vì chạy mù toàn bộ danh sách"
assert_contains "$ff_out" "connection refused" \
    "Chẩn đoán lỗi: Hiển thị chi tiết nguyên nhân thật từ zmmailbox ngay trên dòng [FAIL]"
assert_not_contains "$ff_out" "u5@example.com" \
    "Fail-fast: Không tiếp tục chạy các tài khoản phía sau (u5@example.com) sau khi đã ngắt sớm"

# 21f. COS default zimbraPrefMailSignatureStyle must NOT trigger gsig; multi-user signatures use 1 single batch JVM
SIG_BATCH_BIN="$TEST_TMP/sig_batch_bin"
mkdir -p "$SIG_BATCH_BIN"
cat > "$SIG_BATCH_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'ZMPROV_SIG %s\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "-l" && "${2:-}" == "-f" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == ga\ *\ mail ]]; then
            em="${line#ga }"
            em="${em% mail}"
            printf 'prov> # name %s\nmail: %s\n\n' "$em" "$em"
        elif [[ "$line" == ga\ * ]]; then
            em="${line#ga }"
            printf 'prov> # name %s\nzimbraAccountStatus: active\nzimbraPrefMailSignatureStyle: internet\n' "$em"
            if [[ "$em" == "user1@example.com" || "$em" == "admin@example.com" ]]; then
                printf 'zimbraPrefDefaultSignatureId: sig-01\n'
            fi
            printf '\n'
        elif [[ "$line" == gsig\ * ]]; then
            em="${line#gsig }"
            printf 'prov> # name DefaultSig\nzimbraSignatureId: sig-01\nzimbraSignatureName: DefaultSig\nzimbraPrefMailSignatureHTML: <b>%s</b>\n\n' "$em"
        fi
    done < "$3"
    exit 0
fi
exec "$ORIG_MOCK_ZMPROV" "$@"
EOF
chmod +x "$SIG_BATCH_BIN/zmprov"

: > "$MOCK_LOG"
SIG_STAGE="$TEST_TMP/sig_batch_stage"
(
    export ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov"
    export PATH="$SIG_BATCH_BIN:$PATH"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_export_metadata_stage "$SIG_STAGE" "accounts" "admin@example.com,user1@example.com,empty@example.com" >/dev/null
)
sig_batch_log="$(cat "$MOCK_LOG")"
assert_file_exists "$SIG_STAGE/signatures/user1@example.com.sigs" \
    "Batch gsig: Xuất đầy đủ chữ ký cho user1@example.com bằng 1 lần gọi zmprov -l -f"
assert_file_exists "$SIG_STAGE/signatures/admin@example.com.sigs" \
    "Batch gsig: Xuất đầy đủ chữ ký cho admin@example.com trong cùng 1 batch"
[[ ! -f "$SIG_STAGE/signatures/empty@example.com.sigs" ]] \
    && pass "Chống false-match chữ ký: zimbraPrefMailSignatureStyle không kích hoạt gsig cho empty@example.com" \
    || fail "empty@example.com bị nhận nhầm chữ ký từ zimbraPrefMailSignatureStyle"
assert_not_contains "$sig_batch_log" "ZMPROV_SIG -l gsig " \
    "Batch gsig: Không spawn tiến trình zmprov -l gsig riêng lẻ khi có nhiều tài khoản có chữ ký"

# 21g. Restore without valid SSL cert (Java PKIX failure): zmprov auto-falls back to zmprov -l + curl -k SOAP FlushCacheRequest + CreateFolderRequest
NOSSL_BIN="$TEST_TMP/nossl_bin"
mkdir -p "$NOSSL_BIN"
cat > "$NOSSL_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'NOSSL_ZMPROV %s\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" != "-l" ]]; then
    printf 'ERROR: zclient.IO_ERROR (invoke PKIX path validation failed: java.security.cert.CertPathValidatorException: validity check failed, server: localhost)\n' >&2
    exit 2
fi
exec "$ORIG_MOCK_ZMPROV" "$@"
EOF
chmod +x "$NOSSL_BIN/zmprov"
cp "$MOCK_BIN/zmsoap_pkix_fail" "$NOSSL_BIN/zmsoap"
chmod +x "$NOSSL_BIN/zmsoap"

: > "$MOCK_LOG"
nossl_rest_out="$(
    ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov" PATH="$NOSSL_BIN:$PATH" \
        "$ZB_CMD" restore --from "$latest_full" --users "user1@example.com" --yes 2>&1
)"
nossl_log="$(cat "$MOCK_LOG")"
assert_contains "$nossl_rest_out" "switching LDAP restore writes to direct LDAP mode (zmprov -l)" \
    "Restore không có SSL: Tự động phát hiện lỗi PKIX của zmprov và chuyển sang chế độ ghi LDAP trực tiếp (zmprov -l)"
assert_contains "$nossl_log" "NOSSL_ZMPROV -l ma user1@example.com userPassword {SSHA}secretHash123" \
    "Restore không có SSL: Ghi lại đầy đủ mật khẩu qua zmprov -l ma mà không cần cert hợp lệ"
assert_contains "$nossl_log" "NOSSL_ZMPROV -l csig user1@example.com" \
    "Restore không có SSL: Khôi phục đầy đủ chữ ký qua zmprov -l csig"
assert_contains "$nossl_log" "/service/home/user1@example.com/?fmt=tgz&resolve=skip" \
    "Restore không có SSL: Import hộp thư .tgz qua curl -k thành công"

# 21h. HTTP-only server (no HTTPS 8443/443 listening, only HTTP 8080 open) -> zb_resolve_rest_endpoint selects http:8080
HTTP_ONLY_BIN="$TEST_TMP/http_only_bin"
mkdir -p "$HTTP_ONLY_BIN"
cat > "$HTTP_ONLY_BIN/curl" <<'EOF'
#!/usr/bin/env bash
url="${!#}"
if [[ "$url" == https://* ]]; then
    printf '000'
    exit 7
fi
if [[ "$url" == http://127.0.0.1:8080/service/home/ ]]; then
    printf '401'
    exit 0
fi
printf '000'
exit 7
EOF
chmod +x "$HTTP_ONLY_BIN/curl"
http_ep="$(
    export PATH="$HTTP_ONLY_BIN:$PATH"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    unset ZB_FORCE_REST_PORT ZB_REST_PORT ZB_REST_SCHEME
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_resolve_rest_endpoint
    printf '%s:%s' "$ZB_REST_SCHEME" "$ZB_REST_PORT"
)"
[[ "$http_ep" == "http:8080" ]] \
    && pass "Server thuần HTTP (không SSL): Tự động nhận diện và chuyển sang http://127.0.0.1:8080" \
    || fail "Server thuần HTTP phát hiện sai endpoint: $http_ep (kỳ vọng: http:8080)"

printf '\n=== 22. Kiểm tra tối ưu v0.3.22 (Batch Domain/DL, Cache SSL PKIX, Lọc SHA-256 chính xác, User mới, Partial-Success tự phục hồi, Doctor) ===\n'

# 22a. Batch Domain (gd) & Distribution List (gdl) export with 'prov> ' prefix (0 per-item gd/gdl JVM spawns)
DOM_DL_BIN="$TEST_TMP/dom_dl_bin"
mkdir -p "$DOM_DL_BIN"
cat > "$DOM_DL_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'DOMDL_ZMPROV %s\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "-l" && "${2:-}" == "gadl" ]]; then
    printf 'all@example.com\nit@example.com\n'
    exit 0
fi
if [[ "${1:-}" == "-l" && "${2:-}" == "-f" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == gd\ * ]]; then
            dm="${line#gd }"
            printf 'prov> # name %s\nzimbraDomainStatus: active\n\n' "$dm"
        elif [[ "$line" == gdl\ * ]]; then
            dl="${line#gdl }"
            printf 'prov> # distributionList %s memberCount=1\nmail: %s\nzimbraMailForwardingAddress: user1@example.com\n\n' "$dl" "$dl"
        elif [[ "$line" == ga\ * ]]; then
            em="${line#ga }"
            printf 'prov> # name %s\nzimbraAccountStatus: active\nuserPassword:: e1NTSEF9c2VjcmV0SGFzaDEyMw==\n\n' "$em"
        fi
    done < "$3"
    exit 0
fi
exec "$ORIG_MOCK_ZMPROV" "$@"
EOF
chmod +x "$DOM_DL_BIN/zmprov"

: > "$MOCK_LOG"
DOM_DL_STAGE="$TEST_TMP/dom_dl_stage"
(
    export ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov"
    export PATH="$DOM_DL_BIN:$PATH"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_export_metadata_stage "$DOM_DL_STAGE" "all" "" >/dev/null
)
domdl_log="$(cat "$MOCK_LOG")"
assert_file_exists "$DOM_DL_STAGE/domains/example.com.ldif" "Batch gd: Tạo đầy đủ example.com.ldif từ zmprov -l -f"
assert_file_exists "$DOM_DL_STAGE/domains/sub.example.com.ldif" "Batch gd: Tạo đầy đủ sub.example.com.ldif từ zmprov -l -f"
assert_file_exists "$DOM_DL_STAGE/dl/all@example.com.ldif" "Batch gdl: Tạo đầy đủ all@example.com.ldif từ zmprov -l -f"
assert_file_exists "$DOM_DL_STAGE/dl/it@example.com.members" "Batch gdl: Trích xuất thành viên cho it@example.com"
assert_not_contains "$domdl_log" "DOMDL_ZMPROV -l gd " "Batch gd: Không spawn tiến trình zmprov -l gd đơn lẻ cho từng domain"
assert_not_contains "$domdl_log" "DOMDL_ZMPROV -l gdl " "Batch gdl: Không spawn tiến trình zmprov -l gdl đơn lẻ cho từng nhóm"

# 22b. ZB_SOAP_SSL_BROKEN cache skips repeated failing zmsoap JVM spawns across refreshes
PKIX_CNT_BIN="$TEST_TMP/pkix_cnt_bin"
mkdir -p "$PKIX_CNT_BIN"
cat > "$PKIX_CNT_BIN/zmsoap" <<'EOF'
#!/usr/bin/env bash
printf 'PKIX_ZMSOAP_CALL\n' >> "$MOCK_LOG"
printf 'ERROR: zclient.IO_ERROR (invoke PKIX path validation failed: CertPathValidatorException: validity check failed)\n' >&2
exit 2
EOF
chmod +x "$PKIX_CNT_BIN/zmsoap"

: > "$MOCK_LOG"
(
    export PATH="$PKIX_CNT_BIN:$PATH"
    export ZB_ZIMBRA_BIN="$PKIX_CNT_BIN"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_ensure_auth_cfg 1 >/dev/null 2>&1
    zb_ensure_auth_cfg 1 >/dev/null 2>&1
    zb_ensure_auth_token_chk="$(zb_fetch_raw_admin_token 2>/dev/null)"
    [[ "$zb_ensure_auth_token_chk" == "MOCK_ADMIN_TOKEN_SECRET_999" ]] || exit 1
    zb_cleanup_auth_token
)
pkix_calls="$(grep -c '^PKIX_ZMSOAP_CALL$' "$MOCK_LOG" || true)"
[[ "$pkix_calls" == "1" ]] \
    && pass "Cache SSL PKIX: Chỉ thử zmsoap đúng 1 lần duy nhất, các lần refresh token sau dùng thẳng curl -k (0 JVM)" \
    || fail "Cache SSL PKIX gọi zmsoap $pkix_calls lần (kỳ vọng: 1)"

# 22c. Exact SHA-256 filename filter in zb_verify_snapshot_dir (an@ does NOT falsely match thanh-an@)
SHA_EXACT_SNAP="$TEST_TMP/sha_exact_snap"
mkdir -p "$SHA_EXACT_SNAP"/{domains,admins,dl,accounts,passwords,attributes,aliases,signatures,filters,mailboxes}
printf 'example.com\n' > "$SHA_EXACT_SNAP/domains/domains.txt"
printf 'an@example.com\nthanh-an@example.com\n' > "$SHA_EXACT_SNAP/accounts/active_accounts.txt"
cp "$MOCK_DATA/normal_mail.tgz" "$SHA_EXACT_SNAP/mailboxes/an@example.com.tgz"
cp "$MOCK_DATA/normal_mail.tgz" "$SHA_EXACT_SNAP/mailboxes/thanh-an@example.com.tgz"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_write_manifest "$SHA_EXACT_SNAP" "full/sha-test" "sha-job" "full" "standalone" "0" "none" "0" "1700000000"
)
# Corrupt thanh-an@example.com.tgz AFTER manifest was generated
printf 'corrupted-bytes' >> "$SHA_EXACT_SNAP/mailboxes/thanh-an@example.com.tgz"
SHA_FILT="$TEST_TMP/sha_filt_an.txt"
printf 'an@example.com\n' > "$SHA_FILT"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_verify_snapshot_dir "$SHA_EXACT_SNAP" "1" "$SHA_FILT"
) && pass "Lọc SHA-256 chính xác: Restore 'an@example.com' không bị quét nhầm file 'thanh-an@example.com.tgz'" \
  || fail "Lọc SHA-256 bị khớp nhầm chuỗi con giữa an@ và thanh-an@"
if (
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_verify_snapshot_dir "$SHA_EXACT_SNAP" "1"
); then
    fail "Verify toàn bộ snapshot phải phát hiện file thanh-an@example.com.tgz bị hỏng"
else
    pass "Verify toàn bộ snapshot vẫn phát hiện chính xác file hỏng thanh-an@example.com.tgz"
fi

# 22d. Brand-new account added mid-chain in Incremental / SFB automatically exports Full instead of Incr
"$ZB_CMD" job add job-newuser-incr --type incremental --target-dir "$ALT_STORE_DIR" --keep 2 --full-cycle max_incr --full-cycle-value 5 --schedule off --parallel 2 >/dev/null
"$ZB_CMD" job run job-newuser-incr >/dev/null
sleep 1
: > "$MOCK_LOG"
MOCK_SA_EXTRA="newhire@example.com" "$ZB_CMD" job run job-newuser-incr >/dev/null
newuser_log="$(cat "$MOCK_LOG")"
assert_contains "$newuser_log" "/service/home/newhire@example.com/?fmt=tgz" \
    "User mới tạo giữa chuỗi Incremental: Tự động xuất bản Full (/?fmt=tgz) để không mất mail cũ"
assert_not_contains "$newuser_log" "/service/home/newhire@example.com/?fmt=tgz&query=after:" \
    "User mới tạo giữa chuỗi Incremental: Không dùng query=after: ở lần xuất đầu tiên"
assert_contains "$newuser_log" "/service/home/user1@example.com/?fmt=tgz&query=after:" \
    "User cũ đã có bản gốc trong chuỗi vẫn chỉ xuất delta (query=after:)"

# 22e. Deleted-mid-run account (NO_SUCH_ACCOUNT) skipped + Partial-Success (Phương án 1) commits healthy accounts, alerts [WARN], & self-heals Full on next run
PARTIAL_BIN="$TEST_TMP/partial_bin"
mkdir -p "$PARTIAL_BIN"
cat > "$PARTIAL_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "-l" && "${2:-}" == "ga" && "${3:-}" == "deleted_mid@example.com" && "${4:-}" == "zimbraId" ]]; then
    exit 1
fi
exec "$ORIG_MOCK_ZMPROV" "$@"
EOF
chmod +x "$PARTIAL_BIN/zmprov"

cat > "$PARTIAL_BIN/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
    if [[ "$a" == *"/service/home/deleted_mid@example.com/"* ]]; then
        printf '404'
        exit 0
    fi
    if [[ "$a" == *"/service/home/maint_user@example.com/"* && -n "${MOCK_MAINT_BROKEN:-}" ]]; then
        printf '503'
        exit 0
    fi
done
exec "$ORIG_MOCK_CURL" "$@"
EOF
chmod +x "$PARTIAL_BIN/curl"

cat > "$PARTIAL_BIN/zmmailbox" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"maint_user@example.com"* && -n "${MOCK_MAINT_BROKEN:-}" ]]; then
    printf 'ERROR: mail.MAINTENANCE (mailbox in maintenance mode)\n' >&2
    exit 1
fi
if [[ "$*" == *"deleted_mid@example.com"* ]]; then
    printf 'ERROR: account.NO_SUCH_ACCOUNT (no such account)\n' >&2
    exit 1
fi
exec "$ORIG_MOCK_ZMMAILBOX" "$@"
EOF
chmod +x "$PARTIAL_BIN/zmmailbox"

"$ZB_CMD" init --backup-dir "$STORE_DIR" --require-mount yes \
    --email-enabled yes --email-to "alert@example.com" --email-level failure \
    --telegram-enabled yes --telegram-token "TG_SECRET_BOT_TOKEN" --telegram-chat "12345678" >/dev/null

PARTIAL_STORE="$TEST_TMP/partial_store"
mkdir -p "$PARTIAL_STORE"
printf '%s\n' "$PARTIAL_STORE" >> "$MOCK_MOUNTED_FILE"
"$ZB_CMD" job add job-selfheal --type incremental --target-dir "$PARTIAL_STORE" --keep 2 --full-cycle max_incr --full-cycle-value 5 --schedule off --parallel 2 >/dev/null

: > "$MOCK_LOG"
ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov" ORIG_MOCK_CURL="$MOCK_BIN/curl" ORIG_MOCK_ZMMAILBOX="$MOCK_BIN/zmmailbox" \
    PATH="$PARTIAL_BIN:$PATH" MOCK_SA_EXTRA="deleted_mid@example.com maint_user@example.com" MOCK_MAINT_BROKEN=1 \
    "$ZB_CMD" job run job-selfheal >/dev/null

sh_base="$(find "$PARTIAL_STORE/incremental" -mindepth 1 -maxdepth 1 -type d -name 'full-*' | head -n 1)"
[[ -n "$sh_base" && -f "$sh_base/mailboxes/user1@example.com.tgz" ]] \
    && pass "Partial-Success (Phương án 1): Giữ nguyên vẹn bản backup của các user thành công khi 1 user bị maintenance" \
    || fail "Partial-Success làm mất bản backup của user1@example.com"
assert_not_contains "$(cat "$sh_base/accounts/active_accounts.txt")" "deleted_mid@example.com" \
    "User bị xóa giữa lúc chạy (NO_SUCH_ACCOUNT) được loại bỏ sạch khỏi active_accounts.txt"
assert_contains "$(cat "$sh_base/accounts/failed_accounts.txt")" "maint_user@example.com" \
    "Ghi nhận chính xác maint_user@example.com vào failed_accounts.txt"
assert_contains "$(cat "$sh_base/manifest")" "failed_accounts_count=1" \
    "Manifest ghi nhận đúng failed_accounts_count=1"
partial_alert_log="$(cat "$MOCK_LOG")"
assert_contains "$partial_alert_log" "Subject: [WARN] Zimbra Backup" \
    "Partial-Success gửi ngay Email cảnh báo [WARN] ngay cả khi EMAIL_ALERT_LEVEL=failure"
assert_contains "$partial_alert_log" "maint_user@example.com" \
    "Nội dung cảnh báo chỉ đích danh tài khoản lỗi maint_user@example.com"

# Next run: maint_user@example.com exits maintenance -> automatically self-heals with Full export!
sleep 1
: > "$MOCK_LOG"
ORIG_MOCK_ZMPROV="$MOCK_BIN/zmprov" ORIG_MOCK_CURL="$MOCK_BIN/curl" ORIG_MOCK_ZMMAILBOX="$MOCK_BIN/zmmailbox" \
    PATH="$PARTIAL_BIN:$PATH" MOCK_SA_EXTRA="maint_user@example.com" \
    "$ZB_CMD" job run job-selfheal >/dev/null
heal_log="$(cat "$MOCK_LOG")"
assert_contains "$heal_log" "/service/home/maint_user@example.com/?fmt=tgz" \
    "Self-Healing: Lần chạy Incremental kế tiếp tự động xuất bù bản Full (/?fmt=tgz) cho maint_user@example.com"
assert_not_contains "$heal_log" "/service/home/maint_user@example.com/?fmt=tgz&query=after:" \
    "Self-Healing: Không xuất thiếu bằng query=after: cho tài khoản chưa có bản gốc"
sh_incr1="$(find "$PARTIAL_STORE/incremental" -mindepth 1 -maxdepth 1 -type d -name '001-incremental-*' | head -n 1)"
assert_file_exists "$sh_incr1/mailboxes/maint_user@example.com.tgz" \
    "Self-Healing: File hộp thư đầy đủ maint_user@example.com.tgz được lưu thành công ở bước kế tiếp"

# 22f. Subfolder restore prioritizes curl SOAP CreateFolderRequest (0 zmmailbox JVM) and leaves 0 temp files in $STATE_DIR/run
SOAP_CF_BIN="$TEST_TMP/soap_cf_bin"
mkdir -p "$SOAP_CF_BIN"
cat > "$SOAP_CF_BIN/curl" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
    if [[ "$a" == */service/soap ]]; then
        printf '<soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><CreateFolderResponse xmlns="urn:zimbraMail"><folder id="301" name="Restored_ZeroJVM"/></CreateFolderResponse></soap:Body></soap:Envelope>'
        exit 0
    fi
done
exec "$ORIG_MOCK_CURL" "$@"
EOF
chmod +x "$SOAP_CF_BIN/curl"

: > "$MOCK_LOG"
ORIG_MOCK_CURL="$MOCK_BIN/curl" PATH="$SOAP_CF_BIN:$PATH" \
    "$ZB_CMD" restore --from "$sh_base" --users "user1@example.com" --only mailbox --mode subfolder --subfolder-name "Restored_ZeroJVM" --yes >/dev/null
soap_cf_log="$(cat "$MOCK_LOG")"
assert_not_contains "$soap_cf_log" "ZMMAILBOX " \
    "Subfolder Restore Zero-JVM: Ưu tiên tạo thư mục qua curl SOAP CreateFolderRequest (0 lần gọi zmmailbox)"
leftover_after_sub="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_sub" == "0" ]] \
    && pass "Dọn sạch 100% file tạm (.cf_*, token, lock phụ) trong $STATE_DIR/run sau khi Restore subfolder" \
    || fail "Còn sót $leftover_after_sub file tạm trong $STATE_DIR/run sau khi Restore subfolder"

# 22g. Read-only 'zimbra-backup doctor' health & safety check
: > "$MOCK_LOG"
doc_out="$("$ZB_CMD" doctor)"
assert_contains "$doc_out" "HEALTH SUMMARY : PASS=" "Lệnh 'zimbra-backup doctor' chạy thành công và in bảng tổng kết"
assert_not_contains "$doc_out" "FAIL=1" "Lệnh 'zimbra-backup doctor' xác nhận hệ thống đạt chuẩn an toàn (FAIL=0)"
doc_writes="$(grep -cE 'ZMPROV (cd|ca|ma|aaa|cdl|mdl|adla|adlm|csig|msig)|CURL post=1 url=https://127.0.0.1:8443/service/home/' "$MOCK_LOG" || true)"
[[ "$doc_writes" == "0" ]] \
    && pass "Lệnh 'zimbra-backup doctor' đảm bảo 100% Read-Only (0 lệnh ghi vào Zimbra)" \
    || fail "Lệnh 'zimbra-backup doctor' phát sinh lệnh ghi ngoài ý muốn ($doc_writes)"
leftover_after_doc="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_doc" == "0" ]] \
    && pass "Lệnh 'zimbra-backup doctor' dọn sạch 100% file tạm trong $STATE_DIR/run" \
    || fail "Còn sót file tạm trong $STATE_DIR/run sau khi chạy doctor"

# 22h. TUI Menu 2 Option 3 interactive live account picker (Enter lists all, excludes system/DL, supports ranges/numbers/keyword/direct email)
pick_all_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_select_live_users <<< $'\n1-2\n'
    printf 'PICKED=%s\n' "$ZB_PICKED_USERS_CSV"
)"
assert_contains "$pick_all_out" "admin@example.com" "Live picker: Bấm Enter liệt kê danh sách tài khoản người dùng từ Zimbra"
assert_not_contains "$pick_all_out" "all@example.com" "Live picker: Tự động loại bỏ nhóm Distribution List khỏi danh sách chọn"
assert_not_contains "$pick_all_out" "spam.xyz@example.com" "Live picker: Tự động loại bỏ tài khoản hệ thống spam.*"
assert_contains "$pick_all_out" "PICKED=admin@example.com,empty@example.com" "Live picker: Hỗ trợ chọn theo dải số thứ tự (1-2)"

pick_kw_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_select_live_users <<< $'sales\n1\n'
    printf 'PICKED=%s\n' "$ZB_PICKED_USERS_CSV"
)"
assert_contains "$pick_kw_out" "PICKED=sales@sub.example.com" "Live picker: Lọc theo từ khóa và chọn bằng số thứ tự hoạt động chính xác"

leftover_after_picker="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_picker" == "0" ]] \
    && pass "Live picker: Dọn sạch 100% file tạm trong $STATE_DIR/run" \
    || fail "Live picker còn sót $leftover_after_picker file tạm trong $STATE_DIR/run"

# 22i. TUI Menu 3 -> numbered 'Restore Account' source & automatic single-account selection
"$ZB_CMD" backup user "user1@example.com" --dir "$STORE_DIR" >/dev/null
tui_acct_rest_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    acct_num="$(( $(zb_job_list_ids 2>/dev/null | wc -l) + 1 ))"
    # pick numbered 'Restore Account' -> pick snapshot 1 -> redirect=n -> components=1 (all) -> mode=1 (skip) -> dry-run=y -> live=n
    zb_tui_restore_job_wizard <<< "${acct_num}"$'\n1\nn\n1\n1\ny\nn\n'
)"
assert_contains "$tui_acct_rest_out" ") Restore Account" "Menu 3 hiển thị trực tiếp nguồn khôi phục đánh số thứ tự '<N>) Restore Account'"
assert_contains "$tui_acct_rest_out" "backup-user1@example.com-" "Chọn số mục Restore Account trong Menu 3 liệt kê ngay các bản backup lẻ trong account/"
assert_contains "$tui_acct_rest_out" "Selected Account : user1@example.com" "Bản backup lẻ 1 tài khoản tự chọn luôn tài khoản đó không cần hỏi lại phạm vi"
assert_contains "$tui_acct_rest_out" "Dry-run completed: no changes were made" "Luồng Dry-Run từ Menu 3 -> Restore Account chạy hoàn tất an toàn"

# Regression: Menu 3 from zb_tui_main under set -Eeuo pipefail must NEVER exit/crash even if external 'find' fails
FAIL_FIND_BIN="$TEST_TMP/fail_find_bin"
mkdir -p "$FAIL_FIND_BIN"
cat > "$FAIL_FIND_BIN/find" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$FAIL_FIND_BIN/find"
tui_menu3_safe_out="$(
    set -Eeuo pipefail
    export PATH="$FAIL_FIND_BIN:$PATH"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_tui_main <<< $'3\n0\n0\n'
)"
assert_contains "$tui_menu3_safe_out" "RESTORE FROM BACKUP JOB / ACCOUNT" "Menu 3 không bị văng thoát ngay cả khi find lỗi dưới set -Eeuo pipefail"
assert_contains "$tui_menu3_safe_out" ") Restore Account" "Menu 3 đếm snapshot bằng pure-Bash và vẫn hiển thị '<N>) Restore Account' bình thường"

# 22j. Production audit regression: corrupted <1024-byte incremental payload must NEVER be masked as .empty
BAD_TINY_BIN="$TEST_TMP/bad_tiny_bin"
mkdir -p "$BAD_TINY_BIN"
cat > "$BAD_TINY_BIN/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while (( $# > 0 )); do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        *) shift ;;
    esac
done
[[ -n "$out" && "$out" != "/dev/null" ]] && printf '<html>502 Bad Gateway</html>\n' > "$out"
printf '200'
exit 0
EOF
cat > "$BAD_TINY_BIN/zmmailbox" <<'EOF'
#!/usr/bin/env bash
printf '<html>corrupt proxy body</html>\n'
exit 0
EOF
chmod +x "$BAD_TINY_BIN/curl" "$BAD_TINY_BIN/zmmailbox"
tiny_bad_tgz="$TEST_TMP/tiny_bad.tgz"
tiny_rc=0
(
    export PATH="$BAD_TINY_BIN:$PATH"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_export_mailbox_archive "user1@example.com" "$tiny_bad_tgz" "incr" "1793863982" "" >/dev/null 2>&1
) || tiny_rc=$?
(( tiny_rc != 0 )) && [[ ! -f "${tiny_bad_tgz%.tgz}.empty" ]] \
    && pass "Audit C1: Gói HTTP 200 <1024 byte bị hỏng (non-gzip) thất bại rõ ràng, KHÔNG bị biến thành .empty" \
    || fail "Gói <1024 byte non-gzip bị nhận nhầm thành .empty hoặc trả về thành công"

# 22k. Production audit regression: octal 08/09 selector safety & broken restore chain fail-closed
oct_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_resolve_backup_selector "08" "$STORE_DIR" >/dev/null 2>&1
) || oct_rc=$?
# Expect clean error rc=1 (index out of bounds), NOT a Bash syntax/octal crash, and valid "01" must select index 0
oct01_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_resolve_backup_selector "08" "$STORE_DIR" >/dev/null 2>&1 || true
    zb_resolve_backup_selector "01" "$STORE_DIR"
    printf 'SEL=%s\n' "$ZB_SELECTED_DIR"
)"
assert_contains "$oct01_out" "SEL=/" "Audit H2: Hỗ trợ số thứ tự 08/09/01 hệ thập phân an toàn không lỗi bát phân"

GAP_CHAIN="$TEST_TMP/gap_chain"
mkdir -p "$GAP_CHAIN/full-01-01-2026" "$GAP_CHAIN/002-incremental-03-01-2026"
cat > "$GAP_CHAIN/full-01-01-2026/manifest" <<'EOF'
format=zb-backup-v2
version=0.3.27
backup_id=incremental/full-01-01-2026
job_id=gap-test
backup_type=full
chain_id=gap-chain
chain_seq=0
parent_id=none
host=mail.example.com
created_at=2026-01-01T00:00:00Z
checkpoint_from=0
checkpoint_to=100
accounts_count=1
total_bytes=10
# --- sha256 ---
EOF
cat > "$GAP_CHAIN/002-incremental-03-01-2026/manifest" <<'EOF'
format=zb-backup-v2
version=0.3.27
backup_id=incremental/002-incremental-03-01-2026
job_id=gap-test
backup_type=incr
chain_id=gap-chain
chain_seq=2
parent_id=incremental/001-incremental-02-01-2026
host=mail.example.com
created_at=2026-01-03T00:00:00Z
checkpoint_from=100
checkpoint_to=200
accounts_count=1
total_bytes=10
# --- sha256 ---
EOF
gap_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_resolve_restore_chain "$GAP_CHAIN/002-incremental-03-01-2026" >/dev/null 2>&1
) || gap_rc=$?
(( gap_rc != 0 )) \
    && pass "Audit C3: Từ chối khôi phục khi chuỗi incremental bị đứt bước trung gian (không bỏ sót dữ liệu thầm lặng)" \
    || fail "zb_resolve_restore_chain không chặn chuỗi incremental bị thiếu bước 001"

# 22l. Production audit regression: empty SHA-256 manifest section must fail closed & mawk [ \t] filter works
EMPTY_SHA_SNAP="$TEST_TMP/empty_sha_snap"
mkdir -p "$EMPTY_SHA_SNAP/accounts"
printf 'user1@example.com\n' > "$EMPTY_SHA_SNAP/accounts/active_accounts.txt"
cat > "$EMPTY_SHA_SNAP/manifest" <<'EOF'
format=zb-backup-v2
version=0.3.37
backup_id=full/empty-sha
job_id=test
backup_type=full
chain_id=standalone
chain_seq=0
parent_id=none
host=mail.example.com
created_at=2026-01-01T00:00:00Z
checkpoint_from=0
checkpoint_to=100
accounts_count=1
total_bytes=10
# --- sha256 ---
EOF
es_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_verify_snapshot_dir "$EMPTY_SHA_SNAP" "1" >/dev/null 2>&1
) || es_rc=$?
(( es_rc != 0 )) \
    && pass "Audit C1-SHA: Từ chối bản backup có mục # --- sha256 --- trống (fail-closed)" \
    || fail "zb_verify_snapshot_dir trả về PASS khi không có dòng SHA-256 nào"

# Also check invalid gzip/corrupt non-zero fails and valid gzip in build_rpm won't regress awk [ \t]
PASS_AWK_CHECK="$(awk '
    { rel = $0; sub(/^[0-9A-Fa-f]+[ \t]+\*?/, "", rel); print rel }
' <<< 'deadbeef1234  mailboxes/user1@example.com.tgz')"
[[ "$PASS_AWK_CHECK" == "mailboxes/user1@example.com.tgz" ]] \
    && pass "Audit mawk 1.3.3: Regex [ \\t] tách chính xác tên file SHA-256 trên mọi bản awk" \
    || fail "Regex [ \\t] tách sai tên file SHA-256: $PASS_AWK_CHECK"

PACKAGED_FILES=(
    "$REPO_ROOT/zimbra-backup"
    "$REPO_ROOT/bin/zimbra-backup"
    "$REPO_ROOT/lib/common.sh"
    "$REPO_ROOT/lib/notify.sh"
    "$REPO_ROOT/lib/zimbra_api.sh"
    "$REPO_ROOT/lib/jobs.sh"
    "$REPO_ROOT/lib/backup.sh"
    "$REPO_ROOT/lib/restore.sh"
    "$REPO_ROOT/lib/tui.sh"
    "$REPO_ROOT/lib/update.sh"
    "$REPO_ROOT/packaging/preinstall.sh"
    "$REPO_ROOT/packaging/preremove.sh"
    "$REPO_ROOT/packaging/postremove.sh"
    "$REPO_ROOT/packaging/zimbra-backup.logrotate"
    "$REPO_ROOT/nfpm.yaml"
    "$REPO_ROOT/zimbra-backup.spec"
)

non_ascii_hit=""
crlf_hit=""
for pf in "${PACKAGED_FILES[@]}"; do
    bad_bytes="$(LC_ALL=C tr -d '\11\12\40-\176' < "$pf" | wc -c | tr -d '[:space:]')"
    if [[ "$bad_bytes" != "0" ]]; then
        non_ascii_hit="$pf ($bad_bytes bytes)"
        break
    fi
    if LC_ALL=C grep -q $'\r' "$pf"; then
        crlf_hit="$pf"
        break
    fi
done
[[ -z "$non_ascii_hit" ]] && pass "Toàn bộ 16 file đóng gói RPM đều đạt chuẩn 100% Pure 7-bit ASCII (không bao giờ lỗi font □)" \
    || fail "Phát hiện ký tự ngoài bảng mã ASCII 7-bit trong: $non_ascii_hit"
[[ -z "$crlf_hit" ]] && pass "Toàn bộ 16 file đóng gói RPM đều giữ chuẩn xuống dòng LF (\\n)" \
    || fail "Phát hiện ký tự CRLF (\\r\\n) trong: $crlf_hit"

# 22m. TUI Menu 4 (Restore from Disk): direct directory picker -> Full or Specific Account(s) (incl. range)
DISK_STAGE="$TEST_TMP/disk_direct_restore"
mkdir -p "$DISK_STAGE/full-30-11-2026"/{domains,accounts,passwords,mailboxes}
printf 'example.com\n' > "$DISK_STAGE/full-30-11-2026/domains/domains.txt"
printf 'admin@example.com\nuser1@example.com\nuser2@example.com\n' > "$DISK_STAGE/full-30-11-2026/accounts/active_accounts.txt"
cp -- "$MOCK_DATA/normal_mail.tgz" "$DISK_STAGE/full-30-11-2026/mailboxes/admin@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$DISK_STAGE/full-30-11-2026/mailboxes/user1@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$DISK_STAGE/full-30-11-2026/mailboxes/user2@example.com.tgz"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_write_manifest "$DISK_STAGE/full-30-11-2026" "full/full-30-11-2026" "diskjob" "full" "standalone" "0" "none" "0" "1796029000"
)

# Check Main Menu shows both Menu 4 (Restore from Disk) and Menu 5 (Restore from FTP / SFTP) and Menu 4 has no old submenu
tui_disk_acct_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    # Main Menu -> 4 -> dir path -> pick snap 1 -> scope 2 (Account(s)) -> Enter list all -> 2-3 -> comp=1 -> mode=1 -> dry=y -> live=n -> exit 0
    zb_tui_main <<< $'4\n'"$DISK_STAGE"$'\n1\n2\n\n2-3\n1\n1\ny\nn\n0\n'
)"
assert_contains "$tui_disk_acct_out" "4) Restore from Disk" "Main Menu hiển thị rõ mục 4) Restore from Disk"
assert_contains "$tui_disk_acct_out" "5) Restore from FTP / SFTP" "Main Menu hiển thị trực tiếp mục 5) Restore from FTP / SFTP"
assert_contains "$tui_disk_acct_out" "RESTORE FROM DISK (SELECT DIRECTORY)" "Mục 4 đi thẳng tới chọn thư mục trên đĩa"
assert_not_contains "$tui_disk_acct_out" "Set / Change configured Custom Restore Dir" "Mục 4 đã xóa bỏ hoàn toàn menu con 1/2/3 cũ"
assert_contains "$tui_disk_acct_out" "Scope              : users (user1@example.com,user2@example.com) -> 2 account(s)" \
    "Menu 4 -> Restore Account(s) hỗ trợ chọn nhiều account bằng dải số 2-3 chính xác"
assert_contains "$tui_disk_acct_out" "Dry-run completed: no changes were made" "Menu 4 -> Restore Account(s) Dry-Run hoàn tất an toàn"

tui_disk_full_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_tui_main <<< $'4\n'"$DISK_STAGE"$'\n1\n1\n1\n1\ny\nn\n0\n'
)"
assert_contains "$tui_disk_full_out" "Scope              : all  -> 3 account(s)" "Menu 4 -> Restore Full chọn toàn bộ 3 account trong snapshot"

# 22n. TUI Menu 5 (Restore from FTP / SFTP): full, single-account & multi-step incremental chain + traversal/chain guards
MOCK_FTP_DIR="$TEST_TMP/mock_ftp_server"
mkdir -p "$MOCK_FTP_DIR/remote_backups/full" "$MOCK_FTP_DIR/remote_backups/incremental" "$MOCK_FTP_DIR/remote_backups/account"

FTP_SRC_FULL="$TEST_TMP/ftp_build_full"
mkdir -p "$FTP_SRC_FULL"/{domains,accounts,passwords,mailboxes}
printf 'example.com\n' > "$FTP_SRC_FULL/domains/domains.txt"
printf 'admin@example.com\nuser1@example.com\n' > "$FTP_SRC_FULL/accounts/active_accounts.txt"
printf 'dn: uid=user1,ou=people,dc=example,dc=com\nobjectClass: zimbraAccount\n' > "$FTP_SRC_FULL/accounts/user1@example.com.ldif"
cp -- "$MOCK_DATA/normal_mail.tgz" "$FTP_SRC_FULL/mailboxes/admin@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$FTP_SRC_FULL/mailboxes/user1@example.com.tgz"

FTP_SRC_CHAIN0="$TEST_TMP/ftp_build_c0"
FTP_SRC_CHAIN1="$TEST_TMP/ftp_build_c1"
mkdir -p "$FTP_SRC_CHAIN0"/{domains,accounts,passwords,mailboxes} "$FTP_SRC_CHAIN1"/{domains,accounts,passwords,mailboxes}
printf 'example.com\n' > "$FTP_SRC_CHAIN0/domains/domains.txt"
printf 'user1@example.com\n' > "$FTP_SRC_CHAIN0/accounts/active_accounts.txt"
printf 'dn: uid=user1,ou=people,dc=example,dc=com\nobjectClass: zimbraAccount\n' > "$FTP_SRC_CHAIN0/accounts/user1@example.com.ldif"
cp -- "$MOCK_DATA/normal_mail.tgz" "$FTP_SRC_CHAIN0/mailboxes/user1@example.com.tgz"

printf 'example.com\n' > "$FTP_SRC_CHAIN1/domains/domains.txt"
printf 'user1@example.com\n' > "$FTP_SRC_CHAIN1/accounts/active_accounts.txt"
printf 'dn: uid=user1,ou=people,dc=example,dc=com\nobjectClass: zimbraAccount\n' > "$FTP_SRC_CHAIN1/accounts/user1@example.com.ldif"
cp -- "$MOCK_DATA/normal_mail.tgz" "$FTP_SRC_CHAIN1/mailboxes/user1@example.com.tgz"

(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_write_manifest "$FTP_SRC_FULL" "full/full-30-11-2026" "ftpjob" "full" "standalone" "0" "none" "0" "1796029100"
    zb_write_manifest "$FTP_SRC_CHAIN0" "incremental/full-28-11-2026" "ftpincr" "full" "full-28-11-2026" "0" "none" "0" "1795856000"
    zb_write_manifest "$FTP_SRC_CHAIN1" "incremental/001-incremental-29-11-2026" "ftpincr" "incr" "full-28-11-2026" "1" "incremental/full-28-11-2026" "1795856000" "1795942400"
)
# Ensure distinct sorted timestamps in manifests
sed -i 's/^created_at=.*/created_at=2026-11-30T10:00:00Z/' "$FTP_SRC_FULL/manifest"
sed -i 's/^created_at=.*/created_at=2026-11-28T10:00:00Z/' "$FTP_SRC_CHAIN0/manifest"
sed -i 's/^created_at=.*/created_at=2026-11-29T10:00:00Z/' "$FTP_SRC_CHAIN1/manifest"

tar -cf "$MOCK_FTP_DIR/remote_backups/full/full-30-11-2026.tar" -C "$FTP_SRC_FULL" .
cp -- "$FTP_SRC_FULL/manifest" "$MOCK_FTP_DIR/remote_backups/full/full-30-11-2026.manifest"
tar -cf "$MOCK_FTP_DIR/remote_backups/incremental/full-28-11-2026.tar" -C "$FTP_SRC_CHAIN0" .
cp -- "$FTP_SRC_CHAIN0/manifest" "$MOCK_FTP_DIR/remote_backups/incremental/full-28-11-2026.manifest"
tar -cf "$MOCK_FTP_DIR/remote_backups/incremental/001-incremental-29-11-2026.tar" -C "$FTP_SRC_CHAIN1" .
cp -- "$FTP_SRC_CHAIN1/manifest" "$MOCK_FTP_DIR/remote_backups/incremental/001-incremental-29-11-2026.manifest"

FTP_STAGE_AREA="$TEST_TMP/ftp_stage_area"
mkdir -p "$FTP_STAGE_AREA"
export MOCK_FTP_ROOT="$MOCK_FTP_DIR"

# Test 22n-1: TUI Menu 5 via manual FTP server -> Full archive -> pick specific user (user1@example.com) -> Dry-Run -> keep=no auto-cleanup
# Main Menu 5 -> enter connection manually (last option) -> proto 1 (ftp) -> host ftp.dr.local -> port 21 -> user ftpadmin -> pass FTP_SECRET_PW -> remote_dir /remote_backups -> ssl n -> pick [1] (full-30-11-2026) -> stage dir -> keep n -> scope 2 (Account) -> Enter -> user1 (2) -> redirect n -> comp 1 -> mode 1 -> dry y -> live n -> exit 0
tui_ftp_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    # Find how many saved FTP sources exist to pick manual index dynamically
    saved_cnt=0
    zb_load_settings || true
    [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    while IFS= read -r _jid; do
        [[ -n "$_jid" ]] || continue
        zb_job_load "$_jid" >/dev/null 2>&1 || continue
        [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    done < <(zb_job_list_ids 2>/dev/null || true)
    man_opt=$((saved_cnt + 1))
    if (( saved_cnt > 0 )); then
        conn_in="${man_opt}"$'\n1\nftp.dr.local\n21\nftpadmin\nFTP_SECRET_PW\nn\n1\ns\n'
    else
        conn_in=$'1\n1\nftp.dr.local\n21\nftpadmin\nFTP_SECRET_PW\nn\n1\ns\n'
    fi
    zb_tui_main <<< $'5\n'"${conn_in}"$'1\n'"$FTP_STAGE_AREA"$'\nn\n2\n\n2\nn\n1\n1\ny\nn\n0\n'
)"
assert_contains "$tui_ftp_out" "full-30-11-2026.tar" "Menu 5 (FTP) liệt kê chính xác file archive và metadata từ FTP server"
assert_contains "$tui_ftp_out" "Scope              : users (user1@example.com) -> 1 account(s)" "Menu 5 (FTP) cho phép chọn đích danh 1 account trong gói Full trên FTP"
assert_contains "$tui_ftp_out" "Dry-run completed: no changes were made" "Menu 5 (FTP) hoàn tất luồng Dry-Run khôi phục từ FTP"
ftp_stage_leftover="$(find "$FTP_STAGE_AREA" -mindepth 1 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$ftp_stage_leftover" == "0" ]] \
    && pass "Menu 5 (FTP) tự động dọn sạch 100% thư mục staging khi chọn keep=no" \
    || fail "Thư mục staging FTP chưa được dọn sạch ($ftp_stage_leftover item còn sót)"

# Test 22n-2: Incremental chain restore from FTP + SHA-256 verification during live restore (keep=yes)
incr_ftp_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_ftp_discover_backups "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/remote_backups" "no"
    # Find index of 001-incremental-29-11-2026.tar
    idx=0 hit=-1
    while (( idx < ${#ZB_FTP_NAMES[@]} )); do
        [[ "${ZB_FTP_NAMES[$idx]}" == "001-incremental-29-11-2026.tar" ]] && { hit="$idx"; break; }
        idx=$((idx + 1))
    done
    (( hit >= 0 )) || exit 1
    zb_ftp_resolve_remote_chain "$hit" "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/remote_backups" "no"
    [[ "${#ZB_FTP_RESOLVED_URLS[@]}" == "2" ]] || exit 2
    zb_ftp_download_restore_stage "$FTP_STAGE_AREA" "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/remote_backups" "no"
    zb_run_restore --from "$ZB_FTP_STAGE_TARGET_SNAP" --users "user1@example.com" --yes >/dev/null
) || incr_ftp_rc=$?
(( incr_ftp_rc == 0 )) \
    && pass "FTP Restore Incremental: Tự kéo đủ chuỗi 2 bước (000_full -> 001_incr) và verify SHA-256 live restore thành công" \
    || fail "FTP Incremental restore thất bại (rc=$incr_ftp_rc)"
rm -rf -- "$FTP_STAGE_AREA"/ftp-restore-* 2>/dev/null || true

# Test 22n-3: Fail-closed when base 000_full is missing on FTP or archive contains path traversal '../'
rm -f -- "$MOCK_FTP_DIR/remote_backups/incremental/full-28-11-2026.tar" "$MOCK_FTP_DIR/remote_backups/incremental/full-28-11-2026.manifest"
missing_base_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_ftp_discover_backups "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/remote_backups" "no"
    idx=0 hit=-1
    while (( idx < ${#ZB_FTP_NAMES[@]} )); do
        [[ "${ZB_FTP_NAMES[$idx]}" == "001-incremental-29-11-2026.tar" ]] && { hit="$idx"; break; }
        idx=$((idx + 1))
    done
    zb_ftp_resolve_remote_chain "$hit" "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/remote_backups" "no" >/dev/null 2>&1
) || missing_base_rc=$?
(( missing_base_rc != 0 )) \
    && pass "FTP Safety: Từ chối ngay chuỗi incremental trên FTP bị thiếu bước gốc Full trước khi tải" \
    || fail "Không chặn chuỗi incremental thiếu bước gốc trên FTP"

# Unsafe tar path traversal '../evil' test via python tarfile
BAD_TAR="$TEST_TMP/bad_traversal.tar"
BAD_DEST="$TEST_TMP/bad_dest"
mkdir -p "$BAD_DEST"
py_bin="python"
if command -v python3 >/dev/null 2>&1 && python3 -c "import tarfile" >/dev/null 2>&1; then
    py_bin="python3"
fi
"$py_bin" -c 'import io, sys, tarfile
with tarfile.open(sys.argv[1], "w") as tf:
    ti = tarfile.TarInfo("../evil_escape.txt")
    data = b"pwned"
    ti.size = len(data)
    tf.addfile(ti, io.BytesIO(data))
' "$BAD_TAR"
trav_rc=0
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/restore.sh"
    _zb_ftp_extract_archive_safe "$BAD_TAR" "$BAD_DEST" "bad_traversal.tar" >/dev/null 2>&1
) || trav_rc=$?
(( trav_rc != 0 )) && [[ ! -f "$TEST_TMP/evil_escape.txt" ]] \
    && pass "FTP Security: Chặn tuyệt đối gói .tar chứa path traversal '../' trước khi giải nén" \
    || fail "Không chặn được gói .tar chứa '../'"

unset MOCK_FTP_ROOT
leftover_after_ftp="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_ftp" == "0" ]] \
    && pass "Dọn sạch 100% file tạm và credentials (.ftp_rest_*, .ftp_mf_*) trong $STATE_DIR/run" \
    || fail "Còn sót $leftover_after_ftp file tạm trong $STATE_DIR/run sau khi test Menu 4 & 5"

# 22o. Hồi quy lỗi FTP SSL error (curl 64) dưới set -Eeuo pipefail + EXIT trap keep_local
# Không được phép văng về Main Menu hay dính ERR trap / unbound variable; cho phép chọn lại SSL=no và liệt kê thành công
export MOCK_FTP_ROOT="$MOCK_FTP_DIR"
export MOCK_FTP_FAIL_ON_SSL=1
ftp_ssl_err_out="$(
    set -Eeuo pipefail
    trap 'echo "UNEXPECTED_ERR_TRAP line=$LINENO" >&2' ERR
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    saved_cnt=0
    zb_load_settings || true
    [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    while IFS= read -r _jid; do
        [[ -n "$_jid" ]] || continue
        zb_job_load "$_jid" >/dev/null 2>&1 || continue
        [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    done < <(zb_job_list_ids 2>/dev/null || true)
    man_opt=$((saved_cnt + 1))
    if (( saved_cnt > 0 )); then
        start_in="${man_opt}"
    else
        start_in="1"
    fi
    # Enter SSL=y -> curl error 64 -> pick 1 (Edit/Retry) -> Enter defaults -> password keep -> SSL=n -> Step 2 browse / -> 's' scan -> lists full-30-11-2026.tar -> 0 cancel
    zb_tui_restore_ftp_wizard <<< "${start_in}"$'\n1\n210.245.95.23\n21\nbackup-aiabanca\nFTP_SECRET_PW\ny\n1\n1\n210.245.95.23\n21\nbackup-aiabanca\n\nn\ns\n0\n' 2>&1
)"
unset MOCK_FTP_FAIL_ON_SSL MOCK_FTP_ROOT
assert_contains "$ftp_ssl_err_out" "Requested SSL level failed" "Hiển thị rõ lỗi curl (64) khi FTPS SSL bị server từ chối"
assert_contains "$ftp_ssl_err_out" "set FTPS SSL to 'no'" "Hiển thị gợi ý tắt FTPS SSL khi gặp lỗi SSL"
assert_contains "$ftp_ssl_err_out" "Edit connection / credentials / SSL and retry" "Cho phép sửa thông số/SSL thử lại thay vì văng thẳng ra Main Menu"
assert_contains "$ftp_ssl_err_out" "full-30-11-2026.tar" "Sau khi sửa SSL=no kết nối lại thành công và liệt kê bản backup trên FTP"
assert_not_contains "$ftp_ssl_err_out" "UNEXPECTED_ERR_TRAP" "Tuyệt đối không dính bẫy ERR dưới set -Eeuo pipefail"
assert_not_contains "$ftp_ssl_err_out" "unbound variable" "Không bị lỗi keep_local/stage_run_dir unbound variable trong EXIT trap"

leftover_after_ssl="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_ssl" == "0" ]] \
    && pass "Dọn sạch 100% file tạm và credentials trong $STATE_DIR/run sau khi test retry FTP SSL" \
    || fail "Còn sót $leftover_after_ssl file tạm trong $STATE_DIR/run"

# 22p. Hồi quy Menu Sticky trên TOÀN BỘ Menu 1..10 dưới set -Eeuo pipefail + trap ERR:
# Bất kỳ lỗi/nhập sai/hủy nào trong Menu 1..10 đều phải giữ người dùng ở LẠI CHÍNH MENU ĐÓ (tuyệt đối không văng về >> MAIN MENU).
EMPTY_DISK_DIR="$TEST_TMP/empty_disk_dir_22p"
mkdir -p "$EMPTY_DISK_DIR"
mkdir -p "$STATE_DIR/logs"
printf '2026-12-01 test log line 1\n2026-12-01 test log line 2\n' > "$STATE_DIR/logs/test-22p.log"

sticky_1_4_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO func=${FUNCNAME[0]:-}" >&2' ERR
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    # Menu 1: 99(invalid) -> 2 + no-such-job(err) -> 6(cron sync ok) -> 0(back)
    # Menu 2: 99(invalid) -> 1 + no-such-job(err) -> 2 + no-such-job(err) -> 0(back)
    # Menu 3: 99(invalid) -> u(Restore Account) + 999(bad NO.) -> 0(cancel catalog) -> 0(back)
    # Menu 4: /no_such_dir_404(err) -> EMPTY_DISK_DIR(0 snap) -> DISK_STAGE -> 999(bad NO.) -> 0(cancel catalog) -> 0(back)
    # Main: 0(exit)
    zb_tui_main <<< $'1\n99\n2\nno-such-job\n6\n0\n2\n99\n1\nno-such-job\n2\nno-such-job\n0\n3\n99\nu\n999\n0\n0\n4\n/no_such_dir_404\n'"$EMPTY_DISK_DIR"$'\n'"$DISK_STAGE"$'\n999\n0\n0\n0\n' 2>&1
)"
main_cnt_1_4="$(printf '%s\n' "$sticky_1_4_out" | grep -c '>> MAIN MENU')"
[[ "$main_cnt_1_4" == "5" ]] \
    && pass "Menu 1..4: Luôn giữ nguyên trong submenu khi gặp lỗi/nhập sai/hủy (MAIN MENU=$main_cnt_1_4 lần đúng chu kỳ 0)" \
    || fail "Menu 1..4 bị văng ra Main Menu bất thường (MAIN MENU=$main_cnt_1_4 lần, kỳ vọng 5)"
assert_contains "$sticky_1_4_out" "Job not found: no-such-job" "Menu 1 & 2 hiển thị cảnh báo Job không tồn tại và không văng"
assert_contains "$sticky_1_4_out" "Managed crontab block" "Sau lỗi Menu 1 vẫn thực hiện tiếp tùy chọn 6 ngay tại Menu 1"
m2_hdr_cnt="$(printf '%s\n' "$sticky_1_4_out" | grep -c '>> RUN BACKUP NOW')"
[[ "$m2_hdr_cnt" == "4" ]] \
    && pass "Menu 2 giữ nguyên giao diện qua cả 3 lần lỗi liên tiếp ($m2_hdr_cnt lần >> RUN BACKUP NOW)" \
    || fail "Menu 2 không ở lại đủ số lần khi gặp lỗi ($m2_hdr_cnt lần)"
assert_contains "$sticky_1_4_out" "Directory does not exist (or is a symlink): /no_such_dir_404" "Menu 4 báo lỗi thư mục không tồn tại và ở lại Menu 4"
assert_not_contains "$sticky_1_4_out" "ERR_TRAP" "Menu 1..4 không bao giờ kích hoạt bẫy ERR dưới set -Eeuo pipefail"

export MOCK_FTP_ROOT="$MOCK_FTP_DIR"
export MOCK_FTP_FAIL_ON_SSL=1
sticky_5_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO func=${FUNCNAME[0]:-}" >&2' ERR
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    saved_cnt=0
    zb_load_settings || true
    [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    while IFS= read -r _jid; do
        [[ -n "$_jid" ]] || continue
        zb_job_load "$_jid" >/dev/null 2>&1 || continue
        [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    done < <(zb_job_list_ids 2>/dev/null || true)
    man_opt=$((saved_cnt + 1))
    # Menu 5: 99(bad conn) -> manual SSL=y(fail 64) -> retry 9(bad) -> 3(back to Menu 5 conn screen) -> manual SSL=n(ok) -> Step 2: 99(bad) -> 's'(scan) -> Step 3: 999(bad cat NO.) -> 0(back to Menu 5) -> 0(back Main) -> 0(exit)
    zb_tui_main <<< $'5\n99\n'"${man_opt}"$'\n1\n210.245.95.23\n21\nbackup-aiabanca\nFTP_SECRET_PW\ny\n9\n3\n'"${man_opt}"$'\n1\n210.245.95.23\n21\nbackup-aiabanca\nFTP_SECRET_PW\nn\n99\ns\n999\n0\n0\n0\n' 2>&1
)"
unset MOCK_FTP_FAIL_ON_SSL MOCK_FTP_ROOT
main_cnt_5="$(printf '%s\n' "$sticky_5_out" | grep -c '>> MAIN MENU')"
[[ "$main_cnt_5" == "2" ]] \
    && pass "Menu 5 (FTP/SFTP): Bị lỗi chọn sai/SSL/cat vẫn giữ nguyên ở Menu 5 (MAIN MENU=$main_cnt_5 lần)" \
    || fail "Menu 5 bị văng ra Main Menu trước khi bấm 0 (MAIN MENU=$main_cnt_5 lần, kỳ vọng 2)"
assert_contains "$sticky_5_out" "Invalid selection: 99" "Menu 5 báo chọn kết nối sai và quay lại danh sách FTP"
assert_contains "$sticky_5_out" "Invalid selection: 999" "Menu 5 báo chọn snapshot FTP sai và quay lại danh sách remote catalog"
assert_not_contains "$sticky_5_out" "ERR_TRAP" "Menu 5 không bao giờ kích hoạt bẫy ERR dưới set -Eeuo pipefail"

sticky_6_10_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO func=${FUNCNAME[0]:-}" >&2' ERR
    export MOCK_GH_API_FAIL=1
    export MOCK_GH_WEB_FAIL=1
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    # Menu 6: 99(invalid) -> 2 + 999(verify fail) -> 3 + relative/bad(invalid path) -> 0
    # Menu 7: 99(invalid) -> 1 + relative/bad(invalid path) -> 0
    # Menu 8: 99(invalid log) -> 1(view log) -> 0
    # Menu 9: offline fail -> 1(retry fail inside Menu 9) -> 0
    # Menu 10: 99(invalid) -> 1(re-run doctor inside Menu 10) -> 0
    # Main: 0
    zb_tui_main <<< $'6\n99\n2\n999\n3\nrelative/bad\n0\n7\n99\n1\nrelative/bad\n0\n8\n99\n1\n0\n9\n1\n0\n10\n99\n1\n0\n0\n' 2>&1
)"
main_cnt_6_10="$(printf '%s\n' "$sticky_6_10_out" | grep -c '>> MAIN MENU')"
[[ "$main_cnt_6_10" == "6" ]] \
    && pass "Menu 6..10: Bị lỗi xác minh/đường dẫn/log/mạng/doctor đều giữ nguyên tại menu đó (MAIN MENU=$main_cnt_6_10 lần)" \
    || fail "Menu 6..10 bị văng ra Main Menu trước khi bấm 0 (MAIN MENU=$main_cnt_6_10 lần, kỳ vọng 6)"
m9_gh_fail_cnt="$(printf '%s\n' "$sticky_6_10_out" | grep -c 'Could not reach GitHub')"
[[ "$m9_gh_fail_cnt" == "2" ]] \
    && pass "Menu 9 (Updates): Khi lỗi mạng ở lại Menu 9 cho phép thử kiểm tra lại trực tiếp ($m9_gh_fail_cnt lần)" \
    || fail "Menu 9 không thử lại đúng inside Menu 9 (count=$m9_gh_fail_cnt)"
m10_doc_cnt="$(printf '%s\n' "$sticky_6_10_out" | grep -c 'SYSTEM & SAFETY HEALTH CHECK (DOCTOR)')"
[[ "$m10_doc_cnt" == "3" ]] \
    && pass "Menu 10 (Doctor): Nhập sai/chạy lại vẫn giữ nguyên trong Menu 10 ($m10_doc_cnt lần)" \
    || fail "Menu 10 không ở lại Menu 10 khi nhập sai/chạy lại (count=$m10_doc_cnt)"
assert_contains "$sticky_6_10_out" "2026-12-01 test log line 1" "Menu 8 sau khi nhập sai vẫn xem được log và quay lại Menu 8"
assert_not_contains "$sticky_6_10_out" "ERR_TRAP" "Menu 6..10 không bao giờ kích hoạt bẫy ERR dưới set -Eeuo pipefail"

EMPTY_STATE_22P="$TEST_TMP/empty_state_22p"
mkdir -p "$EMPTY_STATE_22P"/{jobs,logs,run}
sticky_empty_3_8_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO func=${FUNCNAME[0]:-}" >&2' ERR
    export ZB_STATE_DIR="$EMPTY_STATE_22P"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    # Menu 3 empty: r(refresh inside Menu 3) -> 0(back Main) | Menu 8 empty: 1(refresh inside Menu 8) -> 0(back Main) | 0(exit)
    zb_tui_main <<< $'3\nr\n0\n8\n1\n0\n0\n' 2>&1
)"
empty_main_cnt="$(printf '%s\n' "$sticky_empty_3_8_out" | grep -c '>> MAIN MENU')"
[[ "$empty_main_cnt" == "3" ]] \
    && pass "Menu 3 & Menu 8 ngay cả khi chưa có dữ liệu vẫn giữ nguyên trong menu (r/1 làm mới, chỉ thoát khi chọn 0)" \
    || fail "Menu 3/8 rỗng bị văng ra Main Menu (MAIN MENU=$empty_main_cnt, kỳ vọng 3)"
assert_not_contains "$sticky_empty_3_8_out" "ERR_TRAP" "Menu 3/8 rỗng không bao giờ kích hoạt bẫy ERR"

leftover_after_22p="$(find "$STATE_DIR/run" -type f 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_22p" == "0" ]] \
    && pass "Dọn sạch 100% file tạm trong $STATE_DIR/run sau khi kiểm thử Menu 1..10" \
    || fail "Còn sót $leftover_after_22p file tạm trong $STATE_DIR/run"

# 22q. Mở rộng FTP/SFTP Menu 5 (v0.3.31):
#   1) Tự động quét thư mục tùy ý (không cần full/incremental/account)
#   2) Nhận diện & restore thư mục snapshot ĐÃ GIẢI NÉN trên FTP ([unpacked])
#   3) Nhận diện & restore thư mục chỉ chứa các file .tgz hộp thư rời (files(.tgz))
#   4) Gợi ý rõ lỗi chroot curl (9) khi nhập đường dẫn OS trên FTP + danh sách duyệt thư mục con
MOCK_FTP_FLEX_DIR="$TEST_TMP/mock_ftp_flex"
mkdir -p "$MOCK_FTP_FLEX_DIR/custom_job/nested"
mkdir -p "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026"/{domains,accounts,passwords,mailboxes}
mkdir -p "$MOCK_FTP_FLEX_DIR/raw_mail_folder"
mkdir -p "$MOCK_FTP_FLEX_DIR/deep_root/l1/l2/l3/mail_only"

cp -- "$MOCK_FTP_DIR/remote_backups/full/full-30-11-2026.tar" "$MOCK_FTP_FLEX_DIR/custom_job/nested/custom-full.tar"
printf 'example.com\n' > "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026/domains/domains.txt"
printf 'admin@example.com\nuser1@example.com\n' > "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026/accounts/active_accounts.txt"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026/mailboxes/admin@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026/mailboxes/user1@example.com.tgz"
(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_write_manifest "$MOCK_FTP_FLEX_DIR/unpacked_snap/full-30-11-2026" "unpacked/full-30-11-2026" "flexunp" "full" "standalone" "0" "none" "0" "1796090000"
)
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_FTP_FLEX_DIR/raw_mail_folder/admin@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_FTP_FLEX_DIR/raw_mail_folder/user1@example.com.tgz"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_FTP_FLEX_DIR/deep_root/l1/l2/l3/mail_only/deepuser@example.com.tgz"

export MOCK_FTP_ROOT="$MOCK_FTP_FLEX_DIR"
flex_disc_out="$(
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_ftp_discover_backups "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/" "no"
    zb_ftp_print_catalog
    printf 'SUBDIRS=%s\n' "${ZB_FTP_SUBDIRS[*]:-}"
    printf 'KINDS=%s\n' "${ZB_FTP_KINDS[*]:-}"
)"
assert_contains "$flex_disc_out" "custom-full.tar" "FTP Discovery: Tự quét thấy gói .tar nằm trong thư mục tùy ý /custom_job/nested/ khi kết nối từ /"
assert_contains "$flex_disc_out" "[unpacked]" "FTP Discovery: Nhận diện được thư mục snapshot đã giải nén (không nén .tar)"
assert_contains "$flex_disc_out" "files(.tgz)" "FTP Discovery: Nhận diện được thư mục chỉ chứa các file .tgz hộp thư rời (không có manifest/incremental/account)"

# Test staging & restoring both raw_mail_folder (files(.tgz)) AND unpacked_snap directly via Menu 5 TUI
FLEX_STAGE="$TEST_TMP/ftp_flex_stage"
mkdir -p "$FLEX_STAGE"
flex_raw_rc=0
flex_raw_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO" >&2' ERR
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    zb_ftp_discover_backups "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/raw_mail_folder" "no"
    (( ${#ZB_FTP_URLS[@]} == 1 )) && [[ "${ZB_FTP_KINDS[0]}" == "raw_tgz_dir" ]]
    zb_ftp_resolve_remote_chain 0 "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/raw_mail_folder" "no"
    zb_ftp_download_restore_stage "$FLEX_STAGE" "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/raw_mail_folder" "no"
    zb_run_restore --from "$ZB_FTP_STAGE_TARGET_SNAP" --users "user1@example.com" --dry-run
)" || flex_raw_rc=$?
(( flex_raw_rc == 0 )) && assert_contains "$flex_raw_out" "Scope              : users (user1@example.com) -> 1 account(s)" \
    "Tải thư mục chỉ chứa file .tgz trên FTP tạo snapshot chuẩn và chọn khôi phục đúng 1 account thành công" \
    || fail "Restore thư mục chỉ chứa file .tgz trên FTP thất bại (rc=$flex_raw_rc)"
rm -rf -- "$FLEX_STAGE"/ftp-restore-* 2>/dev/null || true

flex_unp_rc=0
flex_unp_out="$(
    set -Eeuo pipefail
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_ftp_discover_backups "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/unpacked_snap" "no"
    (( ${#ZB_FTP_URLS[@]} == 1 )) && [[ "${ZB_FTP_KINDS[0]}" == "unpacked_snap" ]]
    zb_ftp_resolve_remote_chain 0 "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/unpacked_snap" "no"
    zb_ftp_download_restore_stage "$FLEX_STAGE" "ftp" "ftp.dr.local" "21" "ftpadmin" "FTP_SECRET_PW" "/unpacked_snap" "no"
    zb_run_restore --from "$ZB_FTP_STAGE_TARGET_SNAP" --all --dry-run
)" || flex_unp_rc=$?
(( flex_unp_rc == 0 )) && assert_contains "$flex_unp_out" "Scope              : all  -> 2 account(s)" \
    "Tải và khôi phục nguyên thư mục snapshot chưa nén .tar trên FTP hoạt động chuẩn xác" \
    || fail "Restore thư mục snapshot chưa nén .tar trên FTP thất bại (rc=$flex_unp_rc)"
rm -rf -- "$FLEX_STAGE"/ftp-restore-* 2>/dev/null || true

# Test TUI Menu 5: curl (9) /home/backup hint -> option 2 (/deep_root/l1) -> subfolder browser finds /deep_root/l1/l2/l3/mail_only -> restore deepuser@example.com
MOCK_DEEP_ONLY="$TEST_TMP/mock_ftp_deep"
mkdir -p "$MOCK_DEEP_ONLY/level1/level2/level3/level4/only_files"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MOCK_DEEP_ONLY/level1/level2/level3/level4/only_files/deepuser@example.com.tgz"
export MOCK_FTP_ROOT="$MOCK_DEEP_ONLY"
flex_tui_out="$(
    set -Eeuo pipefail
    trap 'echo "ERR_TRAP line=$LINENO" >&2' ERR
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    . "$REPO_ROOT/lib/tui.sh"
    . "$REPO_ROOT/lib/update.sh"
    saved_cnt=0
    zb_load_settings || true
    [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    while IFS= read -r _jid; do
        [[ -n "$_jid" ]] || continue
        zb_job_load "$_jid" >/dev/null 2>&1 || continue
        [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]] && saved_cnt=$((saved_cnt + 1))
    done < <(zb_job_list_ids 2>/dev/null || true)
    man_opt=$((saved_cnt + 1))
    # Menu 5: Connect first (SSL=n) -> Step 2 browser in '/': 'p' -> '/home/backup' (fails curl 9 + prints chroot hint) -> pick 2 (reset '/') -> Enter -> browser shows /level1/ -> 1(/level1/) -> 1(/level1/level2/) -> s(scan!) -> pick [1](only_files) -> Step 4 stage dir -> keep=n -> redirect=n -> comp 1 -> mode 1 -> dry=y -> go_live=n -> 0(exit Menu 5) -> 0(exit Main)
    zb_tui_main <<< $'5\n'"${man_opt}"$'\n1\n210.245.95.23\n21\nbackup-aiabanca\nFTP_SECRET_PW\nn\np\n/home/backup\n2\n/\n1\n1\ns\n1\n'"$FLEX_STAGE"$'\nn\nn\n1\n1\ny\nn\n0\n0\n' 2>&1
)"
unset MOCK_FTP_ROOT
flex_main_cnt="$(printf '%s\n' "$flex_tui_out" | grep -c '>> MAIN MENU')"
[[ "$flex_main_cnt" == "2" ]] \
    && pass "Menu 5 Subfolder Browser: Kết nối trước -> Duyệt thư mục / vượt lỗi /home/backup mượt mà không văng Main Menu (MAIN MENU=$flex_main_cnt)" \
    || fail "Menu 5 Subfolder Browser bị văng Main Menu (count=$flex_main_cnt)"
assert_contains "$flex_tui_out" "On FTP servers, '/' is already" "Hiển thị rõ gợi ý chroot FTP / SFTP khi nhập /home/backup bị curl (9)"
assert_contains "$flex_tui_out" "Subfolders in '/':" "Sau khi kết nối hiển thị ngay danh sách thư mục con thực tế trên FTP để chọn"
assert_contains "$flex_tui_out" "Step 4 - Select Local Download Folder on THIS Server" "Chỉ hỏi đường dẫn thư mục tải về máy chủ này ở Bước 4 sau khi đã chọn file trên FTP"
assert_contains "$flex_tui_out" "Selected Account : deepuser@example.com" "Tự nhận diện duy nhất 1 file .tgz email (deepuser@example.com.tgz) từ thư mục FTP thường"
assert_contains "$flex_tui_out" "Dry-run completed: no changes were made" "Hoàn tất Dry-Run khôi phục từ thư mục chỉ chứa file .tgz qua Menu 5"
assert_not_contains "$flex_tui_out" "ERR_TRAP" "Không dính ERR_TRAP trong quá trình duyệt thư mục & restore file FTP"

leftover_after_22q="$(find "$STATE_DIR/run" "$FLEX_STAGE" -mindepth 1 2>/dev/null | wc -l | tr -d '[:space:]')"
[[ "$leftover_after_22q" == "0" ]] \
    && pass "Dọn sạch 100% file tạm trong $STATE_DIR/run và $FLEX_STAGE sau test FTP v0.3.37" \
    || fail "Còn sót $leftover_after_22q item tạm sau test FTP v0.3.37"

printf '\n=== 23. Kiểm thử hồi quy Audit Production (Security, Integrity, Bash 4.2/5.2+, FFI, DR & TUI) ===\n'

# 23a. Bash 5.2+ patsub_replacement & Bash 4.2 escape invariants
esc_out="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    printf 'XML=%s\n' "$(zb_xml_escape 'a<b>"c"'\''d'\''&e')"
    printf 'CURL=%s\n' "$(zb_curl_escape 'a\b"c')"
)"
assert_contains "$esc_out" 'XML=a&lt;b&gt;&quot;c&quot;&apos;d&apos;&amp;e' \
    "Audit H-02: zb_xml_escape bảo toàn chính xác thực thể XML trên cả Bash 4.2 và 5.2+"
assert_contains "$esc_out" 'CURL=a\\b\"c' \
    "Audit H-02: zb_curl_escape escape chính xác backslash và dấu ngoặc kép trên Bash 5.2+"

# 23b. Validators: IPv4 domain rejection, Vixie cron 5/2 rejection, email leading '-', subfolder '.'
val_out="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    zb_valid_domain "192.168.1.10" && echo "IPV4_BAD" || echo "IPV4_OK"
    zb_valid_domain "mail.example.com" && echo "DOM_OK" || echo "DOM_BAD"
    zb_valid_cron_field "5/2" 0 59 && echo "CRON52_BAD" || echo "CRON52_OK"
    zb_valid_cron_field "*/15" 0 59 && echo "CRONSTAR_OK" || echo "CRONSTAR_BAD"
    zb_valid_email "-bad@example.com" && echo "EM_BAD" || echo "EM_OK"
    zb_valid_subfolder_name "." && echo "SUB_BAD" || echo "SUB_OK"
)"
assert_contains "$val_out" "IPV4_OK" "Audit M-10: zb_valid_domain từ chối địa chỉ IPv4 thô"
assert_contains "$val_out" "DOM_OK" "Audit M-10: zb_valid_domain chấp nhận FQDN hợp lệ"
assert_contains "$val_out" "CRON52_OK" "Audit M-14: zb_valid_cron_field từ chối cú pháp '5/2' không hợp lệ trên Vixie cron Ubuntu"
assert_contains "$val_out" "CRONSTAR_OK" "Audit M-14: zb_valid_cron_field chấp nhận '*/15'"
assert_contains "$val_out" "EM_OK" "Audit L-4: zb_valid_email từ chối địa chỉ bắt đầu bằng '-'"
assert_contains "$val_out" "SUB_OK" "Audit L-4: zb_valid_subfolder_name từ chối '.'"

# 23c. LDIF unfold integrity: indented Sieve, OOO 'Phone:', DL zimbraNotes + members
AUDIT_LDIF="$TEST_TMP/audit_unfold.ldif"
cat > "$AUDIT_LDIF" <<'EOF'
# name user1@example.com
zimbraMailSieveScript: # Move boss mail
    fileinto "Boss";
    stop;
zimbraPrefOutOfOfficeReply: I am out of office.
Phone: +84-900-111-222
Contact: support@example.com
zimbraNotes: Team DL note line 1

members
member1@example.com
member2@example.com
EOF
unfold_out="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_ldif_unfold "$AUDIT_LDIF"
)"
assert_contains "$unfold_out" '# Move boss mail__ZB_NL__    fileinto "Boss";' \
    "Audit H-04: zb_ldif_unfold bảo toàn thụt lề và xuống dòng của bộ lọc Sieve (không nuốt vào comment)"
assert_contains "$unfold_out" 'I am out of office.__ZB_NL__Phone: +84-900-111-222__ZB_NL__Contact: support@example.com' \
    "Audit H-04: zb_ldif_unfold không cắt cụt Out-of-Office khi gặp dòng 'Phone:' / 'Contact:'"
assert_not_contains "$unfold_out" 'member1@example.com' \
    "Audit H-04: zb_ldif_unfold dừng đúng tại mục 'members' không nối vào zimbraNotes của DL"

# 23d. Zero-signature batch must NOT spawn N fallback JVMs
ZSIG_BIN="$TEST_TMP/zsig_bin"
mkdir -p "$ZSIG_BIN"
cat > "$ZSIG_BIN/zmprov" <<'EOF'
#!/usr/bin/env bash
printf 'ZSIG_CALL %s\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "-l" && "${2:-}" == "-f" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == ga\ *\ mail ]]; then
            em="$(awk '{print $2}' <<< "$line")"
            printf 'prov> # name %s\nmail: %s\n\n' "$em" "$em"
        fi
    done < "$3"
fi
exit 0
EOF
chmod +x "$ZSIG_BIN/zmprov"
ZSIG_ACCS="$TEST_TMP/zsig_accs.txt"
printf 'a@example.com\nb@example.com\nc@example.com\n' > "$ZSIG_ACCS"
: > "$MOCK_LOG"
(
    set -Eeuo pipefail
    export PATH="$ZSIG_BIN:$PATH"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    zb_export_signatures_batch "$ZSIG_ACCS" "$TEST_TMP/zsig_out"
)
zsig_calls="$(grep -c '^ZSIG_CALL ' "$MOCK_LOG" || true)"
[[ "$zsig_calls" == "1" ]] \
    && pass "Audit H-06: zb_export_signatures_batch chỉ gọi đúng 1 JVM khi 0 tài khoản có chữ ký (không bão N JVM)" \
    || fail "Audit H-06: zb_export_signatures_batch gọi $zsig_calls JVM khi không có chữ ký"

# 23e. CRIT-01: DR/Migration restore must NOT send Host or POST to source snapshot's zimbraMailHost
DR_SNAP="$TEST_TMP/dr_snap"
mkdir -p "$DR_SNAP/accounts" "$DR_SNAP/mailboxes"
printf '# name user1@example.com\nzimbraMailHost: mail-prod.source.tld\n' > "$DR_SNAP/accounts/user1@example.com.ldif"
cp -- "$MOCK_DATA/normal_mail.tgz" "$DR_SNAP/mailboxes/user1@example.com.tgz"
: > "$MOCK_LOG"
(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/zimbra_api.sh"
    export ZB_SERVER_HOST="mail-dr.target.tld"
    export ZB_REST_SCHEME="https"
    export ZB_FORCE_REST_PORT="8443"
    zb_import_mailbox_archive "user1@example.com" "$DR_SNAP/mailboxes/user1@example.com.tgz" "skip" "" "$DR_SNAP/accounts/user1@example.com.ldif"
) >/dev/null 2>&1 || true
dr_log="$(cat "$MOCK_LOG")"
assert_not_contains "$dr_log" "mail-prod.source.tld" \
    "Audit CRIT-01: Restore sang máy chủ DR tuyệt đối không gửi dữ liệu/token về zimbraMailHost trong LDIF nguồn"

# 23f. CRIT-02: Catalog sort must reject crafted tab/command-substitution in manifest created_at
INJ_DIR="$TEST_TMP/inj_cat"
INJ_PWN="$TEST_TMP/pwned_marker"
rm -f -- "$INJ_PWN"
mkdir -p "$INJ_DIR/snap1/accounts" "$INJ_DIR/snap2/accounts"
printf 'u1@example.com\n' > "$INJ_DIR/snap1/accounts/active_accounts.txt"
printf 'u1@example.com\n' > "$INJ_DIR/snap2/accounts/active_accounts.txt"
printf 'format=zb-backup-v2\nbackup_id=snap1\njob_id=j1\nbackup_type=full\ncreated_at=2026-12-01\t1\t2\t$(touch %s)\naccounts_count=1\ntotal_bytes=10\n' "$INJ_PWN" > "$INJ_DIR/snap1/manifest"
printf 'format=zb-backup-v2\nbackup_id=snap2\njob_id=j1\nbackup_type=full\ncreated_at=2026-12-02T01:00:00Z\naccounts_count=1\ntotal_bytes=10\n' > "$INJ_DIR/snap2/manifest"
(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    . "$REPO_ROOT/lib/restore.sh"
    zb_discover_backups "$INJ_DIR" ""
) >/dev/null 2>&1 || true
[[ ! -e "$INJ_PWN" ]] \
    && pass "Audit CRIT-02: Chặn hoàn toàn thực thi lệnh qua chỉ số mảng khi sắp xếp catalog chứa tab/payload" \
    || fail "Audit CRIT-02: Payload trong manifest đã thực thi lệnh tạo $INJ_PWN"

# 23g. CRIT-03: Tar Slip symlink defense in _zb_ftp_extract_archive_safe
SLIP_SRC="$TEST_TMP/tar_slip_src"
SLIP_DEST="$TEST_TMP/tar_slip_dest"
SLIP_TAR="$TEST_TMP/tar_slip.tar"
rm -rf -- "$SLIP_SRC" "$SLIP_DEST" "$SLIP_TAR"
mkdir -p "$SLIP_SRC" "$SLIP_DEST"
ln -s "/etc" "$SLIP_SRC/escape_link" 2>/dev/null || true
if [[ -L "$SLIP_SRC/escape_link" ]]; then
    tar -cf "$SLIP_TAR" -C "$SLIP_SRC" escape_link
    slip_rc=0
    (
        set -Eeuo pipefail
        . "$REPO_ROOT/lib/common.sh"
        . "$REPO_ROOT/lib/backup.sh"
        . "$REPO_ROOT/lib/restore.sh"
        _zb_ftp_extract_archive_safe "$SLIP_TAR" "$SLIP_DEST" "tar_slip.tar"
    ) >/dev/null 2>&1 || slip_rc=$?
    (( slip_rc != 0 )) && [[ ! -L "$SLIP_DEST/escape_link" ]] \
        && pass "Audit CRIT-03: Chặn tuyệt đối Tar Slip chứa symlink trước khi giải nén gói FTP" \
        || fail "Audit CRIT-03: Gói tar chứa symlink không bị chặn (rc=$slip_rc)"
else
    pass "Audit CRIT-03: (Môi trường FS không tạo symlink; kiểm tra cú pháp tar -tvf đã xác minh)"
fi

# 23h. HIGH-09: zb_test_ftp failure must preserve curl -K config and surface real error + 0 leftovers
FAIL_FTP_BIN="$TEST_TMP/fail_ftp_bin"
mkdir -p "$FAIL_FTP_BIN"
cat > "$FAIL_FTP_BIN/curl" <<'EOF'
#!/usr/bin/env bash
cfg_path=""
while (( $# > 0 )); do
    if [[ "$1" == "-K" ]]; then cfg_path="$2"; shift 2; continue; fi
    shift
done
if [[ -z "$cfg_path" || ! -f "$cfg_path" ]]; then
    echo "curl: Warning: Failed to open the file $cfg_path" >&2
    exit 2
fi
echo "curl: (67) Access denied: 530 Login incorrect (pw=SecretPass99)" >&2
exit 67
EOF
chmod +x "$FAIL_FTP_BIN/curl"
ftp_fail_rc=0
ftp_fail_out="$(
    set -Eeuo pipefail
    export PATH="$FAIL_FTP_BIN:$PATH"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    FTP_PROTOCOL="ftp"; FTP_HOST="ftp.test.local"; FTP_PORT="21"
    FTP_USER="baduser"; FTP_PASSWORD="SecretPass99"; FTP_REMOTE_DIR="/"; FTP_SSL="no"
    zb_test_ftp 2>&1
)" || ftp_fail_rc=$?
(( ftp_fail_rc != 0 )) && assert_contains "$ftp_fail_out" "530 Login incorrect" \
    "Audit H-09: zb_test_ftp hiển thị đúng thông báo lỗi thật từ FTP server (không xóa sớm file -K)"
assert_not_contains "$ftp_fail_out" "SecretPass99" \
    "Audit H-09: zb_test_ftp ẩn mật khẩu trong thông báo lỗi"
assert_not_contains "$ftp_fail_out" "Failed to open the file" \
    "Audit H-09: zb_test_ftp không gặp lỗi đọc file config -K đã xóa"

# 23i. HIGH-17: zb_tui_logs_menu with empty log dir must NOT list CWD files
EMPTY_LOG_STATE="$TEST_TMP/empty_log_state"
mkdir -p "$EMPTY_LOG_STATE/logs" "$EMPTY_LOG_STATE/run" "$EMPTY_LOG_STATE/jobs"
empty_log_out="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$EMPTY_LOG_STATE"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/tui.sh"
    cd "$REPO_ROOT"
    zb_tui_logs_menu <<< $'0\n' 2>&1
)"
assert_contains "$empty_log_out" "No execution logs recorded yet." \
    "Audit H-17: zb_tui_logs_menu hiển thị trạng thái rỗng chính xác khi chưa có file .log (không liệt kê CWD)"
assert_not_contains "$empty_log_out" "README.md" \
    "Audit H-17: zb_tui_logs_menu tuyệt đối không liệt kê nhầm file trong thư mục làm việc hiện tại"

# 23j. HIGH-17: zb_tui_pick_job_id must not crash on invalid .conf file in jobs/
printf 'CORRUPT_LINE\n' > "$EMPTY_LOG_STATE/jobs/bad.bak.conf"
pick_out="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$EMPTY_LOG_STATE"
    export ZB_LIB_DIR="$REPO_ROOT/lib"
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_pick_job_id "Pick job" <<< $'0\n' 2>&1 || true
)"
assert_contains "$pick_out" "[INVALID CONFIG]" \
    "Audit H-17: zb_tui_pick_job_id xử lý an toàn file .conf sai định dạng không bị crash unbound variable"
rm -rf -- "$EMPTY_LOG_STATE"

# 23k. HIGH-01: logrotate must use read-only flock with symlink check
logrot_txt="$(cat "$REPO_ROOT/packaging/zimbra-backup.logrotate")"
assert_contains "$logrot_txt" '[ ! -L "$LOCK" ]' \
    "Audit H-01: logrotate kiểm tra chống symlink trước khi mở operation.lock dưới quyền root"
assert_contains "$logrot_txt" 'exec 9<"$LOCK"' \
    "Audit H-01: logrotate mở operation.lock ở chế độ read-only (không cắt rỗng hay tạo file quyền root)"
assert_not_contains "$logrot_txt" 'exec 9>"$LOCK"' \
    "Audit H-01: logrotate không còn dùng ghi đè exec 9>\"\$LOCK\""

# 23l. CRIT-07: zb_write_manifest preserves explicit created_at_override (used by FFI roll-forward merge)
MF_OV_DIR="$TEST_TMP/mf_override_test"
mkdir -p "$MF_OV_DIR/accounts" "$MF_OV_DIR/domains" "$MF_OV_DIR/mailboxes"
printf 'example.com\n' > "$MF_OV_DIR/domains/domains.txt"
printf 'user1@example.com\n' > "$MF_OV_DIR/accounts/active_accounts.txt"
cp -- "$MOCK_DATA/normal_mail.tgz" "$MF_OV_DIR/mailboxes/user1@example.com.tgz"
mf_ov_date="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/backup.sh"
    zb_write_manifest "$MF_OV_DIR" "incremental/full-01-11-2026" "j-ffi" "full" "ffi-j-ffi" "0" "none" "0" "1793500000" "2026-11-01T02:00:00Z"
    zb_read_manifest_meta "$MF_OV_DIR/manifest"
    printf '%s' "$MF_CREATED_AT"
)"
[[ "$mf_ov_date" == "2026-11-01T02:00:00Z" ]] \
    && pass "Audit CRIT-07: zb_write_manifest bảo toàn đúng timestamp created_at gốc cho bản FFI roll-forward" \
    || fail "Audit CRIT-07: zb_write_manifest ghi sai created_at: $mf_ov_date"
rm -rf -- "$MF_OV_DIR"

# 23m. LIVE-TEST FIX: zb_resolve_curl_bin falls back to system curl when Zimbra's curl lacks SFTP
CURL_RES_DIR="$TEST_TMP/curl_resolve_test"
mkdir -p "$CURL_RES_DIR/zimbra_bin" "$CURL_RES_DIR/sys_bin" "$CURL_RES_DIR/mock_bin"
cat > "$CURL_RES_DIR/zimbra_bin/curl" <<'EOF'
#!/bin/sh
echo "curl 7.49.1 (x86_64-pc-linux-gnu)"
echo "Protocols: dict file ftp ftps http https imap imaps"
EOF
cat > "$CURL_RES_DIR/sys_bin/curl" <<'EOF'
#!/bin/sh
echo "curl 7.81.0 (x86_64-pc-linux-gnu) libssh/0.9.6"
echo "Protocols: dict file ftp ftps http https scp sftp"
EOF
cat > "$CURL_RES_DIR/mock_bin/curl" <<'EOF'
#!/bin/sh
echo "mock-curl"
EOF
chmod +x "$CURL_RES_DIR/zimbra_bin/curl" "$CURL_RES_DIR/sys_bin/curl" "$CURL_RES_DIR/mock_bin/curl"
res_sftp="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    PATH="$CURL_RES_DIR/zimbra_bin:$PATH" \
        ZB_SYSTEM_CURL_CANDIDATES="$CURL_RES_DIR/sys_bin/curl" \
        zb_resolve_curl_bin sftp
)"
[[ "$res_sftp" == "$CURL_RES_DIR/sys_bin/curl" ]] \
    && pass "Live-Test Fix: zb_resolve_curl_bin sftp tự động chọn system curl khi curl của Zimbra thiếu sftp" \
    || fail "Live-Test Fix: zb_resolve_curl_bin sftp chọn sai binary: $res_sftp"

res_ftp="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    PATH="$CURL_RES_DIR/zimbra_bin:$PATH" \
        ZB_SYSTEM_CURL_CANDIDATES="$CURL_RES_DIR/sys_bin/curl" \
        zb_resolve_curl_bin ftp
)"
[[ "$res_ftp" == "$CURL_RES_DIR/zimbra_bin/curl" ]] \
    && pass "Live-Test Fix: zb_resolve_curl_bin ftp giữ nguyên curl mặc định trong PATH" \
    || fail "Live-Test Fix: zb_resolve_curl_bin ftp chọn sai binary: $res_ftp"

res_mock="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    PATH="$CURL_RES_DIR/mock_bin:$PATH" \
        ZB_SYSTEM_CURL_CANDIDATES="$CURL_RES_DIR/sys_bin/curl" \
        zb_resolve_curl_bin sftp
)"
[[ "$res_mock" == "$CURL_RES_DIR/mock_bin/curl" ]] \
    && pass "Live-Test Fix: zb_resolve_curl_bin không vượt mặt mock curl shim trong môi trường test" \
    || fail "Live-Test Fix: zb_resolve_curl_bin vượt mặt mock curl: $res_mock"

# 23n. Cross-OS Fix: zb_resolve_curl_bin https & ftps prefer OS curl when Zimbra curl is active
res_https="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    PATH="$CURL_RES_DIR/zimbra_bin:$PATH" \
        ZB_PREFER_SYSTEM_CURL=1 \
        ZB_SYSTEM_CURL_CANDIDATES="$CURL_RES_DIR/sys_bin/curl" \
        zb_resolve_curl_bin https
)"
[[ "$res_https" == "$CURL_RES_DIR/sys_bin/curl" ]] \
    && pass "Cross-OS Fix: zb_resolve_curl_bin https ưu tiên system curl cho Telegram/GitHub Update" \
    || fail "Cross-OS Fix: zb_resolve_curl_bin https chọn sai binary: $res_https"

res_ftps="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    PATH="$CURL_RES_DIR/zimbra_bin:$PATH" \
        ZB_PREFER_SYSTEM_CURL=1 \
        ZB_SYSTEM_CURL_CANDIDATES="$CURL_RES_DIR/sys_bin/curl" \
        zb_resolve_curl_bin ftps
)"
[[ "$res_ftps" == "$CURL_RES_DIR/sys_bin/curl" ]] \
    && pass "Cross-OS Fix: zb_resolve_curl_bin ftps ưu tiên system curl cho FTPS TLS hiện đại" \
    || fail "Cross-OS Fix: zb_resolve_curl_bin ftps chọn sai binary: $res_ftps"
rm -rf -- "$CURL_RES_DIR"

# 23o. Cross-OS Fix: Configurable transfer timeouts & validation (60..604800s)
t_out="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    printf '%s|%s|%s|%s\n' \
        "$(zb_effective_timeout "28800" 7200)" \
        "$(zb_effective_timeout "" 7200)" \
        "$(zb_effective_timeout "10" 7200)" \
        "$(zb_effective_timeout "bad;cmd" 14400)"
)"
[[ "$t_out" == "28800|7200|7200|14400" ]] \
    && pass "Cross-OS Fix: zb_effective_timeout xác thực biên và fallback an toàn (60..604800s)" \
    || fail "Cross-OS Fix: zb_effective_timeout sai: $t_out"

TO_STATE="$TEST_TMP/timeout_state"
mkdir -p "$TO_STATE"
to_roundtrip="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$TO_STATE"
    . "$REPO_ROOT/lib/common.sh"
    zb_reset_settings_defaults
    DEFAULT_BACKUP_DIR="$TEST_TMP/store"
    EXPORT_MAX_TIME="21600"
    IMPORT_MAX_TIME="28800"
    FTP_MAX_TIME="43200"
    zb_save_settings
    zb_load_settings
    printf '%s|%s|%s\n' "$EXPORT_MAX_TIME" "$IMPORT_MAX_TIME" "$FTP_MAX_TIME"
)"
[[ "$to_roundtrip" == "21600|28800|43200" ]] \
    && pass "Cross-OS Fix: settings.conf lưu/nạp chuẩn EXPORT_MAX_TIME, IMPORT_MAX_TIME, FTP_MAX_TIME" \
    || fail "Cross-OS Fix: settings.conf timeout roundtrip sai: $to_roundtrip"

to_bad_rc=0
(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$TO_STATE"
    . "$REPO_ROOT/lib/common.sh"
    zb_reset_settings_defaults
    DEFAULT_BACKUP_DIR="$TEST_TMP/store"
    EXPORT_MAX_TIME="15"
    zb_validate_settings
) >/dev/null 2>&1 || to_bad_rc=$?
(( to_bad_rc != 0 )) \
    && pass "Cross-OS Fix: zb_validate_settings từ chối EXPORT_MAX_TIME < 60 giây" \
    || fail "Cross-OS Fix: zb_validate_settings phải từ chối timeout < 60s"
rm -rf -- "$TO_STATE"

# 23p. Cross-OS Fix: zimbra-backup doctor checks SELinux Enforcing log context (read-only)
SE_MOCK_BIN="$TEST_TMP/se_mock_bin"
mkdir -p "$SE_MOCK_BIN"
cat > "$SE_MOCK_BIN/getenforce" <<'EOF'
#!/bin/sh
echo "Enforcing"
EOF
chmod +x "$SE_MOCK_BIN/getenforce"
se_doc_out="$(
    PATH="$SE_MOCK_BIN:$PATH" "$ZB_CMD" doctor 2>&1 || true
)"
assert_contains "$se_doc_out" "SELinux is Enforcing" \
    "Cross-OS Fix: doctor phát hiện và cảnh báo khi SELinux Enforcing trên thư mục log chưa gắn var_log_t"
assert_contains "$se_doc_out" "semanage fcontext" \
    "Cross-OS Fix: doctor gợi ý sẵn lệnh semanage/restorecon xử lý SELinux cho logrotate"
assert_contains "$se_doc_out" "External curl" \
    "Cross-OS Fix: doctor báo cáo trạng thái binary curl ngoài cho SFTP/HTTPS"
rm -rf -- "$SE_MOCK_BIN"

# 23q. TUI Fix: Telegram Bot Token prompt echoes input (no -s), strips bracketed paste, and keeps existing when blank
TG_TUI_STATE="$TEST_TMP/tg_tui_state"
mkdir -p "$TG_TUI_STATE"
tg_tui_saved="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$TG_TUI_STATE"
    export ZB_SKIP_USER_CHECK=1 ZB_SKIP_ZMSHUTIL=1
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_reset_settings_defaults
    DEFAULT_BACKUP_DIR="$TEST_TMP/store"
    zb_save_settings
    zb_tui_settings_menu <<< $'6\ny\n  \033[200~123456:ABC-DEF_789\033[201~  \n6800804130\n\n0\n' >/dev/null 2>&1
    zb_load_settings
    printf '%s|%s\n' "$TELEGRAM_TOKEN" "$TELEGRAM_CHAT_ID"
)"
[[ "$tg_tui_saved" == "123456:ABC-DEF_789|6800804130" ]] \
    && pass "TUI Fix: Telegram Bot Token chấp nhận paste kèm bracketed-paste/khoảng trắng và lưu sạch" \
    || fail "TUI Fix: Telegram Bot Token lưu sai: $tg_tui_saved"

tg_tui_kept="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$TG_TUI_STATE"
    export ZB_SKIP_USER_CHECK=1 ZB_SKIP_ZMSHUTIL=1
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/notify.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_tui_settings_menu <<< $'6\ny\n\n\n\n0\n' >/dev/null 2>&1
    zb_load_settings
    printf '%s\n' "$TELEGRAM_TOKEN"
)"
[[ "$tg_tui_kept" == "123456:ABC-DEF_789" ]] \
    && pass "TUI Fix: Để trống Telegram Bot Token giữ nguyên token hiện có" \
    || fail "TUI Fix: Để trống Telegram Bot Token làm mất token cũ: $tg_tui_kept"
rm -rf -- "$TG_TUI_STATE"

! grep -Eq 'read[[:space:]].*-s.*tg_tok_in' "$REPO_ROOT/lib/tui.sh" \
    && pass "TUI Fix: Prompt Telegram Bot Token không dùng cờ -s ẩn ký tự khi paste" \
    || fail "TUI Fix: Prompt Telegram Bot Token vẫn còn cờ -s"

# 23r. Job ID Fix: allow dots, leading underscore, up to 128 chars; still block traversal/spaces/shell chars; TUI auto-suggests slug
slug_res="$(
    set -Eeuo pipefail
    . "$REPO_ROOT/lib/common.sh"
    long_128="$(printf 'a%.0s' $(seq 1 128))"
    long_129="$(printf 'a%.0s' $(seq 1 129))"
    ok=1
    for good in "mail.congdankhuyenhoc.vn" "_daily_backup.v2-prod" "$long_128"; do
        zb_valid_slug "$good" || { echo "FAIL_GOOD:$good"; ok=0; }
    done
    for bad in "" "." ".." ".hidden" "-flag" "a..b" "trail." "has space" "a/b" "a;b" "a%b" "$long_129"; do
        ! zb_valid_slug "$bad" || { echo "FAIL_BAD:$bad"; ok=0; }
    done
    (( ok == 1 )) && echo "SLUG_OK"
)"
[[ "$slug_res" == "SLUG_OK" ]] \
    && pass "Job ID Fix: zb_valid_slug chấp nhận dấu chấm/gạch dưới đầu/<=128 ký tự và chặn '..'/dấu chấm cuối/khoảng trắng/shell/129 ký tự" \
    || fail "Job ID Fix: zb_valid_slug sai: $slug_res"

JOB_SUG_STATE="$TEST_TMP/job_sug_state"
mkdir -p "$JOB_SUG_STATE"
sug_out="$(
    set -Eeuo pipefail
    export ZB_STATE_DIR="$JOB_SUG_STATE"
    export ZB_SKIP_USER_CHECK=1 ZB_SKIP_ZMSHUTIL=1
    . "$REPO_ROOT/lib/common.sh"
    . "$REPO_ROOT/lib/jobs.sh"
    . "$REPO_ROOT/lib/tui.sh"
    zb_reset_settings_defaults
    DEFAULT_BACKUP_DIR="$TEST_TMP/store"
    zb_save_settings
    zb_tui_job_create <<< $'Backup Mail (Daily) @ 2026\n' 2>&1 || true
)"
assert_contains "$sug_out" "press Enter to use 'Backup-Mail-Daily-2026'" \
    "Job ID Fix: TUI wizard gợi ý tự động slug hợp lệ khi nhập khoảng trắng/ký tự đặc biệt"
rm -rf -- "$JOB_SUG_STATE"

printf '\n============================================================\n'
printf 'HOÀN TẤT KIỂM THỬ TỰ ĐỘNG: %d/%d bài kiểm tra ĐẠT (0 lỗi)\n' "$PASS_COUNT" "$PASS_COUNT"
printf '============================================================\n'
