#!/bin/sh
set -e

# The npt@ tunnels, atsc-apply and their polkit rule run as sshnpd's user
user=$(sed -n 's/^[[:space:]]*User[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
    /etc/systemd/system/sshnpd.service.d/override.conf 2>/dev/null | tail -n 1)
no_user=
if [ -n "$user" ]; then
    if id "$user" >/dev/null 2>&1; then
        /usr/lib/noports/set-services-user.sh "$user" || true
    else
        no_user=yes
    fi
fi

# The value of atsign: under the atsign: section, without quotes or comment
atsign=$(sed -n '/^atsign:/,/^[^[:space:]#]/{
/^[[:space:]][[:space:]]*atsign:/{
s/^[[:space:]]*atsign://
s/#.*//
p
q
}
}' /etc/noports/sshnpd.yaml 2>/dev/null | tr -d "\"' \t")
not_configured=
case "$atsign" in
'' | '~' | null) not_configured=yes ;;
esac

if [ -d /run/systemd/system ]; then
    systemctl daemon-reload
    # A run that stays goes on with the version it started with; the timer
    # starts the next one
    # NOTE before the install time below, which such a run would report beside
    # its own version
    systemctl --quiet stop atsc-apply.service || true
fi

/usr/lib/noports/install-note.sh postinstall "$1" ||
    echo "the time of this install could not be written to /var/lib/noports/installed"

if [ -d /run/systemd/system ]; then
    echo "Systemd detected. Configuring sshnpd service..."
    case "$(systemctl is-enabled sshnpd.service 2>/dev/null || true)" in
    masked*) ;;
    *)
        systemctl enable sshnpd.service
        systemctl restart sshnpd.service
        ;;
    esac

    # Running tunnels move to the new binary
    systemctl try-restart 'npt@*.service' || true
else
    echo "Systemd not detected or not running. Skipping service activation."
fi

restart=", then run: sudo systemctl restart sshnpd"
if [ -n "$no_user" ]; then
    user_restart="$restart"
    [ -z "$not_configured" ] || user_restart=
    echo "NoPorts: sshnpd has no user to run as on this host. Name the user that holds its keys with: sudo /usr/lib/noports/set-services-user.sh <user>$user_restart"
fi
if [ -n "$not_configured" ]; then
    echo "NoPorts: sshnpd is not configured yet. Name its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml$restart"
fi
