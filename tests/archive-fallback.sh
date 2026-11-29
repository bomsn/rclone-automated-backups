#!/usr/bin/env bash
# When files change during the first archive pass, the archive is rebuilt from a
# private snapshot. The failed pass's partial archive must not count against the
# free-space check, and a real shortage must be reported, not fail silently.
set -euo pipefail
source_dir=$(cd "$(dirname "$0")/.." && pwd)
source "$source_dir/lib/archive.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$work/site/sub" "$work/out"
printf 'content\n' > "$work/site/sub/file"
export BACKUP_WORK_ROOT="$work"

# The first tar pass writes a large partial archive and reports changed files.
tar_calls=0
tar() {
    tar_calls=$((tar_calls + 1))
    if [ "$tar_calls" -eq 1 ]; then
        head -c 4096 /dev/zero
        return 1
    fi
    command tar "$@"
}
du() { printf '1000\t%s\n' "${@: -1}"; }
rm -f "$work/seen"
df() {
    # Runs inside $( ), so the observation is written to a file.
    if [ -e "$work/out/archive.tar" ]; then echo present > "$work/seen"; else echo absent > "$work/seen"; fi
    printf 'Filesystem 1B-blocks Used Available\nfake 0 0 %s\n' "$fake_available"
}

fake_available=2000
if create_site_tar "$work/out/archive.tar" "$work/site" '' 2> "$work/err"; then
    fail 'a shortage of space was not reported as a failure'
fi
grep -q 'Not enough free space for a consistent snapshot' "$work/err" || fail "no reason given: $(cat "$work/err")"
test "$(cat "$work/seen")" = absent || fail 'the failed pass archive was still on disk during the space check'
test ! -e "$work/out/archive.tar" || fail 'a partial archive was left behind'

tar_calls=0
fake_available=999999
create_site_tar "$work/out/archive.tar" "$work/site" '' || fail 'the snapshot fallback failed with enough space'
command tar -tf "$work/out/archive.tar" | grep -cx 'sub/file' > /dev/null || fail 'the snapshot archive lacks the site files'
test -z "$(find "$work" -maxdepth 1 -name 'rclone-site-snapshot.*' -print -quit)" || fail 'the snapshot was not removed'
echo 'PASS: the snapshot fallback frees the failed pass first and reports a real shortage'
