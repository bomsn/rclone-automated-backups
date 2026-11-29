#!/usr/bin/env bash

# Absolute form of an operator path. New installs keep their state under the
# absolute /var/lib/rclone-automated-backups; older layouts used paths relative to
# the tool's folder, which resolve against the working directory.
operator_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$PWD" "$1" ;;
    esac
}

# A cron job must not live below a directory a website user can replace.
# Walk descriptors rather than validating a pathname and reopening it later.
# Every ancestor must belong to root or the operator, and the state directory
# itself to the operator. Run as root that is "root-owned all the way down";
# without root it admits the usual root-owned /home above the operator's home.
prepare_operator_directory() {
    python3 - "$1" <<'PY'
import os,stat,sys
if not sys.argv[1]:raise ValueError('Choose a dedicated backup state directory')
path=os.path.abspath(sys.argv[1])
components=path.split('/')[1:]
if not components or components==['']:raise ValueError('Choose a dedicated backup state directory')
euid=os.geteuid()
current=os.open('/',os.O_RDONLY|os.O_DIRECTORY)
try:
    for index,component in enumerate(components):
        try:os.mkdir(component,0o700,dir_fd=current)
        except FileExistsError:pass
        child=os.open(component,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=current)
        info=os.fstat(child)
        writable=info.st_mode&0o022
        last=index==len(components)-1
        trusted=info.st_uid==euid if last else info.st_uid in (0,euid)
        if not trusted or (writable and (not info.st_mode&stat.S_ISVTX or last)):
            os.close(child)
            if euid==0:raise ValueError('Backup state must stay below operator-owned directories; use /var/lib/rclone-automated-backups')
            raise ValueError('Backup state must stay below directories owned by root or by you that nobody else can write to; set RCLONE_BACKUP_STATE_DIR to such a directory')
        os.close(current);current=child
finally:os.close(current)
PY
}

# Print the secret held in a file given instead of a command-line argument, which
# every local user can read in /proc while the command runs. The file must be a
# non-empty regular file owned by the operator ( root when run with sudo ) that
# nobody else can read; its first line is the secret.
read_secret_file() {
    local path="$1" mode value=""
    [ -f "$path" ] && [ ! -L "$path" ] && [ "$(stat -c %u -- "$path")" = "$(id -u)" ] || return 1
    mode=$(stat -c %a -- "$path") || return 1
    (( (8#$mode & 0077) == 0 )) || return 1
    IFS= read -r value < "$path" || [ -n "$value" ] || return 1
    value=${value%$'\r'}
    [ -n "$value" ] || return 1
    printf '%s' "$value"
}

validate_operator_file() {
    local path="$1" mode
    [ -f "$path" ] && [ ! -L "$path" ] && [ -O "$path" ] || return 1
    mode=$(stat -c %a -- "$path") || return 1
    (( (8#$mode & 0022) == 0 ))
}

# Retain lock inodes used by older jobs, but never truncate a symlink or an
# attacker-owned file in /tmp. A trusted sticky parent prevents replacement
# between validation and opening the root-owned regular file.
prepare_backup_lock() {
    local path="$1" parent mode
    parent=$(dirname -- "$path")
    if [[ -L "$parent" || ! -d "$parent" || ! -O "$parent" ]]; then
        echo 'Untrusted backup lock directory.' >&2
        return 1
    fi
    mode=$(stat -c %a -- "$parent") || return 1
    if (( (8#$mode & 0022) != 0 && (8#$mode & 01000) == 0 )); then
        echo 'Backup lock directory permits unsafe replacement.' >&2
        return 1
    fi
    if [[ ! -e "$path" && ! -L "$path" ]]; then
        (umask 077; set -o noclobber; : > "$path") 2>/dev/null || true
    fi
    if [[ -L "$path" || ! -f "$path" || ! -O "$path" || $(stat -c %h -- "$path") != 1 ]]; then
        echo 'Backup lock must be an owned regular file with one link.' >&2
        return 1
    fi
    mode=$(stat -c %a -- "$path") || return 1
    if (( (8#$mode & 0022) != 0 )); then
        # Older jobs created this owned inode with their process umask. Tighten
        # it in place so running legacy jobs still share the same flock inode.
        chmod 600 -- "$path" || return 1
    fi
}
