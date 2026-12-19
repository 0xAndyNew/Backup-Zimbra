#!/usr/bin/env bash
# Backup execution engine: Standalone Full & Chain-based Incremental backups,
# parallel mailbox workers with retry, zb-backup-v2 SHA-256 manifests, and configurable pruning.
# Compatible with Bash 4.2+ (no wait -n, no namerefs).

ZB_SNAP_FORMAT="zb-backup-v2"
ZB_ACTIVE_WORKER_PIDS=()
ZB_ACTIVE_MERGE_DIR=""
ZB_MBOX_PARTIAL_FAIL_COUNT=0
ZB_MBOX_PARTIAL_FAIL_LIST=""

ZB_FFI_LAST_FINAL_DIR=""

_zb_kill_pid_tree() {
    local root_pid="$1" sig="${2:-TERM}" cpid
    [[ -n "$root_pid" ]] || return 0
    if command -v ps >/dev/null 2>&1; then
        while IFS= read -r cpid; do
            cpid="${cpid//[[:space:]]/}"
            [[ -n "$cpid" ]] && _zb_kill_pid_tree "$cpid" "$sig"
        done < <(ps -o pid= --ppid "$root_pid" 2>/dev/null || true)
    fi
    kill "-${sig}" "$root_pid" 2>/dev/null || true
}

zb_terminate_active_workers() {
    local p
    for p in "${ZB_ACTIVE_WORKER_PIDS[@]+"${ZB_ACTIVE_WORKER_PIDS[@]}"}"; do
        _zb_kill_pid_tree "$p" TERM
    done
    sleep 0.2 2>/dev/null || true
    for p in "${ZB_ACTIVE_WORKER_PIDS[@]+"${ZB_ACTIVE_WORKER_PIDS[@]}"}"; do
        _zb_kill_pid_tree "$p" KILL
        wait "$p" 2>/dev/null || true
    done
    ZB_ACTIVE_WORKER_PIDS=()
}

# Read a manifest file safely (key=value lines before `# --- sha256 ---`)
zb_read_manifest_meta() {
    local manifest_file="$1"
    MF_FORMAT=""
    MF_BACKUP_ID=""
    MF_JOB_ID=""
    MF_BACKUP_TYPE=""
    MF_CHAIN_ID=""
    MF_CHAIN_SEQ="0"
    MF_PARENT_ID=""
    MF_CREATED_AT=""
    MF_CHECKPOINT_FROM="0"
    MF_CHECKPOINT_TO="0"
    MF_DOMAINS_COUNT="0"
    MF_ACCOUNTS_COUNT="0"
    MF_DL_COUNT="0"
    MF_ARCHIVES_COUNT="0"
    MF_EMPTY_DELTA_COUNT="0"
    MF_FAILED_ACCOUNTS_COUNT="0"
    MF_TOTAL_BYTES="0"
    MF_HOST=""

    [[ -f "$manifest_file" ]] || return 1
    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line//$'\r'/}"
        [[ "$line" == "# --- sha256 ---" ]] && break
        [[ -z "$line" || "$line" == '#'* ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        case "$key" in
            format) MF_FORMAT="$val" ;;
            backup_id) MF_BACKUP_ID="$val" ;;
            job_id) MF_JOB_ID="$val" ;;
            backup_type|type) MF_BACKUP_TYPE="$val" ;;
            chain_id) MF_CHAIN_ID="$val" ;;
            chain_seq) MF_CHAIN_SEQ="$val" ;;
            parent_id) MF_PARENT_ID="$val" ;;
            created_at|finished_at) MF_CREATED_AT="$val" ;;
            checkpoint_from) MF_CHECKPOINT_FROM="$val" ;;
            checkpoint_to) MF_CHECKPOINT_TO="$val" ;;
            domains_count) MF_DOMAINS_COUNT="$val" ;;
            accounts_count) MF_ACCOUNTS_COUNT="$val" ;;
            dl_count) MF_DL_COUNT="$val" ;;
            archives_count) MF_ARCHIVES_COUNT="$val" ;;
            empty_delta_count) MF_EMPTY_DELTA_COUNT="$val" ;;
            failed_accounts_count) MF_FAILED_ACCOUNTS_COUNT="$val" ;;
            total_bytes) MF_TOTAL_BYTES="$val" ;;
            host) MF_HOST="$val" ;;
        esac
    done < "$manifest_file"
    [[ "$MF_FORMAT" == "zb-backup-v2" || "$MF_FORMAT" == "zb-full-v1" ]]
}

# Compare the inventory independently of sha256sum -c, which only checks listed files.
zb_check_inventory() (
    set -o pipefail
    local snap="$1" sums="$2" skip="$3" sd
    local -a dirs=()
    cd "$snap" || return 1
    for sd in domains admins dl accounts passwords attributes aliases signatures filters mailboxes; do
        [[ "$sd" == mailboxes && "$skip" == 1 ]] && continue
        [[ ! -L "$sd" ]] || return 1
        if [[ -d "$sd" ]]; then dirs+=("$sd"); fi
    done
    (( ${#dirs[@]} > 0 )) || return 1
    find "${dirs[@]}" -mindepth 1 ! -type d -printf '%y %p\n' |
        awk -v skip="$skip" '
        NR==FNR {
            if (length($1)!=64 || $1 !~ /^[[:xdigit:]]+$/ || substr($0,65,2)!~/^ [ *]$/) exit 1
            p=substr($0,67)
            if (skip && p ~ /^mailboxes\//) next
            if (++seen[p]!=1) exit 1
            next
        }
        { if ($1!="f" || !seen[substr($0,3)]) exit 1; delete seen[substr($0,3)] }
        END { for (p in seen) exit 1 }
        ' "$sums" -
)

zb_verify_snapshot_dir() {
    local snap_dir="$1"
    local quiet="${2:-0}"
    local filter_file="${3:-}"
    local skip_mailboxes="${4:-0}"
    local mf="$snap_dir/manifest"
    [[ -f "$mf" ]] || { [[ "$quiet" == "1" ]] || zb_err "Manifest not found: $mf"; return 1; }
    zb_read_manifest_meta "$mf" || { [[ "$quiet" == "1" ]] || zb_err "Unsupported or corrupted manifest header: $mf"; return 1; }

    local sum_tmp
    sum_tmp="$(mktemp "$ZB_RUN_DIR/.verify_sha.XXXXXX")" || return 1
    awk '{ sub(/\r$/, "") } found { print } /^# --- sha256 ---$/ { found = 1 }' "$mf" > "$sum_tmp" || { rm -f -- "$sum_tmp"; return 1; }

    if [[ "$MF_FORMAT" == zb-backup-v2 && -s "$sum_tmp" ]] &&
        ! zb_check_inventory "$snap_dir" "$sum_tmp" "$skip_mailboxes"; then
        rm -f -- "$sum_tmp"
        [[ "$quiet" == 1 ]] || zb_err "Incomplete or invalid checksum inventory: $snap_dir"
        return 1
    fi
    if [[ -s "$sum_tmp" ]]; then
        if [[ ( -n "$filter_file" && -s "$filter_file" ) || "$skip_mailboxes" == "1" ]]; then
            local filtered_sum
            filtered_sum="$(mktemp "$ZB_RUN_DIR/.verify_sha_filt.XXXXXX")" || { rm -f -- "$sum_tmp"; return 1; }
            awk -v ffile="$filter_file" -v skip_mb="$skip_mailboxes" '
                BEGIN {
                    has_filter = 0
                    if (ffile != "") {
                        while ((getline u < ffile) > 0) {
                            sub(/\r$/, "", u)
                            gsub(/^[ \t]+|[ \t]+$/, "", u)
                            if (u != "") {
                                has_filter = 1
                                keep["accounts/active_accounts.txt"] = 1
                                keep["accounts/failed_accounts.txt"] = 1
                                keep["accounts/full_accounts.txt"] = 1
                                keep["accounts/" u ".ldif"] = 1
                                keep["passwords/" u ".shadow"] = 1
                                keep["attributes/" u ".attrs"] = 1
                                keep["aliases/" u ".txt"] = 1
                                keep["signatures/" u ".sigs"] = 1
                                keep["filters/" u ".sieve"] = 1
                                keep["filters/" u ".out.sieve"] = 1
                                if (skip_mb != "1") {
                                    keep["mailboxes/" u ".tgz"] = 1
                                    keep["mailboxes/" u ".empty"] = 1
                                }
                            }
                        }
                        close(ffile)
                    }
                }
                {
                    rel = $0
                    sub(/^[0-9A-Fa-f]+[ \t]+\*?/, "", rel)
                    if (skip_mb == "1" && rel ~ /^mailboxes\//) next
                    if (has_filter == 0 || rel ~ /^(domains|dl|admins)\// || (rel in keep)) {
                        print $0
                    }
                }
            ' "$sum_tmp" > "$filtered_sum" || { rm -f -- "$sum_tmp" "$filtered_sum"; return 1; }
            mv -f -- "$filtered_sum" "$sum_tmp" || return 1
            if [[ ! -s "$sum_tmp" ]]; then
                rm -f -- "$sum_tmp"
                [[ "$quiet" == "1" ]] || zb_err "No matching SHA-256 checksums found in backup for selected account(s): $snap_dir"
                return 1
            fi
        fi
        local sha_out=""
        if ! sha_out="$(cd "$snap_dir" && sha256sum -c "$sum_tmp" 2>&1)"; then
            rm -f -- "$sum_tmp"
            local bad_lines
            bad_lines="$(printf '%s\n' "$sha_out" | grep -v ': OK$' | head -n 3 | tr '\n' ' ' || true)"
            [[ "$quiet" == "1" ]] || zb_err "SHA-256 checksum mismatch in backup ($snap_dir): ${bad_lines}"
            return 1
        fi
    else
        rm -f -- "$sum_tmp"
        [[ "$quiet" == "1" ]] || zb_err "Manifest contains no SHA-256 checksum entries: $mf"
        return 1
    fi
    rm -f -- "$sum_tmp"
    return 0
}

# A partial snapshot can preserve good accounts, but cannot replace a good base.
zb_check_mailbox_set() {
    local dir="$1" kind="$2" allow_partial="${3:-0}" email f
    local -A failed=()
    [[ -s "$dir/accounts/active_accounts.txt" ]] || return 1
    if [[ -s "$dir/accounts/failed_accounts.txt" ]]; then
        [[ "$allow_partial" == 1 ]] || return 1
        while IFS= read -r email; do
            zb_valid_email "$email" || return 1
            failed["$email"]=1
        done < "$dir/accounts/failed_accounts.txt"
    fi
    while IFS= read -r email || [[ -n "$email" ]]; do
        zb_valid_email "$email" || return 1
        [[ -z "${failed[$email]:-}" ]] || continue
        f="$dir/mailboxes/$email"
        if [[ -f "$f.tgz" && ! -e "$f.empty" ]]; then
            [[ -s "$f.tgz" ]] || return 1
        elif [[ "$kind" != incr || ! -f "$f.empty" || -e "$f.tgz" ]]; then
            zb_err "Missing or ambiguous mailbox data for $email in $dir"
            return 1
        fi
    done < "$dir/accounts/active_accounts.txt"
}

# Use identical lineage checks for planning, merging and restore.
zb_validate_chain() (
    local step seq=0 job="" chain="" parent=none cp=0 host="" format=""
    (( $# )) || return 1
    for step in "$@"; do
        zb_read_manifest_meta "$step/manifest" || return 1
        if (( seq == 0 )); then
            [[ "$MF_BACKUP_TYPE" == full ]] || return 1
            job="$MF_JOB_ID"; chain="$MF_CHAIN_ID"; host="$MF_HOST"; format="$MF_FORMAT"
        else
            [[ "$format" == zb-backup-v2 && "$MF_FORMAT" == "$format" &&
               "$MF_BACKUP_TYPE" == incr && -n "$chain" && "$chain" != standalone && "$MF_CHAIN_ID" == "$chain" &&
                "$MF_JOB_ID" == "$job" && "$MF_HOST" == "$host" ]] || return 1
        fi
        if [[ "$MF_FORMAT" == zb-backup-v2 ]]; then
            [[ -n "$host" && -n "$job" && -n "$chain" && -n "$MF_BACKUP_ID" && "$MF_PARENT_ID" == "$parent" &&
               "$MF_CHAIN_SEQ" =~ ^[0-9]{1,9}$ && "$MF_CHECKPOINT_FROM" =~ ^[0-9]{1,12}$ &&
               "$MF_CHECKPOINT_TO" =~ ^[0-9]{1,12}$ ]] || return 1
            (( 10#$MF_CHAIN_SEQ == seq && 10#$MF_CHECKPOINT_TO >= cp &&
               10#$MF_CHECKPOINT_FROM <= cp && 10#$MF_CHECKPOINT_FROM >= cp - 300 )) || return 1
            cp=$((10#$MF_CHECKPOINT_TO))
        fi
        parent="$MF_BACKUP_ID"
        seq=$((seq + 1))
    done
)

zb_validate_sources() {
    local source_dir
    zb_validate_chain "$@" || { zb_err "Invalid chain lineage. Keeping original snapshots."; return 1; }
    for source_dir in "$@"; do
        zb_verify_snapshot_dir "$source_dir" || return 1
        zb_check_mailbox_set "$source_dir" "$MF_BACKUP_TYPE" || return 1
    done
}

zb_calc_dir_bytes() {
    local dir="$1"
    local kb
    kb="$(du -sk -- "$dir" 2>/dev/null | awk '{print $1}')"
    if [[ "$kb" =~ ^[0-9]+$ ]]; then
        printf '%s' "$(( kb * 1024 ))"
    else
        printf '0'
    fi
}

zb_write_manifest() {
    local snap_dir="$1"
    local backup_id="$2"
    local job_id="$3"
    local btype="$4"
    local chain_id="$5"
    local chain_seq="$6"
    local parent_id="$7"
    local cp_from="$8"
    local cp_to="$9"
    local created_at_override="${10:-}"

    local dom_cnt=0 acc_cnt=0 dl_cnt=0 arch_cnt=0 empty_cnt=0 fail_acc_cnt=0 total_bytes=0
    [[ -f "$snap_dir/domains/domains.txt" ]] && dom_cnt="$(wc -l < "$snap_dir/domains/domains.txt" | awk '{print $1}')"
    [[ -f "$snap_dir/accounts/active_accounts.txt" ]] && acc_cnt="$(wc -l < "$snap_dir/accounts/active_accounts.txt" | awk '{print $1}')"
    [[ -f "$snap_dir/accounts/failed_accounts.txt" ]] && fail_acc_cnt="$(wc -l < "$snap_dir/accounts/failed_accounts.txt" | awk '{print $1}')"
    [[ -f "$snap_dir/dl/distribution_lists.txt" ]] && dl_cnt="$(wc -l < "$snap_dir/dl/distribution_lists.txt" | awk '{print $1}')"

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    local -a tgzs=("$snap_dir/mailboxes"/*.tgz)
    local -a empties=("$snap_dir/mailboxes"/*.empty)
    (( had_nullglob == 1 )) || shopt -u nullglob
    arch_cnt="${#tgzs[@]}"
    empty_cnt="${#empties[@]}"
    total_bytes="$(zb_calc_dir_bytes "$snap_dir")"
    local created_at_val="${created_at_override:-$(date -u '+%Y-%m-%dT%H:%M:%SZ')}"

    local mf="$snap_dir/manifest" tmp_mf
    tmp_mf="$(mktemp "$snap_dir/.manifest.XXXXXXXX")" || return 1
    if ! (
        set -o pipefail
        printf 'format=%s\n' "$ZB_SNAP_FORMAT"
        printf 'version=%s\n' "$ZB_VERSION"
        printf 'backup_id=%s\n' "$backup_id"
        printf 'job_id=%s\n' "$job_id"
        printf 'backup_type=%s\n' "$btype"
        printf 'chain_id=%s\n' "$chain_id"
        printf 'chain_seq=%s\n' "$chain_seq"
        printf 'parent_id=%s\n' "$parent_id"
        printf 'host=%s\n' "$(zb_host_label)"
        printf 'created_at=%s\n' "$created_at_val"
        printf 'checkpoint_from=%s\n' "$cp_from"
        printf 'checkpoint_to=%s\n' "$cp_to"
        printf 'domains_count=%s\n' "$dom_cnt"
        printf 'accounts_count=%s\n' "$acc_cnt"
        printf 'dl_count=%s\n' "$dl_cnt"
        printf 'archives_count=%s\n' "$arch_cnt"
        printf 'empty_delta_count=%s\n' "$empty_cnt"
        printf 'failed_accounts_count=%s\n' "$fail_acc_cnt"
        printf 'total_bytes=%s\n' "$total_bytes"
        printf '# --- sha256 ---\n'
        (
            cd "$snap_dir" || exit 1
            local -a mf_dirs=()
            local sd
            for sd in domains admins dl accounts passwords attributes aliases signatures filters mailboxes; do
                [[ -d "$sd" ]] && mf_dirs+=("$sd")
            done
            if (( ${#mf_dirs[@]} > 0 )); then
                find "${mf_dirs[@]}" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
            fi
        )
    ) > "$tmp_mf" || ! grep -qE '^[a-fA-F0-9]{64} [ *]' "$tmp_mf" ||
        ! chmod 600 "$tmp_mf" || ! mv -f -- "$tmp_mf" "$mf"; then
        rm -f -- "$tmp_mf"
        return 1
    fi
}

# Ensure target directory path does not collide if multiple runs occur on the same day
zb_unique_path() {
    local candidate="$1"
    local max_n=0 p sfx
    if [[ -e "$candidate" ]]; then
        max_n=1
    fi
    shopt -s nullglob
    for p in "${candidate}"_[0-9]*; do
        sfx="${p#"${candidate}_"}"
        if [[ "$sfx" =~ ^[0-9]+$ ]] && (( 10#$sfx > max_n )); then
            max_n=$((10#$sfx))
        fi
    done
    shopt -u nullglob
    if (( max_n == 0 )); then
        printf '%s' "$candidate"
        return 0
    fi
    printf '%s_%d' "$candidate" "$((max_n + 1))"
}

# List valid completed full snapshot directories for a `full` job (oldest -> newest by manifest timestamp)
zb_list_full_job_snapshots() {
    local job_root="$1"
    local filter_jid="${2:-}"
    local d cp_num
    [[ -d "$job_root" ]] || return 0
    shopt -s nullglob
    for d in \
        "$job_root"/full-* \
        "$job_root"/backup-full-* \
        "$job_root"/snapshots/backup-full-* \
        "$job_root"/snapshots/full_*; do
        [[ -d "$d" && ! -L "$d" && -f "$d/manifest" ]] || continue
        if zb_read_manifest_meta "$d/manifest"; then
            if [[ -n "$filter_jid" && -n "${MF_JOB_ID:-}" && "$MF_JOB_ID" != "$filter_jid" ]]; then
                continue
            fi
            cp_num="${MF_CHECKPOINT_TO:-0}"
            [[ "$cp_num" =~ ^[0-9]+$ ]] || cp_num=0
            printf '%012d\t%s\t%s\n' "$((10#$cp_num))" "${MF_CREATED_AT:-}" "$d"
        fi
    done | LC_ALL=C sort | cut -f3-
    shopt -u nullglob
}

# List valid chains (flat base `full-*` or legacy `chain-*` containing a completed 000_* full base)
# for an `incremental` job (oldest -> newest)
zb_list_valid_chains() {
    local job_root="$1"
    local filter_jid="${2:-}"
    local c base_ok f cp_num base_created
    [[ -d "$job_root" ]] || return 0
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    {
        for f in "$job_root"/full-*; do
            [[ -d "$f" && ! -L "$f" && -f "$f/manifest" ]] || continue
            if zb_read_manifest_meta "$f/manifest"; then
                [[ "${MF_BACKUP_TYPE:-}" == "full" && "${MF_CHAIN_SEQ:-0}" == "0" ]] || continue
                if [[ -n "$filter_jid" && -n "${MF_JOB_ID:-}" && "$MF_JOB_ID" != "$filter_jid" ]]; then
                    continue
                fi
                cp_num="${MF_CHECKPOINT_TO:-0}"
                [[ "$cp_num" =~ ^[0-9]+$ ]] || cp_num=0
                base_created="${MF_CREATED_AT:-}"
                printf '%012d\t%s\t%s\n' "$((10#$cp_num))" "$base_created" "$f"
            fi
        done
        for c in \
            "$job_root"/chain-* \
            "$job_root"/chain_* \
            "$job_root"/chains/chain-* \
            "$job_root"/chains/chain_*; do
            [[ -d "$c" && ! -L "$c" ]] || continue
            base_ok=0
            cp_num=0
            base_created=""
            for f in "$c"/000_backup-full-* "$c"/000_full_*; do
                if [[ -d "$f" && -f "$f/manifest" ]] && zb_read_manifest_meta "$f/manifest"; then
                    if [[ -n "$filter_jid" && -n "${MF_JOB_ID:-}" && "$MF_JOB_ID" != "$filter_jid" ]]; then
                        continue
                    fi
                    base_ok=1
                    cp_num="${MF_CHECKPOINT_TO:-0}"
                    [[ "$cp_num" =~ ^[0-9]+$ ]] || cp_num=0
                    base_created="${MF_CREATED_AT:-}"
                    break
                fi
            done
            if (( base_ok == 1 )); then
                printf '%012d\t%s\t%s\n' "$((10#$cp_num))" "$base_created" "$c"
            fi
        done
    } | LC_ALL=C sort | cut -f3-
    (( had_nullglob == 1 )) || shopt -u nullglob
}

# List valid step directories inside a chain (flat `full-*` + `NNN-incremental-*` sharing chain_id,
# or legacy `000_backup-full-*`, `001_backup-incremental-*` inside `chain-*`) sorted in sequence order.
zb_list_chain_steps() {
    local chain_ref="$1"
    local explicit_chain_id="${2:-}"
    local s parent_dir target_chain_id seq_num
    [[ -d "$chain_ref" ]] || return 0
    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    if [[ -f "$chain_ref/manifest" ]]; then
        parent_dir="${chain_ref%/*}"
        target_chain_id="$explicit_chain_id"
        if [[ -z "$target_chain_id" ]] && zb_read_manifest_meta "$chain_ref/manifest"; then
            target_chain_id="${MF_CHAIN_ID:-}"
        fi
        [[ -n "$target_chain_id" ]] || target_chain_id="${chain_ref##*/}"
        for s in \
            "$parent_dir"/full-* \
            "$parent_dir"/[0-9][0-9][0-9]*-incremental-* \
            "$parent_dir"/[0-9][0-9][0-9]*_*; do
            [[ -d "$s" && ! -L "$s" && -f "$s/manifest" ]] || continue
            if zb_read_manifest_meta "$s/manifest"; then
                if [[ "${MF_CHAIN_ID:-}" == "$target_chain_id" ]]; then
                    seq_num="${MF_CHAIN_SEQ:-0}"
                    [[ "$seq_num" =~ ^[0-9]+$ ]] || seq_num=0
                    printf '%06d\t%s\n' "$((10#$seq_num))" "$s"
                fi
            fi
        done | LC_ALL=C sort -u | cut -f2-
    elif [[ -n "$explicit_chain_id" ]]; then
        for s in \
            "$chain_ref"/full-* \
            "$chain_ref"/[0-9][0-9][0-9]*-incremental-* \
            "$chain_ref"/[0-9][0-9][0-9]*_*; do
            [[ -d "$s" && ! -L "$s" && -f "$s/manifest" ]] || continue
            if zb_read_manifest_meta "$s/manifest"; then
                if [[ "${MF_CHAIN_ID:-}" == "$explicit_chain_id" ]]; then
                    seq_num="${MF_CHAIN_SEQ:-0}"
                    [[ "$seq_num" =~ ^[0-9]+$ ]] || seq_num=0
                    printf '%06d\t%s\n' "$((10#$seq_num))" "$s"
                fi
            fi
        done | LC_ALL=C sort -u | cut -f2-
    else
        for s in "$chain_ref"/[0-9][0-9][0-9]*_*; do
            if [[ -d "$s" && ! -L "$s" && -f "$s/manifest" ]]; then
                printf '%s\n' "$s"
            fi
        done | LC_ALL=C sort -u
    fi
    (( had_nullglob == 1 )) || shopt -u nullglob
}

# Retention starts only after a replacement passes verification.
zb_prune_job_storage() {
    local job_root="$1"
    local btype="$2"
    local keep="$3"
    local phase="$4"   # before | after
    local filter_jid="${5:-}"

    [[ "$phase" == after ]] || return 0
    [[ "$keep" =~ ^[1-9][0-9]{0,8}$ && -n "$filter_jid" ]] || return 1
    if [[ "$btype" == "forever_incremental" ]]; then
        zb_ffi_prune_and_merge "$job_root" "$keep" "$phase" "$filter_jid"
        return $?
    fi

    local target_keep="$keep"
    local -a items=()
    local it
    if [[ "$btype" == "full" ]]; then
        while IFS= read -r it; do
            [[ -n "$it" ]] || continue
            zb_read_manifest_meta "$it/manifest" || return 1
            # Partial exports are useful for individual restores but never fill a retention slot.
            [[ "$MF_FAILED_ACCOUNTS_COUNT" == 0 && ! -s "$it/accounts/failed_accounts.txt" ]] || continue
            items+=("$it")
        done < <(zb_list_full_job_snapshots "$job_root" "$filter_jid")
    else
        while IFS= read -r it; do
            [[ -n "$it" ]] && items+=("$it")
        done < <(zb_list_valid_chains "$job_root" "$filter_jid")
    fi

    local total="${#items[@]}"
    if (( total <= target_keep )); then
        return 0
    fi

    # A caller may request retention independently of job execution.
    local newest="${items[$((total - 1))]}"
    [[ -f "$newest/manifest" ]] || return 1
    zb_read_manifest_meta "$newest/manifest" || return 1
    [[ "$MF_JOB_ID" == "$filter_jid" && "$MF_HOST" == "$(zb_host_label)" && "$MF_FAILED_ACCOUNTS_COUNT" == 0 ]] || return 1
    zb_check_mailbox_set "$newest" full || return 1
    if [[ "$newest" != "${ZB_FFI_LAST_FINAL_DIR:-}" ]]; then
        # Prevent clock rollback from pruning the just-created snapshot.
        if [[ -n "${ZB_FFI_LAST_FINAL_DIR:-}" ]]; then
            local retained_id="$MF_CHAIN_ID"
            zb_read_manifest_meta "$ZB_FFI_LAST_FINAL_DIR/manifest" || return 1
            [[ "$MF_BACKUP_TYPE" == incr && "$MF_CHAIN_ID" == "$retained_id" ]] || return 1
        fi
        zb_verify_snapshot_dir "$newest" || return 1
    fi
    local remove_cnt=$((total - target_keep))
    local idx=0
    while (( idx < remove_cnt )); do
        local victim="${items[$idx]}"
        [[ -f "$victim/manifest" ]] || return 1
        zb_read_manifest_meta "$victim/manifest" && [[ "$MF_JOB_ID" == "$filter_jid" && "$MF_HOST" == "$(zb_host_label)" ]] || return 1
        if [[ ("$btype" == "incremental" || "$btype" == "synthetic_full") && -f "$victim/manifest" ]]; then
            # Delete incremental steps in reverse order (highest seq -> 000 base full) so an interrupt never orphans incrementals
            local -a victim_steps=()
            local step_dir v_idx
            while IFS= read -r step_dir; do
                [[ -n "$step_dir" ]] && victim_steps+=("$step_dir")
            done < <(zb_list_chain_steps "$victim")
            zb_validate_chain "${victim_steps[@]}" || return 1
            v_idx=$(( ${#victim_steps[@]} - 1 ))
            while (( v_idx >= 0 )); do
                step_dir="${victim_steps[$v_idx]}"
                if [[ -d "$step_dir" && ! -L "$step_dir" ]]; then
                    zb_log "Pruning expired backup chain step (${phase}, keeping ${keep} chains): $step_dir"
                    rm -rf -- "$step_dir" || return 1
                fi
                v_idx=$((v_idx - 1))
            done
            if [[ -d "$victim" && ! -L "$victim" ]]; then
                rm -rf -- "$victim" || return 1
            fi
        elif [[ -d "$victim" && ! -L "$victim" ]]; then
            zb_log "Pruning expired backup (${phase}, keeping ${keep}): $victim"
            rm -rf -- "$victim" || return 1
        fi
        idx=$((idx + 1))
    done
    return 0
}

# Decide whether an incremental/FFI/synthetic_full job should open a new Full chain, synthesize a Full, or append an Incremental step.
# Sets globals: ZB_PLAN_STEP_TYPE (full|synth_full|incr), ZB_PLAN_CHAIN_DIR, ZB_PLAN_CHAIN_ID, ZB_PLAN_SEQ, ZB_PLAN_PARENT_ID, ZB_PLAN_CP_FROM
zb_plan_incremental_step() {
    local job_root="$1"
    local force_full="${2:-0}"
    local stamp="$3"
    local filter_jid="${4:-}"
    local synthetic_full_flag="${5:-0}"

    ZB_PLAN_STEP_TYPE="full"
    ZB_PLAN_CHAIN_DIR="$job_root"
    ZB_PLAN_CHAIN_ID=""
    ZB_PLAN_SEQ=0
    ZB_PLAN_PARENT_ID="none"
    ZB_PLAN_CP_FROM=0

    local -a chains=()
    local c
    while IFS= read -r c; do
        [[ -n "$c" ]] && chains+=("$c")
    done < <(zb_list_valid_chains "$job_root" "$filter_jid")

    if (( ${#chains[@]} == 0 )); then
        zb_log "No existing Full base chain found: automatically starting initial Full chain in ${job_root}."
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            ZB_PLAN_CHAIN_ID="ffi-${filter_jid:-${JOB_ID:-default}}"
        fi
        return 0
    fi

    if [[ "$force_full" == "1" ]]; then
        zb_log "Force-full requested (--force-full): starting new Full chain in ${job_root}."
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            ZB_PLAN_CHAIN_ID="ffi-${filter_jid:-${JOB_ID:-default}}-${stamp}_$$"
        fi
        return 0
    fi

    local latest_chain="${chains[$((${#chains[@]} - 1))]}"
    local -a steps=()
    local s
    while IFS= read -r s; do
        [[ -n "$s" ]] && steps+=("$s")
    done < <(zb_list_chain_steps "$latest_chain")

    if (( ${#steps[@]} == 0 )); then
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            ZB_PLAN_CHAIN_ID="ffi-${filter_jid:-${JOB_ID:-default}}-${stamp}_$$"
        fi
        return 0
    fi

    zb_validate_chain "${steps[@]}" || { zb_err "Inconsistent chain. Cannot append a delta."; return 1; }
    zb_read_manifest_meta "${steps[0]}/manifest" || return 1
    if [[ "$MF_JOB_ID" != "$filter_jid" || "$MF_HOST" != "$(zb_host_label)" ]]; then
        zb_err "Chain job or host changed. Review the source before scheduling --force-full."
        return 1
    fi
    if [[ "$BACKUP_TYPE" == forever_incremental || "$BACKUP_TYPE" == synthetic_full || "$synthetic_full_flag" == 1 ]]; then
        for s in "${steps[@]}"; do
            if [[ -s "$s/accounts/failed_accounts.txt" ]]; then
                zb_err "Partial history cannot be merged. Schedule --force-full after checking available resources."
                return 1
            fi
        done
    fi
    local base_step="${steps[0]}"
    local last_step="${steps[$((${#steps[@]} - 1))]}"
    local incr_count=$(( ${#steps[@]} - 1 ))

    if ! zb_read_manifest_meta "$last_step/manifest"; then
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            ZB_PLAN_CHAIN_ID="ffi-${filter_jid:-${JOB_ID:-default}}-${stamp}_$$"
        fi
        return 0
    fi
    local last_cp_to="${MF_CHECKPOINT_TO:-0}"
    [[ "$last_cp_to" =~ ^[0-9]+$ ]] || last_cp_to=0
    last_cp_to=$((10#$last_cp_to))
    local last_seq="${MF_CHAIN_SEQ:-$incr_count}"
    [[ "$last_seq" =~ ^[0-9]+$ ]] || last_seq="$incr_count"
    last_seq=$((10#$last_seq))
    local last_id="$MF_BACKUP_ID"

    if ! zb_read_manifest_meta "$base_step/manifest"; then
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            ZB_PLAN_CHAIN_ID="ffi-${filter_jid:-${JOB_ID:-default}}-${stamp}_$$"
        fi
        return 0
    fi
    local base_chain_id="${MF_CHAIN_ID:-${base_step##*/}}"
    local base_date_ymd
    base_date_ymd="$(date -d "${MF_CREATED_AT:-}" '+%Y-%m-%d' 2>/dev/null || printf '%s' "${MF_CREATED_AT%%T*}")"
    local today_ymd today_dow today_dom
    today_ymd="$(date '+%Y-%m-%d')"
    today_dow="$(date '+%w')"
    today_dom="$(date '+%-d')"

    local need_new_full=0
    if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
        # Forever Forward Incremental never triggers a new Full or Synthetic Full from Zimbra once seeded
        need_new_full=0
    elif [[ "$synthetic_full_flag" == "1" ]]; then
        need_new_full=1
    elif [[ "$BACKUP_TYPE" == "synthetic_full" ]]; then
        case "$FULL_CYCLE_MODE" in
            max_incr)
                if (( incr_count >= FULL_CYCLE_VALUE )); then
                    zb_log "Reached FULL_CYCLE_VALUE=$FULL_CYCLE_VALUE incrementals in current chain -> starting Synthetic Full."
                    need_new_full=1
                fi
                ;;
            weekly)
                if [[ "$today_dow" == "$FULL_CYCLE_VALUE" && "$base_date_ymd" != "$today_ymd" ]]; then
                    zb_log "Scheduled weekly Full day (DOW=$today_dow) reached -> starting Synthetic Full."
                    need_new_full=1
                fi
                ;;
            monthly)
                if [[ "$today_dom" == "$FULL_CYCLE_VALUE" && "$base_date_ymd" != "$today_ymd" ]]; then
                    zb_log "Scheduled monthly Full day (DOM=$today_dom) reached -> starting Synthetic Full."
                    need_new_full=1
                fi
                ;;
        esac
    else
        case "$FULL_CYCLE_MODE" in
            max_incr)
                if (( incr_count >= FULL_CYCLE_VALUE )); then
                    zb_log "Reached FULL_CYCLE_VALUE=$FULL_CYCLE_VALUE incrementals in current chain -> starting new Full chain."
                    need_new_full=1
                fi
                ;;
            weekly)
                if [[ "$today_dow" == "$FULL_CYCLE_VALUE" && "$base_date_ymd" != "$today_ymd" ]]; then
                    zb_log "Scheduled weekly Full day (DOW=$today_dow) reached -> starting new Full chain."
                    need_new_full=1
                fi
                ;;
            monthly)
                if [[ "$today_dom" == "$FULL_CYCLE_VALUE" && "$base_date_ymd" != "$today_ymd" ]]; then
                    zb_log "Scheduled monthly Full day (DOM=$today_dom) reached -> starting new Full chain."
                    need_new_full=1
                fi
                ;;
        esac
    fi

    if (( need_new_full == 1 )); then
        if [[ "$BACKUP_TYPE" == "synthetic_full" || "$synthetic_full_flag" == "1" ]]; then
            ZB_PLAN_STEP_TYPE="synth_full"
            ZB_PLAN_CHAIN_DIR="$job_root"
            ZB_PLAN_CHAIN_ID=""
            ZB_PLAN_SEQ=0
            ZB_PLAN_PARENT_ID="none"
            if [[ "$last_cp_to" =~ ^[0-9]+$ ]] && (( last_cp_to > 300 )); then
                ZB_PLAN_CP_FROM=$((last_cp_to - 300))
            else
                ZB_PLAN_CP_FROM="$last_cp_to"
            fi
            return 0
        fi
        return 0
    fi

    ZB_PLAN_STEP_TYPE="incr"
    if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
        ZB_PLAN_CHAIN_DIR="$job_root"
        ZB_PLAN_CHAIN_ID="${base_chain_id:-ffi-${filter_jid:-${JOB_ID:-default}}}"
    elif [[ -f "$latest_chain/manifest" ]]; then
        ZB_PLAN_CHAIN_DIR="$job_root"
        ZB_PLAN_CHAIN_ID="$base_chain_id"
    else
        ZB_PLAN_CHAIN_DIR="$latest_chain"
        ZB_PLAN_CHAIN_ID="$base_chain_id"
    fi
    ZB_PLAN_SEQ=$((last_seq + 1))
    ZB_PLAN_PARENT_ID="$last_id"
    # Overlap buffer of 300 seconds (5 minutes) prevents boundary mail loss across midnight/clock drift
    if (( last_cp_to > 300 )); then
        ZB_PLAN_CP_FROM=$((last_cp_to - 300))
    else
        ZB_PLAN_CP_FROM="$last_cp_to"
    fi
    return 0
}

# Filter active accounts according to SCOPE_MODE / SCOPE_VALUES (case-insensitive matching)
zb_filter_accounts_by_scope() {
    local all_file="$1"
    local out_file="$2"
    local scope_mode="$3"
    local scope_values="$4"

    if [[ "$scope_mode" == "all" ]]; then
        cp -f -- "$all_file" "$out_file"
        return 0
    fi

    : > "$out_file"
    local -a targets=()
    local item
    IFS=',' read -r -a targets <<< "$scope_values"
    for item in "${targets[@]+"${targets[@]}"}"; do
        item="$(zb_trim "$item")"
        [[ -n "$item" ]] || continue
        if [[ "$scope_mode" == "domains" ]]; then
            awk -v dom="@${item,,}" '
                {
                    l = tolower($0)
                    if (length(l) > length(dom) && substr(l, length(l) - length(dom) + 1) == dom) print $0
                }
            ' "$all_file" >> "$out_file"
        elif [[ "$scope_mode" == "accounts" ]]; then
            local matched_line=""
            matched_line="$(grep -Fix -m 1 -- "$item" "$all_file" 2>/dev/null || true)"
            if [[ -n "$matched_line" ]]; then
                printf '%s\n' "$matched_line" >> "$out_file"
            else
                # Check if account exists even if non-active
                if zmprov -l ga "$item" zimbraId >/dev/null 2>&1; then
                    printf '%s\n' "${item,,}" >> "$out_file"
                else
                    zb_err "Cannot confirm requested account: $item"
                    return 1
                fi
            fi
        fi
    done
    LC_ALL=C sort -u -o "$out_file" "$out_file"
}

# Export global & per-account LDAP metadata into staging snapshot directory
zb_export_metadata_stage() {
    local stage_dir="$1"
    local scope_mode="$2"
    local scope_values="$3"

    zb_mkdir_secure \
        "$stage_dir" \
        "$stage_dir/domains" \
        "$stage_dir/admins" \
        "$stage_dir/dl" \
        "$stage_dir/accounts" \
        "$stage_dir/passwords" \
        "$stage_dir/attributes" \
        "$stage_dir/aliases" \
        "$stage_dir/signatures" \
        "$stage_dir/filters" \
        "$stage_dir/mailboxes" || return 1

    zb_log "Exporting domains, administrators, and distribution lists..."
    local all_doms
    all_doms="$(mktemp "$ZB_RUN_DIR/.doms.XXXXXX")" || return 1
    local gad_raw=""
    gad_raw="$(zmprov -l gad 2>/dev/null)" || { rm -f -- "$all_doms"; return 1; }
    if [[ -n "$gad_raw" ]]; then
        printf '%s\n' "$gad_raw" | tr -d '\r' | awk 'NF' | LC_ALL=C sort -u > "$all_doms"
    else
        : > "$all_doms"
    fi

    if [[ "$scope_mode" == "domains" ]]; then
        : > "$stage_dir/domains/domains.txt"
        local -a dlist=()
        local d d_hit
        IFS=',' read -r -a dlist <<< "$scope_values"
        for d in "${dlist[@]+"${dlist[@]}"}"; do
            d="$(zb_trim "$d")"
            d_hit="$(grep -Fix -m 1 -- "$d" "$all_doms" 2>/dev/null || true)"
            [[ -n "$d_hit" ]] && printf '%s\n' "$d_hit" >> "$stage_dir/domains/domains.txt"
        done
    elif [[ "$scope_mode" == "accounts" ]]; then
        : > "$stage_dir/domains/domains.txt"
        local -a alist=()
        local a d d_hit
        IFS=',' read -r -a alist <<< "$scope_values"
        for a in "${alist[@]+"${alist[@]}"}"; do
            a="$(zb_trim "$a")"
            d="${a#*@}"
            if [[ -n "$d" && "$d" != "$a" ]]; then
                d_hit="$(grep -Fix -m 1 -- "$d" "$all_doms" 2>/dev/null || true)"
                [[ -n "$d_hit" ]] && printf '%s\n' "$d_hit" >> "$stage_dir/domains/domains.txt"
            fi
        done
        LC_ALL=C sort -u -o "$stage_dir/domains/domains.txt" "$stage_dir/domains/domains.txt"
    else
        cp -f -- "$all_doms" "$stage_dir/domains/domains.txt"
    fi
    rm -f -- "$all_doms"

    # Batch-export domains via 1 single `zmprov -l -f` JVM when multiple domains exist
    local dom dom_total=0
    if [[ -s "$stage_dir/domains/domains.txt" ]]; then
        dom_total="$(wc -l < "$stage_dir/domains/domains.txt" | awk '{print $1}')"
    fi
    if (( dom_total > 1 )); then
        local dom_bin dom_bout
        dom_bin="$(mktemp "$ZB_RUN_DIR/.dom_batch.XXXXXX")" || return 1
        dom_bout="$(mktemp "$ZB_RUN_DIR/.dom_bout.XXXXXX")" || { rm -f -- "$dom_bin"; return 1; }
        awk 'NF { print "gd " $1 }' "$stage_dir/domains/domains.txt" > "$dom_bin"
        zmprov -l -f "$dom_bin" </dev/null > "$dom_bout" 2>/dev/null || true
        if [[ -s "$dom_bout" ]]; then
            awk -v dom_file="$stage_dir/domains/domains.txt" -v out_dir="$stage_dir/domains" '
                BEGIN {
                    while ((getline d < dom_file) > 0) {
                        sub(/\r$/, "", d)
                        if (d != "") wanted[d] = 1
                    }
                    close(dom_file)
                    cur_out = ""
                }
                {
                    line = $0
                    sub(/\r$/, "", line)
                    had_prompt = (line ~ /^prov>[ \t]*/)
                    sub(/^(prov>[ \t]*)+/, "", line)
                    if (line ~ /^ERROR:/) {
                        if (cur_out != "") { close(cur_out); cur_out = "" }
                        next
                    }
                    if ((had_prompt || cur_out == "") && line ~ /^gd[ \t]+/) next
                    if (line ~ /^# name /) {
                        if (cur_out != "") close(cur_out)
                        split(line, parts, /[ \t]+/)
                        if (parts[3] != "" && (parts[3] in wanted)) {
                            cur_out = out_dir "/" parts[3] ".ldif"
                            print line > cur_out
                        } else {
                            cur_out = ""
                        }
                        next
                    }
                    if (cur_out != "") print line > cur_out
                }
                END { if (cur_out != "") close(cur_out) }
            ' "$dom_bout"
        fi
        rm -f -- "$dom_bin" "$dom_bout"
    fi
    while IFS= read -r dom <&3; do
        [[ -n "$dom" ]] || continue
        if [[ ! -s "$stage_dir/domains/${dom}.ldif" ]]; then
            zmprov -l gd "$dom" </dev/null > "$stage_dir/domains/${dom}.ldif" 2>/dev/null || return 1
        fi
    done 3< "$stage_dir/domains/domains.txt"

    zmprov -l gaaa </dev/null 2>/dev/null | tr -d '\r' | LC_ALL=C sort -u > "$stage_dir/admins/admins.txt" || return 1

    local all_dls
    all_dls="$(mktemp "$ZB_RUN_DIR/.dls.XXXXXX")" || return 1
    zmprov -l gadl </dev/null 2>/dev/null | tr -d '\r' | LC_ALL=C sort -u > "$all_dls" || return 1
    : > "$stage_dir/dl/distribution_lists.txt"
    local dl
    while IFS= read -r dl <&3; do
        [[ -n "$dl" ]] || continue
        if [[ "$scope_mode" == "domains" || "$scope_mode" == "accounts" ]]; then
            local dl_dom="${dl#*@}"
            grep -Fixq -- "$dl_dom" "$stage_dir/domains/domains.txt" || continue
        fi
        printf '%s\n' "$dl" >> "$stage_dir/dl/distribution_lists.txt"
    done 3< "$all_dls"
    rm -f -- "$all_dls"

    # Batch-export Distribution Lists via 1 single `zmprov -l -f` JVM when multiple DLs exist
    local dl_total=0
    if [[ -s "$stage_dir/dl/distribution_lists.txt" ]]; then
        dl_total="$(wc -l < "$stage_dir/dl/distribution_lists.txt" | awk '{print $1}')"
    fi
    if (( dl_total > 1 )); then
        local dl_bin dl_bout
        dl_bin="$(mktemp "$ZB_RUN_DIR/.dl_batch.XXXXXX")" || return 1
        dl_bout="$(mktemp "$ZB_RUN_DIR/.dl_bout.XXXXXX")" || { rm -f -- "$dl_bin"; return 1; }
        awk 'NF { print "gdl " $1 }' "$stage_dir/dl/distribution_lists.txt" > "$dl_bin"
        zmprov -l -f "$dl_bin" </dev/null > "$dl_bout" 2>/dev/null || true
        if [[ -s "$dl_bout" ]]; then
            awk -v dl_file="$stage_dir/dl/distribution_lists.txt" -v out_dir="$stage_dir/dl" '
                BEGIN {
                    while ((getline g < dl_file) > 0) {
                        sub(/\r$/, "", g)
                        if (g != "") wanted[g] = 1
                    }
                    close(dl_file)
                    cur_out = ""
                }
                {
                    line = $0
                    sub(/\r$/, "", line)
                    had_prompt = (line ~ /^prov>[ \t]*/)
                    sub(/^(prov>[ \t]*)+/, "", line)
                    if (line ~ /^ERROR:/) {
                        if (cur_out != "") { close(cur_out); cur_out = "" }
                        next
                    }
                    if ((had_prompt || cur_out == "") && line ~ /^gdl[ \t]+/) next
                    if (line ~ /^# (distributionList|name) /) {
                        if (cur_out != "") close(cur_out)
                        split(line, parts, /[ \t]+/)
                        if (parts[3] != "" && (parts[3] in wanted)) {
                            cur_out = out_dir "/" parts[3] ".ldif"
                            print line > cur_out
                        } else {
                            cur_out = ""
                        }
                        next
                    }
                    if (cur_out != "") print line > cur_out
                }
                END { if (cur_out != "") close(cur_out) }
            ' "$dl_bout"
        fi
        rm -f -- "$dl_bin" "$dl_bout"
    fi

    while IFS= read -r dl <&3; do
        [[ -n "$dl" ]] || continue
        if [[ ! -s "$stage_dir/dl/${dl}.ldif" ]]; then
            zmprov -l gdl "$dl" </dev/null > "$stage_dir/dl/${dl}.ldif" 2>/dev/null || true
        fi
        # Extract structured DL attributes, aliases, and members from LDIF
        zb_extract_dl_artifacts "$stage_dir/dl/${dl}.ldif" "$stage_dir" "$dl" || true
        # Fallback to gdlm only if members were not already populated by gdl (and DL is not explicitly empty)
        if [[ ! -s "$stage_dir/dl/${dl}.members" ]] && ! grep -q 'memberCount=0' "$stage_dir/dl/${dl}.ldif" 2>/dev/null; then
            zmprov -l gdlm "$dl" </dev/null 2>/dev/null | tr -d '\r' | awk '!/^#/ && /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z][A-Za-z]+$/' > "$stage_dir/dl/${dl}.members" || true
        fi
    done 3< "$stage_dir/dl/distribution_lists.txt"

    local all_acc
    all_acc="$(mktemp "$ZB_RUN_DIR/.all_acc.XXXXXX")" || return 1
    zb_list_active_accounts "$all_acc" || { rm -f -- "$all_acc"; return 1; }
    zb_filter_accounts_by_scope "$all_acc" "$stage_dir/accounts/active_accounts.txt" "$scope_mode" "$scope_values" || return 1
    rm -f -- "$all_acc"

    # Strictly exclude distribution lists / groups so they are never processed as mailbox accounts
    if [[ -s "$stage_dir/dl/distribution_lists.txt" && -s "$stage_dir/accounts/active_accounts.txt" ]]; then
        local filtered_acc
        filtered_acc="$(mktemp "$ZB_RUN_DIR/.filtered_acc.XXXXXX")"
        grep -Fvxf "$stage_dir/dl/distribution_lists.txt" "$stage_dir/accounts/active_accounts.txt" > "$filtered_acc" || true
        mv -f -- "$filtered_acc" "$stage_dir/accounts/active_accounts.txt"
    fi

    if [[ ! -s "$stage_dir/accounts/active_accounts.txt" ]]; then
        zb_err "No active accounts matched backup scope ($scope_mode ${scope_values})."
        return 1
    fi

    local total_acc idx=0 email exported_count=0
    total_acc="$(wc -l < "$stage_dir/accounts/active_accounts.txt" | awk '{print $1}')"
    zb_log "Exporting LDAP metadata, password hashes, signatures, and Sieve filters for $total_acc account(s)..."

    local valid_acc_tmp sig_accs_tmp
    valid_acc_tmp="$(mktemp "$ZB_RUN_DIR/.valid_accs.XXXXXX")" || return 1
    sig_accs_tmp="$(mktemp "$ZB_RUN_DIR/.sig_accs.XXXXXX")" || { rm -f -- "$valid_acc_tmp"; return 1; }

    # High-performance batch export via zmprov -l -f
    # Launches 1 single JVM command for all accounts instead of spawning 140+ separate JVM processes
    local batch_file batch_out batch_ok=0
    batch_file="$(mktemp "$ZB_RUN_DIR/.zmprov_ga_batch.XXXXXX")" || { rm -f -- "$valid_acc_tmp" "$sig_accs_tmp"; return 1; }
    batch_out="$(mktemp "$ZB_RUN_DIR/.zmprov_ga_out.XXXXXX")" || { rm -f -- "$valid_acc_tmp" "$sig_accs_tmp" "$batch_file"; return 1; }

    awk '{ print "ga " $1 }' "$stage_dir/accounts/active_accounts.txt" > "$batch_file"

    zmprov -l -f "$batch_file" </dev/null > "$batch_out" 2>/dev/null || true
    if [[ -s "$batch_out" ]]; then
        awk -v wanted_file="$stage_dir/accounts/active_accounts.txt" -v out_dir="$stage_dir/accounts" '
            BEGIN {
                while ((getline a < wanted_file) > 0) {
                    sub(/\r$/, "", a)
                    if (a != "") wanted[a] = 1
                }
                close(wanted_file)
                cur_out = ""
            }
            {
                line = $0
                sub(/\r$/, "", line)
                # Real zmprov -f prefixes output lines with "prov> " prompts
                had_prompt = (line ~ /^prov>[ \t]*/)
                sub(/^(prov>[ \t]*)+/, "", line)
                if (line ~ /^ERROR:/) {
                    if (cur_out != "") { close(cur_out); cur_out = "" }
                    next
                }
                if ((had_prompt || cur_out == "") && line ~ /^ga[ \t]+/) next
                if (line ~ /^# name /) {
                    split(line, parts, /[ \t]+/)
                    cur_email = parts[3]
                    if (cur_email != "" && (cur_email in wanted)) {
                        if (cur_out != "") close(cur_out)
                        cur_out = out_dir "/" cur_email ".ldif"
                        print line > cur_out
                        next
                    }
                    # Ignore spurious "# name ..." inside Sieve filters/OOO text
                }
                if (cur_out != "") print line > cur_out
            }
            END {
                if (cur_out != "") close(cur_out)
            }
        ' "$batch_out"
    fi
    rm -f -- "$batch_file" "$batch_out"

    # Extract artifacts for batch-exported accounts AND automatically fallback per-account
    # if zmprov -l -f failed partway through and omitted any active_accounts.txt entries.
    local missing_ga_cnt=0
    while IFS= read -r email <&3; do
        [[ -n "$email" ]] || continue
        idx=$((idx + 1))
        local ldif_path="$stage_dir/accounts/${email}.ldif"
        if [[ ! -s "$ldif_path" ]]; then
            missing_ga_cnt=$((missing_ga_cnt + 1))
            if ! zmprov -l ga "$email" </dev/null > "$ldif_path" 2>/dev/null || [[ ! -s "$ldif_path" ]]; then
                zb_warn "Skipping non-account address or inaccessible mailbox: $email"
                rm -f -- "$ldif_path"
                continue
            fi
        fi
        if ! zb_extract_account_artifacts "$ldif_path" "$stage_dir" "$email"; then
            zb_warn "Warning extracting artifacts for account: $email"
        fi
        # Anchor with ':' so COS defaults like zimbraPrefMailSignatureStyle do not falsely match
        if grep -qiE '^(zimbraSignatureId|zimbraPrefDefaultSignatureId|zimbraPrefForwardReplySignatureId|zimbraPrefMailSignature|zimbraPrefMailSignatureHTML):' "$ldif_path"; then
            printf '%s\n' "$email" >> "$sig_accs_tmp"
        fi
        printf '%s\n' "$email" >> "$valid_acc_tmp"
        exported_count=$((exported_count + 1))
    done 3< "$stage_dir/accounts/active_accounts.txt"

    if [[ -s "$sig_accs_tmp" ]]; then
        local sig_cnt=0
        sig_cnt="$(wc -l < "$sig_accs_tmp" | awk '{print $1}')"
        zb_log "Exporting email signatures for ${sig_cnt} account(s)..."
        zb_export_signatures_batch "$sig_accs_tmp" "$stage_dir/signatures" || return 1
    fi
    rm -f -- "$sig_accs_tmp"

    if (( exported_count != total_acc )); then
        rm -f -- "$valid_acc_tmp"
        zb_err "Incomplete LDAP export ($exported_count/$total_acc). Preserving existing recovery points."
        return 1
    fi
    zb_log "Exported LDAP metadata for ${exported_count}/${total_acc} account(s)."
    mv -f -- "$valid_acc_tmp" "$stage_dir/accounts/active_accounts.txt" || return 1

    return 0
}

# Identify accounts in acc_file that do NOT yet have any mailbox archive (.tgz or .empty)
# in any prior step of the active chain (e.g. newly created accounts or accounts whose
# mailbox export failed on a prior partial-success step), so they are exported as `full`.
zb_find_unarchived_chain_accounts() (
    set -o pipefail
    local acc_file="$1"
    local out_file="$2"
    shift 2
    local -a prior_dirs=("$@")

    : > "$out_file" || return 1
    [[ -s "$acc_file" ]] || return 0
    (( ${#prior_dirs[@]} > 0 )) || return 0

    local d latest_failed=/dev/null
    local -a mailbox_dirs=()
    for d in "${prior_dirs[@]}"; do
        if [[ -d "$d/mailboxes" ]]; then mailbox_dirs+=("$d/mailboxes"); fi
    done
    d="${prior_dirs[$((${#prior_dirs[@]} - 1))]}"
    if [[ -f "$d/accounts/failed_accounts.txt" ]]; then latest_failed="$d/accounts/failed_accounts.txt"; fi

    # Keep only currently selected accounts in memory. An explicit failure in
    # the latest step takes precedence over an older archive for that account.
    {
        if (( ${#mailbox_dirs[@]} > 0 )); then
            find "${mailbox_dirs[@]}" -maxdepth 1 -type f \( -name '*.tgz' -o -name '*.empty' \) -printf '%f\n'
        fi
    } | LC_ALL=C awk '
        FILENAME == ARGV[1] { pending[$0] = 1; next }
        FILENAME == ARGV[2] {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "")
            if ($0 in pending) pending[$0] = 2
            next
        }
        {
            sub(/\.(tgz|empty)$/, "")
            if (($0 in pending) && pending[$0] == 1) delete pending[$0]
        }
        END { for (account in pending) print account }
    ' "$acc_file" "$latest_failed" - | LC_ALL=C sort > "$out_file"
)

# Single account worker invoked in background for parallel mailbox export
zb_backup_mailbox_worker() {
    # Close inherited lock FD 9 and saved stdio FDs 7/8 so workers never hold operation.lock open
    exec 9>&- 7>&- 8>&- 2>/dev/null || true
    local idx="$1"
    local total="$2"
    local email="$3"
    local stage_dir="$4"
    local step_type="$5"
    local cp_from="$6"
    local auth_cfg="$7"
    local fail_dir="$8"
    local promoted_full="${9:-0}"

    local out_tgz="$stage_dir/mailboxes/${email}.tgz"
    local exp_rc=0
    zb_export_mailbox_archive "$email" "$out_tgz" "$step_type" "$cp_from" "$auth_cfg" || exp_rc=$?
    if (( exp_rc == 0 )); then
        : > "$fail_dir/${idx}.ok"
        if [[ -f "$out_tgz" ]]; then
            local sz
            sz="$(wc -c < "$out_tgz" | awk '{print $1}')"
            if (( promoted_full == 1 )); then
                zb_log "  [OK] ($idx/$total) $email ($(zb_human_bytes "$sz") - initial full for new/unarchived account)"
            else
                zb_log "  [OK] ($idx/$total) $email ($(zb_human_bytes "$sz"))"
            fi
        else
            zb_log "  [OK] ($idx/$total) $email (incremental: no new items)"
        fi
    elif (( exp_rc == 2 )); then
        printf '%s\n' "$email" > "$fail_dir/${idx}.gone"
        zb_log "  [WARN] ($idx/$total) $email - account deleted during backup, skipping"
    else
        local reason_sfx=""
        [[ -n "${ZB_LAST_EXPORT_ERR:-}" ]] && reason_sfx=" [${ZB_LAST_EXPORT_ERR}]"
        zb_log "  [FAIL] ($idx/$total) $email - mailbox export failed after 3 attempts${reason_sfx}"
        printf '%s\n' "$email" > "$fail_dir/${idx}.fail"
    fi
}

zb_export_mailboxes_parallel() {
    local stage_dir="$1"
    local step_type="$2"
    local cp_from="$3"
    local parallel_limit="$4"
    local force_full_accs_file="${5:-}"

    ZB_MBOX_PARTIAL_FAIL_COUNT=0
    ZB_MBOX_PARTIAL_FAIL_LIST=""

    local acc_file="$stage_dir/accounts/active_accounts.txt"
    local total
    total="$(wc -l < "$acc_file" | awk '{print $1}')"

    # Pre-detect and export port, scheme & host configuration once so background worker subshells
    # never repeatedly spawn `zmprov` or `zmhostname` processes (eliminating 350+ JVM invocations)
    export ZB_SERVER_HOST="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    export ZB_SOAP_SSL_CACHE_ALLOW=1
    zb_resolve_rest_endpoint
    export ZB_ADMIN_PORT="$(zb_detect_admin_port)"

    # Prepare shared admin auth config (refreshed per batch / elapsed age)
    zb_ensure_auth_cfg 1 || zb_log "WARNING: Could not acquire ZM_ADMIN_AUTH_TOKEN; falling back to zmmailbox CLI."

    local fail_dir
    fail_dir="$(mktemp -d "$ZB_RUN_DIR/.workers_fail.XXXXXX")" || return 1

    if [[ "$step_type" == incr && -s "$force_full_accs_file" ]]; then
        cp -- "$force_full_accs_file" "$stage_dir/accounts/full_accounts.txt" || return 1
    fi
    local same_zimbra_fs=0
    zb_same_filesystem "$stage_dir" "$ZB_ZIMBRA_HOME" && same_zimbra_fs=1 || true

    zb_log "Exporting mailboxes ($step_type) for $total account(s) with $parallel_limit parallel worker(s)..."

    ZB_ACTIVE_WORKER_PIDS=()
    local -a pids=()
    local -A pid_idx=() pid_email=() idx_email=()
    local idx=0 email batch_counter=0 now_ts=0 aborted_fast=0 w_pid="" w_rc=0 w_idx="" w_em=""
    local initial_success=0 fail_fast_limit="${ZB_FAIL_FAST_THRESHOLD:-8}"
    [[ "$fail_fast_limit" =~ ^[0-9]+$ ]] || fail_fast_limit=8
    while IFS= read -r email <&3; do
        [[ -n "$email" ]] || continue
        idx=$((idx + 1))
        batch_counter=$((batch_counter + 1))
        idx_email["$idx"]="$email"

        # Fail-fast circuit breaker: if first N accounts all fail with 0 successes, abort early
        if (( initial_success == 0 && fail_fast_limit > 0 && idx > fail_fast_limit )); then
            shopt -s nullglob
            local -a cur_oks=("$fail_dir"/*.ok)
            local -a cur_fails=("$fail_dir"/*.fail)
            shopt -u nullglob
            if (( ${#cur_oks[@]} > 0 )); then initial_success=1; fi
            if (( ${#cur_oks[@]} == 0 && ${#cur_fails[@]} >= fail_fast_limit )); then
                zb_log "ERROR: Fail-fast triggered after ${#cur_fails[@]} consecutive mailbox export failures with 0 successes (systemic auth/SSL/connectivity issue)."
                zb_terminate_active_workers
                pids=()
                aborted_fast=1
                break
            fi
        fi

        # Re-check free disk space on EVERY account when sharing /opt/zimbra disk, or every 10 accounts otherwise
        if (( same_zimbra_fs == 1 || (idx > 1 && (idx - 1) % 10 == 0) )); then
            if ! zb_check_disk_space "$stage_dir" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB"; then
                zb_terminate_active_workers
                rm -rf -- "$fail_dir"
                return 1
            fi
        fi

        # Refresh admin auth token if older than 1 hour without blocking running workers
        now_ts="$(date +%s)"
        if (( ZB_AUTH_TOKEN_TIME > 0 && (now_ts - ZB_AUTH_TOKEN_TIME) >= 3600 )); then
            zb_ensure_auth_cfg 1 || true
        fi

        local acct_step_type="$step_type"
        local acct_cp_from="$cp_from"
        local acct_promoted=0
        if [[ "$step_type" == "incr" && -n "$force_full_accs_file" && -s "$force_full_accs_file" ]]; then
            if grep -Fxq -- "$email" "$force_full_accs_file"; then
                acct_step_type="full"
                acct_cp_from="0"
                acct_promoted=1
            fi
        fi

        zb_backup_mailbox_worker "$idx" "$total" "$email" "$stage_dir" "$acct_step_type" "$acct_cp_from" "${ZB_AUTH_CFG_FILE:-}" "$fail_dir" "$acct_promoted" &
        w_pid="$!"
        pids+=("$w_pid")
        pid_idx["$w_pid"]="$idx"
        pid_email["$w_pid"]="$email"
        ZB_ACTIVE_WORKER_PIDS=("${pids[@]}")

        while (( ${#pids[@]} >= parallel_limit )); do
            local -a still_running=()
            local found_exited=0 p
            for p in "${pids[@]}"; do
                if kill -0 "$p" 2>/dev/null; then
                    still_running+=("$p")
                else
                    w_rc=0
                    wait "$p" || w_rc=$?
                    w_idx="${pid_idx[$p]:-}"
                    w_em="${pid_email[$p]:-}"
                    if [[ -n "$w_idx" && ! -f "$fail_dir/${w_idx}.ok" && ! -f "$fail_dir/${w_idx}.fail" && ! -f "$fail_dir/${w_idx}.gone" ]]; then
                        zb_log "  [FAIL] (${w_idx}/$total) ${w_em} - worker exited abnormally (rc=${w_rc})"
                        printf '%s\n' "${w_em:-unknown}" > "$fail_dir/${w_idx}.fail"
                    fi
                    found_exited=1
                fi
            done
            pids=("${still_running[@]+"${still_running[@]}"}")
            ZB_ACTIVE_WORKER_PIDS=("${pids[@]+"${pids[@]}"}")
            if (( found_exited == 0 && ${#pids[@]} >= parallel_limit )); then
                sleep 0.2
            fi
        done
    done 3< "$acc_file"

    while (( ${#pids[@]} > 0 )); do
        local -a still_running=()
        local found_exited=0 rem_pid
        for rem_pid in "${pids[@]}"; do
            if kill -0 "$rem_pid" 2>/dev/null; then
                still_running+=("$rem_pid")
            else
                w_rc=0
                wait "$rem_pid" || w_rc=$?
                w_idx="${pid_idx[$rem_pid]:-}"
                w_em="${pid_email[$rem_pid]:-}"
                if [[ -n "$w_idx" && ! -f "$fail_dir/${w_idx}.ok" && ! -f "$fail_dir/${w_idx}.fail" && ! -f "$fail_dir/${w_idx}.gone" ]]; then
                    zb_log "  [FAIL] (${w_idx}/$total) ${w_em} - worker exited abnormally (rc=${w_rc})"
                    printf '%s\n' "${w_em:-unknown}" > "$fail_dir/${w_idx}.fail"
                fi
                found_exited=1
            fi
        done
        pids=("${still_running[@]+"${still_running[@]}"}")
        ZB_ACTIVE_WORKER_PIDS=("${pids[@]+"${pids[@]}"}")
        if (( found_exited == 0 && ${#pids[@]} > 0 )); then
            sleep 0.2
        fi
    done
    ZB_ACTIVE_WORKER_PIDS=()

    # Verify every launched account index has an explicit .ok / .fail / .gone marker
    local chk_i
    for (( chk_i=1; chk_i<=idx; chk_i++ )); do
        if [[ ! -f "$fail_dir/${chk_i}.ok" && ! -f "$fail_dir/${chk_i}.fail" && ! -f "$fail_dir/${chk_i}.gone" ]]; then
            printf '%s\n' "${idx_email[$chk_i]:-unknown}" > "$fail_dir/${chk_i}.fail"
        fi
    done

    shopt -s nullglob
    local -a oks=("$fail_dir"/*.ok)
    local -a fails=("$fail_dir"/*.fail)
    local -a gones=("$fail_dir"/*.gone)
    shopt -u nullglob

    # Prune accounts that were deleted on Zimbra mid-backup so active_accounts.txt & manifest remain consistent
    if (( ${#gones[@]} > 0 )); then
        local gone_list_tmp kept_acc_tmp gone_em
        gone_list_tmp="$(mktemp "$ZB_RUN_DIR/.gone_accs.XXXXXX")"
        kept_acc_tmp="$(mktemp "$ZB_RUN_DIR/.kept_accs.XXXXXX")"
        cat "$fail_dir"/*.gone > "$gone_list_tmp"
        grep -Fvxf "$gone_list_tmp" "$acc_file" > "$kept_acc_tmp" || true
        mv -f -- "$kept_acc_tmp" "$acc_file"
        while IFS= read -r gone_em; do
            [[ -n "$gone_em" ]] || continue
            rm -f -- \
                "$stage_dir/accounts/${gone_em}.ldif" \
                "$stage_dir/passwords/${gone_em}.shadow" \
                "$stage_dir/attributes/${gone_em}.attrs" \
                "$stage_dir/aliases/${gone_em}.txt" \
                "$stage_dir/signatures/${gone_em}.sigs" \
                "$stage_dir/filters/${gone_em}.sieve" \
                "$stage_dir/filters/${gone_em}.out.sieve" \
                "$stage_dir/mailboxes/${gone_em}.tgz" \
                "$stage_dir/mailboxes/${gone_em}.empty" 2>/dev/null || true
        done < "$gone_list_tmp"
        rm -f -- "$gone_list_tmp"
    fi

    local ok_cnt="${#oks[@]}"
    local fail_cnt="${#fails[@]}"
    local gone_cnt="${#gones[@]}"
    if (( ok_cnt == 0 && gone_cnt == total )); then
        rm -rf -- "$fail_dir"
        zb_err "No successful mailbox export. Preserving the previous snapshot."
        return 1
    fi
    if (( fail_cnt > 0 || aborted_fast == 1 || (ok_cnt + gone_cnt) < total )); then
        local failed_emails=""
        if (( fail_cnt > 0 )); then
            failed_emails="$(cat "$fail_dir"/*.fail | tr '\n' ' ')"
            failed_emails="$(zb_trim "$failed_emails")"
        fi
        if (( aborted_fast == 1 || ok_cnt == 0 || "${ZB_STRICT_MAILBOX_FAIL:-0}" == "1" || (ok_cnt + fail_cnt + gone_cnt) < total )); then
            rm -rf -- "$fail_dir"
            if (( aborted_fast == 1 )); then
                zb_err "Mailbox export aborted early (fail-fast after ${fail_cnt}/${total} consecutive failures): ${failed_emails}"
            else
                zb_err "Mailbox export failed for ${fail_cnt}/${total} account(s): ${failed_emails}"
            fi
            return 1
        fi

        # Partial-success tolerance: preserve all healthy account backups, record failed accounts,
        # alert admin with [WARN], and automatically retry failed accounts as Full on next run.
        cat "$fail_dir"/*.fail | LC_ALL=C sort -u > "$stage_dir/accounts/failed_accounts.txt" || return 1
        rm -rf -- "$fail_dir"
        ZB_MBOX_PARTIAL_FAIL_COUNT="$fail_cnt"
        ZB_MBOX_PARTIAL_FAIL_LIST="$failed_emails"
        zb_log "WARNING: Partial mailbox export (${ok_cnt} succeeded, ${fail_cnt} failed: ${failed_emails}). Keeping ${ok_cnt} valid mailbox backup(s); review the recovery instructions for this backup mode."
        return 0
    fi

    rm -rf -- "$fail_dir"
    return 0
}

# Zimbra's archive reader consumes each .meta immediately before its data entry.
zb_pack_mailbox_dir() (
    set -o pipefail
    local work_dir="$1"
    local out_tgz="$2"
    if ! find "$work_dir" -mindepth 1 -printf '%y%P\0' |
        LC_ALL=C sort -z -k1.2 |
        LC_ALL=C awk '
            BEGIN { RS = ORS = sprintf("%c", 0) }
            {
                path = substr($0, 2)
                kind = substr($0, 1, 1)
                if (kind == "d") { dirs[++nd] = path; next }
                if (kind != "f" || path ~ /\.err$/) { bad = 1; exit 1 }
                key = path
                if (sub(/\.meta$/, "", key)) {
                    meta[key] = path
                    has_meta = 1
                } else {
                    blob[key] = path
                }
                if (!(key in seen)) { seen[key] = 1; order[++n] = key }
            }
            END {
                if (bad) exit 1
                if (!has_meta) for (i = 1; i <= nd; i++) print dirs[i]
                for (i = 1; i <= n; i++) {
                    key = order[i]
                    if (key in meta) print meta[key]
                    else if (has_meta) exit 1
                    if (key in blob) print blob[key]
                }
            }
        ' | tar -czf "$out_tgz" -C "$work_dir" --no-recursion --null -T -; then
        zb_err "Could not pack mailbox archive with intact Zimbra item metadata: ${out_tgz##*/}"
        return 1
    fi
)

# Helper: extract mailbox tar.gz safely with writable permissions so later delta layers can overwrite
zb_extract_mailbox_layer() {
    local src_tgz="$1"
    local work_dir="$2"
    local tar_err=""
    if ! tar --overwrite -xzf "$src_tgz" -C "$work_dir" 2>/dev/null; then
        if ! tar_err="$(tar -xzf "$src_tgz" -C "$work_dir" 2>&1)"; then
            [[ -n "$tar_err" ]] && zb_warn "tar extract error (${src_tgz##*/}): $(zb_sanitize_line "$tar_err")"
            return 1
        fi
    fi
    chmod -R u+w -- "$work_dir" 2>/dev/null || true
    return 0
}

# Merge a base mailbox archive and an incremental delta archive into an updated full archive
# Uses the backup storage directory (parent of out_tgz) instead of /var ($ZB_RUN_DIR) so large
# mailboxes never exhaust OS root/var disk space.
zb_merge_mailbox_archives() {
    local base_tgz="$1"
    local incr_tgz="$2"
    local out_tgz="$3"

    if [[ ! -f "$incr_tgz" ]]; then
        if [[ -f "$base_tgz" ]]; then
            ln "$base_tgz" "$out_tgz" 2>/dev/null || cp -p -- "$base_tgz" "$out_tgz" || return 1
        fi
        return 0
    fi

    if [[ ! -f "$base_tgz" ]]; then
        ln "$incr_tgz" "$out_tgz" 2>/dev/null || cp -p -- "$incr_tgz" "$out_tgz" || return 1
        return 0
    fi

    local work_base="${out_tgz%/*}"
    [[ -d "$work_base" && -w "$work_base" ]] || work_base="$ZB_RUN_DIR"
    local work_dir
    work_dir="$(mktemp -d "${work_base}/.merge_box.XXXXXX")" || return 1
    if ! zb_extract_mailbox_layer "$base_tgz" "$work_dir"; then
        zb_err "Corrupted base archive during mailbox merge: $base_tgz"
        rm -rf -- "$work_dir"
        return 1
    fi
    if ! zb_extract_mailbox_layer "$incr_tgz" "$work_dir"; then
        zb_err "Corrupted delta archive during mailbox merge: $incr_tgz"
        rm -rf -- "$work_dir"
        return 1
    fi
    if ! zb_pack_mailbox_dir "$work_dir" "$out_tgz"; then
        zb_err "Failed to recompress merged mailbox archive: $out_tgz"
        rm -rf -- "$work_dir"
        return 1
    fi
    rm -rf -- "$work_dir"
    return 0
}

# Synthesize a single account mailbox archive by combining base and incremental steps in order
zb_synthesize_account_mailbox() {
    local email="$1"
    local out_tgz="$2"
    shift 2
    local -a src_dirs=("$@")

    local -a tgz_list=()
    local d tgz_file empty_file has_empty=0
    for d in "${src_dirs[@]+"${src_dirs[@]}"}"; do
        tgz_file="$d/mailboxes/${email}.tgz"
        empty_file="$d/mailboxes/${email}.empty"
        if [[ -f "$tgz_file" ]]; then
            tgz_list+=("$tgz_file")
        elif [[ -f "$empty_file" ]]; then
            has_empty=1
        fi
    done

    # Case 1: Account has 0 tar archives across the whole chain.
    # Only touch .empty if at least one step genuinely produced .empty (do NOT turn failed exports into .empty!).
    if (( ${#tgz_list[@]} == 0 )); then
        if (( has_empty == 1 )); then
            touch "${out_tgz%.tgz}.empty"
            return 0
        fi
        return 1
    fi

    # Case 2: Only 1 archive exists across all sources (unchanged since base, or only in 1 incr)
    if (( ${#tgz_list[@]} == 1 )); then
        local single_tgz="${tgz_list[0]}"
        tar -tzf "$single_tgz" >/dev/null 2>&1 || return 1
        ln "$single_tgz" "$out_tgz" 2>/dev/null || cp -p -- "$single_tgz" "$out_tgz" || return 1
        return 0
    fi

    # Case 3: Exactly 2 archives -> merge directly
    if (( ${#tgz_list[@]} == 2 )); then
        zb_merge_mailbox_archives "${tgz_list[0]}" "${tgz_list[1]}" "$out_tgz"
        return $?
    fi

    # Case 4: 3 or more archives -> unpack sequentially on backup storage and recompress
    local work_base="${out_tgz%/*}"
    [[ -d "$work_base" && -w "$work_base" ]] || work_base="$ZB_RUN_DIR"
    local work_dir
    work_dir="$(mktemp -d "${work_base}/.synth_box.XXXXXX")" || return 1

    local tgz_item
    for tgz_item in "${tgz_list[@]}"; do
        if ! zb_extract_mailbox_layer "$tgz_item" "$work_dir"; then
            zb_err "Corrupted archive while synthesizing mailbox for $email: $tgz_item"
            rm -rf -- "$work_dir"
            return 1
        fi
    done

    if ! zb_pack_mailbox_dir "$work_dir" "$out_tgz"; then
        zb_err "Failed to compress synthesized mailbox for $email"
        rm -rf -- "$work_dir"
        return 1
    fi

    rm -rf -- "$work_dir"
    return 0
}

# Worker for background mailbox synthesis
zb_synthesize_account_worker() {
    exec 9>&- 7>&- 8>&- 2>/dev/null || true
    local idx="$1"
    local total="$2"
    local email="$3"
    local stage_dir="$4"
    local fail_dir="$5"
    shift 5
    local -a src_dirs=("$@")

    local out_tgz="$stage_dir/mailboxes/${email}.tgz"
    if zb_synthesize_account_mailbox "$email" "$out_tgz" "${src_dirs[@]+"${src_dirs[@]}"}"; then
        : > "$fail_dir/${idx}.ok"
        if [[ -f "$out_tgz" ]]; then
            local sz
            sz="$(wc -c < "$out_tgz" 2>/dev/null | awk '{print $1}')"
            zb_log "  [OK] ($idx/$total) $email (synthesized $(zb_human_bytes "$sz"))"
        else
            zb_log "  [OK] ($idx/$total) $email (synthesized: no items)"
        fi
    else
        zb_log "  [FAIL] ($idx/$total) $email - mailbox synthesis failed"
        printf '%s\n' "$email" > "$fail_dir/${idx}.fail"
    fi
}

# Synthesize all account mailboxes in parallel
zb_synthesize_mailboxes_parallel() {
    local stage_dir="$1"
    local parallel_limit="$2"
    shift 2
    local -a src_dirs=("$@")

    zb_mkdir_secure "$stage_dir/mailboxes" || return 1
    local acc_file="$stage_dir/accounts/active_accounts.txt"
    if [[ ! -s "$acc_file" ]]; then
        local d f acc
        local tmp_acc
        tmp_acc="$(mktemp "$ZB_RUN_DIR/.synth_accs.XXXXXX")" || return 1
        for d in "${src_dirs[@]+"${src_dirs[@]}"}"; do
            shopt -s nullglob
            for f in "$d/mailboxes"/*.tgz "$d/mailboxes"/*.empty; do
                acc="${f##*/}"
                acc="${acc%.tgz}"
                acc="${acc%.empty}"
                [[ -n "$acc" ]] && printf '%s\n' "$acc" >> "$tmp_acc"
            done
            shopt -u nullglob
        done
        zb_mkdir_secure "$stage_dir/accounts" || return 1
        LC_ALL=C sort -u -o "$stage_dir/accounts/active_accounts.txt" "$tmp_acc"
        rm -f -- "$tmp_acc"
    fi

    local total
    total="$(wc -l < "$acc_file" | awk '{print $1}')"
    if (( total == 0 )); then
        zb_log "No accounts found for mailbox synthesis."
        return 0
    fi

    local fail_dir
    fail_dir="$(mktemp -d "$ZB_RUN_DIR/.synth_fail.XXXXXX")" || return 1

    zb_log "Synthesizing mailboxes for $total account(s) using $parallel_limit parallel worker(s)..."

    ZB_ACTIVE_WORKER_PIDS=()
    local -a pids=()
    local -A pid_idx=() pid_email=() idx_email=()
    local idx=0 email w_pid="" w_rc=0 w_idx="" w_em=""
    while IFS= read -r email <&3; do
        [[ -n "$email" ]] || continue
        idx=$((idx + 1))
        idx_email["$idx"]="$email"

        if ! zb_check_disk_space "$stage_dir" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB"; then
            zb_terminate_active_workers
            rm -rf -- "$fail_dir"
            return 1
        fi

        zb_synthesize_account_worker "$idx" "$total" "$email" "$stage_dir" "$fail_dir" "${src_dirs[@]+"${src_dirs[@]}"}" &
        w_pid="$!"
        pids+=("$w_pid")
        pid_idx["$w_pid"]="$idx"
        pid_email["$w_pid"]="$email"
        ZB_ACTIVE_WORKER_PIDS=("${pids[@]}")

        while (( ${#pids[@]} >= parallel_limit )); do
            local -a still_running=()
            local found_exited=0 p
            for p in "${pids[@]}"; do
                if kill -0 "$p" 2>/dev/null; then
                    still_running+=("$p")
                else
                    w_rc=0
                    wait "$p" || w_rc=$?
                    w_idx="${pid_idx[$p]:-}"
                    w_em="${pid_email[$p]:-}"
                    if [[ -n "$w_idx" && ! -f "$fail_dir/${w_idx}.ok" && ! -f "$fail_dir/${w_idx}.fail" ]]; then
                        zb_log "  [FAIL] (${w_idx}/$total) ${w_em} - synthesis worker exited abnormally (rc=${w_rc})"
                        printf '%s\n' "${w_em:-unknown}" > "$fail_dir/${w_idx}.fail"
                    fi
                    found_exited=1
                fi
            done
            pids=("${still_running[@]+"${still_running[@]}"}")
            ZB_ACTIVE_WORKER_PIDS=("${pids[@]+"${pids[@]}"}")
            if (( found_exited == 0 && ${#pids[@]} >= parallel_limit )); then
                sleep 0.2
            fi
        done
    done 3< "$acc_file"

    while (( ${#pids[@]} > 0 )); do
        local -a still_running=()
        local found_exited=0 rem_pid
        for rem_pid in "${pids[@]}"; do
            if kill -0 "$rem_pid" 2>/dev/null; then
                still_running+=("$rem_pid")
            else
                w_rc=0
                wait "$rem_pid" || w_rc=$?
                w_idx="${pid_idx[$rem_pid]:-}"
                w_em="${pid_email[$rem_pid]:-}"
                if [[ -n "$w_idx" && ! -f "$fail_dir/${w_idx}.ok" && ! -f "$fail_dir/${w_idx}.fail" ]]; then
                    zb_log "  [FAIL] (${w_idx}/$total) ${w_em} - synthesis worker exited abnormally (rc=${w_rc})"
                    printf '%s\n' "${w_em:-unknown}" > "$fail_dir/${w_idx}.fail"
                fi
                found_exited=1
            fi
        done
        pids=("${still_running[@]+"${still_running[@]}"}")
        ZB_ACTIVE_WORKER_PIDS=("${pids[@]+"${pids[@]}"}")
        if (( found_exited == 0 && ${#pids[@]} > 0 )); then
            sleep 0.2
        fi
    done
    ZB_ACTIVE_WORKER_PIDS=()

    local chk_i
    for (( chk_i=1; chk_i<=idx; chk_i++ )); do
        if [[ ! -f "$fail_dir/${chk_i}.ok" && ! -f "$fail_dir/${chk_i}.fail" ]]; then
            printf '%s\n' "${idx_email[$chk_i]:-unknown}" > "$fail_dir/${chk_i}.fail"
        fi
    done

    shopt -s nullglob
    local -a oks=("$fail_dir"/*.ok)
    local -a fails=("$fail_dir"/*.fail)
    shopt -u nullglob
    local ok_cnt="${#oks[@]}"
    local fail_cnt="${#fails[@]}"
    if (( fail_cnt > 0 || ok_cnt < total )); then
        local failed_emails=""
        local -a failed_list=()
        if (( fail_cnt > 0 )); then
            local ff_f ff_em
            for ff_f in "${fails[@]}"; do
                ff_em="$(zb_trim "$(cat "$ff_f" 2>/dev/null || true)")"
                [[ -n "$ff_em" ]] && failed_list+=("$ff_em")
            done
            failed_emails="$(printf '%s ' "${failed_list[@]+"${failed_list[@]}"}")"
            failed_emails="$(zb_trim "$failed_emails")"
        fi

        # Partial-failure tolerance during FFI / Synthetic Full synthesis:
        # If ok_cnt > 0 and every failed synthesis account was already recorded in failed_accounts.txt
        # (from a prior partial mailbox export), preserve healthy mailboxes instead of deadlocking retention.
        local can_tolerate=0
        if (( ok_cnt > 0 && fail_cnt > 0 && (ok_cnt + fail_cnt) == total && ${#failed_list[@]} > 0 )) && [[ -s "$stage_dir/accounts/failed_accounts.txt" ]]; then
            can_tolerate=1
            local fe_chk
            for fe_chk in "${failed_list[@]}"; do
                if ! grep -Fxq -- "$fe_chk" "$stage_dir/accounts/failed_accounts.txt" 2>/dev/null; then
                    can_tolerate=0
                    break
                fi
            done
        fi

        rm -rf -- "$fail_dir"
        if (( can_tolerate == 1 )); then
            zb_log "WARNING: Partial mailbox synthesis (${ok_cnt}/${total} OK, ${fail_cnt} skipped from prior export failure: ${failed_emails}). Preserving failed_accounts.txt for self-healing Full retry."
            if (( ZB_MBOX_PARTIAL_FAIL_COUNT < fail_cnt )); then
                ZB_MBOX_PARTIAL_FAIL_COUNT="$fail_cnt"
                ZB_MBOX_PARTIAL_FAIL_LIST="$failed_emails"
            fi
            return 0
        fi
        zb_err "Mailbox synthesis failed (${ok_cnt}/${total} ok, ${fail_cnt} failed): ${failed_emails}"
        return 1
    fi

    rm -rf -- "$fail_dir"
    return 0
}

# Forever Forward Incremental: merge oldest incremental into base full when restore points exceed KEEP_COUNT
zb_ffi_prune_and_merge() {
    local job_root="$1"
    local keep="$2"
    local phase="$3"   # before | after
    local filter_jid="${4:-}"

    local target_keep="$keep"
    [[ "$phase" == after ]] || return 0

    local -a chains=()
    local c
    while IFS= read -r c; do
        [[ -n "$c" ]] && chains+=("$c")
    done < <(zb_list_valid_chains "$job_root" "$filter_jid")

    if (( ${#chains[@]} == 0 )); then
        return 0
    fi

    if (( ${#chains[@]} > 1 )); then
        local replacement="${chains[$((${#chains[@]} - 1))]}"
        zb_validate_sources "$replacement" || return 1
        [[ "$MF_JOB_ID" == "$filter_jid" && "$MF_HOST" == "$(zb_host_label)" ]] || return 1
        if [[ -n "${ZB_FFI_LAST_FINAL_DIR:-}" ]]; then
            local retained_id="$MF_CHAIN_ID"
            zb_read_manifest_meta "$ZB_FFI_LAST_FINAL_DIR/manifest" || return 1
            [[ "$MF_CHAIN_ID" == "$retained_id" ]] || return 1
        fi
    fi
    # Prune any superseded old FFI chains if --force-full seeded a newer chain (reverse order: incr -> full)
    if (( ${#chains[@]} > 1 )); then
        local ch_i=0 ch_del_cnt=$(( ${#chains[@]} - 1 ))
        while (( ch_i < ch_del_cnt )); do
            local old_chain="${chains[$ch_i]}"
            zb_read_manifest_meta "$old_chain/manifest" || return 1
            [[ "$MF_JOB_ID" == "$filter_jid" && "$MF_HOST" == "$(zb_host_label)" ]] || return 1
            local -a old_steps=()
            local old_step os_i
            while IFS= read -r old_step; do
                [[ -n "$old_step" ]] && old_steps+=("$old_step")
            done < <(zb_list_chain_steps "$old_chain")
            zb_validate_chain "${old_steps[@]}" || return 1
            os_i=$(( ${#old_steps[@]} - 1 ))
            while (( os_i >= 0 )); do
                old_step="${old_steps[$os_i]}"
                if [[ -d "$old_step" && ! -L "$old_step" ]]; then
                    zb_log "Pruning superseded FFI chain step: $old_step"
                    rm -rf -- "$old_step" || return 1
                fi
                os_i=$((os_i - 1))
            done
            if [[ -d "$old_chain" && ! -L "$old_chain" ]]; then
                rm -rf -- "$old_chain" || return 1
            fi
            ch_i=$((ch_i + 1))
        done
    fi

    local base_full="${chains[$((${#chains[@]} - 1))]}"
    zb_read_manifest_meta "$base_full/manifest" 2>/dev/null || true
    local active_chain_id="${MF_CHAIN_ID:-ffi-${filter_jid:-${JOB_ID:-default}}}"
    local -a steps=()
    local s
    while IFS= read -r s; do
        [[ -n "$s" ]] && steps+=("$s")
    done < <(zb_list_chain_steps "$base_full" "$active_chain_id")

    local total_points="${#steps[@]}"
    if (( total_points <= target_keep || total_points < 2 )); then
        return 0
    fi

    zb_log "FFI retention: current restore points ($total_points) exceed target ($target_keep). Rolling forward base full..."

    while (( total_points > target_keep && total_points >= 2 )); do
        base_full="${steps[0]}"
        local oldest_incr="${steps[1]}"
        zb_validate_sources "${steps[@]}" || return 1

        zb_log "FFI merge: merging oldest incremental (${oldest_incr##*/}) into base full (${base_full##*/})..."

        zb_read_manifest_meta "$oldest_incr/manifest" || {
            zb_err "Cannot read manifest of oldest incremental step: $oldest_incr"
            return 1
        }
        local oldest_cp_to="${MF_CHECKPOINT_TO:-0}"
        local oldest_created_at="${MF_CREATED_AT:-}"
        local oldest_leaf="${oldest_incr##*/}"
        local incr_stamp="${oldest_leaf#*-incremental-}"
        if [[ "$incr_stamp" == "$oldest_leaf" ]]; then
            incr_stamp="${oldest_leaf#*-}"
        fi
        [[ -n "$incr_stamp" ]] || incr_stamp="$(date '+%d-%m-%Y')"

        if ! zb_check_disk_space "$job_root" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB"; then
            zb_err "FFI merge aborted: insufficient free disk space in $job_root"
            return 1
        fi

        local stage_dir
        stage_dir="$(mktemp -d "$job_root/.pending.merge_ffi.XXXXXXXX")" || return 1
        ZB_ACTIVE_MERGE_DIR="$stage_dir"

        # 1. Copy latest metadata snapshot from oldest_incr (and ensure all 10 standard subdirs exist)
        local meta_sub
        for meta_sub in domains admins dl accounts passwords attributes aliases signatures filters; do
            if [[ -d "$oldest_incr/$meta_sub" ]]; then
                cp -a -- "$oldest_incr/$meta_sub" "$stage_dir/" || { rm -rf -- "$stage_dir"; ZB_ACTIVE_MERGE_DIR=""; return 1; }
            elif [[ -d "$base_full/$meta_sub" ]]; then
                cp -a -- "$base_full/$meta_sub" "$stage_dir/" || { rm -rf -- "$stage_dir"; ZB_ACTIVE_MERGE_DIR=""; return 1; }
            else
                zb_mkdir_secure "$stage_dir/$meta_sub" || { rm -rf -- "$stage_dir"; ZB_ACTIVE_MERGE_DIR=""; return 1; }
            fi
        done
        # Preserve any failed_accounts.txt entries from base_full or oldest_incr so partial-fail synthesis
        # never deadlocks AND self-healing Full retry never loses failed Day-N deltas.
        local merged_fail_tmp=""
        merged_fail_tmp="$(mktemp "$ZB_RUN_DIR/.synth_fail.XXXXXX" 2>/dev/null || printf '')"
        if [[ -n "$merged_fail_tmp" ]]; then
            : > "$merged_fail_tmp"
            [[ -s "$oldest_incr/accounts/failed_accounts.txt" ]] && cat "$oldest_incr/accounts/failed_accounts.txt" >> "$merged_fail_tmp"
            [[ -s "$base_full/accounts/failed_accounts.txt" ]] && cat "$base_full/accounts/failed_accounts.txt" >> "$merged_fail_tmp"
            if [[ -s "$merged_fail_tmp" ]]; then
                LC_ALL=C sort -u "$merged_fail_tmp" > "$stage_dir/accounts/failed_accounts.txt"
            else
                rm -f -- "$stage_dir/accounts/failed_accounts.txt"
            fi
            rm -f -- "$merged_fail_tmp"
        fi

        # 2. Synthesize mailboxes from base_full + oldest_incr into stage_dir
        if ! zb_synthesize_mailboxes_parallel "$stage_dir" "$PARALLEL_JOBS" "$base_full" "$oldest_incr"; then
            zb_err "FFI mailbox merge failed"
            rm -rf -- "$stage_dir"
            ZB_ACTIVE_MERGE_DIR=""
            return 1
        fi
        # Drop failed_accounts.txt ONLY if oldest_incr had no failures and every account succeeded synthesis
        if [[ ! -s "$oldest_incr/accounts/failed_accounts.txt" ]] && (( ZB_MBOX_PARTIAL_FAIL_COUNT == 0 )); then
            rm -f -- "$stage_dir/accounts/failed_accounts.txt"
        fi

        # 3. Compute final_base_dir and write manifest BEFORE moving live base_full (eliminates multi-minute
        #    crash/interrupt data-loss window during sha256sum).
        local new_base_name="full-${incr_stamp}"
        local final_base_dir=""
        if [[ "$job_root/${new_base_name}" == "$base_full" ]]; then
            final_base_dir="$base_full"
        else
            final_base_dir="$(zb_unique_path "$job_root/${new_base_name}")"
        fi
        local final_leaf="${final_base_dir##*/}"
        # A roll-forward changes every parent link. Never mix generations remotely.
        local ffi_chain_id="ffi-${filter_jid}-${oldest_cp_to}-${BASHPID:-$$}"

        # Preserve oldest_incr's original created_at so rolled-forward base full does not jump to index [1]
        if ! zb_write_manifest "$stage_dir" "incremental/${final_leaf}" "${filter_jid:-${JOB_ID:-default}}" \
            "full" "$ffi_chain_id" "0" "none" "0" "$oldest_cp_to" "$oldest_created_at"; then
            rm -rf -- "$stage_dir"
            ZB_ACTIVE_MERGE_DIR=""
            return 1
        fi

        # Keep a recoverable copy of every old step until the entire new chain verifies.
        zb_verify_snapshot_dir "$stage_dir" && zb_check_mailbox_set "$stage_dir" full || return 1
        local recovery="$job_root/.ffi-recovery-${filter_jid}" prior
        (umask 077; mkdir -- "$recovery") || return 1
        for prior in "${steps[@]}"; do
            cp -al -- "$prior" "$recovery/" 2>/dev/null || cp -a -- "$prior" "$recovery/" || return 1
        done
        printf '%s\n' "${steps[@]}" > "$recovery/READY" || return 1
        local old_base_pending="$recovery/.original"
        if ! mv -- "$base_full" "$old_base_pending"; then
            zb_err "Failed moving old FFI base full to pending swap path"
            rm -rf -- "$stage_dir"
            ZB_ACTIVE_MERGE_DIR=""
            return 1
        fi
        ZB_ACTIVE_OLD_BASE_SRC="$base_full"
        ZB_ACTIVE_OLD_BASE_TMP="$old_base_pending"

        if ! mv -- "$stage_dir" "$final_base_dir"; then
            mv -- "$old_base_pending" "$base_full" 2>/dev/null || true
            ZB_ACTIVE_OLD_BASE_SRC=""
            ZB_ACTIVE_OLD_BASE_TMP=""
            rm -rf -- "$stage_dir"
            ZB_ACTIVE_MERGE_DIR=""
            return 1
        fi
        ZB_ACTIVE_OLD_BASE_SRC=""
        ZB_ACTIVE_OLD_BASE_TMP=""
        ZB_ACTIVE_MERGE_DIR=""
        mv -- "$oldest_incr" "$recovery/.merged" || return 1
        ZB_FFI_MERGED_NEW_BASE="$final_base_dir"
        if [[ -n "$ZB_FFI_LAST_FINAL_DIR" && ( "$ZB_FFI_LAST_FINAL_DIR" == "$base_full" || "$ZB_FFI_LAST_FINAL_DIR" == "$oldest_incr" ) ]]; then
            ZB_FFI_LAST_FINAL_DIR="$final_base_dir"
        fi
        zb_log "FFI merge committed: new base full is $final_leaf (checkpoint up to $(date -d "@$oldest_cp_to" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '%s' "$oldest_cp_to"))."

        # 5. Renumber remaining incremental steps (002 -> 001, 003 -> 002, etc.)
        local rem_idx=2
        local new_seq=1
        local prev_parent_id="incremental/${final_leaf}"
        while (( rem_idx < ${#steps[@]} )); do
            local cur_dir="${steps[$rem_idx]}"
            local orig_cur_dir="$cur_dir"
            if [[ -d "$cur_dir" && ! -L "$cur_dir" ]]; then
                local cur_leaf="${cur_dir##*/}"
                local cur_stamp="${cur_leaf#*-incremental-}"
                if [[ "$cur_stamp" == "$cur_leaf" ]]; then
                    cur_stamp="${cur_leaf#*-}"
                fi
                local new_seq_pad
                new_seq_pad="$(printf '%03d' "$new_seq")"
                local renamed_dir="${job_root}/${new_seq_pad}-incremental-${cur_stamp}"
                if [[ "$cur_dir" != "$renamed_dir" ]]; then
                    if [[ -e "$renamed_dir" ]]; then
                        renamed_dir="$(zb_unique_path "$renamed_dir")"
                    fi
                    mv -- "$cur_dir" "$renamed_dir" || return 1
                    cur_dir="$renamed_dir"
                fi
                if [[ -n "$ZB_FFI_LAST_FINAL_DIR" && "$ZB_FFI_LAST_FINAL_DIR" == "$orig_cur_dir" ]]; then
                    ZB_FFI_LAST_FINAL_DIR="$cur_dir"
                fi

                # Update manifest metadata atomically on the same filesystem
                if [[ -f "$cur_dir/manifest" ]]; then
                    local mf_tmp="${cur_dir}/.manifest.tmp.$$"
                    if awk -v new_chain="$ffi_chain_id" -v new_seq="$new_seq" -v new_parent="$prev_parent_id" -v new_bid="incremental/${cur_dir##*/}" '
                        /^chain_id=/ { print "chain_id=" new_chain; next }
                        /^chain_seq=/ { print "chain_seq=" new_seq; next }
                        /^parent_id=/ { print "parent_id=" new_parent; next }
                        /^backup_id=/ { print "backup_id=" new_bid; next }
                        { print }
                    ' "$cur_dir/manifest" > "$mf_tmp"; then
                        mv -f -- "$mf_tmp" "$cur_dir/manifest" || return 1
                        chmod 600 "$cur_dir/manifest"
                    else
                        rm -f -- "$mf_tmp"
                        return 1
                    fi
                fi
                prev_parent_id="incremental/${cur_dir##*/}"
                new_seq=$((new_seq + 1))
            fi
            rem_idx=$((rem_idx + 1))
        done

        # Re-scan chain steps for next iteration if needed
        steps=()
        while IFS= read -r s; do
            [[ -n "$s" ]] && steps+=("$s")
        done < <(zb_list_chain_steps "$final_base_dir" "$ffi_chain_id")
        (( ${#steps[@]} == total_points - 1 )) || return 1
        zb_validate_sources "${steps[@]}" || return 1
        rm -rf -- "$recovery" || return 1
        total_points="${#steps[@]}"
    done

    zb_log "FFI retention complete. Current restore points in chain: ${total_points}/${keep}."
    return 0
}

# Synthetic Full Backup: synthesize full snapshot locally from previous chain and interim delta
zb_execute_synthetic_full_stage() {
    local job_root="$1"
    local stage_dir="$2"
    local snap_leaf="$3"
    local cp_from="$4"
    local cp_to="$5"
    local parallel_limit="$6"

    zb_log "Starting Synthetic Full Backup: synthesizing full snapshot locally from previous chain..."

    # 1. Export fresh LDAP metadata directly from Zimbra
    if ! zb_export_metadata_stage "$stage_dir" "$SCOPE_MODE" "$SCOPE_VALUES"; then
        zb_err "Failed to export LDAP metadata for Synthetic Full backup"
        return 1
    fi

    # 2. Identify the active chain to synthesize from
    local -a chains=()
    local c
    while IFS= read -r c; do
        [[ -n "$c" ]] && chains+=("$c")
    done < <(zb_list_valid_chains "$job_root" "$JOB_ID")

    if (( ${#chains[@]} == 0 )); then
        zb_err "No previous chain found in $job_root to synthesize from"
        return 1
    fi

    local latest_chain="${chains[$((${#chains[@]} - 1))]}"
    local -a chain_steps=()
    local s
    while IFS= read -r s; do
        [[ -n "$s" ]] && chain_steps+=("$s")
    done < <(zb_list_chain_steps "$latest_chain")

    if (( ${#chain_steps[@]} == 0 )); then
        zb_err "No steps found in chain $latest_chain to synthesize from"
        return 1
    fi

    # 3. Pull interim delta from Zimbra inside stage_dir so cleanup_job_run removes it on abort
    #    (any brand-new or previously failed unarchived account in the chain automatically exports Full)
    zb_validate_sources "${chain_steps[@]}" || return 1
    local delta_stage="$stage_dir/.pending_delta.$$"
    rm -rf -- "$delta_stage"
    zb_mkdir_secure "$delta_stage" "$delta_stage/accounts" "$delta_stage/mailboxes" || return 1
    cp -f -- "$stage_dir/accounts/active_accounts.txt" "$delta_stage/accounts/active_accounts.txt"
    local sfb_force_full_accs="$delta_stage/accounts/.force_full.txt"
    zb_find_unarchived_chain_accounts "$delta_stage/accounts/active_accounts.txt" "$sfb_force_full_accs" "${chain_steps[@]}" || return 1

    zb_log "Pulling incremental delta from live Zimbra since checkpoint ($cp_from)..."
    ZB_DELTA_LDIF_DIR="$stage_dir/accounts"
    export ZB_DELTA_LDIF_DIR
    if ! zb_export_mailboxes_parallel "$delta_stage" "incr" "$cp_from" "$parallel_limit" "$sfb_force_full_accs"; then
        unset ZB_DELTA_LDIF_DIR
        zb_err "Failed to export interim mailbox delta for Synthetic Full backup"
        rm -rf -- "$delta_stage"
        return 1
    fi
    unset ZB_DELTA_LDIF_DIR
    rm -f -- "$sfb_force_full_accs"
    if [[ -f "$delta_stage/accounts/failed_accounts.txt" ]]; then
        cp -f -- "$delta_stage/accounts/failed_accounts.txt" "$stage_dir/accounts/failed_accounts.txt"
    fi
    # Sync active_accounts.txt and remove orphaned LDAP artifacts for accounts deleted mid-backup (.gone)
    local sfb_gone_em
    while IFS= read -r sfb_gone_em; do
        [[ -n "$sfb_gone_em" ]] || continue
        rm -f -- \
            "$stage_dir/accounts/${sfb_gone_em}.ldif" \
            "$stage_dir/passwords/${sfb_gone_em}.shadow" \
            "$stage_dir/attributes/${sfb_gone_em}.attrs" \
            "$stage_dir/aliases/${sfb_gone_em}.txt" \
            "$stage_dir/signatures/${sfb_gone_em}.sigs" \
            "$stage_dir/filters/${sfb_gone_em}.sieve" \
            "$stage_dir/filters/${sfb_gone_em}.out.sieve" 2>/dev/null || true
    done < <(grep -Fvxf "$delta_stage/accounts/active_accounts.txt" "$stage_dir/accounts/active_accounts.txt" 2>/dev/null || true)
    cp -f -- "$delta_stage/accounts/active_accounts.txt" "$stage_dir/accounts/active_accounts.txt"

    # 4. Synthesize all mailboxes from chain steps + interim delta into stage_dir
    local -a all_sources=("${chain_steps[@]}" "$delta_stage")
    zb_log "Synthesizing mailboxes locally from ${#chain_steps[@]} chain step(s) plus today's delta..."
    if ! zb_synthesize_mailboxes_parallel "$stage_dir" "$parallel_limit" "${all_sources[@]}"; then
        zb_err "Failed to synthesize mailboxes for Synthetic Full backup"
        rm -rf -- "$delta_stage"
        return 1
    fi

    rm -rf -- "$delta_stage"

    # 5. Write manifest for Synthetic Full (standalone full, chain_seq=0, chain_id=$snap_leaf)
    zb_write_manifest "$stage_dir" "incremental/${snap_leaf}" "$JOB_ID" "full" "$snap_leaf" "0" "none" "0" "$cp_to" || return 1
    zb_log "Synthetic Full Backup synthesis completed successfully for $snap_leaf."
    return 0
}

# Upload snapshot to remote FTP / SFTP storage (if enabled)
TRANSFER_STATUS=""
TRANSFER_BYTES=0
TRANSFER_DURATION=0
TRANSFER_ERROR=""
TRANSFER_PORT=""

# A private namespace keeps legacy repositories readable and out of retention.
zb_remote_namespace() {
    local node digest
    node="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || hostname)" || return 1
    [[ -n "$node" && -n "$1" ]] || return 1
    digest="$(printf '%s\n%s\n' "$node" "$1" | sha256sum)" || return 1
    printf 'zb-%s' "${digest:0:24}"
}

# Check the new destination before publishing a delta, especially after migration.
# Require the exact archive and sidecar names of every prerequisite without
# downloading old archives or silently uploading a new Full.
zb_remote_has_parents() (
    local snap="$1" url="$2" client="$3" listing line dir leaf hash stem legacy_stem
    shift 3
    zb_read_manifest_meta "$snap/manifest" || return 1
    [[ "$MF_BACKUP_TYPE" == incr ]] || return 0
    local -A present=()
    local -a chain=()
    listing="$(zb_curl_retry_transient "$client" "$@" --max-time 120 --list-only "$url" 2>/dev/null)" || return 1
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[a-zA-Z0-9._+-]+\.(tar|manifest)$ ]] || continue
        present["$line"]=1
    done <<< "$listing"
    while IFS= read -r dir; do
        chain+=("$dir")
        if [[ "$dir" == "$snap" ]]; then
            zb_validate_chain "${chain[@]}"
            return $?
        fi
        leaf="${dir##*/}"
        stem="$leaf"
        if [[ -n "${present[$stem.tar]:-}" && -n "${present[$stem.manifest]:-}" ]]; then
            continue
        fi
        hash="$(sha256sum "$dir/manifest")" || return 1
        legacy_stem="${leaf:0:155}-zb-${hash:0:64}"
        [[ -n "${present[$legacy_stem.tar]:-}" && -n "${present[$legacy_stem.manifest]:-}" ]] || return 1
    done < <(zb_list_chain_steps "$snap")
    return 1
)

zb_upload_snapshot() {
    local snap_dir="$1"
    local job_id="$2"
    local step_type="$3"
    local chain_sub="${4:-}"

    TRANSFER_STATUS="failed"
    TRANSFER_BYTES=0
    TRANSFER_DURATION=0
    TRANSFER_ERROR=""
    TRANSFER_PORT=""

    local upload_enabled="${FTP_UPLOAD:-${FTP_ENABLED:-no}}"
    if [[ "$upload_enabled" != "yes" ]]; then
        TRANSFER_STATUS="disabled"
        return 0
    fi

    if [[ -z "${FTP_HOST:-}" || -z "${FTP_USER:-}" ]]; then
        TRANSFER_ERROR="FTP_HOST or FTP_USER not configured"
        zb_log "WARNING: Remote storage upload skipped: $TRANSFER_ERROR"
        return 1
    fi

    local snap_leaf="${snap_dir##*/}"
    local proto="${FTP_PROTOCOL:-ftp}"
    local port="${FTP_PORT:-21}"
    if [[ "$proto" == "sftp" && "$port" == "21" ]]; then
        port="22"
    fi
    TRANSFER_PORT="$port"

    local cat_sub="full"
    if [[ "$job_id" == "account" ]]; then
        cat_sub="account"
    elif [[ "${BACKUP_TYPE:-full}" == "incremental" || "${BACKUP_TYPE:-full}" == "forever_incremental" || "${BACKUP_TYPE:-full}" == "synthetic_full" || "$step_type" == "incr" || "$step_type" == "incremental" || "$step_type" == "synth_full" ]]; then
        cat_sub="incremental"
    fi

    local remote_base="${FTP_REMOTE_DIR:-/}"
    [[ "$remote_base" == /* ]] || remote_base="/$remote_base"
    remote_base="${remote_base%/}"

    local remote_dir=""
    if [[ "${remote_base##*/}" == "$cat_sub" ]]; then
        remote_dir="${remote_base}/"
    else
        remote_dir="${remote_base}/${cat_sub}/"
    fi
    [[ "$remote_dir" == /* ]] || remote_dir="/$remote_dir"

    # Publish the sidecar last. Incomplete streams never become restore candidates.
    local stem="${snap_leaf}"
    local tar_name="${stem}.tar"
    local manifest_name="${stem}.manifest"

    local snap_bytes=0
    snap_bytes="$(zb_calc_dir_bytes "$snap_dir")"
    TRANSFER_BYTES="$snap_bytes"

    local cfg
    zb_ensure_state_dirs || return 1
    cfg="$(mktemp "$ZB_RUN_DIR/.ftp_up.XXXXXX")" || return 1
    chmod 600 "$cfg"
    printf 'user = "%s:%s"\n' "$(zb_curl_escape "$FTP_USER")" "$(zb_curl_escape "$FTP_PASSWORD")" > "$cfg"

    local ftp_max_time
    ftp_max_time="$(zb_effective_timeout "${ZB_FTP_MAX_TIME:-${FTP_MAX_TIME:-}}" 14400)"
    local -a curl_args=(
        --fail --silent --show-error --globoff
        --connect-timeout 15 --max-time "$ftp_max_time"
        --ftp-create-dirs
        -K "$cfg"
    )

    local base_url=""
    if [[ "$proto" == "sftp" ]]; then
        base_url="sftp://${FTP_HOST}:${port}"
        if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
            curl_args+=(--insecure)
        fi
    else
        base_url="ftp://${FTP_HOST}:${port}"
        if [[ "${FTP_SSL:-no}" == "yes" ]]; then
            curl_args+=(--ssl-reqd)
            if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
                curl_args+=(--insecure)
            fi
        fi
    fi

    local enc_remote_dir enc_tar_name enc_mf_name
    enc_remote_dir="$(zb_url_encode_path "$remote_dir")"
    enc_tar_name="$(zb_url_encode_path "$tar_name")"
    enc_mf_name="$(zb_url_encode_path "$manifest_name")"
    local target_tar_url="${base_url}${enc_remote_dir}${enc_tar_name}"
    local target_mf_url="${base_url}${enc_remote_dir}${enc_mf_name}"

    local curl_proto="$proto" curl_bin
    [[ "$proto" == "ftp" && "${FTP_SSL:-no}" == "yes" ]] && curl_proto="ftps"
    curl_bin="$(zb_resolve_curl_bin "$curl_proto")"
    if [[ "$step_type" == incr || "$step_type" == incremental ]] &&
        ! zb_remote_has_parents "$snap_dir" "${base_url}${enc_remote_dir}" "$curl_bin" "${curl_args[@]}"; then
        TRANSFER_ERROR="Cannot confirm remote chain. Check destination, then schedule --force-full if needed."
        zb_log "WARNING: $TRANSFER_ERROR"
        rm -f -- "$cfg"
        return 1
    fi
    zb_log "Streaming snapshot archive via $proto ($port) to: $target_tar_url (~$(zb_human_bytes "$snap_bytes"))"
    local up_start up_end up_rc=0 mf_rc=0 up_err="" up_try=1
    up_start="$(date +%s)"

    local err_file="$ZB_RUN_DIR/.ftp_err.$$.log"
    while (( up_try <= 2 )); do
        up_rc=0
        mf_rc=0
        set +e
        (
            set -o pipefail
            tar -cf - -C "$snap_dir" . | "$curl_bin" "${curl_args[@]}" -T - "$target_tar_url"
        ) 2>"$err_file"
        up_rc=$?
        if (( up_rc == 0 )) && [[ -f "$snap_dir/manifest" ]]; then
            "$curl_bin" "${curl_args[@]}" -T "$snap_dir/manifest" "$target_mf_url" >/dev/null 2>>"$err_file"
            mf_rc=$?
            if (( mf_rc != 0 )); then
                zb_log "WARNING: Archive uploaded, but manifest upload failed (curl exit code=$mf_rc) for $manifest_name"
                up_rc="$mf_rc"
            fi
        fi
        set -e
        (( up_rc == 0 )) && break
        if (( up_try < 2 )); then
            zb_log "WARNING: Remote upload attempt ${up_try}/2 failed (exit code=$up_rc); retrying in 3s..."
            sleep 3
        fi
        up_try=$((up_try + 1))
    done

    up_end="$(date +%s)"
    TRANSFER_DURATION=$((up_end - up_start))

    if [[ -f "$err_file" ]]; then
        up_err="$(head -n 5 "$err_file" | tr '\n' ' ')"
        if [[ -n "${FTP_PASSWORD:-}" ]]; then
            up_err="${up_err//"$FTP_PASSWORD"/<REDACTED>}"
        fi
        rm -f -- "$err_file"
    fi
    rm -f -- "$cfg"

    if (( up_rc == 0 )); then
        TRANSFER_STATUS="ok"
        zb_log "Remote upload SUCCESS: $(zb_human_bytes "$snap_bytes") streamed in ${TRANSFER_DURATION}s"
        return 0
    else
        TRANSFER_STATUS="failed"
        TRANSFER_ERROR="Upload failed (exit code=$up_rc): ${up_err:-Transfer interrupted}"
        zb_log "ERROR: Remote upload to $proto://$FTP_HOST:$port failed: $TRANSFER_ERROR"
        return 1
    fi
}

# Sort backup archive / directory names chronologically (handles DD-MM-YYYY, YYYYMMDD, step prefixes, and _N suffixes)
zb_sort_backup_names_chronologically() {
    awk '
        NF {
            name = $0
            stem = name
            sub(/\.(tar\.gz|tgz|tar|manifest)$/, "", stem)
            sub(/-zb-[a-f0-9]+$/, "", stem)
            step = 0
            if (match(stem, /^[0-9][0-9][0-9][0-9]*[_-]/)) {
                step = substr(stem, 1, RLENGTH - 1) + 0
            }
            sfx = 1
            if (match(stem, /_[0-9]+$/) && RLENGTH <= 6) {
                sfx = substr(stem, RSTART + 1) + 0
                stem = substr(stem, 1, RSTART - 1)
            }
            hms = "000000"
            if (match(stem, /[_-][0-9][0-9][0-9][0-9][0-9][0-9]$/)) {
                hms = substr(stem, RSTART + 1, 6)
                stem = substr(stem, 1, RSTART - 1)
            }
            ymd = "00000000"
            if (match(stem, /[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9]$/)) {
                dd = substr(stem, RSTART, 2)
                mm = substr(stem, RSTART + 3, 2)
                yyyy = substr(stem, RSTART + 6, 4)
                ymd = yyyy mm dd
            } else if (match(stem, /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/)) {
                ymd = substr(stem, RSTART, 8)
            }
            printf "%s_%s_%06d_%04d\t%s\n", ymd, hms, sfx, step, name
        }
    ' | LC_ALL=C sort | cut -f2-
}

# Automatically prune old remote .tar and .manifest files on FTP/SFTP server according to FTP_KEEP_COUNT.
# Completely independent of local KEEP_COUNT; preserves all local backups untouched.
zb_prune_remote_storage() (
    local job_id="$1"
    local btype="$2"
    local chain_sub="${3:-}"
    local keep="${4:-7}" expected="${5:-}"

    local upload_enabled="${FTP_UPLOAD:-${FTP_ENABLED:-no}}"
    if [[ "$upload_enabled" != "yes" ]]; then
        return 0
    fi
    if [[ -z "${FTP_HOST:-}" || -z "${FTP_USER:-}" ]]; then
        return 0
    fi
    [[ "$keep" =~ ^[0-9]+$ ]] && (( keep >= 1 )) || keep=7

    local proto="${FTP_PROTOCOL:-ftp}"
    local port="${FTP_PORT:-21}"
    if [[ "$proto" == "sftp" && "$port" == "21" ]]; then
        port="22"
    fi

    local remote_base="${FTP_REMOTE_DIR:-/}"
    [[ "$remote_base" == /* ]] || remote_base="/$remote_base"
    remote_base="${remote_base%/}"

    local cfg
    zb_ensure_state_dirs || return 1
    cfg="$(mktemp "$ZB_RUN_DIR/.ftp_prune.XXXXXX")" || return 1
    chmod 600 "$cfg"
    printf 'user = "%s:%s"\n' "$(zb_curl_escape "$FTP_USER")" "$(zb_curl_escape "$FTP_PASSWORD")" > "$cfg"

    local -a curl_base=(
        --fail --silent --show-error --globoff
        --connect-timeout 15 --max-time 120
        -K "$cfg"
    )

    local base_url=""
    if [[ "$proto" == "sftp" ]]; then
        base_url="sftp://${FTP_HOST}:${port}"
        if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
            curl_base+=(--insecure)
        fi
    else
        base_url="ftp://${FTP_HOST}:${port}"
        if [[ "${FTP_SSL:-no}" == "yes" ]]; then
            curl_base+=(--ssl-reqd)
            if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
                curl_base+=(--insecure)
            fi
        fi
    fi

    local cat_sub="full"
    if [[ "$job_id" == "account" ]]; then
        cat_sub="account"
    elif [[ "$btype" == "incremental" || "$btype" == "forever_incremental" || "$btype" == "synthetic_full" ]]; then
        cat_sub="incremental"
    fi

    local target_dir=""
    if [[ "${remote_base##*/}" == "$cat_sub" ]]; then
        target_dir="${remote_base}/"
    else
        target_dir="${remote_base}/${cat_sub}/"
    fi
    [[ "$target_dir" == /* ]] || target_dir="/$target_dir"
    local enc_target_dir
    enc_target_dir="$(zb_url_encode_path "$target_dir")"

    # Query existing entries on remote server
    local curl_proto="$proto" curl_bin list_raw
    [[ "$proto" == "ftp" && "${FTP_SSL:-no}" == "yes" ]] && curl_proto="ftps"
    curl_bin="$(zb_resolve_curl_bin "$curl_proto")"
    local work=""
    trap 'rm -f -- "$cfg"; if [[ -n "$work" ]]; then rm -rf -- "$work"; fi' EXIT
    list_raw="$(zb_curl_retry_transient "$curl_bin" "${curl_base[@]}" --list-only "${base_url}${enc_target_dir}" 2>/dev/null)" || return 1
    if [[ -z "$list_raw" ]]; then [[ -z "$expected" ]]; return $?; fi
    work="$(mktemp -d "$ZB_RUN_DIR/.remote.XXXXXXXX")" || return 1
    local line stem group seq digest hash i key d owner expected_stem=""
    local -A files=() counts=() steps=()
    local -a ordered=() chain_dirs=()
    owner="$(zb_host_label)" || return 1
    while IFS= read -r line; do
        line="${line%$'\r'}"
        [[ "$line" =~ ^[a-zA-Z0-9._+-]+\.(tar|manifest)$ ]] || continue
        files["$line"]=1
    done <<< "$list_raw"
    if [[ -n "$expected" ]]; then
        stem="${expected##*/}"
        if [[ -n "${files[$stem.tar]:-}" && -n "${files[$stem.manifest]:-}" ]]; then
            expected_stem="$stem"
        else
            digest="$(sha256sum "$expected/manifest")" || return 1
            stem="${stem:0:155}-zb-${digest:0:64}"
            [[ -n "${files[$stem.tar]:-}" && -n "${files[$stem.manifest]:-}" ]] || return 1
            expected_stem="$stem"
        fi
    fi
    for line in "${!files[@]}"; do
        stem="${line%.*}"
        [[ -n "${files[$stem.tar]:-}" && -n "${files[$stem.manifest]:-}" ]] || return 1
        [[ "$line" == *.manifest ]] || continue
        d="$work/$stem"
        mkdir -- "$d" || return 1
        zb_curl_retry_transient "$curl_bin" "${curl_base[@]}" --max-time 30 -o "$d/manifest" \
            "${base_url}${enc_target_dir}$line" >/dev/null 2>&1 || return 1
        if [[ "$stem" =~ -zb-([a-f0-9]{64})$ ]]; then
            digest="$(sha256sum "$d/manifest")" || return 1
            [[ "${digest:0:64}" == "${BASH_REMATCH[1]}" ]] || return 1
        fi
        zb_read_manifest_meta "$d/manifest" || return 1
        if [[ "$MF_JOB_ID" != "$job_id" || "$MF_HOST" != "$owner" ]]; then
            continue
        fi
        [[ "$MF_FORMAT" == zb-backup-v2 && "$MF_FAILED_ACCOUNTS_COUNT" == 0 &&
           "$MF_CHECKPOINT_TO" =~ ^[0-9]{1,12}$ && "$MF_CHAIN_SEQ" =~ ^[0-9]{1,9}$ ]] || return 1
        [[ "$MF_CHAIN_ID" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
        group="$MF_CHAIN_ID"
        [[ "$group" != standalone ]] || group="$stem"
        seq=$((10#$MF_CHAIN_SEQ))
        key="$group/$seq"
        [[ -z "${steps[$key]:-}" ]] || return 1
        steps["$key"]="$stem"
        counts["$group"]=$(( ${counts[$group]:-0} + 1 ))
        if (( seq == 0 )); then
            printf '%012d\t%s\n' "$((10#$MF_CHECKPOINT_TO))" "$group" >> "$work/order" || return 1
        fi
    done
    # Validate every chain before issuing even one delete request.
    for group in "${!counts[@]}"; do
        chain_dirs=()
        for ((i=0; i<counts[$group]; i++)); do
            key="$group/$i"
            [[ -n "${steps[$key]:-}" ]] || return 1
            chain_dirs+=("$work/${steps[$key]}")
        done
        zb_validate_chain "${chain_dirs[@]}" || return 1
    done
    [[ -s "$work/order" ]] || return 0
    LC_ALL=C sort "$work/order" > "$work/ordered" || return 1
    while IFS=$'\t' read -r hash group; do ordered+=("$group"); done < "$work/ordered"
    local idx verb=DELE ext
    if [[ -n "$expected" ]]; then
        zb_read_manifest_meta "$expected/manifest" || return 1
        group="$MF_CHAIN_ID"
        [[ "$group" != standalone ]] || group="$expected_stem"
        [[ "$group" == "${ordered[$((${#ordered[@]} - 1))]}" ]] || return 1
    fi
    [[ "$proto" != sftp ]] || verb=rm
    for ((idx=0; idx<${#ordered[@]}-keep; idx++)); do
        group="${ordered[$idx]}"
        for ((i=counts[$group]-1; i>=0; i--)); do
            key="$group/$i"
            stem="${steps[$key]}"
            for ext in tar manifest; do
                "$curl_bin" "${curl_base[@]}" -Q "$verb ${target_dir}${stem}.$ext" \
                    "${base_url}${enc_target_dir}" >/dev/null 2>&1 || return 1
            done
        done
    done
    return 0
)

zb_run_job() (
    local job_id="$1"
    shift || true
    local from_cron=0
    local force_full=0
    local force_synth_full=0

    while (( $# > 0 )); do
        case "$1" in
            --cron) from_cron=1; shift ;;
            --force-full) force_full=1; shift ;;
            --synthetic-full|--force-synthetic-full) force_synth_full=1; shift ;;
            *) zb_err "Unknown 'job run' option: $1"; return 1 ;;
        esac
    done

    zb_load_settings || return 1
    zb_job_load "$job_id" || return 1
    # If job enables FTP_UPLOAD=yes without overriding host/user, inherit from global settings snapshot
    if [[ "${FTP_UPLOAD:-no}" == "yes" && -z "${FTP_HOST:-}" && "${GLOBAL_FTP_ENABLED:-no}" == "yes" ]]; then
        FTP_PROTOCOL="$GLOBAL_FTP_PROTOCOL"
        FTP_HOST="$GLOBAL_FTP_HOST"
        FTP_PORT="$GLOBAL_FTP_PORT"
        FTP_USER="$GLOBAL_FTP_USER"
        FTP_PASSWORD="$GLOBAL_FTP_PASSWORD"
        FTP_REMOTE_DIR="$GLOBAL_FTP_REMOTE_DIR"
        FTP_SSL="$GLOBAL_FTP_SSL"
        FTP_VERIFY_SSL="${GLOBAL_FTP_VERIFY_SSL:-no}"
    fi
    zb_require_zimbra_cli || return 1

    if (( force_synth_full == 1 )) && [[ "$BACKUP_TYPE" == "full" || "$BACKUP_TYPE" == "forever_incremental" ]]; then
        zb_warn "Option '--synthetic-full' is only applicable to 'synthetic_full' or 'incremental' jobs (ignored for mode '$BACKUP_TYPE')."
        force_synth_full=0
    fi

    zb_acquire_lock || {
        (( from_cron == 1 )) && zb_notify "warn" "Job '$JOB_ID' skipped" "Job Name   : ${JOB_NAME:-$JOB_ID}
Status     : SKIPPED
Reason     : Another backup or restore process is holding operation.lock"
        return 1
    }
    zb_begin_run_dir || return 1
    zb_start_run_log "job_${JOB_ID}"
    zb_lower_process_priority

    local start_epoch end_epoch duration_sec
    start_epoch="$(date +%s)"
    local stage_dir=""
    ZB_ACTIVE_OLD_BASE_SRC=""
    ZB_ACTIVE_OLD_BASE_TMP=""
    ZB_FFI_MERGED_NEW_BASE=""

    cleanup_job_run() {
        local rc=$?
        trap - EXIT INT TERM HUP
        zb_terminate_active_workers
        zb_cleanup_auth_token
        zb_cleanup_run_dir_temps
        if [[ -n "${ZB_ACTIVE_OLD_BASE_TMP:-}" && -d "$ZB_ACTIVE_OLD_BASE_TMP" && -n "${ZB_ACTIVE_OLD_BASE_SRC:-}" && ! -e "$ZB_ACTIVE_OLD_BASE_SRC" ]]; then
            zb_log "Rolling back interrupted FFI base full swap: $ZB_ACTIVE_OLD_BASE_SRC"
            mv -- "$ZB_ACTIVE_OLD_BASE_TMP" "$ZB_ACTIVE_OLD_BASE_SRC" 2>/dev/null || true
            ZB_ACTIVE_OLD_BASE_SRC=""
            ZB_ACTIVE_OLD_BASE_TMP=""
        fi
        if [[ -n "${stage_dir:-}" && -d "$stage_dir" && ! -L "$stage_dir" ]]; then
            zb_log "Cleaning up incomplete staging directory: $stage_dir"
            rm -rf -- "$stage_dir"
        fi
        if [[ -n "${ZB_ACTIVE_MERGE_DIR:-}" && -d "$ZB_ACTIVE_MERGE_DIR" && ! -L "$ZB_ACTIVE_MERGE_DIR" ]]; then
            zb_log "Cleaning up incomplete merge directory: $ZB_ACTIVE_MERGE_DIR"
            rm -rf -- "$ZB_ACTIVE_MERGE_DIR"
            ZB_ACTIVE_MERGE_DIR=""
        fi
        zb_close_run_log
        return "$rc"
    }
    trap cleanup_job_run EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    zb_log "============================================================"
    zb_log "STARTING BACKUP JOB: $JOB_ID ($JOB_NAME) | mode=$BACKUP_TYPE"
    zb_log "============================================================"

    local target_base job_root eff_req_mount="$REQUIRE_MOUNTPOINT"
    if [[ "${JOB_REQUIRE_MOUNT:-inherit}" == "yes" || "${JOB_REQUIRE_MOUNT:-inherit}" == "no" ]]; then
        eff_req_mount="$JOB_REQUIRE_MOUNT"
    fi
    target_base="$(zb_job_effective_target_dir)"
    if ! zb_check_backup_dir "$target_base" "$eff_req_mount" "no"; then
        zb_notify "error" "Backup Job '$JOB_ID' failed" "Job Name   : ${JOB_NAME:-$JOB_ID}
Status     : FAILED
Reason     : Target storage check failed: $target_base
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi
    if ! zb_check_disk_space "$target_base" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB"; then
        zb_notify "error" "Backup Job '$JOB_ID' aborted (low disk space)" "Job Name   : ${JOB_NAME:-$JOB_ID}
Status     : ABORTED (Low disk space)
Path       : ${target_base}
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi
    if zb_same_filesystem "$target_base" "$ZB_ZIMBRA_HOME"; then
        zb_log "WARNING: Backup storage '$target_base' shares the same filesystem as '$ZB_ZIMBRA_HOME'. Consider mounting a dedicated disk/NFS."
    fi

    job_root="$(zb_job_storage_root)"
    if ! zb_check_no_symlinks "$job_root" || ! zb_mkdir_secure "$job_root" || [[ -L "$job_root" ]]; then
        zb_err "Job storage root validation/creation failed: $job_root" || true
        zb_notify "error" "Backup Job '$JOB_ID' failed" "Job Name   : ${JOB_NAME:-$JOB_ID}
Status     : FAILED
Reason     : Failed preparing job storage root: $job_root
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi

    if [[ -e "$job_root/.ffi-recovery-$JOB_ID" ]]; then
        zb_err "Interrupted merge: keep $job_root/.ffi-recovery-$JOB_ID and review before retry"
        return 1
    fi
    if [[ "$PRUNE_TIMING" == before ]]; then
        zb_log "Retention deferred until the new snapshot has passed integrity checks."
    fi
    local stamp cp_to final_dir backup_id step_type chain_id chain_seq parent_id cp_from snap_leaf
    stamp="$(date '+%d-%m-%Y')"
    cp_to="$(date +%s)"

    local prune_warn_msg=""
    if [[ "$BACKUP_TYPE" == "full" ]]; then
        # Retention is deferred until the replacement has passed verification.
        step_type="full"
        chain_id="standalone"
        chain_seq="0"
        parent_id="none"
        cp_from="0"
        final_dir="$(zb_unique_path "$job_root/full-${stamp}")"
        snap_leaf="${final_dir##*/}"
        backup_id="full/${snap_leaf}"
        stage_dir="$job_root/.pending.${snap_leaf}.$$"
    else
        zb_plan_incremental_step "$job_root" "$force_full" "$stamp" "$JOB_ID" "$force_synth_full" || return 1
        step_type="$ZB_PLAN_STEP_TYPE"
        zb_check_no_symlinks "$ZB_PLAN_CHAIN_DIR" || return 1
        zb_mkdir_secure "$ZB_PLAN_CHAIN_DIR" || return 1
        [[ ! -L "$ZB_PLAN_CHAIN_DIR" ]] || { zb_err "Chain directory must not be a symlink: $ZB_PLAN_CHAIN_DIR"; return 1; }
        chain_seq="$ZB_PLAN_SEQ"
        parent_id="$ZB_PLAN_PARENT_ID"
        cp_from="$ZB_PLAN_CP_FROM"
        local seq_pad
        seq_pad="$(printf '%03d' "$chain_seq")"
        if [[ "$step_type" == "full" || "$step_type" == "synth_full" ]]; then
            final_dir="$(zb_unique_path "$job_root/full-${stamp}")"
            snap_leaf="${final_dir##*/}"
            if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
                chain_id="${ZB_PLAN_CHAIN_ID:-ffi-${JOB_ID}}"
            else
                chain_id="$snap_leaf"
            fi
            backup_id="incremental/${snap_leaf}"
            stage_dir="$job_root/.pending.${snap_leaf}.$$"
        else
            final_dir="$(zb_unique_path "${ZB_PLAN_CHAIN_DIR}/${seq_pad}-incremental-${stamp}")"
            snap_leaf="${final_dir##*/}"
            chain_id="${ZB_PLAN_CHAIN_ID:-${ZB_PLAN_CHAIN_DIR##*/}}"
            backup_id="incremental/${snap_leaf}"
            stage_dir="${ZB_PLAN_CHAIN_DIR}/.pending.${snap_leaf}.$$"
        fi
    fi

    zb_mkdir_secure "$stage_dir" || return 1

    local fail_reason=""
    ZB_MBOX_PARTIAL_FAIL_COUNT=0
    ZB_MBOX_PARTIAL_FAIL_LIST=""
    if [[ "$step_type" == "synth_full" ]]; then
        if ! zb_execute_synthetic_full_stage "$job_root" "$stage_dir" "$snap_leaf" "$cp_from" "$cp_to" "$PARALLEL_JOBS"; then
            fail_reason="Synthetic Full Backup synthesis failed"
        fi
    else
        if ! zb_export_metadata_stage "$stage_dir" "$SCOPE_MODE" "$SCOPE_VALUES"; then
            fail_reason="LDAP metadata / account export failed"
        else
            local incr_force_full_file=""
            if [[ "$step_type" == "incr" ]]; then
                local -a cur_chain_steps=()
                local cs
                while IFS= read -r cs; do
                    [[ -n "$cs" ]] && cur_chain_steps+=("$cs")
                done < <(zb_list_chain_steps "$ZB_PLAN_CHAIN_DIR" "$chain_id")
                if (( ${#cur_chain_steps[@]} > 0 )); then
                    incr_force_full_file="$(mktemp "$ZB_RUN_DIR/.incr_ff_accs.XXXXXX")"
                    zb_find_unarchived_chain_accounts "$stage_dir/accounts/active_accounts.txt" "$incr_force_full_file" "${cur_chain_steps[@]}" || return 1
                fi
            fi
            if ! zb_export_mailboxes_parallel "$stage_dir" "$step_type" "$cp_from" "$PARALLEL_JOBS" "$incr_force_full_file"; then
                fail_reason="One or more mailbox exports failed"
            elif ! zb_write_manifest "$stage_dir" "$backup_id" "$JOB_ID" "$step_type" "$chain_id" "$chain_seq" "$parent_id" "$cp_from" "$cp_to"; then
                fail_reason="Failed writing snapshot manifest"
            fi
            [[ -n "$incr_force_full_file" ]] && rm -f -- "$incr_force_full_file"
        fi
    fi

    local display_mode="${step_type^^}"
    if [[ "$step_type" == "synth_full" ]]; then
        display_mode="SYNTHETIC FULL"
    elif [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
        display_mode="FFI (${step_type^^})"
    fi

    if [[ -n "$fail_reason" ]]; then
        zb_log "ERROR: Backup Job '$JOB_ID' (${display_mode}) failed: $fail_reason"
        zb_notify "error" "Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) FAILED" \
"Job Name   : ${JOB_NAME:-$JOB_ID}
Backup Mode: ${display_mode}
Status     : FAILED
Reason     : ${fail_reason}
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi

    if ! zb_verify_snapshot_dir "$stage_dir" || ! zb_check_mailbox_set "$stage_dir" "$step_type" 1; then
        zb_notify "error" "Backup integrity check failed" "Job $JOB_ID: staging data incomplete, retention skipped"
        return 1
    fi
    if ! mv -- "$stage_dir" "$final_dir"; then
        zb_err "Failed committing staging snapshot to $final_dir" || true
        zb_notify "error" "Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) FAILED" \
"Job Name   : ${JOB_NAME:-$JOB_ID}
Backup Mode: ${display_mode}
Status     : FAILED
Reason     : Failed renaming staging directory to $final_dir
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi
    stage_dir="" # committed; prevent cleanup_job_run from deleting

    ZB_FFI_LAST_FINAL_DIR="$final_dir"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        prune_warn_msg="Partial snapshot: previous recovery points retained"
    elif ! zb_prune_job_storage "$job_root" "$BACKUP_TYPE" "$KEEP_COUNT" "after" "$JOB_ID"; then
        prune_warn_msg="Retention post-pruning reported an error (backup itself succeeded)"
        zb_log "WARNING: $prune_warn_msg"
    fi
    if [[ -n "$ZB_FFI_LAST_FINAL_DIR" && -f "$ZB_FFI_LAST_FINAL_DIR/manifest" ]]; then
        final_dir="$ZB_FFI_LAST_FINAL_DIR"
    fi

    end_epoch="$(date +%s)"
    duration_sec=$((end_epoch - start_epoch))
    zb_read_manifest_meta "$final_dir/manifest" || true

    local human_sz
    human_sz="$(zb_human_bytes "${MF_TOTAL_BYTES:-0}")"

    # Remote FTP / SFTP upload hook (if enabled for this job)
    local ftp_line="" ftp_failed=0
    local notify_tag="ok"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )) || [[ -n "$prune_warn_msg" ]]; then
        notify_tag="warn"
    fi
    local job_ftp_enabled="${FTP_UPLOAD:-no}"
    if [[ "$job_ftp_enabled" == "yes" && -z "$prune_warn_msg" ]]; then
        local chain_sub=""
        if [[ "$BACKUP_TYPE" == "incremental" || "$BACKUP_TYPE" == "forever_incremental" || "$BACKUP_TYPE" == "synthetic_full" ]]; then
            chain_sub="${chain_id}"
        fi
        local ffi_base_up_ok=1 remote_step
        if [[ -n "${ZB_FFI_MERGED_NEW_BASE:-}" ]]; then
            chain_sub="$MF_CHAIN_ID"
            while IFS= read -r remote_step; do
                [[ -n "$remote_step" && "$remote_step" != "$final_dir" ]] || continue
                if ! zb_upload_snapshot "$remote_step" "$JOB_ID" incr "$chain_sub"; then
                    ffi_base_up_ok=0
                    break
                fi
            done < <(zb_list_chain_steps "$ZB_FFI_MERGED_NEW_BASE" "$chain_sub")
        fi
        if (( ffi_base_up_ok == 1 )) && zb_upload_snapshot "$final_dir" "$JOB_ID" "$step_type" "$chain_sub" && [[ "$TRANSFER_STATUS" == "ok" ]]; then
            local ftp_keep="${FTP_KEEP_COUNT:-7}"
            ftp_line="Remote Storage : OK [${FTP_PROTOCOL^^} ${FTP_HOST}:${TRANSFER_PORT:-$FTP_PORT} | in ${TRANSFER_DURATION}s | retention target: ${ftp_keep}]"
            if ! zb_prune_remote_storage "$JOB_ID" "$BACKUP_TYPE" "$chain_sub" "$ftp_keep" "$final_dir"; then
                prune_warn_msg="Remote retention incomplete. Check remote inventory and ownership."
                notify_tag=warn
            fi
        else
            local safe_err="${TRANSFER_ERROR//:\/\//: }"
            ftp_line="Remote Storage : FAILED [${FTP_PROTOCOL^^} ${FTP_HOST}:${TRANSFER_PORT:-$FTP_PORT} | Error: ${safe_err}]"
            ftp_failed=1
            notify_tag="warn"
        fi
    fi

    zb_log "============================================================"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        zb_log "COMPLETED JOB '$JOB_ID' WITH WARNINGS (${display_mode}) | Accounts: ${MF_ACCOUNTS_COUNT} (${ZB_MBOX_PARTIAL_FAIL_COUNT} failed) | Size: ${human_sz} | Duration: ${duration_sec}s"
    else
        zb_log "COMPLETED JOB '$JOB_ID' (${display_mode}) | Accounts: ${MF_ACCOUNTS_COUNT} | Size: ${human_sz} | Duration: ${duration_sec}s"
    fi
    zb_log "Location: $final_dir"
    [[ -n "$ftp_line" ]] && zb_log "$ftp_line"
    zb_log "============================================================"

    local notify_title="Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) completed - ${MF_ACCOUNTS_COUNT} accounts, ${human_sz}"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        local ok_accs=$(( MF_ACCOUNTS_COUNT - ZB_MBOX_PARTIAL_FAIL_COUNT ))
        (( ok_accs < 0 )) && ok_accs=0
        notify_title="Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) completed with warnings - ${ok_accs}/${MF_ACCOUNTS_COUNT} OK, ${ZB_MBOX_PARTIAL_FAIL_COUNT} failed"
    elif (( ftp_failed == 1 )); then
        notify_title="Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) completed (remote upload failed)"
    elif [[ -n "$prune_warn_msg" ]]; then
        notify_title="Job '${JOB_NAME:-$JOB_ID}' (${display_mode}) completed (retention prune warning)"
    fi

    local dur_desc="${duration_sec}s"
    if (( duration_sec >= 60 )); then
        dur_desc="${duration_sec}s ($((duration_sec / 60))m $((duration_sec % 60))s)"
    fi

    local notify_body="Job Name       : ${JOB_NAME:-$JOB_ID}
Backup Mode    : ${display_mode}
Accounts       : ${MF_ACCOUNTS_COUNT} (new/changed: ${MF_ARCHIVES_COUNT}, unchanged: ${MF_EMPTY_DELTA_COUNT})"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        local retry_msg="Failed accounts will be exported in full on the next run"
        if [[ "$BACKUP_TYPE" == forever_incremental || "$BACKUP_TYPE" == synthetic_full ]]; then
            retry_msg="Merge blocked. Check capacity and schedule --force-full."
        fi
        notify_body="${notify_body}
Failed Accounts: ${ZB_MBOX_PARTIAL_FAIL_COUNT} (${ZB_MBOX_PARTIAL_FAIL_LIST})
Recovery       : $retry_msg"
    fi
    if [[ -n "$prune_warn_msg" ]]; then
        notify_body="${notify_body}
Retention Warn : ${prune_warn_msg}"
    fi
    notify_body="${notify_body}
Total Size     : ${human_sz}
Duration       : ${dur_desc}
Local Path     : ${final_dir}"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        notify_body="${notify_body}
Log File       : ${ZB_CURRENT_LOG}"
    fi

    if [[ -n "$ftp_line" ]]; then
        notify_body="${notify_body}
${ftp_line}"
    fi

    if [[ "$job_ftp_enabled" == yes && -z "$ftp_line" ]]; then
        zb_log "Remote upload skipped: $prune_warn_msg"
    fi
    local result="$notify_tag"
    (( ZB_MBOX_PARTIAL_FAIL_COUNT == 0 )) || result=PARTIAL
    zb_log "RESULT=$result elapsed_total=$(( $(date +%s) - start_epoch ))s remote_failed=$ftp_failed"
    zb_notify "$notify_tag" "$notify_title" "$notify_body"
    return 0
)

# Ad-hoc single/multi-account Full backup (used from TUI or `zimbra-backup backup user <emails> [--dir <dir>] [--require-mount yes|no]`)
zb_run_adhoc_users() (
    local emails_csv="$1"
    local custom_dir="${2:-}"
    local req_mount_override="${3:-}"

    zb_load_settings || return 1
    zb_require_zimbra_cli || return 1
    zb_validate_scope_values "accounts" "$emails_csv" || return 1

    local base_dir="${custom_dir:-$DEFAULT_BACKUP_DIR}"
    base_dir="$(zb_normalize_dir_input "$base_dir")"
    local stage_dir=""
    zb_acquire_lock || return 1
    zb_begin_run_dir || return 1
    zb_start_run_log "adhoc_user"
    zb_lower_process_priority

    cleanup_adhoc() {
        local rc=$?
        trap - EXIT INT TERM HUP
        zb_terminate_active_workers
        zb_cleanup_auth_token
        zb_cleanup_run_dir_temps
        if [[ -n "${stage_dir:-}" && -d "$stage_dir" && ! -L "$stage_dir" ]]; then
            rm -rf -- "$stage_dir"
        fi
        zb_close_run_log
        return "$rc"
    }
    trap cleanup_adhoc EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    local eff_req_mount="$REQUIRE_MOUNTPOINT"
    if [[ "$req_mount_override" == "yes" || "$req_mount_override" == "no" ]]; then
        eff_req_mount="$req_mount_override"
    fi

    zb_check_backup_dir "$base_dir" "$eff_req_mount" "no" || return 1
    zb_check_disk_space "$base_dir" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB" || return 1
    if zb_same_filesystem "$base_dir" "$ZB_ZIMBRA_HOME"; then
        zb_log "WARNING: Backup storage '$base_dir' shares the same filesystem as '$ZB_ZIMBRA_HOME'. Consider mounting a dedicated disk/NFS."
    fi

    local adhoc_root base_leaf="${base_dir##*/}"
    if [[ "${base_leaf,,}" == "account" ]]; then
        adhoc_root="$base_dir"
    else
        adhoc_root="$base_dir/account"
    fi
    zb_check_no_symlinks "$adhoc_root" || return 1
    zb_mkdir_secure "$adhoc_root" || return 1
    [[ ! -L "$adhoc_root" ]] || { zb_err "Ad-hoc backup directory must not be a symlink: $adhoc_root"; return 1; }

    local -a raw_emails=() clean_emails=()
    local em
    IFS=',' read -r -a raw_emails <<< "$emails_csv"
    for em in "${raw_emails[@]+"${raw_emails[@]}"}"; do
        em="$(zb_trim "$em")"
        [[ -n "$em" ]] && clean_emails+=("$em")
    done
    local acct_tag="${clean_emails[0]}"
    if (( ${#clean_emails[@]} > 1 )); then
        acct_tag="${clean_emails[0]}+$(( ${#clean_emails[@]} - 1 ))more"
    fi
    # Sanitize characters disallowed by zb_valid_safe_path / URLs (e.g. '%' in RFC email local-part)
    acct_tag="${acct_tag//[^A-Za-z0-9._@+-]/_}"

    local stamp cp_to final_dir backup_id snap_leaf
    stamp="$(date '+%d-%m-%Y')"
    cp_to="$(date +%s)"
    final_dir="$(zb_unique_path "$adhoc_root/backup-${acct_tag}-${stamp}")"
    snap_leaf="${final_dir##*/}"
    backup_id="account/${snap_leaf}"
    stage_dir="$adhoc_root/.pending.${snap_leaf}.$$"

    zb_mkdir_secure "$stage_dir" || return 1
    zb_log "Starting ad-hoc Full backup for account(s): $emails_csv"
    if ! zb_export_metadata_stage "$stage_dir" "accounts" "$emails_csv"; then
        zb_notify "error" "Ad-hoc account backup FAILED for: $emails_csv" \
"Job Name   : adhoc-account
Backup Mode: FULL
Status     : FAILED
Reason     : Metadata export failed
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi
    ZB_MBOX_PARTIAL_FAIL_COUNT=0
    ZB_MBOX_PARTIAL_FAIL_LIST=""
    if ! zb_export_mailboxes_parallel "$stage_dir" "full" "0" "2"; then
        zb_notify "error" "Ad-hoc account backup FAILED for: $emails_csv" \
"Job Name   : adhoc-account
Backup Mode: FULL
Status     : FAILED
Reason     : Mailbox export failed
Log File   : ${ZB_CURRENT_LOG}"
        return 1
    fi
    zb_write_manifest "$stage_dir" "$backup_id" "account" "full" "standalone" "0" "none" "0" "$cp_to" || return 1

    zb_verify_snapshot_dir "$stage_dir" && zb_check_mailbox_set "$stage_dir" full 1 || return 1
    mv -- "$stage_dir" "$final_dir" || return 1
    stage_dir=""
    zb_read_manifest_meta "$final_dir/manifest" || true
    local human_sz
    human_sz="$(zb_human_bytes "${MF_TOTAL_BYTES:-0}")"

    # Remote FTP / SFTP upload hook (reset FTP_UPLOAD so stale job state never disables global FTP)
    local ftp_line=""
    local notify_tag="ok"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        notify_tag="warn"
    fi
    FTP_UPLOAD="${FTP_ENABLED:-no}"
    if [[ "${FTP_ENABLED:-no}" == "yes" && "$ZB_MBOX_PARTIAL_FAIL_COUNT" == 0 ]]; then
        if zb_upload_snapshot "$final_dir" "account" "full" && [[ "$TRANSFER_STATUS" == "ok" ]]; then
            ftp_line="Remote Storage : OK [${FTP_PROTOCOL^^} ${FTP_HOST}:${TRANSFER_PORT:-$FTP_PORT} | in ${TRANSFER_DURATION}s]"
        else
            local safe_err="${TRANSFER_ERROR//:\/\//: }"
            ftp_line="Remote Storage : FAILED [${FTP_PROTOCOL^^} ${FTP_HOST}:${TRANSFER_PORT:-$FTP_PORT} | Error: ${safe_err}]"
            notify_tag="warn"
        fi
    fi

    zb_log "Completed ad-hoc account backup at: $final_dir (Size: $human_sz)"
    [[ -n "$ftp_line" ]] && zb_log "$ftp_line"

    local notify_title="Ad-hoc account backup succeeded - ${MF_ACCOUNTS_COUNT} accounts, ${human_sz}"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        notify_title="Ad-hoc account backup completed with warnings - ${MF_ACCOUNTS_COUNT} accounts, ${ZB_MBOX_PARTIAL_FAIL_COUNT} failed"
    elif [[ "$notify_tag" == "warn" ]]; then
        notify_title="Ad-hoc account backup succeeded (remote upload failed)"
    fi

    local notify_body="Job Name       : adhoc-account
Backup Mode    : FULL
Accounts       : ${MF_ACCOUNTS_COUNT} (archives: ${MF_ARCHIVES_COUNT})
Total Size     : ${human_sz}
Local Path     : ${final_dir}"
    if (( ZB_MBOX_PARTIAL_FAIL_COUNT > 0 )); then
        notify_body="${notify_body}
Failed Accounts: ${ZB_MBOX_PARTIAL_FAIL_COUNT} (${ZB_MBOX_PARTIAL_FAIL_LIST})"
    fi

    if [[ -n "$ftp_line" ]]; then
        notify_body="${notify_body}
${ftp_line}"
    fi

    zb_notify "$notify_tag" "$notify_title" "$notify_body"
    return 0
)

# Scan and optionally remove leftover `.pending.*` directories when no backup lock is active
zb_clean_pending_dirs() (
    local scan_dir="${1:-}" preview="${2:-0}"
    zb_load_settings || return 1
    if [[ -n "$scan_dir" ]]; then
        scan_dir="$(zb_normalize_dir_input "$scan_dir")"
        zb_valid_safe_path "$scan_dir" || { zb_err "Invalid directory path: $scan_dir"; return 1; }
        zb_check_no_symlinks "$scan_dir" || return 1
    fi
    zb_acquire_lock || return 1

    local -a roots=()
    if [[ -n "$scan_dir" ]]; then
        roots+=("$scan_dir")
    else
        local jroot
        while IFS= read -r jroot; do
            [[ -n "$jroot" ]] && roots+=("$jroot")
        done < <(zb_list_job_storage_roots "" 1)
        if [[ -d "$DEFAULT_BACKUP_DIR/account" ]]; then
            roots+=("$DEFAULT_BACKUP_DIR/account")
        fi
        if [[ -d "$DEFAULT_BACKUP_DIR/manual-accounts" ]]; then
            roots+=("$DEFAULT_BACKUP_DIR/manual-accounts")
        fi
    fi

    local r p count=0
    for r in "${roots[@]+"${roots[@]}"}"; do
        [[ -d "$r" && ! -L "$r" ]] || continue
        zb_check_no_symlinks "$r" || continue
        while IFS= read -r -d '' p; do
            [[ -d "$p" && ! -L "$p" ]] || continue
            case "${p##*/}" in
                .pending.old_base.*|.pending.merge_ffi.*) zb_warn "Preserving recovery data: $p"; continue ;;
            esac
            if [[ -f "$p/manifest" || ! "${p##*/}" =~ ^\.pending\.((full-|[0-9]+-incremental-|backup-)[A-Za-z0-9_+@.-]+\.)?[0-9]+$ ]]; then
                zb_warn "Preserving unclassified staging data: $p"
                continue
            fi
            if [[ "$preview" == 1 ]]; then
                zb_info "Would remove incomplete staging directory: $p"
                continue
            fi
            zb_info "Removing incomplete staging directory: $p"
            rm -rf -- "$p" || return 1
            count=$((count + 1))
        done < <(find "$r" -maxdepth 4 -type d -name '.pending.*' -prune -print0 2>/dev/null)
    done
    zb_info "Cleaned $count incomplete '.pending.*' staging director(ies)."
)
