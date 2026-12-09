#!/bin/sh
set -e

# Name the user sshnpd runs as in the polkit rule that lets atsc services
# apply start and stop sshnpd and the npt@ tunnels
rules=/etc/polkit-1/rules.d/50-noports-services.rules
if [ -f "$rules" ] && grep -q '"NOPORTS_USER"' "$rules"; then
    user=$(sed -n 's/^User=//p' /etc/systemd/system/sshnpd.service.d/override.conf | tail -n 1)
    name=$(id -nu "$user" 2>/dev/null || true)
    if [ -n "$name" ]; then
        sed -i "s/\"NOPORTS_USER\"/\"$name\"/" "$rules"
    fi
fi

# Check if systemd is running (PID 1 is systemd)
if [ -d /run/systemd/system ]; then
    echo "Systemd detected. Configuring sshnpd service..."
    
    # Reload to pick up the new .service file
    systemctl daemon-reload
    
    # Enable the service (starts on boot)
    systemctl enable sshnpd.service
    
    # Start the service now
    systemctl start sshnpd.service
else
    echo "Systemd not detected or not running. Skipping service activation."
fi