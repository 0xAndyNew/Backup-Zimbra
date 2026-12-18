#!/usr/bin/env bash
# Streamlined Interactive English TUI (100% pure 7-bit ASCII for universal SSH/VM console rendering).
# Compatible with Bash 4.2+.

zb_tui_header() {
    local subtitle="${1:-}"
    if [[ -t 1 ]]; then
        clear 2>/dev/null || true
    fi
    zb_msg "============================================================"
    zb_msg "  ZIMBRA BACKUP & RESTORE MANAGER (v${ZB_VERSION}) - $(zb_host_label)"
    if [[ -n "$subtitle" ]]; then
        zb_msg "  >> $subtitle"
    fi
    zb_msg "============================================================"
}

zb_tui_prompt_default() {
    local prompt_text="$1"
    local default_val="$2"
    local ans=""
    if [[ -n "$default_val" ]]; then
        if ! read -r -p "${prompt_text} [${default_val}]: " ans; then
            return 1
        fi
        ans="$(zb_trim "$ans")"
        printf '%s' "${ans:-$default_val}"
    else
        if ! read -r -p "${prompt_text}: " ans; then
            return 1
        fi
        zb_trim "$ans"
    fi
}

zb_tui_prompt_yesno() {
    zb_prompt_yesno "$@"
}

# Single-step HH:MM 24h time prompt (accepts HH:MM, H:M, or HH -> HH:00)
zb_tui_prompt_time() {
    local cur_fmt
    if [[ "${SCHED_HOUR:-}" =~ ^[0-9]+$ && "${SCHED_MINUTE:-}" =~ ^[0-9]+$ ]]; then
        cur_fmt="$(printf '%02d:%02d' "$((10#$SCHED_HOUR))" "$((10#$SCHED_MINUTE))")"
    else
        cur_fmt="02:00"
    fi
    local raw h m
    while true; do
        raw="$(zb_tui_prompt_default "Run time HH:MM (24h)" "$cur_fmt")" || return 1
        if [[ "$raw" =~ ^([0-9]{1,2}):([0-9]{1,2})$ ]]; then
            h="${BASH_REMATCH[1]}"
            m="${BASH_REMATCH[2]}"
        elif [[ "$raw" =~ ^([0-9]{1,2})$ ]]; then
            h="${BASH_REMATCH[1]}"
            m="0"
        else
            zb_warn "Invalid time format. Enter HH:MM (e.g. 02:00 or 23:30)."
            continue
        fi
        if (( 10#$h >= 0 && 10#$h <= 23 && 10#$m >= 0 && 10#$m <= 59 )); then
            SCHED_HOUR="$((10#$h))"
            SCHED_MINUTE="$((10#$m))"
            return 0
        fi
        zb_warn "Hour must be 0..23 and minute must be 0..59."
    done
}

zb_tui_edit_advanced_settings() {
    DISK_WARN_PERCENT="$(zb_tui_prompt_default "Disk usage warning threshold (%)" "$DISK_WARN_PERCENT")" || return 1
    DISK_MIN_FREE_MB="$(zb_tui_prompt_default "Minimum free disk space required (MB)" "$DISK_MIN_FREE_MB")" || return 1
    HOST_LABEL="$(zb_tui_prompt_default "Server label in alerts (blank = hostname)" "$HOST_LABEL")" || return 1

    TELEGRAM_ENABLED="$(zb_tui_prompt_yesno "Enable Telegram Bot alerts?" "$TELEGRAM_ENABLED")" || return 1
    if [[ "$TELEGRAM_ENABLED" == "yes" ]]; then
        TELEGRAM_TOKEN="$(zb_tui_prompt_default "  Telegram Bot Token" "$TELEGRAM_TOKEN")" || return 1
        TELEGRAM_CHAT_ID="$(zb_tui_prompt_default "  Telegram Chat ID" "$TELEGRAM_CHAT_ID")" || return 1
        TELEGRAM_THREAD_ID="$(zb_tui_prompt_default "  Topic Thread ID (blank if none)" "$TELEGRAM_THREAD_ID")" || return 1
    fi

    EMAIL_ALERT_ENABLED="$(zb_tui_prompt_yesno "Enable Email alerts?" "$EMAIL_ALERT_ENABLED")" || return 1
    if [[ "$EMAIL_ALERT_ENABLED" == "yes" ]]; then
        EMAIL_ALERT_TO="$(zb_tui_prompt_default "  Alert recipient email(s) (comma-separated)" "$EMAIL_ALERT_TO")" || return 1
        local lvl_w
        lvl_w="$(zb_tui_prompt_default "  Trigger level: 1) all backups, 2) failures only [1/2]" "$([[ "$EMAIL_ALERT_LEVEL" == "failure" ]] && printf '2' || printf '1')")" || return 1
        if [[ "$lvl_w" == "2" ]]; then
            EMAIL_ALERT_LEVEL="failure"
        else
            EMAIL_ALERT_LEVEL="all"
        fi
    fi
}

# Interactive schedule builder (single HH:MM time prompt)
zb_tui_configure_schedule() {
    local cur_choice="1"
    case "$SCHEDULE_KIND" in
        daily) cur_choice="1" ;;
        weekly) cur_choice="2" ;;
        monthly) cur_choice="3" ;;
        custom) cur_choice="4" ;;
        off) cur_choice="5" ;;
    esac

    zb_msg "Schedule Options (Zimbra Crontab):"
    zb_msg "  1) Daily   - Every day at HH:MM"
    zb_msg "  2) Weekly  - Selected weekday(s) at HH:MM"
    zb_msg "  3) Monthly - Specific day(s)/month(s) at HH:MM"
    zb_msg "  4) Custom  - Raw 5-field cron expression"
    zb_msg "  5) Manual  - Off (run manually only)"
    local sc
    sc="$(zb_tui_prompt_default "Select schedule (1-5)" "$cur_choice")" || return 1
    case "$sc" in
        1)
            SCHEDULE_KIND="daily"
            zb_tui_prompt_time || return 1
            ;;
        2)
            SCHEDULE_KIND="weekly"
            [[ "$SCHED_DOW" == "*" ]] && SCHED_DOW="0"
            SCHED_DOW="$(zb_tui_prompt_default "Day of week (0=Sun, 1=Mon..6=Sat, e.g. 0 or 1-5)" "$SCHED_DOW")" || return 1
            zb_tui_prompt_time || return 1
            ;;
        3)
            SCHEDULE_KIND="monthly"
            [[ "$SCHED_DOM" == "*" ]] && SCHED_DOM="1"
            SCHED_DOM="$(zb_tui_prompt_default "Day of month (1-31, e.g. 1 or 1,15)" "$SCHED_DOM")" || return 1
            SCHED_MONTH="$(zb_tui_prompt_default "Month (* = every month, or 1-12 e.g. 1,4,7,10)" "$SCHED_MONTH")" || return 1
            zb_tui_prompt_time || return 1
            ;;
        4)
            SCHEDULE_KIND="custom"
            CRON_EXPR="$(zb_tui_prompt_default "5-field cron expression (MIN HOUR DOM MON DOW)" "$CRON_EXPR")" || return 1
            ;;
        5)
            SCHEDULE_KIND="off"
            ;;
        *)
            zb_warn "Invalid choice; keeping Daily schedule."
            SCHEDULE_KIND="daily"
            zb_tui_prompt_time || return 1
            ;;
    esac
    zb_job_build_cron_expr || true
}

zb_tui_edit_backup_mode() {
    local cur="1"
    case "$BACKUP_TYPE" in
        incremental) cur="2" ;;
        forever_incremental|forever-forward-incremental|ffi) cur="3" ;;
        synthetic_full|synthetic-full-backup|sfb) cur="4" ;;
        *) cur="1" ;;
    esac
    zb_msg "Backup Mode:"
    zb_msg "  1) full                - Standalone full backup every run (simple, self-contained)"
    zb_msg "  2) incremental         - Traditional Incremental (1 Full + N Incr -> New Active Full)"
    zb_msg "  3) forever_incremental - Forever Forward Incremental (1 Full base + merge oldest Incr, saves max disk/time)"
    zb_msg "  4) synthetic_full      - Synthetic Full Backup (1 Full + local synthetic Full, zero Zimbra server load)"
    local t
    while true; do
        t="$(zb_tui_prompt_default "Select mode (1/2/3/4)" "$cur")" || return 1
        case "$t" in
            1|full)
                BACKUP_TYPE="full"
                break
                ;;
            2|incremental)
                if [[ "$BACKUP_TYPE" != "incremental" ]]; then
                    BACKUP_TYPE="incremental"
                    [[ "$KEEP_COUNT" == "7" ]] && KEEP_COUNT="2"
                    [[ "$PARALLEL_JOBS" == "2" ]] && PARALLEL_JOBS="4"
                fi
                break
                ;;
            3|forever_incremental|forever-forward-incremental|ffi)
                if [[ "$BACKUP_TYPE" != "forever_incremental" ]]; then
                    BACKUP_TYPE="forever_incremental"
                    [[ "$KEEP_COUNT" == "2" ]] && KEEP_COUNT="7"
                    [[ "$PARALLEL_JOBS" == "2" ]] && PARALLEL_JOBS="4"
                fi
                break
                ;;
            4|synthetic_full|synthetic-full-backup|sfb)
                if [[ "$BACKUP_TYPE" != "synthetic_full" ]]; then
                    BACKUP_TYPE="synthetic_full"
                    [[ "$KEEP_COUNT" == "7" ]] && KEEP_COUNT="2"
                    [[ "$PARALLEL_JOBS" == "2" ]] && PARALLEL_JOBS="4"
                    [[ -n "${FULL_CYCLE_MODE:-}" ]] || FULL_CYCLE_MODE="max_incr"
                    [[ -n "${FULL_CYCLE_VALUE:-}" ]] || FULL_CYCLE_VALUE="6"
                fi
                break
                ;;
            *)
                zb_warn "Invalid mode '$t'. Please enter 1, 2, 3, or 4."
                ;;
        esac
    done
}

zb_tui_edit_retention() {
    local k_in
    while true; do
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            zb_msg "Note: For Forever Forward Incremental, 1 point = 1 snapshot (1 Full base + N Incrementals)."
            k_in="$(zb_tui_prompt_default "Keep how many RESTORE POINTS?" "$KEEP_COUNT")" || return 1
        elif [[ "$BACKUP_TYPE" == "incremental" || "$BACKUP_TYPE" == "synthetic_full" ]]; then
            zb_msg "Note: For Incremental / Synthetic Full mode, 1 chain = 1 Full base + ${FULL_CYCLE_VALUE} Incremental runs."
            k_in="$(zb_tui_prompt_default "Keep how many COMPLETE CHAINS?" "$KEEP_COUNT")" || return 1
        else
            k_in="$(zb_tui_prompt_default "Keep how many FULL snapshots?" "$KEEP_COUNT")" || return 1
        fi
        if [[ "$k_in" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
            KEEP_COUNT="$k_in"
            break
        fi
        zb_warn "Invalid retention count '$k_in'. Enter an integer between 1 and 999."
    done
}

zb_tui_edit_full_cycle() {
    if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
        zb_info "Full Chain Cycle is disabled for Forever Forward Incremental (FFI maintains a single rolling base full)."
        zb_pause
        return 0
    fi
    zb_msg "Full Chain Cycle (when to start a fresh Full base):"
    zb_msg "  1) After N Incremental runs (recommended: 6 -> 1 Full + 6 Incr = 7 days/chain)"
    zb_msg "  2) Weekly on a fixed weekday (0=Sun .. 6=Sat)"
    zb_msg "  3) Monthly on a fixed day (1..28)"
    local fc="1"
    [[ "$FULL_CYCLE_MODE" == "weekly" ]] && fc="2"
    [[ "$FULL_CYCLE_MODE" == "monthly" ]] && fc="3"
    fc="$(zb_tui_prompt_default "Select cycle (1-3)" "$fc")" || return 1
    case "$fc" in
        2)
            FULL_CYCLE_MODE="weekly"
            [[ "$FULL_CYCLE_VALUE" =~ ^[0-6]$ ]] || FULL_CYCLE_VALUE="0"
            FULL_CYCLE_VALUE="$(zb_tui_prompt_default "Weekday to start new Full chain (0=Sun..6=Sat)" "$FULL_CYCLE_VALUE")" || return 1
            ;;
        3)
            FULL_CYCLE_MODE="monthly"
            [[ "$FULL_CYCLE_VALUE" =~ ^([1-9]|1[0-9]|2[0-8])$ ]] || FULL_CYCLE_VALUE="1"
            FULL_CYCLE_VALUE="$(zb_tui_prompt_default "Day of month to start new Full chain (1-28)" "$FULL_CYCLE_VALUE")" || return 1
            ;;
        *)
            FULL_CYCLE_MODE="max_incr"
            [[ "$FULL_CYCLE_VALUE" =~ ^([1-9]|[1-5][0-9]|60)$ ]] || FULL_CYCLE_VALUE="6"
            FULL_CYCLE_VALUE="$(zb_tui_prompt_default "Max Incremental runs before new Full (1-60)" "$FULL_CYCLE_VALUE")" || return 1
            ;;
    esac
}

zb_tui_edit_scope() {
    zb_msg "Backup Scope:"
    zb_msg "  1) All active accounts on server (recommended)"
    zb_msg "  2) Specific domain(s) only"
    zb_msg "  3) Specific email account(s) only"
    local sc="1"
    [[ "$SCOPE_MODE" == "domains" ]] && sc="2"
    [[ "$SCOPE_MODE" == "accounts" ]] && sc="3"
    while true; do
        sc="$(zb_tui_prompt_default "Select scope (1-3)" "$sc")" || return 1
        case "$sc" in
            1|all)
                SCOPE_MODE="all"
                SCOPE_VALUES=""
                break
                ;;
            2|domains)
                SCOPE_MODE="domains"
                SCOPE_VALUES="$(zb_tui_prompt_default "Domain list (comma-separated, e.g. corp.vn,sub.corp.vn)" "$SCOPE_VALUES")" || return 1
                break
                ;;
            3|accounts)
                SCOPE_MODE="accounts"
                SCOPE_VALUES="$(zb_tui_prompt_default "Email list (comma-separated, e.g. a@corp.vn,b@corp.vn)" "$SCOPE_VALUES")" || return 1
                break
                ;;
            *)
                zb_warn "Invalid scope '$sc'. Please enter 1, 2, or 3."
                ;;
        esac
    done
}

zb_tui_edit_prune_timing() {
    zb_msg "Prune Timing (when to delete expired backups):"
    zb_msg "  1) after  - Delete oldest AFTER new backup succeeds (safe, recommended)"
    zb_msg "  2) before - Legacy setting, deletion deferred until verification"
    local p="1"
    [[ "$PRUNE_TIMING" == "before" ]] && p="2"
    p="$(zb_tui_prompt_default "Select timing (1/2)" "$p")" || return 1
    if [[ "$p" == "2" || "${p,,}" == "before" ]]; then
        PRUNE_TIMING="before"
    else
        PRUNE_TIMING="after"
    fi
}

# Prompt and validate backup storage directory for a Job (creates folder or adjusts local mount override if needed)
zb_tui_prompt_job_storage_dir() {
    local allow_inherit="${1:-0}"
    local default_shown prompt_lbl dir_in
    default_shown="${TARGET_DIR:-$DEFAULT_BACKUP_DIR}"
    if [[ "$allow_inherit" == "1" ]]; then
        prompt_lbl="Backup storage directory ('default' = inherit $DEFAULT_BACKUP_DIR)"
    else
        prompt_lbl="Backup storage directory"
    fi

    while true; do
        dir_in="$(zb_tui_prompt_default "$prompt_lbl" "$default_shown")" || return 1
        dir_in="$(zb_normalize_dir_input "$dir_in")"
        if [[ "$allow_inherit" == "1" && ( "$dir_in" == "default" || "$dir_in" == "-" ) ]]; then
            TARGET_DIR=""
            JOB_REQUIRE_MOUNT="inherit"
            dir_in="$DEFAULT_BACKUP_DIR"
            zb_msg "   -> Snapshots for job '$JOB_ID' will be saved in: $(zb_job_storage_root) (inherits global mount setting: $REQUIRE_MOUNTPOINT)"
        else
            if ! zb_valid_safe_path "$dir_in"; then
                zb_warn "Invalid path '$dir_in'. Enter an absolute path (e.g. /home/backup or /backup, no spaces)."
                continue
            fi
            if ! zb_check_no_symlinks "$dir_in"; then
                continue
            fi
            TARGET_DIR="$dir_in"

            zb_msg "   -> Snapshots for job '$JOB_ID' will be saved in: $(zb_job_storage_root)"

            local mount_def="no"
            if zb_has_mounted_base "$dir_in"; then
                mount_def="yes"
            fi
            if [[ "${JOB_REQUIRE_MOUNT:-}" == "yes" ]]; then
                mount_def="yes"
            elif [[ "${JOB_REQUIRE_MOUNT:-}" == "no" ]]; then
                mount_def="no"
            fi

            zb_msg "   (Tip: Choose 'yes' for external disk/NFS/SAN, or 'no' for a normal local folder)"
            local req_ans
            req_ans="$(zb_tui_prompt_yesno "   Require dedicated mounted disk/NFS for this job?" "$mount_def")" || return 1
            JOB_REQUIRE_MOUNT="$req_ans"

            if [[ "$JOB_REQUIRE_MOUNT" == "yes" ]] && ! zb_has_mounted_base "$dir_in"; then
                zb_warn "Note: '$dir_in' is not currently mounted. Mount your disk before running job '$JOB_ID'."
            fi

            if [[ ! -d "$dir_in" && "$JOB_REQUIRE_MOUNT" == "no" ]]; then
                local mk
                mk="$(zb_tui_prompt_yesno "   Directory '$dir_in' does not exist. Create it now?" "yes")" || return 1
                if [[ "$mk" == "yes" ]]; then
                    mkdir -p -m 700 -- "$dir_in" 2>/dev/null || mkdir -p -- "$dir_in" 2>/dev/null || true
                    if [[ -d "$dir_in" && -w "$dir_in" ]]; then
                        chmod 700 "$dir_in" 2>/dev/null || true
                        zb_info "Created directory: $dir_in"
                    else
                        zb_warn "Could not create '$dir_in' as user '$ZB_ZIMBRA_USER'."
                        zb_warn "Run as root first: mkdir -p $dir_in && chown zimbra:zimbra $dir_in"
                    fi
                fi
            elif [[ -d "$dir_in" && ! -w "$dir_in" ]]; then
                zb_warn "User '$ZB_ZIMBRA_USER' cannot write to '$dir_in' yet."
                zb_warn "Run as root first: chown zimbra:zimbra $dir_in"
            fi
        fi
        break
    done
}

# Interactive Field-by-Field Job Editor (change any single setting & press 's' to save)
zb_tui_job_edit_loop() {
    local mode_label="${1:-EDIT}"
    while true; do
        zb_tui_header "${mode_label} JOB: $JOB_ID"
        local keep_unit="Full snapshots"
        case "$BACKUP_TYPE" in
            incremental|synthetic_full) keep_unit="complete chains" ;;
            forever_incremental) keep_unit="restore points" ;;
        esac
        local eff_mount="${JOB_REQUIRE_MOUNT:-inherit}"
        local tgt_disp="${TARGET_DIR:-$DEFAULT_BACKUP_DIR (default)} [mount: $eff_mount] -> $(zb_job_storage_root)"
        local cycle_disp="$FULL_CYCLE_MODE (value: $FULL_CYCLE_VALUE)"
        if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
            cycle_disp="disabled (single base full, rolling forward)"
        fi

        zb_msg "  1) Backup Mode        : $BACKUP_TYPE"
        zb_msg "  2) Schedule (Cron)    : $(zb_job_schedule_human)"
        zb_msg "  3) Retention Keep     : $KEEP_COUNT $keep_unit"
        zb_msg "  4) Full Chain Cycle   : $cycle_disp"
        zb_msg "  5) Target Directory   : $tgt_disp"
        zb_msg "  6) Backup Scope       : $SCOPE_MODE ${SCOPE_VALUES:+($SCOPE_VALUES)}"
        zb_msg "  7) Prune Timing       : after verification (configured: $PRUNE_TIMING)"
        zb_msg "  8) Parallel Workers   : $PARALLEL_JOBS"
        zb_msg "  9) Job Description    : $JOB_NAME"
        zb_msg " 10) Schedule Enabled   : $ENABLED"
        local ftp_disp="Disabled"
        if [[ "$FTP_UPLOAD" == "yes" ]]; then
            ftp_disp="YES [${FTP_PROTOCOL}://${FTP_HOST}:${FTP_PORT}${FTP_REMOTE_DIR} | Keep: ${FTP_KEEP_COUNT}]"
        fi
        zb_msg " 11) Remote FTP Upload  : $ftp_disp"
        zb_msg "------------------------------------------------------------"
        zb_msg "  s) Save & Sync Crontab"
        zb_msg "  0) Cancel (discard changes)"
        zb_msg ""

        local c=""
        read -r -p "Select field to edit (1-11, 's' to save, '0' to cancel): " c || return 0
        c="$(zb_trim "$c")"
        case "${c,,}" in
            1) zb_tui_edit_backup_mode || true ;;
            2) zb_tui_configure_schedule || true ;;
            3) zb_tui_edit_retention || true ;;
            4) zb_tui_edit_full_cycle || true ;;
            5) zb_tui_prompt_job_storage_dir 1 || true ;;
            6) zb_tui_edit_scope || true ;;
            7) zb_tui_edit_prune_timing || true ;;
            8)
                local p_in
                while true; do
                    p_in="$(zb_tui_prompt_default "Parallel mailbox workers (1-16)" "$PARALLEL_JOBS")" || break
                    if [[ "$p_in" =~ ^([1-9]|1[0-6])$ ]]; then
                        PARALLEL_JOBS="$p_in"
                        break
                    fi
                    zb_warn "Invalid worker count '$p_in'. Enter an integer between 1 and 16."
                done
                ;;
            9) JOB_NAME="$(zb_tui_prompt_default "Job description" "$JOB_NAME")" || true ;;
            10) ENABLED="$(zb_tui_prompt_yesno "Enable automatic cron schedule for this job?" "$ENABLED")" || true ;;
            11) zb_tui_configure_job_ftp || true ;;
            s|save)
                if zb_job_save && zb_cron_sync; then
                    zb_info "Saved job '$JOB_ID' and synchronized crontab."
                    zb_pause
                    return 0
                fi
                zb_pause
                ;;
            0|q|cancel)
                zb_info "Discarded unsaved changes."
                zb_pause
                return 0
                ;;
            "")
                ;;
            *)
                zb_warn "Invalid selection."
                zb_pause
                ;;
        esac
    done
}

# Quick 6-Step Job Creation Wizard
zb_tui_job_create() {
    zb_load_settings || { zb_pause; return 1; }
    zb_job_reset_defaults
    zb_tui_header "CREATE NEW BACKUP JOB (6-STEP WIZARD)"

    local id_default="daily-backup"
    while true; do
        JOB_ID="$(zb_tui_prompt_default "1. Job ID (letters/digits/./-/_)" "$id_default")" || return 0
        if ! zb_valid_slug "$JOB_ID"; then
            zb_warn "Invalid Job ID. Start with letter/digit/'_'; use only letters, digits, '.', '-', '_' (no '..', max 128 chars; no spaces/special chars)."
            local suggested=""
            suggested="$(printf '%s' "$JOB_ID" | LC_ALL=C tr -cs 'A-Za-z0-9._-' '-')"
            while [[ "$suggested" == *..* ]]; do suggested="${suggested//../.}"; done
            while [[ "$suggested" == -* || "$suggested" == .* ]]; do suggested="${suggested#[-.]}"; done
            while [[ "$suggested" == *- || "$suggested" == *. ]]; do suggested="${suggested%[-.]}"; done
            suggested="${suggested:0:128}"
            while [[ "$suggested" == *- || "$suggested" == *. ]]; do suggested="${suggested%[-.]}"; done
            if zb_valid_slug "$suggested" && [[ ! -f "$(zb_job_file "$suggested")" ]]; then
                zb_msg "   -> Tip: press Enter to use '$suggested' (spaces/notes can go in Job Description)."
                id_default="$suggested"
            fi
            continue
        fi
        if [[ -f "$(zb_job_file "$JOB_ID")" ]]; then
            zb_warn "Job '$JOB_ID' already exists. Choose another ID or use Edit Job."
            continue
        fi
        break
    done
    JOB_NAME="Scheduled backup $JOB_ID"

    zb_msg ""
    zb_msg "2. Select Backup Mode:"
    zb_msg "   1) full                - Standalone full backup every run (simple, self-contained)"
    zb_msg "   2) incremental         - Traditional Incremental (1 Full + N Incr -> New Active Full)"
    zb_msg "   3) forever_incremental - Forever Forward Incremental (1 Full base + merge oldest Incr, saves max disk/time)"
    zb_msg "   4) synthetic_full      - Synthetic Full Backup (1 Full + local synthetic Full, zero Zimbra server load)"
    local t_ans
    t_ans="$(zb_tui_prompt_default "Select mode (1/2/3/4)" "1")" || return 0
    case "$t_ans" in
        2|incremental)
            BACKUP_TYPE="incremental"
            KEEP_COUNT="2"
            PARALLEL_JOBS="4"
            FULL_CYCLE_MODE="max_incr"
            FULL_CYCLE_VALUE="6"
            ;;
        3|forever_incremental|forever-forward-incremental|ffi)
            BACKUP_TYPE="forever_incremental"
            KEEP_COUNT="7"
            PARALLEL_JOBS="4"
            FULL_CYCLE_MODE="max_incr"
            FULL_CYCLE_VALUE="6"
            ;;
        4|synthetic_full|synthetic-full-backup|sfb)
            BACKUP_TYPE="synthetic_full"
            KEEP_COUNT="2"
            PARALLEL_JOBS="4"
            FULL_CYCLE_MODE="max_incr"
            FULL_CYCLE_VALUE="6"
            ;;
        *)
            BACKUP_TYPE="full"
            KEEP_COUNT="7"
            PARALLEL_JOBS="2"
            ;;
    esac

    zb_msg ""
    zb_msg "3. Backup Storage Directory:"
    zb_msg "   (Snapshots are stored under <dir>/$(zb_job_category_dir))"
    zb_tui_prompt_job_storage_dir 0 || return 0

    zb_msg ""
    zb_msg "4. Configure Schedule:"
    zb_tui_configure_schedule || return 0

    zb_msg ""
    local k_ans
    if [[ "$BACKUP_TYPE" == "forever_incremental" ]]; then
        zb_msg "5. Retention Policy (rolling forward base Full + daily Incrementals):"
        while true; do
            k_ans="$(zb_tui_prompt_default "   Keep how many RESTORE POINTS?" "$KEEP_COUNT")" || return 0
            if [[ "$k_ans" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
                KEEP_COUNT="$k_ans"
                break
            fi
            zb_warn "Invalid retention count '$k_ans'. Enter an integer between 1 and 999."
        done
    elif [[ "$BACKUP_TYPE" == "incremental" || "$BACKUP_TYPE" == "synthetic_full" ]]; then
        zb_msg "5. Chain Cycle & Retention Policy:"
        while true; do
            local cyc_ans
            cyc_ans="$(zb_tui_prompt_default "   Max Incremental runs before new Full (1-60)" "$FULL_CYCLE_VALUE")" || return 0
            if [[ "$cyc_ans" =~ ^([1-9]|[1-5][0-9]|60)$ ]]; then
                FULL_CYCLE_VALUE="$cyc_ans"
                FULL_CYCLE_MODE="max_incr"
                break
            fi
            zb_warn "Invalid number '$cyc_ans'. Enter an integer between 1 and 60."
        done
        while true; do
            k_ans="$(zb_tui_prompt_default "   Keep how many COMPLETE CHAINS (1 Full + ${FULL_CYCLE_VALUE} Incr)?" "$KEEP_COUNT")" || return 0
            if [[ "$k_ans" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
                KEEP_COUNT="$k_ans"
                break
            fi
            zb_warn "Invalid retention count '$k_ans'. Enter an integer between 1 and 999."
        done
    else
        zb_msg "5. Retention Policy:"
        while true; do
            k_ans="$(zb_tui_prompt_default "   Keep how many FULL snapshots?" "$KEEP_COUNT")" || return 0
            if [[ "$k_ans" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
                KEEP_COUNT="$k_ans"
                break
            fi
            zb_warn "Invalid retention count '$k_ans'. Enter an integer between 1 and 999."
        done
    fi

    zb_msg ""
    zb_msg "6. Remote Storage (FTP / SFTP):"
    local ftp_up
    ftp_up="$(zb_tui_prompt_yesno "   Push backups to remote FTP / SFTP server for this job?" "$FTP_UPLOAD")" || return 0
    if [[ "$ftp_up" == "yes" ]]; then
        FTP_UPLOAD="yes"
        zb_tui_configure_job_ftp_wizard || return 0
    else
        FTP_UPLOAD="no"
    fi

    zb_msg ""
    local adv
    adv="$(zb_tui_prompt_yesno "Customize advanced options (domain/account filter, full cycle, prune timing, threads)?" "no")" || return 0
    if [[ "$adv" == "yes" ]]; then
        zb_tui_job_edit_loop "REVIEW / CUSTOMIZE NEW" || true
        return 0
    fi

    if zb_job_save && zb_cron_sync; then
        zb_msg ""
        zb_info "Created job '$JOB_ID' and synchronized crontab!"
        zb_job_print_detail "$JOB_ID" || true
    else
        zb_warn "Validation or crontab sync failed; opening editor so you can review and fix fields."
        zb_pause
        zb_tui_job_edit_loop "REVIEW / FIX NEW" || true
        return 0
    fi
    zb_pause
}

zb_tui_job_editor() {
    local edit_id="${1:-}"
    if [[ -z "$edit_id" ]]; then
        zb_tui_job_create || true
    else
        zb_load_settings || { zb_pause; return 1; }
        zb_job_load "$edit_id" || { zb_pause; return 1; }
        zb_tui_job_edit_loop "EDIT" || true
    fi
}

zb_tui_pick_job_id() {
    local prompt_lbl="${1:-Select Job}"
    ZB_PICKED_JOB=""
    local -a ids=()
    local j
    while IFS= read -r j; do
        [[ -n "$j" ]] && ids+=("$j")
    done < <(zb_job_list_ids)

    if (( ${#ids[@]} == 0 )); then
        zb_warn "No jobs configured yet."
        return 1
    fi

    zb_msg "Configured Jobs:"
    local idx=0
    while (( idx < ${#ids[@]} )); do
        (
            if zb_job_load "${ids[$idx]}" >/dev/null 2>&1; then
                printf '  %2d) %-18s [%s | enabled=%s | %s]\n' \
                    "$((idx + 1))" "${ids[$idx]}" "$BACKUP_TYPE" "$ENABLED" "$(zb_job_schedule_human)"
            else
                printf '  %2d) %-18s [INVALID CONFIG]\n' "$((idx + 1))" "${ids[$idx]}"
            fi
        ) || true
        idx=$((idx + 1))
    done

    local sel
    sel="$(zb_tui_prompt_default "$prompt_lbl (enter number or Job ID, 0 to cancel)" "0")" || return 1
    [[ "$sel" == "0" || -z "$sel" ]] && return 1
    if [[ "$sel" =~ ^[0-9]+$ ]] && (( 10#$sel >= 1 && 10#$sel <= ${#ids[@]} )); then
        ZB_PICKED_JOB="${ids[$((10#$sel - 1))]}"
        return 0
    fi
    if zb_valid_slug "$sel" && [[ -f "$(zb_job_file "$sel")" ]]; then
        ZB_PICKED_JOB="$sel"
        return 0
    fi
    zb_warn "Job not found: $sel"
    return 1
}

zb_tui_jobs_menu() {
    while true; do
        zb_load_settings || true
        zb_tui_header "JOBS & CRONTAB SCHEDULE"
        zb_job_print_summary_table
        zb_msg ""
        zb_msg "  1) Create new backup job (Quick 6-step wizard)"
        zb_msg "  2) Edit existing job (change schedule, retention, path, scope...)"
        zb_msg "  3) View full job details"
        zb_msg "  4) Enable / Disable job cron schedule"
        zb_msg "  5) Delete job configuration"
        zb_msg "  6) View & re-sync Zimbra crontab"
        zb_msg "  0) Back to main menu"
        zb_msg ""
        local choice=""
        read -r -p "Select [0-6]: " choice || return 0
        case "$(zb_trim "$choice")" in
            1) zb_tui_job_create || true ;;
            2)
                if zb_tui_pick_job_id "Select job to edit"; then
                    zb_tui_job_editor "$ZB_PICKED_JOB" || true
                else
                    zb_pause
                fi
                ;;
            3)
                if zb_tui_pick_job_id "Select job to view"; then
                    zb_job_print_detail "$ZB_PICKED_JOB" || true
                fi
                zb_pause
                ;;
            4)
                if zb_tui_pick_job_id "Select job to toggle"; then
                    if zb_job_load "$ZB_PICKED_JOB"; then
                        if [[ "$ENABLED" == "yes" ]]; then
                            ENABLED="no"
                        else
                            ENABLED="yes"
                        fi
                        if zb_job_save && zb_cron_sync; then
                            zb_info "Job '$JOB_ID' schedule enabled = $ENABLED"
                        fi
                    fi
                fi
                zb_pause
                ;;
            5)
                if zb_tui_pick_job_id "Select job to delete"; then
                    zb_cli_job delete "$ZB_PICKED_JOB" || true
                fi
                zb_pause
                ;;
            6)
                zb_cron_sync || true
                zb_msg "--- Managed crontab block for user '$ZB_ZIMBRA_USER' ---"
                zb_cron_print_managed || true
                zb_pause
                ;;
            0) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 6."
                zb_pause
                ;;
        esac
    done
}

# Interactive live Zimbra account picker for ad-hoc backup (Enter = list all, keyword filter, numbers/ranges, or direct email(s))
zb_tui_select_live_users() {
    ZB_PICKED_USERS_CSV=""
    zb_ensure_state_dirs || return 1

    local -a all_live=()
    if command -v zmprov >/dev/null 2>&1; then
        zb_info "Loading live Zimbra accounts..."
        local live_tmp="" dl_tmp="" filt_tmp=""
        live_tmp="$(mktemp "$ZB_RUN_DIR/.live_accs.XXXXXX" 2>/dev/null || printf '')"
        if [[ -n "$live_tmp" ]]; then
            if zb_list_active_accounts "$live_tmp" 2>/dev/null && [[ -s "$live_tmp" ]]; then
                dl_tmp="$(mktemp "$ZB_RUN_DIR/.live_dls.XXXXXX" 2>/dev/null || printf '')"
                if [[ -n "$dl_tmp" ]]; then
                    zmprov -l gadl </dev/null 2>/dev/null | tr -d '\r' | LC_ALL=C sort -u > "$dl_tmp" || true
                    if [[ -s "$dl_tmp" ]]; then
                        filt_tmp="$(mktemp "$ZB_RUN_DIR/.live_filt.XXXXXX" 2>/dev/null || printf '')"
                        if [[ -n "$filt_tmp" ]]; then
                            grep -Fvxf "$dl_tmp" "$live_tmp" > "$filt_tmp" 2>/dev/null || true
                            mv -f -- "$filt_tmp" "$live_tmp"
                        fi
                    fi
                    rm -f -- "$dl_tmp"
                fi
                local acc_line
                while IFS= read -r acc_line; do
                    [[ -n "$acc_line" ]] || continue
                    all_live+=("$acc_line")
                done < "$live_tmp"
            fi
            rm -f -- "$live_tmp"
        fi
    fi

    # Fallback to direct email prompt if LDAP listing returned empty
    if (( ${#all_live[@]} == 0 )); then
        local direct_in
        direct_in="$(zb_tui_prompt_default "Account email(s) (comma-separated, 0 to cancel)" "")"
        [[ -n "$direct_in" && "$direct_in" != "0" ]] || return 1
        ZB_PICKED_USERS_CSV="$direct_in"
        return 0
    fi

    zb_msg "Found ${#all_live[@]} live account(s) on Zimbra server."
    _zb_tui_pick_accounts_from_list "" "${all_live[@]}"
}

# Shared interactive account picker across a candidate email array ($1: snapshot dir for size labels, or "" for live list)
_zb_tui_pick_accounts_from_list() {
    local size_snap_dir="${1:-}"
    shift
    local -a candidates=("$@")
    ZB_PICKED_USERS_CSV=""
    (( ${#candidates[@]} > 0 )) || return 1

    while true; do
        local kw=""
        kw="$(zb_tui_prompt_default "Filter accounts by keyword/domain (Enter = list all, email(s), or '0' to cancel)" "")" || return 1
        if [[ "$kw" == "0" || "${kw,,}" == "q" ]]; then
            return 1
        fi

        # If user typed valid email(s) directly at the filter prompt, accept immediately
        if [[ "$kw" == *@* ]]; then
            local -a direct_toks=() direct_ok=()
            local d_tok all_direct_valid=1
            IFS=',' read -r -a direct_toks <<< "$kw"
            for d_tok in "${direct_toks[@]+"${direct_toks[@]}"}"; do
                d_tok="$(zb_trim "$d_tok")"
                [[ -n "$d_tok" ]] || continue
                if zb_valid_email "$d_tok"; then
                    direct_ok+=("$d_tok")
                else
                    all_direct_valid=0
                    break
                fi
            done
            if (( all_direct_valid == 1 && ${#direct_ok[@]} > 0 )); then
                local joined_d="" item_d
                for item_d in "${direct_ok[@]}"; do
                    joined_d="${joined_d:+${joined_d},}${item_d}"
                done
                ZB_PICKED_USERS_CSV="$joined_d"
                return 0
            fi
        fi

        local -a matched=()
        local u
        for u in "${candidates[@]}"; do
            if [[ -z "$kw" || "${u,,}" == *"${kw,,}"* ]]; then
                matched+=("$u")
            fi
        done

        if (( ${#matched[@]} == 0 )); then
            zb_warn "No accounts matched keyword '$kw'. Try another keyword or press Enter to list all."
            continue
        fi

        zb_msg "------------------------------------------------------------"
        local i=0
        while (( i < ${#matched[@]} )); do
            local mail="${matched[$i]}"
            if [[ -n "$size_snap_dir" ]]; then
                local sz_lbl=""
                if [[ -f "$size_snap_dir/mailboxes/${mail}.tgz" ]]; then
                    local b
                    b="$({ wc -c < "$size_snap_dir/mailboxes/${mail}.tgz" 2>/dev/null || printf '0'; } | awk '{print $1}')"
                    [[ "$b" =~ ^[0-9]+$ ]] || b=0
                    sz_lbl="($(zb_human_bytes "$b"))"
                elif [[ -f "$size_snap_dir/mailboxes/${mail}.empty" ]]; then
                    sz_lbl="(unchanged delta)"
                fi
                printf '  %4d) %-42s %s\n' "$((i + 1))" "$mail" "$sz_lbl"
            else
                printf '  %4d) %s\n' "$((i + 1))" "$mail"
            fi
            i=$((i + 1))
        done
        zb_msg "------------------------------------------------------------"
        if [[ -n "$kw" ]]; then
            zb_msg "Showing ${#matched[@]}/${#candidates[@]} account(s) matching '${kw}'."
        else
            zb_msg "Showing all ${#matched[@]} account(s)."
        fi

        local raw_sel=""
        raw_sel="$(zb_tui_prompt_default "Enter number(s) (e.g. 1,3,5 or 1-3), 'r' to re-filter, or email(s) (0 to cancel)" "0")" || return 1
        if [[ "$raw_sel" == "0" || -z "$raw_sel" ]]; then
            return 1
        fi
        if [[ "${raw_sel,,}" == "r" ]]; then
            continue
        fi

        local -a chosen=() toks=()
        local -A seen_pick=()
        local tok r_lo r_hi r_cur pick_em
        IFS=',' read -r -a toks <<< "$raw_sel"
        for tok in "${toks[@]+"${toks[@]}"}"; do
            tok="$(zb_trim "$tok")"
            [[ -n "$tok" ]] || continue
            if [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                r_lo="$((10#${BASH_REMATCH[1]}))"
                r_hi="$((10#${BASH_REMATCH[2]}))"
                if (( r_lo >= 1 && r_hi <= ${#matched[@]} && r_lo <= r_hi )); then
                    r_cur="$r_lo"
                    while (( r_cur <= r_hi )); do
                        pick_em="${matched[$((r_cur - 1))]}"
                        if [[ -z "${seen_pick[$pick_em]:-}" ]]; then
                            seen_pick["$pick_em"]=1
                            chosen+=("$pick_em")
                        fi
                        r_cur=$((r_cur + 1))
                    done
                else
                    zb_warn "Skipping out-of-range selection: $tok"
                fi
            elif [[ "$tok" =~ ^[0-9]+$ ]] && (( 10#$tok >= 1 && 10#$tok <= ${#matched[@]} )); then
                pick_em="${matched[$((10#$tok - 1))]}"
                if [[ -z "${seen_pick[$pick_em]:-}" ]]; then
                    seen_pick["$pick_em"]=1
                    chosen+=("$pick_em")
                fi
            elif zb_valid_email "$tok"; then
                if [[ -z "${seen_pick[$tok]:-}" ]]; then
                    seen_pick["$tok"]=1
                    chosen+=("$tok")
                fi
            else
                zb_warn "Skipping invalid entry: $tok"
            fi
        done

        if (( ${#chosen[@]} == 0 )); then
            zb_warn "No valid account selected."
            continue
        fi

        local joined="" c_item
        for c_item in "${chosen[@]}"; do
            joined="${joined:+${joined},}${c_item}"
        done
        ZB_PICKED_USERS_CSV="$joined"
        return 0
    done
}

zb_tui_run_backup_menu() {
    while true; do
        zb_load_settings || true
        zb_tui_header "RUN BACKUP NOW"
        zb_msg "  1) Run a configured Job now"
        zb_msg "  2) Force a new Full chain for an Incremental Job (--force-full)"
        zb_msg "  3) Ad-hoc Full backup for specific email account(s)"
        zb_msg "  0) Back to main menu"
        zb_msg ""
        local c=""
        read -r -p "Select [0-3]: " c || return 0
        case "$(zb_trim "$c")" in
            1)
                if zb_tui_pick_job_id "Select job to run now"; then
                    zb_run_job "$ZB_PICKED_JOB" || true
                fi
                zb_pause
                ;;
            2)
                if zb_tui_pick_job_id "Select Incremental job to force Full"; then
                    zb_run_job "$ZB_PICKED_JOB" --force-full || true
                fi
                zb_pause
                ;;
            3)
                local emails dir_override tip_dir adhoc_req_mount="$REQUIRE_MOUNTPOINT"
                if ! zb_tui_select_live_users; then
                    zb_pause
                    continue
                fi
                emails="$ZB_PICKED_USERS_CSV"
                if [[ -z "$emails" ]]; then
                    zb_warn "No accounts selected."
                    zb_pause
                    continue
                fi
                zb_info "Selected account(s): $emails"
                local path_ok=1
                while true; do
                    if ! dir_override="$(zb_tui_prompt_default "Backup storage directory (saved under <dir>/account)" "$DEFAULT_BACKUP_DIR")"; then
                        path_ok=0
                        break
                    fi
                    dir_override="$(zb_normalize_dir_input "$dir_override")"
                    if ! zb_valid_safe_path "$dir_override"; then
                        zb_warn "Invalid path '$dir_override'. Enter an absolute path (e.g. /home/backup or /backup)."
                        continue
                    fi
                    if ! zb_check_no_symlinks "$dir_override"; then
                        continue
                    fi
                    adhoc_req_mount="$REQUIRE_MOUNTPOINT"
                    if [[ "$adhoc_req_mount" == "yes" ]] && ! zb_has_mounted_base "$dir_override"; then
                        local allow_adhoc_local=""
                        allow_adhoc_local="$(zb_tui_prompt_yesno "   '$dir_override' is not a mounted disk/NFS. Allow local folder for this run?" "yes")" || { path_ok=0; break; }
                        if [[ "$allow_adhoc_local" == "yes" ]]; then
                            adhoc_req_mount="no"
                        fi
                    fi
                    if [[ ! -d "$dir_override" && "$adhoc_req_mount" == "no" ]]; then
                        local mk_adhoc=""
                        mk_adhoc="$(zb_tui_prompt_yesno "   Directory '$dir_override' does not exist. Create it now?" "yes")" || { path_ok=0; break; }
                        if [[ "$mk_adhoc" == "yes" ]]; then
                            mkdir -p -m 700 -- "$dir_override" 2>/dev/null || mkdir -p -- "$dir_override" 2>/dev/null || true
                            if [[ -d "$dir_override" && -w "$dir_override" ]]; then
                                chmod 700 "$dir_override" 2>/dev/null || true
                                zb_info "Created directory: $dir_override"
                            else
                                zb_warn "Run as root first: mkdir -p $dir_override && chown zimbra:zimbra $dir_override"
                            fi
                        fi
                    fi
                    break
                done
                if (( path_ok == 0 )); then
                    continue
                fi
                if zb_run_adhoc_users "$emails" "$dir_override" "$adhoc_req_mount"; then
                    tip_dir="${dir_override%/}"
                    [[ "${tip_dir##*/}" =~ ^[Aa]ccount$ ]] || tip_dir="${tip_dir}/account"
                    if [[ "$tip_dir" == "${DEFAULT_BACKUP_DIR%/}/account" || "$tip_dir" == "$DEFAULT_BACKUP_DIR" ]]; then
                        zb_info "Tip: Use Menu 3 -> 'Restore Account' to restore this account backup directly."
                    else
                        zb_info "Tip: Use Menu 4 (Restore from Disk -> $tip_dir) to restore this account backup."
                    fi
                fi
                zb_pause
                ;;
            0) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 3."
                zb_pause
                ;;
        esac
    done
}

# Interactive account picker within a backup snapshot (supports keyword search, numbers/ranges, or emails)
zb_tui_select_users_from_snapshot() {
    local snap_dir="$1"
    ZB_PICKED_USERS_CSV=""
    local acc_file="$snap_dir/accounts/active_accounts.txt"
    [[ -f "$acc_file" ]] || { zb_err "Snapshot does not contain accounts/active_accounts.txt"; return 1; }

    local -a snap_accs=()
    local u=""
    while IFS= read -r u; do
        u="$(zb_trim "$u")"
        [[ -n "$u" ]] && snap_accs+=("$u")
    done < "$acc_file"

    if (( ${#snap_accs[@]} == 0 )); then
        zb_warn "Snapshot contains no accounts in active_accounts.txt."
        return 1
    fi

    zb_msg "Found ${#snap_accs[@]} account(s) in snapshot."
    _zb_tui_pick_accounts_from_list "$snap_dir" "${snap_accs[@]}"
}

# Run interactive restore steps (Scope Full/Account/Domain -> Components -> Mode -> Dry-Run/Live) on a selected snapshot
_zb_tui_restore_snapshot_wizard() {
    local chosen_snap="$1"
    local custom_dir="${2:-}"
    local filter_job="${3:-}"

    local -a restore_args=(--from "$chosen_snap")
    [[ -n "$custom_dir" ]] && restore_args+=(--dir "$custom_dir")
    [[ -n "$filter_job" ]] && restore_args+=(--job "$filter_job")

    local single_user_selected=0
    local snap_acc_cnt=0 sole_snap_acc=""
    if [[ -f "$chosen_snap/accounts/active_accounts.txt" ]]; then
        snap_acc_cnt="$(awk 'NF { c++ } END { print c+0 }' "$chosen_snap/accounts/active_accounts.txt" 2>/dev/null || printf '0')"
        [[ "$snap_acc_cnt" =~ ^[0-9]+$ ]] || snap_acc_cnt=0
        if (( snap_acc_cnt == 1 )); then
            sole_snap_acc="$(awk 'NF { print $1; exit }' "$chosen_snap/accounts/active_accounts.txt" 2>/dev/null || printf '')"
            sole_snap_acc="$(zb_trim "$sole_snap_acc")"
        fi
    fi

    if (( snap_acc_cnt == 1 )) && [[ -n "$sole_snap_acc" ]]; then
        zb_msg ""
        zb_msg "Step 2 - Restore Account (single-account snapshot):"
        zb_msg "  Selected Account : $sole_snap_acc"
        restore_args+=(--users "$sole_snap_acc")
        single_user_selected=1
    else
        zb_msg ""
        zb_msg "Step 2 - Restore Scope ($snap_acc_cnt account(s) in snapshot):"
        zb_msg "  1) Restore Full       (all domains, accounts, DLs, aliases, signatures, mailboxes)"
        zb_msg "  2) Restore Account(s) (choose 1 or more specific accounts to restore)"
        zb_msg "  3) Restore Domain(s)  (all accounts matching domain(s))"
        zb_msg "  0) Cancel"
        local sc_c=""
        while true; do
            sc_c="$(zb_tui_prompt_default "Select scope (0-3)" "2")" || return 0
            sc_c="$(zb_trim "$sc_c")"
            case "$sc_c" in
                1)
                    restore_args+=(--all)
                    break
                    ;;
                2)
                    zb_tui_select_users_from_snapshot "$chosen_snap" || { zb_pause; return 0; }
                    restore_args+=(--users "$ZB_PICKED_USERS_CSV")
                    [[ "$ZB_PICKED_USERS_CSV" != *,* ]] && single_user_selected=1
                    break
                    ;;
                3)
                    if [[ -f "$chosen_snap/domains/domains.txt" ]]; then
                        zb_msg "Domains in snapshot: $(tr '\n' ' ' < "$chosen_snap/domains/domains.txt")"
                    fi
                    local dom_csv=""
                    dom_csv="$(zb_tui_prompt_default "Enter domain(s) to restore (comma-separated, 0 to cancel)" "")" || return 0
                    dom_csv="$(zb_trim "$dom_csv")"
                    [[ "$dom_csv" == "0" ]] && return 0
                    if [[ -z "$dom_csv" ]]; then
                        zb_warn "No domain entered."
                        continue
                    fi
                    restore_args+=(--domain "$dom_csv")
                    break
                    ;;
                0)
                    return 0
                    ;;
                *)
                    zb_warn "Invalid scope selection '$sc_c'. Enter 0-3."
                    ;;
            esac
        done
    fi

    local target_u=""
    if (( single_user_selected == 1 )); then
        local redirect_yn=""
        redirect_yn="$(zb_tui_prompt_yesno "Restore into a DIFFERENT destination email account?" "no")" || return 0
        if [[ "$redirect_yn" == "yes" ]]; then
            while true; do
                target_u="$(zb_tui_prompt_default "Destination email address (0 to cancel)" "")" || return 0
                if [[ "$target_u" == "0" ]]; then
                    zb_info "Restore canceled."
                    return 0
                fi
                if [[ -n "$target_u" ]] && zb_valid_email "$target_u"; then
                    restore_args+=(--target-user "$target_u")
                    break
                fi
                zb_warn "Invalid email address '${target_u}'. Enter a valid destination email or '0' to cancel."
            done
        fi
    fi

    zb_msg ""
    zb_msg "Step 3 - Components & Conflict Handling:"
    zb_msg "  1) Both LDAP account settings + Mailbox data (default)"
    zb_msg "  2) Mailbox data only (.tgz emails, contacts, calendar)"
    zb_msg "  3) LDAP settings only (password hash, quota, aliases, signatures, filters)"
    local comp_c="" only_part="all"
    comp_c="$(zb_tui_prompt_default "Select components (1-3)" "1")" || return 0
    [[ "$comp_c" == "2" ]] && only_part="mailbox"
    [[ "$comp_c" == "3" ]] && only_part="ldap"
    restore_args+=(--only "$only_part")

    if [[ "$only_part" != "ldap" ]]; then
        zb_msg ""
        zb_msg "Mailbox Conflict Mode:"
        zb_msg "  1) skip      - Keep existing emails, import missing items only (safe, recommended)"
        zb_msg "  2) subfolder - Import into a separate folder /Restore_<timestamp> (no overwrite)"
        zb_msg "  3) modify    - Update existing items & add missing items"
        zb_msg "  4) reset     - WIPE current mailbox and replace with backup (!)"
        local m_c="" mode_val="skip"
        m_c="$(zb_tui_prompt_default "Select mode (1-4)" "1")" || return 0
        case "$m_c" in
            2)
                mode_val="subfolder"
                local sf sf_def
                sf_def="Restore_$(date +%Y%m%d_%H%M)"
                while true; do
                    sf="$(zb_tui_prompt_default "Subfolder name" "$sf_def")" || return 0
                    sf="${sf#/}"
                    if zb_valid_subfolder_name "$sf"; then
                        break
                    fi
                    zb_warn "Invalid subfolder name '$sf' (allowed: letters, digits, '.', '_', '-', '/'; no '..' or spaces)."
                done
                restore_args+=(--subfolder-name "$sf")
                ;;
            3) mode_val="modify" ;;
            4) mode_val="reset" ;;
            *) mode_val="skip" ;;
        esac
        restore_args+=(--mode "$mode_val")

        local allow_activation="" create_missing=""
        allow_activation="$(zb_tui_prompt_yesno "Allow temporary activation of inactive destination accounts?" "no")" || return 0
        if [[ "$allow_activation" == "yes" ]]; then restore_args+=(--allow-activation); fi
        if [[ "$only_part" == "mailbox" ]]; then
            create_missing="$(zb_tui_prompt_yesno "Create missing destination accounts and domains?" "no")" || return 0
            if [[ "$create_missing" == "yes" ]]; then restore_args+=(--create-missing); fi
        fi
    fi

    zb_msg ""
    local dry_yn=""
    dry_yn="$(zb_tui_prompt_yesno "Step 4 - Preview with Dry-Run first (no changes made)?" "no")" || return 0
    if [[ "$dry_yn" == "yes" ]]; then
        zb_run_restore "${restore_args[@]}" --dry-run || { zb_pause; return 1; }
        local go_live=""
        go_live="$(zb_tui_prompt_yesno "Proceed with LIVE restore now?" "no")" || return 0
        [[ "$go_live" == "yes" ]] || { zb_pause; return 0; }
    fi

    zb_run_restore "${restore_args[@]}" || true
    zb_pause
}

zb_tui_restore_from_catalog() {
    local custom_dir="${1:-}"
    local filter_job="${2:-}"

    while true; do
        zb_msg ""
        zb_print_backup_catalog "$custom_dir" "$filter_job" || { zb_pause; return 1; }
        if (( ${#ZB_CAT_PATHS[@]} == 0 )); then
            zb_pause
            return 0
        fi

        local def_sel="0"
        (( ${#ZB_CAT_PATHS[@]} == 1 )) && def_sel="1"

        zb_msg ""
        local sel=""
        sel="$(zb_tui_prompt_default "Step 1 - Select backup number [NO.] to restore (0 to cancel)" "$def_sel")" || return 0
        sel="$(zb_trim "$sel")"
        [[ "$sel" == "0" || -z "$sel" ]] && return 0

        if ! zb_resolve_backup_selector "$sel" "$custom_dir" "$filter_job"; then
            zb_pause
            continue
        fi
        _zb_tui_restore_snapshot_wizard "$ZB_SELECTED_DIR" "$custom_dir" "$filter_job" || true
        return 0
    done
}

zb_tui_restore_job_wizard() {
    while true; do
        zb_load_settings || true
        zb_tui_header "RESTORE FROM BACKUP JOB / ACCOUNT"

        local -a job_ids=()
        local jid
        while IFS= read -r jid; do
            [[ -n "$jid" ]] || continue
            job_ids+=("$jid")
        done < <(zb_job_list_ids 2>/dev/null || true)

        local acct_dir="${DEFAULT_BACKUP_DIR:-/home/backup}"
        acct_dir="${acct_dir%/}"
        case "${acct_dir##*/}" in
            account|Account|ACCOUNT) ;;
            *) acct_dir="${acct_dir}/account" ;;
        esac

        # Pure-Bash snapshot counter (never invokes external 'find' and never fails under pipefail
        # even if /home/backup/account or a nested subfolder has restricted permissions).
        local acct_cnt=0 acct_unreadable=0
        if [[ -d "$acct_dir" && ! -L "$acct_dir" ]]; then
            if [[ ! -r "$acct_dir" || ! -x "$acct_dir" ]]; then
                acct_unreadable=1
            else
                local _had_ng=0 _ap _ac
                shopt -q nullglob && _had_ng=1
                shopt -s nullglob
                if [[ -f "$acct_dir/manifest" || -f "$acct_dir/accounts/active_accounts.txt" ]]; then
                    acct_cnt=1
                else
                    for _ap in "$acct_dir"/*; do
                        [[ -d "$_ap" && ! -L "$_ap" && "${_ap##*/}" != .pending.* ]] || continue
                        if [[ -f "$_ap/manifest" || -f "$_ap/accounts/active_accounts.txt" ]]; then
                            acct_cnt=$((acct_cnt + 1))
                        elif [[ -r "$_ap" && -x "$_ap" ]]; then
                            for _ac in "$_ap"/*; do
                                [[ -d "$_ac" && ! -L "$_ac" && "${_ac##*/}" != .pending.* ]] || continue
                                if [[ -f "$_ac/manifest" || -f "$_ac/accounts/active_accounts.txt" ]]; then
                                    acct_cnt=$((acct_cnt + 1))
                                fi
                            done
                        fi
                    done
                fi
                (( _had_ng == 1 )) || shopt -u nullglob
            fi
        fi

        if (( ${#job_ids[@]} == 0 && acct_cnt == 0 && acct_unreadable == 0 )); then
            zb_warn "No backup jobs or ad-hoc account backups found yet. Create a job in Menu 1, run Menu 2 -> 3, or use Menu 4 (Restore from Disk)."
            zb_msg ""
            zb_msg "   r) Refresh / re-scan backup sources"
            zb_msg "   0) Back to main menu"
            zb_msg ""
            local empty_act=""
            read -r -p "Select [r/0] [0]: " empty_act || return 0
            case "$(zb_trim "$empty_act")" in
                r|R|1) continue ;;
                0|""|q|Q) return 0 ;;
                *)
                    zb_warn "Invalid selection: $empty_act"
                    zb_pause
                    continue
                    ;;
            esac
        fi

        local acct_choice_num=$(( ${#job_ids[@]} + 1 ))
        zb_msg "Select Restore Source:"
        local idx=0
        while (( idx < ${#job_ids[@]} )); do
            (
                if zb_job_load "${job_ids[$idx]}" >/dev/null 2>&1; then
                    printf '  %2d) %-20s [%-14s | %s]\n' "$((idx + 1))" "$JOB_ID" "$BACKUP_TYPE" "$(zb_job_storage_root)"
                fi
            ) || true
            idx=$((idx + 1))
        done
        if (( acct_unreadable == 1 )); then
            printf '  %2d) %-20s [%-14s | %s (permission denied)]\n' "$acct_choice_num" "Restore Account" "account" "$acct_dir"
        else
            printf '  %2d) %-20s [%-14s | %s (%d snapshot(s))]\n' "$acct_choice_num" "Restore Account" "account" "$acct_dir" "$acct_cnt"
        fi
        if (( ${#job_ids[@]} > 1 )); then
            zb_msg "   a) All configured backup jobs"
        fi
        zb_msg "   0) Back to main menu"
        zb_msg ""

        local def_pick="1"
        if (( ${#job_ids[@]} > 1 )); then
            def_pick="a"
        fi
        local jpick filter_job="" pick_acct=0
        jpick="$(zb_tui_prompt_default "Select source to restore from" "$def_pick")" || return 0
        jpick="$(zb_trim "$jpick")"
        case "$jpick" in
            0)
                return 0
                ;;
            "")
                continue
                ;;
            u|U|account|ACCOUNT|user|USER|users|USERS)
                pick_acct=1
                ;;
            a|A|all|ALL)
                if (( ${#job_ids[@]} == 0 )); then
                    zb_warn "No configured backup jobs found."
                    zb_pause
                    continue
                fi
                filter_job=""
                ;;
            *)
                if [[ "$jpick" =~ ^[0-9]+$ ]] && (( 10#$jpick == acct_choice_num )); then
                    pick_acct=1
                elif [[ "$jpick" =~ ^[0-9]+$ ]] && (( 10#$jpick >= 1 && 10#$jpick <= ${#job_ids[@]} )); then
                    filter_job="${job_ids[$((10#$jpick - 1))]}"
                elif zb_valid_slug "$jpick" && [[ -f "$(zb_job_file "$jpick")" ]]; then
                    filter_job="$jpick"
                else
                    zb_warn "Invalid selection: $jpick"
                    zb_pause
                    continue
                fi
                ;;
        esac

        if (( pick_acct == 1 )); then
            if [[ ! -d "$acct_dir" || -L "$acct_dir" ]]; then
                zb_warn "No account backups found in '$acct_dir' yet (run Menu 2 -> Option 3 first)."
                zb_pause
                continue
            fi
            if (( acct_unreadable == 1 )); then
                zb_warn "Cannot read '$acct_dir' as user '$(id -un 2>/dev/null || printf zimbra)'."
                zb_warn "Run as root: chown -R ${ZB_ZIMBRA_USER}:${ZB_ZIMBRA_USER} $acct_dir"
                zb_pause
                continue
            fi
            zb_tui_restore_from_catalog "$acct_dir" "" || true
            continue
        fi

        zb_tui_restore_from_catalog "" "$filter_job" || true
    done
}

zb_tui_restore_custom_wizard() {
    while true; do
        zb_load_settings || true
        local def_dir="${CUSTOM_RESTORE_DIR:-${DEFAULT_BACKUP_DIR:-/home/backup}}"
        zb_tui_header "RESTORE FROM DISK (SELECT DIRECTORY)"
        zb_msg "  Scans any local/mounted directory (NAS, USB, full, incremental, account, legacy)"
        zb_msg "  Suggested Path : $def_dir"
        zb_msg "------------------------------------------------------------"

        local picked_dir=""
        picked_dir="$(zb_tui_prompt_default "Enter backup directory path to restore from (0 to back)" "$def_dir")" || return 0
        picked_dir="$(zb_trim "$picked_dir")"
        if [[ "$picked_dir" == "0" || "${picked_dir,,}" == "q" ]]; then
            return 0
        fi
        picked_dir="$(zb_normalize_dir_input "$picked_dir")"
        if [[ -z "$picked_dir" ]] || ! zb_valid_safe_path "$picked_dir"; then
            zb_err "Invalid directory path: $picked_dir" || true
            zb_pause
            continue
        fi
        if [[ -L "$picked_dir" || ! -d "$picked_dir" ]]; then
            zb_warn "Directory does not exist (or is a symlink): $picked_dir"
            zb_pause
            continue
        fi
        if [[ ! -r "$picked_dir" || ! -x "$picked_dir" ]]; then
            zb_warn "Cannot read '$picked_dir' as user '$(id -un 2>/dev/null || printf zimbra)'."
            zb_warn "Run as root: chown -R ${ZB_ZIMBRA_USER}:${ZB_ZIMBRA_USER} $picked_dir"
            zb_pause
            continue
        fi

        zb_tui_restore_from_catalog "$picked_dir" "" || true
    done
}

zb_tui_restore_ftp_wizard() (
    ZB_WIZ_STAGE_DIR=""
    ZB_WIZ_KEEP_LOCAL="no"
    local _ftp_prompt_eof=0

    _zb_ftp_wiz_cleanup() {
        local rc=$?
        trap - EXIT INT TERM HUP
        _zb_ftp_cleanup_ctx 2>/dev/null || true
        if [[ -n "${ZB_FTP_ACTIVE_PENDING_STAGE:-}" && -d "$ZB_FTP_ACTIVE_PENDING_STAGE" && ! -L "$ZB_FTP_ACTIVE_PENDING_STAGE" ]]; then
            rm -rf -- "$ZB_FTP_ACTIVE_PENDING_STAGE" 2>/dev/null || true
            ZB_FTP_ACTIVE_PENDING_STAGE=""
        fi
        if [[ "${ZB_WIZ_KEEP_LOCAL:-no}" != "yes" && -n "${ZB_WIZ_STAGE_DIR:-}" && -d "$ZB_WIZ_STAGE_DIR" && ! -L "$ZB_WIZ_STAGE_DIR" ]]; then
            rm -rf -- "$ZB_WIZ_STAGE_DIR" 2>/dev/null || true
        fi
        return "$rc"
    }
    trap '_zb_ftp_wiz_cleanup' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    _zb_ftp_wiz_release_stage() {
        if [[ "${ZB_WIZ_KEEP_LOCAL:-no}" != "yes" && -n "${ZB_WIZ_STAGE_DIR:-}" && -d "$ZB_WIZ_STAGE_DIR" && ! -L "$ZB_WIZ_STAGE_DIR" ]]; then
            rm -rf -- "$ZB_WIZ_STAGE_DIR" 2>/dev/null || true
        fi
        ZB_WIZ_STAGE_DIR=""
        ZB_WIZ_KEEP_LOCAL="no"
    }

    local f_proto="ftp" f_host="" f_port="21" f_user="" f_pass="" f_rdir="/" f_ssl="no"

    _zb_tui_prompt_ftp_conn_fields() {
        _ftp_prompt_eof=0
        zb_msg ""
        zb_msg "Step 1 - Connect to FTP / SFTP Server:"
        zb_msg "Remote Protocol:"
        zb_msg "  1) ftp  - Standard FTP / FTPS (default port 21)"
        zb_msg "  2) sftp - SSH File Transfer Protocol (default port 22)"
        local def_psel="1"
        [[ "$f_proto" == "sftp" ]] && def_psel="2"
        local p_sel=""
        p_sel="$(zb_tui_prompt_default "Select protocol [1-2]" "$def_psel")" || { _ftp_prompt_eof=1; return 1; }
        if [[ "$p_sel" == "2" || "${p_sel,,}" == "sftp" ]]; then
            f_proto="sftp"
            [[ "$f_port" == "21" || -z "$f_port" ]] && f_port="22"
        else
            f_proto="ftp"
            [[ "$f_port" == "22" || -z "$f_port" ]] && f_port="21"
        fi
        while true; do
            f_host="$(zb_tui_prompt_default "Remote Server Hostname or IP (0 to cancel)" "$f_host")" || { _ftp_prompt_eof=1; return 1; }
            f_host="$(zb_trim "$f_host")"
            [[ "$f_host" == "0" ]] && return 1
            if [[ -n "$f_host" && "$f_host" =~ ^[A-Za-z0-9.-]+$ ]]; then
                break
            fi
            zb_warn "Invalid hostname or IP."
            f_host=""
        done
        while true; do
            f_port="$(zb_tui_prompt_default "Port (1-65535)" "$f_port")" || { _ftp_prompt_eof=1; return 1; }
            f_port="$(zb_trim "$f_port")"
            if [[ "$f_port" =~ ^[0-9]{1,5}$ ]] && (( 10#$f_port >= 1 && 10#$f_port <= 65535 )); then
                break
            fi
            zb_warn "Invalid port '$f_port'. Enter an integer between 1 and 65535."
            f_port="$([[ "$f_proto" == "sftp" ]] && printf '22' || printf '21')"
        done
        while true; do
            f_user="$(zb_tui_prompt_default "FTP / SFTP Username (0 to cancel)" "$f_user")" || { _ftp_prompt_eof=1; return 1; }
            f_user="$(zb_trim "$f_user")"
            [[ "$f_user" == "0" ]] && return 1
            [[ -n "$f_user" ]] && break
            zb_warn "Username cannot be empty."
        done
        local pw_prompt="FTP / SFTP Password: "
        [[ -n "$f_pass" ]] && pw_prompt="FTP / SFTP Password (press Enter to keep existing): "
        local pw_in=""
        if [[ -t 0 ]]; then
            IFS= read -r -s -p "$pw_prompt" pw_in || { _ftp_prompt_eof=1; return 1; }
            printf '\n'
        else
            IFS= read -r pw_in || { _ftp_prompt_eof=1; return 1; }
        fi
        pw_in="${pw_in//$ZB_CR/}"
        [[ -n "$pw_in" ]] && f_pass="$pw_in"
        if [[ "$f_proto" == "ftp" ]]; then
            f_ssl="$(zb_tui_prompt_yesno "Require FTPS SSL encryption on port 21?" "${f_ssl:-no}")" || { _ftp_prompt_eof=1; return 1; }
        else
            f_ssl="no"
        fi
        return 0
    }

    while true; do
        zb_load_settings || true
        zb_tui_header "RESTORE FROM FTP / SFTP"

        local -a src_labels=() src_protos=() src_hosts=() src_ports=() src_users=() src_passes=() src_rdirs=() src_ssls=()
        if [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]]; then
            local g_proto="${FTP_PROTOCOL:-ftp}" g_port="${FTP_PORT:-21}"
            [[ "$g_proto" == "sftp" && "$g_port" == "21" ]] && g_port="22"
            src_labels+=("Global FTP [${g_proto}://${FTP_HOST}:${g_port} -> ${FTP_REMOTE_DIR:-/}]")
            src_protos+=("$g_proto")
            src_hosts+=("$FTP_HOST")
            src_ports+=("$g_port")
            src_users+=("$FTP_USER")
            src_passes+=("${FTP_PASSWORD:-}")
            src_rdirs+=("${FTP_REMOTE_DIR:-/}")
            src_ssls+=("${FTP_SSL:-no}")
        fi

        local jid=""
        while IFS= read -r jid; do
            [[ -n "$jid" ]] || continue
            zb_job_load "$jid" >/dev/null 2>&1 || continue
            if [[ -n "${FTP_HOST:-}" && -n "${FTP_USER:-}" ]]; then
                local j_proto="${FTP_PROTOCOL:-ftp}" j_port="${FTP_PORT:-21}"
                [[ "$j_proto" == "sftp" && "$j_port" == "21" ]] && j_port="22"
                src_labels+=("Job '${jid}' [${j_proto}://${FTP_HOST}:${j_port} -> ${FTP_REMOTE_DIR:-/}]")
                src_protos+=("$j_proto")
                src_hosts+=("$FTP_HOST")
                src_ports+=("$j_port")
                src_users+=("$FTP_USER")
                src_passes+=("${FTP_PASSWORD:-}")
                src_rdirs+=("${FTP_REMOTE_DIR:-/}")
                src_ssls+=("${FTP_SSL:-no}")
            fi
        done < <(zb_job_list_ids 2>/dev/null || true)

        f_proto="ftp"; f_host=""; f_port="21"; f_user=""; f_pass=""; f_rdir="/"; f_ssl="no"
        local manual_idx=$(( ${#src_labels[@]} + 1 ))
        local edit_conn=0

        if (( ${#src_labels[@]} > 0 )); then
            zb_msg "Select FTP / SFTP Connection:"
            local i=0
            while (( i < ${#src_labels[@]} )); do
                printf '  %2d) %s\n' "$((i + 1))" "${src_labels[$i]}"
                i=$((i + 1))
            done
            printf '  %2d) Enter FTP / SFTP server manually\n' "$manual_idx"
            zb_msg "   0) Back to main menu"
            zb_msg ""
            local fpick=""
            fpick="$(zb_tui_prompt_default "Select connection" "1")" || return 0
            fpick="$(zb_trim "$fpick")"
            if [[ "$fpick" == "0" || "${fpick,,}" == "q" ]]; then
                return 0
            elif [[ -z "$fpick" ]]; then
                continue
            elif [[ "$fpick" =~ ^[0-9]+$ ]] && (( 10#$fpick >= 1 && 10#$fpick <= ${#src_labels[@]} )); then
                local s_i=$((10#$fpick - 1))
                f_proto="${src_protos[$s_i]}"
                f_host="${src_hosts[$s_i]}"
                f_port="${src_ports[$s_i]}"
                f_user="${src_users[$s_i]}"
                f_pass="${src_passes[$s_i]}"
                f_rdir="${src_rdirs[$s_i]}"
                f_ssl="${src_ssls[$s_i]}"
            elif [[ "$fpick" =~ ^[0-9]+$ ]] && (( 10#$fpick == manual_idx )); then
                edit_conn=1
                f_rdir="/"
            else
                zb_warn "Invalid selection: $fpick"
                zb_pause
                continue
            fi
        else
            zb_msg "  (No saved FTP/SFTP connection configured in Global Settings or Jobs)"
            zb_msg "  1) Enter FTP / SFTP server manually"
            zb_msg "  0) Back to main menu"
            zb_msg ""
            local mpick=""
            mpick="$(zb_tui_prompt_default "Select option" "1")" || return 0
            mpick="$(zb_trim "$mpick")"
            if [[ "$mpick" == "0" || "${mpick,,}" == "q" ]]; then
                return 0
            elif [[ "$mpick" == "1" ]]; then
                edit_conn=1
                f_rdir="/"
            else
                zb_warn "Invalid selection: $mpick"
                zb_pause
                continue
            fi
        fi

        local conn_canceled=0 prev_good_rdir="/"
        while true; do
            if (( edit_conn == 1 )) || [[ -z "$f_host" ]]; then
                if ! _zb_tui_prompt_ftp_conn_fields; then
                    (( _ftp_prompt_eof == 1 )) && return 0
                    conn_canceled=1
                    break
                fi
                edit_conn=0
            fi

            zb_msg ""
            zb_info "Connecting to ${f_proto}://${f_host}:${f_port}${f_rdir} (user: ${f_user})..."
            if ! zb_ftp_browse_dir "$f_proto" "$f_host" "$f_port" "$f_user" "$f_pass" "$f_rdir" "$f_ssl"; then
                if [[ "$f_proto" == "ftp" && "$f_ssl" == "yes" ]]; then
                    zb_warn "Hint: If the FTP server does not support TLS/SSL (e.g. curl error 64 / SSL failure), select option 1 and set FTPS SSL to 'no'."
                fi
                if [[ "${ZB_FTP_LAST_ERR:-}" == "cwd_denied" && "$f_proto" == "ftp" && "$f_rdir" != "/" ]]; then
                    zb_warn "Hint: On FTP servers, '/' is already the FTP user's root folder (do not enter Linux OS paths like /home/backup). Switch to '/' via option 2 or use SFTP (port 22)."
                fi
                local retry_act=""
                while true; do
                    zb_msg ""
                    zb_msg "Connection Options:"
                    zb_msg "  1) Edit connection / credentials / SSL and retry"
                    zb_msg "  2) Browse from FTP root '/' (or change remote path)"
                    zb_msg "  3) Back to FTP / SFTP connection selection"
                    zb_msg "  0) Back to main menu"
                    local retry_opt=""
                    retry_opt="$(zb_tui_prompt_default "Select [0-3]" "1")" || return 0
                    case "$(zb_trim "$retry_opt")" in
                        1) retry_act="edit"; break ;;
                        2) retry_act="rdir"; break ;;
                        3) retry_act="conn"; break ;;
                        0|q) return 0 ;;
                        *)
                            zb_warn "Invalid selection: $retry_opt"
                            ;;
                    esac
                done
                if [[ "$retry_act" == "edit" ]]; then
                    edit_conn=1
                    continue
                elif [[ "$retry_act" == "rdir" ]]; then
                    f_rdir="$(zb_tui_prompt_default "Remote directory path on server" "${prev_good_rdir:-/}")" || return 0
                    continue
                else
                    conn_canceled=1
                    break
                fi
            fi

            prev_good_rdir="$f_rdir"

            # Step 2: Select / Browse Folder on FTP Server after connecting (reuses cached listing on invalid input)
            local step2_action=""
            while true; do
                zb_msg ""
                zb_msg "------------------------------------------------------------"
                zb_msg "Step 2 - Select Folder on Remote FTP/SFTP Server"
                zb_msg "  Connected  : ${f_proto}://${f_host}:${f_port} (User: ${f_user})"
                zb_msg "  Remote Dir : ${f_rdir}"
                zb_msg "------------------------------------------------------------"
                if (( ${#ZB_FTP_BROWSE_DIRS[@]} == 0 && ${#ZB_FTP_BROWSE_FILES[@]} == 0 )); then
                    zb_warn "Directory '${f_rdir}' on server is empty (0 subfolders, 0 files)."
                else
                    if (( ${#ZB_FTP_BROWSE_DIRS[@]} > 0 )); then
                        zb_msg "  Subfolders in '${f_rdir}':"
                        local bd_i=0
                        while (( bd_i < ${#ZB_FTP_BROWSE_DIRS[@]} )); do
                            printf '    %2d) %s\n' "$((bd_i + 1))" "${ZB_FTP_BROWSE_DIRS[$bd_i]}"
                            bd_i=$((bd_i + 1))
                        done
                    fi
                    if (( ${#ZB_FTP_BROWSE_FILES[@]} > 0 )); then
                        zb_msg "  Files directly in '${f_rdir}' (${#ZB_FTP_BROWSE_FILES[@]}):"
                        local bf_i=0 bf_lim="${#ZB_FTP_BROWSE_FILES[@]}"
                        (( bf_lim > 15 )) && bf_lim=15
                        while (( bf_i < bf_lim )); do
                            printf '    - %s\n' "${ZB_FTP_BROWSE_FILES[$bf_i]}"
                            bf_i=$((bf_i + 1))
                        done
                        (( ${#ZB_FTP_BROWSE_FILES[@]} > 15 )) && zb_msg "    ... and $(( ${#ZB_FTP_BROWSE_FILES[@]} - 15 )) more file(s)."
                    fi
                fi
                zb_msg "------------------------------------------------------------"
                if (( ${#ZB_FTP_BROWSE_DIRS[@]} > 0 )); then
                    zb_msg "   1-${#ZB_FTP_BROWSE_DIRS[@]}) Open subfolder above (browse deeper on FTP)"
                fi
                zb_msg "     s) Scan THIS folder (${f_rdir}) and show backup details"
                zb_msg "     p) Type a remote folder path manually on FTP server"
                if [[ "$f_rdir" != "/" ]]; then
                    zb_msg "     u) Go up to parent directory"
                fi
                zb_msg "     0) Back to FTP / SFTP connection selection"
                zb_msg ""

                local bpick=""
                bpick="$(zb_tui_prompt_default "Select remote folder or action" "s")" || return 0
                bpick="$(zb_trim "$bpick")"
                if [[ "$bpick" == "0" || "${bpick,,}" == "q" ]]; then
                    conn_canceled=1
                    step2_action="cancel"
                    break
                elif [[ "${bpick,,}" == "p" ]]; then
                    local man_rdir=""
                    man_rdir="$(zb_tui_prompt_default "Remote directory path on FTP/SFTP server" "$f_rdir")" || return 0
                    man_rdir="$(zb_trim "$man_rdir")"
                    [[ -n "$man_rdir" ]] && f_rdir="$man_rdir"
                    step2_action="browse"
                    break
                elif [[ "${bpick,,}" == "u" && "$f_rdir" != "/" ]]; then
                    local up_d="${f_rdir%/}"
                    up_d="${up_d%/*}"
                    f_rdir="${up_d:-/}"
                    step2_action="browse"
                    break
                elif [[ "$bpick" =~ ^[0-9]+$ ]] && (( 10#$bpick >= 1 && 10#$bpick <= ${#ZB_FTP_BROWSE_DIRS[@]} )); then
                    f_rdir="${ZB_FTP_BROWSE_DIRS[$((10#$bpick - 1))]}"
                    f_rdir="${f_rdir%/}"
                    [[ -n "$f_rdir" ]] || f_rdir="/"
                    step2_action="browse"
                    break
                elif [[ "${bpick,,}" == "s" ]]; then
                    # Step 3: Scan selected FTP folder & display backup catalog / file details
                    zb_msg ""
                    zb_info "Scanning backups inside remote folder '${f_rdir}'..."
                    if ! zb_ftp_discover_backups "$f_proto" "$f_host" "$f_port" "$f_user" "$f_pass" "$f_rdir" "$f_ssl"; then
                        zb_pause
                        continue
                    fi
                    if (( ${#ZB_FTP_URLS[@]} == 0 )); then
                        zb_warn "No restorable Zimbra backups (.tar/.tar.gz, unpacked snapshot, or *@*.tgz files) found under '${f_rdir}'."
                        zb_pause
                        continue
                    fi
                    step2_action="scan_ok"
                    break
                else
                    zb_warn "Invalid selection: $bpick"
                    zb_pause
                    continue
                fi
            done
            [[ "$step2_action" == "cancel" ]] && break
            [[ "$step2_action" == "browse" ]] && continue

            local back_to_browse=0
            while true; do
                zb_msg ""
                zb_msg "Step 3 - Discovered Backups in '${f_rdir}':"
                zb_ftp_print_catalog || { zb_pause; break; }
                local r_def="0"
                (( ${#ZB_FTP_URLS[@]} == 1 )) && r_def="1"

                zb_msg ""
                zb_msg "  (Enter [NO.] to download & restore, 'b' = choose another FTP folder, '0' = disconnect)"
                local rpick=""
                rpick="$(zb_tui_prompt_default "Select backup number [NO.] to restore" "$r_def")" || return 0
                rpick="$(zb_trim "$rpick")"
                [[ "$rpick" == "0" || "${rpick,,}" == "q" || -z "$rpick" ]] && break
                if [[ "${rpick,,}" == "b" || "${rpick,,}" == "p" || "${rpick,,}" == "d" ]]; then
                    back_to_browse=1
                    break
                fi
                if [[ ! "$rpick" =~ ^[0-9]+$ ]] || (( 10#$rpick < 1 || 10#$rpick > ${#ZB_FTP_URLS[@]} )); then
                    zb_warn "Invalid selection: $rpick"
                    zb_pause
                    continue
                fi
                local sel_idx=$((10#$rpick - 1))

                if ! zb_ftp_resolve_remote_chain "$sel_idx" "$f_proto" "$f_host" "$f_port" "$f_user" "$f_pass" "$f_rdir" "$f_ssl"; then
                    zb_pause
                    continue
                fi

                zb_msg ""
                zb_msg "------------------------------------------------------------"
                zb_msg "Step 4 - Select Local Download Folder on THIS Server ($(zb_host_label))"
                zb_msg "  Selected Remote    : ${#ZB_FTP_RESOLVED_URLS[@]} item(s): ${ZB_FTP_RESOLVED_NAMES[*]:-}"
                if (( ZB_FTP_RESOLVED_BYTES > 0 )); then
                    zb_msg "  Estimated Size     : $(zb_human_bytes "$ZB_FTP_RESOLVED_BYTES")"
                fi
                zb_msg "------------------------------------------------------------"

                local def_stage="${CUSTOM_RESTORE_DIR:-${DEFAULT_BACKUP_DIR:-/home/backup}}"
                local stage_base="" step4_canceled=0
                while true; do
                    stage_base="$(zb_tui_prompt_default "Local folder on THIS Zimbra server to download & restore into (0 to cancel)" "$def_stage")" || return 0
                    stage_base="$(zb_trim "$stage_base")"
                    if [[ "$stage_base" == "0" || -z "$stage_base" ]]; then
                        step4_canceled=1
                        break
                    fi
                    stage_base="$(zb_normalize_dir_input "$stage_base")"
                    if ! zb_valid_safe_path "$stage_base"; then
                        zb_warn "Invalid local directory path: $stage_base"
                        continue
                    fi
                    if ! zb_check_no_symlinks "$stage_base"; then
                        continue
                    fi
                    if [[ "${REQUIRE_MOUNTPOINT:-no}" == "yes" && "$stage_base" == "${DEFAULT_BACKUP_DIR:-}" ]] && ! zb_has_mounted_base "$stage_base"; then
                        zb_err "REQUIRE_MOUNTPOINT=yes and '$stage_base' is NOT a mounted external filesystem (refusing to fill OS root partition)." || true
                        continue
                    fi
                    break
                done
                (( step4_canceled == 1 )) && continue

                ZB_WIZ_KEEP_LOCAL="$(zb_tui_prompt_yesno "Keep downloaded backup on local disk after restore finishes (reusable in Menu 4)?" "no")" || return 0

                ZB_WIZ_STAGE_DIR=""
                if ! zb_ftp_download_restore_stage "$stage_base" "$f_proto" "$f_host" "$f_port" "$f_user" "$f_pass" "$f_rdir" "$f_ssl"; then
                    ZB_WIZ_STAGE_DIR="${ZB_FTP_STAGE_RUN_DIR:-}"
                    _zb_ftp_wiz_release_stage
                    zb_pause
                    continue
                fi
                ZB_WIZ_STAGE_DIR="$ZB_FTP_STAGE_RUN_DIR"

                zb_info "Staged snapshot ready at: $ZB_FTP_STAGE_TARGET_SNAP"
                _zb_tui_restore_snapshot_wizard "$ZB_FTP_STAGE_TARGET_SNAP" "" "" || true

                if [[ "$ZB_WIZ_KEEP_LOCAL" == "yes" ]]; then
                    zb_info "Kept local snapshot folder for future reuse (via Menu 4 - Restore from Disk): $ZB_WIZ_STAGE_DIR"
                    ZB_WIZ_STAGE_DIR=""
                    ZB_WIZ_KEEP_LOCAL="no"
                elif [[ -n "$ZB_WIZ_STAGE_DIR" && -d "$ZB_WIZ_STAGE_DIR" && ! -L "$ZB_WIZ_STAGE_DIR" ]]; then
                    rm -rf -- "$ZB_WIZ_STAGE_DIR" 2>/dev/null || true
                    ZB_WIZ_STAGE_DIR=""
                    zb_info "Cleaned up temporary FTP staging directory."
                fi
                break
            done
            (( back_to_browse == 1 )) && continue
            break
        done

        (( conn_canceled == 1 )) && continue
    done
)

zb_tui_catalog_menu() {
    local view_dir=""
    while true; do
        zb_load_settings || true
        zb_tui_header "BACKUP CATALOG & INTEGRITY CHECK"
        local fs_check_dir="${view_dir:-$DEFAULT_BACKUP_DIR}"
        if [[ -d "$fs_check_dir" ]]; then
            zb_msg "Filesystem usage ($fs_check_dir):"
            df -h -- "$fs_check_dir" 2>/dev/null | sed 's/^/  /' || true
            zb_msg ""
        fi
        if [[ -n "$view_dir" ]]; then
            zb_msg "Catalog Source: Custom Directory ($view_dir)"
        else
            zb_msg "Catalog Source: Configured Backup Jobs (<target_dir>/<full|incremental>)"
        fi
        zb_msg ""
        zb_print_backup_catalog "$view_dir" || true
        zb_msg ""
        zb_msg "  1) Inspect snapshot details & search accounts inside backup"
        zb_msg "  2) Verify SHA-256 checksums of a backup / chain"
        if [[ -n "$view_dir" ]]; then
            zb_msg "  3) Switch back to Configured Backup Jobs catalog"
        else
            zb_msg "  3) Switch catalog view to a Custom Directory"
        fi
        zb_msg "  4) Clean leftover '.pending.*' staging directories"
        zb_msg "  0) Back to main menu"
        zb_msg ""
        local c=""
        read -r -p "Select [0-4]: " c || return 0
        case "$(zb_trim "$c")" in
            1)
                if (( ${#ZB_CAT_PATHS[@]} == 0 )); then
                    zb_warn "No backup snapshots available to inspect."
                    zb_pause
                    continue
                fi
                local idx="" kw=""
                idx="$(zb_tui_prompt_default "Enter backup number [NO.] (0 to cancel)" "1")" || continue
                [[ "$idx" == "0" || -z "$idx" ]] && continue
                kw="$(zb_tui_prompt_default "Search account keyword (Enter = show all)" "")" || continue
                zb_inspect_snapshot "$idx" "$view_dir" "$kw" || true
                zb_pause
                ;;
            2)
                if (( ${#ZB_CAT_PATHS[@]} == 0 )); then
                    zb_warn "No backup snapshots available to verify."
                    zb_pause
                    continue
                fi
                local v_idx=""
                v_idx="$(zb_tui_prompt_default "Enter backup number [NO.] to verify (0 to cancel)" "1")" || continue
                [[ "$v_idx" == "0" || -z "$v_idx" ]] && continue
                if [[ -n "$view_dir" ]]; then
                    zb_cli_backup verify "$v_idx" --dir "$view_dir" || true
                else
                    zb_cli_backup verify "$v_idx" || true
                fi
                zb_pause
                ;;
            3)
                if [[ -n "$view_dir" ]]; then
                    view_dir=""
                else
                    local ext_dir=""
                    ext_dir="$(zb_tui_prompt_default "Custom directory path" "${CUSTOM_RESTORE_DIR:-$DEFAULT_BACKUP_DIR}")" || continue
                    ext_dir="$(zb_normalize_dir_input "$ext_dir")"
                    if [[ -n "$ext_dir" ]] && zb_valid_safe_path "$ext_dir" && [[ -d "$ext_dir" ]] && zb_check_no_symlinks "$ext_dir"; then
                        view_dir="$ext_dir"
                    else
                        zb_err "Directory does not exist or is invalid: $ext_dir" || true
                        zb_pause
                    fi
                fi
                ;;
            4)
                zb_clean_pending_dirs "$view_dir" || true
                zb_pause
                ;;
            0) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 4."
                zb_pause
                ;;
        esac
    done
}

zb_tui_configure_job_ftp() {
    while true; do
        zb_tui_header "REMOTE FTP/SFTP CONFIGURATION: $JOB_ID"
        local masked_pw="(not set)"
        if [[ -n "$FTP_PASSWORD" ]]; then
            masked_pw="********"
        fi
        local eff_port="${FTP_PORT:-21}"
        if [[ "${FTP_PROTOCOL:-ftp}" == "sftp" && "$eff_port" == "21" ]]; then
            eff_port="22"
        fi
        zb_msg "  1) Enable Remote Storage    : $FTP_UPLOAD"
        zb_msg "  2) Protocol                 : $FTP_PROTOCOL (ftp or sftp)"
        zb_msg "  3) Server Host / IP         : ${FTP_HOST:-(not set)}"
        zb_msg "  4) Port                     : $eff_port"
        zb_msg "  5) Remote Directory Path    : ${FTP_REMOTE_DIR:-/}"
        zb_msg "  6) Username                 : ${FTP_USER:-(not set)}"
        zb_msg "  7) Password                 : $masked_pw"
        zb_msg "  8) FTPS (SSL encryption)    : $FTP_SSL (for port 21 ftp only)"
        zb_msg "  9) Retention Keep on FTP    : $FTP_KEEP_COUNT remote archives"
        zb_msg " 10) Test connection now"
        zb_msg "  0) Done (return to Job editor)"
        zb_msg ""
        local c=""
        read -r -p "Select [0-10]: " c || return 0
        case "$(zb_trim "$c")" in
            1)
                FTP_UPLOAD="$(zb_tui_prompt_yesno "Enable Remote Storage upload for this job?" "$FTP_UPLOAD")" || continue
                ;;
            2)
                zb_msg ""
                zb_msg "Select protocol:"
                zb_msg "  1) ftp  - Standard File Transfer Protocol (default port 21, optional FTPS SSL)"
                zb_msg "  2) sftp - SSH File Transfer Protocol (default port 22 over SSH)"
                local p_choice=""
                local def_ch="1"
                [[ "$FTP_PROTOCOL" == "sftp" ]] && def_ch="2"
                p_choice="$(zb_tui_prompt_default "Select protocol [1-2]" "$def_ch")" || continue
                if [[ "$p_choice" == "2" || "${p_choice,,}" == "sftp" ]]; then
                    FTP_PROTOCOL="sftp"
                    if [[ "$FTP_PORT" == "21" || -z "$FTP_PORT" ]]; then
                        FTP_PORT="22"
                    fi
                else
                    FTP_PROTOCOL="ftp"
                    if [[ "$FTP_PORT" == "22" || -z "$FTP_PORT" ]]; then
                        FTP_PORT="21"
                    fi
                fi
                zb_info "Protocol set to: $FTP_PROTOCOL (port: $FTP_PORT)."
                zb_pause
                ;;
            3)
                FTP_HOST="$(zb_tui_prompt_default "Server Hostname or IP" "$FTP_HOST")" || continue
                ;;
            4)
                local port_in=""
                while true; do
                    port_in="$(zb_tui_prompt_default "Port (1-65535)" "$eff_port")" || break
                    if [[ "$port_in" =~ ^[0-9]{1,5}$ ]] && (( 10#$port_in >= 1 && 10#$port_in <= 65535 )); then
                        FTP_PORT="$port_in"
                        break
                    fi
                    zb_warn "Invalid port '$port_in'. Enter an integer between 1 and 65535."
                done
                ;;
            5)
                FTP_REMOTE_DIR="$(zb_tui_prompt_default "Remote directory path on server" "${FTP_REMOTE_DIR:-/}")" || continue
                [[ "$FTP_REMOTE_DIR" == /* ]] || FTP_REMOTE_DIR="/$FTP_REMOTE_DIR"
                ;;
            6)
                FTP_USER="$(zb_tui_prompt_default "FTP/SFTP Username" "$FTP_USER")" || continue
                ;;
            7)
                local pw_in=""
                if [[ -t 0 ]]; then
                    IFS= read -r -s -p "Enter FTP/SFTP Password (hidden): " pw_in || continue
                    printf '\n'
                else
                    IFS= read -r pw_in || continue
                fi
                pw_in="${pw_in//$ZB_CR/}"
                if [[ -n "$pw_in" ]]; then
                    FTP_PASSWORD="$pw_in"
                    zb_info "Password updated."
                else
                    zb_info "Password unchanged."
                fi
                zb_pause
                ;;
            8)
                FTP_SSL="$(zb_tui_prompt_yesno "Require FTPS SSL encryption on port 21?" "$FTP_SSL")" || continue
                ;;
            9)
                local k_in=""
                while true; do
                    k_in="$(zb_tui_prompt_default "Keep how many remote archives on FTP server?" "$FTP_KEEP_COUNT")" || break
                    if [[ "$k_in" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
                        FTP_KEEP_COUNT="$k_in"
                        break
                    fi
                    zb_warn "Invalid retention count '$k_in'. Enter an integer between 1 and 999."
                done
                ;;
            10)
                zb_test_ftp || true
                zb_pause
                ;;
            0) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 10."
                zb_pause
                ;;
        esac
    done
}

zb_tui_configure_job_ftp_wizard() {
    zb_msg ""
    zb_msg "--- Configure Remote FTP / SFTP for Job '$JOB_ID' ---"
    zb_msg "Select protocol:"
    zb_msg "  1) ftp  - Standard File Transfer Protocol (default port 21)"
    zb_msg "  2) sftp - SSH File Transfer Protocol (default port 22 over SSH)"
    local p_choice=""
    p_choice="$(zb_tui_prompt_default "Select protocol [1-2]" "1")" || return 1
    if [[ "$p_choice" == "2" || "${p_choice,,}" == "sftp" ]]; then
        FTP_PROTOCOL="sftp"
        FTP_PORT="22"
    else
        FTP_PROTOCOL="ftp"
        FTP_PORT="21"
    fi

    while true; do
        FTP_HOST="$(zb_tui_prompt_default "Remote Server Hostname or IP" "$FTP_HOST")" || return 1
        if [[ -n "$FTP_HOST" && "$FTP_HOST" =~ ^[A-Za-z0-9.-]+$ ]]; then
            break
        fi
        zb_warn "Server Host is required and must contain only letters, digits, '.', '-'."
    done

    while true; do
        local port_in=""
        port_in="$(zb_tui_prompt_default "Port (1-65535)" "$FTP_PORT")" || return 1
        if [[ "$port_in" =~ ^[0-9]{1,5}$ ]] && (( 10#$port_in >= 1 && 10#$port_in <= 65535 )); then
            FTP_PORT="$port_in"
            break
        fi
        zb_warn "Invalid port '$port_in'. Enter an integer between 1 and 65535."
    done

    while true; do
        FTP_USER="$(zb_tui_prompt_default "FTP/SFTP Username" "$FTP_USER")" || return 1
        if [[ -n "$FTP_USER" ]]; then
            break
        fi
        zb_warn "Username is required."
    done

    local pw_in=""
    if [[ -t 0 ]]; then
        IFS= read -r -s -p "Enter FTP/SFTP Password (hidden): " pw_in || return 1
        printf '\n'
    else
        IFS= read -r pw_in || return 1
    fi
    FTP_PASSWORD="${pw_in//$ZB_CR/}"

    FTP_REMOTE_DIR="$(zb_tui_prompt_default "Remote directory path on server" "/${JOB_ID}")" || return 1
    [[ "$FTP_REMOTE_DIR" == /* ]] || FTP_REMOTE_DIR="/$FTP_REMOTE_DIR"

    if [[ "$FTP_PROTOCOL" == "ftp" ]]; then
        FTP_SSL="$(zb_tui_prompt_yesno "Require FTPS SSL encryption on port 21?" "no")" || return 1
    else
        FTP_SSL="no"
    fi

    while true; do
        local k_in=""
        k_in="$(zb_tui_prompt_default "Keep how many remote archives on FTP server?" "${FTP_KEEP_COUNT:-7}")" || return 1
        if [[ "$k_in" =~ ^([1-9]|[1-9][0-9]{1,2})$ ]]; then
            FTP_KEEP_COUNT="$k_in"
            break
        fi
        zb_warn "Invalid retention count '$k_in'. Enter an integer between 1 and 999."
    done

    local do_test=""
    do_test="$(zb_tui_prompt_yesno "Test remote connection now?" "yes")" || return 1
    if [[ "$do_test" == "yes" ]]; then
        zb_test_ftp || true
        zb_pause
    fi
}

zb_tui_settings_menu() {
    while true; do
        zb_load_settings || true
        zb_tui_header "GLOBAL SETTINGS & ALERTS"
        zb_msg "  1) Default job backup dir   : $DEFAULT_BACKUP_DIR"
        zb_msg "  2) Custom restore directory : ${CUSTOM_RESTORE_DIR:-(not set)}"
        zb_msg "  3) Require mountpoint       : $REQUIRE_MOUNTPOINT"
        zb_msg "  4) Disk warning / Min free  : ${DISK_WARN_PERCENT}% / ${DISK_MIN_FREE_MB} MB"
        zb_msg "  5) Server label (alerts)    : ${HOST_LABEL:-(auto: $(zb_host_label))}"
        zb_msg "  6) Telegram Bot alerts      : $TELEGRAM_ENABLED ${TELEGRAM_CHAT_ID:+(chat: $TELEGRAM_CHAT_ID)}"
        zb_msg "  7) Email alerts             : $EMAIL_ALERT_ENABLED [${EMAIL_ALERT_LEVEL}] ${EMAIL_ALERT_TO:+($EMAIL_ALERT_TO)}"
        zb_msg "  8) Send test Telegram alert"
        zb_msg "  9) Send test Email alert"
        zb_msg "  0) Back to main menu"
        zb_msg ""
        local c=""
        read -r -p "Select [0-9]: " c || return 0
        case "$(zb_trim "$c")" in
            1)
                local new_bdir=""
                new_bdir="$(zb_tui_prompt_default "Default job backup directory" "$DEFAULT_BACKUP_DIR")" || continue
                new_bdir="$(zb_normalize_dir_input "$new_bdir")"
                if ! zb_valid_safe_path "$new_bdir" || ! zb_check_no_symlinks "$new_bdir"; then
                    zb_warn "Invalid or symlinked directory path: $new_bdir"
                    zb_pause
                    continue
                fi
                DEFAULT_BACKUP_DIR="$new_bdir"
                if [[ ! -d "$DEFAULT_BACKUP_DIR" && "$REQUIRE_MOUNTPOINT" == "no" ]]; then
                    local mk
                    mk="$(zb_tui_prompt_yesno "Directory does not exist. Create '$DEFAULT_BACKUP_DIR' now?" "yes")" || continue
                    if [[ "$mk" == "yes" ]]; then
                        zb_mkdir_secure "$DEFAULT_BACKUP_DIR" || true
                    fi
                fi
                if zb_save_settings; then
                    zb_info "Saved."
                fi
                zb_pause
                ;;
            2)
                local rdir_in
                rdir_in="$(zb_tui_prompt_default "Custom restore directory ('none' to clear)" "${CUSTOM_RESTORE_DIR:-/mnt/restore}")" || continue
                rdir_in="$(zb_normalize_dir_input "$rdir_in")"
                if [[ "$rdir_in" == "none" || "$rdir_in" == "-" ]]; then
                    CUSTOM_RESTORE_DIR=""
                else
                    CUSTOM_RESTORE_DIR="$rdir_in"
                fi
                if zb_save_settings; then
                    zb_info "Saved."
                fi
                zb_pause
                ;;
            3)
                local new_rm=""
                if new_rm="$(zb_tui_prompt_yesno "Require dedicated mounted disk/NFS?" "$REQUIRE_MOUNTPOINT")"; then
                    REQUIRE_MOUNTPOINT="$new_rm"
                    if zb_save_settings; then
                        zb_info "Saved."
                    fi
                fi
                zb_pause
                ;;
            4)
                DISK_WARN_PERCENT="$(zb_tui_prompt_default "Disk usage warning threshold (%)" "$DISK_WARN_PERCENT")" || continue
                DISK_MIN_FREE_MB="$(zb_tui_prompt_default "Minimum free disk space (MB)" "$DISK_MIN_FREE_MB")" || continue
                if zb_save_settings; then
                    zb_info "Saved."
                fi
                zb_pause
                ;;
            5)
                HOST_LABEL="$(zb_tui_prompt_default "Server label (blank = hostname)" "$HOST_LABEL")" || continue
                if zb_save_settings; then
                    zb_info "Saved."
                fi
                zb_pause
                ;;
            6)
                local new_tg_en=""
                if new_tg_en="$(zb_tui_prompt_yesno "Enable Telegram Bot alerts?" "$TELEGRAM_ENABLED")"; then
                    TELEGRAM_ENABLED="$new_tg_en"
                    if [[ "$TELEGRAM_ENABLED" == "yes" ]]; then
                        local tg_tok_in="" tg_prompt="Telegram Bot Token: "
                        [[ -n "$TELEGRAM_TOKEN" ]] && tg_prompt="Telegram Bot Token (leave blank to keep existing): "
                        IFS= read -r -p "$tg_prompt" tg_tok_in || continue
                        local tg_bp_start=$'\033[200~' tg_bp_end=$'\033[201~'
                        tg_tok_in="${tg_tok_in//"$tg_bp_start"/}"
                        tg_tok_in="${tg_tok_in//"$tg_bp_end"/}"
                        tg_tok_in="$(zb_trim "$tg_tok_in")"
                        [[ -n "$tg_tok_in" ]] && TELEGRAM_TOKEN="$tg_tok_in"
                        TELEGRAM_CHAT_ID="$(zb_tui_prompt_default "Telegram Chat ID" "$TELEGRAM_CHAT_ID")" || continue
                        TELEGRAM_THREAD_ID="$(zb_tui_prompt_default "Topic Thread ID (blank if none)" "$TELEGRAM_THREAD_ID")" || continue
                    fi
                    if zb_save_settings; then
                        zb_info "Saved."
                    fi
                fi
                zb_pause
                ;;
            7)
                local new_em_en=""
                if new_em_en="$(zb_tui_prompt_yesno "Enable Email alerts?" "$EMAIL_ALERT_ENABLED")"; then
                    EMAIL_ALERT_ENABLED="$new_em_en"
                    if [[ "$EMAIL_ALERT_ENABLED" == "yes" ]]; then
                        EMAIL_ALERT_TO="$(zb_tui_prompt_default "Recipient email address(es) (comma-separated)" "$EMAIL_ALERT_TO")" || continue
                        zb_msg ""
                        zb_msg "Email Notification Trigger Level:"
                        zb_msg "  1) all     - Send email for all backup results (success, warnings, and failures)"
                        zb_msg "  2) failure - Send email only when a backup job fails or warns"
                        local lvl_c
                        lvl_c="$(zb_tui_prompt_default "Select trigger level [1-2]" "$([[ "$EMAIL_ALERT_LEVEL" == "failure" ]] && printf '2' || printf '1')")" || continue
                        if [[ "$lvl_c" == "2" ]]; then
                            EMAIL_ALERT_LEVEL="failure"
                        else
                            EMAIL_ALERT_LEVEL="all"
                        fi
                    fi
                    if zb_save_settings; then
                        zb_info "Saved."
                    fi
                fi
                zb_pause
                ;;
            8)
                zb_test_telegram || true
                zb_pause
                ;;
            9)
                zb_test_email || true
                zb_pause
                ;;
            0) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 9."
                zb_pause
                ;;
        esac
    done
}

zb_cli_logs() {
    zb_ensure_state_dirs || return 1
    local mode="${1:-latest}"
    local lines="${2:-80}"
    [[ "$lines" =~ ^[0-9]+$ ]] || { zb_err "Line count must be a positive integer: $lines"; return 1; }
    shopt -s nullglob
    local -a logs=("$ZB_LOG_DIR"/*.log)
    shopt -u nullglob
    if (( ${#logs[@]} == 0 )); then
        zb_msg "No log files in $ZB_LOG_DIR yet."
        return 0
    fi

    local latest
    latest="$({ ls -1t "$ZB_LOG_DIR"/*.log 2>/dev/null || true; } | head -n 1)"
    case "$mode" in
        list)
            ls -lh --time-style=long-iso "$ZB_LOG_DIR"/*.log 2>/dev/null || ls -lh "$ZB_LOG_DIR"/*.log
            ;;
        latest)
            zb_msg "=== Latest log: $latest (last $lines lines) ==="
            tail -n "$lines" -- "$latest"
            ;;
        *)
            if [[ "$mode" != */* && "$mode" != *..* && -f "$ZB_LOG_DIR/$mode" ]]; then
                tail -n "$lines" -- "$ZB_LOG_DIR/$mode"
            else
                zb_err "Log file not found: $mode"
                return 1
            fi
            ;;
    esac
}

zb_tui_logs_menu() {
    zb_ensure_state_dirs || true
    while true; do
        zb_tui_header "OPERATIONAL LOGS ($ZB_LOG_DIR)"
        local had_nullglob=0
        shopt -q nullglob && had_nullglob=1
        shopt -s nullglob
        local -a raw_logs=("$ZB_LOG_DIR"/*.log)
        (( had_nullglob == 1 )) || shopt -u nullglob
        local -a logs=()
        if (( ${#raw_logs[@]} > 0 )); then
            local f
            while IFS= read -r f; do
                [[ -n "$f" ]] || continue
                logs+=("$f")
            done < <({ ls -1t -- "${raw_logs[@]}" 2>/dev/null || true; } | head -n 15)
        fi

        if (( ${#logs[@]} == 0 )); then
            zb_msg "No execution logs recorded yet."
            zb_msg ""
            zb_msg "  1) Refresh log list"
            zb_msg "  0) Back to main menu"
            zb_msg ""
            local empty_l=""
            read -r -p "Select [0-1] [0]: " empty_l || return 0
            case "$(zb_trim "$empty_l")" in
                1|r|R) continue ;;
                0|""|q|Q) return 0 ;;
                *)
                    zb_warn "Invalid selection: $empty_l"
                    zb_pause
                    continue
                    ;;
            esac
        fi

        local i=0
        while (( i < ${#logs[@]} )); do
            printf '  %2d) %s\n' "$((i + 1))" "${logs[$i]##*/}"
            i=$((i + 1))
        done
        zb_msg "   0) Back to main menu"
        zb_msg ""
        local sel=""
        sel="$(zb_tui_prompt_default "Select log number to view last 100 lines (0 to go back)" "1")" || return 0
        sel="$(zb_trim "$sel")"
        if [[ "$sel" == "0" || "${sel,,}" == "q" ]]; then
            return 0
        elif [[ -z "$sel" ]]; then
            continue
        elif [[ "$sel" =~ ^[0-9]+$ ]] && (( 10#$sel >= 1 && 10#$sel <= ${#logs[@]} )); then
            zb_msg "------------------------------------------------------------"
            tail -n 100 -- "${logs[$((10#$sel - 1))]}" || zb_warn "Could not read log file."
            zb_msg "------------------------------------------------------------"
            zb_pause
        else
            zb_warn "Invalid log selection: $sel"
            zb_pause
        fi
    done
}

zb_tui_main() {
    zb_ensure_state_dirs || return 1
    if ! zb_is_initialized; then
        zb_reset_settings_defaults
        zb_save_settings 2>/dev/null || true
    fi

    while true; do
        zb_load_settings || true
        local job_cnt=0
        job_cnt="$({ zb_job_list_ids 2>/dev/null || true; } | wc -l | awk '{print $1}')"
        [[ "$job_cnt" =~ ^[0-9]+$ ]] || job_cnt=0
        zb_tui_header "MAIN MENU"
        zb_msg "  Job Storage : $DEFAULT_BACKUP_DIR (mount: $REQUIRE_MOUNTPOINT) | Jobs: $job_cnt | Custom Restore: ${CUSTOM_RESTORE_DIR:-(not set)}"
        if (( job_cnt == 0 )); then
            zb_msg "  (Notice: No backup jobs configured yet. Select 1 to create your first job)"
        fi
        zb_msg "------------------------------------------------------------"
        zb_msg "  1) Jobs & Crontab Schedule   (Create, Edit, Enable/Disable, Delete)"
        zb_msg "  2) Run Backup Now            (Run Job, Force Full, Single Account)"
        zb_msg "  3) Restore Backup (Job/Acct) (Configured Jobs or Restore Account)"
        zb_msg "  4) Restore from Disk         (Select Directory: Restore Full or Account)"
        zb_msg "  5) Restore from FTP / SFTP   (Download & Restore from Remote Server)"
        zb_msg "  6) Backup Catalog & Verify   (Job Snapshots, Search Users, SHA-256)"
        zb_msg "  7) Global Settings & Alerts  (Storage Paths, Disk Limits, Telegram)"
        zb_msg "  8) View Logs"
        zb_msg "  9) Check for Updates         (Compare with latest GitHub release)"
        zb_msg " 10) System Health Check       (Read-only safety & SSL/disk doctor)"
        zb_msg "  0) Exit"
        zb_msg "============================================================"
        local ch=""
        read -r -p "Select [0-10]: " ch || return 0
        case "$(zb_trim "$ch")" in
            1) zb_tui_jobs_menu || true ;;
            2) zb_tui_run_backup_menu || true ;;
            3) zb_tui_restore_job_wizard || true ;;
            4) zb_tui_restore_custom_wizard || true ;;
            5) zb_tui_restore_ftp_wizard || true ;;
            6) zb_tui_catalog_menu || true ;;
            7) zb_tui_settings_menu || true ;;
            8) zb_tui_logs_menu || true ;;
            9) zb_tui_update_menu || true ;;
            10)
                while true; do
                    zb_tui_header "SYSTEM & SAFETY HEALTH CHECK (DOCTOR)"
                    zb_run_doctor || true
                    zb_msg ""
                    zb_msg "  1) Re-run health check"
                    zb_msg "  0) Back to main menu"
                    local d_c=""
                    read -r -p "Select [0-1] [0]: " d_c || break
                    d_c="$(zb_trim "$d_c")"
                    case "$d_c" in
                        1) continue ;;
                        0|""|q|Q) break ;;
                        *)
                            zb_warn "Invalid selection."
                            zb_pause
                            ;;
                    esac
                done
                ;;
            0|q|Q|exit|EXIT) return 0 ;;
            "") ;;
            *)
                zb_warn "Invalid selection. Enter a number between 0 and 10."
                zb_pause
                ;;
        esac
    done
}
