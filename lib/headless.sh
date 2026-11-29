#!/bin/bash

# Headless / non-interactive mode: create one backup straight from CLI flags.

# Print headless usage to stderr ( optionally prefixed with an error message ).
headless_usage() {
    [ -n "$1" ] && echo "Error: $1" >&2
    cat >&2 <<'USAGE'

Usage: sudo bash config.sh --domain <d> --type <t> --frequency <f> \
       --time <HH:MM> --retention <n> --remote <r> --location <loc> [options]
       ( without sudo it runs in user mode: see "Running without root" in the readme )

Required:
  --domain     <domain>   site domain or identifier ( stored, or new together with --path )
  --type       <type>     full | incremental | database | files
  --frequency  <freq>     daily | weekly | monthly | hourly
  --time       <HH:MM>    backup time in the SERVER's timezone ( eg; 02:00 )
  --retention  <days>     3 | 7 | 30 | 90 | 180
  --remote     <name>     rclone remote name
  --location   <path>     backup location on the remote

Conditional / optional:
  --path       <path>     path; required when --domain is new. Must point at
                          a WordPress install for full/incremental/database;
                          can be any directory for --type files.
  --day        <day>      required for weekly ( monday..sunday ) and monthly
                          ( 1..28 or last ); not allowed with daily or hourly
  --every      <hours>    required for hourly: 1, 2, 3, 4, 6, 8 or 12; --time
                          is the first run of the day
  --exclude    <list>     comma-separated paths, or "none"; omit to
                          auto-detect cache / junk folders
  --password-file <file>  required for --type incremental: a root-owned file
                          ( mode 600 ) holding the restic password
  --password   <pass>     the same password as an argument ( older scripts;
                          other users can read it while the command runs )
  --db-driver  <drv>      wpcli ( default; reads wp-config.php ), mysqldump
                          ( for non-WP databases or when wp-cli is unavailable ),
                          or wpconfig ( reads the login from wp-config.php as
                          text and dumps with mysqldump; never runs site PHP )
  --db-name    <name>     required when --db-driver mysqldump
  --db-user    <user>     required when --db-driver mysqldump
  --db-pass-file <file>   required when --db-driver mysqldump: a file you own
                          ( root with sudo ), mode 600, holding the password
  --db-pass    <pass>     the same password as an argument ( older scripts )
  --db-host    <host>     mysqldump host ( default: localhost )
  --php-binary <path>     explicit site PHP CLI for scheduled WordPress backups
  --scheduler  <where>    user mode only: crontab ( default; added and checked )
                          or manual ( prints the line to add in a hosting panel )
  --no-initial            don't run the first backup now; let the schedule
                          take it ( default: run the first backup immediately )
  --yes                   assume yes to confirmations
USAGE
}

# Create one backup non-interactively from --flag value arguments.
# Returns 2 on any invalid/missing flag, otherwise the exit code of the
# shared generation core.
run_headless() {
    BACKUP_DOMAIN="" BACKUP_TYPE="" BACKUP_FREQUENCY="" BACKUP_DAY="" BACKUP_INTERVAL=""
    BACKUP_TIME="" RETENTION_PERIOD="" BACKUP_REMOTE="" REMOTE_BACKUP_LOCATION=""
    BACKUP_PASS="" EXCLUDED_ITEMS="" ASSUME_YES=false SKIP_INITIAL=false
    DB_DRIVER="wpcli" DB_NAME="" DB_USER="" DB_PASS="" DB_HOST="localhost"
    BACKUP_PHP_BINARY="" BACKUP_SCHEDULER=""
    local hl_path="" hl_day="" hl_exclude_set=false hl_db_driver_set=false
    local hl_password_file="" hl_db_pass_file=""
    local flag val

    # --- parse --flag value arguments ---
    while [ $# -gt 0 ]; do
        flag="$1"
        case "$flag" in
        --help | -h)
            headless_usage
            return 0
            ;;
        --yes)
            ASSUME_YES=true
            shift
            continue
            ;;
        --no-initial)
            SKIP_INITIAL=true
            shift
            continue
            ;;
        --domain | --path | --type | --frequency | --day | --every | --time | --retention | --remote | --location | --exclude | --password | --password-file | --db-driver | --db-name | --db-user | --db-pass | --db-pass-file | --db-host | --php-binary | --scheduler)
            if [ $# -lt 2 ]; then
                headless_usage "option $flag requires a value"
                return 2
            fi
            val="$2"
            shift 2
            ;;
        *)
            headless_usage "unknown option '$flag'"
            return 2
            ;;
        esac
        case "$flag" in
        --domain) BACKUP_DOMAIN="$val" ;;
        --path) hl_path="$val" ;;
        --type) BACKUP_TYPE="$val" ;;
        --frequency) BACKUP_FREQUENCY="$val" ;;
        --day) hl_day="$val" ;;
        --every) BACKUP_INTERVAL="$val" ;;
        --time) BACKUP_TIME="$val" ;;
        --retention) RETENTION_PERIOD="$val" ;;
        --remote) BACKUP_REMOTE="$val" ;;
        --location) REMOTE_BACKUP_LOCATION="$val" ;;
        --exclude)
            EXCLUDED_ITEMS="$val"
            hl_exclude_set=true
            ;;
        --password) BACKUP_PASS="$val" ;;
        --password-file) hl_password_file="$val" ;;
        --db-pass-file) hl_db_pass_file="$val" ;;
        --db-driver)
            DB_DRIVER="$val"
            hl_db_driver_set=true
            ;;
        --db-name) DB_NAME="$val" ;;
        --db-user) DB_USER="$val" ;;
        --db-pass) DB_PASS="$val" ;;
        --db-host) DB_HOST="$val" ;;
        --php-binary) BACKUP_PHP_BINARY="$val" ;;
        --scheduler) BACKUP_SCHEDULER="$val" ;;
        esac
    done

    # --- where the schedule lives: /etc/cron.d with root, chosen without root ---
    if is_user_mode; then
        BACKUP_SCHEDULER="${BACKUP_SCHEDULER:-crontab}"
        case "$BACKUP_SCHEDULER" in
        crontab | manual) ;;
        *)
            headless_usage "--scheduler must be crontab or manual"
            return 2
            ;;
        esac
    elif [ -n "$BACKUP_SCHEDULER" ]; then
        headless_usage "--scheduler applies only without root; with sudo, schedules go to /etc/cron.d"
        return 2
    fi

    # --- secrets from files ( arguments are visible to every local user in /proc ) ---
    if [ -n "$hl_password_file" ]; then
        [ -z "$BACKUP_PASS" ] || { headless_usage "use either --password or --password-file, not both"; return 2; }
        BACKUP_PASS=$(read_secret_file "$hl_password_file") || { headless_usage "--password-file must be a non-empty file owned by root and readable only by root ( chmod 600 )"; return 2; }
    fi
    if [ -n "$hl_db_pass_file" ]; then
        [ -z "$DB_PASS" ] || { headless_usage "use either --db-pass or --db-pass-file, not both"; return 2; }
        if is_user_mode; then
            DB_PASS=$(read_secret_file "$hl_db_pass_file") || { headless_usage "--db-pass-file must be a non-empty file owned by you and readable only by you ( chmod 600 )"; return 2; }
        else
            DB_PASS=$(read_secret_file "$hl_db_pass_file") || { headless_usage "--db-pass-file must be a non-empty file owned by root and readable only by root ( chmod 600 )"; return 2; }
        fi
    fi

    # --- required flags ---
    [ -n "$BACKUP_DOMAIN" ] || { headless_usage "--domain is required"; return 2; }
    [ -n "$BACKUP_TYPE" ] || { headless_usage "--type is required"; return 2; }
    [ -n "$BACKUP_FREQUENCY" ] || { headless_usage "--frequency is required"; return 2; }
    [ -n "$BACKUP_TIME" ] || { headless_usage "--time is required"; return 2; }
    [ -n "$RETENTION_PERIOD" ] || { headless_usage "--retention is required"; return 2; }
    [ -n "$BACKUP_REMOTE" ] || { headless_usage "--remote is required"; return 2; }
    [ -n "$REMOTE_BACKUP_LOCATION" ] || { headless_usage "--location is required"; return 2; }

    # Drop a single trailing slash from the location, matching the interactive prompt
    REMOTE_BACKUP_LOCATION="${REMOTE_BACKUP_LOCATION%/}"

    # --- value validation ( same rules as the interactive prompts ) ---
    case "$BACKUP_TYPE" in
    full | incremental | database | files) ;;
    *)
        headless_usage "--type must be full, incremental, database or files"
        return 2
        ;;
    esac
    case "$BACKUP_FREQUENCY" in
    daily | weekly | monthly | hourly) ;;
    *)
        headless_usage "--frequency must be daily, weekly, monthly or hourly"
        return 2
        ;;
    esac
    if [ "$BACKUP_FREQUENCY" == "hourly" ]; then
        if [[ ! "$BACKUP_INTERVAL" =~ ^(1|2|3|4|6|8|12)$ ]]; then
            headless_usage "--every must be 1, 2, 3, 4, 6, 8 or 12 with --frequency hourly"
            return 2
        fi
    elif [ -n "$BACKUP_INTERVAL" ]; then
        headless_usage "--every is only valid with --frequency hourly"
        return 2
    fi
    if [[ ! "$BACKUP_TIME" =~ ^[0-9]{2}:[0-9]{2}$ ]]; then
        headless_usage "--time must be HH:MM ( eg; 02:00 )"
        return 2
    fi
    if [[ ! "$RETENTION_PERIOD" =~ ^(3|7|30|90|180)$ ]]; then
        headless_usage "--retention must be 3, 7, 30, 90 or 180"
        return 2
    fi

    # --- incremental needs restic available and a password ---
    if [ "$BACKUP_TYPE" == "incremental" ]; then
        if is_user_mode; then
            headless_usage "--type incremental requires root ( run with sudo )"
            return 2
        fi
        if [ "$RESTIC_AVAILABLE" != true ]; then
            headless_usage "--type incremental requires restic to be installed"
            return 2
        fi
        if [ -z "$BACKUP_PASS" ]; then
            headless_usage "--password-file ( or --password ) is required for --type incremental"
            return 2
        fi
    fi

    # --- database driver validation ---
    # incremental and files do not use the database driver knob.
    if [[ "$BACKUP_TYPE" == "files" || "$BACKUP_TYPE" == "incremental" ]]; then
        if [ "$hl_db_driver_set" == true ] && [ "$DB_DRIVER" != "wpcli" ]; then
            headless_usage "--db-driver is not valid with --type $BACKUP_TYPE"
            return 2
        fi
        if [ -n "$DB_NAME$DB_USER$DB_PASS" ] || [ "$DB_HOST" != "localhost" ]; then
            headless_usage "--db-name / --db-user / --db-pass / --db-host are not valid with --type $BACKUP_TYPE"
            return 2
        fi
    fi
    case "$DB_DRIVER" in
    wpcli | wpconfig)
        if [ -n "$DB_NAME$DB_USER$DB_PASS" ] || [ "$DB_HOST" != "localhost" ]; then
            [ "$DB_DRIVER" == "wpcli" ] || { headless_usage "--db-name / --db-user / --db-pass / --db-host come from wp-config.php with --db-driver wpconfig"; return 2; }
        fi
        ;;
    mysqldump)
        [ -n "$DB_NAME" ] || { headless_usage "--db-name is required when --db-driver mysqldump"; return 2; }
        [ -n "$DB_USER" ] || { headless_usage "--db-user is required when --db-driver mysqldump"; return 2; }
        [ -n "$DB_PASS" ] || { headless_usage "--db-pass-file ( or --db-pass ) is required when --db-driver mysqldump"; return 2; }
        if [[ "$DB_PASS" == *$'\n'* ]]; then
            headless_usage "--db-pass must not contain a newline"
            return 2
        fi
        ;;
    *)
        headless_usage "--db-driver must be wpcli, mysqldump or wpconfig"
        return 2
        ;;
    esac

    # --- day: required for weekly / monthly, not allowed for daily or hourly ---
    case "$BACKUP_FREQUENCY" in
    daily | hourly)
        if [ -n "$hl_day" ]; then
            headless_usage "--day is not valid with --frequency $BACKUP_FREQUENCY"
            return 2
        fi
        BACKUP_DAY=""
        ;;
    weekly)
        if [ -z "$hl_day" ]; then
            headless_usage "--day is required for --frequency weekly"
            return 2
        fi
        case "${hl_day,,}" in
        monday) BACKUP_DAY="Monday" ;;
        tuesday) BACKUP_DAY="Tuesday" ;;
        wednesday) BACKUP_DAY="Wednesday" ;;
        thursday) BACKUP_DAY="Thursday" ;;
        friday) BACKUP_DAY="Friday" ;;
        saturday) BACKUP_DAY="Saturday" ;;
        sunday) BACKUP_DAY="Sunday" ;;
        *)
            headless_usage "--day must be a weekday name ( monday..sunday )"
            return 2
            ;;
        esac
        ;;
    monthly)
        if [ -z "$hl_day" ]; then
            headless_usage "--day is required for --frequency monthly"
            return 2
        fi
        if [ "${hl_day,,}" == "last" ]; then
            BACKUP_DAY="last"
        elif [[ "$hl_day" =~ ^[0-9]+$ ]] && [ "$hl_day" -ge 1 ] && [ "$hl_day" -le 28 ]; then
            BACKUP_DAY="$hl_day"
        else
            headless_usage "--day must be 1-28 or 'last' for --frequency monthly"
            return 2
        fi
        ;;
    esac

    # --- domain / path resolution ---
    local known_path
    known_path=$(resolve_domain_path "$BACKUP_DOMAIN")
    if [ -n "$known_path" ]; then
        # Domain already stored: --path is optional but must match if supplied
        if [ -n "$hl_path" ] && [ "${hl_path%/}" != "${known_path%/}" ]; then
            headless_usage "--path '$hl_path' does not match the stored path for '$BACKUP_DOMAIN' ( $known_path )"
            return 2
        fi
    else
        # New domain: validate the name format, the same as the interactive add
        local domain_pattern="^([a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$"
        if [[ ! "$BACKUP_DOMAIN" =~ $domain_pattern ]]; then
            headless_usage "'$BACKUP_DOMAIN' is not a valid domain name"
            return 2
        fi
        # --path is required for a new domain. For --type files the directory
        # just needs to exist; for the WP-centric types it must hold a
        # WordPress install ( wp-config.php discoverable via derive_wp_path ).
        if [ -z "$hl_path" ]; then
            headless_usage "--path is required for the new domain '$BACKUP_DOMAIN'"
            return 2
        fi
        if [[ ! "$hl_path" == /* ]]; then
            hl_path="/$hl_path"
        fi
        hl_path="${hl_path%/}"
        local resolved
        # For --type files or for any type using the mysqldump driver, --path
        # can be any directory ( no wp-config.php required ). The wpcli driver
        # ( default ) on database/full/incremental still requires a WP install.
        if [ "$BACKUP_TYPE" == "files" ] || [ "$DB_DRIVER" == "mysqldump" ]; then
            if [ ! -d "$hl_path" ]; then
                headless_usage "directory '$hl_path' does not exist"
                return 2
            fi
            resolved="$hl_path"
        else
            resolved=$(derive_wp_path "$hl_path")
            if [ -z "$resolved" ]; then
                headless_usage "no WordPress installation found under '$hl_path'"
                return 2
            fi
        fi
        # Persist under a lock so concurrent headless runs cannot lose each other
        persist_new_domain "$BACKUP_DOMAIN" "$resolved"
    fi

    # --- excludes: explicit list, "none", or auto-detect when omitted ---
    if [ "$hl_exclude_set" == true ]; then
        if [ "${EXCLUDED_ITEMS,,}" == "none" ]; then
            EXCLUDED_ITEMS=""
        fi
        # otherwise EXCLUDED_ITEMS already holds the supplied comma-separated list
    else
        # Not supplied: auto-detect cache / junk folders under the site
        local site_path detected
        site_path=$(resolve_domain_path "$BACKUP_DOMAIN")
        EXCLUDED_ITEMS=""
        while IFS= read -r detected; do
            [ -z "$detected" ] && continue
            if [ -z "$EXCLUDED_ITEMS" ]; then
                EXCLUDED_ITEMS="$detected"
            else
                EXCLUDED_ITEMS="$EXCLUDED_ITEMS, $detected"
            fi
        done < <(detect_excludes "$site_path")
    fi

    # Excludes have no effect on a database-only backup ( only the DB is saved )
    if [ "$BACKUP_TYPE" == "database" ] && [ "$hl_exclude_set" == true ] && [ -n "$EXCLUDED_ITEMS" ]; then
        echo "Note: --exclude is ignored for --type database ( only the database is backed up )." >&2
    fi

    # All settings resolved - hand off to the shared generation core
    create_backup_from_settings "headless"
    return $?
}
