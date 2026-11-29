#!/usr/bin/env bash

# Where a job's schedule lives:
#   root     /etc/cron.d/rclone-automated-backups ( and the legacy file name )
#   crontab  the invoking user's crontab ( user mode )
#   manual   a hosting panel's cron screen, entered by the operator ( user mode,
#            for hosts that offer no crontab or don't run it )
# A job generated in user mode records its scheduler as "scheduler"; jobs without
# that setting are root jobs.
source "$(dirname "${BASH_SOURCE[0]}")/locking.sh"
source "$(dirname "${BASH_SOURCE[0]}")/metadata.sh"
source "$(dirname "${BASH_SOURCE[0]}")/privilege.sh"

job_scheduler() {
    local scheduler
    scheduler=$(read_backup_setting "$1" scheduler 2>/dev/null) || scheduler=''
    printf '%s' "${scheduler:-root}"
}

# The cron line that runs <script>. cron interprets percent signs before the
# shell sees the command, so they are escaped after shell quoting.
schedule_line() {
    local expression="$1" script="$2" scheduler="$3" quoted
    printf -v quoted '%q' "$(operator_path "$script")"
    quoted="${quoted//%/\\%}"
    if [ "$scheduler" = root ]; then
        printf '%s root /bin/bash %s' "$expression" "$quoted"
    else
        printf '%s /bin/bash %s' "$expression" "$quoted"
    fi
}

# Writers of the schedule serialize on one lock, so concurrent headless runs
# ( a bulk rollout ) cannot drop or duplicate each other's lines.
schedule_write_lock() {
    printf '%s' "${CRON_WRITE_LOCK_FILE:-/tmp/rclone-automated-backups-cron-write.lock}"
}

# The user's crontab, or nothing when they have none yet. Any other failure
# ( crontab missing, or the user not allowed to use it ) is reported, never
# treated as an empty crontab.
user_crontab_read() {
    local output errors rc=0
    errors=$(umask 077; mktemp "$(work_directory)"/rclone-crontab-error.XXXXXXXXXX) || return 1
    output=$(crontab -l 2>"$errors") || rc=$?
    if [ "$rc" -ne 0 ]; then
        if grep -qi 'no crontab for' "$errors"; then
            rc=0
            output=''
        else
            cat "$errors" >&2
        fi
    fi
    rm -f -- "$errors"
    [ "$rc" -eq 0 ] || return "$rc"
    [ -z "$output" ] || printf '%s\n' "$output"
}

user_crontab_usable() {
    command -v crontab >/dev/null 2>&1 && user_crontab_read >/dev/null
}

# Add <line> unless the crontab already schedules <key> ( the job's file name ).
# The crontab is read back afterwards: the entry only counts once it is there.
user_crontab_add() {
    local line="$1" key="$2" current lock
    lock=$(schedule_write_lock)
    (
        prepare_backup_lock "$lock" || exit 1
        exec 8<>"$lock"
        flock 8
        current=$(user_crontab_read) || exit 1
        if grep -Fqx -- "$line" <<<"$current" || grep -Fq -- "$key" <<<"$current"; then
            echo -e "${YELLOW}A cron entry for this backup already exists, skipping cron update.${RESET}"
            exit 0
        fi
        { [ -z "$current" ] || printf '%s\n' "$current"; printf '%s\n' "$line"; } | crontab - || exit 1
        user_crontab_read | grep -Fqx -- "$line" || { echo 'The crontab did not keep the new entry.' >&2; exit 1; }
    )
}

user_crontab_remove() {
    local key="$1" current remaining lock
    lock=$(schedule_write_lock)
    (
        prepare_backup_lock "$lock" || exit 1
        exec 8<>"$lock"
        flock 8
        current=$(user_crontab_read) || exit 1
        grep -Fq -- "$key" <<<"$current" || exit 0
        remaining=$(grep -vF -- "$key" <<<"$current") || remaining=''
        printf '%s\n' "$remaining" | crontab - || exit 1
        ! user_crontab_read | grep -Fq -- "$key" || { echo 'The crontab still holds the entry.' >&2; exit 1; }
    )
}

# Register a job's schedule. Returns non-zero when it could not be registered,
# so a backup is never reported as scheduled when it is not.
schedule_install() {
    local expression="$1" script="$2" scheduler="$3" line
    line=$(schedule_line "$expression" "$script" "$scheduler")
    case "$scheduler" in
    root)
        if [ ! -f "$CRON_FILE" ]; then
            sudo touch "$CRON_FILE"     # Create the cron file
            sudo chmod 644 "$CRON_FILE" # Ensure the file has the correct permissions
        fi
        # Add the cron job, unless an identical entry ( or one for the same script )
        # already exists in either the current or legacy cron file.
        (
            prepare_backup_lock "$(schedule_write_lock)" || exit 1
            exec 8<>"$(schedule_write_lock)"
            flock 8
            if grep -Fqx "$line" "$CRON_FILE" "$COMPAT_CRON_FILE" 2>/dev/null \
                || grep -Fq "$(basename "$script")" "$CRON_FILE" "$COMPAT_CRON_FILE" 2>/dev/null; then
                echo -e "${YELLOW}A cron entry for this backup already exists, skipping cron update.${RESET}"
            else
                echo "$line" >>"$CRON_FILE"
            fi
        )
        ;;
    crontab)
        user_crontab_add "$line" "$(basename "$script")"
        ;;
    manual)
        # The operator adds the line in their hosting panel; see print_manual_schedule.
        return 0
        ;;
    *)
        echo "Unknown scheduler '$scheduler'." >&2
        return 1
        ;;
    esac
}

schedule_remove() {
    local expression="$1" script="$2" scheduler="$3" pattern
    case "$scheduler" in
    root)
        # Remove the line from whichever cron file holds it ( current or legacy ).
        pattern="^${expression//\*/\\*} .*$(basename "$script")"
        if [ -f "$CRON_FILE" ]; then sudo sed -i "/$pattern/d" "$CRON_FILE"; fi
        if [ -f "$COMPAT_CRON_FILE" ]; then sudo sed -i "/$pattern/d" "$COMPAT_CRON_FILE"; fi
        ;;
    crontab)
        user_crontab_remove "$(basename "$script")"
        ;;
    manual)
        return 0
        ;;
    esac
}

# The cron expression a job is currently scheduled with, or nothing when it is
# not scheduled ( manual schedules cannot be read, so they print nothing ).
schedule_active_expression() {
    local script="$1" scheduler="$2" name
    name=$(basename "$script")
    case "$scheduler" in
    root)
        grep -hE ".*$name" "$CRON_FILE" "$COMPAT_CRON_FILE" 2>/dev/null | grep -oP '(\S+ ){4}\S+' | head -n1
        ;;
    crontab)
        user_crontab_read 2>/dev/null | grep -F -- "$name" | grep -oP '^(\S+ ){4}\S+' | head -n1
        ;;
    esac
    return 0
}

# Show the line an operator adds in their hosting panel's cron screen.
print_manual_schedule() {
    local expression="$1" script="$2"
    echo -e "${BOLD}Add this cron job in your hosting panel ( or crontab ):${RESET}"
    echo -e "  ${BOLD}Schedule:${RESET} $expression   ( server time )"
    echo -e "  ${BOLD}Command:${RESET}  /bin/bash $(printf '%q' "$(operator_path "$script")")"
    echo -e "  ${BOLD}As one line:${RESET}"
    echo "  $(schedule_line "$expression" "$script" manual)"
}

# --- Proving that cron actually runs --------------------------------------------
# Accepting a crontab entry does not prove the host's cron daemon runs it. A
# marker file is touched by a temporary every-minute entry; seeing it appear is
# the proof. One success is remembered per state directory.
cron_selftest_marker() {
    printf '%s/.cron-selftest' "${STATE_DIR:?}"
}

cron_selftest_line() {
    local marker
    printf -v marker '%q' "$(cron_selftest_marker)"
    printf '* * * * * %s %s' "$(command -v touch)" "${marker//%/\\%}"
}

cron_verified() {
    [ -f "${STATE_DIR:?}/cron-verified" ]
}

# Wait up to <seconds> for the marker. Cron starts entries on the minute and
# rereads changed crontabs once a minute, so two minutes covers a healthy daemon.
wait_for_cron_marker() {
    local seconds="${1:-150}" waited=0
    while [ "$waited" -lt "$seconds" ]; do
        if [ -e "$(cron_selftest_marker)" ]; then
            return 0
        fi
        sleep 5
        waited=$((waited + 5))
    done
    [ -e "$(cron_selftest_marker)" ]
}

record_cron_verified() {
    rm -f -- "$(cron_selftest_marker)"
    date '+%Y-%m-%d %H:%M:%S %Z' > "${STATE_DIR:?}/cron-verified"
}

# Run the self-test through the user's crontab. Prints progress; returns 0 only
# when cron ran the temporary entry. The entry is always removed again.
verify_user_crontab_runs() {
    local result=1
    rm -f -- "$(cron_selftest_marker)"
    user_crontab_add "$(cron_selftest_line)" "$(basename "$(cron_selftest_marker)")" >/dev/null || return 1
    echo -e "${YELLOW}Checking that cron runs your crontab ( up to 2.5 minutes )...${RESET}"
    if wait_for_cron_marker 150; then
        result=0
    fi
    user_crontab_remove "$(basename "$(cron_selftest_marker)")" || {
        echo -e "${RED}Remove this temporary line from your crontab: $(cron_selftest_line)${RESET}" >&2
    }
    if [ "$result" -eq 0 ]; then
        record_cron_verified
        echo -e "${GREEN}Cron ran the test entry; scheduled backups will run.${RESET}"
    fi
    return "$result"
}
