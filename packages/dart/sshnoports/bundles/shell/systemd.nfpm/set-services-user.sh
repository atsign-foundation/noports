#!/bin/sh
# Makes <user> the user sshnpd, the npt@ tunnels and atsc-apply run as, the
# user the polkit rule lets start, stop, restart and reset-failed sshnpd and
# the tunnels, and the owner of the state directory /var/lib/noports/services
# and everything in it. It replaces only the User= line of sshnpd's
# override.conf, and leaves it as it is when it already names <user>'s
# account, by name or uid; it refuses, changing nothing, when that file has
# no User= line, or when /etc/noports/sshnpd.yaml exists and <user> cannot
# read it. It does not restart sshnpd. Run as root.
# NOPORTS_ROOT, when set, is the directory the paths are written under, and
# systemd is then not reloaded.
set -e

if [ $# -ne 1 ] || [ -z "$1" ]; then
  echo "Usage: $0 <user>" >&2
  exit 1
fi
if ! name=$(id -nu "$1" 2>/dev/null) || ! group=$(id -gn "$1" 2>/dev/null); then
  echo "$0: there is no user $1" >&2
  exit 1
fi
if ! printf '%s\n' "$name" | grep -Eqx '[a-z_][a-z0-9_-]*[$]?'; then
  echo "$0: the user name $name cannot be written into a unit or a polkit rule" >&2
  exit 1
fi
root="${NOPORTS_ROOT:-}"

daemon="$root/etc/systemd/system/sshnpd.service.d/override.conf"
user_line='^[[:space:]]*User[[:space:]]*='
if [ ! -f "$daemon" ]; then
  echo "$0: $daemon does not exist, so sshnpd's user cannot be named" >&2
  exit 1
fi
if ! grep -q "$user_line" "$daemon"; then
  echo "$0: $daemon has no User= line, so sshnpd's user cannot be named" >&2
  exit 1
fi

settings="$root/etc/noports/sshnpd.yaml"
# NOTE only root can run setpriv as another user
can_read() {
  if [ "$(id -u "$name")" = "$(id -u)" ]; then
    test -r "$1"
  else
    setpriv --reuid "$name" --regid "$(id -g "$name")" --init-groups test -r "$1"
  fi
}
if [ -f "$settings" ] && ! can_read "$settings"; then
  echo "$0: $name cannot read $settings; to let $name's group read it, run: chgrp $group $settings && chmod g+r $settings" >&2
  exit 1
fi

for unit in npt@ atsc-apply; do
  dir="$root/etc/systemd/system/$unit.service.d"
  mkdir -p "$dir"
  printf '# Written by %s\n[Service]\nUser=%s\n' "$0" "$name" >"$dir/override.conf"
done

current=$(sed -n "s/$user_line[[:space:]]*\([^[:space:]]*\).*/\1/p" "$daemon" | tail -n 1)
if [ "$(id -u "$current" 2>/dev/null)" != "$(id -u "$name")" ]; then
  cp -p "$daemon" "$daemon.tmp"
  sed "s/$user_line.*/User=$name/" "$daemon" >"$daemon.tmp"
  mv "$daemon.tmp" "$daemon"
fi

rules="$root/etc/polkit-1/rules.d/50-noports-services.rules"
mkdir -p "$(dirname "$rules")"
sed "s/\"NOPORTS_USER\"/\"$name\"/" "$(dirname "$0")/50-noports-services.rules" >"$rules.tmp"
chmod 644 "$rules.tmp"
mv "$rules.tmp" "$rules"

state="$root/var/lib/noports/services"
mkdir -p "$state"
chown "$name:$group" "$state"
# NOTE only directories and files with one link change owner, and no link is followed
find "$state" -xdev -mindepth 1 \( -type d -o -links 1 \) -exec chown -h "$name:$group" {} +
chmod 755 "$state"

if [ -z "$root" ] && [ -d /run/systemd/system ]; then
  systemctl daemon-reload
fi
