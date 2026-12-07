#!/bin/bash
set -eo pipefail

# shellcheck source=./common.sh
source "$(dirname "$0")/common.sh"

[[ $# -eq 0 ]] && { echo "Usage: ./$(basename "$0") <command>"; exit 1; }
[[ $EUID -eq 0 ]] || _err "Run with sudo"

if ! _is_master; then
    _log "Temporary mount $BLUE/mnt/opt$WHITE to $BLUE/opt$WHITE"
    mkdir -p /mnt/opt
    # Keep the bind mount private to the command and its children.
    set -- unshare --mount --propagation private -- bash -ec '
        mount --bind /mnt/opt /opt
        exec "$@"
    ' bash "$@"
fi

"$@" || { _failed; exit 1; }
