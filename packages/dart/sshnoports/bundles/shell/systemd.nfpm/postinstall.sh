#!/bin/sh
set -e

# The npt@ tunnels, atsc-apply and their polkit rule run as sshnpd's user
user=$(sed -n 's/^[[:space:]]*User[[:space:]]*=[[:space:]]*\([^[:space:]]*\).*/\1/p' \
    /etc/systemd/system/sshnpd.service.d/override.conf | tail -n 1)
/usr/lib/noports/set-services-user.sh "$user" ||
    echo "atsc services apply cannot manage units until set-services-user.sh names a user"

/usr/lib/noports/install-note.sh postinstall "$1" ||
    echo "the time of this install could not be written to /var/lib/noports/installed"

# Check if systemd is running (PID 1 is systemd)
if [ -d /run/systemd/system ]; then
    echo "Systemd detected. Configuring sshnpd service..."
    
    # Reload to pick up the new .service file
    systemctl daemon-reload
    
    # Enable the service (starts on boot)
    systemctl enable sshnpd.service
    
    # Start the service now
    systemctl start sshnpd.service

    # Running tunnels move to the new binary
    systemctl try-restart 'npt@*.service' || true
else
    echo "Systemd not detected or not running. Skipping service activation."
fi