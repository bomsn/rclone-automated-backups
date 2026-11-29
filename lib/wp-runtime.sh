#!/bin/bash

# WordPress configuration and MU plugins are site-controlled executable PHP.
# A privileged backup/restore process must never bootstrap them as root.
wp_runtime_path() {
    local argument next=false result=''
    for argument in "$@"; do
        if [ "$next" = true ]; then result="$argument"; next=false; continue; fi
        case "$argument" in
            --path=*) result="${argument#--path=}" ;;
            --path) next=true ;;
        esac
    done
    [ -n "$result" ] && [ "$next" = false ] || return 1
    realpath -e -- "$result"
}

run_wp_cli_as() {
    local wp_user="$1"; shift
    local uid site_path argument
    uid=$(id -u "$wp_user") || return 1
    [ "$uid" -ne 0 ] || { echo 'Refusing to execute site PHP as root.' >&2; return 1; }
    site_path=$(wp_runtime_path "$@") || return 1
    local -a arguments=() command=()
    for argument in "$@"; do
        [ "$argument" = --allow-root ] || arguments+=("$argument")
    done
    if [ -n "${WP_PHP_BIN:-}" ]; then command=("$WP_PHP_BIN" "$WP_CLI_PATH");
    else command=("$WP_CLI_PATH"); fi
    (
        cd "$site_path" || exit 1
        if [ "$(id -u)" -eq "$uid" ]; then
            "${command[@]}" "${arguments[@]}"
        elif [ "$(id -u)" -ne 0 ]; then
            # Without root there is no switching to the site owner. Running the
            # site's PHP as this account would hand the site this account's
            # access ( often every site on the server ), so it needs the operator's
            # explicit consent for this one step ( see site_php_consent ).
            if [ "${ALLOW_SITE_PHP_AS_OPERATOR:-}" = true ]; then
                "${command[@]}" "${arguments[@]}"
            else
                echo "WordPress at '$site_path' belongs to '$wp_user', not '$(id -un)'. Without root this tool does not run that site's PHP as you." >&2
                exit 1
            fi
        else
            sudo -u "$wp_user" -- "${command[@]}" "${arguments[@]}"
        fi
    )
}

# True when WP-CLI for the site at <path> runs as the site's own owner: always
# with root ( it switches to the owner ), and without root only when the operator
# is the owner. Callers use it to pick a PHP-free path instead of asking.
site_php_runs_as_owner() {
    local site_path uid
    [ "$(id -u)" -eq 0 ] && return 0
    site_path=$(realpath -e -- "$1") || return 1
    uid=$(stat -c %u -- "$site_path") || return 1
    if [ "$uid" -eq 0 ] && [ -f "$site_path/wp-config.php" ]; then
        uid=$(stat -c %u -- "$site_path/wp-config.php") || return 1
    fi
    [ "$uid" -eq "$(id -u)" ]
}

# WP-CLI without the site's own code: no plugins, no theme and no must-use plugins (WP-CLI's
# --skip-plugins leaves must-use plugins loading). A restore reads and rewrites the imported data
# this way, so code that came with the backup, such as a staging guard that refuses to run on any
# other site, can neither block nor alter the rewrite. WordPress reads must-use plugins from
# WPMU_PLUGIN_DIR only when it is a directory, and defines it only when it is not yet defined.
run_wp_cli_without_site_code() {
    run_wp_cli "$@" --skip-plugins --skip-themes "--exec=define( 'WPMU_PLUGIN_DIR', '/nonexistent/rclone-automated-backups-no-site-code' );"
}

run_wp_cli() {
    local site_path uid wp_user
    site_path=$(wp_runtime_path "$@") || { echo 'An explicit WordPress --path is required.' >&2; return 1; }
    uid=$(stat -c %u -- "$site_path") || return 1
    if [ "$uid" -eq 0 ] && [ -f "$site_path/wp-config.php" ]; then
        uid=$(stat -c %u -- "$site_path/wp-config.php") || return 1
    fi
    [ "$uid" -ne 0 ] || { echo 'A non-root WordPress site owner is required; restore its ownership before continuing.' >&2; return 1; }
    wp_user=$(getent passwd "$uid" | cut -d: -f1)
    [ -n "$wp_user" ] || return 1
    run_wp_cli_as "$wp_user" "$@"
}
