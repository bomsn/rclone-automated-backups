#!/usr/bin/env bash
# User mode ( no root ): an operator without sudo backs up a WordPress site it owns
# and one another user owns, schedules through its own crontab ( proving cron runs
# it ) or a hosting panel, refuses what it cannot do safely, and restores both
# sites. Root only prepares and inspects; every tool step runs as the operator.
#
#   user-mode-roundtrip.sh <operator> <own-wp-site> <foreign-wp-site> <operator's rclone remote> <remote dir>
#
# Run on a disposable lab, never a production server: it rewrites the sites'
# databases and files. The foreign site must be readable and its directories
# writable by the operator ( for example through a shared group ). The operator's
# existing crontab is restored at the end.
set -euo pipefail
test "$(id -u)" = 0 || exit 1
op=${1:?operator user} own=${2:?own site} foreign=${3:?foreign site} remote=${4:?rclone remote} remote_dir=${5:?remote dir}
src=$(cd "$(dirname "$0")/.." && pwd)
home=$(getent passwd "$op" | cut -d: -f6)
state="$home/.local/state/rclone-automated-backups"
admin=${MYSQL_TEST_DEFAULTS:-/etc/mysql/debian.cnf}
as_op() { runuser -u "$op" -- env -C "$home" "$@"; }
tool() { as_op bash "$src/config.sh" "$@"; }
crontab_of() { runuser -u "$op" -- crontab -l 2>/dev/null || true; }
fail() { echo "FAIL: $*" >&2; exit 1; }
db_of() { sed -n "s/^define( *'DB_NAME', *'\([^']*\)'.*/\1/p" "$1/wp-config.php"; }
blogname() { mysql --defaults-extra-file="$admin" -Nse "SELECT option_value FROM \`$(db_of "$1")\`.wp_options WHERE option_name='blogname'" 2>/dev/null; }
set_blogname() { mysql --defaults-extra-file="$admin" -e "UPDATE \`$(db_of "$1")\`.wp_options SET option_value='$2' WHERE option_name='blogname'" 2>/dev/null; }

saved_crontab=$(mktemp)
crontab_of > "$saved_crontab"
cleanup() {
    local rc=$?
    trap - EXIT
    runuser -u "$op" -- crontab - < "$saved_crontab" || true
    rm -f -- "$saved_crontab" "$foreign/unreadable-by-operator"
    exit "$rc"
}
trap cleanup EXIT
rm -rf -- "$state"
as_op rm -rf -- "$remote_dir/foreign-full" "$remote_dir/own-db" "$remote_dir/foreign-files"
common=(--retention 7 --remote "$remote" --yes)

# 1. Root-only features are refused up front.
if out=$(tool --domain foreign.example --path "$foreign" --type incremental --frequency daily --time 01:00 --location "$remote_dir/x" --password x "${common[@]}" 2>&1); then
    fail 'incremental backup accepted without root'
fi
grep -q 'requires root' <<<"$out" || fail "unexpected incremental refusal: $out"

# 2. wp-cli would run the foreign site's PHP as the operator: refused, with the way out.
if out=$(tool --domain foreign.example --path "$foreign" --type database --frequency daily --time 01:10 --location "$remote_dir/x" "${common[@]}" 2>&1); then
    fail 'wp-cli driver accepted for a site the operator does not own'
fi
grep -q 'db-driver wpconfig' <<<"$out" || fail "unexpected wp-cli refusal: $out"

# 3. Foreign site, full backup, wp-config.php driver, crontab: cron must be seen running.
tool --domain foreign.example --type full --db-driver wpconfig --frequency daily --time 01:20 \
    --location "$remote_dir/foreign-full" --exclude none "${common[@]}" > /dev/null
test -f "$state/cron-verified" || fail 'cron self-test result not recorded'
foreign_job=$(grep -l "^domain_b64=$(printf foreign.example | base64 -w0)$" "$state"/cron_scripts/* | xargs grep -l "^type_b64=$(printf full | base64 -w0)$")
test "$(stat -c '%U %a' "$foreign_job")" = "$op 700" || fail 'job is not private to the operator'
# The only sudo left is run_site_reader's root branch, unreachable without root.
! grep 'sudo' "$foreign_job" | grep -vF 'sudo -u "#$uid"' | grep -q . || fail 'user-mode job calls sudo'
crontab_of | grep -Fq "/bin/bash $foreign_job" || fail 'job not in the operator crontab'
grep -Fq 'unrelated-entry' < <(crontab_of) || fail 'an unrelated crontab entry was lost'
archive=$(as_op find "$remote_dir/foreign-full" -name '*.tar.gz' -print -quit)
test -n "$archive" || fail 'first full backup missing'
as_op tar -tzf "$archive" | grep -c '_database_.*\.sql$' > /dev/null || fail 'full archive lacks its database dump'
as_op tar -tzf "$archive" | grep -cx 'wp-config.php' > /dev/null || fail 'full archive lacks site files'

# 4. Own site, database backup through wp-cli as the operator, hosting-panel schedule.
before=$(crontab_of | wc -l)
tool --domain own.example --path "$own" --type database --frequency weekly --day sunday --time 03:00 \
    --location "$remote_dir/own-db" --scheduler manual "${common[@]}" > "$state/manual.out"
grep -q 'Add this cron job in your hosting panel' "$state/manual.out" || fail 'panel line not shown'
test "$(crontab_of | wc -l)" = "$before" || fail 'a manual schedule changed the crontab'
own_dump=$(as_op find "$remote_dir/own-db" -name '*.sql.gz' -print -quit)
test -n "$own_dump" && as_op gzip -t "$own_dump" || fail 'own database dump missing or corrupt'
as_op zcat "$own_dump" | grep -c 'CREATE TABLE `wp_options`' > /dev/null || fail 'own dump lacks wp_options'

# 4b. Hourly schedules repeat from the chosen first run; a queued run never
# waits past the next one.
out=$(tool --domain own.example --type database --frequency hourly --every 4 --time 02:10 \
    --location "$remote_dir/own-db" --scheduler manual --no-initial "${common[@]}")
grep -Fq '10 2-23/4 * * *' <<<"$out" || fail "4-hourly cron line: $out"
grep -Fq '(02:10, 06:10, 10:10, 14:10, 18:10, 22:10)' <<<"$out" || fail "4-hourly run times: $out"
hourly_job=$(grep -l "^schedule_b64=$(printf hourly | base64 -w0)$" "$state"/cron_scripts/* | head -n 1)
grep -q 'flock -w 14100 ' "$hourly_job" || fail 'hourly lock wait is not bounded by the interval'
out=$(tool --domain own.example --type database --frequency hourly --every 1 --time 03:25 \
    --location "$remote_dir/own-db" --scheduler manual --no-initial "${common[@]}")
grep -Fq '25 * * * *' <<<"$out" || fail "hourly cron line: $out"
if tool --domain own.example --type database --frequency hourly --every 5 --time 03:25 \
    --location "$remote_dir/own-db" --scheduler manual --no-initial "${common[@]}" > /dev/null 2>&1; then
    fail 'an interval that does not divide the day was accepted'
fi

# 5. A scheduled run in cron's bare environment records the proof the manager shows.
runuser -u "$op" -- env -i HOME="$home" PATH=/usr/bin:/bin LOGNAME="$op" bash "$foreign_job"
test -f "$state/status/$(basename "$foreign_job").scheduled" || fail 'scheduled run not recorded'
test -f "$state/status/$(basename "$foreign_job").json" || fail 'success record missing'
# Staging happened in the account's own work directory and was cleaned up.
test "$(printf '%s' "$(sed -n 's/^work_root_b64=//p' "$foreign_job")" | base64 -d)" = "$state/tmp" || fail 'job does not stage in the state work directory'
test -z "$(find "$state/tmp" -mindepth 1 -print -quit)" || fail 'working files were left behind'

# 6. Files the operator cannot read are refused, unless excluded.
install -o "$(stat -c %U "$foreign")" -m 600 /dev/null "$foreign/unreadable-by-operator"
if out=$(tool --domain foreign.example --type files --frequency daily --time 04:00 --location "$remote_dir/foreign-files" \
    --scheduler manual --no-initial "${common[@]}" 2>&1); then
    fail 'an archive with unreadable files was accepted'
fi
grep -q 'cannot read everything' <<<"$out" || fail "unexpected readability refusal: $out"
tool --domain foreign.example --type files --frequency daily --time 04:05 --location "$remote_dir/foreign-files" \
    --exclude unreadable-by-operator --scheduler manual --no-initial "${common[@]}" > /dev/null

# 7. Restore the foreign site in place, importing with the text-read login.
original=$(blogname "$foreign")
set_blogname "$foreign" 'changed after backup'
foreign_hash=$(as_op bash -c "source '$src/lib/metadata.sh'; read_backup_setting '$foreign_job' hash")
as_op bash -s -- "$src" "$foreign" "$archive" "$foreign_hash" "$foreign_job" <<'RESTORE'
set -euo pipefail
src=$1 target=$2 archive=$3 hash=$4 job=$5
source "$src/lib/restore.sh"
RED='' YELLOW='' RESET='' BOLD=''
RESTORE_MODE=origin RESTORE_DB_MODE=origin RESTORE_TARGET_PATH=$target RESTORE_PRESERVE_WPCONFIG=''
capture_restore_identity
restore_user_mode_checks full
restore_archive_files "$archive" false "$hash"
run_restore_db_import full "$job" "$hash"
RESTORE
test "$(blogname "$foreign")" = "$original" || fail 'foreign database not restored'

# 8. Restore the own site's database through wp-cli as the operator.
original=$(blogname "$own")
set_blogname "$own" 'changed after backup'
own_job=$(grep -l "^domain_b64=$(printf own.example | base64 -w0)$" "$state"/cron_scripts/* | xargs grep -l "^schedule_b64=$(printf weekly | base64 -w0)$")
as_op bash -s -- "$src" "$own" "$own_dump" "$own_job" <<'RESTORE'
set -euo pipefail
src=$1 target=$2 dump=$3 job=$4
source "$src/lib/restore.sh"
RED='' YELLOW='' RESET='' BOLD=''
WP_CLI_PATH=$(command -v wp) WP_PHP_BIN=''
RESTORE_MODE=origin RESTORE_DB_MODE=origin RESTORE_TARGET_PATH=$target
RESTORE_SQL_FILE=$(mktemp /var/tmp/rclone-restore-db.XXXXXXXXXX)
gzip -dc -- "$dump" > "$RESTORE_SQL_FILE"
run_restore_db_import database "$job" unused
RESTORE
test "$(blogname "$own")" = "$original" || fail 'own database not restored'

# 9. Disable and enable keep every other crontab line.
as_op bash -s -- "$src" "$foreign_job" "$state" <<'SCHEDULE'
set -euo pipefail
src=$1 job=$2 state=$3
source "$src/lib/schedule.sh"
YELLOW='' RESET='' CRON_WRITE_LOCK_FILE="$state/cron-write.lock"
expression=$(read_backup_setting "$job" cron_expression)
schedule_remove "$expression" "$job" crontab
! crontab -l | grep -Fq "$job"
schedule_install "$expression" "$job" crontab > /dev/null
test "$(crontab -l | grep -cF "$job")" = 1
crontab -l | grep -Fq unrelated-entry
SCHEDULE

echo 'PASS: without root, backups of owned and foreign sites run, schedule through a verified crontab or a panel, refuse unsafe work, and restore'
