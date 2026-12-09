#!/bin/sh
set -e

if [ -d /run/systemd/system ]; then
    echo "Stopping and disabling service..."
    systemctl stop sshnpd.service || true
    systemctl disable sshnpd.service || true
    # deb passes "remove" and rpm passes 0 on a removal, not on an upgrade
    case "$1" in
    remove | 0)
        systemctl disable --now atsc-apply.timer || true
        systemctl stop 'npt@*.service' || true
        ;;
    esac
fi