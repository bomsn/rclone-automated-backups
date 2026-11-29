#!/bin/bash

# Read live site files under their owner's permissions. Only the private SQL
# dump and completed archive are handled by the privileged backup process.
# A job without root cannot switch users; it reads with its own permissions,
# which is all a non-root job can ever reach.
run_site_reader() {
    local source="$1" uid; shift
    uid=$(stat -c %u -- "$source") || return 1
    if [ "$uid" = "$(id -u)" ]; then
        "$@"
    elif [ "$(id -u)" != 0 ]; then
        "$@"
    else
        (cd / && sudo -u "#$uid" -- "$@")
    fi
}

create_site_tar() {
    local output="$1" source="$2" sql="${3:-}"; shift 3
    local plain="$output" snapshot='' uid gid required available result=0
    if ! run_site_reader "$source" tar --warning=no-file-changed --transform 's,^\./,,' "$@" -cf - -C "$source" . > "$plain"; then
        # Files that changed while being read fail the first pass, so a private
        # snapshot of the site is archived instead. Both the copy and its reader
        # run as the site owner, never giving root a live tree. The failed pass's
        # archive is removed first: the free-space check must see the disk the
        # snapshot will actually use.
        rm -f -- "$plain"
        required=$(run_site_reader "$source" du -sb -- "$source" | cut -f1) || return 1
        available=$(df -B1 -- "${output%/*}" | awk 'NR==2 {print $4}') || return 1
        if [ "$available" -le "$((required * 3))" ]; then
            echo "Not enough free space for a consistent snapshot of $source: $((required * 3)) bytes needed, $available available in ${output%/*}." >&2
            return 1
        fi
        snapshot=$(mktemp -d "${BACKUP_WORK_ROOT:-/var/tmp}/rclone-site-snapshot.XXXXXXXXXX") || return 1
        # Hand the snapshot to the site owner who reads into it. Without root the
        # reader is this job itself, which already owns the snapshot.
        if [ "$(id -u)" = 0 ]; then
            uid=$(stat -c %u -- "$source") gid=$(stat -c %g -- "$source")
            chown "$uid:$gid" "$snapshot" || return 1
        fi
        if ! run_site_reader "$source" cp -a --no-preserve=ownership -- "$source/." "$snapshot/" ||
           ! run_site_reader "$source" tar --transform 's,^\./,,' "$@" -cf - -C "$snapshot" . > "$plain"; then
            result=1
        fi
        rm -rf -- "$snapshot"
        [ "$result" = 0 ] || return 1
    fi
    if [ -n "$sql" ]; then
        tar -rf "$plain" -C "${sql%/*}" -- "${sql##*/}" || return 1
    fi
}

create_site_archive() {
    local output="$1" source="$2" sql="${3:-}"; shift 3
    local plain="${output}.uncompressed"
    create_site_tar "$plain" "$source" "$sql" "$@" || return 1
    if ! gzip -c -- "$plain" > "$output"; then
        rm -f -- "$plain" "$output"
        return 1
    fi
    rm -f -- "$plain"
}

create_incremental_tree() {
    local source="$1" work="$2" extractor="$3"; shift 3
    local required available snapshot_site snapshot_identity
    [ "$(id -u)" = 0 ] && [ -d "$source" ] && [ "$(stat -c %u -- "$source")" != 0 ] || return 1
    [ "$(realpath -e -- "$source")" = "$source" ] && [ "$source" != / ] || return 1
    [ "$(realpath -e -- "$work")" = "$work" ] && [ "$(stat -c %u:%a -- "$work")" = 0:700 ] || return 1
    [ -f "$extractor" ] && [ ! -L "$extractor" ] && [ "$(stat -c %u -- "$extractor")" = 0 ] &&
        [ "$((8#$(stat -c %a -- "$extractor") & 0022))" = 0 ] || return 1
    required=$(run_site_reader "$source" du -sb -- "$source" | cut -f1) || return 1
    available=$(df -B1 -- "$work" | awk 'NR==2 {print $4}') || return 1
    if ! [[ "$required" =~ ^[0-9]+$ ]] || [ "$available" -le "$((required * 3 + 67108864))" ]; then
        echo 'Insufficient private snapshot space. Aborting incremental backup.' >&2
        return 1
    fi
    mkdir -m 700 -- "$work/incremental-tree" || return 1
    snapshot_site="$work/incremental-tree/${source#/}"
    mkdir -p -- "$snapshot_site" || return 1
    create_site_tar "$work/site-files.tar" "$source" '' "$@" || return 1
    snapshot_identity=$(python3 "$extractor" identity "$snapshot_site") || return 1
    python3 "$extractor" archive "$snapshot_site" --identity "$snapshot_identity" < "$work/site-files.tar" || return 1
    rm -f -- "$work/site-files.tar"
}
