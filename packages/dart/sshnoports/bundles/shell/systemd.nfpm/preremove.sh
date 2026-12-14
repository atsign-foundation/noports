#!/bin/sh
set -e

if [ -d /run/systemd/system ]; then
    # deb passes "remove" and rpm passes 0 on a removal, not on an upgrade
    case "$1" in
    remove | 0)
        # NOTE before the stops below, which a run in progress would undo
        systemctl disable --now atsc-apply.timer || true
        systemctl stop atsc-apply.service || true
        ;;
    esac
    echo "Stopping and disabling service..."
    systemctl stop sshnpd.service || true
    systemctl disable sshnpd.service || true
    case "$1" in
    remove | 0)
        systemctl stop 'npt@*.service' || true
        ;;
    esac
fi

/usr/lib/noports/install-note.sh preremove "$1" || true
