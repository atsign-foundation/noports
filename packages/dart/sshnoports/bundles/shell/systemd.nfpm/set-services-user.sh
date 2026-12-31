#!/bin/sh
# Makes <user> the user sshnpd, the npt@ tunnels and atsc-apply run as, the
# user the polkit rule lets start, stop, restart and reset-failed sshnpd and
# the tunnels, and the owner of the state directory /var/lib/noports/services
# and everything in it. It replaces only the User= line of sshnpd's
# override.conf, and leaves it as it is when it already names <user>'s
# account, by name or uid, and refuses, changing nothing, when that file has
# no User= line. When it changes that line it prints one line saying to
# restart sshnpd and check it. It does not restart sshnpd and does not touch
# /etc/noports/sshnpd.yaml. Run as root.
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
uid=$(id -u "$1")
gid=$(id -g "$1")
# User= lines and chown take the numeric uid/gid: every systemd version
# accepts a uid (a dotted name is refused before v245), and numbers carry
# no ambiguity (an account NAMED "1000" is not uid 1000). Only the polkit
# rule needs the account's name, because polkit compares subject.user; the
# name goes into that rule through sed, inside double quotes, so what must
# stay out is anything that would break either: whitespace, quotes,
# slashes, '&' and '\'. Dots, capitals and digits are fine there.
if ! printf '%s\n' "$name" | grep -Eqx '[a-zA-Z0-9_.][a-zA-Z0-9_.-]*[$]?'; then
  echo "$0: the user name $name cannot be written into a polkit rule" >&2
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

for unit in npt@ atsc-apply; do
  dir="$root/etc/systemd/system/$unit.service.d"
  mkdir -p "$dir"
  printf '# Written by %s\n[Service]\nUser=%s\n' "$0" "$uid" >"$dir/override.conf"
done

# Read User= as systemd does: all digits is a uid, anything else is a
# name to resolve. (id reads digits as a NAME first, the opposite, so an
# account named like a number would make it misread a uid line.)
current=$(sed -n "s/$user_line[[:space:]]*\([^[:space:]]*\).*/\1/p" "$daemon" | tail -n 1)
case "$current" in
# The || keeps a dead account's name (id fails) from killing this set -e
# shell half-way: an unresolvable current user just means "rewrite it".
'' | *[!0-9]*) current_uid=$(id -u "$current" 2>/dev/null) || current_uid='' ;;
*) current_uid=$current ;;
esac
if [ "$current_uid" != "$uid" ]; then
  cp -p "$daemon" "$daemon.tmp"
  sed "s/$user_line.*/User=$uid/" "$daemon" >"$daemon.tmp"
  mv "$daemon.tmp" "$daemon"
  echo "$0: restart sshnpd to run it as $name ($uid), then check it with: systemctl status sshnpd"
fi

rules="$root/etc/polkit-1/rules.d/50-noports-services.rules"
mkdir -p "$(dirname "$rules")"
sed "s/\"NOPORTS_USER\"/\"$name\"/" "$(dirname "$0")/50-noports-services.rules" >"$rules.tmp"
chmod 644 "$rules.tmp"
mv "$rules.tmp" "$rules"

state="$root/var/lib/noports/services"
mkdir -p "$state"
# chown takes the NAME: unlike systemd, chown reads a numeric operand as
# a name first, so handing it the uid would pick the wrong account
# exactly when one is named like a number.
chown "$name:$group" "$state"
# NOTE only directories and files with one link change owner, and no link is followed
find "$state" -xdev -mindepth 1 \( -type d -o -links 1 \) -exec chown -h "$name:$group" {} +
chmod 755 "$state"

if [ -z "$root" ] && [ -d /run/systemd/system ]; then
  systemctl daemon-reload
fi
