#!/bin/sh
# Makes <user> the user the npt@ tunnels and atsc-apply run as, the user the
# polkit rule lets start, stop, restart and reset-failed sshnpd and the
# tunnels, and the owner of the state directory /var/lib/noports/services.
# Give it the user sshnpd runs as. Run as root.
set -e

if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 <user>" >&2
  exit 1
fi
if ! name=$(id -nu "$1" 2>/dev/null); then
  echo "$0: there is no user $1" >&2
  exit 1
fi
root="${NOPORTS_ROOT:-}"

for unit in npt@ atsc-apply; do
  dir="$root/etc/systemd/system/$unit.service.d"
  mkdir -p "$dir"
  printf '# Written by %s\n[Service]\nUser=%s\n' "$0" "$1" >"$dir/override.conf"
done

rules="$root/etc/polkit-1/rules.d/50-noports-services.rules"
mkdir -p "$(dirname "$rules")"
sed "s/\"NOPORTS_USER\"/\"$name\"/" "$(dirname "$0")/50-noports-services.rules" >"$rules.tmp"
chmod 644 "$rules.tmp"
mv "$rules.tmp" "$rules"

state="$root/var/lib/noports/services"
mkdir -p "$state"
chown "$name" "$state"
chmod 755 "$state"
