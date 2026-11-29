#!/usr/bin/env bash
# wp-config.php is read as text by the wp-config.php driver and by user-mode
# restores: literal values ( with PHP's escapes ) are returned exactly, anything
# PHP would compute is refused, and DB_HOST becomes the right client options.
set -euo pipefail
source_dir=$(cd "$(dirname "$0")/.." && pwd)
source "$source_dir/lib/wp-config.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
cat > "$work/wp-config.php" <<'PHP'
<?php
// define( 'DB_NAME', 'commented-out' );
# define( 'DB_USER', 'hash-commented' );
/*
define( 'DB_NAME', 'inside-a-block' );
*/
define( 'DB_NAME', 'real_db' );
define("DB_USER", "dq\"user\\x");
define( 'DB_PASSWORD', 'p\'a$s\\w/*rd' ); // trailing comment
define( 'DB_HOST', 'localhost:/run/mysqld/mysqld.sock' );
define( 'DB_CHARSET', getenv( 'WP_CHARSET' ) );
define( 'WP_HOME', "https://$host" );
define( 'DB_NAME', 'second-definition-ignored' );
$table_prefix = 'wpx_';
PHP
test "$(wpconfig_read_constant "$work/wp-config.php" DB_NAME)" = 'real_db' || fail 'DB_NAME'
test "$(wpconfig_read_constant "$work/wp-config.php" DB_USER)" = 'dq"user\x' || fail 'double-quoted DB_USER'
test "$(wpconfig_read_constant "$work/wp-config.php" DB_PASSWORD)" = "p'a\$s\\w/*rd" || fail 'single-quoted DB_PASSWORD'
test "$(wpconfig_read_constant "$work/wp-config.php" table_prefix)" = 'wpx_' || fail 'table prefix'
! wpconfig_read_constant "$work/wp-config.php" DB_CHARSET > /dev/null || fail 'getenv() accepted as a literal'
! wpconfig_read_constant "$work/wp-config.php" WP_HOME > /dev/null || fail 'interpolated string accepted'
! wpconfig_read_constant "$work/wp-config.php" DB_COLLATE > /dev/null || fail 'missing constant reported as a value'
options=$(wpconfig_client_options user 'p"w' 'localhost:/run/mysqld/mysqld.sock')
grep -qx 'host="localhost"' <<<"$options" && grep -qx 'socket="/run/mysqld/mysqld.sock"' <<<"$options" || fail "socket host: $options"
grep -qx 'password="p\\"w"' <<<"$options" || fail "password quoting: $options"
options=$(wpconfig_client_options user pw 'db.example:3307')
grep -qx 'host="db.example"' <<<"$options" && grep -qx 'port=3307' <<<"$options" || fail "host:port: $options"
options=$(wpconfig_client_options user pw '[::1]:3308')
grep -qx 'host="::1"' <<<"$options" && grep -qx 'port=3308' <<<"$options" || fail "ipv6: $options"
mkdir -p "$work/site/htdocs" "$work/nested/inner"
cp "$work/wp-config.php" "$work/site/wp-config.php"
test "$(wpconfig_locate "$work/site/htdocs")" = "$work/site/wp-config.php" || fail 'parent wp-config.php not found'
cp "$work/wp-config.php" "$work/nested/wp-config.php"
touch "$work/nested/wp-settings.php"
! wpconfig_locate "$work/nested/inner" > /dev/null || fail "another install's wp-config.php was used"
echo 'PASS: wp-config.php literals, escapes, comments and DB_HOST forms are read without running PHP'
