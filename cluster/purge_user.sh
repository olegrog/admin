#!/bin/bash
set -eo pipefail

# shellcheck source=./common.sh
source "$(dirname "$0")/common.sh"

[[ $# -eq 1 ]] || { echo "Usage: ./$(basename "$0") <user>"; exit 1; }
[[ $EUID -eq 0 ]] || _err "Run with sudo"
_is_master || _err "Run from the master host"

user=$1

getent passwd "$user" || _warn "User $GREEN$user$RED is not registered"

if _ask_user "delete $user and all his/her files"; then
    if getent passwd "$user" > /dev/null; then
        _log "Kill all user processes"
        killall -9 -u "$user" || :
    fi
    if getent -s files passwd "$user" > /dev/null; then
        _log "Delete UNIX credentials"
        userdel -rf "$user"
    fi
    if getent -s ldap passwd "$user" > /dev/null; then
        _log "Delete LDAP credentials"
        ldapdeleteuser "$user"
    fi
    nscd -i passwd
    _log "Remove user files"
    rm -r "/home/${user:?}" || _failed
    for host in $(_get_hosts); do
        [[ "$(hostname)" == "$host" ]] && continue
        _log "Remove user local files at $GREEN$host$WHITE"
        ssh "$host" rm -rf "$LOCAL_HOME/${user:?}"
    done
    _topic "User $GREEN$user$YELLOW has been purged successfully!"
fi

