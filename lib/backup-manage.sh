#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/metadata.sh"
source "$(dirname "${BASH_SOURCE[0]}")/privilege.sh"
source "$(dirname "${BASH_SOURCE[0]}")/schedule.sh"

# Automated backup management: list, enable/disable, delete, restore

# When a user-mode job last completed a run started by its schedule, or "never".
# This is the evidence that its crontab or panel line really runs.
last_scheduled_run() {
    local marker="${STATUS_DIR:-$(dirname -- "$(operator_path "$LOG_FILE")")/status}/$(basename "$1").scheduled"
    if [ -f "$marker" ]; then
        date -d "@$(stat -c %Y -- "$marker")" '+%Y-%m-%d %H:%M %Z'
    else
        echo "never"
    fi
}

# Function to manage local automated backups
manage_automated_backups() {

    # Exit on errors within this function
    set -e

    # Clear screen and display a title
    clear_screen
    echo -e "${BOLD}${UNDERLINE}Manage backups > Manage automated backups${RESET}"

    # Check if a backup index is already provided.
    # If index is provided, use it later to automatically display the selected backup instead of showing list of available backups
    backup_already_selected=false
    if [ $# -eq 1 ] && [[ $1 =~ ^[0-9]+$ ]]; then
        # Assign the index to the variable
        backup_already_selected=$1
    fi

    # Initialize arrays to store backup details
    declare -a backup_statuses
    declare -a backup_scripts
    declare -a backup_types
    declare -a backup_type_labels
    declare -a backup_cron_expressions
    declare -a backup_hashes
    declare -a backup_names
    declare -a backup_schedules
    declare -a backup_domains
    declare -a backup_paths
    declare -a remote_locations
    declare -a rclone_remotes
    declare -a retention_periods

    # Loop through existing backup scripts under $CRON_SCRIPTS_DIR
    for script_file in "$CRON_SCRIPTS_DIR"/*; do
        if [ -f "$script_file" ]; then

            local script_filename=$(echo "$(basename "$script_file")")
            # Check if there is a line with our script name in the job's schedule:
            # the current or legacy cron file ( back-compat after the repo rename ),
            # or the user's crontab in user mode.
            local script_scheduler=$(job_scheduler "$script_file")
            local backup_schedule_line=$(schedule_active_expression "$script_file" "$script_scheduler")

            # Check if a valid line was found. A panel schedule cannot be read, so
            # it is reported as such; its last scheduled run is the evidence.
            local backup_status="Inactive"
            if [ "$script_scheduler" == "manual" ]; then
                backup_status="Hosting panel"
            elif [ -n "$backup_schedule_line" ]; then
                backup_status="Active"
            fi

            # Extract other details from the backup script variables
            local backup_type=$(read_backup_setting "$script_file" type)
            local creation_date=$(read_backup_setting "$script_file" creation_date)
            local cron_expression=$(read_backup_setting "$script_file" cron_expression)
            local backup_hash=$(read_backup_setting "$script_file" hash)
            local backup_domain=$(read_backup_setting "$script_file" domain)
            local backup_path=$(read_backup_setting "$script_file" domain_path)
            local remote_location=$(read_backup_setting "$script_file" remote_backup_location)
            local rclone_remote=$(read_backup_setting "$script_file" rclone_remote)
            local retention_period=$(read_backup_setting "$script_file" retention_period)
            local schedule=$(read_backup_setting "$script_file" schedule)
            local schedule_label=$(read_backup_setting "$script_file" schedule_label)

            # Validate the integrity of this script
            local existing_script_prefix="${script_filename%%_*}"
            local generated_script_prefix=$(echo -n "$creation_date-$backup_domain-$cron_expression-$retention_period-$remote_location-$rclone_remote-$backup_type" | md5sum | awk '{print $1}') # used to prefix the backup script

            if [ "$existing_script_prefix" != "$generated_script_prefix" ]; then
                continue # There is no match, move to next iteration
            fi

            # Extract backup_time from the cron_expression
            hour=$(echo "$cron_expression" | awk '{print $2}')
            minute=$(echo "$cron_expression" | awk '{print $1}')
            # Hourly jobs repeat from a first hour ( "2-23/4" ) or run every hour ( "*" ).
            hour="${hour%%-*}"
            [ "$hour" != "*" ] || hour=0
            # Force base-10 interpretation to avoid octal conversion errors with 08 and 09
            backup_time=$(printf "%02d:%02d" "$((10#$hour))" "$((10#$minute))")

            # Determine the backup frequency. Newer backups bake in a "schedule"
            # value; older ones are classified from the cron expression.
            if [ -n "$schedule" ]; then
                case "$schedule" in
                monthly-last) backup_frequency="monthly" ;;
                *) backup_frequency="$schedule" ;;
                esac
            else
                # Extract backup frequency from cron_expression
                IFS=" " read -r -a cron_expression_parts <<<"$cron_expression"
                # Determine the frequency
                day="${cron_expression_parts[2]}"
                month="${cron_expression_parts[3]}"
                day_of_the_week="${cron_expression_parts[4]}"
                if [[ "$day" = "*" && "$month" = "*" && "$day_of_the_week" = "*" ]]; then
                    backup_frequency="daily"
                elif [[ "$day" = "*" && "$month" = "*" ]]; then
                    backup_frequency="weekly"
                else
                    backup_frequency="monthly"
                fi
            fi

            # Prefer the baked human-readable label for display; fall back to the
            # plain frequency for backups created before schedule metadata existed
            local display_schedule="$backup_frequency"
            if [ -n "$schedule_label" ]; then
                display_schedule="$schedule_label"
            fi

            # Build a friendly display label. The mysqldump driver gets an
            # explicit suffix so users can tell at a glance which database
            # backend a database/full backup is using. wpcli is the default
            # and stays implicit to keep the listing tidy.
            local baked_driver=$(read_backup_setting "$script_file" db_driver)
            local display_backup_type="$backup_type"
            if [[ "$backup_type" == "database" || "$backup_type" == "full" ]] \
                && [ "$baked_driver" == "mysqldump" ]; then
                display_backup_type="${backup_type} (mysqldump)"
            fi

            # Store the extracted details in arrays
            backup_statuses+=("$backup_status")
            backup_scripts+=("$script_file")
            backup_types+=("$backup_type")
            backup_type_labels+=("$display_backup_type")
            backup_cron_expressions+=("$cron_expression")
            backup_hashes+=("$backup_hash")
            backup_names+=("${backup_domain} ${backup_frequency} backup at ${backup_time} to ${rclone_remote}")
            backup_schedules+=("$display_schedule")
            backup_domains+=("$backup_domain")
            backup_paths+=("$backup_path")
            remote_locations+=("$remote_location")
            rclone_remotes+=("$rclone_remote")
            retention_periods+=("$retention_period")

        fi
    done

    # Check if any backups were found
    if [ "${#backup_names[@]}" -eq 0 ]; then
        echo -e "${YELLOW}The existing backup scripts are either deleted or corrupt, check /cron_scripts folder to confirm.${RESET}"
        return
    fi

    if [ $backup_already_selected == false ]; then
        # Display the list of available backups for selection
        echo -e "${BOLD}${UNDERLINE}Available Backups: ${RESET}"
        for i in "${!backup_names[@]}"; do
            # Prepare a bullet point with a different color depending on backup status
            if [[ "${backup_statuses[i]}" == "Active" ]]; then
                bullet="${GREEN}●${RESET}"
            else
                bullet="${YELLOW}●${RESET}"
            fi
            index=$((i + 1)) # Increment the index by 1
            echo -e "$bullet $index. ${backup_names[i]} [${backup_type_labels[i]}]"
        done

        # Ask the user to select a backup for detailed management
        read -p "$(echo -e "${BOLD}${BLUE}Select a backup to manage (or 'q' to go back): ${RESET}")" choice

        if [ "${choice,,}" == "q" ]; then
            clear_screen "force"
            return
        fi

        # Validate the user's choice
        if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -le 0 ] || [ "$choice" -gt "${#backup_names[@]}" ]; then
            echo -e "${RED}Invalid choice. Please enter a valid number.${RESET}"
            return
        fi
    fi

    # Display details and management options for the selected backup

    local selected_backup_index
    if [ $backup_already_selected != false ]; then
        selected_backup_index=$backup_already_selected
    else
        selected_backup_index=$((choice - 1))
    fi

    local selected_backup_status="${backup_statuses[selected_backup_index]}"
    local selected_backup_script="${backup_scripts[selected_backup_index]}"
    local selected_backup_type="${backup_types[selected_backup_index]}"
    local selected_backup_type_label="${backup_type_labels[selected_backup_index]}"
    local selected_backup_cron_expression="${backup_cron_expressions[selected_backup_index]}"
    local selected_backup_hash="${backup_hashes[selected_backup_index]}"
    local selected_backup_name="${backup_names[selected_backup_index]}"
    local selected_backup_schedule="${backup_schedules[selected_backup_index]}"
    local selected_backup_domain="${backup_domains[selected_backup_index]}"
    local selected_backup_path="${backup_paths[selected_backup_index]}"
    local selected_backup_remote_location="${remote_locations[selected_backup_index]}"
    local selected_backup_rclone_remote="${rclone_remotes[selected_backup_index]}"
    local selected_backup_retention_period="${retention_periods[selected_backup_index]}"

    save_cursor_position "alt" # Save cursor position ( used for enable/disable/return to clear everything up to this point )
    # Only clear screen if the a backup is not already selected
    if [ $backup_already_selected == false ]; then
        clear_screen "force"
    fi

    echo -e "${BOLD}${UNDERLINE}Available Backups > Backup Details:${RESET}"
    if [ "$selected_backup_status" == "Active" ]; then
        echo -e "${BOLD}Backup Status:${RESET} ${GREEN}$selected_backup_status${RESET}"
    else
        echo -e "${BOLD}Backup Status:${RESET} ${YELLOW}$selected_backup_status${RESET}"
    fi
    echo -e "${BOLD}Backup Type:${RESET} ${BLUE}$selected_backup_type_label${RESET}"
    echo -e "${BOLD}Backup ID:${RESET} $selected_backup_hash"
    echo -e "${BOLD}Backup Name:${RESET} ${RESET} $selected_backup_name"
    echo -e "${BOLD}Backup Schedule:${RESET} $selected_backup_schedule"
    echo -e "${BOLD}Backup Domain:${RESET} $selected_backup_domain"
    echo -e "${BOLD}Backup Path:${RESET} $selected_backup_path"
    echo -e "${BOLD}Remote Location:${RESET} $selected_backup_remote_location"
    echo -e "${BOLD}Rclone Remote:${RESET} $selected_backup_rclone_remote"
    echo -e "${BOLD}Retention Period:${RESET} $selected_backup_retention_period days"
    local selected_backup_scheduler=$(job_scheduler "$selected_backup_script")
    if [ "$selected_backup_scheduler" != "root" ]; then
        echo -e "${BOLD}Schedule Runs From:${RESET} $([ "$selected_backup_scheduler" == "manual" ] && echo "your hosting panel" || echo "your crontab")"
        echo -e "${BOLD}Last Scheduled Run:${RESET} $(last_scheduled_run "$selected_backup_script")"
    fi
    echo ""

    save_cursor_position

    # Save the original PS3 value
    local original_ps3="$PS3"
    while true; do
        # Ask the user for further actions (e.g., delete, enable, disable)
        options=("Enable" "Delete" "View/restore remote backups" "Return to the previous menu")
        if [ "$selected_backup_status" == "Active" ]; then
            options=("Disable" "Delete" "View/restore remote backups" "Return to the previous menu")
        elif [ "$selected_backup_status" == "Hosting panel" ]; then
            options=("Show the cron line" "Delete" "View/restore remote backups" "Return to the previous menu")
        fi

        PS3="$(echo -e "${BOLD}${BLUE}Type the desired option number to continue: ${RESET}")"
        select choice in "${options[@]}"; do
            case "$choice" in
            "Disable")
                # Remove the associated cron line from wherever the job is scheduled
                # ( current or legacy cron file, or the user's crontab ).
                if ! schedule_remove "$selected_backup_cron_expression" "$selected_backup_script" "$selected_backup_scheduler"; then
                    restore_cursor_position
                    echo -e "${RED}'$selected_backup_name' could not be disabled; its schedule is unchanged.${RESET}"
                    break
                fi

                restore_cursor_position "alt"
                clear_screen "force"
                echo -e "${BOLD}${GREEN}'$selected_backup_name'${RESET} ${GREEN}has been disabled successfully.${RESET}"
                manage_automated_backups "$selected_backup_index" # Reload this function with the current backup pre-selected
                return
                ;;
            "Enable")
                # Same writer as creation: quoted path, write lock, duplicate check.
                if ! schedule_install "$selected_backup_cron_expression" "$selected_backup_script" "$selected_backup_scheduler"; then
                    restore_cursor_position
                    echo -e "${RED}'$selected_backup_name' could not be enabled; see the message above.${RESET}"
                    break
                fi

                restore_cursor_position "alt"
                clear_screen "force"
                echo -e "${BOLD}${GREEN}'$selected_backup_name'${RESET} ${GREEN}has been enabled successfully.${RESET}"
                manage_automated_backups "$selected_backup_index" # Reload this function with the current backup pre-selected
                return
                ;;
            "Show the cron line")
                restore_cursor_position
                print_manual_schedule "$selected_backup_cron_expression" "$selected_backup_script"
                echo -e "Last scheduled run: $(last_scheduled_run "$selected_backup_script"). Remove the line from your panel to stop this backup."
                echo ""
                ;;
            "Delete")
                echo ""
                echo -e "${RED_BG}---------------------------------------------------------------------------${RESET}"
                echo -e "${RED_BG}--------------------------- PROCEED WITH CAUTION --------------------------${RESET}"
                echo -e "${RED_BG}---------------------------------------------------------------------------${RESET}"
                echo -e "${RED_BG}-------------- If you choose to delete this automated backup --------------${RESET}"
                echo -e "${RED_BG}----------- you'll lose access to the backup restoration feature ----------${RESET}"
                echo -e "${RED_BG}---------- and any management features associated with the backup ---------${RESET}"
                echo -e "${RED_BG}---------------------------------------------------------------------------${RESET}"
                echo ""
                echo -e "${BOLD}${YELLOW}NOTE: ${RESET}You backup files on the remote server will not be effected.${RESET}"
                echo ""

                # Confirm with the user before deleting the backup
                read -p "$(echo -e "${BOLD}${RED}Choose an action (c: Confirm deletion, b: Bail out): ${RESET}")" confirm
                if [ "${confirm,,}" == "c" ]; then
                    # Unschedule first: a cron line left pointing at a deleted job
                    # would fail on every run.
                    if ! schedule_remove "$selected_backup_cron_expression" "$selected_backup_script" "$selected_backup_scheduler"; then
                        restore_cursor_position
                        echo -e "${RED}'$selected_backup_name' was not deleted: its schedule could not be removed.${RESET}"
                        break
                    fi

                    # Remove the backup script file and its success record for monitoring
                    local selected_status_dir="${STATUS_DIR:-$(dirname -- "$(operator_path "$LOG_FILE")")/status}"
                    priv rm -f "$selected_backup_script"
                    priv rm -f -- "$selected_status_dir/$(basename "$selected_backup_script").json" "$selected_status_dir/$(basename "$selected_backup_script").scheduled"

                    clear_screen "force"
                    echo -e "${BOLD}${GREEN}'$selected_backup_name'${RESET} ${GREEN}has been deleted successfully.${RESET}"
                    if [ "$selected_backup_scheduler" == "manual" ]; then
                        echo -e "${YELLOW}Remove its cron job from your hosting panel too ( the line running $(basename "$selected_backup_script") ).${RESET}"
                    fi
                    update_definitions_state
                    manage_automated_backups
                    return

                else
                    restore_cursor_position
                    echo -e "${BOLD}${YELLOW}'$selected_backup_name'${RESET} ${YELLOW}deletion has been aborted.${RESET}"
                    echo ""
                fi
                ;;
            "View/restore remote backups")

                # Resolve WHERE this restore lands ( live origin or a staging
                # target ) before doing anything. On abort ( user bailed or a
                # safety guard tripped ) leave the printed reason on screen and
                # fall back to the menu.
                if ! select_restore_destination "$selected_backup_path" "$selected_backup_domain" "$selected_backup_script" "$selected_backup_type"; then
                    echo ""
                    break
                fi

                if [ $selected_backup_type == "incremental" ]; then

                    echo ""
                    echo -e "${YELLOW}Pulling remote incremental backups ...${RESET}"
                    echo ""

                    # Extract repo password from backup file ( may not have double quotes )
                    local restic_password
                    restic_password=$(read_restic_password "$selected_backup_script") || return 1

                    # List existing snapshots
                    RESTIC_PASSWORD="${restic_password}" sudo --preserve-env=RESTIC_PASSWORD restic -r "rclone:${selected_backup_rclone_remote}:${selected_backup_remote_location}" snapshots || return 1

                    # Ask the user to select a backup for restoration
                    read -p "$(echo -e "${BOLD}${BLUE}Enter the ID of the backup you'd like to restore ( or q to go back ): ${RESET}")" selected_remote_backup

                    # Go back if the user typed q
                    if [ "${selected_remote_backup,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Confirm with the user before restoring the backup
                    echo ""
                    echo -e "You selected: ${BOLD}$selected_remote_backup${RESET}"
                    echo -e "Choose a restore approach:"
                    echo -e "${BOLD}${YELLOW}1. ${RESET}Restore only ${RESET}( write the backup over the target; keep any existing files not in the backup )"
                    echo -e "${BOLD}${YELLOW}2. ${RESET}Clear and restore ${RESET}( empty the target directory first, then restore — an exact copy of the backup )"

                    read -p "$(echo -e "${BOLD}${BLUE}Enter the number of your choice (1/2)${RESET} ${BLUE}( or q to go back ): ${RESET}")" restore_approach_choice

                    # Go back if the user typed q
                    if [ "${restore_approach_choice,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Handle user restore choice
                    if [[ $restore_approach_choice == "1" || $restore_approach_choice == "2" ]]; then
                        restore_cursor_position

                        # A pre-restore backup only protects the live site, so it
                        # is pointless ( and would waste remote space ) when the
                        # restore is aimed at a staging target.
                        if [ "$RESTORE_MODE" == "origin" ]; then
                            # Show a pre-restore backup notice
                            echo ""
                            echo -e "${YELLOW}Taking a pre-restore backup ...${RESET}"
                            # Take a backup using backup script with the arg "restore" to indicate this is a pre-restore backup
                            # Abort the restore if the pre-restore backup did not succeed ( protects the live site )
                            if ! priv bash "$selected_backup_script" "restore"; then
                                restore_cursor_position
                                echo -e "${RED}Pre-restore backup failed. Restore aborted to protect your site.${RESET}"
                                echo ""
                                break
                            fi
                        fi

                        # Keep the staging site's own wp-config.php ( with its
                        # staging DB credentials ) safe across the file restore.
                        stash_staging_wpconfig

                        # Show a restoration notice
                        echo ""
                        echo -e "${YELLOW}Restoring${RESET} ${BOLD}${YELLOW}$selected_remote_backup${RESET} ${YELLOW}to:${RESET} ${BOLD}${YELLOW}$RESTORE_TARGET_PATH${RESET}"

                        # Both modes restore only the selected site's subtree.
                        # The separate private SQL source must never be replayed
                        # into its original absolute path as a side effect.
                        local restore_work
                        restore_work=$(mktemp -d "$(work_directory)"/rclone-restore-files.XXXXXXXXXX)
                        chmod 700 "$restore_work"
                        if ! RESTIC_PASSWORD="${restic_password}" sudo --preserve-env=RESTIC_PASSWORD restic -r "rclone:${selected_backup_rclone_remote}:${selected_backup_remote_location}" restore "${selected_remote_backup}:${selected_backup_path%/}" --target "$restore_work/tree"; then
                            rm -rf -- "$restore_work"
                            return 1
                        fi
                        tar -cf "$restore_work/files.tar" -C "$restore_work/tree" . || return 1
                        if ! restore_archive_files "$restore_work/files.tar" "$([ "$restore_approach_choice" == 2 ] && echo true || echo false)"; then
                            rm -rf -- "$restore_work"
                            return 1
                        fi
                        rm -rf -- "$restore_work"
                        restore_incremental_database_file "$selected_backup_script" "$selected_remote_backup" "rclone:${selected_backup_rclone_remote}:${selected_backup_remote_location}" "$restic_password" || return 1
                    else
                        restore_cursor_position
                        echo -e "${YELLOW}restore has been aborted.${RESET}"
                        echo ""
                        break # skip the shared import/success steps below
                    fi
                elif [ "$selected_backup_type" == "database" ]; then

                    echo ""
                    echo -e "${YELLOW}Pulling remote database backups count & total size...${RESET}"

                    # Show backups size and count
                    echo ""
                    priv rclone size "${selected_backup_rclone_remote}":"${selected_backup_remote_location}" --include "${selected_backup_hash}_*"

                    echo ""
                    echo -e "${YELLOW}Pulling remote database backups list...${RESET}"

                    # Capture the list of backup files
                    local backup_list_output=$(priv rclone ls "${selected_backup_rclone_remote}":"${selected_backup_remote_location}" --include "${selected_backup_hash}_*")

                    # Check if the backup list is empty
                    if [ -z "$backup_list_output" ]; then
                        restore_cursor_position
                        echo -e "${YELLOW}No remote database backups found.${RESET}"
                        echo ""
                        break # break out of the select statement to restart the while loop
                    fi

                    # Capture the list of remote backup files
                    local remote_backup_files=()
                    local remote_backup_lines=()
                    while IFS= read -r line; do
                        # Remove leading spaces from the line
                        line="${line#"${line%%[![:space:]]*}"}"

                        # Extract the size and filename from the line
                        local remote_backup_size="${line%% *}" # Extract size (everything before the first space)
                        local remote_backup_name="${line#* }"  # Extract filename (everything after the first space)

                        # Remove the MD5 prefix from remote_backup_name
                        local noprefix_remote_backup_name="${remote_backup_name#*_}"

                        # Extract the date and time from the filename ( database backups end in .sql.gz )
                        if [[ "$noprefix_remote_backup_name" =~ ([0-9]{2}-[0-9]{2}-[0-9]{4})_([0-9]{2}-[0-9]{2}).*\.sql\.gz ]]; then
                            backup_file_date="${BASH_REMATCH[1]}"
                            backup_file_time="${BASH_REMATCH[2]//-/:}"

                            # Format the time to display in 12-hour format with AM/PM
                            backup_file_time=$(date -d "$backup_file_time" +"%I:%M%p")

                            # Format the size in a human-readable format (MB, GB, etc.)
                            backup_size_readable=$(numfmt --to=iec --suffix=B --format="%.2f" "$remote_backup_size")

                            # Add the formatted line to the remote_backup_files array
                            remote_backup_files+=("$remote_backup_name")
                            remote_backup_lines+=("$backup_file_date $backup_file_time $backup_size_readable $noprefix_remote_backup_name")
                        fi
                    done <<<"$backup_list_output"

                    # Display the backup list as a table with aligned headers
                    echo ""
                    echo -e "${BOLD}${YELLOW}#   Date        Time     Size     Name${RESET}"
                    # Calculate the maximum length of the index numbers to align them properly
                    local max_index_length="${#remote_backup_lines[@]}"
                    while ((max_index_length > 0)); do
                        max_index_length=$((max_index_length / 10))
                        local index_length=$((index_length + 1))
                    done

                    for ((i = 0; i < ${#remote_backup_lines[@]}; i++)); do
                        # Calculate the padding for the index numbers
                        local padding_length=$((index_length - ${#i}))
                        local padding=""
                        for ((j = 0; j < padding_length; j++)); do
                            padding+=" "
                        done
                        local item_index=$((i + 1))
                        echo -e "${BOLD}${YELLOW}${padding}${item_index}. ${RESET}${remote_backup_lines[i]}"
                    done | column -t

                    # Ask the user to select a backup for restoration
                    read -p "$(echo -e "${BOLD}${BLUE}Enter the number of the backup to restore (1-${#remote_backup_lines[@]}) ${BLUE}( or q to go back ): ${RESET}")" restore_choice

                    # Go back if the user typed q
                    if [ "${restore_choice,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Validate the user's choice
                    if [[ ! "$restore_choice" =~ ^[0-9]+$ ]] || [ "$restore_choice" -lt 1 ] || [ "$restore_choice" -gt "${#remote_backup_lines[@]}" ]; then
                        restore_cursor_position
                        echo -e "${RED}Invalid choice. Please enter a valid number.${RESET}"
                        break # break out of the select statement to restart the while loop
                    fi

                    # Get the selected backup based on the user's choice
                    local selected_remote_backup="${remote_backup_files[restore_choice - 1]}"

                    # Confirm with the user before restoring the database
                    echo ""
                    echo -e "You selected: ${BOLD}$selected_remote_backup${RESET}"
                    if [ "$RESTORE_MODE" == "origin" ]; then
                        echo -e "${BOLD}${YELLOW}NOTE: ${RESET}${YELLOW}This overwrites the live database for '${selected_backup_domain}'. Site files are NOT touched.${RESET}"
                    else
                        echo -e "${BOLD}${YELLOW}NOTE: ${RESET}${YELLOW}This imports into the target database at '${RESTORE_TARGET_PATH}'. The source ( live ) site is NOT touched.${RESET}"
                    fi
                    read -p "$(echo -e "${BOLD}${BLUE}Proceed with the database restore? (y/n)${RESET} ${BLUE}( or q to go back ): ${RESET}")" db_restore_confirm

                    # Go back if the user typed q
                    if [ "${db_restore_confirm,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Handle the user's restore choice
                    if [[ "${db_restore_confirm,,}" == "y" || "${db_restore_confirm,,}" == "yes" ]]; then
                        restore_cursor_position

                        # A pre-restore backup only protects the live database, so
                        # skip it when importing into a staging target.
                        if [ "$RESTORE_MODE" == "origin" ]; then
                            # Show a pre-restore backup notice
                            echo ""
                            echo -e "${YELLOW}Taking a pre-restore database backup ...${RESET}"
                            # Take a backup using backup script with the arg "restore" to indicate this is a pre-restore backup
                            # Abort the restore if the pre-restore backup did not succeed ( protects the live database )
                            if ! priv bash "$selected_backup_script" "restore"; then
                                restore_cursor_position
                                echo -e "${RED}Pre-restore backup failed. Restore aborted to protect your database.${RESET}"
                                echo ""
                                break
                            fi
                        fi

                        # Show a restoration notice
                        echo ""
                        echo -e "${YELLOW}Restoring ${RESET}${BOLD}${YELLOW}$selected_remote_backup${RESET} ${YELLOW}to${RESET} ${BOLD}${YELLOW}$RESTORE_TARGET_PATH${RESET}"
                        # Pull the compressed database backup from remote
                        local compressed_sql
                        compressed_sql=$(mktemp "$(work_directory)"/rclone-restore-compressed.XXXXXXXXXX)
                        RESTORE_SQL_FILE=$(mktemp "$(work_directory)"/rclone-restore-db.XXXXXXXXXX)
                        chmod 600 "$compressed_sql" "$RESTORE_SQL_FILE"
                        if ! priv rclone copyto --progress "${selected_backup_rclone_remote}:${selected_backup_remote_location}${selected_remote_backup}" "$compressed_sql" ||
                           ! gzip -dc -- "$compressed_sql" > "$RESTORE_SQL_FILE"; then
                            rm -f -- "$compressed_sql" "$RESTORE_SQL_FILE"
                            RESTORE_SQL_FILE=''
                            return 1
                        fi
                        rm -f -- "$compressed_sql"

                    else
                        restore_cursor_position
                        echo -e "${BOLD}${YELLOW}'$selected_remote_backup'${RESET} ${YELLOW}restoration has been aborted.${RESET}"
                        echo ""
                        break
                    fi
                else

                    echo ""
                    echo -e "${YELLOW}Pulling remote backups count & total size...${RESET}"

                    # Show backups size and count
                    echo ""
                    priv rclone size "${selected_backup_rclone_remote}":"${selected_backup_remote_location}" --include "${selected_backup_hash}_*"

                    echo ""
                    echo -e "${YELLOW}Pulling remote backups list...${RESET}"

                    # Capture the list of backup files
                    local backup_list_output=$(priv rclone ls "${selected_backup_rclone_remote}":"${selected_backup_remote_location}" --include "${selected_backup_hash}_*")

                    # Check if the backup list is empty
                    if [ -z "$backup_list_output" ]; then
                        restore_cursor_position
                        echo -e "${YELLOW}No remote backups found.${RESET}"
                        echo ""
                        break # break out of the select statement to restart the while loop
                    fi

                    # Capture the list of remote backup files
                    local remote_backup_files=()
                    local remote_backup_lines=()
                    while IFS= read -r line; do
                        # Remove leading spaces from the line
                        line="${line#"${line%%[![:space:]]*}"}"

                        # Extract the size and filename from the line
                        local remote_backup_size="${line%% *}" # Extract size (everything before the first space)
                        local remote_backup_name="${line#* }"  # Extract filename (everything after the first space)

                        # Remove the MD5 prefix from remote_backup_name
                        local noprefix_remote_backup_name="${remote_backup_name#*_}"

                        # Extract the date and time from the filename
                        if [[ "$noprefix_remote_backup_name" =~ ([0-9]{2}-[0-9]{2}-[0-9]{4})_([0-9]{2}-[0-9]{2}).*\.tar\.gz ]]; then
                            backup_file_date="${BASH_REMATCH[1]}"
                            backup_file_time="${BASH_REMATCH[2]//-/:}"

                            # Format the time to display in 12-hour format with AM/PM
                            backup_file_time=$(date -d "$backup_file_time" +"%I:%M%p")

                            # Format the size in a human-readable format (MB, GB, etc.)
                            backup_size_readable=$(numfmt --to=iec --suffix=B --format="%.2f" "$remote_backup_size")

                            # Increment the index for numbering the options
                            if [ $index == 1 ]; then
                                backup_file_date="$backup_file_date-15455"
                            fi
                            # Add the formatted line to the remote_backup_files array
                            remote_backup_files+=("$remote_backup_name")
                            remote_backup_lines+=("$backup_file_date $backup_file_time $backup_size_readable $noprefix_remote_backup_name")
                        fi
                    done <<<"$backup_list_output"

                    # Display the backup list as a table with aligned headers
                    echo ""
                    echo -e "${BOLD}${YELLOW}#   Date        Time     Size     Name${RESET}"
                    # Calculate the maximum length of the index numbers to align them properly
                    local max_index_length="${#remote_backup_lines[@]}"
                    while ((max_index_length > 0)); do
                        max_index_length=$((max_index_length / 10))
                        local index_length=$((index_length + 1))
                    done

                    for ((i = 0; i < ${#remote_backup_lines[@]}; i++)); do
                        # Calculate the padding for the index numbers
                        local padding_length=$((index_length - ${#i}))
                        local padding=""
                        for ((j = 0; j < padding_length; j++)); do
                            padding+=" "
                        done
                        local item_index=$((i + 1))
                        echo -e "${BOLD}${YELLOW}${padding}${item_index}. ${RESET}${remote_backup_lines[i]}"
                    done | column -t

                    # Ask the user to select a backup for restoration
                    read -p "$(echo -e "${BOLD}${BLUE}Enter the number of the backup to restore (1-${#remote_backup_lines[@]}) ${BLUE}( or q to go back ): ${RESET}")" restore_choice

                    # Validate the user's choice
                    if [[ ! "$restore_choice" =~ ^[0-9]+$ ]] || [ "$restore_choice" -lt 1 ] || [ "$restore_choice" -gt "${#remote_backup_lines[@]}" ]; then
                        restore_cursor_position
                        echo -e "${RED}Invalid choice. Please enter a valid number.${RESET}"
                        break # break out of the select statement to restart the while loop
                    fi

                    # Go back if the user typed q
                    if [ "${restore_choice,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Get the selected backup based on the user's choice
                    local selected_remote_backup="${remote_backup_files[restore_choice - 1]}"

                    # Confirm with the user before restoring the backup
                    echo ""
                    echo -e "You selected: ${BOLD}$selected_remote_backup${RESET}"
                    echo -e "Choose a restore approach:"
                    echo -e "${BOLD}${YELLOW}1. ${RESET}Restore only ${RESET}( write the backup over the target; keep any existing files not in the backup )"
                    echo -e "${BOLD}${YELLOW}2. ${RESET}Clear and restore ${RESET}( empty the target directory first, then restore — an exact copy of the backup )"

                    read -p "$(echo -e "${BOLD}${BLUE}Enter the number of your choice (1/2)${RESET} ${BLUE}( or q to go back ): ${RESET}")" restore_approach_choice
                    # Go back if the user typed q
                    if [ "${restore_approach_choice,,}" == "q" ]; then
                        restore_cursor_position
                        break # break out of the select statement to restart the while loop
                    fi

                    # Handle user restore choice
                    if [[ $restore_approach_choice == "1" || $restore_approach_choice == "2" ]]; then
                        restore_cursor_position

                        # A pre-restore backup only protects the live site, so skip
                        # it when the restore is aimed at a staging target.
                        if [ "$RESTORE_MODE" == "origin" ]; then
                            # Show a pre-restore backup notice
                            echo ""
                            echo -e "${YELLOW}Taking a pre-restore backup ...${RESET}"
                            # Take a backup using backup script with the arg "restore" to indicate this is a pre-restore backup
                            # Abort the restore if the pre-restore backup did not succeed ( protects the live site )
                            if ! priv bash "$selected_backup_script" "restore"; then
                                restore_cursor_position
                                echo -e "${RED}Pre-restore backup failed. Restore aborted to protect your site.${RESET}"
                                echo ""
                                break
                            fi
                        fi

                        # Show a restoration notice
                        echo ""
                        echo -e "${YELLOW}Restoring ${RESET}${BOLD}${YELLOW}$selected_remote_backup${RESET} ${YELLOW}to${RESET} ${BOLD}${YELLOW}$RESTORE_TARGET_PATH${RESET}"
                        # Pull the backup from remote
                        local restore_archive
                        restore_archive=$(mktemp "$(work_directory)"/rclone-restore-archive.XXXXXXXXXX)
                        chmod 600 "$restore_archive"
                        priv rclone copyto --progress "${selected_backup_rclone_remote}:${selected_backup_remote_location}${selected_remote_backup}" "$restore_archive" || return 1

                        # Keep the staging site's own wp-config.php ( with its
                        # staging DB credentials ) safe across the file restore.
                        stash_staging_wpconfig

                        local restore_dump_hash=''
                        [ "$selected_backup_type" != full ] || restore_dump_hash="$selected_backup_hash"
                        if ! restore_archive_files "$restore_archive" "$([ "$restore_approach_choice" == 2 ] && echo true || echo false)" "$restore_dump_hash"; then
                            rm -f -- "$restore_archive"
                            return 1
                        fi
                        rm -f -- "$restore_archive"

                    else
                        restore_cursor_position
                        echo -e "${BOLD}${YELLOW}'$selected_remote_backup'${RESET} ${YELLOW}restoration has been aborted.${RESET}"
                        echo ""
                        break # skip the shared import/success steps below
                    fi
                fi

                # Put the staging site's own wp-config.php back ( no-op for origin
                # restores and for restores that did not overwrite one ) so the
                # import and URL rewrite below run against the staging database.
                restore_staging_wpconfig || return 1

                # Import the dump into the resolved database — origin ( baked
                # driver ), the staging site's wp-config, or explicit staging
                # credentials. Files-only backups are skipped inside the helper.
                run_restore_db_import "$selected_backup_type" "$selected_backup_script" "$selected_backup_hash" || return 1

                # For a WordPress staging restore, repoint the site URL from the
                # origin's ( just imported ) to the captured staging URL so the
                # staged copy never resolves to the live domain.
                maybe_wp_search_replace || return 1

                # The rewrite commands printed for the site owner must stay on screen.
                if [ "${RESTORE_PENDING_STEPS:-false}" == true ]; then
                    echo ""
                    echo -e "${BOLD}${YELLOW}Files and database restored. Run the commands above before using the copy.${RESET}"
                    echo ""
                    read -p "$(echo -e "${BLUE}Press Enter to return to the menu: ${RESET}")" _
                    manage_automated_backups
                    return
                fi

                clear_screen "force"
                # Show a success message
                echo -e "${BOLD}${GREEN}Restore successfully completed.${RESET}"
                echo ""
                manage_automated_backups
                return
                ;;
            "Return to the previous menu")
                restore_cursor_position "alt"
                clear_screen "force"
                manage_automated_backups
                return
                ;;
            *)
                restore_cursor_position
                echo -e "${RED}Invalid action. Please choose a valid action.${RESET}"
                ;;
            esac
            break
        done
    done

    # Restore the original PS3 value
    PS3="$original_ps3"
}
