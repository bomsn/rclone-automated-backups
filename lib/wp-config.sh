#!/usr/bin/env bash

# Read WordPress database settings from wp-config.php as text, without running
# PHP. wp-config.php is site-controlled code: `wp config get` executes it, so a
# process that must not run the site's code ( a job without root whose site
# belongs to another user, or a site whose PHP fails under the CLI ) reads the
# literal define() values here instead. Anything that is not a plain literal
# ( getenv(), a constant, string concatenation ) is refused rather than guessed.
source "$(dirname "${BASH_SOURCE[0]}")/mysql-options.sh"
source "$(dirname "${BASH_SOURCE[0]}")/privilege.sh"

# The wp-config.php WordPress itself would load for a site directory: the
# directory's own, else the parent's when the parent is not another install
# ( WordPress's rule, which also covers the WordOps htdocs layout ).
wpconfig_locate() {
    local dir="${1%/}" parent
    parent=$(dirname -- "$dir")
    if [ -f "$dir/wp-config.php" ]; then
        printf '%s\n' "$dir/wp-config.php"
    elif [ -f "$parent/wp-config.php" ] && [ ! -f "$parent/wp-settings.php" ]; then
        printf '%s\n' "$parent/wp-config.php"
    else
        return 1
    fi
}

# Print the literal value of define( '<NAME>', '<value>' ), or the $table_prefix
# assignment when NAME is "table_prefix". The first live definition wins, as in
# PHP; definitions inside /* */ blocks and // or # comments are ignored.
wpconfig_read_constant() {
    local value
    value=$(python3 -I - "$1" "$2" <<'PY'
import re, sys
path, name = sys.argv[1], sys.argv[2]
literal = r"""(?P<q>['"])(?P<v>(?:\\.|(?!(?P=q)).)*)(?P=q)"""
if name == "table_prefix":
    pattern = re.compile(r"^\s*\$table_prefix\s*=\s*" + literal + r"\s*;")
else:
    if not re.fullmatch(r"[A-Z_][A-Z0-9_]*", name):
        sys.exit(2)
    pattern = re.compile(r"""^\s*define\s*\(\s*(['"])""" + name + r"""\1\s*,\s*""" + literal + r"""\s*\)\s*;""")

def unquote(quote, raw):
    if quote == "'":
        return re.sub(r"\\([\\'])", r"\1", raw)
    # Double quotes interpolate variables and numeric escapes; only plain text
    # with the simple escapes below is a literal this reader can trust. Escapes
    # are consumed left to right, as PHP does, so "\\x" is a backslash and an x.
    escapes = {"n": "\n", "t": "\t", "r": "\r", "v": "\v", "e": "\x1b", "f": "\f", "\\": "\\", "$": "$", '"': '"'}
    out, i = [], 0
    while i < len(raw):
        char = raw[i]
        if char == "\\" and i + 1 < len(raw):
            following = raw[i + 1]
            if following in "01234567xu":
                raise ValueError("numeric escape")
            out.append(escapes.get(following, "\\" + following))
            i += 2
            continue
        if char == "$" and i + 1 < len(raw) and (raw[i + 1].isalpha() or raw[i + 1] in "_{"):
            raise ValueError("interpolation")
        out.append(char)
        i += 1
    return "".join(out)

def still_in_block(line, in_block):
    # Track /* */ across lines, ignoring comment markers inside quoted strings
    # ( a password may contain "/*" ) and after // or # line comments.
    i, quote = 0, None
    while i < len(line):
        pair = line[i:i + 2]
        if in_block:
            if pair == "*/":
                in_block = False
                i += 2
                continue
        elif quote:
            if line[i] == "\\":
                i += 2
                continue
            if line[i] == quote:
                quote = None
        elif line[i] in "'\"":
            quote = line[i]
        elif pair == "/*":
            in_block = True
            i += 2
            continue
        elif pair == "//" or line[i] == "#":
            break
        i += 1
    return in_block

in_block = False
with open(path, encoding="utf-8", errors="surrogateescape") as handle:
    for line in handle:
        if not in_block:
            match = pattern.match(line)
            if match:
                try:
                    value = unquote(match.group("q"), match.group("v"))
                except ValueError:
                    sys.exit(1)
                sys.stdout.write(value + "x")
                sys.exit(0)
        in_block = still_in_block(line, in_block)
sys.exit(1)
PY
    ) || return 1
    # A sentinel keeps a value's trailing newlines from being trimmed.
    printf '%s' "${value%x}"
}

# MySQL client options for WordPress's DB_HOST syntax: host, host:port,
# host:/socket, [ipv6]:port ( mirrors wpdb::parse_db_host ). The password stays
# out of every argument list.
wpconfig_client_options() {
    local user="$1" pass="$2" spec="$3" host port='' socket=''
    host="$spec"
    if [[ "$spec" == *:/* ]]; then
        host="${spec%%:/*}"
        socket="${spec#"$host":}"
    fi
    if [ "$(tr -cd ':' <<<"$host" | wc -c)" -gt 1 ]; then
        [[ "$host" =~ ^\[?([0-9a-fA-F:]+)(\]:([0-9]+))? ]] || return 1
    else
        [[ "$host" =~ ^([^:/]*)(:([0-9]+))? ]] || return 1
    fi
    host="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[3]}"
    printf '[client]\nuser=%s\npassword=%s\n' "$(mysql_option_quote "$user")" "$(mysql_option_quote "$pass")"
    [ -z "$host" ] || printf 'host=%s\n' "$(mysql_option_quote "$host")"
    [ -z "$port" ] || printf 'port=%s\n' "$port"
    [ -z "$socket" ] || printf 'socket=%s\n' "$(mysql_option_quote "$socket")"
}

# Run the mysql client against the database a wp-config.php names:
#   wpconfig_mysql <wp-config.php> [mysql arguments...]
# The database name is appended last. Options live in a private temporary file.
wpconfig_mysql() {
    local config="$1" name user pass host options rc=0
    shift
    name=$(wpconfig_read_constant "$config" DB_NAME) && [ -n "$name" ] || { echo "DB_NAME in $config is missing or not a plain value." >&2; return 1; }
    user=$(wpconfig_read_constant "$config" DB_USER) && [ -n "$user" ] || { echo "DB_USER in $config is missing or not a plain value." >&2; return 1; }
    pass=$(wpconfig_read_constant "$config" DB_PASSWORD) || { echo "DB_PASSWORD in $config is missing or not a plain value." >&2; return 1; }
    host=$(wpconfig_read_constant "$config" DB_HOST) || { echo "DB_HOST in $config is missing or not a plain value." >&2; return 1; }
    options=$(umask 077; mktemp "$(work_directory)"/rclone-wpconfig-client.XXXXXXXXXX) || return 1
    if wpconfig_client_options "$user" "$pass" "$host" > "$options"; then
        mysql --defaults-extra-file="$options" "$@" -- "$name" || rc=$?
    else
        echo "DB_HOST in $config could not be parsed." >&2
        rc=1
    fi
    rm -f -- "$options"
    return "$rc"
}

# The site URL stored in the database ( siteurl option ), read with SQL only.
wpconfig_site_url() {
    local config prefix
    config=$(wpconfig_locate "$1") || return 1
    prefix=$(wpconfig_read_constant "$config" table_prefix) || return 1
    [[ "$prefix" =~ ^[A-Za-z0-9_]+$ ]] || return 1
    wpconfig_mysql "$config" -N -B -e "SELECT option_value FROM \`${prefix}options\` WHERE option_name = 'siteurl' LIMIT 1"
}
