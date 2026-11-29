#!/bin/bash
source "$(dirname "${BASH_SOURCE[0]}")/mysql-options.sh"
source "$(dirname "${BASH_SOURCE[0]}")/metadata.sh"
source "$(dirname "${BASH_SOURCE[0]}")/wp-runtime.sh"
source "$(dirname "${BASH_SOURCE[0]}")/privilege.sh"
source "$(dirname "${BASH_SOURCE[0]}")/wp-config.sh"
RESTORE_FILES_HELPER="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/restore-files.py"

capture_restore_identity() {
    command -v python3 >/dev/null || { echo 'Python 3 is required for safe file restores.' >&2; return 1; }
    RESTORE_TARGET_PATH=$(realpath -e -- "$RESTORE_TARGET_PATH") || return 1
    RESTORE_TARGET_ID=$(python3 "$RESTORE_FILES_HELPER" identity "$RESTORE_TARGET_PATH")
}

# Validate the whole archive before clearing anything, bind writes to the
# selected directory, and drop privileges to its owner before extracting.
restore_archive_files() {
    local archive="$1" clear="${2:-false}" database_hash="${3:-}"
    local -a options=()
    [ -n "${RESTORE_TARGET_ID:-}" ] || capture_restore_identity || return 1
    [ "$clear" != true ] || options+=(--clear)
    [ -z "${RESTORE_PRESERVE_WPCONFIG:-}" ] || options+=(--preserve wp-config.php)
    if [ -n "$database_hash" ]; then
        [[ "$database_hash" =~ ^[a-f0-9]{32}$ ]] || return 1
        RESTORE_SQL_FILE=$(mktemp "$(work_directory)"/rclone-restore-db.XXXXXXXXXX)
        chmod 600 "$RESTORE_SQL_FILE"
        python3 "$RESTORE_FILES_HELPER" archive "$RESTORE_TARGET_PATH" --identity "$RESTORE_TARGET_ID" "${options[@]}" --database-hash "$database_hash" < "$archive" 3> "$RESTORE_SQL_FILE"
    else
        python3 "$RESTORE_FILES_HELPER" archive "$RESTORE_TARGET_PATH" --identity "$RESTORE_TARGET_ID" "${options[@]}" < "$archive"
    fi
}

# Restore-destination resolution for the "View/restore remote backups" flow.
#
# Every restore either lands on the SOURCE ( live ) site — today's behaviour,
# preserved byte-for-byte — or on ANOTHER path/site the operator names at restore
# time. The latter redirects every file write and the database import to a path
# and DB the operator specifies, and refuses to run if the resolved target
# collides with the source path or source database. This is what lets a backup be
# restored elsewhere with explicit source/target collision checks.
#
# The functions here set RESTORE_* globals that lib/backup-manage.sh consumes.
# RESTORE_MODE uses the internal token "staging" for the "another path/site" case:
#   RESTORE_MODE              origin | staging
#   RESTORE_TARGET_PATH       effective files directory the restore writes into
#   RESTORE_SOURCE_PATH       the source site's files directory ( for path rewrite )
#   RESTORE_DB_MODE           origin | wpconfig | explicit | none
#   RESTORE_DB_NAME/USER/PASS/HOST   explicit target DB credentials
#   RESTORE_URL_NEW           URL to stamp on the restored copy after import
#   RESTORE_URL_OLD           source URL found in the imported DB ( set at rewrite )
#   RESTORE_PRESERVE_WPCONFIG target wp-config.php to protect across a file restore
#   RESTORE_WPCONFIG_STASH    temp copy of that wp-config ( internal )

# Locate a site's wp-config.php from its files directory, covering the standard
# layout ( config in the dir ) and the WordOps/htdocs layout ( config one level
# up ). Echoes the path, or nothing.
wpconfig_file() {
    local wp_dir="${1%/}"
    if [ -f "$wp_dir/wp-config.php" ]; then
        echo "$wp_dir/wp-config.php"
    elif [ -f "${wp_dir%/htdocs}/wp-config.php" ]; then
        echo "${wp_dir%/htdocs}/wp-config.php"
    fi
}

# Read DB_NAME straight out of a site's wp-config.php. The database-collision
# guard MUST NOT depend on wp-cli: on cPanel/Plesk, wp-cli invoked as the site
# user can pick up that user's cgi-fcgi php and emit an error blob on stdout,
# which would otherwise be mistaken for a database name. Parsing the literal from
# wp-config.php is SAPI-independent and reliable. Echoes the name, or nothing.
wpconfig_db_name() {
    local cfg=$(wpconfig_file "$1")
    [ -z "$cfg" ] && return 0
    # Matches: define( 'DB_NAME', 'value' );  ( any quotes / whitespace )
    priv grep -oP "define\(\s*['\"]DB_NAME['\"]\s*,\s*['\"]\K[^'\"]+" "$cfg" 2>/dev/null | head -n1
}

# Read a WP_HOME / WP_SITEURL constant from wp-config.php, if one is hard-coded
# there. A no-DB, SAPI-independent fallback for the target's URL. Echoes it, or
# nothing.
wpconfig_constant_url() {
    local cfg=$(wpconfig_file "$1")
    [ -z "$cfg" ] && return 0
    priv grep -oP "define\(\s*['\"](WP_HOME|WP_SITEURL)['\"]\s*,\s*['\"]\Khttps?://[^'\"]+" "$cfg" 2>/dev/null | head -n1
}

# True only when the argument looks like an http(s) URL. Used to reject wp-cli
# error output before it is ever treated as a site URL.
looks_like_http_url() {
    [[ "$1" =~ ^https?:// ]]
}

# Resolve the origin database name so we can guard against a staging target that
# would overwrite the live database. wpcli backups read it from the origin's
# wp-config.php; mysqldump backups carry it base64-encoded in the backup script.
resolve_origin_db_name() {
    local origin_path="$1"
    local backup_script="$2"

    # This flow runs under the script's global "set -e" ( set in
    # manage_automated_backups ). These captures legitimately exit non-zero — a
    # grep with no match on a legacy script, or wp-cli on an unreadable install —
    # so use the masked "local VAR=$(...)" form: the "local" builtin's own exit
    # status ( always 0 ) swallows the failure that would otherwise abort the tool.
    local driver=$(read_backup_setting "$backup_script" db_driver)
    [ -z "$driver" ] && driver="wpcli"

    if [ "$driver" == "mysqldump" ]; then
        grep -oP '^db_name_b64=\K.*' "$backup_script" 2>/dev/null | base64 -d 2>/dev/null
    else
        wpconfig_db_name "$origin_path"
    fi
}

# Prompt for and validate the restore destination. Returns 0 to proceed with the
# restore ( RESTORE_* populated ), non-zero to abort ( user bailed or a guard
# tripped ). backup_type gates the DB/URL questions ( files-only backups carry no
# database ).
select_restore_destination() {
    local origin_path
    origin_path=$(realpath -e -- "$1") || return 1
    local origin_domain="$2"
    local backup_script="$3"
    local backup_type="$4"

    # Reset every output so a prior selection can't leak into this one.
    RESTORE_MODE=""
    RESTORE_SQL_FILE=""
    RESTORE_TARGET_PATH=""
    RESTORE_TARGET_ID=""
    RESTORE_SOURCE_PATH="$origin_path"
    RESTORE_DB_MODE=""
    RESTORE_DB_NAME=""
    RESTORE_DB_USER=""
    RESTORE_DB_PASS=""
    RESTORE_DB_HOST=""
    RESTORE_URL_NEW=""
    RESTORE_URL_OLD=""
    RESTORE_PRESERVE_WPCONFIG=""
    RESTORE_WPCONFIG_STASH=""

    echo ""
    echo -e "${BOLD}Choose a restore destination:${RESET}"
    echo -e "${BOLD}${YELLOW}1. ${RESET}Source ( live ) — restore onto ${BOLD}${origin_domain}${RESET} at ${origin_path}"
    echo -e "${BOLD}${YELLOW}2. ${RESET}Another path / site — restore to a different directory and database you specify"
    read -p "$(echo -e "${BOLD}${BLUE}Enter the number of your choice (1/2)${RESET} ${BLUE}( or q to go back ): ${RESET}")" dest_choice

    if [ "${dest_choice,,}" == "q" ]; then
        return 1
    fi

    if [ "$dest_choice" == "1" ]; then
        RESTORE_MODE="origin"
        RESTORE_TARGET_PATH="$origin_path"
        RESTORE_DB_MODE="origin"
        capture_restore_identity || return 1
        restore_user_mode_checks "$backup_type"
        return $?
    elif [ "$dest_choice" != "2" ]; then
        echo -e "${RED}Invalid choice.${RESET}"
        return 1
    fi

    # ---------------------------------------------------------------- staging
    RESTORE_MODE="staging"

    local staging_path
    read -p "$(echo -e "${BOLD}${BLUE}Enter the target path${RESET} ${BLUE}( or q to go back ): ${RESET}")" staging_path
    if [ "${staging_path,,}" == "q" ]; then
        return 1
    fi

    # Normalize the same way domains.sh does: force a leading slash, strip a
    # trailing one.
    [[ ! "$staging_path" == /* ]] && staging_path="/$staging_path"
    staging_path="${staging_path%/}"

    if [ -z "$staging_path" ] || [ "$staging_path" == "/" ]; then
        echo -e "${RED}Refusing to use an empty path or '/' as a restore target.${RESET}"
        return 1
    fi
    if [ ! -d "$staging_path" ]; then
        echo -e "${RED}Target path '${staging_path}' does not exist or is not a directory. Create it first.${RESET}"
        return 1
    fi

    # Resolve the WordPress files directory the same way the rest of the tool
    # does. For WordOps / htdocs layouts this points one level in; for a plain
    # directory it stays as given.
    local staging_wp_path
    staging_wp_path=$(derive_wp_path "$staging_path")
    local effective_path="$staging_path"
    [ -n "$staging_wp_path" ] && effective_path="${staging_wp_path%/}"
    effective_path=$(realpath -e -- "$effective_path") || return 1

    # Collision guard: the effective files target must not equal, sit inside, or
    # contain the origin path. Any overlap would let the clear / extract steps
    # write into ( or wipe ) the live tree.
    if [ "$effective_path" == "$origin_path" ] ||
        [[ "$effective_path" == "$origin_path"/* ]] ||
        [[ "$origin_path" == "$effective_path"/* ]]; then
        echo -e "${RED}The target path overlaps the source path ('${origin_path}'). Aborting to protect the live site.${RESET}"
        return 1
    fi
    RESTORE_TARGET_PATH="$effective_path"
    capture_restore_identity || return 1
    restore_user_mode_checks "$backup_type" || return 1

    local origin_db_name
    origin_db_name=$(resolve_origin_db_name "$origin_path" "$backup_script")

    local staging_db_name=""
    if [ "$backup_type" == "files" ]; then
        # Files-only backups have no database step at all.
        RESTORE_DB_MODE="none"
    elif [ -n "$staging_wp_path" ]; then
        # The target is a real WordPress install: import into whatever database
        # its own wp-config.php points at, and keep the site's current URL.
        RESTORE_DB_MODE="wpconfig"
        staging_db_name=$(wpconfig_db_name "$effective_path")

        # Collision guard: never import into the live database. Both names are read
        # straight from wp-config.php, so this never depends on wp-cli.
        if [ -n "$staging_db_name" ] && [ -n "$origin_db_name" ] && [ "$staging_db_name" == "$origin_db_name" ]; then
            echo -e "${RED}The target database ('${staging_db_name}') is the same as the source database. Aborting to prevent overwriting the live database.${RESET}"
            return 1
        fi

        # Work out a DEFAULT URL for the restored copy: the target site's own
        # current URL. Try the selected owner-isolated CLI, then a WP_HOME/WP_SITEURL
        # constant in wp-config.php, then the target directory name if it looks
        # like a domain. Any of these can be empty; that just means no default.
        local default_url=""
        local u=$(run_wp_cli_without_site_code option get siteurl --path="$effective_path" --allow-root 2>/dev/null)
        looks_like_http_url "$u" && default_url="$u"
        # Without root WP-CLI may not run for a site this account doesn't own;
        # read the stored URL with SQL instead.
        if [ -z "$default_url" ] && is_user_mode; then
            u=$(wpconfig_site_url "$effective_path" 2>/dev/null)
            looks_like_http_url "$u" && default_url="$u"
        fi
        if [ -z "$default_url" ]; then
            u=$(wpconfig_constant_url "$effective_path")
            looks_like_http_url "$u" && default_url="$u"
        fi
        if [ -z "$default_url" ]; then
            local base=$(basename "$effective_path")
            [[ "$base" == *.* ]] && default_url="https://$base"
        fi

        # Read the source URL too, so we can refuse a target URL that would point
        # the restored copy back at the live domain. Best-effort ( may be empty ).
        local origin_url=$(run_wp_cli_without_site_code option get siteurl --path="$origin_path" --allow-root 2>/dev/null)
        if ! looks_like_http_url "$origin_url" && is_user_mode; then
            origin_url=$(wpconfig_site_url "$origin_path" 2>/dev/null)
        fi
        looks_like_http_url "$origin_url" || origin_url=""

        # Always confirm the URL, pre-filled with the default: Enter accepts it.
        # Loop until it is a real URL that differs from the source URL.
        while true; do
            read -p "$(echo -e "${BOLD}${BLUE}URL to use after import${default_url:+ [ default: ${default_url} ]}${RESET} ${BLUE}( or q to go back ): ${RESET}")" RESTORE_URL_NEW
            [ "${RESTORE_URL_NEW,,}" == "q" ] && return 1
            [ -z "$RESTORE_URL_NEW" ] && RESTORE_URL_NEW="$default_url"
            if ! looks_like_http_url "$RESTORE_URL_NEW"; then
                echo -e "${RED}Please enter a full URL, e.g. https://example.com${RESET}"
                continue
            fi
            if [ -n "$origin_url" ] && [ "$RESTORE_URL_NEW" == "$origin_url" ]; then
                echo -e "${RED}That matches the source URL; the restored copy must use a different URL.${RESET}"
                continue
            fi
            break
        done

        # Standard layout keeps wp-config.php inside the files directory, so a
        # full / incremental restore would overwrite it with the origin's DB
        # credentials — which would then point the import at the live database.
        # Flag it for preservation. WordOps / htdocs layouts keep wp-config.php
        # outside the target, so nothing to protect there.
        if [ "$backup_type" != "database" ] && [ -f "$effective_path/wp-config.php" ]; then
            RESTORE_PRESERVE_WPCONFIG="$effective_path/wp-config.php"
        fi
    else
        # Non-WordPress target ( or a mysqldump backup landing somewhere without a
        # wp-config ): the operator supplies the staging database explicitly.
        RESTORE_DB_MODE="explicit"
        read -p "$(echo -e "${BOLD}${BLUE}Target database name${RESET} ${BLUE}( or q to go back ): ${RESET}")" RESTORE_DB_NAME
        if [ "${RESTORE_DB_NAME,,}" == "q" ] || [ -z "$RESTORE_DB_NAME" ]; then
            return 1
        fi
        if [ -n "$origin_db_name" ] && [ "$RESTORE_DB_NAME" == "$origin_db_name" ]; then
            echo -e "${RED}That database name matches the source database. Aborting to protect the live database.${RESET}"
            return 1
        fi
        read -p "$(echo -e "${BOLD}${BLUE}Target database user: ${RESET}")" RESTORE_DB_USER
        read -s -p "$(echo -e "${BOLD}${BLUE}Target database password: ${RESET}")" RESTORE_DB_PASS
        echo ""
        read -p "$(echo -e "${BOLD}${BLUE}Target database host ( default: localhost ): ${RESET}")" RESTORE_DB_HOST
        [ -z "$RESTORE_DB_HOST" ] && RESTORE_DB_HOST="localhost"
    fi

    # ------------------------------------------------ resolved-summary confirm
    echo ""
    echo -e "${BOLD}${UNDERLINE}Restore destination${RESET}"
    echo -e "${BOLD}Mode:${RESET}  ${YELLOW}Another path / site${RESET}"
    echo -e "${BOLD}Files ->${RESET} ${RESTORE_TARGET_PATH}"
    case "$RESTORE_DB_MODE" in
    wpconfig)
        echo -e "${BOLD}DB    ->${RESET} ${staging_db_name:-<from target wp-config>} ( via target wp-config )"
        echo -e "${BOLD}URL   ->${RESET} <source URL> -> ${RESTORE_URL_NEW} ( applied after import )"
        ;;
    explicit)
        echo -e "${BOLD}DB    ->${RESET} ${RESTORE_DB_NAME} ( ${RESTORE_DB_USER}@${RESTORE_DB_HOST} )"
        echo -e "${BOLD}URL   ->${RESET} no rewrite ( non-WordPress / explicit database )"
        ;;
    none)
        echo -e "${BOLD}DB    ->${RESET} none ( files-only backup )"
        ;;
    esac
    echo -e "${YELLOW}The target contents will be overwritten. The source ( live ) site is NOT touched.${RESET}"
    echo 'Pause destination web traffic and scheduled jobs before proceeding. This tool does not pause your hosting platform.'
    echo ""
    read -p "$(echo -e "${BOLD}${BLUE}Proceed with this restore? (y/n): ${RESET}")" confirm_dest
    if [[ "${confirm_dest,,}" != "y" && "${confirm_dest,,}" != "yes" ]]; then
        echo -e "${YELLOW}Restore aborted.${RESET}"
        return 1
    fi

    return 0
}

# Without root the restore writes as this account. Refuse a destination it cannot
# fully write ( a half-written or half-cleared site is worse than no restore ),
# and say up front that restored files will belong to this account.
restore_user_mode_checks() {
    local backup_type="$1" blocked owner
    is_user_mode || return 0
    [ "$backup_type" != "database" ] || return 0
    blocked=$(find "$RESTORE_TARGET_PATH" -type d \( ! -writable -o ! -executable \) -print 2>/dev/null | head -n 5)
    if [ -n "$blocked" ]; then
        echo -e "${RED}$(id -un) cannot write every directory under ${RESTORE_TARGET_PATH}, so the restore would stop part-way. For example:${RESET}"
        printf '  %s\n' "$blocked"
        echo -e "${YELLOW}Run the restore with sudo, or fix the permissions first.${RESET}"
        return 1
    fi
    owner=$(stat -c %U -- "$RESTORE_TARGET_PATH")
    if [ "$owner" != "$(id -un)" ]; then
        echo -e "${YELLOW}Restored files will belong to $(id -un), not ${owner}. If the site runs as ${owner}, reset the site's file ownership and permissions afterwards ( many hosting panels have a button for this ).${RESET}"
    fi
}

# Copy the staging wp-config.php aside before a file restore overwrites it. Only
# does anything when select_restore_destination flagged one for preservation.
stash_staging_wpconfig() {
    RESTORE_WPCONFIG_STASH=""
    [ -z "$RESTORE_PRESERVE_WPCONFIG" ] && return 0
    [ ! -f "$RESTORE_PRESERVE_WPCONFIG" ] && return 0

    [ -n "${RESTORE_TARGET_ID:-}" ] || capture_restore_identity || return 1
    RESTORE_WPCONFIG_STASH=$(mktemp "$(work_directory)"/rclone-restore-config.XXXXXXXXXX)
    chmod 600 "$RESTORE_WPCONFIG_STASH"
    # Without root the file is written back as this account, not the site owner,
    # so it keeps its original mode ( 0600 would lock the site out of it ).
    RESTORE_WPCONFIG_MODE=""
    is_user_mode && RESTORE_WPCONFIG_MODE=$(stat -c %a -- "$RESTORE_PRESERVE_WPCONFIG")
    python3 "$RESTORE_FILES_HELPER" read "$RESTORE_TARGET_PATH" --identity "$RESTORE_TARGET_ID" --name wp-config.php > "$RESTORE_WPCONFIG_STASH"
}

# Put the staging wp-config.php back after the file restore, so the DB import and
# URL rewrite run against the staging database ( not the origin's ).
restore_staging_wpconfig() {
    [ -z "$RESTORE_WPCONFIG_STASH" ] && return 0
    [ ! -f "$RESTORE_WPCONFIG_STASH" ] && return 0

    local -a mode_option=()
    [ -z "${RESTORE_WPCONFIG_MODE:-}" ] || mode_option=(--mode "$RESTORE_WPCONFIG_MODE")
    python3 "$RESTORE_FILES_HELPER" write "$RESTORE_TARGET_PATH" --identity "$RESTORE_TARGET_ID" --name wp-config.php "${mode_option[@]}" < "$RESTORE_WPCONFIG_STASH" || return 1
    priv rm -f "$RESTORE_WPCONFIG_STASH"
}

# Import <sql> into the database a WordPress site's wp-config.php names. WP-CLI
# runs as the site's owner where it can ( always with root ). Otherwise, and for
# jobs on the wp-config.php driver, the login is read from wp-config.php as text
# and the mysql client imports directly, so the site's PHP never runs.
restore_import_into_wordpress() {
    local site_path="$1" sql_file="$2" text_only="${3:-false}" config
    if [ "$text_only" != true ] && site_php_runs_as_owner "$site_path" && [ "${WP_CLI_AVAILABLE:-true}" != false ]; then
        run_wp_cli db import - --binary-mode=1 --local-infile=0 --path="${site_path}" --skip-plugins --skip-themes < "$sql_file"
        return
    fi
    config=$(wpconfig_locate "$site_path") || { echo "No wp-config.php was found for ${site_path}." >&2; return 1; }
    wpconfig_mysql "$config" --binary-mode=1 --local-infile=0 < "$sql_file"
}

# Import the restored SQL dump into the resolved database. Mirrors the original
# inline import for origin mode and adds the two staging paths. Expects the dump
# to sit under RESTORE_TARGET_PATH ( the file restore put it there ).
run_restore_db_import() {
    local backup_type="$1"
    local backup_script="$2"
    local backup_hash="$3"

    # Files-only backups have no database to import.
    if [ "$backup_type" == "files" ] || [ "$RESTORE_DB_MODE" == "none" ]; then
        return 0
    fi

    # The dump always lands at the top level of the restore target ( full and
    # database place it there, and the incremental subpath restore lands it at the
    # root ), so cap the search at depth 1 — no walking the whole site tree, and no
    # risk of matching a stray dump buried in uploads.
    local sql_file="${RESTORE_SQL_FILE:-}"
    if [ -z "$sql_file" ]; then
        sql_file=$(find "$RESTORE_TARGET_PATH" -maxdepth 1 -type f -name "*${backup_hash}_*.sql" -print -quit)
    fi
    if [ -z "$sql_file" ] || [ ! -f "$sql_file" ] || [ -L "$sql_file" ]; then
        echo -e "${RED}Required SQL dump missing under ${RESTORE_TARGET_PATH}; database restore failed.${RESET}" >&2
        return 1
    fi

    echo ""
    echo -e "${YELLOW}Importing the database ...${RESET}"

    case "$RESTORE_DB_MODE" in
    explicit)
        # Rewrite the restored source credentials before importing anything.
        # A failed configuration edit must leave the database untouched.
        if [ -f "$RESTORE_TARGET_PATH/wp-config.php" ]; then
            # `wp config set` edits wp-config.php as text and never executes it,
            # so without root it may run as this account for a site it doesn't own.
            local config_php_as_operator="${ALLOW_SITE_PHP_AS_OPERATOR:-}"
            is_user_mode && ALLOW_SITE_PHP_AS_OPERATOR=true
            run_wp_cli config set DB_NAME "$RESTORE_DB_NAME" --path="$RESTORE_TARGET_PATH" --type=constant --quiet &&
            run_wp_cli config set DB_USER "$RESTORE_DB_USER" --path="$RESTORE_TARGET_PATH" --type=constant --quiet &&
            run_wp_cli config set DB_PASSWORD "$RESTORE_DB_PASS" --path="$RESTORE_TARGET_PATH" --type=constant --quiet &&
            run_wp_cli config set DB_HOST "$RESTORE_DB_HOST" --path="$RESTORE_TARGET_PATH" --type=constant --quiet
            local config_set_status=$?
            ALLOW_SITE_PHP_AS_OPERATOR="$config_php_as_operator"
            [ "$config_set_status" -eq 0 ] || return 1
        fi
        local my_cnf
        my_cnf=$(mktemp)
        chmod 600 "$my_cnf"
        mysql_client_options "$RESTORE_DB_USER" "$RESTORE_DB_PASS" "$RESTORE_DB_HOST" >"$my_cnf"
        if ! priv mysql --defaults-extra-file="$my_cnf" --binary-mode=1 --local-infile=0 -- "$RESTORE_DB_NAME" <"$sql_file"; then
            rm -f "$my_cnf"
            return 1
        fi
        rm -f "$my_cnf"

        ;;
    wpconfig)
        # Import through the target site's own wp-config.php, using the validated
        # selected CLI runtime under the destination's non-root Unix owner.
        restore_import_into_wordpress "${RESTORE_TARGET_PATH}" "$sql_file" || return 1
        ;;
    origin)
        # Original behaviour: dispatch on the driver baked into the backup script.
        # Masked "local VAR=$(...)" captures keep a no-match grep from aborting the
        # tool under set -e ( legacy scripts have no db_driver= line ).
        local backup_db_driver=$(read_backup_setting "$backup_script" db_driver)
        [ -z "$backup_db_driver" ] && backup_db_driver="wpcli"

        if [ "$backup_db_driver" == "mysqldump" ]; then
            if ! command -v base64 >/dev/null 2>&1; then
                echo -e "${RED}base64 is required to decode mysqldump credentials but was not found on PATH.${RESET}" >&2
                return 1
            fi
            local backup_db_name=$(grep -oP '^db_name_b64=\K.*' "$backup_script" | base64 -d)
            local backup_db_user=$(grep -oP '^db_user_b64=\K.*' "$backup_script" | base64 -d)
            local backup_db_pass=$(grep -oP '^db_pass_b64=\K.*' "$backup_script" | base64 -d)
            local backup_db_host=$(grep -oP '^db_host_b64=\K.*' "$backup_script" | base64 -d)
            local my_cnf=$(mktemp)
            chmod 600 "$my_cnf"
            mysql_client_options "$backup_db_user" "$backup_db_pass" "$backup_db_host" >"$my_cnf"
            if ! priv mysql --defaults-extra-file="$my_cnf" --binary-mode=1 --local-infile=0 -- "$backup_db_name" <"$sql_file"; then
                rm -f "$my_cnf"
                return 1
            fi
            rm -f "$my_cnf"
        elif [ "$backup_db_driver" == "wpconfig" ]; then
            restore_import_into_wordpress "${RESTORE_TARGET_PATH}" "$sql_file" true || return 1
        else
            restore_import_into_wordpress "${RESTORE_TARGET_PATH}" "$sql_file" || return 1
        fi
        ;;
    *)
        echo 'Unknown database restore mode; refusing import.' >&2
        return 1
        ;;
    esac

    priv rm "$sql_file"
    RESTORE_SQL_FILE=""
}

# Read generated metadata without sourcing a script that can execute arbitrary
# commands. Legacy scripts remain readable so existing snapshots are recoverable.
read_restic_password() {
    local encoded
    encoded=$(sed -n 's/^restic_password_b64=//p' "$1")
    if [ -n "$encoded" ]; then
        printf '%s' "$encoded" | base64 -d
    else
        sed -n 's/^restic_password=//p' "$1" | sed 's/^"//;s/"$//'
    fi
}

# New snapshots keep SQL outside the document root. Restore that single file to
# a private temporary file; never restore the snapshot's arbitrary absolute paths.
restore_incremental_database_file() {
    local backup_script="$1" snapshot="$2" repository="$3" password="$4"
    local dump_path
    dump_path=$(sed -n 's/^db_snapshot_path="\([^"]*\)"$/\1/p' "$backup_script")
    [ -z "$dump_path" ] && return 0
    if [[ ! "$dump_path" =~ ^/var/lib/rclone-automated-backups/dumps/[a-f0-9]{32}/database\.sql$ ]]; then
        echo 'Invalid private database snapshot path.' >&2
        return 1
    fi
    RESTORE_SQL_FILE=$(mktemp "$(work_directory)"/rclone-restore-db.XXXXXXXXXX)
    chmod 600 "$RESTORE_SQL_FILE"
    if ! RESTIC_PASSWORD="$password" sudo --preserve-env=RESTIC_PASSWORD restic -r "$repository" dump "$snapshot" "$dump_path" > "$RESTORE_SQL_FILE"; then
        rm -f "$RESTORE_SQL_FILE"
        RESTORE_SQL_FILE=""
        return 1
    fi
}

# A setting from the restored site's wp-config.php, read without loading WordPress.
restore_config_value() {
    run_wp_cli config get "$1" --path="$RESTORE_TARGET_PATH" --allow-root 2>/dev/null || true
}

# True when the restored site's object cache belongs to it alone, so flushing it
# cannot empty another site's cache: a key prefix with selective flush, or a Redis
# Unix socket in a directory that only the site's owner or group can enter.
# CloudPanel's default local Redis ( 127.0.0.1:6379 ) is shared by every site.
restore_object_cache_is_private() {
    local prefix selective socket directory mode site_uid site_gid
    prefix=$(restore_config_value WP_REDIS_PREFIX)
    [ -n "$prefix" ] || prefix=$(restore_config_value WP_CACHE_KEY_SALT)
    selective=$(restore_config_value WP_REDIS_SELECTIVE_FLUSH)
    if [ -n "$prefix" ] && [[ "${selective,,}" =~ ^(1|true)$ ]]; then
        return 0
    fi
    [ "$(restore_config_value WP_REDIS_SCHEME)" = unix ] || return 1
    socket=$(restore_config_value WP_REDIS_PATH)
    [[ "$socket" == /* ]] || return 1
    directory=$(dirname -- "$socket")
    [ -d "$directory" ] && [ ! -L "$directory" ] || return 1
    mode=$(stat -c %a -- "$directory") || return 1
    (( (8#$mode & 0007) == 0 )) || return 1
    # The same site owner run_wp_cli runs as.
    site_uid=$(stat -c %u -- "$RESTORE_TARGET_PATH") || return 1
    if [ "$site_uid" -eq 0 ] && [ -f "$RESTORE_TARGET_PATH/wp-config.php" ]; then
        site_uid=$(stat -c %u -- "$RESTORE_TARGET_PATH/wp-config.php") || return 1
    fi
    site_gid=$(getent passwd "$site_uid" | cut -d: -f4)
    [ "$(stat -c %u -- "$directory")" = "$site_uid" ] || { [ -n "$site_gid" ] && [ "$(stat -c %g -- "$directory")" = "$site_gid" ]; }
}

# Decide, before WordPress first reads the imported data, how the restored site's
# object-cache drop-in is handled. A private cache is flushed around the rewrite.
# Any other cache is never flushed ( it may be shared with other sites ): the
# drop-in is set aside, so WP-CLI reads and writes the database directly and the
# copy does not use keys another site may have written.
restore_prepare_object_cache() {
    local dropin="$RESTORE_TARGET_PATH/wp-content/object-cache.php"
    RESTORE_OBJECT_CACHE=none
    [ -e "$dropin" ] || [ -L "$dropin" ] || return 0
    if restore_object_cache_is_private; then
        RESTORE_OBJECT_CACHE=private
        return 0
    fi
    mv -f -- "$dropin" "$dropin.disabled-by-restore" || return 1
    RESTORE_OBJECT_CACHE=disabled
    echo -e "${YELLOW}The restored object-cache drop-in was set aside as wp-content/object-cache.php.disabled-by-restore, because this destination's cache settings don't give it a cache of its own ( a shared Redis would serve other sites' data, and flushing it would empty theirs ). Give the copy its own cache ( WP_REDIS_PREFIX with WP_REDIS_SELECTIVE_FLUSH, or a private socket ), then rename the file back.${RESET}"
}

restore_flush_object_cache() {
    [ "$RESTORE_OBJECT_CACHE" = private ] || return 0
    run_wp_cli_without_site_code cache flush --path="$RESTORE_TARGET_PATH" --allow-root >/dev/null 2>&1 || true
}

# A URL as PHP's rawurlencode() writes it ( unreserved characters kept, everything
# else as uppercase %XX ), which is how WordPress puts a URL into a query value.
restore_percent_encode() {
    local value=$1 encoded='' character i
    for (( i = 0; i < ${#value}; i++ )); do
        character=${value:i:1}
        case "$character" in
            [A-Za-z0-9.~_-]) encoded+=$character ;;
            *) encoded+=$(printf '%%%02X' "'$character") ;;
        esac
    done
    printf '%s' "$encoded"
}

# After the import, rewrite the WordPress URL from the source's ( which the
# import just wrote into the DB ) to the target URL captured earlier, so the
# restored copy stops referencing the live domain. Only runs for a WordPress
# target imported via wp-config; explicit / non-WP restores leave URLs alone.
# WP-CLI uses the selected CLI binary under the destination's non-root owner.
maybe_wp_search_replace() {
    RESTORE_PENDING_STEPS=false
    if [ "$RESTORE_MODE" != "staging" ] || [ "$RESTORE_DB_MODE" != "wpconfig" ] ||
       ! is_user_mode || site_php_runs_as_owner "$RESTORE_TARGET_PATH"; then
        run_wp_search_replace
        return
    fi
    # Without root, WP-CLI for a site this account doesn't own runs that site's
    # WordPress core and wp-config.php ( not its plugins or theme ) as this
    # account. That needs the operator's consent; otherwise the exact commands
    # are printed for the site's owner to run.
    local answer rc
    if [ "${WP_CLI_AVAILABLE:-true}" != false ]; then
        echo ""
        echo -e "${YELLOW}${RESTORE_TARGET_PATH} belongs to $(stat -c %U -- "$RESTORE_TARGET_PATH"), not $(id -un). Rewriting its URL with WP-CLI runs that site's WordPress core and wp-config.php ( no plugins or theme ) with your account's access.${RESET}"
        read -p "$(echo -e "${BOLD}${BLUE}Run the URL rewrite as $(id -un) now? (y/n, n prints the commands instead): ${RESET}")" answer
        if [[ "${answer,,}" == "y" || "${answer,,}" == "yes" ]]; then
            ALLOW_SITE_PHP_AS_OPERATOR=true
            rc=0
            run_wp_search_replace || rc=$?
            ALLOW_SITE_PHP_AS_OPERATOR=""
            return "$rc"
        fi
    fi
    restore_prepare_object_cache || { echo -e "${RED}Could not set aside the restored object-cache drop-in.${RESET}"; return 1; }
    print_url_rewrite_commands
}

# The URL rewrite run_wp_search_replace performs, as commands for the site owner.
print_url_rewrite_commands() {
    local old new owner
    [ -n "$RESTORE_URL_NEW" ] || return 0
    old=$(wpconfig_site_url "$RESTORE_TARGET_PATH" 2>/dev/null) || old=""
    looks_like_http_url "$old" || old="<the URL the copy shows in Settings > General>"
    [ "$old" != "$RESTORE_URL_NEW" ] || return 0
    new="$RESTORE_URL_NEW"
    owner=$(stat -c %U -- "$RESTORE_TARGET_PATH")
    RESTORE_PENDING_STEPS=true
    echo ""
    echo -e "${RED}${BOLD}Not done yet:${RESET} ${RED}the copy still points at ${old}. Before using it, run these as ${owner} in ${RESTORE_TARGET_PATH}:${RESET}"
    local -a pairs=("$old" "$new" "${old//\//\\/}" "${new//\//\\/}" "$(restore_percent_encode "$old")" "$(restore_percent_encode "$new")")
    local i
    for ((i = 0; i < ${#pairs[@]}; i += 2)); do
        printf '  wp search-replace %q %q --all-tables-with-prefix --skip-columns=guid --report-changed-only --skip-plugins --skip-themes\n' "${pairs[i]}" "${pairs[i + 1]}"
    done
    printf '  wp option update siteurl %q --skip-plugins --skip-themes\n' "$new"
    printf '  wp option update home %q --skip-plugins --skip-themes\n' "$new"
    if [ -n "$RESTORE_SOURCE_PATH" ] && [ "$RESTORE_SOURCE_PATH" != "$RESTORE_TARGET_PATH" ]; then
        printf '  wp search-replace %q %q --all-tables-with-prefix --skip-columns=guid --report-changed-only --skip-plugins --skip-themes\n' "$RESTORE_SOURCE_PATH" "$RESTORE_TARGET_PATH"
    fi
}

run_wp_search_replace() {
    if [ "$RESTORE_MODE" != "staging" ]; then
        return 0
    fi
    if [ "$RESTORE_DB_MODE" != "wpconfig" ]; then
        if [ "$RESTORE_DB_MODE" == "explicit" ]; then
            echo -e "${YELLOW}Database imported with explicit credentials; skipping WordPress URL rewrite. Update siteurl/home manually if the data is a WordPress site.${RESET}"
        fi
        return 0
    fi

    # The freshly imported DB now holds the source's URL — that is the value to
    # search for. A restored object-cache drop-in can still answer with the
    # destination's earlier URL, which would skip the rewrite and leave the copy
    # configured as the live site, so it is flushed ( a private cache ) or set aside
    # ( any other ) before reading. Only a real URL is trusted ( never a wp-cli error
    # blob ), and a URL that can't be read stops the restore: treating it as
    # "nothing to rewrite" would leave a copy pointing at its source while the
    # restore reported success.
    restore_prepare_object_cache || { echo -e "${RED}Could not set aside the restored object-cache drop-in.${RESET}"; return 1; }
    restore_flush_object_cache

    if [ -z "$RESTORE_URL_NEW" ]; then
        echo -e "${YELLOW}No target URL was captured; skipping URL rewrite.${RESET}"
        return 0
    fi
    RESTORE_URL_OLD=$(run_wp_cli_without_site_code option get siteurl --path="$RESTORE_TARGET_PATH" --allow-root 2>/dev/null) || RESTORE_URL_OLD=""
    if ! looks_like_http_url "$RESTORE_URL_OLD"; then
        echo -e "${RED}Could not read the restored site's URL, so it was not rewritten to ${RESTORE_URL_NEW}. The copy may still point at its source; fix siteurl and home before using it.${RESET}"
        return 1
    fi
    if [ "$RESTORE_URL_OLD" == "$RESTORE_URL_NEW" ]; then
        echo -e "${YELLOW}The imported site URL already matches the target URL ( ${RESTORE_URL_NEW} ); no rewrite needed.${RESET}"
        return 0
    fi

    echo ""
    echo -e "${YELLOW}Rewriting site URL ${RESTORE_URL_OLD} -> ${RESTORE_URL_NEW} ...${RESET}"
    # A failed rewrite would leave the restored copy pointing at the live domain,
    # so surface it loudly rather than letting set -e tear the whole tool down.
    if ! run_wp_cli_without_site_code search-replace "$RESTORE_URL_OLD" "$RESTORE_URL_NEW" --path="$RESTORE_TARGET_PATH" --all-tables-with-prefix --skip-columns=guid --report-changed-only --allow-root; then
        echo -e "${RED}URL rewrite failed. The restored copy may still reference ${RESTORE_URL_OLD}; fix it before using the site.${RESET}"
        return 1
    fi
    # JSON stores the URL with escaped slashes ( https:\/\/example.com ), as Elementor
    # page data and SEO image metadata do; the plain pass above cannot match those.
    if ! run_wp_cli_without_site_code search-replace "${RESTORE_URL_OLD//\//\\/}" "${RESTORE_URL_NEW//\//\\/}" --path="$RESTORE_TARGET_PATH" --all-tables-with-prefix --skip-columns=guid --report-changed-only --allow-root; then
        echo -e "${RED}URL rewrite of JSON-escaped references failed. The restored copy may still reference ${RESTORE_URL_OLD}; fix it before using the site.${RESET}"
        return 1
    fi
    # Links that carry the URL as a query value store it percent-encoded
    # ( redirect_to=https%3A%2F%2Fexample.com%2Fmy-account%2F, as login and account
    # links do ); the passes above cannot match those either.
    local url_old_encoded url_new_encoded
    url_old_encoded=$(restore_percent_encode "$RESTORE_URL_OLD") && url_new_encoded=$(restore_percent_encode "$RESTORE_URL_NEW") || return 1
    if ! run_wp_cli_without_site_code search-replace "$url_old_encoded" "$url_new_encoded" --path="$RESTORE_TARGET_PATH" --all-tables-with-prefix --skip-columns=guid --report-changed-only --allow-root; then
        echo -e "${RED}URL rewrite of percent-encoded references failed. The restored copy may still reference ${RESTORE_URL_OLD}; fix it before using the site.${RESET}"
        return 1
    fi
    # search-replace writes SQL directly. A restored object-cache drop-in can still
    # hold the old values, and WordPress then treats the update below as a change
    # the database rejects ( "Could not update option 'siteurl'" ). Flush first.
    restore_flush_object_cache
    # siteurl/home live in the options table; set them explicitly as a belt-and-
    # suspenders in case search-replace skipped a serialized edge case.
    local url_option url_current
    for url_option in siteurl home; do
        url_current=$(run_wp_cli_without_site_code option get "$url_option" --path="$RESTORE_TARGET_PATH" --allow-root 2>/dev/null) || url_current=""
        if [ "$url_current" != "$RESTORE_URL_NEW" ]; then
            run_wp_cli_without_site_code option update "$url_option" "$RESTORE_URL_NEW" --path="$RESTORE_TARGET_PATH" --allow-root || return 1
        fi
    done

    # When the files also moved to a different directory, rewrite any absolute
    # filesystem paths the database carries ( some plugins / caches store ABSPATH
    # or upload paths ). Harmless when the paths match ( skipped ) or absent.
    if [ -n "$RESTORE_SOURCE_PATH" ] && [ "$RESTORE_SOURCE_PATH" != "$RESTORE_TARGET_PATH" ]; then
        echo -e "${YELLOW}Rewriting stored paths ${RESTORE_SOURCE_PATH} -> ${RESTORE_TARGET_PATH} ...${RESET}"
        run_wp_cli_without_site_code search-replace "$RESTORE_SOURCE_PATH" "$RESTORE_TARGET_PATH" --path="$RESTORE_TARGET_PATH" --all-tables-with-prefix --skip-columns=guid --report-changed-only --allow-root || return 1
    fi

    restore_flush_object_cache
}
