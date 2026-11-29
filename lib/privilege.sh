#!/usr/bin/env bash

# Two run modes share one code base:
#   root - run with sudo. Schedules go to /etc/cron.d and every site is read and
#          run as its own Unix owner.
#   user - run without root ( managed hosting, a control panel's site user, or
#          an account that manages several sites ). State, locks and schedules
#          belong to the invoking account, and nothing switches identity.
#          Incremental ( restic ) backups stay root-only.
# The mode is derived from the effective user every time, so it cannot be
# mis-set by inventory, environment or a generated job.
backup_run_mode() {
    if [ "$(id -u)" = 0 ]; then
        echo root
    else
        echo user
    fi
}

is_user_mode() {
    [ "$(backup_run_mode)" = user ]
}

# Root mode runs these commands through sudo, whose environment ( such as HOME )
# decides which rclone config is read. User mode has no sudo to call and runs
# them as the invoking account.
priv() {
    if is_user_mode; then
        "$@"
    else
        sudo "$@"
    fi
}

# A user-mode account's state directory: RCLONE_BACKUP_STATE_DIR when set, else
# the XDG state location. Its real path, so a symlinked home cannot fail the
# ownership checks applied to it.
user_state_directory() {
    realpath -m -- "${RCLONE_BACKUP_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/rclone-automated-backups}"
}

# Where archives, dumps and restore downloads are staged. Root uses /var/tmp. A
# user-mode account stages inside its own private state directory instead: it
# is on the same disk as the account's files and nobody else can enter it.
work_directory() {
    if is_user_mode; then
        printf '%s' "${TMP_DIR:-$(user_state_directory)/tmp}"
    else
        printf '/var/tmp'
    fi
}

# Prefix the job generator puts in front of privileged commands in a job script.
job_privilege_prefix() {
    if is_user_mode; then
        printf ''
    else
        printf 'sudo '
    fi
}

# What this account can and cannot do, checked before anything is set up.
# Interactive runs ( no arguments ) print the full picture; headless runs print
# only problems. Returns non-zero when something required is missing.
user_mode_preflight() {
    local verbose=true tool probe failed=false
    [ $# -eq 0 ] || verbose=false
    if [ "$verbose" = true ]; then
        echo -e "${YELLOW}1. Running without root as $(id -un) ( user mode ).${RESET}"
        echo -e "   Jobs, logs and inventory: $STATE_DIR"
        echo -e "   Backups read sites with this account's permissions; incremental backups need root."
    fi
    for tool in python3 flock tar gzip base64 mktemp find md5sum; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            echo -e "${RED}   Missing required tool: $tool${RESET}" >&2
            failed=true
        fi
    done
    if probe=$(mktemp -d "$(work_directory)/rclone-preflight.XXXXXXXXXX" 2>/dev/null); then
        rmdir -- "$probe"
        [ "$verbose" = false ] || echo -e "   Working files: $(work_directory) ( $(df -h --output=avail -- "$(work_directory)" | tail -n 1 | tr -d ' ') free )"
    else
        echo -e "${RED}   Cannot create private working directories in $(work_directory).${RESET}" >&2
        failed=true
    fi
    if user_crontab_usable 2>/dev/null; then
        if [ "$verbose" = true ]; then
            if cron_verified; then
                echo -e "${GREEN}   crontab: available; cron was seen running it on $(cat "$STATE_DIR/cron-verified").${RESET}"
            else
                echo -e "${GREEN}   crontab: available; the first backup you schedule there checks that cron runs it.${RESET}"
            fi
        fi
    elif [ "$verbose" = true ]; then
        echo -e "${YELLOW}   crontab: not available to this account; you add schedules in your hosting panel.${RESET}"
    fi
    if [ "$verbose" = true ] && { ! command -v mysqldump >/dev/null 2>&1 || ! command -v mysql >/dev/null 2>&1; }; then
        echo -e "${YELLOW}   mysql / mysqldump not found: only files backups ( or the wp-cli driver ) will work.${RESET}"
    fi
    [ "$failed" = false ]
}

# The command an operator types to open this tool again in the current mode.
tool_command() {
    if is_user_mode; then
        printf 'bash %q' "$SCRIPT_DIR/config.sh"
    else
        printf 'sudo bash "%s"' "$SCRIPT_DIR/config.sh"
    fi
}
