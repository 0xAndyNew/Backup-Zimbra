#!/usr/bin/env bash
# Backup catalog discovery, inspection, chain resolution, and granular restore engine.
# Supports zb-backup-v2 (Full & Incremental chains), zb-full-v1, and legacy auto_full_backup.sh dirs.
# Compatible with Bash 4.2+.

ZB_CAT_PATHS=()
ZB_CAT_IDS=()
ZB_CAT_JOBS=()
ZB_CAT_TYPES=()
ZB_CAT_DATES=()
ZB_CAT_ACCOUNTS=()
ZB_CAT_BYTES=()
ZB_CAT_FORMATS=()
ZB_CAT_CHAINS=()
ZB_CAT_SEQS=()

zb_try_register_catalog_entry() {
    local dir="$1"
    # Avoid duplicate paths
    local existing
    for existing in "${ZB_CAT_PATHS[@]+"${ZB_CAT_PATHS[@]}"}"; do
        [[ "$existing" == "$dir" ]] && return 0
    done

    if [[ -f "$dir/manifest" ]] && zb_read_manifest_meta "$dir/manifest"; then
        ZB_CAT_PATHS+=("$dir")
        ZB_CAT_IDS+=("${MF_BACKUP_ID:-${dir##*/}}")
        ZB_CAT_JOBS+=("${MF_JOB_ID:-external}")
        ZB_CAT_TYPES+=("${MF_BACKUP_TYPE:-full}")
        ZB_CAT_DATES+=("${MF_CREATED_AT:-unknown}")
        ZB_CAT_ACCOUNTS+=("${MF_ACCOUNTS_COUNT:-0}")
        ZB_CAT_BYTES+=("${MF_TOTAL_BYTES:-$(zb_calc_dir_bytes "$dir")}")
        ZB_CAT_FORMATS+=("$MF_FORMAT")
        ZB_CAT_CHAINS+=("${MF_CHAIN_ID:-standalone}")
        ZB_CAT_SEQS+=("${MF_CHAIN_SEQ:-0}")
        return 0
    fi

    # Legacy auto_full_backup.sh format detection
    if [[ -f "$dir/accounts/active_accounts.txt" && -d "$dir/mailboxes" ]]; then
        local acc_cnt sz mtime_iso
        acc_cnt="$(wc -l < "$dir/accounts/active_accounts.txt" | awk '{print $1}')"
        sz="$(zb_calc_dir_bytes "$dir")"
        mtime_iso="$(date -u -r "$dir/accounts/active_accounts.txt" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || printf 'legacy')"
        ZB_CAT_PATHS+=("$dir")
        ZB_CAT_IDS+=("legacy/${dir##*/}")
        ZB_CAT_JOBS+=("legacy")
        ZB_CAT_TYPES+=("legacy-full")
        ZB_CAT_DATES+=("$mtime_iso")
        ZB_CAT_ACCOUNTS+=("$acc_cnt")
        ZB_CAT_BYTES+=("$sz")
        ZB_CAT_FORMATS+=("legacy-v0")
        ZB_CAT_CHAINS+=("standalone")
        ZB_CAT_SEQS+=("0")
        return 0
    fi

    return 1
}

zb_register_catalog_entry() {
    zb_try_register_catalog_entry "$1" || true
}

zb_scan_job_storage_root() {
    local job_root="$1"
    local filter_job="${2:-}"
    [[ -d "$job_root" && ! -L "$job_root" ]] || return 0

    local p had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    for p in \
        "$job_root"/full-* \
        "$job_root"/[0-9][0-9][0-9]*-incremental-* \
        "$job_root"/backup-full-* \
        "$job_root"/snapshots/backup-full-* \
        "$job_root"/snapshots/full_* \
        "$job_root"/chain-*/[0-9][0-9][0-9]*_* \
        "$job_root"/chain_*/[0-9][0-9][0-9]*_* \
        "$job_root"/chains/chain-*/[0-9][0-9][0-9]*_* \
        "$job_root"/chains/chain_*/[0-9][0-9][0-9]*_*; do
        [[ -d "$p" && ! -L "$p" && "${p##*/}" != .pending.* ]] || continue
        if [[ -n "$filter_job" && -f "$p/manifest" ]] && zb_read_manifest_meta "$p/manifest"; then
            if [[ -n "${MF_JOB_ID:-}" && "$MF_JOB_ID" != "$filter_job" ]]; then
                continue
            fi
        fi
        zb_register_catalog_entry "$p"
    done
    (( had_nullglob == 1 )) || shopt -u nullglob
}

# Recursively discover valid backup snapshots under ANY user-supplied directory path.
# Stops descending as soon as a snapshot root is matched so mailboxes/accounts are never walked.
_zb_walk_custom_dir() {
    local cur="$1"
    local depth="$2"
    local max_depth="$3"

    [[ -d "$cur" ]] || return 0
    if (( depth > 0 )); then
        [[ ! -L "$cur" ]] || return 0
        local base="${cur##*/}"
        if [[ "$base" == .* || "$base" == "proc" || "$base" == "sys" || "$base" == "dev" || "$base" == "run" ]]; then
            return 0
        fi
    fi

    if zb_try_register_catalog_entry "$cur"; then
        return 0
    fi

    (( depth < max_depth )) || return 0

    local child
    for child in "$cur"/*; do
        [[ -d "$child" && ! -L "$child" ]] || continue
        _zb_walk_custom_dir "$child" "$((depth + 1))" "$max_depth"
    done
}

zb_scan_root_for_backups() {
    local root="${1%/}"
    [[ -n "$root" ]] || root="/"
    [[ -d "$root" && ! -L "$root" ]] || return 0

    local had_nullglob=0
    shopt -q nullglob && had_nullglob=1
    shopt -s nullglob
    _zb_walk_custom_dir "$root" 0 5
    (( had_nullglob == 1 )) || shopt -u nullglob
}

# Populate ZB_CAT_* arrays sorted newest -> oldest.
# When custom_dir is empty, scans ONLY configured backup jobs' storage roots (<target_dir>/<job_id>).
zb_discover_backups() {
    local custom_dir="${1:-}"
    local filter_job="${2:-}"
    ZB_CAT_PATHS=()
    ZB_CAT_IDS=()
    ZB_CAT_JOBS=()
    ZB_CAT_TYPES=()
    ZB_CAT_DATES=()
    ZB_CAT_ACCOUNTS=()
    ZB_CAT_BYTES=()
    ZB_CAT_FORMATS=()
    ZB_CAT_CHAINS=()
    ZB_CAT_SEQS=()

    zb_load_settings || return 1

    if [[ -n "$custom_dir" && -n "$filter_job" ]]; then
        zb_err "Cannot combine --dir and --job; choose either a backup job or a custom directory."
        return 1
    fi

    if [[ -n "$custom_dir" ]]; then
        zb_scan_root_for_backups "$custom_dir"
    else
        if [[ -n "$filter_job" ]]; then
            zb_job_load "$filter_job" >/dev/null || return 1
        fi
        local jroot
        while IFS= read -r jroot; do
            [[ -n "$jroot" ]] || continue
            zb_scan_job_storage_root "$jroot" "$filter_job"
        done < <(zb_list_job_storage_roots "$filter_job" 1)
    fi

    local count="${#ZB_CAT_PATHS[@]}"
    (( count > 1 )) || return 0

    # Sort indices by CREATED_AT descending, then CHAIN_SEQ descending, then path descending
    zb_ensure_state_dirs >/dev/null 2>&1 || true
    local sort_tmp=""
    sort_tmp="$(mktemp "${ZB_RUN_DIR:-/tmp}/.cat_sort.XXXXXX" 2>/dev/null || mktemp "/tmp/.cat_sort.XXXXXX" 2>/dev/null)" || return 0
    local i=0 seq_val dt_key p_key
    while (( i < count )); do
        seq_val="${ZB_CAT_SEQS[$i]:-0}"
        [[ "$seq_val" =~ ^[0-9]+$ ]] || seq_val=0
        dt_key="${ZB_CAT_DATES[$i]:-}"
        dt_key="${dt_key//$'\t'/ }"
        dt_key="${dt_key//$ZB_CR/}"
        dt_key="${dt_key//$ZB_NL/}"
        # Keep undated/legacy entries sorted below real ISO-8601 timestamps
        if [[ ! "$dt_key" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
            dt_key="0000-00-00T00:00:00Z"
        fi
        p_key="${ZB_CAT_PATHS[$i]}"
        p_key="${p_key//$'\t'/ }"
        p_key="${p_key//$ZB_CR/}"
        p_key="${p_key//$ZB_NL/}"
        printf '%s\t%06d\t%s\t%d\n' "$dt_key" "$((10#$seq_val))" "$p_key" "$i" >> "$sort_tmp"
        i=$((i + 1))
    done

    local -a new_paths=() new_ids=() new_jobs=() new_types=() new_dates=() new_accs=() new_bytes=() new_fmts=() new_chains=() new_seqs=()
    local _d _s _p orig_idx oi_num
    while IFS=$'\t' read -r _d _s _p orig_idx; do
        # Strictly validate integer index before array subscripting (prevents Bash arithmetic injection)
        [[ "$orig_idx" =~ ^[0-9]+$ ]] || continue
        oi_num=$((10#$orig_idx))
        (( oi_num < count )) || continue
        new_paths+=("${ZB_CAT_PATHS[$oi_num]}")
        new_ids+=("${ZB_CAT_IDS[$oi_num]}")
        new_jobs+=("${ZB_CAT_JOBS[$oi_num]}")
        new_types+=("${ZB_CAT_TYPES[$oi_num]}")
        new_dates+=("${ZB_CAT_DATES[$oi_num]}")
        new_accs+=("${ZB_CAT_ACCOUNTS[$oi_num]}")
        new_bytes+=("${ZB_CAT_BYTES[$oi_num]}")
        new_fmts+=("${ZB_CAT_FORMATS[$oi_num]}")
        new_chains+=("${ZB_CAT_CHAINS[$oi_num]}")
        new_seqs+=("${ZB_CAT_SEQS[$oi_num]}")
    done < <(LC_ALL=C sort -r "$sort_tmp" 2>/dev/null || true)
    rm -f -- "$sort_tmp"

    if (( ${#new_paths[@]} == count )); then
        ZB_CAT_PATHS=("${new_paths[@]}")
        ZB_CAT_IDS=("${new_ids[@]}")
        ZB_CAT_JOBS=("${new_jobs[@]}")
        ZB_CAT_TYPES=("${new_types[@]}")
        ZB_CAT_DATES=("${new_dates[@]}")
        ZB_CAT_ACCOUNTS=("${new_accs[@]}")
        ZB_CAT_BYTES=("${new_bytes[@]}")
        ZB_CAT_FORMATS=("${new_fmts[@]}")
        ZB_CAT_CHAINS=("${new_chains[@]}")
        ZB_CAT_SEQS=("${new_seqs[@]}")
    fi
}

zb_print_backup_catalog() {
    local custom_dir="${1:-}"
    local filter_job="${2:-}"
    zb_discover_backups "$custom_dir" "$filter_job" || return 1
    local total="${#ZB_CAT_PATHS[@]}"
    if (( total == 0 )); then
        if [[ -n "$custom_dir" ]]; then
            zb_msg "No backups found in custom directory: $custom_dir"
        elif [[ -n "$filter_job" ]]; then
            local jroot
            jroot="$(zb_list_job_storage_roots "$filter_job" 2>/dev/null || printf '')"
            zb_msg "No backups found for job '$filter_job' (${jroot:-unknown path})."
        elif [[ -z "$(zb_job_list_ids)" ]]; then
            zb_msg "No backup jobs configured yet (create a job first, or use --dir <path> / Menu 4 for disk restore)."
        else
            zb_msg "No backups found in configured backup job directories."
        fi
        return 0
    fi

    printf '%-4s %-15s %-15s %-21s %-7s %-11s %s\n' "NO." "JOB" "TYPE" "CREATED (UTC)" "USERS" "SIZE" "BACKUP ID / PATH"
    printf '%s\n' "----------------------------------------------------------------------------------------------------------------------"
    local i=0
    while (( i < total )); do
        local num=$((i + 1))
        local type_lbl="${ZB_CAT_TYPES[$i]}"
        local cat_path="${ZB_CAT_PATHS[$i]}"
        local chain_id="${ZB_CAT_CHAINS[$i]}"
        if [[ "$chain_id" == ffi-* || "$cat_path" == *"Forever-Forward-Incremental"* ]]; then
            if [[ "$type_lbl" == "incr" ]]; then
                type_lbl="ffi-incr(#${ZB_CAT_SEQS[$i]})"
            else
                type_lbl="ffi-full"
            fi
        elif [[ "$cat_path" == *"Synthetic-Full-Backup"* ]]; then
            if [[ "$type_lbl" == "incr" ]]; then
                type_lbl="sfb-incr(#${ZB_CAT_SEQS[$i]})"
            else
                type_lbl="synth-full"
            fi
        elif [[ "$type_lbl" == "incr" ]]; then
            type_lbl="incr(#${ZB_CAT_SEQS[$i]})"
        fi
        printf '%-4s %-15s %-15s %-21s %-7s %-11s %s\n' \
            "[$num]" \
            "${ZB_CAT_JOBS[$i]}" \
            "$type_lbl" \
            "${ZB_CAT_DATES[$i]}" \
            "${ZB_CAT_ACCOUNTS[$i]}" \
            "$(zb_human_bytes "${ZB_CAT_BYTES[$i]}")" \
            "${ZB_CAT_IDS[$i]}"
        i=$((i + 1))
    done
}

# Resolve user selector (1-based catalog index, backup_id, or direct directory path) -> sets ZB_SELECTED_IDX & ZB_SELECTED_DIR
zb_resolve_backup_selector() {
    local selector="$1"
    local custom_dir="${2:-}"
    local filter_job="${3:-}"
    ZB_SELECTED_IDX=-1
    ZB_SELECTED_DIR=""

    if [[ -z "$custom_dir" && -z "$filter_job" && -d "$selector" ]]; then
        zb_discover_backups "$selector"
        if (( ${#ZB_CAT_PATHS[@]} == 1 )); then
            ZB_SELECTED_IDX=0
            ZB_SELECTED_DIR="${ZB_CAT_PATHS[0]}"
            return 0
        fi
    fi

    zb_discover_backups "$custom_dir" "$filter_job" || return 1
    local total="${#ZB_CAT_PATHS[@]}"
    (( total > 0 )) || { zb_err "No backups available to select."; return 1; }

    if [[ "$selector" =~ ^[0-9]+$ ]]; then
        local idx=$((10#$selector - 1))
        if (( idx >= 0 && idx < total )); then
            ZB_SELECTED_IDX="$idx"
            ZB_SELECTED_DIR="${ZB_CAT_PATHS[$idx]}"
            return 0
        fi
    fi

    local i=0
    while (( i < total )); do
        if [[ "${ZB_CAT_IDS[$i]}" == "$selector" || "${ZB_CAT_PATHS[$i]}" == "$selector" || "${ZB_CAT_PATHS[$i]##*/}" == "$selector" ]]; then
            ZB_SELECTED_IDX="$i"
            ZB_SELECTED_DIR="${ZB_CAT_PATHS[$i]}"
            return 0
        fi
        i=$((i + 1))
    done

    zb_err "Backup not found for selector: '$selector'"
    return 1
}

# Given a selected snapshot directory, build ordered array ZB_RESTORE_CHAIN_DIRS=(base_full ... target_incr)
zb_resolve_restore_chain() {
    local target_dir="$1"
    ZB_RESTORE_CHAIN_DIRS=()

    if [[ -d "$target_dir" ]]; then
        target_dir="$(cd "$target_dir" && pwd)"
    fi

    if [[ -f "$target_dir/manifest" ]]; then
        zb_read_manifest_meta "$target_dir/manifest" || return 1
        if [[ "$MF_FORMAT" == zb-backup-v2 && "$MF_BACKUP_TYPE" != incr ]]; then
            zb_validate_chain "$target_dir" || { zb_err "Invalid full snapshot metadata."; return 1; }
        fi
        if [[ "$MF_BACKUP_TYPE" == "incr" ]]; then
            local chain_parent="${target_dir%/*}"
            local target_chain_id="${MF_CHAIN_ID:-}"
            local target_seq="${MF_CHAIN_SEQ:-}"
            [[ "$target_seq" =~ ^[0-9]+$ ]] || {
                zb_err "Invalid or corrupted chain_seq in manifest: $target_dir/manifest"
                return 1
            }
            local target_seq_num=$((10#$target_seq))
            local -a all_steps=()
            local s
            while IFS= read -r s; do
                [[ -n "$s" ]] && all_steps+=("$s")
            done < <(zb_list_chain_steps "$chain_parent" "$target_chain_id")

            (( ${#all_steps[@]} > 0 )) || { zb_err "Chain directory is empty or missing 000_full base: $chain_parent"; return 1; }
            zb_read_manifest_meta "${all_steps[0]}/manifest" || return 1
            [[ "$MF_BACKUP_TYPE" == "full" && "${MF_CHAIN_SEQ:-}" =~ ^[0-9]+$ && "$((10#${MF_CHAIN_SEQ}))" == "0" ]] || {
                zb_err "Chain '$chain_parent' is missing its 000_full base snapshot; cannot safely restore incremental step."
                return 1
            }

            local step step_abs expected_seq=0 cur_seq=0
            local -A seen_seqs=()
            for step in "${all_steps[@]}"; do
                [[ -d "$step" ]] && step_abs="$(cd "$step" && pwd)" || step_abs="$step"
                if ! zb_read_manifest_meta "$step_abs/manifest"; then
                    ZB_RESTORE_CHAIN_DIRS=()
                    return 1
                fi
                if [[ ! "${MF_CHAIN_SEQ:-}" =~ ^[0-9]+$ ]]; then
                    ZB_RESTORE_CHAIN_DIRS=()
                    zb_err "Corrupted chain_seq in step manifest: $step_abs/manifest"
                    return 1
                fi
                cur_seq=$((10#$MF_CHAIN_SEQ))
                if (( cur_seq <= target_seq_num )); then
                    if [[ -n "${seen_seqs[$cur_seq]:-}" ]]; then
                        ZB_RESTORE_CHAIN_DIRS=()
                        zb_err "Duplicate chain sequence #${cur_seq} in chain '$target_chain_id' ($step_abs); refusing ambiguous restore."
                        return 1
                    fi
                    if (( cur_seq != expected_seq )); then
                        ZB_RESTORE_CHAIN_DIRS=()
                        zb_err "Broken incremental chain '$target_chain_id': expected step #${expected_seq} before #${cur_seq} ($step_abs)."
                        return 1
                    fi
                    seen_seqs["$cur_seq"]=1
                    ZB_RESTORE_CHAIN_DIRS+=("$step_abs")
                    expected_seq=$((expected_seq + 1))
                fi
            done
            if (( ${#ZB_RESTORE_CHAIN_DIRS[@]} != target_seq_num + 1 )); then
                local found_steps="${#ZB_RESTORE_CHAIN_DIRS[@]}"
                ZB_RESTORE_CHAIN_DIRS=()
                zb_err "Incomplete incremental chain for '$target_dir' (found ${found_steps} steps, expected $((target_seq_num + 1)))."
                return 1
            fi
            zb_validate_chain "${ZB_RESTORE_CHAIN_DIRS[@]}" || {
                ZB_RESTORE_CHAIN_DIRS=()
                zb_err "Invalid backup parent, source or checkpoint sequence."
                return 1
            }
            local last_resolved="${ZB_RESTORE_CHAIN_DIRS[$((${#ZB_RESTORE_CHAIN_DIRS[@]} - 1))]}"
            if [[ "$last_resolved" != "$target_dir" ]]; then
                ZB_RESTORE_CHAIN_DIRS=()
                zb_err "Target snapshot '$target_dir' was not matched cleanly at the end of chain '$target_chain_id' (got: '$last_resolved')."
                return 1
            fi
            return 0
        fi
    fi

    ZB_RESTORE_CHAIN_DIRS=("$target_dir")
    return 0
}

zb_inspect_snapshot() {
    local selector="$1"
    local custom_dir="${2:-}"
    local search_kw="${3:-}"
    local filter_job="${4:-}"

    zb_resolve_backup_selector "$selector" "$custom_dir" "$filter_job" || return 1
    local i="$ZB_SELECTED_IDX"
    local dir="$ZB_SELECTED_DIR"

    local chain_ok=1
    zb_resolve_restore_chain "$dir" || chain_ok=0

    zb_msg "============================================================"
    zb_msg "BACKUP SNAPSHOT DETAILS"
    zb_msg "============================================================"
    zb_msg "  Backup ID          : ${ZB_CAT_IDS[$i]}"
    zb_msg "  Job                : ${ZB_CAT_JOBS[$i]}"
    zb_msg "  Format / Type      : ${ZB_CAT_FORMATS[$i]} / ${ZB_CAT_TYPES[$i]}"
    zb_msg "  Created At (UTC)   : ${ZB_CAT_DATES[$i]}"
    zb_msg "  Snapshot Size      : $(zb_human_bytes "${ZB_CAT_BYTES[$i]}")"
    zb_msg "  Directory Path     : $dir"
    if (( chain_ok == 0 )); then
        zb_msg "  Restore Chain      : BROKEN / INCOMPLETE (cannot restore this incremental snapshot)"
    elif (( ${#ZB_RESTORE_CHAIN_DIRS[@]} > 1 )); then
        zb_msg "  Restore Chain      : ${#ZB_RESTORE_CHAIN_DIRS[@]} sequential steps (000_full -> ... -> ${dir##*/})"
    fi

    if [[ -f "$dir/domains/domains.txt" ]]; then
        local dom_inline
        dom_inline="$(tr '\n' ' ' < "$dir/domains/domains.txt")"
        zb_msg "  Domains            : $dom_inline"
    fi

    zb_msg "------------------------------------------------------------"
    zb_msg "ACCOUNTS IN SNAPSHOT (${ZB_CAT_ACCOUNTS[$i]}):"
    if [[ -f "$dir/accounts/active_accounts.txt" ]]; then
        local u idx=0 shown=0
        while IFS= read -r u || [[ -n "$u" ]]; do
            u="$(zb_trim "$u")"
            [[ -n "$u" ]] || continue
            idx=$((idx + 1))
            if [[ -n "$search_kw" && "${u,,}" != *"${search_kw,,}"* ]]; then
                continue
            fi
            local mbox_note="(no .tgz)"
            if [[ -f "$dir/mailboxes/${u}.tgz" ]]; then
                local bsz
                bsz="$(wc -c < "$dir/mailboxes/${u}.tgz" | awk '{print $1}')"
                mbox_note="$(zb_human_bytes "$bsz")"
            elif [[ -f "$dir/mailboxes/${u}.empty" ]]; then
                mbox_note="(unchanged delta)"
            fi
            printf '  %4d) %-42s %s\n' "$idx" "$u" "$mbox_note"
            shown=$((shown + 1))
        done < "$dir/accounts/active_accounts.txt"
        if [[ -n "$search_kw" ]]; then
            zb_msg "  -> Matched $shown account(s) for keyword '$search_kw'."
        fi
    fi
    zb_msg "============================================================"
}

# Build filtered list of accounts from snapshot according to restore scope (`all` | `domain` | `users`)
zb_select_restore_accounts() {
    local snap_dir="$1"
    local scope_kind="$2"
    local scope_arg="$3"
    local out_file="$4"

    local src_acc="$snap_dir/accounts/active_accounts.txt"
    [[ -f "$src_acc" ]] || { zb_err "Snapshot is missing accounts/active_accounts.txt: $snap_dir"; return 1; }
    : > "$out_file"

    case "$scope_kind" in
        all)
            tr -d '\r' < "$src_acc" | awk 'NF { print $1 }' > "$out_file"
            ;;
        domain)
            [[ -n "$scope_arg" ]] || { zb_err "Specify at least one domain for '--domain'."; return 1; }
            local -a doms=()
            local d
            IFS=',' read -r -a doms <<< "$scope_arg"
            for d in "${doms[@]+"${doms[@]}"}"; do
                d="$(zb_trim "$d")"
                [[ -n "$d" ]] || continue
                zb_valid_domain "$d" || { zb_err "Invalid domain name in '--domain': $d"; return 1; }
                tr -d '\r' < "$src_acc" | awk -v sfx="@${d,,}" '
                    {
                        l = tolower($1)
                        if (length(l) > length(sfx) && substr(l, length(l) - length(sfx) + 1) == sfx) print $1
                    }
                ' >> "$out_file"
            done
            LC_ALL=C sort -u -o "$out_file" "$out_file"
            ;;
        users)
            [[ -n "$scope_arg" ]] || { zb_err "Specify at least one email address for '--users'."; return 1; }
            local -a usrs=()
            local u matched_u
            IFS=',' read -r -a usrs <<< "$scope_arg"
            for u in "${usrs[@]+"${usrs[@]}"}"; do
                u="$(zb_trim "$u")"
                [[ -n "$u" ]] || continue
                zb_valid_email "$u" || { zb_err "Invalid email address in '--users': $u"; return 1; }
                matched_u="$(tr -d '\r' < "$src_acc" | grep -Fix -m 1 -- "$u" 2>/dev/null || true)"
                if [[ -n "$matched_u" ]]; then
                    printf '%s\n' "$matched_u" >> "$out_file"
                elif [[ -f "$snap_dir/mailboxes/${u}.tgz" || -f "$snap_dir/accounts/${u}.ldif" ]]; then
                    printf '%s\n' "$u" >> "$out_file"
                elif [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
                    matched_u="$(tr -d '\r' < "$snap_dir/dl/distribution_lists.txt" | grep -Fix -m 1 -- "$u" 2>/dev/null || true)"
                    if [[ -n "$matched_u" ]]; then
                        printf '%s\n' "$matched_u" >> "$out_file"
                    else
                        zb_err "Requested account or list missing: $u"
                        return 1
                    fi
                else
                    zb_err "Requested account or list missing: $u"
                    return 1
                fi
            done
            LC_ALL=C sort -u -o "$out_file" "$out_file"
            ;;
        *)
            zb_err "Invalid restore scope: $scope_kind"
            return 1
            ;;
    esac

    [[ -s "$out_file" ]] || { zb_err "No matching accounts found in backup for restore."; return 1; }
    return 0
}

ZB_EXIST_DOMS_FILE=""
ZB_EXIST_ACCS_FILE=""
ZB_EXIST_DLS_FILE=""
ZB_EXIST_DOMS_READY=0
ZB_EXIST_ACCS_READY=0
ZB_EXIST_DLS_READY=0
ZB_RESTORE_LEGACY_TMP=""

zb_init_restore_ldap_cache() {
    zb_cleanup_restore_ldap_cache
    local raw_d raw_a raw_l
    ZB_EXIST_DOMS_FILE="$(mktemp "$ZB_RUN_DIR/.exist_doms.XXXXXX")" || return 1
    ZB_EXIST_ACCS_FILE="$(mktemp "$ZB_RUN_DIR/.exist_accs.XXXXXX")" || return 1
    ZB_EXIST_DLS_FILE="$(mktemp "$ZB_RUN_DIR/.exist_dls.XXXXXX")" || return 1
    raw_d="$(mktemp "$ZB_RUN_DIR/.raw_doms.XXXXXX")" || return 1
    raw_a="$(mktemp "$ZB_RUN_DIR/.raw_accs.XXXXXX")" || { rm -f -- "$raw_d"; return 1; }
    raw_l="$(mktemp "$ZB_RUN_DIR/.raw_dls.XXXXXX")" || { rm -f -- "$raw_d" "$raw_a"; return 1; }

    if zmprov -l gad </dev/null > "$raw_d" 2>/dev/null; then
        tr -d '\r' < "$raw_d" | awk 'NF { print tolower($0) }' | LC_ALL=C sort -u > "$ZB_EXIST_DOMS_FILE"
        ZB_EXIST_DOMS_READY=1
    fi
    if zmprov -l gaa </dev/null > "$raw_a" 2>/dev/null; then
        tr -d '\r' < "$raw_a" | awk 'NF { print tolower($0) }' | LC_ALL=C sort -u > "$ZB_EXIST_ACCS_FILE"
        ZB_EXIST_ACCS_READY=1
    fi
    if zmprov -l gadl </dev/null > "$raw_l" 2>/dev/null; then
        tr -d '\r' < "$raw_l" | awk 'NF { print tolower($0) }' | LC_ALL=C sort -u > "$ZB_EXIST_DLS_FILE"
        ZB_EXIST_DLS_READY=1
    fi
    rm -f -- "$raw_d" "$raw_a" "$raw_l"
    return 0
}

zb_cleanup_restore_ldap_cache() {
    [[ -n "${ZB_EXIST_DOMS_FILE:-}" ]] && rm -f -- "$ZB_EXIST_DOMS_FILE"
    [[ -n "${ZB_EXIST_ACCS_FILE:-}" ]] && rm -f -- "$ZB_EXIST_ACCS_FILE"
    [[ -n "${ZB_EXIST_DLS_FILE:-}" ]] && rm -f -- "$ZB_EXIST_DLS_FILE"
    ZB_EXIST_DOMS_FILE=""
    ZB_EXIST_ACCS_FILE=""
    ZB_EXIST_DLS_FILE=""
    ZB_EXIST_DOMS_READY=0
    ZB_EXIST_ACCS_READY=0
    ZB_EXIST_DLS_READY=0
}

zb_domain_exists() {
    local dom="$1"
    if (( ZB_EXIST_DOMS_READY == 1 )) && [[ -n "${ZB_EXIST_DOMS_FILE:-}" && -f "$ZB_EXIST_DOMS_FILE" ]]; then
        if grep -Fxq -- "${dom,,}" "$ZB_EXIST_DOMS_FILE"; then
            return 0
        fi
        return 1
    fi
    zmprov -l gd "$dom" zimbraId </dev/null >/dev/null 2>&1
}

zb_account_exists() {
    local email="$1"
    if (( ZB_EXIST_ACCS_READY == 1 )) && [[ -n "${ZB_EXIST_ACCS_FILE:-}" && -f "$ZB_EXIST_ACCS_FILE" ]]; then
        if grep -Fxq -- "${email,,}" "$ZB_EXIST_ACCS_FILE"; then
            return 0
        fi
        return 1
    fi
    zmprov -l ga "$email" zimbraId </dev/null >/dev/null 2>&1
}

zb_dl_exists() {
    local dl="$1"
    if (( ZB_EXIST_DLS_READY == 1 )) && [[ -n "${ZB_EXIST_DLS_FILE:-}" && -f "$ZB_EXIST_DLS_FILE" ]]; then
        if grep -Fxq -- "${dl,,}" "$ZB_EXIST_DLS_FILE"; then
            return 0
        fi
        return 1
    fi
    zmprov -l gdl "$dl" zimbraId </dev/null >/dev/null 2>&1
}

zb_find_password_file() {
    local snap_dir="$1" email="$2" fallback_dir="${3:-}"
    if [[ -s "$snap_dir/passwords/${email}.shadow" ]]; then
        printf '%s' "$snap_dir/passwords/${email}.shadow"
    elif [[ -s "$snap_dir/passwords/${email}.password" ]]; then
        printf '%s' "$snap_dir/passwords/${email}.password"
    elif [[ -s "$snap_dir/passwords/${email}.passwd" ]]; then
        printf '%s' "$snap_dir/passwords/${email}.passwd"
    elif [[ -s "$snap_dir/userpass/${email}.shadow" ]]; then
        printf '%s' "$snap_dir/userpass/${email}.shadow"
    elif [[ -n "$fallback_dir" && -s "$fallback_dir/passwords/${email}.shadow" ]]; then
        printf '%s' "$fallback_dir/passwords/${email}.shadow"
    fi
}

zb_find_alias_file() {
    local snap_dir="$1" email="$2" fallback_dir="${3:-}"
    if [[ -s "$snap_dir/aliases/${email}.txt" ]]; then
        printf '%s' "$snap_dir/aliases/${email}.txt"
    elif [[ -s "$snap_dir/alias/${email}.txt" ]]; then
        printf '%s' "$snap_dir/alias/${email}.txt"
    elif [[ -n "$fallback_dir" && -s "$fallback_dir/aliases/${email}.txt" ]]; then
        printf '%s' "$fallback_dir/aliases/${email}.txt"
    fi
}

zb_find_sieve_in_file() {
    local snap_dir="$1" email="$2" fallback_dir="${3:-}"
    if [[ -s "$snap_dir/filters/${email}.sieve" ]]; then
        printf '%s' "$snap_dir/filters/${email}.sieve"
    elif [[ -s "$snap_dir/filter/${email}.sieve" ]]; then
        printf '%s' "$snap_dir/filter/${email}.sieve"
    elif [[ -n "$fallback_dir" && -s "$fallback_dir/filters/${email}.sieve" ]]; then
        printf '%s' "$fallback_dir/filters/${email}.sieve"
    fi
}

zb_apply_restored_signature() {
    local acct="$1" name_b64="$2" html_b64="$3" text_b64="$4"
    [[ -n "$name_b64" ]] || return 0
    [[ -n "$html_b64" || -n "$text_b64" ]] || return 0
    local sig_name sig_html="" sig_text=""
    sig_name="$(printf '%s' "$name_b64" | base64 -d 2>/dev/null || printf '%s' "$name_b64" | base64 --decode 2>/dev/null || printf 'Default')"
    local -a sig_args=()
    if [[ -n "$html_b64" ]]; then
        sig_html="$(printf '%s' "$html_b64" | base64 -d 2>/dev/null || printf '%s' "$html_b64" | base64 --decode 2>/dev/null || printf '')"
        sig_args+=(zimbraPrefMailSignatureHTML "$sig_html")
    fi
    if [[ -n "$text_b64" ]]; then
        sig_text="$(printf '%s' "$text_b64" | base64 -d 2>/dev/null || printf '%s' "$text_b64" | base64 --decode 2>/dev/null || printf '')"
        sig_args+=(zimbraPrefMailSignature "$sig_text")
    fi
    (( ${#sig_args[@]} > 0 )) || return 0
    zb_zmprov_write csig "$acct" "$sig_name" "${sig_args[@]}" || \
        zb_zmprov_write msig "$acct" "$sig_name" "${sig_args[@]}"
}

# Restore LDAP metadata (domains, accounts, attrs, hashes, aliases, DLs, signatures, Sieve, admins)
zb_restore_ldap_metadata() {
    local snap_dir="$1"
    local scope_kind="$2"
    local acc_list_file="$3"
    local target_user_override="${4:-}"
    local deferred_status_file="${5:-}"
    local only_part="${6:-all}"
    local restore_mode="${7:-modify}"

    local metadata_failed=0
    local legacy_ext_dir=""
    legacy_ext_dir="$(mktemp -d "$ZB_RUN_DIR/.legacy_ext.XXXXXX")" || return 1
    ZB_RESTORE_LEGACY_TMP="$legacy_ext_dir"

    # Collect required domains
    local req_doms
    req_doms="$(mktemp "$ZB_RUN_DIR/.rest_doms.XXXXXX")" || { rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
    if [[ -n "$target_user_override" ]]; then
        printf '%s\n' "${target_user_override#*@}" > "$req_doms"
    elif [[ "$scope_kind" == "all" && -f "$snap_dir/domains/domains.txt" ]]; then
        tr -d '\r' < "$snap_dir/domains/domains.txt" | awk 'NF { print $1 }' > "$req_doms"
    else
        awk -F'@' 'NF == 2 { print $2 }' "$acc_list_file" | LC_ALL=C sort -u > "$req_doms"
    fi

    zb_log "[LDAP 1/7] Checking / creating domains..."
    local dom b_doms=""
    b_doms="$(mktemp "$ZB_RUN_DIR/.b_doms.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
    while IFS= read -r dom <&3 || [[ -n "$dom" ]]; do
        dom="$(zb_trim "$dom")"
        [[ -n "$dom" ]] || continue
        if ! zb_valid_domain "$dom"; then
            zb_warn "Skipping invalid domain entry in snapshot metadata: $dom"
            continue
        fi
        if ! zb_domain_exists "$dom"; then
            zb_log "  + Creating domain: $dom"
            printf 'cd %s\n' "$dom" >> "$b_doms"
        fi
    done 3< "$req_doms"
    if ! zb_zmprov_batch "$b_doms"; then
        zb_warn "Warning while creating one or more domains"
        return 1
    elif [[ -s "$b_doms" && -n "${ZB_EXIST_DOMS_FILE:-}" && -f "$ZB_EXIST_DOMS_FILE" ]]; then
        awk '/^cd / { print tolower($2) }' "$b_doms" >> "$ZB_EXIST_DOMS_FILE"
    fi
    rm -f -- "$b_doms"

    zb_log "[LDAP 2/7] Restoring accounts, UTF-8 attributes, quotas, and password hashes..."
    local src_email dest_email b_ca="" b_act="" b_pw=""
    b_ca="$(mktemp "$ZB_RUN_DIR/.b_ca.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
    b_act="$(mktemp "$ZB_RUN_DIR/.b_act.XXXXXX")" || { rm -f -- "$req_doms" "$b_ca"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
    b_pw="$(mktemp "$ZB_RUN_DIR/.b_pw.XXXXXX")" || { rm -f -- "$req_doms" "$b_ca" "$b_act"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }

    # Pass 2a: Batch-create all missing accounts in 1 JVM (record pre-existing accounts for non-destructive modes)
    local ca_seq=0
    local -A acct_preexisted=()
    while IFS= read -r src_email <&3 || [[ -n "$src_email" ]]; do
        src_email="$(zb_trim "$src_email")"
        [[ -n "$src_email" ]] || continue
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            if grep -Fixq -- "$src_email" "$snap_dir/dl/distribution_lists.txt"; then
                continue
            fi
        fi
        dest_email="${target_user_override:-$src_email}"
        if ! zb_valid_email "$dest_email"; then
            zb_warn "Skipping invalid account email in snapshot metadata: $dest_email"
            continue
        fi
        if ! zb_account_exists "$dest_email"; then
            ca_seq=$((ca_seq + 1))
            local tmp_pass="Tmp$(date +%s)${ca_seq}$$Aa1!"
            zb_log "  + Creating account: $dest_email"
            printf 'ca %s %s\n' "$dest_email" "$tmp_pass" >> "$b_ca"
        else
            acct_preexisted["${dest_email,,}"]=1
        fi
    done 3< "$acc_list_file"
    if ! zb_zmprov_batch "$b_ca"; then
        zb_warn "Warning while creating one or more accounts"
        return 1
    elif [[ -s "$b_ca" && -n "${ZB_EXIST_ACCS_FILE:-}" && -f "$ZB_EXIST_ACCS_FILE" ]]; then
        awk '/^ca / { print tolower($2) }' "$b_ca" >> "$ZB_EXIST_ACCS_FILE"
    fi
    rm -f -- "$b_ca"

    # Pass 2b: Restore UTF-8 attributes & queue batch password hashes
    local is_cross_user_redirect=0
    while IFS= read -r src_email <&3 || [[ -n "$src_email" ]]; do
        src_email="$(zb_trim "$src_email")"
        [[ -n "$src_email" ]] || continue
        # Skip distribution lists / groups so they are never created as mailboxes
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            if grep -Fixq -- "$src_email" "$snap_dir/dl/distribution_lists.txt"; then
                continue
            fi
        fi
        dest_email="${target_user_override:-$src_email}"
        zb_valid_email "$dest_email" || continue

        # When redirecting restore to a different existing target user, OR restoring into a subfolder
        # of an already-existing live account, preserve live password/attributes/filters/signatures
        # and only temporarily activate the account if non-active so REST import succeeds.
        if [[ ( -n "$target_user_override" && "${target_user_override,,}" != "${src_email,,}" ) || ( "$restore_mode" == "subfolder" && "$only_part" != "ldap" && -n "${acct_preexisted[${dest_email,,}]:-}" ) ]]; then
            if [[ -n "$target_user_override" && "${target_user_override,,}" != "${src_email,,}" ]]; then
                is_cross_user_redirect=1
            else
                zb_log "  * Preserving live LDAP password/attributes for existing account $dest_email (mode=subfolder)"
            fi
            if [[ "$only_part" != "ldap" ]]; then
                local redir_st=""
                redir_st="$(zb_read_account_status "$dest_email")" || return 1
                if [[ -n "$redir_st" && "$redir_st" != "active" ]]; then
                    (( allow_activation )) || { zb_err "Inactive destination. Use --allow-activation only if approved."; return 1; }
                    if [[ -n "$deferred_status_file" ]]; then
                        printf '%s\t%s\n' "$dest_email" "$redir_st" >> "$deferred_status_file" || return 1
                    fi
                    printf 'ma %s zimbraAccountStatus active\n' "$dest_email" >> "$b_act" || return 1
                fi
            fi
            continue
        fi

        # Restore attributes from zb-backup-v2 `.attrs` (or unfold legacy `.ldif` into $ZB_RUN_DIR without writing $snap_dir)
        local attrs_file="$snap_dir/attributes/${src_email}.attrs"
        if [[ ! -f "$attrs_file" && -f "$snap_dir/accounts/${src_email}.ldif" ]]; then
            zb_extract_account_artifacts "$snap_dir/accounts/${src_email}.ldif" "$snap_dir" "$src_email" "$legacy_ext_dir" 2>/dev/null || true
            attrs_file="$legacy_ext_dir/attributes/${src_email}.attrs"
        fi

        local had_status_attr=0
        if [[ -s "$attrs_file" ]]; then
            local -a ma_args=()
            local -A seen_ma_attrs=()
            local attr val_b64 val_decoded
            while IFS=$'\t' read -r attr val_b64 <&4 || [[ -n "$attr" ]]; do
                [[ -n "$attr" && -n "$val_b64" ]] || continue
                val_decoded="$(printf '%s' "$val_b64" | base64 -d 2>/dev/null || printf '%s' "$val_b64" | base64 --decode 2>/dev/null || true)"
                if [[ "$attr" == "zimbraAccountStatus" ]]; then
                    had_status_attr=1
                fi
                if [[ "$attr" == "zimbraAccountStatus" && "$val_decoded" != "active" && "$only_part" != "ldap" ]]; then
                    # Defer setting non-active status ('closed', 'locked', 'maintenance', 'suspended')
                    # until after mailbox import, because Zimbra UserServlet/MailboxServlet rejects REST /service/home/
                    # imports on non-active accounts (HTTP 401 / account.ACCOUNT_INACTIVE).
                    if [[ -n "$deferred_status_file" ]]; then
                        printf '%s\t%s\n' "$dest_email" "$val_decoded" >> "$deferred_status_file" || return 1
                    fi
                    if [[ -n "${acct_preexisted[${dest_email,,}]:-}" && "$allow_activation" == 0 ]]; then
                        [[ "$(zb_read_account_status "$dest_email")" == active ]] || return 1
                    fi
                    printf 'ma %s zimbraAccountStatus active\n' "$dest_email" >> "$b_act" || return 1
                else
                    if [[ -n "${seen_ma_attrs[$attr]:-}" ]]; then
                        ma_args+=("+$attr" "$val_decoded")
                    else
                        ma_args+=("$attr" "$val_decoded")
                        seen_ma_attrs["$attr"]=1
                    fi
                fi
            done 4< "$attrs_file"
            if (( ${#ma_args[@]} > 0 )); then
                if ! zb_zmprov_write ma "$dest_email" "${ma_args[@]}"; then
                    local a_idx=0 a_key a_val
                    while (( a_idx < ${#ma_args[@]} )); do
                        a_key="${ma_args[$a_idx]}"
                        a_val="${ma_args[$((a_idx + 1))]}"
                        zb_zmprov_write ma "$dest_email" "$a_key" "$a_val" || metadata_failed=1
                        a_idx=$((a_idx + 2))
                    done
                fi
            fi
        fi

        # If backup had no zimbraAccountStatus (e.g. raw .tgz or minimal legacy) and existing account is non-active,
        # temporarily activate for REST import and restore live status afterward.
        if (( had_status_attr == 0 )) && [[ "$only_part" != "ldap" && -n "${acct_preexisted[${dest_email,,}]:-}" ]]; then
            local live_st=""
            live_st="$(zb_read_account_status "$dest_email")" || return 1
            if [[ -n "$live_st" && "$live_st" != "active" ]]; then
                (( allow_activation )) || { zb_err "Inactive destination. Use --allow-activation only if approved."; return 1; }
                [[ -n "$deferred_status_file" ]] && printf '%s\t%s\n' "$dest_email" "$live_st" >> "$deferred_status_file" || return 1
                printf 'ma %s zimbraAccountStatus active\n' "$dest_email" >> "$b_act" || return 1
            fi
        fi

        local pw_file
        pw_file="$(zb_find_password_file "$snap_dir" "$src_email" "$legacy_ext_dir")"
        if [[ -n "$pw_file" && -s "$pw_file" ]]; then
            local shadow_hash
            # Join RFC-2849 folded continuation lines if present in legacy .shadow files
            shadow_hash="$(awk '
                BEGIN { out = "" }
                {
                    sub(/\r$/, "")
                    if (NR == 1) { out = $0 }
                    else if (substr($0, 1, 1) == " ") { out = out substr($0, 2) }
                    else { exit }
                }
                END { printf "%s", out }
            ' "$pw_file")"
            if [[ "$shadow_hash" == userPassword::* ]]; then
                local pw_b64="${shadow_hash#userPassword::}"
                pw_b64="$(zb_trim "$pw_b64")"
                shadow_hash="$(printf '%s' "$pw_b64" | base64 -d 2>/dev/null || printf '%s' "$pw_b64" | base64 --decode 2>/dev/null || printf '')"
            else
                shadow_hash="${shadow_hash#userPassword:}"
            fi
            shadow_hash="$(zb_trim "$shadow_hash")"
            if [[ -n "$shadow_hash" ]]; then
                if [[ "$shadow_hash" != *[[:space:]\'\"\\]* ]]; then
                    printf 'ma %s userPassword %s\n' "$dest_email" "$shadow_hash" >> "$b_pw"
                else
                    zb_zmprov_write ma "$dest_email" userPassword "$shadow_hash" || { metadata_failed=1; zb_warn "Failed to restore password hash for $dest_email"; }
                fi
            fi
        fi
    done 3< "$acc_list_file"
    zb_zmprov_batch "$b_act" || return 1
    zb_zmprov_batch "$b_pw" || return 1
    rm -f -- "$b_act" "$b_pw"

    # Skip aliases, DLs, signatures, filters, admin grants when redirecting to a different target account
    if (( is_cross_user_redirect == 1 )); then
        (( ZB_ZMPROV_USE_LDAP == 1 )) && zb_flush_zimbra_cache_soap || true
        rm -f -- "$req_doms"
        rm -rf -- "$legacy_ext_dir"
        ZB_RESTORE_LEGACY_TMP=""
        return 0
    fi

    zb_log "[LDAP 3/7] Restoring account aliases..."
    local b_aaa=""
    b_aaa="$(mktemp "$ZB_RUN_DIR/.b_aaa.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
    while IFS= read -r src_email <&3 || [[ -n "$src_email" ]]; do
        src_email="$(zb_trim "$src_email")"
        [[ -n "$src_email" ]] || continue
        zb_valid_email "$src_email" || continue
        if [[ "$restore_mode" == "subfolder" && "$only_part" != "ldap" && -n "${acct_preexisted[${src_email,,}]:-}" ]]; then
            continue
        fi
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            if grep -Fixq -- "$src_email" "$snap_dir/dl/distribution_lists.txt"; then
                continue
            fi
        fi
        local alias_file alias_addr
        alias_file="$(zb_find_alias_file "$snap_dir" "$src_email" "$legacy_ext_dir")"
        [[ -n "$alias_file" && -s "$alias_file" ]] || continue
        while IFS= read -r alias_addr <&4 || [[ -n "$alias_addr" ]]; do
            alias_addr="$(zb_trim "$alias_addr")"
            [[ -n "$alias_addr" && "$alias_addr" != "$src_email" ]] || continue
            if [[ "$alias_addr" != *[[:space:]\'\"\\]* ]]; then
                printf 'aaa %s %s\n' "$src_email" "$alias_addr" >> "$b_aaa"
            else
                zb_zmprov_write aaa "$src_email" "$alias_addr" || metadata_failed=1
            fi
        done 4< "$alias_file"
    done 3< "$acc_list_file"
    zb_zmprov_batch "$b_aaa" || metadata_failed=1
    rm -f -- "$b_aaa"

    local restore_dls=0
    if [[ "$scope_kind" == "all" || "$scope_kind" == "domain" ]]; then
        restore_dls=1
    elif [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
        local dl_chk
        while IFS= read -r dl_chk <&3 || [[ -n "$dl_chk" ]]; do
            dl_chk="$(zb_trim "$dl_chk")"
            if [[ -n "$dl_chk" ]] && grep -Fixq -- "$dl_chk" "$acc_list_file" 2>/dev/null; then
                restore_dls=1
                break
            fi
        done 3< "$snap_dir/dl/distribution_lists.txt"
    fi

    if (( restore_dls == 1 )); then
        zb_log "[LDAP 4/7] Restoring Distribution Lists, attributes, aliases, and members..."
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            local dl dl_dom member b_cdl="" b_adla="" b_adlm=""
            local -a dls_to_restore=()
            b_cdl="$(mktemp "$ZB_RUN_DIR/.b_cdl.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }

            # Pass 1: Filter DLs in scope and batch-create missing DLs
            while IFS= read -r dl <&3 || [[ -n "$dl" ]]; do
                dl="$(zb_trim "$dl")"
                [[ -n "$dl" ]] || continue
                zb_valid_email "$dl" || { zb_warn "Skipping invalid DL entry in snapshot metadata: $dl"; continue; }
                dl_dom="${dl#*@}"

                if [[ "$scope_kind" == "all" || "$scope_kind" == "domain" ]]; then
                    grep -Fixq -- "$dl_dom" "$req_doms" || continue
                else
                    grep -Fixq -- "$dl" "$acc_list_file" 2>/dev/null || continue
                fi

                dls_to_restore+=("$dl")

                if ! zb_dl_exists "$dl"; then
                    zb_log "  + Creating distribution list: $dl"
                    printf 'cdl %s\n' "$dl" >> "$b_cdl"
                fi
            done 3< "$snap_dir/dl/distribution_lists.txt"
            if ! zb_zmprov_batch "$b_cdl"; then
                zb_warn "Warning creating one or more distribution lists"
                return 1
            elif [[ -s "$b_cdl" && -n "${ZB_EXIST_DLS_FILE:-}" && -f "$ZB_EXIST_DLS_FILE" ]]; then
                awk '/^cdl / { print tolower($2) }' "$b_cdl" >> "$ZB_EXIST_DLS_FILE"
            fi
            rm -f -- "$b_cdl"

            # Pass 2: Restore attributes, aliases, and members for all created DLs
            if (( ${#dls_to_restore[@]} > 0 )); then
                b_adla="$(mktemp "$ZB_RUN_DIR/.b_adla.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
                b_adlm="$(mktemp "$ZB_RUN_DIR/.b_adlm.XXXXXX")" || { rm -f -- "$req_doms" "$b_adla"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
                for dl in "${dls_to_restore[@]}"; do
                    [[ -n "$dl" ]] || continue

                    # Restore DL attributes (displayName, description, status, hideInGal, notes, policies, owner)
                    local dl_attrs_file="$snap_dir/dl/${dl}.attrs"
                    if [[ ! -f "$dl_attrs_file" && -f "$snap_dir/dl/${dl}.ldif" ]]; then
                        zb_extract_dl_artifacts "$snap_dir/dl/${dl}.ldif" "$snap_dir" "$dl" "$legacy_ext_dir" 2>/dev/null || true
                        dl_attrs_file="$legacy_ext_dir/dl/${dl}.attrs"
                    fi

                    if [[ -s "$dl_attrs_file" ]]; then
                        local -a mdl_args=()
                        local -A seen_mdl_attrs=()
                        local attr val_b64 val_decoded
                        while IFS=$'\t' read -r attr val_b64 <&4 || [[ -n "$attr" ]]; do
                            [[ -n "$attr" && -n "$val_b64" ]] || continue
                            val_decoded="$(printf '%s' "$val_b64" | base64 -d 2>/dev/null || printf '%s' "$val_b64" | base64 --decode 2>/dev/null || true)"
                            if [[ -n "${seen_mdl_attrs[$attr]:-}" ]]; then
                                mdl_args+=("+$attr" "$val_decoded")
                            else
                                mdl_args+=("$attr" "$val_decoded")
                                seen_mdl_attrs["$attr"]=1
                            fi
                        done 4< "$dl_attrs_file"
                        if (( ${#mdl_args[@]} > 0 )); then
                            if ! zb_zmprov_write mdl "$dl" "${mdl_args[@]}"; then
                                local d_idx=0 d_key d_val
                                while (( d_idx < ${#mdl_args[@]} )); do
                                    d_key="${mdl_args[$d_idx]}"
                                    d_val="${mdl_args[$((d_idx + 1))]}"
                                    zb_zmprov_write mdl "$dl" "$d_key" "$d_val" || metadata_failed=1
                                    d_idx=$((d_idx + 2))
                                done
                            fi
                        fi
                    fi

                    # Queue DL aliases
                    local dl_alias_file="$snap_dir/dl/${dl}.aliases"
                    if [[ ! -f "$dl_alias_file" && -f "$snap_dir/dl/${dl}.ldif" ]]; then
                        dl_alias_file="$legacy_ext_dir/dl/${dl}.aliases"
                    fi
                    if [[ -s "$dl_alias_file" ]]; then
                        local dl_alias
                        while IFS= read -r dl_alias <&4 || [[ -n "$dl_alias" ]]; do
                            dl_alias="$(zb_trim "$dl_alias")"
                            [[ -n "$dl_alias" && "$dl_alias" != "$dl" && "$dl_alias" != *[[:space:]\'\"\\]* ]] || continue
                            printf 'adla %s %s\n' "$dl" "$dl_alias" >> "$b_adla"
                        done 4< "$dl_alias_file"
                    fi

                    # Queue DL members
                    local dl_members_file="$snap_dir/dl/${dl}.members"
                    if [[ ! -f "$dl_members_file" && -f "$snap_dir/dl/${dl}.ldif" ]]; then
                        dl_members_file="$legacy_ext_dir/dl/${dl}.members"
                    fi
                    if [[ -s "$dl_members_file" ]]; then
                        while IFS= read -r member <&4 || [[ -n "$member" ]]; do
                            member="$(zb_trim "$member")"
                            if [[ -n "$member" && "$member" != \#* && "$member" == *@* && "$member" != *[[:space:]\'\"\\]* ]]; then
                                printf 'adlm %s %s\n' "$dl" "$member" >> "$b_adlm"
                            fi
                        done 4< "$dl_members_file"
                    fi
                done
                zb_zmprov_batch "$b_adla" || metadata_failed=1
                zb_zmprov_batch "$b_adlm" || metadata_failed=1
                rm -f -- "$b_adla" "$b_adlm"
            fi
        fi
    else
        zb_log "[LDAP 4/7] Skipping Distribution Lists (no distribution lists in scope)."
    fi

    zb_log "[LDAP 5/7] Restoring email signatures..."
    while IFS= read -r src_email <&3 || [[ -n "$src_email" ]]; do
        src_email="$(zb_trim "$src_email")"
        [[ -n "$src_email" ]] || continue
        zb_valid_email "$src_email" || continue
        if [[ "$restore_mode" == "subfolder" && "$only_part" != "ldap" && -n "${acct_preexisted[${src_email,,}]:-}" ]]; then
            continue
        fi
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            if grep -Fixq -- "$src_email" "$snap_dir/dl/distribution_lists.txt"; then
                continue
            fi
        fi
        local sig_file="$snap_dir/signatures/${src_email}.sigs"
        if [[ -s "$sig_file" ]]; then
            local cur_name_b64="" cur_html_b64="" cur_text_b64=""
            local name_b64 sig_attr content_b64
            while IFS=$'\t' read -r name_b64 sig_attr content_b64 <&4 || [[ -n "$name_b64" ]]; do
                [[ -n "$name_b64" && -n "$content_b64" ]] || continue
                if [[ -n "$cur_name_b64" && "$name_b64" != "$cur_name_b64" ]]; then
                    zb_apply_restored_signature "$src_email" "$cur_name_b64" "$cur_html_b64" "$cur_text_b64" || metadata_failed=1
                    cur_html_b64=""
                    cur_text_b64=""
                fi
                cur_name_b64="$name_b64"
                case "$sig_attr" in
                    zimbraPrefMailSignatureHTML) cur_html_b64="$content_b64" ;;
                    zimbraPrefMailSignature) cur_text_b64="$content_b64" ;;
                esac
            done 4< "$sig_file"
            if [[ -n "$cur_name_b64" ]]; then
                zb_apply_restored_signature "$src_email" "$cur_name_b64" "$cur_html_b64" "$cur_text_b64" || metadata_failed=1
            fi
        elif [[ -s "$snap_dir/signature/${src_email}.sig" ]]; then
            # Legacy signature fallback
            local legacy_sig
            legacy_sig="$(cat "$snap_dir/signature/${src_email}.sig")"
            [[ -n "$legacy_sig" ]] && zb_zmprov_write csig "$src_email" "Restored" zimbraPrefMailSignatureHTML "$legacy_sig" || metadata_failed=1
        fi
    done 3< "$acc_list_file"

    zb_log "[LDAP 6/7] Restoring Sieve mail filters..."
    while IFS= read -r src_email <&3 || [[ -n "$src_email" ]]; do
        src_email="$(zb_trim "$src_email")"
        [[ -n "$src_email" ]] || continue
        zb_valid_email "$src_email" || continue
        if [[ "$restore_mode" == "subfolder" && "$only_part" != "ldap" && -n "${acct_preexisted[${src_email,,}]:-}" ]]; then
            continue
        fi
        if [[ -s "$snap_dir/dl/distribution_lists.txt" ]]; then
            if grep -Fixq -- "$src_email" "$snap_dir/dl/distribution_lists.txt"; then
                continue
            fi
        fi
        local sieve_in sieve_out=""
        sieve_in="$(zb_find_sieve_in_file "$snap_dir" "$src_email" "$legacy_ext_dir")"
        if [[ -n "$sieve_in" && -s "$sieve_in" ]]; then
            zb_zmprov_write ma "$src_email" zimbraMailSieveScript "$(cat "$sieve_in")" || metadata_failed=1
        fi
        if [[ -s "$snap_dir/filters/${src_email}.out.sieve" ]]; then
            sieve_out="$snap_dir/filters/${src_email}.out.sieve"
        elif [[ -s "$legacy_ext_dir/filters/${src_email}.out.sieve" ]]; then
            sieve_out="$legacy_ext_dir/filters/${src_email}.out.sieve"
        fi
        if [[ -n "$sieve_out" ]]; then
            zb_zmprov_write ma "$src_email" zimbraMailOutgoingSieveScript "$(cat "$sieve_out")" || metadata_failed=1
        fi
    done 3< "$acc_list_file"

    if [[ -s "$snap_dir/admins/admins.txt" ]]; then
        zb_log "[LDAP 7/7] Restoring global administrator privileges..."
        local adm restored_any_adm=0 b_adm=""
        b_adm="$(mktemp "$ZB_RUN_DIR/.b_adm.XXXXXX")" || { rm -f -- "$req_doms"; rm -rf -- "$legacy_ext_dir"; ZB_RESTORE_LEGACY_TMP=""; return 1; }
        while IFS= read -r adm <&3 || [[ -n "$adm" ]]; do
            adm="$(zb_trim "$adm")"
            [[ -n "$adm" ]] || continue
            zb_valid_email "$adm" || { zb_warn "Skipping invalid admin entry in snapshot metadata: $adm"; continue; }
            if [[ "$scope_kind" == "all" ]] || grep -Fixq -- "$adm" "$acc_list_file" 2>/dev/null; then
                zb_log "  + Restoring admin rights: $adm"
                printf 'ma %s zimbraIsAdminAccount TRUE\n' "$adm" >> "$b_adm"
                restored_any_adm=1
            fi
        done 3< "$snap_dir/admins/admins.txt"
        zb_zmprov_batch "$b_adm" || metadata_failed=1
        rm -f -- "$b_adm"
        if (( restored_any_adm == 0 )) && [[ "$scope_kind" != "all" ]]; then
            zb_log "[LDAP 7/7] No admin accounts in selected restore scope."
        fi
    else
        zb_log "[LDAP 7/7] Skipping global admin role changes (no admin records in backup)."
    fi

    # When direct LDAP mode (zmprov -l) was used due to local SSL/PKIX issues, flush mailboxd's
    # in-memory account/domain cache over curl -k SOAP so newly created/activated accounts import immediately.
    if (( ZB_ZMPROV_USE_LDAP == 1 )); then
        zb_flush_zimbra_cache_soap || true
    fi

    rm -f -- "$req_doms"
    rm -rf -- "$legacy_ext_dir"
    ZB_RESTORE_LEGACY_TMP=""
    (( metadata_failed == 0 ))
}

# Bind confirmation to the exact selected chain and account inventory.
zb_restore_fingerprint() (
    set -o pipefail
    local d
    {
        sha256sum "$1" || exit 1
        shift
        for d in "$@"; do
            printf '%s\n' "$d"
            sha256sum "$d/accounts/active_accounts.txt" || exit 1
            if [[ -f "$d/manifest" ]]; then sha256sum "$d/manifest" || exit 1; fi
        done
    } | sha256sum
)

# A delta after a failed export is usable only after an explicit full re-export.
zb_preflight_mailboxes() {
    local selected="$1" target="$2" d u i=0 f
    shift 2
    local -A bad=() full=() present=() groups=()
    if [[ -s "$target/dl/distribution_lists.txt" ]]; then
        while IFS= read -r u; do [[ -z "$u" ]] || groups["$u"]=1; done < "$target/dl/distribution_lists.txt"
    fi
    for d in "$@"; do
        i=$((i + 1))
        bad=(); full=(); present=()
        if [[ -s "$d/accounts/failed_accounts.txt" ]]; then
            while IFS= read -r u; do [[ -z "$u" ]] || bad["$u"]=1; done < "$d/accounts/failed_accounts.txt"
        fi
        if [[ -s "$d/accounts/full_accounts.txt" ]]; then
            while IFS= read -r u; do [[ -z "$u" ]] || full["$u"]=1; done < "$d/accounts/full_accounts.txt"
        fi
        while IFS= read -r u || [[ -n "$u" ]]; do
            u="${u%$'\r'}"
            [[ -z "$u" ]] || present["$u"]=1
        done < "$d/accounts/active_accounts.txt" || return 1
        while IFS= read -r u; do
            zb_valid_email "$u" || return 1
            [[ -z "${groups[$u]:-}" ]] || continue
            f="$d/mailboxes/$u"
            if [[ -n "${bad[$u]:-}" || -z "${present[$u]:-}" ]]; then
                first_full["$u"]=0
            elif [[ -f "$f.tgz" && ! -e "$f.empty" ]]; then
                tar -tzf "$f.tgz" >/dev/null 2>&1 || { zb_err "Unreadable archive: $f.tgz"; return 1; }
                if [[ "$i" == 1 || -n "${full[$u]:-}" ]]; then first_full["$u"]="$i"; fi
            elif [[ "$i" == 1 || ! -f "$f.empty" || -e "$f.tgz" || -n "${full[$u]:-}" ]]; then
                zb_err "Missing or conflicting mailbox data for $u at step $i"
                return 1
            fi
        done < "$selected"
    done
    while IFS= read -r u; do
        [[ -n "${groups[$u]:-}" || "${first_full[$u]:-0}" != 0 ]] || {
            zb_err "No complete mailbox recovery path for $u. Select a verified full export."
            return 1
        }
    done < "$selected"
}

# Fetch existing destination states in one read-only batch before any LDAP write.
zb_check_destination_states() {
    local selected="$1" snap="$2" redirect="$3" part="$4" allow="$5" create="$6"
    local u dest commands="$ZB_RUN_DIR/status.in" result="$ZB_RUN_DIR/status.out"
    : > "$ZB_RUN_DIR/status.inactive" || return 1
    : > "$commands" || return 1
    while IFS= read -r u; do
        if [[ -s "$snap/dl/distribution_lists.txt" ]] && grep -Fixq -- "$u" "$snap/dl/distribution_lists.txt"; then
            [[ "$part" != mailbox ]] || { zb_err "Distribution list has no mailbox: $u"; return 1; }
            continue
        fi
        dest="${redirect:-$u}"
        if zb_account_exists "$dest"; then
            printf 'ga %s zimbraAccountStatus\n' "$dest" >> "$commands" || return 1
        elif [[ "$part" == mailbox && "$create" != 1 ]]; then
            zb_err "Destination missing: $dest. Creation requires --create-missing."
            return 1
        fi
    done < "$selected"
    [[ -s "$commands" ]] || return 0
    zmprov -l -f "$commands" </dev/null > "$result" || return 1
    awk -v allow="$allow" '
        NR==FNR { need[tolower($2)]=1; next }
        { sub(/\r$/, ""); sub(/^(prov>[ \t]*)+/, "") }
        /^# name / { user=tolower($3) }
        /^zimbraAccountStatus:/ && (user in need) {
            if ($2 == "active") delete need[user]
            else if (allow && $2 != "") { print user; delete need[user] }
        }
        END { for (user in need) exit 1 }
    ' "$commands" "$result" > "$ZB_RUN_DIR/status.inactive" || {
        zb_err "Inactive or unknown destination status. Check LDAP before using --allow-activation."
        return 1
    }
}

zb_read_account_status() {
    local result
    result="$(zmprov -l ga "$1" zimbraAccountStatus </dev/null 2>/dev/null)" || return 1
    awk '/^zimbraAccountStatus:/ { sub(/\r$/, "", $2); print $2; ok=1; exit } END { if (!ok) exit 1 }' <<< "$result"
}

# Keep the journal outside the disposable run directory until read-back succeeds.
zb_finish_status_changes() {
    local journal="$1" user expected current failed=0
    [[ -f "$journal" ]] || return 1
    while IFS=$'\t' read -r user expected; do
        [[ -n "$user" && -n "$expected" ]] || continue
        current="$(zb_read_account_status "$user")" || { failed=1; continue; }
        [[ "$current" == "$expected" ]] && continue
        if [[ "$current" != active ]] || ! zb_zmprov_write ma "$user" zimbraAccountStatus "$expected"; then
            failed=1
            continue
        fi
        [[ "$(zb_read_account_status "$user")" == "$expected" ]] || failed=1
    done < "$journal"
    if (( failed )); then
        zb_err "Account status not confirmed. Review journal: $journal"
        return 1
    fi
    if [[ -s "$journal" && "$ZB_ZMPROV_USE_LDAP" == 1 ]]; then zb_flush_zimbra_cache_soap || return 1; fi
    rm -f -- "$journal"
}

zb_run_restore() (
    local from_selector=""
    local custom_dir=""
    local filter_job=""
    local scope_kind=""
    local scope_arg=""
    local target_user=""
    local only_part="all"       # all | mailbox | ldap
    local mode="skip"           # skip | modify | subfolder | reset
    local subfolder_name=""
    local dry_run=0
    local assume_yes=0 allow_activation=0 create_missing=0
    local -A first_full=()

    while (( $# > 0 )); do
        case "$1" in
            --from) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; from_selector="$(zb_normalize_dir_input "$2")"; shift 2 ;;
            --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
            --job) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; filter_job="$2"; shift 2 ;;
            --all) scope_kind="all"; scope_arg=""; shift ;;
            --domain|--domains) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; scope_kind="domain"; scope_arg="$2"; shift 2 ;;
            --users|--user) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; scope_kind="users"; scope_arg="$2"; shift 2 ;;
            --target-user) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; target_user="$2"; shift 2 ;;
            --only) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; only_part="$2"; shift 2 ;;
            --mode) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; mode="$2"; shift 2 ;;
            --subfolder-name) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; subfolder_name="$2"; shift 2 ;;
            --allow-activation) allow_activation=1; shift ;;
            --create-missing) create_missing=1; shift ;;
            --dry-run) dry_run=1; shift ;;
            --yes|-y) assume_yes=1; shift ;;
            *) zb_err "Unknown restore option: $1"; return 1 ;;
        esac
    done

    [[ -n "$from_selector" ]] || { zb_err "Missing --from <index|backup_id|path>."; return 1; }
    [[ -n "$scope_kind" ]] || { zb_err "Specify restore scope: --all, --domain <d1,d2>, or --users <u1,u2>."; return 1; }
    [[ "$only_part" == "all" || "$only_part" == "mailbox" || "$only_part" == "ldap" ]] || {
        zb_err "--only must be: all, mailbox, or ldap."
        return 1
    }
    [[ "$mode" == "skip" || "$mode" == "modify" || "$mode" == "subfolder" || "$mode" == "reset" ]] || {
        zb_err "--mode must be: skip, modify, subfolder, or reset."
        return 1
    }

    zb_load_settings || return 1
    zb_ensure_state_dirs || return 1
    zb_resolve_backup_selector "$from_selector" "$custom_dir" "$filter_job" || return 1
    local target_snap="$ZB_SELECTED_DIR"

    zb_resolve_restore_chain "$target_snap" || return 1
    local chain_len="${#ZB_RESTORE_CHAIN_DIRS[@]}"

    zb_begin_run_dir || return 1
    trap zb_cleanup_run_dir_temps EXIT
    local acc_list
    acc_list="$(mktemp "$ZB_RUN_DIR/.rest_accs.XXXXXX")" || return 1
    local failed_accs_file
    failed_accs_file="$(mktemp "$ZB_RUN_DIR/.rest_failed.XXXXXX")" || return 1
    cleanup_restore() {
        local rc=$?
        trap - EXIT INT TERM HUP
        zb_cleanup_restore_ldap_cache
        if [[ -n "${ZB_RESTORE_DEFERRED_STATUS_FILE:-}" ]]; then
            zb_finish_status_changes "$ZB_RESTORE_DEFERRED_STATUS_FILE" || zb_warn "Review pending account status changes"
        fi
        ZB_RESTORE_DEFERRED_STATUS_FILE=""
        zb_cleanup_auth_token
        [[ -n "${ZB_RESTORE_LEGACY_TMP:-}" && -d "$ZB_RESTORE_LEGACY_TMP" ]] && rm -rf -- "$ZB_RESTORE_LEGACY_TMP"
        rm -f -- "$acc_list" "${failed_accs_file:-}" "$ZB_RUN_DIR"/.cf_${BASHPID:-$$}_* 2>/dev/null || true
        zb_cleanup_run_dir_temps
        zb_close_run_log
        return "$rc"
    }
    trap cleanup_restore EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    zb_select_restore_accounts "$target_snap" "$scope_kind" "$scope_arg" "$acc_list" || return 1
    local acc_count
    acc_count="$(wc -l < "$acc_list" | awk '{print $1}')"

    if [[ -n "$target_user" ]]; then
        zb_valid_email "$target_user" || { zb_err "Invalid --target-user email address: $target_user"; return 1; }
        if (( acc_count != 1 )); then
            zb_err "--target-user is only allowed when restoring a single source account (selected: $acc_count)."
            return 1
        fi
        local sole_src_chk=""
        read -r sole_src_chk < "$acc_list" || true
        sole_src_chk="$(zb_trim "$sole_src_chk")"
        if [[ -s "$target_snap/dl/distribution_lists.txt" ]] && grep -Fxq -- "$sole_src_chk" "$target_snap/dl/distribution_lists.txt"; then
            zb_err "--target-user cannot redirect a Distribution List ('$sole_src_chk')."
            return 1
        fi
    fi

    if [[ -n "$subfolder_name" && "$mode" != "subfolder" ]]; then
        zb_err "--subfolder-name can only be used with '--mode subfolder'."
        return 1
    fi

    if [[ "$mode" == "subfolder" || -n "$subfolder_name" ]]; then
        subfolder_name="${subfolder_name#/}"
        if [[ "$mode" == "subfolder" && -z "$subfolder_name" ]]; then
            subfolder_name="Restore_$(date +%Y%m%d_%H%M%S)"
        fi
        if [[ -n "$subfolder_name" ]]; then
            zb_valid_subfolder_name "$subfolder_name" || {
                zb_err "Invalid --subfolder-name '$subfolder_name' (allowed: letters, digits, '.', '_', '-', '/'; no '..' or query characters)."
                return 1
            }
        fi
    fi

    zb_msg "============================================================"
    local confirmed
    confirmed="$(zb_restore_fingerprint "$acc_list" "${ZB_RESTORE_CHAIN_DIRS[@]}")" || return 1
    zb_msg "ZIMBRA RESTORE EXECUTION PLAN"
    zb_msg "============================================================"
    zb_msg "  Selected Snapshot  : $target_snap"
    zb_msg "  Restore Chain      : $chain_len step(s)"
    local s_idx=0
    while (( s_idx < chain_len )); do
        zb_msg "    Step $((s_idx + 1))/$chain_len        : ${ZB_RESTORE_CHAIN_DIRS[$s_idx]}"
        s_idx=$((s_idx + 1))
    done
    zb_msg "  Scope              : $scope_kind ${scope_arg:+($scope_arg)} -> $acc_count account(s)"
    [[ -n "$target_user" ]] && zb_msg "  Redirect To User   : $target_user"
    zb_msg "  Components         : $only_part"
    zb_msg "  Temporary activation allowed: $allow_activation | Mailbox-only creation allowed: $create_missing"
    zb_msg "  Conflict Mode      : $mode ${subfolder_name:+(folder: /$subfolder_name)}"
    zb_msg "  Dry-Run Mode       : $( (( dry_run == 1 )) && printf 'YES (preview only, no changes)' || printf 'NO (live restore)')"
    zb_msg "------------------------------------------------------------"
    zb_msg "  Accounts to restore:"
    head -n 30 -- "$acc_list" | sed 's/^/    - /'
    (( acc_count > 30 )) && zb_msg "    ... and $((acc_count - 30)) more account(s)."
    zb_msg "============================================================"

    if (( dry_run == 0 )); then
        zb_require_zimbra_cli || return 1

        if (( assume_yes == 0 )); then
            if [[ -t 0 ]]; then
                local confirm=""
                if [[ "$mode" == "reset" ]]; then
                    read -r -p "WARNING: Mode 'reset' WIPES current mailbox data before importing! Type 'RESET' to confirm: " confirm || confirm=""
                    [[ "$confirm" == "RESET" ]] || { zb_info "Restore canceled."; return 0; }
                else
                    read -r -p "Proceed with restore now? [y/N]: " confirm || confirm=""
                    [[ "$confirm" =~ ^[Yy]$ ]] || { zb_info "Restore canceled."; return 0; }
                fi
            else
                zb_err "Refusing to execute live restore in non-interactive shell without '--yes'."
                return 1
            fi
        fi

        zb_acquire_lock || return 1
        zb_start_run_log "restore"
        zb_lower_process_priority
        zb_resolve_restore_chain "$target_snap" || return 1
        local rechecked
        rechecked="$(zb_restore_fingerprint "$acc_list" "${ZB_RESTORE_CHAIN_DIRS[@]}")" || return 1
        [[ "$confirmed" == "$rechecked" ]] || { zb_err "Snapshot changed after confirmation. Review and retry."; return 1; }
    fi

    local start_ts step_dir
    start_ts="$(date +%s)"
    local -a verify_steps=("${ZB_RESTORE_CHAIN_DIRS[@]}")
    local skip_mb_verify=0
    if [[ "$only_part" == "ldap" ]]; then
        verify_steps=("$target_snap")
        skip_mb_verify=1
    fi
    zb_log "Verifying backup integrity before restore (${#verify_steps[@]} step(s), components=${only_part})..."
    for step_dir in "${verify_steps[@]}"; do
        if [[ -f "$step_dir/manifest" ]]; then
            if ! zb_verify_snapshot_dir "$step_dir" "0" "$acc_list" "$skip_mb_verify"; then
                local elapsed=$(( $(date +%s) - start_ts ))
                (( dry_run == 0 )) || return 1
                zb_notify "error" "Restore FAILED - Integrity verification error" "Type       : Restore Integrity Check
Status     : FAILED (Verification error on ${step_dir##*/})
Snapshot   : ${target_snap}
Accounts   : ${acc_count}
Duration   : ${elapsed}s
Log        : ${ZB_CURRENT_LOG}"
                return 1
            fi
        fi
    done

    if [[ "$only_part" != ldap ]]; then
        zb_preflight_mailboxes "$acc_list" "$target_snap" "${ZB_RESTORE_CHAIN_DIRS[@]}" || return 1
    fi
    if (( dry_run )); then
        zb_info "Dry-run completed: no changes were made to Zimbra. Local files checked, live accounts not queried."
        return 0
    fi

    zb_init_restore_ldap_cache || return 1
    (( ZB_EXIST_ACCS_READY && ZB_EXIST_DOMS_READY && ZB_EXIST_DLS_READY )) || {
        zb_err "Cannot confirm destination directory inventory. No changes made."
        return 1
    }
    if [[ "$only_part" != ldap ]]; then
        zb_check_destination_states "$acc_list" "$target_snap" "$target_user" "$only_part" \
            "$allow_activation" "$create_missing" || return 1
    fi
    export ZB_SERVER_HOST="$(zmhostname 2>/dev/null || hostname -f 2>/dev/null || printf 'localhost')"
    zb_resolve_rest_endpoint
    export ZB_ADMIN_PORT="$(zb_detect_admin_port)"

    local deferred_status_file
    deferred_status_file="$(mktemp "$ZB_STATE_DIR/status-recovery.XXXXXXXX")" || return 1
    ZB_RESTORE_DEFERRED_STATUS_FILE="$deferred_status_file"

    # Restore LDAP metadata from the target point-in-time snapshot (latest state in chain)
    if [[ "$only_part" == "all" || "$only_part" == "ldap" ]]; then
        if ! zb_restore_ldap_metadata "$target_snap" "$scope_kind" "$acc_list" "$target_user" "$deferred_status_file" "$only_part" "$mode"; then
            local elapsed=$(( $(date +%s) - start_ts ))
            zb_notify "error" "Restore FAILED - LDAP metadata restoration error" "Type       : Restore LDAP Metadata
Status     : FAILED (Failed restoring LDAP domain and account metadata)
Snapshot   : ${target_snap}
Accounts   : ${acc_count}
Duration   : ${elapsed}s
Log        : ${ZB_CURRENT_LOG}"
            return 1
        fi
    fi

    local fail_mbox=0
    local total_restored_bytes=0
    if [[ "$only_part" == "all" || "$only_part" == "mailbox" ]]; then
        if [[ "$only_part" == mailbox ]]; then
            # The batch already checked all existing accounts. Refresh only those
            # requiring a temporary write, avoiding a Java process per active user.
            local d_acc cur_st
            while IFS= read -r d_acc <&3; do
                cur_st="$(zb_read_account_status "$d_acc")" || return 1
                if [[ "$cur_st" != active ]]; then
                    (( allow_activation )) || { zb_err "Inactive account $d_acc. Temporary activation requires --allow-activation."; return 1; }
                    printf '%s\t%s\n' "$d_acc" "$cur_st" >> "$deferred_status_file" || return 1
                    zb_zmprov_write ma "$d_acc" zimbraAccountStatus active || return 1
                    (( ZB_ZMPROV_USE_LDAP == 0 )) || zb_flush_zimbra_cache_soap || return 1
                    [[ "$(zb_read_account_status "$d_acc")" == active ]] || return 1
                fi
            done 3< "$ZB_RUN_DIR/status.inactive"
        fi

        local step_num=0
        local -A acct_reset_done=() acct_step_failed=()
        for step_dir in "${ZB_RESTORE_CHAIN_DIRS[@]}"; do
            step_num=$((step_num + 1))

            zb_log "Importing mailboxes - Chain step ${step_num}/${chain_len}: ${step_dir##*/}"
            local u_idx=0 src_u dest_u step_mode
            while IFS= read -r src_u <&3 || [[ -n "$src_u" ]]; do
                [[ -n "$src_u" ]] || continue
                # Skip distribution lists / groups (they have no mailbox archive)
                if [[ -s "$target_snap/dl/distribution_lists.txt" ]]; then
                    if grep -Fxq -- "$src_u" "$target_snap/dl/distribution_lists.txt"; then
                        continue
                    fi
                fi
                u_idx=$((u_idx + 1))
                dest_u="${target_user:-$src_u}"
                if [[ -n "${acct_step_failed[$src_u]:-}" ]]; then
                    zb_log "  ($u_idx/$acc_count) $src_u -> skipping delta step ${step_num} due to earlier base step failure."
                    continue
                fi
                (( step_num >= ${first_full[$src_u]:-1} )) || continue
                local tgz="$step_dir/mailboxes/${src_u}.tgz"

                if [[ -f "$step_dir/mailboxes/${src_u}.empty" ]]; then
                    zb_log "  ($u_idx/$acc_count) $src_u -> unchanged in step ${step_num}, skipping."
                    continue
                fi
                if [[ ! -f "$tgz" ]]; then
                    zb_err "Mailbox archive disappeared: $tgz"
                    return 1
                fi

                step_mode="$mode"
                # Critical: reset wipes ONLY on the first imported archive per account across the chain;
                # subsequent steps for that account MUST use modify (also resets accounts born/promoted in step >= 2).
                if [[ "$mode" == "reset" && -n "${acct_reset_done[$dest_u]:-}" ]]; then
                    step_mode="modify"
                fi

                local tgz_bytes=0
                if [[ -f "$tgz" ]]; then
                    tgz_bytes="$(wc -c < "$tgz" 2>/dev/null || printf '0')"
                    tgz_bytes="${tgz_bytes//[[:space:]]/}"
                    [[ "$tgz_bytes" =~ ^[0-9]+$ ]] || tgz_bytes=0
                fi

                if ! zb_account_exists "$dest_u"; then
                    [[ "$only_part" != mailbox || "$create_missing" == 1 ]] || return 1
                    local dest_dom="${dest_u#*@}"
                    if [[ -n "$dest_dom" && "$dest_dom" != "$dest_u" ]] && ! zb_domain_exists "$dest_dom"; then
                        zb_log "  + Destination domain '$dest_dom' missing; creating automatically..."
                        if zb_zmprov_write cd "$dest_dom"; then
                            [[ -n "${ZB_EXIST_DOMS_FILE:-}" && -f "$ZB_EXIST_DOMS_FILE" ]] && printf '%s\n' "${dest_dom,,}" >> "$ZB_EXIST_DOMS_FILE"
                        fi
                    fi
                    zb_log "  + Destination account '$dest_u' missing; creating automatically before mailbox import..."
                    if zb_zmprov_write ca "$dest_u" "Tmp$(date +%s)$$Aa1!"; then
                        [[ -n "${ZB_EXIST_ACCS_FILE:-}" && -f "$ZB_EXIST_ACCS_FILE" ]] && printf '%s\n' "${dest_u,,}" >> "$ZB_EXIST_ACCS_FILE"
                        (( ZB_ZMPROV_USE_LDAP == 1 )) && zb_flush_zimbra_cache_soap || true
                    else
                        return 1
                    fi
                fi

                zb_log "  ($u_idx/$acc_count) Importing ${tgz##*/} -> $dest_u ($(zb_human_bytes "$tgz_bytes"), mode=$step_mode) ..."
                if ! zb_import_mailbox_archive "$dest_u" "$tgz" "$step_mode" "$subfolder_name" "$target_snap/accounts/${dest_u}.ldif"; then
                    zb_warn "Failed importing mailbox $src_u (step $step_num)."
                    fail_mbox=$((fail_mbox + 1))
                    acct_step_failed["$src_u"]=1
                    printf '%s\n' "$src_u" >> "$failed_accs_file"
                else
                    [[ "$mode" == "reset" ]] && acct_reset_done["$dest_u"]=1
                    total_restored_bytes=$((total_restored_bytes + tgz_bytes))
                fi
            done 3< "$acc_list"
        done
    fi

    ZB_RESTORE_DEFERRED_STATUS_FILE=""
    if ! zb_finish_status_changes "$deferred_status_file"; then
        zb_notify error "Restore incomplete: account status" "Review journal $deferred_status_file"
        return 1
    fi

    local elapsed=$(( $(date +%s) - start_ts ))
    local human_sz
    if [[ "$only_part" == "ldap" ]]; then
        human_sz="0 B (LDAP metadata only)"
    else
        human_sz="$(zb_human_bytes "$total_restored_bytes")"
    fi

    local failed_cnt=0 failed_list_str=""
    if [[ -s "$failed_accs_file" ]]; then
        local failed_unique
        failed_unique="$(sort -u "$failed_accs_file")"
        if [[ -n "$failed_unique" ]]; then
            failed_cnt="$(grep -c . <<< "$failed_unique" || true)"
            if (( failed_cnt > 10 )); then
                local first_ten
                first_ten="$(awk 'NR<=10' <<< "$failed_unique" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')"
                failed_list_str="${first_ten}, ... (and $((failed_cnt - 10)) more)"
            else
                failed_list_str="$(echo "$failed_unique" | tr '\n' ',' | sed 's/,$//' | sed 's/,/, /g')"
            fi
        fi
    fi
    local success_cnt=$((acc_count - failed_cnt))
    (( success_cnt < 0 )) && success_cnt=0

    local notify_tag="ok"
    local notify_title=""
    local notify_body=""

    if (( acc_count == 1 )); then
        local single_email=""
        if [[ -s "$acc_list" ]]; then
            read -r single_email < "$acc_list" || true
            single_email="$(zb_trim "$single_email")"
        fi
        if (( fail_mbox > 0 )); then
            notify_tag="warn"
            notify_title="Restore completed with warnings - ${single_email} (${fail_mbox} error(s))"
            notify_body="Type       : Single Account Restore
Account    : ${single_email}"
            if [[ -n "$target_user" && "$target_user" != "$single_email" ]]; then
                notify_body="${notify_body}
Destination: ${target_user}"
            fi
            if [[ "$mode" == "subfolder" || -n "$subfolder_name" ]]; then
                notify_body="${notify_body}
Subfolder  : /${subfolder_name}"
            fi
            notify_body="${notify_body}
Restored   : ${human_sz}
Status     : FAILED (${fail_mbox} mailbox error(s))
Mode       : ${mode} (${only_part})
Duration   : ${elapsed}s
Snapshot   : ${target_snap}
Log        : ${ZB_CURRENT_LOG}"

            zb_log "FINISHED RESTORE FOR ${single_email} WITH $fail_mbox MAILBOX ERROR(S) (${elapsed}s). Log: $ZB_CURRENT_LOG"
        else
            notify_tag="ok"
            notify_title="Restore completed - ${single_email} (${human_sz})"
            notify_body="Type       : Single Account Restore
Account    : ${single_email}"
            if [[ -n "$target_user" && "$target_user" != "$single_email" ]]; then
                notify_body="${notify_body}
Destination: ${target_user}"
            fi
            if [[ "$mode" == "subfolder" || -n "$subfolder_name" ]]; then
                notify_body="${notify_body}
Subfolder  : /${subfolder_name}"
            fi
            notify_body="${notify_body}
Restored   : ${human_sz}
Status     : SUCCESS
Mode       : ${mode} (${only_part})
Duration   : ${elapsed}s
Snapshot   : ${target_snap}
Log        : ${ZB_CURRENT_LOG}"

            zb_log "============================================================"
            zb_log "RESTORE COMPLETED SUCCESSFULLY: ${single_email} (${human_sz}, ${elapsed}s)"
            zb_log "Log: $ZB_CURRENT_LOG"
            zb_log "============================================================"
        fi
    else
        # Full / Batch restore
        if (( fail_mbox > 0 )); then
            notify_tag="warn"
            notify_title="Restore completed with warnings - ${success_cnt}/${acc_count} succeeded, ${failed_cnt} failed (${human_sz})"
            notify_body="Type       : Full / Batch Restore
Accounts   : ${acc_count} total (${success_cnt} succeeded, ${failed_cnt} failed)
Failed Accs: ${failed_list_str}
Restored   : ${human_sz}
Status     : COMPLETED WITH WARNINGS (${fail_mbox} error(s))
Mode       : ${mode} (${only_part})
Duration   : ${elapsed}s
Snapshot   : ${target_snap}
Log        : ${ZB_CURRENT_LOG}"

            zb_log "FINISHED RESTORE WITH $fail_mbox ERROR(S) (${success_cnt}/${acc_count} succeeded, ${failed_cnt} failed, ${elapsed}s). Log: $ZB_CURRENT_LOG"
        else
            notify_tag="ok"
            notify_title="Restore completed successfully - ${acc_count} accounts (${human_sz})"
            notify_body="Type       : Full / Batch Restore
Accounts   : ${acc_count} total (${acc_count} succeeded, 0 failed)
Restored   : ${human_sz}
Status     : SUCCESS
Mode       : ${mode} (${only_part})
Duration   : ${elapsed}s
Snapshot   : ${target_snap}
Log        : ${ZB_CURRENT_LOG}"

            zb_log "============================================================"
            zb_log "RESTORE COMPLETED SUCCESSFULLY: ${acc_count} account(s) (${human_sz}, ${elapsed}s)"
            zb_log "Log: $ZB_CURRENT_LOG"
            zb_log "============================================================"
        fi
    fi

    zb_notify "$notify_tag" "$notify_title" "$notify_body"
    if (( fail_mbox > 0 )); then
        return 1
    fi
    return 0
)

# CLI handler: `zimbra-backup backup ...`
zb_cli_backup() {
    local sub="${1:-list}"
    shift || true
    local custom_dir=""
    local filter_job=""

    case "$sub" in
        list|ls)
            while (( $# > 0 )); do
                case "$1" in
                    --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
                    --job) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; filter_job="$2"; shift 2 ;;
                    *) zb_err "Unknown option: $1"; return 1 ;;
                esac
            done
            zb_print_backup_catalog "$custom_dir" "$filter_job"
            ;;
        inspect|show)
            [[ $# -ge 1 ]] || { zb_err "Usage: zimbra-backup backup inspect <index|backup_id|path> [--job <id>|--dir <path>] [--search <kw>]"; return 1; }
            local sel="$1" search_kw=""
            [[ "$sel" == /* ]] && sel="$(zb_normalize_dir_input "$sel")"
            shift
            while (( $# > 0 )); do
                case "$1" in
                    --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
                    --job) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; filter_job="$2"; shift 2 ;;
                    --search) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; search_kw="$2"; shift 2 ;;
                    *) zb_err "Unknown option: $1"; return 1 ;;
                esac
            done
            zb_inspect_snapshot "$sel" "$custom_dir" "$search_kw" "$filter_job"
            ;;
        verify)
            [[ $# -ge 1 ]] || { zb_err "Usage: zimbra-backup backup verify <index|backup_id|path> [--job <id>|--dir <path>]"; return 1; }
            local vsel="$1"
            [[ "$vsel" == /* ]] && vsel="$(zb_normalize_dir_input "$vsel")"
            shift
            while (( $# > 0 )); do
                case "$1" in
                    --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
                    --job) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; filter_job="$2"; shift 2 ;;
                    *) zb_err "Unknown option: $1"; return 1 ;;
                esac
            done
            zb_ensure_state_dirs || return 1
            zb_resolve_backup_selector "$vsel" "$custom_dir" "$filter_job" || return 1
            zb_resolve_restore_chain "$ZB_SELECTED_DIR" || return 1
            local s
            for s in "${ZB_RESTORE_CHAIN_DIRS[@]}"; do
                zb_info "Verifying SHA-256 checksums: $s ..."
                zb_verify_snapshot_dir "$s" "0" || return 1
            done
            local -A first_full=()
            zb_preflight_mailboxes "$ZB_SELECTED_DIR/accounts/active_accounts.txt" "$ZB_SELECTED_DIR" "${ZB_RESTORE_CHAIN_DIRS[@]}" || return 1
            zb_info "Verification PASSED (${#ZB_RESTORE_CHAIN_DIRS[@]} step(s) verified)."
            ;;
        user|users)
            [[ $# -ge 1 ]] || { zb_err "Usage: zimbra-backup backup user <email1,email2> [--dir <path>] [--require-mount yes|no]"; return 1; }
            local emails="$1" req_mount=""
            shift
            while (( $# > 0 )); do
                case "$1" in
                    --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
                    --require-mount) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; req_mount="$2"; shift 2 ;;
                    *) zb_err "Unknown option: $1"; return 1 ;;
                esac
            done
            if [[ -n "$req_mount" && "$req_mount" != "yes" && "$req_mount" != "no" ]]; then
                zb_err "--require-mount must be yes or no."
                return 1
            fi
            zb_run_adhoc_users "$emails" "$custom_dir" "$req_mount"
            ;;
        clean-pending)
            local preview=0
            while (( $# > 0 )); do
                case "$1" in
                    --dir) [[ $# -ge 2 ]] || { zb_err "Option '$1' requires an argument."; return 1; }; custom_dir="$(zb_normalize_dir_input "$2")"; shift 2 ;;
                    --dry-run) preview=1; shift ;;
                    *) zb_err "Unknown option: $1"; return 1 ;;
                esac
            done
            zb_clean_pending_dirs "$custom_dir" "$preview"
            ;;
        *)
            zb_err "Unknown backup subcommand: $sub"
            return 1
            ;;
    esac
}

# ==============================================================================
# Remote FTP / SFTP Discovery, Chain Resolution & Verified Staging Engine
# ==============================================================================

ZB_FTP_URLS=()
ZB_FTP_DIRS=()
ZB_FTP_NAMES=()
ZB_FTP_MF_URLS=()
ZB_FTP_KINDS=()
ZB_FTP_JOBS=()
ZB_FTP_TYPES=()
ZB_FTP_RAW_TYPES=()
ZB_FTP_DATES=()
ZB_FTP_ACCOUNTS=()
ZB_FTP_BYTES=()
ZB_FTP_CHAINS=()
ZB_FTP_SEQS=()

ZB_FTP_RESOLVED_URLS=()
ZB_FTP_RESOLVED_MF_URLS=()
ZB_FTP_RESOLVED_NAMES=()
ZB_FTP_RESOLVED_KINDS=()
ZB_FTP_RESOLVED_BYTES=0
ZB_FTP_RESOLVED_CHAIN_ID=""
ZB_FTP_PROBED_DIRS=()
ZB_FTP_SUBDIRS=()
ZB_FTP_BROWSE_DIRS=()
ZB_FTP_BROWSE_FILES=()
ZB_FTP_LAST_ERR=""

ZB_FTP_STAGE_RUN_DIR=""
ZB_FTP_STAGE_TARGET_SNAP=""

ZB_FTP_EFF_PROTO="ftp"
ZB_FTP_EFF_PORT="21"
ZB_FTP_BASE_URL=""
ZB_FTP_REMOTE_BASE="/"
ZB_FTP_CURL_CFG=""
ZB_FTP_CURL_ARGS=()
ZB_FTP_CURL_BIN="curl"

_zb_ftp_cleanup_ctx() {
    if [[ -n "${ZB_FTP_CURL_CFG:-}" && -f "$ZB_FTP_CURL_CFG" ]]; then
        rm -f -- "$ZB_FTP_CURL_CFG" 2>/dev/null || true
    fi
    ZB_FTP_CURL_CFG=""
    ZB_FTP_CURL_ARGS=()
    ZB_FTP_CURL_BIN="curl"
}

_zb_ftp_prepare_ctx() {
    local proto="${1:-ftp}"
    local host="${2:-}"
    local port="${3:-21}"
    local user="${4:-}"
    local pass="${5:-}"
    local remote_dir="${6:-/}"
    local ssl="${7:-no}"

    _zb_ftp_cleanup_ctx
    host="$(zb_trim "$host")"
    user="$(zb_trim "$user")"
    remote_dir="$(zb_trim "$remote_dir")"
    proto="${proto,,}"

    [[ -n "$host" && -n "$user" ]] || { zb_err "FTP/SFTP host and username are required."; return 1; }
    [[ "$host" =~ ^[A-Za-z0-9.-]+$ ]] || { zb_err "Invalid FTP/SFTP host '$host'."; return 1; }
    [[ "$proto" == "ftp" || "$proto" == "sftp" ]] || { zb_err "Invalid FTP protocol '$proto' (use ftp or sftp)."; return 1; }

    port="$(zb_trim "$port")"
    [[ -n "$port" ]] || port="21"
    if [[ "$proto" == "sftp" && "$port" == "21" ]]; then
        port="22"
    fi
    [[ "$port" =~ ^[0-9]+$ ]] && (( 10#$port >= 1 && 10#$port <= 65535 )) || {
        zb_err "Invalid FTP/SFTP port '$port'."
        return 1
    }
    port="$((10#$port))"

    [[ -n "$remote_dir" ]] || remote_dir="/"
    [[ "$remote_dir" == /* ]] || remote_dir="/$remote_dir"
    while [[ "$remote_dir" == *"//"* ]]; do
        remote_dir="${remote_dir//\/\//\/}"
    done
    if [[ "$remote_dir" != "/" ]]; then
        remote_dir="${remote_dir%/}"
    fi

    zb_ensure_state_dirs || return 1
    ZB_FTP_CURL_CFG="$(mktemp "$ZB_RUN_DIR/.ftp_rest.XXXXXX")" || return 1
    chmod 600 "$ZB_FTP_CURL_CFG"
    printf 'user = "%s:%s"\n' "$(zb_curl_escape "$user")" "$(zb_curl_escape "$pass")" > "$ZB_FTP_CURL_CFG"

    ZB_FTP_EFF_PROTO="$proto"
    ZB_FTP_EFF_PORT="$port"
    ZB_FTP_REMOTE_BASE="$remote_dir"
    local _ftp_curl_proto="$proto"
    [[ "$proto" == "ftp" && "$ssl" == "yes" ]] && _ftp_curl_proto="ftps"
    ZB_FTP_CURL_BIN="$(zb_resolve_curl_bin "$_ftp_curl_proto")"
    ZB_FTP_CURL_ARGS=(--fail --silent --show-error --globoff --connect-timeout 15 -K "$ZB_FTP_CURL_CFG")
    if [[ "$proto" == "sftp" ]]; then
        ZB_FTP_BASE_URL="sftp://${host}:${port}"
        if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
            ZB_FTP_CURL_ARGS+=(--insecure)
        fi
    else
        ZB_FTP_BASE_URL="ftp://${host}:${port}"
        if [[ "$ssl" == "yes" ]]; then
            ZB_FTP_CURL_ARGS+=(--ssl-reqd)
            if [[ "${FTP_VERIFY_SSL:-no}" != "yes" ]]; then
                ZB_FTP_CURL_ARGS+=(--insecure)
            fi
        fi
    fi
    return 0
}

_zb_ftp_safe_entry() {
    local e="$1"
    [[ -n "$e" && "$e" != "." && "$e" != ".." && "$e" != .* ]] || return 1
    [[ "$e" != *"/"* && "$e" != *"\\"* && "$e" != *".."* ]] || return 1
    [[ "$e" != *[[:space:]]* && ! "$e" =~ [[:cntrl:]] ]] || return 1
    return 0
}

_zb_ftp_is_known_file_name() {
    local e="$1"
    case "$e" in
        manifest|README|README.*|LICENSE|LICENSE.*|VERSION|SHA256SUMS|SHA256SUMS.*) return 0 ;;
        *.tar|*.tar.gz|*.tgz|*.zip|*.gz|*.bz2|*.xz|*.manifest|*.txt|*.ldif|*.attrs|*.shadow|*.passwd|*.password|*.sig|*.sigs|*.sha256|*.log|*.conf|*.json|*.sieve|*.aliases|*.members|*.empty|*.md) return 0 ;;
    esac
    return 1
}

_zb_ftp_list_dir_entries() {
    local dir_url="$1"
    local raw="" line="" rc=0
    raw="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 25 --list-only "$dir_url" 2>/dev/null)" || rc=$?
    (( rc == 0 )) || return "$rc"
    [[ -n "$raw" ]] || return 0
    while IFS= read -r line; do
        line="$(zb_trim "$line")"
        line="${line##* }"
        line="${line%/}"
        line="${line##*/}"
        _zb_ftp_safe_entry "$line" || continue
        printf '%s\n' "$line"
    done <<< "$raw"
    return 0
}

_zb_ftp_browse_dir_impl() {
    local proto="${1:-ftp}"
    local host="${2:-}"
    local port="${3:-21}"
    local user="${4:-}"
    local pass="${5:-}"
    local remote_dir="${6:-/}"
    local ssl="${7:-no}"

    _zb_ftp_prepare_ctx "$proto" "$host" "$port" "$user" "$pass" "$remote_dir" "$ssl" || return 1

    local rbase_slash="${ZB_FTP_REMOTE_BASE%/}/"
    [[ "$ZB_FTP_REMOTE_BASE" == "/" ]] && rbase_slash="/"
    local target_url="${ZB_FTP_BASE_URL}${rbase_slash}"

    _zb_browse_err="$(mktemp "$ZB_RUN_DIR/.ftp_br_err.XXXXXX")" || return 1
    local raw="" rc=0
    raw="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 20 --list-only "$target_url" 2>"$_zb_browse_err")" || rc=$?
    local err_txt=""
    [[ -f "$_zb_browse_err" ]] && err_txt="$(head -n 3 "$_zb_browse_err" | tr '\r\n' ' ')"
    rm -f -- "$_zb_browse_err"
    _zb_browse_err=""

    if (( rc != 0 )); then
        if (( rc == 9 )) || [[ "${err_txt,,}" == *"denied"* || "${err_txt,,}" == *"550"* || "${err_txt,,}" == *"no such file"* ]]; then
            ZB_FTP_LAST_ERR="cwd_denied"
        fi
        zb_err "Failed connecting to ${ZB_FTP_EFF_PROTO}://${host}:${ZB_FTP_EFF_PORT}${ZB_FTP_REMOTE_BASE}: ${err_txt:-connection/auth error}"
        return 1
    fi

    [[ -n "$raw" ]] || return 0

    local -a parsed_entries=()
    local line="" entry=""
    while IFS= read -r line; do
        line="$(zb_trim "$line")"
        line="${line##* }"
        line="${line%/}"
        line="${line##*/}"
        _zb_ftp_safe_entry "$line" || continue
        parsed_entries+=("$line")
    done <<< "$raw"

    local probe_cnt=0
    for entry in "${parsed_entries[@]+"${parsed_entries[@]}"}"; do
        if _zb_ftp_is_known_file_name "$entry"; then
            ZB_FTP_BROWSE_FILES+=("$entry")
        elif (( probe_cnt < 40 )); then
            probe_cnt=$((probe_cnt + 1))
            local sub_rc=0
            zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 15 --list-only "${target_url}${entry}/" >/dev/null 2>&1 || sub_rc=$?
            if (( sub_rc == 0 )); then
                ZB_FTP_BROWSE_DIRS+=("${rbase_slash}${entry}/")
            else
                ZB_FTP_BROWSE_FILES+=("$entry")
            fi
        else
            ZB_FTP_BROWSE_DIRS+=("${rbase_slash}${entry}/")
        fi
    done
    return 0
}

zb_ftp_browse_dir() {
    ZB_FTP_BROWSE_DIRS=()
    ZB_FTP_BROWSE_FILES=()
    ZB_FTP_LAST_ERR=""

    local _zb_browse_err="" rc=0
    _zb_ftp_browse_dir_impl "$@" || rc=$?
    [[ -n "${_zb_browse_err:-}" && -f "$_zb_browse_err" ]] && rm -f -- "$_zb_browse_err" 2>/dev/null || true
    _zb_ftp_cleanup_ctx
    return "$rc"
}

_zb_ftp_infer_date_from_name() {
    local fname="$1"
    awk -v s="$fname" 'BEGIN {
        sub(/\.(tar\.gz|tgz|tar|manifest)$/, "", s)
        sub(/_[0-9]+$/, "", s)
        hms = "00:00:00"
        if (match(s, /[_-][0-9][0-9][0-9][0-9][0-9][0-9]$/)) {
            raw_h = substr(s, RSTART + 1, 6)
            hms = substr(raw_h, 1, 2) ":" substr(raw_h, 3, 2) ":" substr(raw_h, 5, 2)
            s = substr(s, 1, RSTART - 1)
        }
        if (match(s, /[0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9]$/)) {
            dd = substr(s, RSTART, 2)
            mm = substr(s, RSTART + 3, 2)
            yy = substr(s, RSTART + 6, 4)
            printf "%s-%s-%s %s", yy, mm, dd, hms
        } else if (match(s, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/)) {
            printf "%s %s", substr(s, RSTART, 10), hms
        } else if (match(s, /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]$/)) {
            ymd = substr(s, RSTART, 8)
            printf "%s-%s-%s %s", substr(ymd,1,4), substr(ymd,5,2), substr(ymd,7,2), hms
        } else {
            printf "unknown"
        }
    }'
}

_zb_ftp_format_display_type() {
    local rtype="$1"
    local rseq="$2"
    local rdir="$3"
    local rchain="$4"
    if [[ "$rdir" == *"/account/"* ]]; then
        printf 'account'
    elif [[ "$rchain" == ffi-* || "$rdir" == *"Forever-Forward-Incremental"* ]]; then
        [[ "$rtype" == "incr" ]] && printf 'ffi-incr(#%s)' "$rseq" || printf 'ffi-full'
    elif [[ "$rdir" == *"Synthetic-Full-Backup"* ]]; then
        [[ "$rtype" == "incr" ]] && printf 'sfb-incr(#%s)' "$rseq" || printf 'synth-full'
    elif [[ "$rtype" == "incr" ]]; then
        printf 'incr(#%s)' "$rseq"
    else
        printf '%s' "$rtype"
    fi
}

_zb_ftp_archive_stem() {
    local fname="$1"
    case "$fname" in
        *.tar.gz) printf '%s' "${fname%.tar.gz}" ;;
        *.tgz)    printf '%s' "${fname%.tgz}" ;;
        *.tar)    printf '%s' "${fname%.tar}" ;;
        *)        printf '%s' "$fname" ;;
    esac
}

_zb_ftp_fetch_manifest_at() {
    local idx="$1"
    local tmp_mf="$2"
    local mf_url="${ZB_FTP_MF_URLS[$idx]:-}"
    [[ -n "$mf_url" ]] || return 1
    zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 15 -o "$tmp_mf" "$mf_url" >/dev/null 2>&1 || return 1
    if [[ "${ZB_FTP_NAMES[$idx]}" =~ -zb-([a-f0-9]{64})\.tar$ ]]; then
        local expected="${BASH_REMATCH[1]}" actual
        actual="$(sha256sum "$tmp_mf")" || return 1
        [[ "${actual:0:64}" == "$expected" ]] || return 1
    fi
    [[ -s "$tmp_mf" ]] && zb_read_manifest_meta "$tmp_mf" || return 1

    ZB_FTP_JOBS[$idx]="${MF_JOB_ID:-${ZB_FTP_JOBS[$idx]}}"
    ZB_FTP_RAW_TYPES[$idx]="${MF_BACKUP_TYPE:-${ZB_FTP_RAW_TYPES[$idx]}}"
    ZB_FTP_DATES[$idx]="${MF_CREATED_AT:-${ZB_FTP_DATES[$idx]}}"
    ZB_FTP_ACCOUNTS[$idx]="${MF_ACCOUNTS_COUNT:-?}"
    ZB_FTP_BYTES[$idx]="${MF_TOTAL_BYTES:-0}"
    ZB_FTP_CHAINS[$idx]="${MF_CHAIN_ID:-standalone}"
    ZB_FTP_SEQS[$idx]="${MF_CHAIN_SEQ:-0}"
    ZB_FTP_TYPES[$idx]="$(_zb_ftp_format_display_type "${ZB_FTP_RAW_TYPES[$idx]}" "${ZB_FTP_SEQS[$idx]}" "${ZB_FTP_DIRS[$idx]}" "${ZB_FTP_CHAINS[$idx]}")"
    return 0
}

_zb_ftp_discover_backups_impl() {
    local proto="${1:-ftp}"
    local host="${2:-}"
    local port="${3:-21}"
    local user="${4:-}"
    local pass="${5:-}"
    local remote_dir="${6:-/}"
    local ssl="${7:-no}"

    _zb_ftp_prepare_ctx "$proto" "$host" "$port" "$user" "$pass" "$remote_dir" "$ssl" || return 1

    # Verify remote base connectivity first so auth/network errors surface clearly
    local probe_out="" probe_rc=0
    probe_out="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 20 --list-only "${ZB_FTP_BASE_URL}${ZB_FTP_REMOTE_BASE%/}/" 2>&1 >/dev/null)" || probe_rc=$?
    if (( probe_rc != 0 )); then
        if (( probe_rc == 9 )) || [[ "${probe_out,,}" == *"denied"* || "${probe_out,,}" == *"550"* || "${probe_out,,}" == *"no such file"* ]]; then
            ZB_FTP_LAST_ERR="cwd_denied"
        fi
        zb_err "Failed connecting to remote directory ${ZB_FTP_EFF_PROTO}://${host}:${ZB_FTP_EFF_PORT}${ZB_FTP_REMOTE_BASE}: ${probe_out:-connection/auth error}"
        return 1
    fi

    local rbase_slash="${ZB_FTP_REMOTE_BASE%/}/"
    [[ "$ZB_FTP_REMOTE_BASE" == "/" ]] && rbase_slash="/"

    local -a queue_paths=("$rbase_slash") queue_depths=(0)
    local rleaf="${ZB_FTP_REMOTE_BASE##*/}"
    if [[ "$rleaf" != "full" && "$rleaf" != "incremental" && "$rleaf" != "account" ]]; then
        queue_paths+=("${rbase_slash}full/" "${rbase_slash}incremental/" "${rbase_slash}account/")
        queue_depths+=(1 1 1)
    fi

    local -A seen_probe=() seen_urls=() seen_subdirs=() dir_mf_set=()
    local -a raw_urls=() raw_dirs=() raw_names=() raw_mfs=() raw_kinds=() raw_jobs_hint=() raw_types_hint=() raw_accs_hint=()
    local q_idx=0 p_path p_depth d_url entry probe_budget=40

    while (( q_idx < ${#queue_paths[@]} )); do
        local dir_tag="$q_idx"
        p_path="${queue_paths[$q_idx]}"
        p_depth="${queue_depths[$q_idx]}"
        q_idx=$((q_idx + 1))
        [[ "$p_path" == */ ]] || p_path="${p_path}/"
        while [[ "$p_path" == *"//"* ]]; do
            p_path="${p_path//\/\//\/}"
        done
        [[ -z "${seen_probe[$p_path]:-}" ]] || continue
        seen_probe["$p_path"]=1
        (( ${#ZB_FTP_PROBED_DIRS[@]} < probe_budget )) || continue
        d_url="${ZB_FTP_BASE_URL}${p_path}"

        local -a dir_entries=() candidate_subdirs=()
        local has_manifest=0 has_accounts=0 has_mailboxes=0 email_tgz_cnt=0 list_rc=0 list_raw=""
        list_raw="$(_zb_ftp_list_dir_entries "$d_url")" || list_rc=$?
        (( list_rc == 0 )) || continue

        ZB_FTP_PROBED_DIRS+=("$p_path")
        if (( p_depth == 1 )) && [[ -z "${seen_subdirs[$p_path]:-}" ]]; then
            seen_subdirs["$p_path"]=1
            ZB_FTP_SUBDIRS+=("$p_path")
        fi

        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            dir_entries+=("$entry")
            case "$entry" in
                manifest)
                    has_manifest=1
                    ;;
                accounts)
                    has_accounts=1
                    ;;
                mailboxes)
                    has_mailboxes=1
                    ;;
                *.manifest)
                    dir_mf_set["${dir_tag}|${entry}"]=1
                    ;;
                *@*.tgz)
                    email_tgz_cnt=$((email_tgz_cnt + 1))
                    ;;
                *)
                    if ! _zb_ftp_is_known_file_name "$entry"; then
                        case "$entry" in
                            domains|admins|passwords|attributes|aliases|dl|signature|signatures|filters) ;;
                            *) candidate_subdirs+=("$entry") ;;
                        esac
                    fi
                    ;;
            esac
        done <<< "$list_raw"

        # 1) Unpacked v2/v1 snapshot folder on FTP (manifest + accounts/mailboxes, or valid manifest)
        if (( has_manifest == 1 )); then
            local valid_unpacked=0
            if (( has_accounts == 1 || has_mailboxes == 1 )); then
                valid_unpacked=1
            else
                [[ -n "$_zb_mf_tmp" ]] || _zb_mf_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_mf.XXXXXX")" || _zb_mf_tmp=""
                if [[ -n "$_zb_mf_tmp" ]] && zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 15 -o "$_zb_mf_tmp" "${d_url}manifest" >/dev/null 2>&1 && zb_read_manifest_meta "$_zb_mf_tmp" >/dev/null 2>&1; then
                    valid_unpacked=1
                fi
            fi
            if (( valid_unpacked == 1 )); then
                local parent_url="$d_url" snap_lbl="${p_path%/}"
                local disp_name=""
                if [[ "$p_path" != "/" ]]; then
                    parent_url="${d_url%/*/}/"
                    disp_name="${snap_lbl}/ [unpacked]"
                else
                    disp_name="/ [unpacked]"
                fi
                if [[ -z "${seen_urls[$d_url]:-}" ]]; then
                    seen_urls["$d_url"]=1
                    raw_urls+=("$d_url")
                    raw_dirs+=("$parent_url")
                    raw_names+=("$disp_name")
                    raw_mfs+=("${d_url}manifest")
                    raw_kinds+=("unpacked_snap")
                    raw_jobs_hint+=("")
                    raw_types_hint+=("")
                    raw_accs_hint+=("?")
                fi
                continue
            fi
        fi

        # 2) Legacy auto_full_backup.sh unpacked folder on FTP (accounts/active_accounts.txt + mailboxes/)
        if (( has_manifest == 0 && has_accounts == 1 && has_mailboxes == 1 )); then
            local acct_raw="" acct_rc=0
            acct_raw="$(_zb_ftp_list_dir_entries "${d_url}accounts/")" || acct_rc=$?
            if (( acct_rc == 0 )) && grep -Fxq "active_accounts.txt" <<< "$acct_raw"; then
                local parent_url="$d_url" snap_lbl="${p_path%/}" leg_cnt="?" disp_name=""
                if [[ "$p_path" != "/" ]]; then
                    parent_url="${d_url%/*/}/"
                    disp_name="${snap_lbl}/ [unpacked]"
                else
                    disp_name="/ [unpacked]"
                fi
                leg_cnt="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 15 "${d_url}accounts/active_accounts.txt" 2>/dev/null | awk 'NF{c++} END{print c+0}' || printf '?')"
                [[ "$leg_cnt" =~ ^[0-9]+$ ]] || leg_cnt="?"
                if [[ -z "${seen_urls[$d_url]:-}" ]]; then
                    seen_urls["$d_url"]=1
                    raw_urls+=("$d_url")
                    raw_dirs+=("$parent_url")
                    raw_names+=("$disp_name")
                    raw_mfs+=("")
                    raw_kinds+=("unpacked_snap")
                    raw_jobs_hint+=("legacy")
                    raw_types_hint+=("legacy-full")
                    raw_accs_hint+=("$leg_cnt")
                fi
                continue
            fi
        fi

        # 3) Packed backup archives (.tar, .tar.gz, non-@ .tgz) directly inside this directory
        for entry in "${dir_entries[@]+"${dir_entries[@]}"}"; do
            case "$entry" in
                *@*.tgz)
                    ;;
                *.tar|*.tar.gz|*.tgz)
                    local full_u="${d_url}${entry}"
                    [[ -z "${seen_urls[$full_u]:-}" ]] || continue
                    seen_urls["$full_u"]=1
                    local stem mf_u=""
                    stem="$(_zb_ftp_archive_stem "$entry")"
                    if [[ -n "${dir_mf_set["${dir_tag}|${stem}.manifest"]:-}" ]]; then
                        mf_u="${d_url}${stem}.manifest"
                    fi
                    if [[ "$stem" =~ -zb-[a-f0-9]{64}$ && -z "$mf_u" ]]; then continue; fi
                    raw_urls+=("$full_u")
                    raw_dirs+=("$d_url")
                    raw_names+=("$entry")
                    raw_mfs+=("$mf_u")
                    raw_kinds+=("archive")
                    raw_jobs_hint+=("")
                    raw_types_hint+=("")
                    raw_accs_hint+=("?")
                    ;;
            esac
        done

        # 4) Plain folder containing direct mailbox .tgz files (e.g. user@domain.com.tgz) without manifest/accounts
        if (( email_tgz_cnt > 0 )) && [[ -z "${seen_urls[$d_url]:-}" ]]; then
            seen_urls["$d_url"]=1
            local raw_lbl="${p_path%/}/"
            [[ "$p_path" == "/" ]] && raw_lbl="/"
            raw_urls+=("$d_url")
            raw_dirs+=("$d_url")
            raw_names+=("${raw_lbl} (${email_tgz_cnt} .tgz file(s))")
            raw_mfs+=("")
            raw_kinds+=("raw_tgz_dir")
            raw_jobs_hint+=("files")
            raw_types_hint+=("files(.tgz)")
            raw_accs_hint+=("$email_tgz_cnt")
        fi

        # 5) Descend into subdirectories (up to depth 3, bounded by probe_budget)
        if (( p_depth < 3 && ${#queue_paths[@]} < probe_budget )); then
            for entry in "${candidate_subdirs[@]+"${candidate_subdirs[@]}"}"; do
                if (( ${#queue_paths[@]} >= probe_budget )); then
                    break
                fi
                local child_p="${p_path}${entry}/"
                [[ -z "${seen_probe[$child_p]:-}" ]] || continue
                queue_paths+=("$child_p")
                queue_depths+=("$((p_depth + 1))")
            done
        fi
    done

    local total="${#raw_names[@]}"
    (( total > 0 )) || return 0

    # Sort names chronologically first so newest entries sit at top when prefetching manifests
    local -a ordered_indices=() chrono_indices=()
    local i=0 _n
    while IFS= read -r _n; do
        [[ -n "$_n" ]] || continue
        i=0
        while (( i < total )); do
            if [[ "${raw_names[$i]}" == "$_n" ]]; then
                local dup=0 _e
                for _e in "${chrono_indices[@]+"${chrono_indices[@]}"}"; do
                    [[ "$_e" == "$i" ]] && { dup=1; break; }
                done
                if (( dup == 0 )); then
                    chrono_indices+=("$i")
                    break
                fi
            fi
            i=$((i + 1))
        done
    done < <(printf '%s\n' "${raw_names[@]}" | zb_sort_backup_names_chronologically || true)

    i=$(( ${#chrono_indices[@]} - 1 ))
    while (( i >= 0 )); do
        ordered_indices+=("${chrono_indices[$i]}")
        i=$((i - 1))
    done
    if (( ${#ordered_indices[@]} != total )); then
        ordered_indices=()
        i=$((total - 1))
        while (( i >= 0 )); do
            ordered_indices+=("$i")
            i=$((i - 1))
        done
    fi

    [[ -n "$_zb_mf_tmp" ]] || _zb_mf_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_mf.XXXXXX")" || return 1
    local mf_budget=40
    local out_pos=0 orig_i
    for orig_i in "${ordered_indices[@]}"; do
        local ru="${raw_urls[$orig_i]}"
        local rd="${raw_dirs[$orig_i]}"
        local rn="${raw_names[$orig_i]}"
        local rm="${raw_mfs[$orig_i]}"
        local rk="${raw_kinds[$orig_i]}"
        local j_hint="${raw_jobs_hint[$orig_i]}"
        local t_hint="${raw_types_hint[$orig_i]}"
        local a_hint="${raw_accs_hint[$orig_i]}"

        local rtype="full" rseq="0" rchain="standalone" rjob="${j_hint:-ftp}"

        if [[ -z "$j_hint" && "$rd" == *"/account/"* ]]; then
            rjob="account"
        fi

        local bare_rn="${rn% \[unpacked\]}"
        bare_rn="${bare_rn%/}"
        bare_rn="${bare_rn##*/}"
        if [[ "$bare_rn" =~ ^([0-9]{3})[-_]incremental[-_] || "$bare_rn" =~ ^([0-9]{3})_incr ]]; then
            rtype="incr"
            rseq="$((10#${BASH_REMATCH[1]}))"
        fi

        local rdate=""
        rdate="$(_zb_ftp_infer_date_from_name "$bare_rn")"
        [[ -n "$rdate" ]] || rdate="unknown"

        local disp_type=""
        if [[ -n "$t_hint" ]]; then
            disp_type="$t_hint"
        else
            disp_type="$(_zb_ftp_format_display_type "$rtype" "$rseq" "$rd" "$rchain")"
        fi

        ZB_FTP_URLS+=("$ru")
        ZB_FTP_DIRS+=("$rd")
        ZB_FTP_NAMES+=("$rn")
        ZB_FTP_MF_URLS+=("$rm")
        ZB_FTP_KINDS+=("$rk")
        ZB_FTP_JOBS+=("$rjob")
        ZB_FTP_RAW_TYPES+=("$rtype")
        ZB_FTP_DATES+=("$rdate")
        ZB_FTP_ACCOUNTS+=("${a_hint:-?}")
        ZB_FTP_BYTES+=("0")
        ZB_FTP_CHAINS+=("$rchain")
        ZB_FTP_SEQS+=("$rseq")
        ZB_FTP_TYPES+=("$disp_type")

        if [[ -n "$rm" ]] && (( mf_budget > 0 )); then
            _zb_ftp_fetch_manifest_at "$out_pos" "$_zb_mf_tmp" >/dev/null 2>&1 || true
            mf_budget=$((mf_budget - 1))
        fi
        out_pos=$((out_pos + 1))
    done

    # Re-sort populated entries by CREATED_AT DESC, CHAIN_SEQ DESC so display matches local catalog
    if (( out_pos > 1 )); then
        local resort_tmp
        resort_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_rsort.XXXXXX")" || resort_tmp=""
        if [[ -n "$resort_tmp" ]]; then
            i=0
            while (( i < out_pos )); do
                local sv="${ZB_FTP_SEQS[$i]:-0}"
                [[ "$sv" =~ ^[0-9]+$ ]] || sv=0
                local dt="${ZB_FTP_DATES[$i]:-unknown}"
                dt="${dt//$'\t'/ }"
                dt="${dt//$ZB_CR/}"
                dt="${dt//$ZB_NL/}"
                if [[ ! "$dt" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
                    dt="0000-00-00T00:00:00Z"
                fi
                local nm_k="${ZB_FTP_NAMES[$i]}"
                nm_k="${nm_k//$'\t'/ }"
                nm_k="${nm_k//$ZB_CR/}"
                nm_k="${nm_k//$ZB_NL/}"
                printf '%s\t%06d\t%s\t%d\n' "$dt" "$((10#$sv))" "$nm_k" "$i" >> "$resort_tmp"
                i=$((i + 1))
            done
            local -a n_urls=() n_dirs=() n_names=() n_mfs=() n_kinds=() n_jobs=() n_types=() n_rtypes=() n_dates=() n_accs=() n_bytes=() n_chains=() n_seqs=()
            local _d _s _nm s_orig si_num
            while IFS=$'\t' read -r _d _s _nm s_orig; do
                [[ "$s_orig" =~ ^[0-9]+$ ]] || continue
                si_num=$((10#$s_orig))
                (( si_num < out_pos )) || continue
                n_urls+=("${ZB_FTP_URLS[$si_num]}")
                n_dirs+=("${ZB_FTP_DIRS[$si_num]}")
                n_names+=("${ZB_FTP_NAMES[$si_num]}")
                n_mfs+=("${ZB_FTP_MF_URLS[$si_num]}")
                n_kinds+=("${ZB_FTP_KINDS[$si_num]}")
                n_jobs+=("${ZB_FTP_JOBS[$si_num]}")
                n_types+=("${ZB_FTP_TYPES[$si_num]}")
                n_rtypes+=("${ZB_FTP_RAW_TYPES[$si_num]}")
                n_dates+=("${ZB_FTP_DATES[$si_num]}")
                n_accs+=("${ZB_FTP_ACCOUNTS[$si_num]}")
                n_bytes+=("${ZB_FTP_BYTES[$si_num]}")
                n_chains+=("${ZB_FTP_CHAINS[$si_num]}")
                n_seqs+=("${ZB_FTP_SEQS[$si_num]}")
            done < <(LC_ALL=C sort -r "$resort_tmp" 2>/dev/null || true)
            rm -f -- "$resort_tmp"
            if (( ${#n_urls[@]} == out_pos )); then
                ZB_FTP_URLS=("${n_urls[@]}")
                ZB_FTP_DIRS=("${n_dirs[@]}")
                ZB_FTP_NAMES=("${n_names[@]}")
                ZB_FTP_MF_URLS=("${n_mfs[@]}")
                ZB_FTP_KINDS=("${n_kinds[@]}")
                ZB_FTP_JOBS=("${n_jobs[@]}")
                ZB_FTP_TYPES=("${n_types[@]}")
                ZB_FTP_RAW_TYPES=("${n_rtypes[@]}")
                ZB_FTP_DATES=("${n_dates[@]}")
                ZB_FTP_ACCOUNTS=("${n_accs[@]}")
                ZB_FTP_BYTES=("${n_bytes[@]}")
                ZB_FTP_CHAINS=("${n_chains[@]}")
                ZB_FTP_SEQS=("${n_seqs[@]}")
            fi
        fi
    fi

    return 0
}

zb_ftp_discover_backups() {
    ZB_FTP_URLS=()
    ZB_FTP_DIRS=()
    ZB_FTP_NAMES=()
    ZB_FTP_MF_URLS=()
    ZB_FTP_KINDS=()
    ZB_FTP_JOBS=()
    ZB_FTP_TYPES=()
    ZB_FTP_RAW_TYPES=()
    ZB_FTP_DATES=()
    ZB_FTP_ACCOUNTS=()
    ZB_FTP_BYTES=()
    ZB_FTP_CHAINS=()
    ZB_FTP_SEQS=()
    ZB_FTP_PROBED_DIRS=()
    ZB_FTP_SUBDIRS=()
    ZB_FTP_LAST_ERR=""

    local _zb_mf_tmp="" rc=0
    _zb_ftp_discover_backups_impl "$@" || rc=$?
    [[ -n "${_zb_mf_tmp:-}" && -f "$_zb_mf_tmp" ]] && rm -f -- "$_zb_mf_tmp" 2>/dev/null || true
    _zb_ftp_cleanup_ctx
    return "$rc"
}

zb_ftp_print_catalog() {
    local total="${#ZB_FTP_URLS[@]}"
    if (( total == 0 )); then
        zb_msg "No remote backup archives (.tar/.tar.gz) or snapshot folders found on FTP/SFTP server."
        return 0
    fi
    printf '%-4s %-15s %-15s %-21s %-7s %-11s %s\n' "NO." "JOB" "TYPE" "CREATED (UTC)" "USERS" "SIZE" "REMOTE BACKUP / ARCHIVE"
    printf '%s\n' "----------------------------------------------------------------------------------------------------------------------"
    local i=0
    while (( i < total )); do
        local sz_txt="unknown"
        local b="${ZB_FTP_BYTES[$i]:-0}"
        if [[ "$b" =~ ^[0-9]+$ ]] && (( b > 0 )); then
            sz_txt="$(zb_human_bytes "$b")"
        fi
        printf '%-4s %-15s %-15s %-21s %-7s %-11s %s\n' \
            "[$((i + 1))]" \
            "${ZB_FTP_JOBS[$i]}" \
            "${ZB_FTP_TYPES[$i]}" \
            "${ZB_FTP_DATES[$i]}" \
            "${ZB_FTP_ACCOUNTS[$i]}" \
            "$sz_txt" \
            "${ZB_FTP_NAMES[$i]}"
        i=$((i + 1))
    done
}

# Resolve full chain of remote archive URLs (000_full -> ... -> selected target) before downloading
_zb_ftp_resolve_remote_chain_impl() {
    local sel_idx="$1"
    local proto="${2:-ftp}"
    local host="${3:-}"
    local port="${4:-21}"
    local user="${5:-}"
    local pass="${6:-}"
    local remote_dir="${7:-/}"
    local ssl="${8:-no}"

    (( sel_idx >= 0 && sel_idx < ${#ZB_FTP_URLS[@]} )) || { zb_err "Invalid remote selection index."; return 1; }

    local target_url="${ZB_FTP_URLS[$sel_idx]}"
    local target_dir="${ZB_FTP_DIRS[$sel_idx]}"
    local target_name="${ZB_FTP_NAMES[$sel_idx]}"
    local target_mf="${ZB_FTP_MF_URLS[$sel_idx]:-}"
    local target_kind="${ZB_FTP_KINDS[$sel_idx]:-archive}"
    local target_rtype="${ZB_FTP_RAW_TYPES[$sel_idx]}"
    local target_seq="${ZB_FTP_SEQS[$sel_idx]:-0}"
    local target_chain="${ZB_FTP_CHAINS[$sel_idx]:-standalone}"

    # Ensure target manifest is fetched if present and not yet read (e.g., list had >40 items)
    if [[ -n "$target_mf" && "${ZB_FTP_ACCOUNTS[$sel_idx]}" == "?" ]]; then
        _zb_ftp_prepare_ctx "$proto" "$host" "$port" "$user" "$pass" "$remote_dir" "$ssl" || return 1
        _zb_chain_mf_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_cmf.XXXXXX")" || return 1
        if _zb_ftp_fetch_manifest_at "$sel_idx" "$_zb_chain_mf_tmp" >/dev/null 2>&1; then
            target_rtype="${ZB_FTP_RAW_TYPES[$sel_idx]}"
            target_seq="${ZB_FTP_SEQS[$sel_idx]:-0}"
            target_chain="${ZB_FTP_CHAINS[$sel_idx]:-standalone}"
        elif [[ "$target_name" =~ -zb-[a-f0-9]{64}\.tar$ ]]; then
            zb_err "Cannot verify published manifest for $target_name."
            return 1
        fi
    fi

    if [[ "$target_rtype" != "incr" || "$target_kind" == "raw_tgz_dir" ]]; then
        ZB_FTP_RESOLVED_URLS=("$target_url")
        ZB_FTP_RESOLVED_MF_URLS=("$target_mf")
        ZB_FTP_RESOLVED_NAMES=("$target_name")
        ZB_FTP_RESOLVED_KINDS=("$target_kind")
        local b="${ZB_FTP_BYTES[$sel_idx]:-0}"
        [[ "$b" =~ ^[0-9]+$ ]] && ZB_FTP_RESOLVED_BYTES="$b"
        ZB_FTP_RESOLVED_CHAIN_ID="${target_chain}"
        return 0
    fi

    [[ "$target_seq" =~ ^[0-9]+$ ]] || {
        zb_err "Invalid sequence number in incremental archive '$target_name'."
        return 1
    }
    local target_seq_num=$((10#$target_seq))

    # Fetch manifests for all entries in the same remote directory if not yet fetched
    local i=0 total="${#ZB_FTP_URLS[@]}"
    local need_ctx=0
    while (( i < total )); do
        if [[ "${ZB_FTP_DIRS[$i]}" == "$target_dir" && -n "${ZB_FTP_MF_URLS[$i]:-}" && "${ZB_FTP_ACCOUNTS[$i]}" == "?" ]]; then
            need_ctx=1
            break
        fi
        i=$((i + 1))
    done
    if (( need_ctx == 1 )); then
        if [[ -z "$ZB_FTP_CURL_CFG" ]]; then
            _zb_ftp_prepare_ctx "$proto" "$host" "$port" "$user" "$pass" "$remote_dir" "$ssl" || return 1
        fi
        [[ -n "$_zb_chain_mf_tmp" ]] || _zb_chain_mf_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_cmf.XXXXXX")" || return 1
        i=0
        while (( i < total )); do
            if [[ "${ZB_FTP_DIRS[$i]}" == "$target_dir" && -n "${ZB_FTP_MF_URLS[$i]:-}" && "${ZB_FTP_ACCOUNTS[$i]}" == "?" ]]; then
                _zb_ftp_fetch_manifest_at "$i" "$_zb_chain_mf_tmp" >/dev/null 2>&1 || true
            fi
            i=$((i + 1))
        done
        target_chain="${ZB_FTP_CHAINS[$sel_idx]:-standalone}"
    fi

    # 1. Exact chain resolution via manifest chain_id + chain_seq
    if [[ -n "$target_chain" && "$target_chain" != "standalone" ]]; then
        local -A step_idx_by_seq=()
        i=0
        while (( i < total )); do
            if [[ "${ZB_FTP_DIRS[$i]}" == "$target_dir" && "${ZB_FTP_CHAINS[$i]}" == "$target_chain" ]]; then
                local s_raw="${ZB_FTP_SEQS[$i]:-}"
                if [[ "$s_raw" =~ ^[0-9]+$ ]]; then
                    local s_num=$((10#$s_raw))
                    if (( s_num <= target_seq_num )); then
                        if [[ -n "${step_idx_by_seq[$s_num]:-}" ]]; then
                            zb_err "Ambiguous remote chain '$target_chain': duplicate sequence #${s_num} found ('${ZB_FTP_NAMES[${step_idx_by_seq[$s_num]}]}' and '${ZB_FTP_NAMES[$i]}'). Refusing unsafe restore."
                            return 1
                        fi
                        step_idx_by_seq["$s_num"]="$i"
                    fi
                fi
            fi
            i=$((i + 1))
        done

        if [[ "${step_idx_by_seq[$target_seq_num]:-}" != "$sel_idx" ]]; then
            zb_err "Selected snapshot '$target_name' did not match chain '$target_chain' sequence #${target_seq_num}."
            return 1
        fi

        local exp=0 sum_b=0
        while (( exp <= target_seq_num )); do
            local hit_idx="${step_idx_by_seq[$exp]:-}"
            if [[ -z "$hit_idx" ]]; then
                zb_err "Incomplete remote incremental chain '$target_chain' on FTP: missing step #${exp} (required before ${target_name})."
                return 1
            fi
            if (( exp == 0 )) && [[ "${ZB_FTP_RAW_TYPES[$hit_idx]}" == "incr" ]]; then
                zb_err "Invalid base step #0 in chain '$target_chain': '${ZB_FTP_NAMES[$hit_idx]}' is not a Full snapshot."
                return 1
            fi
            ZB_FTP_RESOLVED_URLS+=("${ZB_FTP_URLS[$hit_idx]}")
            ZB_FTP_RESOLVED_MF_URLS+=("${ZB_FTP_MF_URLS[$hit_idx]}")
            ZB_FTP_RESOLVED_NAMES+=("${ZB_FTP_NAMES[$hit_idx]}")
            ZB_FTP_RESOLVED_KINDS+=("${ZB_FTP_KINDS[$hit_idx]:-archive}")
            local sb="${ZB_FTP_BYTES[$hit_idx]:-0}"
            [[ "$sb" =~ ^[0-9]+$ ]] && sum_b=$((sum_b + sb))
            exp=$((exp + 1))
        done
        ZB_FTP_RESOLVED_BYTES="$sum_b"
        ZB_FTP_RESOLVED_CHAIN_ID="$target_chain"
        return 0
    fi

    # 2. Fallback chronological chain grouping (when remote .manifest files were omitted)
    local -a dir_leaves=() sorted_leaves=()
    local -A leaf_to_idx=()
    i=0
    while (( i < total )); do
        if [[ "${ZB_FTP_DIRS[$i]}" == "$target_dir" && "${ZB_FTP_KINDS[$i]:-archive}" != "raw_tgz_dir" ]]; then
            local norm_leaf="${ZB_FTP_NAMES[$i]% \[unpacked\]}"
            norm_leaf="${norm_leaf%/}"
            norm_leaf="${norm_leaf##*/}"
            [[ -n "$norm_leaf" ]] || { i=$((i + 1)); continue; }
            dir_leaves+=("$norm_leaf")
            leaf_to_idx["$norm_leaf"]="$i"
        fi
        i=$((i + 1))
    done
    local target_leaf="${target_name% \[unpacked\]}"
    target_leaf="${target_leaf%/}"
    target_leaf="${target_leaf##*/}"
    local nm
    while IFS= read -r nm; do
        [[ -n "$nm" ]] && sorted_leaves+=("$nm")
    done < <(printf '%s\n' "${dir_leaves[@]+"${dir_leaves[@]}"}" | zb_sort_backup_names_chronologically || true)

    local t_pos=-1 s_pos=0
    while (( s_pos < ${#sorted_leaves[@]} )); do
        if [[ "${sorted_leaves[$s_pos]}" == "$target_leaf" ]]; then
            t_pos="$s_pos"
            break
        fi
        s_pos=$((s_pos + 1))
    done
    (( t_pos >= 0 )) || { zb_err "Cannot locate target '$target_name' in remote chain ordering."; return 1; }

    local full_pos=-1 scan_pos="$t_pos"
    while (( scan_pos >= 0 )); do
        local s_nm="${sorted_leaves[$scan_pos]}"
        if [[ "$s_nm" == full-* || "$s_nm" == backup-full-* || "$s_nm" == 000[_-]* ]]; then
            full_pos="$scan_pos"
            break
        fi
        scan_pos=$((scan_pos - 1))
    done
    (( full_pos >= 0 )) || { zb_err "Cannot find base Full snapshot before '$target_name' on FTP server."; return 1; }

    local c_stem
    c_stem="$(_zb_ftp_archive_stem "${sorted_leaves[$full_pos]}")"
    ZB_FTP_RESOLVED_CHAIN_ID="$c_stem"
    local step_k="$full_pos" expected_k=0 sum_b=0
    while (( step_k <= t_pos )); do
        local cur_nm="${sorted_leaves[$step_k]}"
        local cur_seq=0
        if [[ "$cur_nm" =~ ^([0-9]{3,})[-_] ]]; then
            cur_seq=$((10#${BASH_REMATCH[1]}))
        fi
        if (( cur_seq != expected_k )); then
            zb_err "Broken incremental sequence on FTP before '$target_name': expected step #${expected_k}, found '${cur_nm}'."
            return 1
        fi
        local hit_i="${leaf_to_idx[$cur_nm]:-}"
        if [[ -n "$hit_i" ]]; then
            ZB_FTP_RESOLVED_URLS+=("${ZB_FTP_URLS[$hit_i]}")
            ZB_FTP_RESOLVED_MF_URLS+=("${ZB_FTP_MF_URLS[$hit_i]}")
            ZB_FTP_RESOLVED_NAMES+=("${ZB_FTP_NAMES[$hit_i]}")
            ZB_FTP_RESOLVED_KINDS+=("${ZB_FTP_KINDS[$hit_i]:-archive}")
            local sb="${ZB_FTP_BYTES[$hit_i]:-0}"
            [[ "$sb" =~ ^[0-9]+$ ]] && sum_b=$((sum_b + sb))
        fi
        expected_k=$((expected_k + 1))
        step_k=$((step_k + 1))
    done
    ZB_FTP_RESOLVED_BYTES="$sum_b"
    return 0
}

zb_ftp_resolve_remote_chain() {
    ZB_FTP_RESOLVED_URLS=()
    ZB_FTP_RESOLVED_MF_URLS=()
    ZB_FTP_RESOLVED_NAMES=()
    ZB_FTP_RESOLVED_KINDS=()
    ZB_FTP_RESOLVED_BYTES=0
    ZB_FTP_RESOLVED_CHAIN_ID=""

    local _zb_chain_mf_tmp="" rc=0
    _zb_ftp_resolve_remote_chain_impl "$@" || rc=$?
    [[ -n "${_zb_chain_mf_tmp:-}" && -f "$_zb_chain_mf_tmp" ]] && rm -f -- "$_zb_chain_mf_tmp" 2>/dev/null || true
    _zb_ftp_cleanup_ctx
    return "$rc"
}

_zb_ftp_extract_archive_safe() {
    local archive_file="$1"
    local dest_dir="$2"
    local archive_name="$3"

    local -a vlist_args=(-tvf) extract_args=(-xf)
    if [[ "$archive_name" == *.tar.gz || "$archive_name" == *.tgz ]]; then
        vlist_args=(-tzvf)
        extract_args=(-xzf)
    fi

    local list_out=""
    list_out="$(LC_ALL=C tar "${vlist_args[@]}" "$archive_file" 2>/dev/null)" || {
        zb_err "Corrupted or unreadable tar archive downloaded from FTP: $archive_name"
        return 1
    }

    # Security invariant (Tar Slip defense): reject symlinks ('l'), hardlinks ('h'), devices ('b'/'c'),
    # FIFOs ('p'), absolute paths ('/...'), and parent traversals ('..') before extracting.
    local bad_entry=""
    bad_entry="$(awk '
        NF >= 6 {
            mode = $1
            t = substr(mode, 1, 1)
            if (t != "-" && t != "d") {
                print "disallowed entry type (" mode "): " $0
                exit
            }
            # Extract path column (column 6 onward in standard GNU tar -tvf output)
            line = $0
            sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+/, "", line)
            if (line ~ /^\// || line ~ /(^|\/)\.\.(\/|$)/) {
                print line
                exit
            }
        }
    ' <<< "$list_out")"
    if [[ -n "$bad_entry" ]]; then
        zb_err "Unsafe path traversal or symlink entry inside FTP archive '$archive_name': $bad_entry"
        return 1
    fi

    tar --no-same-owner --no-same-permissions "${extract_args[@]}" "$archive_file" -C "$dest_dir" 2>/dev/null || \
        tar "${extract_args[@]}" "$archive_file" -C "$dest_dir" || {
        zb_err "Failed extracting archive '$archive_name' into '$dest_dir'."
        return 1
    }
    return 0
}

_zb_ftp_download_file() {
    local file_url="$1"
    local dest_file="$2"
    local ftp_max_time dl_err="" dl_rc=0
    ftp_max_time="$(zb_effective_timeout "${ZB_FTP_MAX_TIME:-${FTP_MAX_TIME:-}}" 14400)"
    dl_err="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time "$ftp_max_time" -o "$dest_file" "$file_url" 2>&1)" || dl_rc=$?
    if (( dl_rc != 0 )); then
        zb_err "Failed downloading '${file_url##*/}' (curl exit=$dl_rc): ${dl_err:-transfer error}"
        return 1
    fi
    chmod 600 "$dest_file" 2>/dev/null || true
    return 0
}

_zb_ftp_download_tree_url() {
    local rdir_url="$1"
    local ldir="$2"
    local depth="${3:-0}"
    local max_depth="${4:-3}"

    [[ "$rdir_url" == */ ]] || rdir_url="${rdir_url}/"
    zb_mkdir_secure "$ldir" || return 1

    local list_raw="" list_rc=0
    list_raw="$(_zb_ftp_list_dir_entries "$rdir_url")" || list_rc=$?
    (( list_rc == 0 )) || {
        zb_err "Failed listing remote folder: $rdir_url"
        return 1
    }
    [[ -n "$list_raw" ]] || return 0

    local entry=""
    while IFS= read -r entry; do
        _zb_ftp_safe_entry "$entry" || continue
        local is_dir=0
        if (( depth < max_depth )) && ! _zb_ftp_is_known_file_name "$entry"; then
            case "$entry" in
                domains|admins|accounts|passwords|attributes|aliases|dl|signature|signatures|filters|mailboxes)
                    is_dir=1
                    ;;
                *)
                    local sub_probe="" sub_rc=0
                    sub_probe="$(_zb_ftp_list_dir_entries "${rdir_url}${entry}/" 2>/dev/null)" || sub_rc=$?
                    (( sub_rc == 0 )) && is_dir=1
                    ;;
            esac
        fi
        if (( is_dir == 1 )); then
            _zb_ftp_download_tree_url "${rdir_url}${entry}/" "${ldir}/${entry}" "$((depth + 1))" "$max_depth" || return 1
        else
            _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/${entry}" || return 1
        fi
    done <<< "$list_raw"
    return 0
}

_zb_ftp_stage_raw_tgz_dir() {
    local rdir_url="$1"
    local ldir="$2"
    [[ "$rdir_url" == */ ]] || rdir_url="${rdir_url}/"

    local list_raw="" list_rc=0
    list_raw="$(_zb_ftp_list_dir_entries "$rdir_url")" || list_rc=$?
    (( list_rc == 0 )) || { zb_err "Failed listing remote folder: $rdir_url"; return 1; }

    zb_mkdir_secure "$ldir/accounts" || return 1
    zb_mkdir_secure "$ldir/domains" || return 1
    zb_mkdir_secure "$ldir/mailboxes" || return 1
    zb_mkdir_secure "$ldir/passwords" || return 1

    local acct_raw_tmp
    acct_raw_tmp="$(mktemp "$ZB_RUN_DIR/.ftp_raw_acc.XXXXXX")" || return 1

    local entry="" dl_cnt=0
    while IFS= read -r entry; do
        _zb_ftp_safe_entry "$entry" || continue
        case "$entry" in
            *@*.tgz)
                _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/mailboxes/${entry}" || { rm -f -- "$acct_raw_tmp"; return 1; }
                [[ -s "${ldir}/mailboxes/${entry}" ]] || {
                    zb_err "Downloaded empty mailbox archive '${entry}' from FTP."
                    rm -f -- "$acct_raw_tmp"
                    return 1
                }
                printf '%s\n' "${entry%.tgz}" >> "$acct_raw_tmp"
                dl_cnt=$((dl_cnt + 1))
                ;;
            *@*.ldif)
                _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/accounts/${entry}" || true
                ;;
            *@*.shadow|*@*.password|*@*.passwd)
                local pw_email="${entry%.shadow}"
                pw_email="${pw_email%.password}"
                pw_email="${pw_email%.passwd}"
                _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/passwords/${pw_email}.shadow" || true
                ;;
            domains.txt)
                _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/domains/domains.txt" || true
                ;;
            active_accounts.txt)
                _zb_ftp_download_file "${rdir_url}${entry}" "${ldir}/accounts/.remote_active_accounts.txt" || true
                ;;
        esac
    done <<< "$list_raw"

    if (( dl_cnt == 0 )); then
        rm -f -- "$acct_raw_tmp"
        zb_err "No valid mailbox .tgz files downloaded from $rdir_url"
        return 1
    fi

    if [[ -s "${ldir}/accounts/.remote_active_accounts.txt" ]]; then
        cat "${ldir}/accounts/.remote_active_accounts.txt" >> "$acct_raw_tmp" 2>/dev/null || true
        rm -f -- "${ldir}/accounts/.remote_active_accounts.txt"
    fi
    awk 'NF { print $1 }' "$acct_raw_tmp" | tr -d '\r' | LC_ALL=C sort -u > "${ldir}/accounts/active_accounts.txt"
    rm -f -- "$acct_raw_tmp"

    if [[ ! -s "${ldir}/domains/domains.txt" ]]; then
        awk -F'@' 'NF == 2 { print tolower($2) }' "${ldir}/accounts/active_accounts.txt" | LC_ALL=C sort -u > "${ldir}/domains/domains.txt"
    fi
    return 0
}

_zb_ftp_download_restore_stage_impl() {
    local stage_base="$1"
    local proto="${2:-ftp}"
    local host="${3:-}"
    local port="${4:-21}"
    local user="${5:-}"
    local pass="${6:-}"
    local remote_dir="${7:-/}"
    local ssl="${8:-no}"

    (( ${#ZB_FTP_RESOLVED_URLS[@]} > 0 )) || { zb_err "No resolved remote archive(s) to download."; return 1; }

    stage_base="$(zb_normalize_dir_input "$stage_base")"
    zb_valid_safe_path "$stage_base" || { zb_err "Invalid local staging directory: $stage_base"; return 1; }
    zb_check_no_symlinks "$stage_base" || return 1
    zb_mkdir_secure "$stage_base" || return 1
    [[ -w "$stage_base" ]] || { zb_err "Staging directory is not writable by '$(id -un)': $stage_base"; return 1; }
    zb_check_disk_space "$stage_base" "$DISK_WARN_PERCENT" "$DISK_MIN_FREE_MB" || return 1

    if [[ "${ZB_FTP_RESOLVED_BYTES:-0}" =~ ^[0-9]+$ ]] && (( ZB_FTP_RESOLVED_BYTES > 0 )); then
        local avail_kb=0 need_bytes="$ZB_FTP_RESOLVED_BYTES" need_kb=0
        # Packed archives temporarily coexist with extracted output on disk -> require 2x space
        local k_check
        for k_check in "${ZB_FTP_RESOLVED_KINDS[@]+"${ZB_FTP_RESOLVED_KINDS[@]}"}"; do
            if [[ "${k_check:-archive}" == "archive" ]]; then
                need_bytes=$(( ZB_FTP_RESOLVED_BYTES * 2 ))
                break
            fi
        done
        avail_kb="$(df -Pk -- "$stage_base" 2>/dev/null | awk 'NR==2 {print $(NF-2)}')"
        need_kb=$(( need_bytes / 1024 ))
        if [[ "$avail_kb" =~ ^[0-9]+$ ]] && (( avail_kb > 0 && avail_kb < need_kb )); then
            zb_err "Insufficient disk space in '$stage_base': available $(zb_human_bytes $((avail_kb * 1024))), staging & extraction requires at least $(zb_human_bytes "$need_bytes")."
            return 1
        fi
    fi

    _zb_dl_pending_stage="$stage_base/.pending.ftp_restore.$$.$(date +%H%M%S)"
    ZB_FTP_ACTIVE_PENDING_STAGE="$_zb_dl_pending_stage"
    zb_mkdir_secure "$_zb_dl_pending_stage" || return 1
    _zb_ftp_prepare_ctx "$proto" "$host" "$port" "$user" "$pass" "$remote_dir" "$ssl" || return 1

    local count="${#ZB_FTP_RESOLVED_URLS[@]}"
    local chain_safe_id="${ZB_FTP_RESOLVED_CHAIN_ID:-chain}"
    chain_safe_id="${chain_safe_id//\//_}"
    chain_safe_id="${chain_safe_id//../_}"

    local i=0 last_step_dir=""
    while (( i < count )); do
        local u="${ZB_FTP_RESOLVED_URLS[$i]}"
        local mfu="${ZB_FTP_RESOLVED_MF_URLS[$i]:-}"
        local aname="${ZB_FTP_RESOLVED_NAMES[$i]}"
        local akind="${ZB_FTP_RESOLVED_KINDS[$i]:-archive}"

        local stem=""
        if [[ "$akind" == "raw_tgz_dir" ]]; then
            stem="${aname%% *}"
            stem="${stem%/}"
            stem="${stem##*/}"
            [[ -n "$stem" ]] || stem="ftp-files"
        elif [[ "$akind" == "unpacked_snap" ]]; then
            stem="${aname% \[unpacked\]}"
            stem="${stem%/}"
            stem="${stem##*/}"
            [[ -n "$stem" ]] || stem="ftp-snapshot"
        else
            stem="$(_zb_ftp_archive_stem "$aname")"
        fi
        stem="${stem//\//_}"
        stem="${stem//../_}"

        local step_rel="$stem"
        if (( count > 1 )); then
            # Prefix with canonical 000_, 001_, ... so zb_list_chain_steps always discovers every step
            # regardless of remote archive prefix (e.g. backup-full-*, 000-full-*, 001-incr-*)
            step_rel="chain-${chain_safe_id}/$(printf '%03d' "$i")_${stem}"
        fi
        local step_dest="${_zb_dl_pending_stage}/${step_rel}"
        zb_mkdir_secure "$step_dest" || return 1

        if [[ "$akind" == "raw_tgz_dir" ]]; then
            zb_info "Downloading [$((i + 1))/${count}] mailbox files from ${u}..."
            _zb_ftp_stage_raw_tgz_dir "$u" "$step_dest" || return 1
        elif [[ "$akind" == "unpacked_snap" ]]; then
            zb_info "Downloading [$((i + 1))/${count}] unpacked snapshot from ${u}..."
            _zb_ftp_download_tree_url "$u" "$step_dest" 0 3 || return 1
        else
            _zb_dl_tmp_arch="${_zb_dl_pending_stage}/.dl_${aname}"
            zb_info "Downloading [$((i + 1))/${count}] ${aname} from ${ZB_FTP_EFF_PROTO}://${host}:${ZB_FTP_EFF_PORT}..."
            local ftp_max_time dl_err="" dl_rc=0
            ftp_max_time="$(zb_effective_timeout "${ZB_FTP_MAX_TIME:-${FTP_MAX_TIME:-}}" 14400)"
            dl_err="$(zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time "$ftp_max_time" -o "$_zb_dl_tmp_arch" "$u" 2>&1)" || dl_rc=$?
            if (( dl_rc != 0 )) || [[ ! -s "$_zb_dl_tmp_arch" ]]; then
                zb_err "Failed downloading '${aname}' (curl exit=$dl_rc): ${dl_err:-empty file}"
                return 1
            fi

            zb_info "Extracting '${aname}' into staging directory..."
            _zb_ftp_extract_archive_safe "$_zb_dl_tmp_arch" "$step_dest" "$aname" || return 1
            rm -f -- "$_zb_dl_tmp_arch"
            _zb_dl_tmp_arch=""

            # Unwrap single top-level subfolder if archive wasn't created with `-C dir .`
            if [[ ! -f "$step_dest/manifest" && ! -f "$step_dest/accounts/active_accounts.txt" ]]; then
                local -a subdirs=()
                local sd _had_ng=0
                shopt -q nullglob && _had_ng=1
                shopt -s nullglob
                for sd in "$step_dest"/*; do
                    [[ -d "$sd" && ! -L "$sd" ]] && subdirs+=("$sd")
                done
                (( _had_ng == 1 )) || shopt -u nullglob
                if (( ${#subdirs[@]} == 1 )) && [[ -f "${subdirs[0]}/manifest" || -f "${subdirs[0]}/accounts/active_accounts.txt" ]]; then
                    local inner="${subdirs[0]}" unwrap_tmp="${step_dest}/.unwrap_$$" item _had_ng2=0 _had_dg2=0
                    mv -- "$inner" "$unwrap_tmp" || return 1
                    shopt -q nullglob && _had_ng2=1
                    shopt -q dotglob && _had_dg2=1
                    shopt -s nullglob dotglob
                    for item in "$unwrap_tmp"/*; do
                        local ibase="${item##*/}"
                        [[ "$ibase" == "." || "$ibase" == ".." ]] && continue
                        mv -- "$item" "$step_dest/"
                    done
                    (( _had_ng2 == 1 )) || shopt -u nullglob
                    (( _had_dg2 == 1 )) || shopt -u dotglob
                    rmdir -- "$unwrap_tmp" 2>/dev/null || true
                fi
            fi

            if [[ ! -f "$step_dest/manifest" && -n "$mfu" ]]; then
                zb_curl_retry_transient "${ZB_FTP_CURL_BIN:-curl}" "${ZB_FTP_CURL_ARGS[@]}" --max-time 20 -o "$step_dest/manifest" "$mfu" >/dev/null 2>&1 || rm -f -- "$step_dest/manifest"
                [[ -f "$step_dest/manifest" ]] && chmod 600 "$step_dest/manifest"
            fi
        fi

        if [[ ! -f "$step_dest/manifest" && ! -f "$step_dest/accounts/active_accounts.txt" ]]; then
            zb_err "Downloaded backup '$aname' does not contain a valid Zimbra backup snapshot (missing manifest and accounts/active_accounts.txt)."
            return 1
        fi
        if (( count > 1 )) && [[ ! -f "$step_dest/manifest" ]]; then
            zb_err "Multi-step incremental archive '$aname' is missing its 'manifest' file; cannot safely chain restore steps."
            return 1
        fi

        if [[ "$aname" =~ -zb-([a-f0-9]{64})\.tar$ ]]; then
            local required_hash="${BASH_REMATCH[1]}" downloaded_hash
            downloaded_hash="$(sha256sum "$step_dest/manifest")" || return 1
            [[ "${downloaded_hash:0:64}" == "$required_hash" ]] || {
                zb_err "Remote manifest does not match published snapshot: $aname"
                return 1
            }
        fi
        last_step_dir="$step_rel"
        i=$((i + 1))
    done

    local final_stage="$stage_base/ftp-restore-$(date +%Y%m%d_%H%M%S)"
    final_stage="$(zb_unique_path "$final_stage")"
    mv -- "$_zb_dl_pending_stage" "$final_stage" || return 1
    _zb_dl_pending_stage=""
    ZB_FTP_ACTIVE_PENDING_STAGE=""

    ZB_FTP_STAGE_RUN_DIR="$final_stage"
    ZB_FTP_STAGE_TARGET_SNAP="${final_stage}/${last_step_dir}"
    return 0
}

zb_ftp_download_restore_stage() {
    ZB_FTP_STAGE_RUN_DIR=""
    ZB_FTP_STAGE_TARGET_SNAP=""
    ZB_FTP_ACTIVE_PENDING_STAGE=""

    local _zb_dl_pending_stage="" _zb_dl_tmp_arch="" rc=0
    _zb_ftp_download_restore_stage_impl "$@" || rc=$?
    [[ -n "${_zb_dl_tmp_arch:-}" && -f "$_zb_dl_tmp_arch" ]] && rm -f -- "$_zb_dl_tmp_arch" 2>/dev/null || true
    if (( rc != 0 )) && [[ -n "${_zb_dl_pending_stage:-}" && -d "$_zb_dl_pending_stage" && ! -L "$_zb_dl_pending_stage" ]]; then
        rm -rf -- "$_zb_dl_pending_stage" 2>/dev/null || true
    fi
    ZB_FTP_ACTIVE_PENDING_STAGE=""
    _zb_ftp_cleanup_ctx
    return "$rc"
}
