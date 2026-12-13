#!/bin/sh
# Keeps /var/lib/noports/installed, the time the NoPorts package was last
# installed, upgraded or reinstalled, one UTC time on one line. Usage:
# install-note.sh postinstall|preremove <the first argument the package
# manager gave that script>. Run as root.
# NOTE only a package manager's own arguments write or remove the note: deb's
# postinst gets abort-upgrade and the like on a rollback, and rpm runs the old
# package's preremove with 1 after the new postinstall.
# NOPORTS_ROOT, when set, is the directory the path is written under.
set -e

file="${NOPORTS_ROOT:-}/var/lib/noports/installed"

case "$1:$2" in
postinstall:configure | postinstall:1 | postinstall:2)
  tmp="$file.tmp"
  trap 'rm -f "$tmp"' EXIT
  date -u +%Y-%m-%dT%H:%M:%SZ >"$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$file"
  ;;
preremove:remove | preremove:0)
  rm -f "$file"
  ;;
esac
