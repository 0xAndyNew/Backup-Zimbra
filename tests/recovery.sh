#!/usr/bin/env bash
# Fault injection on synthetic data only. No Zimbra installation or remote required.
set -Eeuo pipefail
umask 077
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d /tmp/zb_recovery.XXXXXXXX)"
trap 'rm -rf -- "$work"' EXIT
export ZB_STATE_DIR="$work/state" ZB_ZIMBRA_HOME="$work/fake" ZB_ZIMBRA_BIN="$work/fake/bin"
export ZB_SKIP_USER_CHECK=1 ZB_SKIP_ZMSHUTIL=1
for mod in common jobs zimbra_api backup restore; do . "$root/lib/$mod.sh"; done
zb_ensure_state_dirs
HOST_LABEL=fixture
user=one@example.test
other=two@example.test
mkdir "$work/empty"
tar -czf "$work/mail.tgz" -C "$work/empty" .
printf '%s\n' "$user" > "$work/one"
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
reject() {
    if "$@" >"$work/result" 2>&1; then fail "unexpected success: $*"; fi
}
snapshot() {
    local dir="$1"
    mkdir -p "$dir/accounts" "$dir/mailboxes"
    printf '%s\n' "$user" "$other" > "$dir/accounts/active_accounts.txt"
    cp "$work/mail.tgz" "$dir/mailboxes/$user.tgz"
    cp "$work/mail.tgz" "$dir/mailboxes/$other.tgz"
    shift
    zb_write_manifest "$dir" "$@"
}
a="$work/store/full-01-01-2026"
b="$work/store/full-02-01-2026"
snapshot "$a" full/a demo full standalone 0 none 0 1000
snapshot "$b" full/b demo full standalone 0 none 0 2000
zb_verify_snapshot_dir "$a"
cp "$a/manifest" "$work/saved"
(
    xargs() { return 1; }
    reject zb_write_manifest "$a" full/a demo full standalone 0 none 0 1000
)
cmp "$a/manifest" "$work/saved"
grep -v 'mailboxes/one@' "$work/saved" > "$a/manifest"
reject zb_verify_snapshot_dir "$a"
cp "$work/saved" "$a/manifest"
tail -1 "$work/saved" >> "$a/manifest"
reject zb_verify_snapshot_dir "$a"
cp "$work/saved" "$a/manifest"
echo 'PASS B: failed checksum pipeline, incomplete and duplicate records'

printf '%s\n' "$user" > "$b/accounts/failed_accounts.txt"
rm -- "$b/mailboxes/$user.tgz"
zb_write_manifest "$b" full/b demo full standalone 0 none 0 2000
for keep in 1 2; do
    for phase in before after; do
        zb_prune_job_storage "$work/store" full "$keep" "$phase" demo || :
        [[ -f "$a/manifest" ]] || fail "last full lost"
    done
done
(
    cp -a "$work/store" "$work/retention"
    latest="$work/retention/full-05-01-2026"
    oldest="$work/retention/${a##*/}"
    snapshot "$latest" full/latest demo full standalone 0 none 0 4000
    zb_prune_job_storage "$work/retention" full 2 after demo
    [[ -s "$oldest/manifest" && -s "$latest/manifest" ]] || fail "partial snapshot counted toward keep"
    ZB_FFI_LAST_FINAL_DIR="$oldest"
    reject zb_prune_job_storage "$work/retention" full 1 after demo
    [[ -s "$oldest/manifest" ]] || fail "clock rollback lost current backup"
    ZB_FFI_LAST_FINAL_DIR="$latest"
    zb_prune_job_storage "$work/retention" full 1 after demo
    [[ ! -e "$oldest" && -s "$latest/manifest" ]] || fail "valid retention blocked"
)
(
    zmprov() {
        case "$2" in
            gad) echo example.test ;;
            gd) echo '# name example.test' ;;
            gaaa|gadl) return 0 ;;
            sa|gaa) printf '%s\n' "$user" "$other" ;;
            -f) printf '# name %s\nzimbraAccountStatus: active\n' "$user"; return 1 ;;
            *) return 1 ;;
        esac
    }
    reject zb_export_metadata_stage "$work/incomplete" all ""
)
echo 'PASS A: partial exports preserve prior good snapshot'

declare -A first_full=()
reject zb_preflight_mailboxes "$work/one" "$b" "$b"
: > "$a/mailboxes/$user.empty"
reject zb_preflight_mailboxes "$work/one" "$a" "$a"
rm -- "$a/mailboxes/$user.empty"
zb_preflight_mailboxes "$work/one" "$a" "$a"
(
    zb_load_settings() { :; }
    zb_resolve_backup_selector() { ZB_SELECTED_DIR="$b"; }
    zb_require_zimbra_cli() { :; }
    zb_start_run_log() { ZB_CURRENT_LOG=mock; }
    zb_acquire_lock() { :; }
    zb_lower_process_priority() { :; }
    zb_notify() { :; }
    zb_init_restore_ldap_cache() { touch "$work/touched_live"; return 1; }
    reject zb_run_restore --from "$b" --users "$user" --only mailbox --yes
    reject zb_run_restore --from "$b" --users "$user" --only mailbox --dry-run
    [[ ! -f "$work/touched_live" ]] || fail "unsafe preflight"
    zb_run_restore --from "$b" --users "$user" --only ldap --dry-run >/dev/null
)
c="$work/chain/full-01-01-2026"
d="$work/chain/001-incremental-02-01-2026"
e="$work/chain/002-incremental-03-01-2026"
snapshot "$c" incremental/base demo full chain 0 none 0 1000
snapshot "$d" incremental/d demo incr chain 1 incremental/base 700 2000
snapshot "$e" incremental/e demo incr chain 2 incremental/d 1700 3000
printf '%s\n' "$user" > "$d/accounts/failed_accounts.txt"
reject zb_preflight_mailboxes "$work/one" "$e" "$c" "$d" "$e"
printf '%s\n' "$user" > "$e/accounts/full_accounts.txt"
zb_preflight_mailboxes "$work/one" "$e" "$c" "$d" "$e"
[[ "${first_full[$user]}" == 3 ]] || fail "wrong recovery start"
echo 'PASS C: missing data blocked before writes, confirmed full repairs a gap'

(
    zb_account_exists() { return 0; }
    zmprov() { printf '# name %s\nzimbraAccountStatus: maintenance\n' "$user"; }
    reject zb_check_destination_states "$work/one" "$a" '' mailbox 0 0
    zb_check_destination_states "$work/one" "$a" '' mailbox 1 0
    grep -Fxq "$user" "$ZB_RUN_DIR/status.inactive" || fail "inactive destination was not queued"
    zmprov() { printf '# name %s\nzimbraAccountStatus: active\n' "$user"; }
    zb_check_destination_states "$work/one" "$a" '' mailbox 0 0
    [[ ! -s "$ZB_RUN_DIR/status.inactive" ]] || fail "active user unnecessarily queued for change"
    journal="$ZB_STATE_DIR/status-recovery.test"
    printf '%s\tmaintenance\n' "$user" > "$journal"
    zb_read_account_status() { echo active; }
    zb_zmprov_write() { return 1; }
    reject zb_finish_status_changes "$journal"
    [[ -s "$journal" ]] || fail "lost recovery journal"
    zb_zmprov_write() { return 0; }
    reject zb_finish_status_changes "$journal"
    zb_read_account_status() { echo maintenance; }
    zb_finish_status_changes "$journal"
    [[ ! -e "$journal" ]] || fail "resolved journal left behind"
)
echo 'PASS D: inactive destination, write failure, stale read-back, exactly-once cleanup'

(
    zb_load_settings() { :; }
    zb_acquire_lock() { :; }
    mkdir -p "$work/staging/.pending.old_base.42" "$work/staging/.pending.1234"
    mkdir -p "$work/staging/.pending.ftp_restore.42" "$work/staging/.pending.unknown.42"
    zb_clean_pending_dirs "$work/staging" 1 >/dev/null 2>&1
    [[ -d "$work/staging/.pending.1234" ]] || fail "preview deleted files"
    zb_clean_pending_dirs "$work/staging" >/dev/null 2>&1
    [[ -d "$work/staging/.pending.ftp_restore.42" && -d "$work/staging/.pending.unknown.42" ]] || fail "cleaned unrelated data"
    [[ -d "$work/staging/.pending.old_base.42" ]] || fail "deleted interrupted base"
)
printf damaged > "$b/mailboxes/$user.tgz"
reject zb_synthesize_account_mailbox "$user" "$work/out.tgz" "$b"
(
    roll="$work/roll"
    snapshot "$roll/${c##*/}" incremental/base demo full chain 0 none 0 1000
    snapshot "$roll/${d##*/}" incremental/d demo incr chain 1 incremental/base 700 2000
    snapshot "$roll/${e##*/}" incremental/e demo incr chain 2 incremental/d 1700 3000
    DISK_WARN_PERCENT=85 DISK_MIN_FREE_MB=1 PARALLEL_JOBS=1
    zb_check_disk_space() { return 0; }
    zb_synthesize_mailboxes_parallel() { cp -a "$3/mailboxes" "$1/"; }
    mv() {
        if [[ "$*" == *"-incremental-"*"/.manifest.tmp."* ]]; then return 1; fi
        command mv "$@"
    }
    reject zb_ffi_prune_and_merge "$roll" 2 after demo
    recovery="$roll/.ffi-recovery-demo"
    [[ -s "$recovery/READY" && -d "$recovery/.merged" ]] || fail "missing recoverable generation"
    zb_validate_sources "$recovery/${c##*/}" "$recovery/${d##*/}" "$recovery/${e##*/}"
)
echo 'PASS E: cleanup protects interrupted merge, bad single-layer archive rejected'

zb_validate_chain "$c" "$d" "$e"
reject zb_validate_chain "$c" "$e"
reject zb_validate_chain "$c" "$d" "$d"
cp "$d/manifest" "$work/d.saved"
for change in parent_id=wrong job_id=another checkpoint_to=500 checkpoint_from=1100 host=other; do
    sed "s/^${change%%=*}=.*/$change/" "$work/d.saved" > "$d/manifest"
    reject zb_resolve_restore_chain "$e"
done
cp "$work/d.saved" "$d/manifest"
mv "$d" "$work/missing"
BACKUP_TYPE=incremental FULL_CYCLE_MODE=max_incr FULL_CYCLE_VALUE=10
reject zb_plan_incremental_step "$work/chain" 0 04-01-2026 demo 0
mv "$work/missing" "$d"
(
    HOST_LABEL=other
    reject zb_plan_incremental_step "$work/chain" 0 04-01-2026 demo 0
    HOST_LABEL=fixture BACKUP_TYPE=forever_incremental
    reject zb_plan_incremental_step "$work/chain" 0 04-01-2026 demo 0
    zb_plan_incremental_step "$work/chain" 1 04-01-2026 demo 0 >/dev/null
)
echo 'PASS G: planner and restore reject gaps, duplicates, wrong lineage and clocks'

(
    zb_load_settings() { :; }
    zb_list_job_storage_roots() { :; }
    zb_load_zimbra_ports_once() { :; }
    zb_detect_admin_port() { echo 9999; }
    zb_resolve_rest_endpoint() { ZB_REST_PORT=9999; }
    zb_ensure_auth_cfg() { :; }
    zb_is_soap_ssl_broken() { return 1; }
    zb_resolve_curl_bin() { echo curl; }
    curl() { if [[ "$1" == --version ]]; then echo 'Protocols: sftp https'; else echo 200; fi; }
    zmhostname() { echo mock; }
    zmprov() { :; }
    zmmailbox() { :; }
    flock() { :; }
    crontab() { echo 'mock read failure' >&2; return 2; }
    DEFAULT_BACKUP_DIR="$work/store"
    reject zb_run_doctor
    grep -q 'Cannot read crontab' "$work/result" || fail "cron read failure went undiagnosed"
)
sentinel="$ZB_RUN_DIR/.rest_accs.other"
: > "$sentinel"
(
    zb_begin_run_dir
    : > "$ZB_RUN_DIR/.verify_sha.mine"
    zb_cleanup_run_dir_temps
    [[ ! -e "$ZB_RUN_DIR" ]] || fail "scratch not cleaned"
)
[[ -e "$sentinel" ]] || fail "another session lost its files"
if command -v flock >/dev/null 2>&1; then
    (
        locked_snapshot="$work/lock/full-01-01-2026"
        snapshot "$locked_snapshot" full/lock demo full standalone 0 none 0 1000
        zb_load_settings() { :; }
        zb_require_zimbra_cli() { :; }
        zb_start_run_log() { :; }
        zb_lower_process_priority() { :; }
        zb_init_restore_ldap_cache() { touch "$work/lock-reached-live"; return 1; }
        args=(--from "$locked_snapshot" --users "$user" --only mailbox)

        # Hold the lock on a separate open file description from restore.
        exec 8>"$ZB_LOCK_FILE"
        flock -n 8
        zb_run_restore "${args[@]}" --dry-run 8>&- > "$work/lock-preview"
        grep -q 'Dry-run completed' "$work/lock-preview" || fail "lock blocked the preview"
        reject zb_run_restore "${args[@]}" --yes 8>&-
        grep -q 'Another backup or restore process' "$work/result" || fail "restore missed the held lock"
        exec 8>&-

        # Replace the confirmed manifest as the real-lock restore enters its write phase.
        zb_start_run_log() { printf '\n' >> "$locked_snapshot/manifest"; }
        reject zb_run_restore "${args[@]}" --yes
        grep -q 'Snapshot changed after confirmation' "$work/result" || fail "restore missed the snapshot change"
        [[ ! -e "$work/lock-reached-live" ]] || fail "restore reached live LDAP with an unconfirmed snapshot"
        [[ -e "$sentinel" ]] || fail "locked restore removed another run's scratch file"
    )
    echo 'PASS I: per-run cleanup, Linux lock contention and snapshot revalidation'
else
    echo 'PASS I: per-run cleanup (real flock unavailable)'
fi

(
    . "$root/lib/tui.sh"
    ui_snapshot="$work/ui-snapshot"
    mkdir -p "$ui_snapshot/accounts"
    cp "$work/one" "$ui_snapshot/accounts/active_accounts.txt"
    zb_tui_prompt_default() {
        case "$1" in
            'Select components (1-3)') echo 2 ;;
            *) printf '%s\n' "$2" ;;
        esac
    }
    zb_tui_prompt_yesno() {
        case "$1" in
            'Allow temporary activation of inactive destination accounts?'|'Create missing destination accounts and domains?')
                [[ "$2" == no ]] || return 1
                printf '%s\n' "$opt_in"
                ;;
            'Step 4 - Preview'*) echo yes ;;
            *) printf '%s\n' "$2" ;;
        esac
    }
    zb_pause() { :; }
    zb_run_restore() { printf '%s\n' "$@" >> "$work/ui-args"; return 1; }
    for opt_in in no yes; do
        : > "$work/ui-args"
        reject _zb_tui_restore_snapshot_wizard "$ui_snapshot"
        [[ "$(grep -cFx -- --from "$work/ui-args")" == 1 ]] || fail "menu continued after failed preview"
        grep -Fxq -- --dry-run "$work/ui-args" || fail "menu skipped requested preview"
        for flag in --allow-activation --create-missing; do
            if [[ "$opt_in" == yes ]]; then
                grep -Fxq -- "$flag" "$work/ui-args" || fail "menu omitted $flag"
            elif grep -Fxq -- "$flag" "$work/ui-args"; then
                fail "menu enabled $flag without opt-in"
            fi
        done
    done
)
echo 'PASS H: doctor reports unreadable cron, restore menu checks permissions and stops on failed preview'

# Simulated SFTP server. Record requests without a network or credentials.
(
    FTP_UPLOAD=yes FTP_PROTOCOL=sftp FTP_HOST=fixture.invalid FTP_PORT=22
    FTP_USER=fixture FTP_PASSWORD=fixture FTP_REMOTE_DIR=/fixture FTP_VERIFY_SSL=yes BACKUP_TYPE=full
    zmhostname() { echo fixture.test; }
    zb_resolve_curl_bin() { echo mock_transfer; }
    remote="$work/remote"
    mkdir "$remote"
    deletion_log="$work/deletes"
    : > "$deletion_log"
    mock_transfer() {
        local url="${!#}" src="" dst="" name
        name="${url##*/}"
        while (( $# )); do
            case "$1" in
                --list-only)
                    case "$url" in
                        */fixture/) printf 'incremental\n' ;;
                        */fixture/incremental/) printf '%s\n' "$remote_namespace" ;;
                        */fixture/incremental/"$remote_namespace"/|*/fixture/full/zb-*/) ls -1 "$remote" ;;
                        *) return 78 ;;
                    esac
                    return 0
                    ;;
                -T) src="$2"; shift ;;
                -o) dst="$2"; shift ;;
                -Q) printf '%s\n' "$2" >> "$deletion_log"; return 0 ;;
            esac
            shift
        done
        if [[ "$src" == - ]]; then cat > "$remote/$name"
        elif [[ -n "$src" ]]; then cp "$src" "$remote/$name"
        elif [[ -n "$dst" ]]; then cp "$remote/$name" "$dst"
        else return 1; fi
    }
    [[ "$(zb_remote_namespace demo)" != "$(zb_remote_namespace other)" ]] || fail "shared remote namespace"
    remote_namespace="$(zb_remote_namespace demo)"
    newer="$work/store/full-03-01-2026"
    snapshot "$newer" full/new demo full standalone 0 none 0 3000
    zb_upload_snapshot "$a" demo full >/dev/null
    zb_upload_snapshot "$newer" demo full >/dev/null
    sidecars=("$remote"/full-01-*.manifest)
    mv "${sidecars[0]}" "$work/hidden"
    reject zb_prune_remote_storage demo full '' 1
    [[ ! -s "$work/deletes" ]] || fail "deleted files without a manifest"
    mv "$work/hidden" "${sidecars[0]}"
    reject zb_prune_remote_storage other full '' 1
    [[ ! -s "$work/deletes" ]] || fail "removed another job"
    reject zb_prune_remote_storage demo full '' 1 "$a"
    reject zb_prune_remote_storage demo full '' 1 "$b"
    [[ ! -s "$deletion_log" ]] || fail "deleted before new upload visible"
    zb_prune_remote_storage demo full '' 1 "$newer"
    [[ "$(wc -l < "$work/deletes")" == 2 ]] || fail "wrong remote deletion count"
    grep -q 'full-01-01-2026.*\.tar' "$work/deletes" || fail "wrong retention order"
    if grep -q 'full-03-01-2026' "$work/deletes"; then fail "removed latest snapshot"; fi
    BACKUP_TYPE=incremental
    remote="$work/remote-incremental"
    mkdir "$remote"
    rm -- "$d/accounts/failed_accounts.txt" "$e/accounts/full_accounts.txt"
    reject zb_upload_snapshot "$d" demo incr chain
    [[ -z "$(ls -A "$remote")" ]] || fail "published a delta without a base"
    zb_upload_snapshot "$c" demo full chain >/dev/null
    zb_upload_snapshot "$d" demo incr chain >/dev/null
    sidecars=("$remote"/full-*.manifest)
    mv "${sidecars[0]}" "$work/hidden"
    reject zb_upload_snapshot "$e" demo incr chain
    mv "$work/hidden" "${sidecars[0]}"
    zb_upload_snapshot "$e" demo incr chain >/dev/null
    zb_prune_remote_storage demo incremental chain 1 "$e"
    [[ "$(wc -l < "$deletion_log")" == 2 ]] || fail "pruned part of live chain"

    # Fetch our own published format through the same catalog and download
    # functions used by the restore menu, with a local replacement for curl.
    DISK_WARN_PERCENT=95 DISK_MIN_FREE_MB=1
    conn=(sftp fixture.invalid 22 fixture fixture /fixture no)
    zb_ftp_discover_backups "${conn[@]}"
    [[ "${#ZB_FTP_NAMES[@]}" == 3 ]] || fail "missing published archives"
    idx=""
    for k in "${!ZB_FTP_NAMES[@]}"; do
        if [[ "${ZB_FTP_NAMES[$k]}" == 002-incremental-* ]]; then idx="$k"; fi
    done
    [[ -n "$idx" ]] || fail "missing published delta"
    zb_ftp_resolve_remote_chain "$idx" "${conn[@]}"
    [[ "${#ZB_FTP_RESOLVED_URLS[@]}" == 3 ]] || fail "incomplete download selection"
    zb_ftp_download_restore_stage "$work/download" "${conn[@]}" >/dev/null
    zb_resolve_restore_chain "$ZB_FTP_STAGE_TARGET_SNAP"
    zb_validate_sources "${ZB_RESTORE_CHAIN_DIRS[@]}"
    sidecars=("$remote"/002-*.manifest)
    printf '\n' >> "${sidecars[0]}"
    zb_ftp_discover_backups "${conn[@]}"
    for k in "${!ZB_FTP_NAMES[@]}"; do
        if [[ "${ZB_FTP_NAMES[$k]}" == 002-incremental-* ]]; then
            reject zb_ftp_resolve_remote_chain "$k" "${conn[@]}"
        fi
    done
    rm -- "${sidecars[0]}"
    zb_ftp_discover_backups "${conn[@]}"
    [[ "${#ZB_FTP_NAMES[@]}" == 2 ]] || fail "unpublished TAR appeared in restore catalog"
)
echo 'PASS F: namespace, missing sidecar, ownership, retention and three-step restore'

# Detect accounts that still need a Full without losing the latest failure list.
(
    mkdir -p "$work/classify/first/mailboxes" "$work/classify/latest/"{accounts,mailboxes}
    cd "$work/classify"
    printf '%s\n' new@example.test retry@example.test saved@example.empty empty@example.test > selected
    touch first/mailboxes/{retry@example.test,saved@example.empty}.tgz first/mailboxes/empty@example.test.empty
    touch latest/mailboxes/{saved@example.empty,outside@example.test}.tgz
    printf '  retry@example.test \r\noutside@example.test\n' > latest/accounts/failed_accounts.txt
    zb_find_unarchived_chain_accounts selected actual first latest
    printf '%s\n' new@example.test retry@example.test > expected
    cmp expected actual || fail 'incorrect Full selection for a mixed chain'
    zb_find_unarchived_chain_accounts selected actual absent
    LC_ALL=C sort selected > expected
    cmp expected actual || fail 'missing mailboxes must select all accounts for Full'
)
echo 'PASS J: bulk Full selection preserves latest failures and archive suffixes'

# Zimbra binds each data entry to the immediately preceding .meta entry.
(
    mkdir -p "$work/pack/Inbox" "$work/pack/Contacts"
    touch "$work/pack/Inbox/one.eml" "$work/pack/Inbox/two.eml" \
        "$work/pack/Inbox/two.eml.meta" "$work/pack/Inbox/one.eml.meta" \
        "$work/pack/Contacts/contact.meta"
    zb_pack_mailbox_dir "$work/pack" "$work/packed.tgz"
    tar -tzf "$work/packed.tgz" > "$work/packed.actual"
    printf '%s\n' Contacts/contact.meta Inbox/one.eml.meta Inbox/one.eml \
        Inbox/two.eml.meta Inbox/two.eml > "$work/packed.expected"
    cmp "$work/packed.expected" "$work/packed.actual" || fail 'metadata and data entries separated in archive'
    touch "$work/pack/Inbox/bad.eml"
    reject zb_pack_mailbox_dir "$work/pack" "$work/bad-pack.tgz"
)
echo 'PASS K: Zimbra metadata precedes its data and unpaired data fails closed'

# Transient curl exit 28 (e.g. FTP 421 passive socket busy) retries while exit 64 fails closed.
(
    mkdir -p "$work/curl_retry"
    cat > "$work/curl_retry/fake-curl" <<'SH'
#!/usr/bin/env bash
mode="$1"
state="$2"
count=0
[[ -f "$state" ]] && read -r count < "$state"
count=$((count + 1))
printf '%s\n' "$count" > "$state"
if [[ "$mode" == "transient28" ]]; then
    if (( count < 2 )); then
        printf 'curl: (28) Timeout was reached\n' >&2
        exit 28
    fi
    printf 'OK_AFTER_RETRY\n'
    exit 0
fi
printf 'curl: (64) Requested SSL level failed\n' >&2
exit 64
SH
    chmod +x "$work/curl_retry/fake-curl"
    out="$(zb_curl_retry_transient "$work/curl_retry/fake-curl" transient28 "$work/curl_retry/c1" 2>&1)"
    [[ "$out" == "OK_AFTER_RETRY" ]] || fail "unexpected transient retry output: $out"
    [[ "$(cat "$work/curl_retry/c1")" == "2" ]] || fail 'expected exactly 2 attempts for exit 28'
    rc=0
    err="$(zb_curl_retry_transient "$work/curl_retry/fake-curl" ssl64 "$work/curl_retry/c2" 2>&1)" || rc=$?
    [[ "$rc" == 64 ]] || fail "expected exit 64 preserved, got $rc"
    [[ "$(cat "$work/curl_retry/c2")" == "1" ]] || fail 'must not retry SSL exit 64'
    [[ "$err" == *"Requested SSL level failed"* ]] || fail "missing stderr on exit 64: $err"
)
echo 'PASS L: transient curl exit 28 retries cleanly and SSL exit 64 fails closed'
