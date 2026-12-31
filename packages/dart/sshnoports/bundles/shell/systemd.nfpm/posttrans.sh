#!/bin/sh
set -e

# NOTE rpm runs this after the old package's preremove, which can have
# stopped and disabled sshnpd
if [ -d /run/systemd/system ]; then
    case "$(systemctl is-enabled sshnpd.service 2>/dev/null || true)" in
    masked*) ;;
    *)
        systemctl enable sshnpd.service
        systemctl start sshnpd.service
        ;;
    esac
fi
