#!/usr/bin/env bash
# Builds the NoPorts deb and rpm packages with stand-in binaries and runs the
# scenarios of features/sshnpd/package_install.feature against them, each in
# its own container with systemd as PID 1 and no network. See README.md.
#
# usage: run.sh <command>...
#   images      build the np-pkgtest-* images (OS images and the pinned nfpm)
#   packages    build the packages under $OUT/pkgs
#   scenarios   run every scenario on every image, on both arms
#   full        run one scenario per image with the shipped 5-minute timer
#   shapes      print which sshnpd.yaml shapes the install calls unconfigured
#   detector    show the conffile-question detector catching a real question
#   mutants     take single lines out of the fix and show their scenarios fail
#   real        build the real sshnpd and run it from the package
#   tarballs    build release-shaped archives and the universal.sh variants
#   tarball     run the scenarios in which universal.sh installs from them
#   all         every command above, in that order
# Environment: OUT (results directory), JOBS (containers at once, default 8),
# IMAGES, ARMS ("fix v601"), ONLY (a regex over scenario ids, such as "^s0[1-3]"),
# FAST (the retry period, in seconds, the scenarios shorten the timer to),
# REAL_ATSC (the compiled atsc the treal arm packs, default $OUT/real/atsc).
set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
pkgdir="$repo/packages/dart/sshnoports"
feature="$repo/features/sshnpd/package_install.feature"
OUT=${OUT:-$(mktemp -d "${TMPDIR:-/tmp}/np-pkgtest.XXXXXX")}
JOBS=${JOBS:-8}
FAST=${FAST:-15}
IMAGES=${IMAGES:-"debian-12 ubuntu-22-04 ubuntu-24-04 fedora almalinux-9"}
ARMS=${ARMS:-"fix v601"}
ONLY=${ONLY:-.}
RUNID=${RUNID:-$$}
NFPM_COMMIT=be6fd83eed6f241359ae3e7d340a13f197ae6463
NFPM_IMAGE=np-pkgtest-nfpm:${NFPM_COMMIT:0:7}
ARCH=${ARCH:-$(docker version --format '{{.Server.Arch}}')}
REAL_ATSC=${REAL_ATSC:-$OUT/real/atsc}

L_USER_LONG="NoPorts: sshnpd has no user to run as on this host. Name the user that holds its keys with: sudo /usr/lib/noports/set-services-user.sh <user>, then run: sudo systemctl restart sshnpd"
L_USER_SHORT="NoPorts: sshnpd has no user to run as on this host. Name the user that holds its keys with: sudo /usr/lib/noports/set-services-user.sh <user>"
L_CONFIG="NoPorts: sshnpd is not configured yet. Name its Atsign and a manager or policy Atsign in /etc/noports/sshnpd.yaml, then run: sudo systemctl restart sshnpd"
OVERRIDES="/etc/systemd/system/sshnpd.service.d/override.conf /etc/systemd/system/npt@.service.d/override.conf /etc/systemd/system/atsc-apply.service.d/override.conf"

mkdir -p "$OUT/pkgs" "$OUT/results" "$OUT/logs" "$OUT/tarballs"

say() { printf '%s\n' "$*" >&2; }

# ---------------------------------------------------------------- images

cmd_images() {
  local i rc=0
  printf 'FROM golang:1.25\nENV CGO_ENABLED=0\nRUN go install github.com/goreleaser/nfpm/v2/cmd/nfpm@%s && nfpm -v\n' \
    "$NFPM_COMMIT" | docker build -t "$NFPM_IMAGE" - >"$OUT/logs/image-nfpm.log" 2>&1 || rc=1
  say "image $NFPM_IMAGE rc=$rc"
  for i in $IMAGES; do
    docker build -t "np-pkgtest-$i:local" -f "$here/images/$i.Dockerfile" "$here/images" \
      >"$OUT/logs/image-$i.log" 2>&1
    say "image np-pkgtest-$i:local rc=$?"
  done
}

# ---------------------------------------------------------------- packages

# stage <label> <tree|tag> <version> [variants] [atsc binary]: variants is a
# space-separated list; with an atsc binary, /usr/bin/sshnpd is the launcher
# that runs it, as in a release
stage() {
  local label=$1 src=$2 version=$3 extra=${4:-} binary=${5:-} s="$OUT/stage/$1" f
  rm -rf "$s" && mkdir -p "$s/sshnp"
  if [ "$src" = tree ]; then
    cp -R "$pkgdir/nfpm.yaml" "$pkgdir/bundles" "$pkgdir/LICENSE" "$s/"
  else
    git -C "$repo" archive "$src" packages/dart/sshnoports/nfpm.yaml \
      packages/dart/sshnoports/bundles packages/dart/sshnoports/LICENSE |
      tar -x -C "$s" --strip-components=3
  fi
  for f in $(sed -n 's|^[[:space:]]*- src: \./sshnp/||p' "$s/nfpm.yaml"); do
    case "$f" in
    *.gz) echo "stand-in $f" | gzip -n >"$s/sshnp/$f" ;;
    *) cp "$here/standin/other" "$s/sshnp/$f" ;;
    esac
  done
  cp "$here/standin/atsc" "$s/sshnp/atsc"
  if [ -n "$binary" ]; then
    cp "$binary" "$s/sshnp/atsc"
    cp "$pkgdir/launchers/sshnpd" "$s/sshnp/sshnpd"
  else
    sed "s/@VERSION@/$version/" "$here/standin/sshnpd" >"$s/sshnp/sshnpd"
  fi
  chmod 755 "$s"/sshnp/*
  # NOTE the modes a checkout with umask 022 gives, as in CI
  chmod -R go-w "$s"
  local b="$s/bundles/shell/systemd.nfpm" e
  for e in $extra; do
    case "$e" in
    yaml-byte) echo "# np-pkgtest" >>"$s/bundles/core/config/sshnpd.yaml" ;;
    override-byte) printf '\n# np-pkgtest\n' >>"$b/sshnpd.service.d/override.conf" ;;
    mut-sameuser) sed -i.orig 's/^if \[ "\$(id -u "\$current" .*; then$/if true; then/' "$b/set-services-user.sh" ;;
    mut-nohint) sed -i.orig '/systemctl status sshnpd/d' "$b/set-services-user.sh" ;;
    mut-hintalways) perl -0 -i -pe 's/(  echo "\$0: restart sshnpd[^\n]*\n)fi\n/fi\n$1/' "$b/set-services-user.sh" ;;
    mut-chgrp) perl -0 -i -pe 's/(if \[ -z "\$root" \] && \[ -d \/run\/systemd\/system \])/settings=\$root\/etc\/noports\/sshnpd.yaml\nif [ -f "\$settings" ] && [ -n "\$(find -H "\$settings" ! -perm -004 ! -group "\$group")" ]; then\n  chgrp "\$group" "\$settings"\nfi\n\n$1/' "$b/set-services-user.sh" ;;
    mut-order) perl -0 -i -pe 's/(    secure_config_file\n)(    \/usr\/lib\/noports\/set-services-user\.sh "\$user" \|\| true\n)/$2$1/' "$s/bundles/universal.sh" ;;
    mut-reset) sed -i.orig '/systemctl reset-failed sshnpd.service/d' "$b/preremove.sh" ;;
    mut-timer) sed -i.orig '/systemctl stop sshnpd-retry.timer/d' "$b/preremove.sh" ;;
    mut-start) sed -i.orig 's/systemctl restart sshnpd.service/systemctl start sshnpd.service/' "$b/postinstall.sh" ;;
    mut-posttrans) sed -i.orig -e '/^  scripts:$/d' -e '/^    posttrans: /d' "$s/nfpm.yaml" ;;
    mut-notimer) sed -i.orig -e '/^  - src: .*\/sshnpd-retry.timer$/d' -e '/^    dst: .*\/sshnpd-retry.timer$/d' "$s/nfpm.yaml" ;;
    esac
  done
  rm -f "$b"/*.orig "$s/nfpm.yaml.orig"
  [ -z "$extra" ] || diff -r "$pkgdir/bundles" "$s/bundles" >"$OUT/logs/stage-$label-bundles.diff"
  # NOTE the packages are not signed: the rig has no signing key
  sed -i.orig -e '/^  signature:$/d' -e '/^    key_file: \.\/gpg\.key$/d' "$s/nfpm.yaml"
  diff "$s/nfpm.yaml.orig" "$s/nfpm.yaml" >"$OUT/logs/stage-$label-nfpm.diff"
  rm "$s/nfpm.yaml.orig"
  docker run --rm --network none -v "$s:/src" -w /src -e ARCH="$ARCH" -e VERSION="$version" \
    "$NFPM_IMAGE" sh -c "nfpm pkg --packager deb --target /src/$label.deb && nfpm pkg --packager rpm --target /src/$label.rpm" \
    >"$OUT/logs/stage-$label.log" 2>&1 || { say "package $label: nfpm failed, see $OUT/logs/stage-$label.log"; return 1; }
  mv "$s/$label.deb" "$s/$label.rpm" "$OUT/pkgs/"
  say "package $label ($src, $version): $(cd "$OUT/pkgs" && ls "$label".deb "$label".rpm | tr '\n' ' ')"
}

cmd_packages() {
  stage fix-7.0.0 tree 7.0.0 &&
    stage fix-7.0.1 tree 7.0.1 &&
    stage fix-7.0.2 tree 7.0.2 yaml-byte &&
    stage fix-7.0.3 tree 7.0.3 override-byte &&
    stage v601-6.0.1 v6.0.1 6.0.1 &&
    stage v601-6.0.2 v6.0.1 6.0.2 || return 1
  docker run --rm --network none -v "$OUT/pkgs:/pkgs:ro" np-pkgtest-fedora:local \
    sh -c 'for p in /pkgs/fix-7.0.0.rpm /pkgs/v601-6.0.1.rpm; do echo "== rpm -qp --scripts $p"; rpm -qp --scripts "$p"; done' \
    >"$OUT/logs/rpm-scripts.txt" 2>&1
  say "rpm scriptlets: $OUT/logs/rpm-scripts.txt"
}

# ---------------------------------------------------------------- one job

fmt_of() { case $1 in debian* | ubuntu*) echo deb ;; *) echo rpm ;; esac; }

# title <n>: the n-th Scenario or Scenario Outline title of the feature file
title() {
  sed -n 's/^[[:space:]]*Scenario\( Outline\)\{0,1\}: //p' "$feature" | sed -n "${1}p"
}

x() { docker exec "$C" "$@"; }
xs() { docker exec "$C" sh -c "$1"; }
probe() { docker exec "$C" np-probe "$@"; }

M=""
F=""
meas() { M="$M$*; "; }
fail() {
  M="$M$1 FAILED; "
  [ -n "$F" ] || F=$1
}
# want <label> <actual> <expected>
want() { if [ "$2" = "$3" ]; then meas "$1=$2"; else fail "$1=$2 (want $3)"; fi; }
# want_in <label> <actual> <lowest> <highest>: numbers, each of a comma list
want_in() {
  local v ok=1
  [ -n "$2" ] || ok=0
  for v in ${2//,/ }; do
    awk -v v="$v" -v lo="$3" -v hi="$4" 'BEGIN{exit !(v>=lo && v<=hi)}' || ok=0
  done
  if [ $ok = 1 ]; then meas "$1=$2 (in $3..$4)"; else fail "$1=$2 (want each in $3..$4)"; fi
}
not() { ! "$@"; }
# want_cmd <label> <command>...: the command must succeed
want_cmd() {
  local l=$1
  shift
  if "$@"; then meas "$l"; else fail "$l"; fi
}

wait_boot() {
  local s i
  for i in $(seq 1 12); do
    s=$(docker exec "$C" timeout 10 systemctl is-system-running --wait 2>/dev/null)
    case "$s" in running | degraded) return 0 ;; esac
    sleep 1
  done
  fail "boot: $s"
  return 1
}

boot() {
  docker run -d --name "$C" --privileged --cgroupns=private --network none \
    --tmpfs /run --tmpfs /run/lock -v "$OUT/pkgs:/pkgs:ro" \
    "np-pkgtest-$IMAGE:local" >/dev/null || {
    fail "docker run"
    return 1
  }
  docker cp "$here/np-probe" "$C:/usr/local/bin/np-probe" >/dev/null
  docker exec "$C" chmod 755 /usr/local/bin/np-probe
  wait_boot || return 1
  xs 'mkdir -p /var/lib/np-pkgtest && chmod 1777 /var/lib/np-pkgtest && : >/var/lib/np-pkgtest/log && chmod 666 /var/lib/np-pkgtest/log'
  if [ "$TIMER" = fast ]; then
    xs "mkdir -p /etc/systemd/system/sshnpd-retry.timer.d && printf '[Timer]\nOnActiveSec=\nOnActiveSec=${FAST}s\nAccuracySec=1s\n' >/etc/systemd/system/sshnpd-retry.timer.d/np-pkgtest.conf"
  fi
}

reboot() {
  probe mark
  docker restart "$C" >/dev/null && wait_boot
}

# pm <install|upgrade|reinstall|remove> [label]: the package manager's output goes to $PMOUT
PMN=0
pm() {
  PMN=$((PMN + 1))
  PMOUT="$JOBDIR/pm-$PMN-$1${2:+-$2}.out"
  local dnf=(dnf -y --nogpgcheck '--disablerepo=*' --setopt=install_weak_deps=False)
  case "$FMT:$1" in
  deb:install | deb:upgrade) x env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "/pkgs/$2.deb" ;;
  deb:reinstall) x env DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall --no-install-recommends "/pkgs/$2.deb" ;;
  deb:remove) x env DEBIAN_FRONTEND=noninteractive apt-get remove -y noports ;;
  rpm:install) x "${dnf[@]}" install "/pkgs/$2.rpm" ;;
  rpm:upgrade) x "${dnf[@]}" upgrade "/pkgs/$2.rpm" ;;
  rpm:reinstall) x "${dnf[@]}" reinstall "/pkgs/$2.rpm" ;;
  rpm:remove) x "${dnf[@]}" remove noports ;;
  esac >"$PMOUT" 2>&1 </dev/null
}

# printed <file>: the lines of the package manager's output, with dnf's
# ">>> " scriptlet prefix taken off
printed() { sed -e 's/\r$//' -e 's/^>>> //' "$1"; }
has_line() { printed "$1" | grep -Fxq -- "$2"; }
line_no() { printed "$1" | grep -Fxn -- "$2" | head -n 1 | cut -d: -f1; }

# pm_ok <status>: the package manager succeeded, and so did every scriptlet,
# which dnf 4 reports without failing
pm_ok() {
  want "package manager exit status" "$1" 0
  want "scriptlet failures" "$(grep -c 'scriptlet failed' "$PMOUT")" 0
}
user1000() { x useradd -m -u 1000 npone >/dev/null 2>&1; }
set_exit() { xs "echo $1 >/var/lib/np-pkgtest/exit"; }
yaml() {
  local y=/etc/noports/sshnpd.yaml
  case $1 in
  atsign) xs "sed -i \"s|^  atsign:.*|  atsign: '@alice'|\" $y" ;;
  configured)
    yaml atsign
    xs "sed -i \"s|^[[:space:]]*#[[:space:]]*- your_atsign_here\$|    - '@bob'|\" $y"
    ;;
  invalid) xs "printf 'invalid: [unclosed\n' >>$y" ;;
  bad-atsign)
    yaml configured
    xs "sed -i \"s|^  atsign:.*|  atsign: 'bad atsign'|\" $y"
    ;;
  bad-manager)
    yaml configured
    xs "sed -i \"s|^    - '@bob'\$|    - 'bad manager'|\" $y"
    ;;
  bad-root)
    yaml configured
    xs "sed -i \"s|^  root:.*|  root: 'host:nope'|\" $y"
    ;;
  noatsign) xs "sed -i \"s|^  atsign:.*|  atsign: |\" $y" ;;
  esac
}
enabled() { x systemctl is-enabled sshnpd.service 2>/dev/null; }
pstate() { probe show "$1"; }
prop() { x systemctl show "$1" -p "$2" --value; }
# settle <seconds>: sleeps until that long after the last attempt
settle() {
  local age
  age=$(probe age)
  awk -v a="$age" -v s="$1" 'BEGIN{exit !(a<s)}' && sleep "$(awk -v a="$age" -v s="$1" 'BEGIN{print s-a}')"
  return 0
}
conffile_questions() {
  if [ "$FMT" = deb ]; then
    grep -c "^Configuration file '" "$PMOUT"
  else
    echo "$(($(grep -Ec 'rpmnew|rpmsave' "$PMOUT") + $(x find /etc -name '*.rpmnew' -o -name '*.rpmsave' | wc -l)))"
  fi
}

# The checks a daemon that cannot run must pass after a start: one attempt,
# no restart 3 seconds later, failed with <status>, the timer waiting, and
# <n> more attempts each a retry period after the one before.
retried() {
  local status=$1 more=$2 n
  n=$(probe wait-attempts 1 15)
  want "attempts at start" "$n" 1
  settle 8
  want "attempts 8 s after it" "$(probe attempts)" 1
  want "sshnpd" "$(pstate sshnpd.service | cut -d' ' -f1-4)" "failed/failed result=exit-code status=$status restarts=0"
  want "retry timer" "$(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)" active/waiting
  [ "$more" -gt 0 ] || return 0
  n=$(probe wait-attempts $((1 + more)) $(((PERIOD + 70) * more)))
  want "attempts after $more retry periods" "$n" $((1 + more))
  if [ "$TIMER" = fast ]; then
    want_in "seconds between attempts" "$(probe intervals)" $((PERIOD - 1)) $((PERIOD + 6))
  else
    # NOTE the shipped timer keeps systemd's default AccuracySec=1min
    want_in "seconds between attempts" "$(probe intervals)" "$PERIOD" $((PERIOD + 66))
  fi
}

snapshot() {
  xs 'for d in /etc/systemd/system /etc/polkit-1 /var/lib/noports; do [ -e "$d" ] && find "$d" -xdev -exec stat -c "%n %a %U:%G %s %i %y" {} +; done | sort; find /etc/systemd/system /etc/polkit-1 -xdev -type f -exec sha256sum {} + | sort'
}

# ---------------------------------------------------------------- scenarios

s01() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  yaml "$1"
  probe mark
  x systemctl restart sshnpd.service
  retried 78 2
  if x journalctl -u sshnpd.service --no-pager | grep -q "exiting with status 78"; then
    meas "the daemon's error is in the journal"
  else
    fail "the daemon's error is not in the journal"
  fi
  if [ "$TIMER" = shipped ]; then
    meas "timer: $(x systemctl cat sshnpd-retry.timer | grep -E '^# |^OnActiveSec' | tr '\n' ' ')"
  fi
}

s02() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState failed 15 || fail "given: failed before the boot"
  want "enabled" "$(enabled)" enabled
  reboot || return
  retried 78 1
}

s03() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState failed 15 || fail "given: failed with 78 ($(pstate sshnpd.service))"
  yaml configured && set_exit run
  probe mark
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "after restart" "$(prop sshnpd.service ActiveState)/$(prop sshnpd.service SubState)" active/running
  reboot || return
  probe wait-state sshnpd.service SubState running 30
  want "after the next boot" "$(prop sshnpd.service ActiveState)/$(prop sshnpd.service SubState)" active/running
  want "attempts since the boot" "$(probe attempts)" 1
}

s04() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState failed 15 || fail "given: failed with 78 ($(pstate sshnpd.service))"
  probe mark
  local t0 t1
  t0=$(date +%s)
  yaml configured && set_exit run
  probe wait-state sshnpd.service SubState running $((PERIOD + 15))
  t1=$(date +%s)
  want "running" "$(prop sshnpd.service ActiveState)/$(prop sshnpd.service SubState)" active/running
  want_in "seconds until it ran" $((t1 - t0)) 0 $((PERIOD + 6))
  local pid
  pid=$(prop sshnpd.service MainPID)
  sleep $((2 * PERIOD + 5))
  want "attempts over two more periods" "$(probe attempts)" 1
  want "same process" "$(prop sshnpd.service MainPID)" "$pid"
}

s05() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState failed 15 || fail "given: failed with 78 ($(pstate sshnpd.service))"
  want "given: retry timer" "$(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)" active/waiting
  probe mark
  x systemctl stop sshnpd.service
  want "stop exit status" $? 0
  want "retry timer after stop" "$(prop sshnpd-retry.timer ActiveState)" inactive
  sleep $((2 * PERIOD + 5))
  want "attempts over two periods" "$(probe attempts)" 0
}

s06() {
  if [ "$IMAGE" = ubuntu-22-04 ]; then
    NA="Ubuntu 22.04 ships polkit 0.105, which does not read the rule; the package recommends 0.106 or later"
    return
  fi
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState failed 15 || fail "given: failed with 78 ($(pstate sshnpd.service))"
  want "given: retry timer" "$(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)" active/waiting
  x runuser -u nobody -- systemctl stop sshnpd.service >"$JOBDIR/stop-nobody.out" 2>&1
  want "control: stop by nobody, exit status" "$?" 1
  probe mark
  meas "stand-in for atsc's reconciler: the services user runs systemctl stop sshnpd.service"
  x runuser -u npone -- systemctl stop sshnpd.service >"$JOBDIR/stop.out" 2>&1
  want "services user's stop exit status" $? 0
  want "retry timer after stop" "$(prop sshnpd-retry.timer ActiveState)" inactive
  sleep $((2 * PERIOD + 5))
  want "attempts over two periods" "$(probe attempts)" 0
}

s07() {
  boot && user1000 && set_exit 1 && pm install "$BASE" || fail "given: install"
  yaml configured
  meas "stand-in exits 1 for: $1"
  # NOTE the install's own starts count towards systemd's start limit
  x systemctl reset-failed sshnpd.service
  probe mark
  x systemctl restart sshnpd.service
  local n
  n=$(probe wait-attempts 4 25)
  want_cmd "attempts within 25 s: $n" test "$n" -ge 4
  want_in "seconds between attempts" "$(probe intervals | cut -d, -f1-3)" 3 5.5
  want "status" "$(prop sshnpd.service ExecMainStatus)" 1
  want "result" "$(prop sshnpd.service Result)" exit-code
}

s08() {
  boot && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  xs "sed -i 's/^User=.*/User=npghost/' /etc/systemd/system/sshnpd.service.d/override.conf"
  x systemctl daemon-reload
  probe mark
  x systemctl restart sshnpd.service
  retried 217 1
  local t0 t1
  t0=$(date +%s)
  x useradd -m npghost
  probe wait-state sshnpd.service SubState running $((PERIOD + 15))
  t1=$(date +%s)
  want "after useradd" "$(prop sshnpd.service ActiveState)/$(prop sshnpd.service SubState)" active/running
  want_in "seconds until it ran" $((t1 - t0)) 0 $((PERIOD + 6))
  want "runs as" "$(probe mainuser)" npghost
}

s09() {
  boot && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  local before
  before=$(x sha256sum $OVERRIDES)
  if [ "$1" = upgraded ]; then pm upgrade "$NEXT"; else pm reinstall "$BASE"; fi
  pm_ok $?
  want_cmd "prints the user line" has_line "$PMOUT" "$L_USER_LONG"
  want_cmd "does not print 'there is no user 1000'" not grep -q "there is no user 1000" "$PMOUT"
  want_cmd "does not print 'atsc services apply cannot manage units'" not grep -q "atsc services apply cannot manage units" "$PMOUT"
  local after
  after=$(x sha256sum $OVERRIDES)
  want_cmd "overrides unchanged by the $1 package" test "$before" = "$after"
  want_cmd "overrides as shipped" test "$(echo "$after" | awk '{print $1}' | tr '\n' ' ')" = "$SHIPPED_OVERRIDES"
}

s10() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  probe wait-state sshnpd.service SubState running 10
  want "sshnpd runs as" "$(probe mainuser)" npone
  x systemctl start atsc-apply.service
  x systemctl start npt@t1.service
  sleep 2
  want "atsc-apply runs as" "$(probe since | sed -n 's/.* atsc services apply user=\([^ ]*\).*/\1/p' | tail -n 1)" npone
  want "npt@t1 runs as" "$(probe since | sed -n 's/.* atsc services tunnel t1 user=\([^ ]*\).*/\1/p' | tail -n 1)" npone
  local o=/etc/systemd/system/sshnpd.service.d/override.conf f
  want "sshnpd's override, by sha256" "$(x sha256sum "$o" | cut -c1-64)" "${SHIPPED_OVERRIDES%% *}"
  want "the account sshnpd's override names" "$(x id -nu "$(xs "sed -n 's/^User=//p' $o")")" npone
  # The drop-ins carry the uid (npone is created with -u 1000): every
  # systemd accepts a uid, a dotted name is refused before v245.
  for f in /etc/systemd/system/npt@.service.d/override.conf /etc/systemd/system/atsc-apply.service.d/override.conf; do
    want "${f#/etc/systemd/system/}" "$(xs "grep '^User=' $f")" User=1000
  done
  want_cmd "the polkit rule names npone" x grep -q 'subject.user !== "npone"' /etc/polkit-1/rules.d/50-noports-services.rules
}

s11() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  [ "$1" = upgraded ] && { pm upgrade "$NEXT" || fail "upgrade exit status"; }
  want_cmd "prints the configuration line" has_line "$PMOUT" "$L_CONFIG"
  want_cmd "prints no user line" not grep -q "has no user to run as" "$PMOUT"
}

s12() {
  boot && set_exit 78 && pm install "$BASE" || fail "given: install"
  [ "$1" = upgraded ] && { pm upgrade "$NEXT" || fail "upgrade exit status"; }
  local u c
  u=$(line_no "$PMOUT" "$L_USER_SHORT")
  c=$(line_no "$PMOUT" "$L_CONFIG")
  want_cmd "prints the user line, without the restart (line ${u:-none})" test -n "$u"
  want_cmd "prints the configuration line after it (line ${c:-none})" test -n "$c" -a -n "$u" -a "${c:-0}" -gt "${u:-0}"
  want_cmd "does not print the user line with the restart" not has_line "$PMOUT" "$L_USER_LONG"
}

s13() {
  boot && user1000 && set_exit 78 && pm install "$BASE" || fail "given: install"
  yaml atsign
  if [ "$1" = upgraded ]; then pm upgrade "$NEXT"; else pm reinstall "$BASE"; fi
  pm_ok $?
  want_cmd "does not print 'sshnpd is not configured yet'" not grep -q "sshnpd is not configured yet" "$PMOUT"
  probe wait-state sshnpd.service SubState failed 15
  settle 8
  probe mark
  want "sshnpd" "$(pstate sshnpd.service | cut -d' ' -f1-3)" "failed/failed result=exit-code status=78"
  want "retry timer" "$(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)" active/waiting
  local t0 n
  t0=$(date +%s)
  n=$(probe wait-attempts 1 $((PERIOD + 15)))
  want "retried" "$n" 1
  want_in "seconds until the retry" $(($(date +%s) - t0)) 0 $((PERIOD + 1))
}

s14() {
  boot && set_exit run && pm install "$BASE" || fail "given: install"
  user1000
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  local o=/etc/systemd/system/sshnpd.service.d/override.conf
  want "given: sshnpd's User=" "$(xs "grep '^User=' $o")" User=1000
  want "given: runs as" "$(probe mainuser)" npone
  x useradd -m npsvc
  local before pid svcuid
  svcuid=$(x id -u npsvc)
  before=$(x cat "$o")
  pid=$(prop sshnpd.service MainPID)
  x /usr/lib/noports/set-services-user.sh npsvc >"$JOBDIR/ssu.out" 2>&1
  want "set-services-user.sh exit status" $? 0
  # The script writes the uid into every User= line; only the polkit rule
  # carries the name (polkit compares subject.user by name).
  want "sshnpd's User=" "$(xs "grep '^User=' $o")" "User=$svcuid"
  local after
  after=$(x cat "$o")
  want "lines" "$(echo "$after" | wc -l | tr -d ' ')" "$(echo "$before" | wc -l | tr -d ' ')"
  want_cmd "every other line unchanged" test "$(echo "$before" | grep -v '^User=')" = "$(echo "$after" | grep -v '^User=')"
  want "npt@" "$(xs "grep '^User=' /etc/systemd/system/npt@.service.d/override.conf")" "User=$svcuid"
  want "atsc-apply" "$(xs "grep '^User=' /etc/systemd/system/atsc-apply.service.d/override.conf")" "User=$svcuid"
  want_cmd "the polkit rule names npsvc" x grep -q 'subject.user !== "npsvc"' /etc/polkit-1/rules.d/50-noports-services.rules
  sleep 3
  want "same process" "$(prop sshnpd.service MainPID)" "$pid"
  want "still runs as" "$(probe mainuser)" npone
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "after a restart runs as" "$(probe mainuser)" npsvc
}

s15() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  x useradd -m npsvc
  local o=/etc/systemd/system/sshnpd.service.d/override.conf
  if [ "$1" = no-user-line ]; then
    xs "sed -i '/^[[:space:]]*User[[:space:]]*=/d' $o"
  else
    x rm "$o"
  fi
  local before after out rc
  before=$(snapshot)
  out=$(x /usr/lib/noports/set-services-user.sh npsvc 2>&1)
  rc=$?
  after=$(snapshot)
  echo "$out" >"$JOBDIR/ssu.out"
  want_cmd "exit status $rc is not 0" test "$rc" -ne 0
  want_cmd "names sshnpd.service.d/override.conf: $out" grep -q "sshnpd.service.d/override.conf" "$JOBDIR/ssu.out"
  echo "$before" >"$JOBDIR/snapshot-before.txt"
  echo "$after" >"$JOBDIR/snapshot-after.txt"
  want_cmd "no file changed ($(echo "$before" | wc -l | tr -d ' ') entries compared)" test "$before" = "$after"
}

s18() {
  local old oldv
  if [ "$1" = this-fix ]; then old=$BASE oldv=$BASEV; else old=$OLD601 oldv=6.0.1; fi
  boot && user1000 && set_exit run && pm install "$old" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "given: running" "$(enabled) $(probe running-version)" "enabled $oldv"
  pm upgrade "$NEXT"
  pm_ok $?
  probe wait-state sshnpd.service SubState running 15
  want "after the upgrade" "$(enabled) $(prop sshnpd.service SubState) $(probe running-version)" "enabled running $NEXTV"
  want "configuration file questions" "$(conffile_questions)" 0
}

s19() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  probe mark
  pm upgrade "$NEXT"
  pm_ok $?
  probe wait-state sshnpd.service SubState running 15
  local log
  log=$(probe since)
  echo "$log" >"$JOBDIR/since.txt"
  want "stops" "$(echo "$log" | awk '$2=="term"{printf "%s%s %s", s, $3, $4; s=","}')" "V=$BASEV disk=$NEXTV"
  want "starts" "$(echo "$log" | awk '$2=="start"{printf "%s%s", s, $3; s=","}')" "V=$NEXTV"
  want_cmd "the stop comes before the start" test "$(echo "$log" | awk '$2=="term"||$2=="start"{printf "%s ", $2}')" = "term start "
  want "running" "$(prop sshnpd.service SubState) $(probe running-version)" "running $NEXTV"
}

s20() {
  boot || return
  local status=78
  if [ "$1" = user-exists ]; then user1000; else status=217; fi
  set_exit 78 && pm install "$OLD601" || fail "given: install"
  probe mark
  local n
  n=$(probe wait-attempts 3 15)
  want_cmd "given: restarting every 3 seconds ($n attempts in 15 s)" test "$n" -ge 3
  pm upgrade "$NEXT"
  pm_ok $?
  want_cmd "prints the configuration line" has_line "$PMOUT" "$L_CONFIG"
  probe wait-state sshnpd.service SubState failed 20
  settle 8
  probe mark
  want "sshnpd" "$(enabled) $(pstate sshnpd.service | cut -d' ' -f1-3)" "enabled failed/failed result=exit-code status=$status"
  want "retry timer" "$(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)" active/waiting
  local t0
  t0=$(date +%s)
  n=$(probe wait-attempts 1 $((PERIOD + 15)))
  want "retried" "$n" 1
  want_in "seconds until the retry" $(($(date +%s) - t0)) 0 $((PERIOD + 1))
}

s21() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  x systemctl disable --now sshnpd.service >/dev/null 2>&1
  want "given" "$(enabled) $(prop sshnpd.service ActiveState)" "disabled inactive"
  pm upgrade "$NEXT"
  pm_ok $?
  probe wait-state sshnpd.service SubState running 15
  want "after the upgrade" "$(enabled) $(prop sshnpd.service SubState) $(probe running-version)" "enabled running $NEXTV"
}

s22() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  x systemctl mask --now sshnpd.service >/dev/null 2>&1
  want "given" "$(enabled) $(prop sshnpd.service ActiveState)" "masked inactive"
  probe mark
  pm upgrade "$NEXT"
  pm_ok $?
  sleep 5
  want "after the upgrade" "$(enabled) $(prop sshnpd.service ActiveState)" "masked inactive"
  want "attempts" "$(probe attempts)" 0
}

s23() {
  boot && user1000 || return
  if [ "$1" = failed-78 ]; then set_exit 78; else set_exit run; fi
  pm install "$BASE" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  if [ "$1" != failed-78 ]; then
    probe wait-state sshnpd.service SubState running 10
    want "given" "$(enabled) $(prop sshnpd.service SubState)" "enabled running"
    [ "$1" = running-exits-1-when-stopped ] && xs "echo 1 >/var/lib/np-pkgtest/term-exit"
  else
    probe wait-state sshnpd.service SubState failed 10
    want "given" "$(enabled) $(prop sshnpd.service SubState) $(prop sshnpd.service ExecMainStatus)" "enabled failed 78"
  fi
  pm remove
  pm_ok $?
  probe mark
  want "after removal" "$(prop sshnpd.service ActiveState)" inactive
  want_cmd "no multi-user.target.wants link" x test ! -e /etc/systemd/system/multi-user.target.wants/sshnpd.service
  want "systemctl --failed lists" "$(x systemctl --failed --no-legend --plain | awk '{print $1}' | grep -c '^sshnpd')" 0
  want "retry timer" "$(prop sshnpd-retry.timer ActiveState)" inactive
  sleep $((2 * PERIOD + 5))
  want "attempts over two periods" "$(probe attempts)" 0
}

s16() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  local y=/etc/noports/sshnpd.yaml o=/etc/systemd/system/sshnpd.service.d/override.conf f out rc before after reloads
  local script=/usr/lib/noports/set-services-user.sh
  # NOTE the file as universal.sh leaves it for an installing user npone
  x chown root:npone "$y" && x chmod 640 "$y" || fail "given: chown"
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "given: runs as, and its settings" "$(probe mainuser) $(probe settings)" "npone readable"
  x useradd -m npsvc || fail "given: useradd"
  local svcuid
  svcuid=$(x id -u npsvc)
  want_cmd "given: npsvc cannot read the file" not x runuser -u npsvc -- test -r "$y"
  before=$(x sh -c "sha256sum $y; stat -c '%U:%G %a %i %y' $y")
  out=$(x "$script" npone 2>&1)
  want "exit status for the account the override already names, by uid" $? 0
  want "lines printed for it" "$(echo "$out" | grep -c .)" 0
  want "sshnpd's User= after it" "$(xs "grep '^User=' $o")" User=1000
  reloads=$(daemon_reloads)
  out=$(x "$script" npsvc 2>&1)
  rc=$?
  echo "$out" >"$JOBDIR/ssu.out"
  want "exit status" "$rc" 0
  want "lines printed" "$(echo "$out" | grep -c .)" 1
  want "the line" "$out" "$script: restart sshnpd to run it as npsvc ($svcuid), then check it with: systemctl status sshnpd"
  for f in $OVERRIDES; do
    want "User= in $f" "$(xs "grep '^User=' $f")" "User=$svcuid"
  done
  after=$(x sh -c "sha256sum $y; stat -c '%U:%G %a %i %y' $y")
  want_cmd "the settings file keeps its content, owner, group, mode, inode and times ($(echo "$before" | wc -l | tr -d ' ') lines compared)" test "$before" = "$after"
  want_cmd "the script ran to its end: systemd reloaded" test "$(($(daemon_reloads) - reloads))" -ge 1
  out=$(x "$script" npsvc 2>&1)
  want "exit status when the override already names npsvc, by uid" $? 0
  want "lines printed for it" "$(echo "$out" | grep -c .)" 0
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "after a restart, runs as" "$(probe mainuser)" npsvc
  meas "its settings: $(probe settings)"
}

s17() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  local y=/etc/noports/sshnpd.yaml o=/etc/systemd/system/sshnpd.service.d/override.conf
  local real=/usr/lib/noports/set-services-user.real calls=/var/lib/np-pkgtest/ssu-calls
  x useradd -m npalice && x useradd -m npcarol || fail "given: useradd"
  local aliceuid caroluid
  aliceuid=$(x id -u npalice)
  caroluid=$(x id -u npcarol)
  customize npalice
  want "given: customize_systemd_user for npalice, exit status" $? 0
  want "given: the settings file" "$(x stat -c '%U:%G %a' "$y")" "root:npalice 640"
  # universal.sh writes the uid into User=, matching the script.
  want "given: sshnpd's User=" "$(xs "grep '^User=' $o")" "User=$aliceuid"
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "given: runs as, and its settings" "$(probe mainuser) $(probe settings)" "npalice readable"
  {
    echo '#!/bin/sh'
    echo "echo \"group=\$(stat -c %G $y) args=\$*\" >>$calls"
    echo "exec $real \"\$@\""
  } >"$JOBDIR/ssu-wrapper"
  x mv /usr/lib/noports/set-services-user.sh "$real" &&
    docker cp "$JOBDIR/ssu-wrapper" "$C:/usr/lib/noports/set-services-user.sh" >/dev/null &&
    x chmod 755 /usr/lib/noports/set-services-user.sh || fail "given: wrapper"
  customize npcarol
  want "customize_systemd_user for npcarol, exit status" $? 0
  want "the settings file's group when the script was called, and its arguments" "$(x cat "$calls" 2>&1)" "group=npcarol args=npcarol"
  want "the settings file" "$(x stat -c '%U:%G %a' "$y")" "root:npcarol 640"
  want "sshnpd's User=" "$(xs "grep '^User=' $o")" "User=$caroluid"
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  want "after a restart, runs as, and its settings" "$(probe mainuser) $(probe settings)" "npcarol readable"
}

s26() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState running 10
  xs 'touch /var/lib/np-pkgtest/stay'
  local noted log
  noted=$(x cat /var/lib/noports/installed)
  x systemctl start --no-block atsc-apply.service
  probe wait-state atsc-apply.service SubState start 10
  want "given: the run" "$(prop atsc-apply.service ActiveState)" activating
  x systemctl start npt@t1.service
  # NOTE the install time is kept to the second
  sleep 2
  probe mark
  pm upgrade "$NEXT"
  pm_ok $?
  probe wait-state sshnpd.service SubState running 15
  log=$(probe since)
  echo "$log" >"$JOBDIR/since.txt"
  want "install time as the run ended" "$(echo "$log" | sed -n 's/.* atsc-term installed=//p')" "$noted"
  want_cmd "the install time moved" test "$(x cat /var/lib/noports/installed)" != "$noted"
  want "the first in the log" "$(echo "$log" | awk 'NR==1{print $2}')" atsc-term
  want "the run" "$(prop atsc-apply.service ActiveState) $(prop atsc-apply.service Result)" "inactive success"
  want "after the upgrade" "$(prop npt@t1.service ActiveState) $(probe running-version)" "active $NEXTV"
}

# The checks of what the package does to sshnpd's override on a host with a
# uid 1000, beside the scenarios.

# daemon_reloads: how many times systemd has logged a reload since boot
daemon_reloads() { xs 'journalctl -b -o cat --no-pager _PID=1 2>/dev/null | grep -c "^Reloading"; true'; }

# customize <user>: runs customize_systemd_user for <user>, taken from the
# arm's universal.sh, as its apt and dnf paths do after their package install
customize() {
  local u=$pkgdir/bundles/universal.sh
  case $ARM in fix | mut-*) u=$OUT/stage/$BASE/bundles/universal.sh ;; esac
  {
    echo "set -eu"
    sed -n '/^is_darwin() {/,/^}/p;/^sedi() {/,/^}/p;/^customize_systemd_user() {/,/^}/p;/^secure_config_file() {/,/^}/p' "$u"
    echo "user=$1"
    echo "customize_systemd_user"
  } >"$JOBDIR/customize-$1.sh"
  docker cp "$JOBDIR/customize-$1.sh" "$C:/root/customize.sh" >/dev/null
  x sh /root/customize.sh >"$JOBDIR/customize-$1.out" 2>&1
}

# apath <user>: universal.sh's apt and dnf paths install the package and then
# run customize_systemd_user for the installing user; this runs that function
# after the arm's package install
apath() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  x useradd -m "$1" || fail "given: useradd $1"
  local o=/etc/systemd/system/sshnpd.service.d/override.conf uuid
  uuid=$(x id -u "$1")
  meas "after the package install: $(xs "grep '^User=' $o")"
  customize "$1"
  want "customize_systemd_user exit status" $? 0
  # universal.sh and the script both write the uid into User=.
  want "sshnpd's User=" "$(xs "grep '^User=' $o")" "User=$uuid"
  meas "npt@: $(xs "grep '^User=' /etc/systemd/system/npt@.service.d/override.conf")"
}

# refup: a reinstall, and an upgrade, over a settings file only root can read,
# on a host whose override names the user npone; the package manager succeeds,
# prints no restart line and leaves the file as it was
refup() {
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  local y=/etc/noports/sshnpd.yaml before
  x chown root:root "$y" && x chmod 600 "$y" || fail "given: chmod"
  before=$(x sh -c "sha256sum $y; stat -c '%U:%G %a' $y")
  pm reinstall "$BASE"
  pm_ok $?
  want "lines of the reinstall's output that are the script's" "$(printed "$PMOUT" | grep -c 'systemctl status sshnpd')" 0
  pm upgrade "$NEXT"
  pm_ok $?
  want "lines of the upgrade's output that are the script's" "$(printed "$PMOUT" | grep -c 'systemctl status sshnpd')" 0
  want_cmd "the settings file keeps its content, owner, group and mode" test "$(x sh -c "sha256sum $y; stat -c '%U:%G %a' $y")" = "$before"
  want "sshnpd's User=" "$(xs "grep '^User=' /etc/systemd/system/sshnpd.service.d/override.conf")" User=1000
}

# confup: an upgrade to a package whose shipped sshnpd override differs, after
# an install on a host with a uid 1000
confup() {
  local up=${BASE%-7.0.0}-7.0.3 q
  boot && user1000 && set_exit run && pm install "$BASE" || fail "given: install"
  yaml configured
  pm upgrade "$up"
  pm_ok $?
  want "configuration file questions" "$(conffile_questions)" 0
  q=$(grep -m1 -E "^Configuration file '|rpmnew|rpmsave" "$PMOUT")
  [ -z "$q" ] || meas "$q"
  want "sshnpd's override is the new package's" "$(x sha256sum /etc/systemd/system/sshnpd.service.d/override.conf | cut -c1-64)" \
    "$(shasum -a 256 "$OUT/stage/$up/bundles/shell/systemd.nfpm/sshnpd.service.d/override.conf" | cut -c1-64)"
  probe wait-state sshnpd.service SubState running 15
  want "after the upgrade, sshnpd runs as" "$(probe mainuser)" npone
}

# ---------------------------------------------------------------- universal.sh

# tarball <label> <tree|tag> <version> [real]: $OUT/tarballs/<label>.tgz,
# assembled as multibuild.yaml assembles the Linux release archive (the
# launchers, then bundles/core and bundles/shell, and LICENSE, under sshnp/),
# with the stand-in atsc, srv and sshnpd; with "real", $REAL_ATSC and a
# launcher that logs each start
tarball() {
  local label=$1 src=$2 version=$3 kind=${4:-} s="$OUT/tarballs/stage-$1"
  rm -rf "$s" && mkdir -p "$s/src" "$s/sshnp"
  if [ "$src" = tree ]; then
    cp -R "$pkgdir/bundles" "$pkgdir/launchers" "$pkgdir/LICENSE" "$s/src/"
  else
    git -C "$repo" archive "$src" packages/dart/sshnoports/bundles \
      packages/dart/sshnoports/launchers packages/dart/sshnoports/LICENSE |
      tar -x -C "$s/src" --strip-components=3
  fi
  cp -R "$s/src/launchers/." "$s/sshnp/"
  cp -R "$s/src/bundles/core/." "$s/sshnp/"
  cp -R "$s/src/bundles/shell/." "$s/sshnp/"
  cp "$s/src/LICENSE" "$s/sshnp/"
  cp "$here/standin/other" "$s/sshnp/srv"
  if [ "$kind" = real ]; then
    cp "$REAL_ATSC" "$s/sshnp/atsc"
    cp "$here/standin/sshnpd-logged" "$s/sshnp/sshnpd"
  else
    cp "$here/standin/atsc" "$s/sshnp/atsc"
    sed "s/@VERSION@/$version/" "$here/standin/sshnpd" >"$s/sshnp/sshnpd"
  fi
  chmod 755 "$s/sshnp/atsc" "$s/sshnp/srv" "$s/sshnp/sshnpd"
  chmod -R go-w "$s/sshnp"
  docker run --rm --network none -v "$s:/s" np-pkgtest-debian-12:local \
    tar -czf "/s/$label.tgz" -C /s sshnp >"$OUT/logs/tarball-$label.log" 2>&1 || {
    say "archive $label: tar failed, see $OUT/logs/tarball-$label.log"
    return 1
  }
  mv "$s/$label.tgz" "$OUT/tarballs/"
  tar -tzf "$OUT/tarballs/$label.tgz" >"$OUT/logs/tarball-$label.list"
  say "archive $label ($src, $version${kind:+, $kind}): $(grep -c . "$OUT/logs/tarball-$label.list") entries, $(grep -c 'systemd\.nfpm/sshnpd-retry\.timer$' "$OUT/logs/tarball-$label.list") retry timer"
}

# uscript <label> <tree|tag> [mutant]: universal.sh as
# $OUT/tarballs/<label>-universal.sh; a mutant turns one line into ":"
uscript() {
  local f="$OUT/tarballs/$1-universal.sh"
  if [ "$2" = tree ]; then
    cp "$pkgdir/bundles/universal.sh" "$f"
  else
    git -C "$repo" show "$2:packages/dart/sshnoports/bundles/universal.sh" >"$f"
  fi
  case ${3:-} in
  mut-nocp) sed -i.orig 's|^\( *\)cp "\$retry_timer" /lib/systemd/system/sshnpd-retry\.timer$|\1:|' "$f" ;;
  mut-norm) sed -i.orig 's|^\( *\)rm -f /lib/systemd/system/sshnpd-retry\.timer$|\1:|' "$f" ;;
  esac
  if [ -n "${3:-}" ]; then
    rm -f "$f.orig"
    diff "$pkgdir/bundles/universal.sh" "$f" >"$OUT/logs/uscript-$1.diff"
    if [ "$(grep -c '^[<>]' "$OUT/logs/uscript-$1.diff")" != 2 ]; then
      say "universal.sh $1: the mutant did not change exactly one line, see $OUT/logs/uscript-$1.diff"
      return 1
    fi
  fi
  docker run --rm --network none -v "$OUT/tarballs:/t:ro" np-pkgtest-debian-12:local \
    sh -n "/t/$1-universal.sh" || {
    say "universal.sh $1 does not parse"
    return 1
  }
  say "universal.sh $1 ($2${3:+, $3}): sha256 $(shasum -a 256 "$f" | cut -c1-12)"
}

# ucopy <script> <archive>: puts both into the container's /root
ucopy() {
  docker cp "$OUT/tarballs/$1-universal.sh" "$C:/root/universal-$1.sh" >/dev/null &&
    docker cp "$OUT/tarballs/$2.tgz" "$C:/root/$2.tgz" >/dev/null
}

# uargs <script> <archive>: a device install from the archive with --local
uargs() { echo "/root/universal-$1.sh --local /root/$2.tgz -t device -c @bob -d @alice -n dev1"; }

# undocker <script> <archive>: the control, universal.sh refusing a device
# install in this container; then removes /.dockerenv, one of the two
# markers it reads here (uinstall clears the other, $container)
undocker() {
  ucopy "$1" "$2" || fail "docker cp"
  # shellcheck disable=SC2046
  x sh $(uargs "$1" "$2") >"$JOBDIR/refused.out" 2>&1 </dev/null
  local rc=$?
  want_cmd "control: refused in the container (exit $rc): $(grep -m1 'inside a container' "$JOBDIR/refused.out")" \
    grep -q "Device installation cannot succeed inside a container" "$JOBDIR/refused.out"
  x rm -f /.dockerenv
  meas "pid 1 cgroup: $(x cat /proc/1/cgroup | tr '\n' ' ')"
}

# uinstall <script> <archive>: universal.sh installs, as root, outside the
# container check; its output goes to $UOUT
UN=0
uinstall() {
  UN=$((UN + 1))
  UOUT="$JOBDIR/universal-$UN-$1-$2.out"
  ucopy "$1" "$2" || return 1
  # shellcheck disable=SC2046
  docker exec -e container= "$C" sh $(uargs "$1" "$2") >"$UOUT" 2>&1 </dev/null
}

timer_state() { echo "$(prop sshnpd-retry.timer LoadState) $(prop sshnpd-retry.timer ActiveState)/$(prop sshnpd-retry.timer SubState)"; }

s24() {
  boot && set_exit run || fail "given: boot"
  undocker "$SCRIPT" "$ARCHIVE"
  uinstall "$SCRIPT" "$ARCHIVE"
  want "given: universal.sh exit status" $? 0
  want "given: enabled" "$(enabled)" enabled
  if [ "$ARM" != treal ]; then
    probe wait-state sshnpd.service SubState running 15
    want "given: running" "$(prop sshnpd.service SubState)" running
  fi
  want_cmd "given: the unit systemd loaded is /lib/systemd/system/sshnpd.service" \
    xs 'test "$(readlink -f "$(systemctl show sshnpd.service -p FragmentPath --value)")" = "$(readlink -f /lib/systemd/system/sshnpd.service)"'
  meas "unit's OnFailure=: $(x grep -c '^OnFailure=sshnpd-retry.timer$' /lib/systemd/system/sshnpd.service)"
  meas "timer file: $(x sh -c 'ls /lib/systemd/system/sshnpd-retry.timer 2>/dev/null || echo none')"
  yaml noatsign && set_exit 78
  # NOTE the install's own starts count towards systemd's start limit
  x systemctl reset-failed sshnpd.service
  probe mark
  x systemctl restart sshnpd.service
  retried 78 2
  x journalctl -u sshnpd.service -u sshnpd-retry.timer --no-pager >"$JOBDIR/sshnpd.journal" 2>&1
  meas "journal: $(grep -m1 -e 'Failed to enqueue OnFailure' -e 'Started sshnpd-retry.timer' "$JOBDIR/sshnpd.journal" | sed 's/^.*systemd\[1\]: //')"
  if [ "$ARM" = treal ]; then
    meas "the daemon's last error: $(grep '\]: /etc/noports/sshnpd\.yaml' "$JOBDIR/sshnpd.journal" | tail -n 1 | sed 's/^.*\]: //')"
  fi
  if [ "$TIMER" = shipped ]; then
    meas "timer: $(x systemctl cat sshnpd-retry.timer | grep -E '^# |^OnActiveSec' | tr '\n' ' ')"
  fi
}

s25() {
  boot && set_exit run || fail "given: boot"
  undocker "$SCRIPT" "$ARCHIVE"
  if [ "$1" = over-newer ]; then
    uinstall fix fix-7.0.0 || fail "given: the install from the newer archive"
    probe wait-state sshnpd.service SubState running 15
    set_exit 78
    x systemctl restart sshnpd.service
    probe wait-state sshnpd.service SubState failed 15
    want "given: the newer install's retry timer" "$(timer_state)" "loaded active/waiting"
    set_exit run
  fi
  uinstall "$SCRIPT" "$ARCHIVE"
  want "universal.sh exit status" $? 0
  want "the unit is the archive's" "$(x sha256sum /lib/systemd/system/sshnpd.service | cut -c1-64)" \
    "$(shasum -a 256 "$OUT/tarballs/stage-$ARCHIVE/sshnp/systemd.nfpm/sshnpd.service" | cut -c1-64)"
  want_cmd "no /lib/systemd/system/sshnpd-retry.timer" x test ! -e /lib/systemd/system/sshnpd-retry.timer
  meas "retry timer unit: $(timer_state)"
  meas "systemctl --failed: $(x systemctl --failed --no-legend --plain | awk '{print $1}' | tr '\n' ' ')"
  x journalctl -u sshnpd.service -u sshnpd-retry.timer --no-pager >"$JOBDIR/sshnpd.journal" 2>&1
  probe wait-state sshnpd.service SubState running 15
  want "sshnpd" "$(enabled) $(prop sshnpd.service SubState)" "enabled running"
  set_exit 78
  x systemctl reset-failed sshnpd.service
  probe mark
  x systemctl restart sshnpd.service
  local n
  n=$(probe wait-attempts 4 25)
  want_cmd "status 78, attempts within 25 s: $n" test "$n" -ge 4
  want_in "seconds between attempts" "$(probe intervals | cut -d, -f1-3)" 3 5.5
}

rerun() {
  boot && set_exit run || fail "given: boot"
  undocker fix fix-7.0.0
  uinstall fix fix-7.0.0 || fail "given: install"
  probe wait-state sshnpd.service SubState running 15
  set_exit 78
  x systemctl restart sshnpd.service
  probe wait-state sshnpd.service SubState failed 15
  want "given: retry timer" "$(timer_state)" "loaded active/waiting"
  set_exit run
  probe mark
  uinstall fix fix-7.0.0
  want "re-run exit status" $? 0
  probe wait-state sshnpd.service SubState running 15
  want "sshnpd after the re-run" "$(prop sshnpd.service ActiveState)/$(prop sshnpd.service SubState)" active/running
  meas "retry timer after the re-run: $(timer_state)"
  local pid
  pid=$(prop sshnpd.service MainPID)
  sleep $((2 * PERIOD + 5))
  want "attempts over two periods after the re-run" "$(probe attempts)" 1
  want "same process" "$(prop sshnpd.service MainPID)" "$pid"
  meas "retry timer then: $(timer_state)"
  set_exit 78
  probe mark
  x kill -TERM "$pid"
  local n
  n=$(probe wait-attempts 1 15)
  want "after it exits, systemd's restart attempts" "$n" 1
  settle 8
  want "attempts 8 s after that" "$(probe attempts)" 1
  want "sshnpd" "$(pstate sshnpd.service | cut -d' ' -f1-3)" "failed/failed result=exit-code status=78"
  want "retry timer" "$(timer_state)" "loaded active/waiting"
  n=$(probe wait-attempts 2 $((PERIOD + 70)))
  want "attempts after a retry period" "$n" 2
  want_in "seconds between attempts" "$(probe intervals)" $((PERIOD - 1)) $((PERIOD + 6))
}

# job <arm> <image> <scenario> <example> <timer>
job() {
  ARM=$1 IMAGE=$2 SID=$3 EX=$4 TIMER=$5
  FMT=$(fmt_of "$IMAGE")
  case "$ARM" in
  fix) BASE=fix-7.0.0 BASEV=7.0.0 NEXT=fix-7.0.1 NEXTV=7.0.1 ;;
  v601) BASE=v601-6.0.1 BASEV=6.0.1 NEXT=v601-6.0.2 NEXTV=6.0.2 ;;
  mut-*) BASE=$ARM-7.0.0 BASEV=7.0.0 NEXT=$ARM-7.0.1 NEXTV=7.0.1 ;;
  t*) BASE=fix-7.0.0 BASEV=7.0.0 ;;
  esac
  # The universal.sh arms: which universal.sh installs from which archive
  case "$ARM:$SID" in
  tfix:s24 | tfix:rerun) SCRIPT=fix ARCHIVE=fix-7.0.0 ;;
  tfix:s25) SCRIPT=fix ARCHIVE=v601-6.0.1 ;;
  tmut-nocp:s24) SCRIPT=mut-nocp ARCHIVE=fix-7.0.0 ;;
  tmut-norm:s25) SCRIPT=mut-norm ARCHIVE=v601-6.0.1 ;;
  tv601:*) SCRIPT=v601 ARCHIVE=v601-6.0.1 ;;
  tv601-newarchive:s24) SCRIPT=v601 ARCHIVE=fix-7.0.0 ;;
  treal:s24) SCRIPT=fix ARCHIVE=real-7.0.0 ;;
  esac
  OLD601=v601-6.0.1
  PERIOD=$FAST
  [ "$TIMER" = shipped ] && PERIOD=300
  local id="$ARM-$IMAGE-$SID-$EX${TIMER#fast}"
  C="np-pkgtest-$RUNID-$id"
  JOBDIR="$OUT/logs/$id"
  mkdir -p "$JOBDIR"
  SHIPPED_OVERRIDES=$(cd "$OUT/stage/$BASE/bundles/shell/systemd.nfpm" 2>/dev/null &&
    for f in sshnpd npt@ atsc-apply; do shasum -a 256 "$f.service.d/override.conf" | awk '{print $1}'; done | tr '\n' ' ')
  M="" F="" NA=""
  local n=${SID#s} t
  n=${n#0}
  case "$SID" in
  apath) t="universal.sh's apt or dnf path, after the package's install on a host with a uid 1000, names an installing user who is not uid 1000 (a check, not a scenario)" ;;
  refup) t="a reinstall and an upgrade over a settings file that sshnpd's user cannot read succeed, leave it alone and print no restart line (a check, not a scenario)" ;;
  confup) t="after an install on a host with a uid 1000, an upgrade to a package whose shipped sshnpd override differs asks nothing about it (a check, not a scenario)" ;;
  rerun) t="universal.sh run again over its own install, whose daemon failed with status 78, once the daemon can run; the daemon later exits and cannot start (a check, not a scenario)" ;;
  *) t=$(title "$n") ;;
  esac
  "$SID" "$EX" >"$JOBDIR/job.log" 2>&1
  local result=PASS
  [ -n "$F" ] && result=FAIL
  [ -n "$NA" ] && result=N/A M="$NA"
  local exlabel=$EX
  [ "$SID" = s18 ] && exlabel="$FMT, $EX"
  printf '%s | %s | %s | %s | %s | %s\n' "$t" "$exlabel" "$IMAGE" "$ARM${TIMER#fast}" "$result" "${M%; }" \
    >"$OUT/results/$id.txt"
  cat "$OUT/results/$id.txt"
  docker rm -f "$C" >/dev/null 2>&1
}

# The examples of each scenario, by the rig's names for them
examples() {
  case $1 in
  s01) echo "names-no-atsign atsign-but-no-manager invalid-yaml" ;;
  s07) echo "keys-file-missing atdirectory-unreachable" ;;
  s09 | s13) echo "upgraded reinstalled" ;;
  s11 | s12) echo "installed upgraded" ;;
  s15) echo "no-user-line missing" ;;
  apath) echo "np.user npsvc" ;;
  s18) echo "this-fix 6.0.1" ;;
  s20) echo "user-exists no-user" ;;
  s23) echo "running failed-78" ;;
  *) echo "-" ;;
  esac
}

pool() {
  while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do sleep 1; done
}

run_jobs() {
  # run_jobs <timer> <arm image sid example>...
  local timer=$1
  shift
  while [ $# -gt 0 ]; do
    pool
    job "$1" "$2" "$3" "$4" "$timer" &
    shift 4
  done
  wait
}

shape_of() {
  case $1 in
  names-no-atsign) echo shipped ;;
  atsign-but-no-manager) echo atsign ;;
  invalid-yaml) echo invalid ;;
  *) echo "$1" ;;
  esac
}

cmd_scenarios() {
  local arm img sid ex list=()
  for arm in $ARMS; do
    for img in $IMAGES; do
      for sid in s01 s02 s03 s04 s05 s06 s07 s08 s09 s10 s11 s12 s13 s14 s15 s16 s17 s18 s19 s20 s21 s22 s23 s26 apath confup refup; do
        echo "$sid" | grep -Eq -- "$ONLY" || continue
        [ "$sid:$arm" = confup:v601 ] && continue
        [ "$sid:$arm" = refup:v601 ] && continue
        for ex in $(examples "$sid"); do
          list+=("$arm" "$img" "$sid" "$ex")
        done
      done
    done
  done
  run_jobs fast "${list[@]}"
}

cmd_full() {
  local img list=()
  for img in $IMAGES; do list+=(fix "$img" s01 names-no-atsign); done
  [ -f "$OUT/tarballs/fix-7.0.0.tgz" ] && list+=(tfix "${IMAGES%% *}" s24 -)
  run_jobs shipped "${list[@]}"
}

cmd_tarballs() {
  tarball fix-7.0.0 tree 7.0.0 && tarball v601-6.0.1 v6.0.1 6.0.1 &&
    uscript fix tree && uscript v601 v6.0.1 &&
    uscript mut-nocp tree mut-nocp && uscript mut-norm tree mut-norm || return 1
  if [ -x "$REAL_ATSC" ]; then
    tarball real-7.0.0 tree 7.0.0 real
  else
    say "no $REAL_ATSC (run real first): no treal arm"
  fi
}

# The universal.sh scenarios. tfix pairs this tree's universal.sh with this
# tree's archive (s24) or v6.0.1's (s25); tmut-nocp and tmut-norm turn its
# copy and its removal of the retry timer into ":", and each must fail; tv601
# is the control, script and archive from v6.0.1; tv601-newarchive is v6.0.1's
# universal.sh with this tree's archive; treal packs the real atsc.
TARMS=${TARMS:-"tfix tmut-nocp tmut-norm tv601 tv601-newarchive treal"}
cmd_tarball() {
  cmd_tarballs || return 1
  local img arm list=()
  for img in $IMAGES; do
    for arm in $TARMS; do
      case $arm in
      tfix) list+=(tfix "$img" s24 - tfix "$img" s25 fresh tfix "$img" s25 over-newer tfix "$img" rerun -) ;;
      tmut-nocp) list+=(tmut-nocp "$img" s24 -) ;;
      tmut-norm) list+=(tmut-norm "$img" s25 over-newer) ;;
      tv601) list+=(tv601 "$img" s24 - tv601 "$img" s25 fresh tv601 "$img" s25 over-newer) ;;
      tv601-newarchive) list+=(tv601-newarchive "$img" s24 -) ;;
      treal) [ -f "$OUT/tarballs/real-7.0.0.tgz" ] && list+=(treal "$img" s24 -) ;;
      esac
    done
  done
  run_jobs fast "${list[@]}"
}

# Each mutant takes one line out of the fix, and runs the scenario that line
# is for; each must FAIL. One pair runs the fix and a mutant with a daemon
# that exits 1 when it is stopped. mut-notimer installs the unit without its
# timer, as universal.sh does when it installs from the release tarball.
cmd_mutants() {
  local m img list=()
  for m in mut-reset mut-timer mut-start mut-posttrans mut-notimer mut-sameuser mut-nohint mut-hintalways mut-chgrp mut-order; do
    stage "$m-7.0.0" tree 7.0.0 "$m" && stage "$m-7.0.1" tree 7.0.1 "$m" || return 1
  done
  stage mut-sameuser-7.0.3 tree 7.0.3 "mut-sameuser override-byte" || return 1
  for img in $IMAGES; do
    list+=(mut-reset "$img" s23 failed-78)
    list+=(mut-start "$img" s19 -)
    [ "$(fmt_of "$img")" = rpm ] && list+=(mut-posttrans "$img" s18 6.0.1)
    list+=(fix "$img" s23 running-exits-1-when-stopped)
    list+=(mut-timer "$img" s23 running-exits-1-when-stopped)
    list+=(mut-notimer "$img" s01 names-no-atsign)
    list+=(mut-sameuser "$img" s10 - mut-sameuser "$img" apath np.user mut-sameuser "$img" confup -)
    list+=(mut-nohint "$img" s16 - mut-hintalways "$img" s16 - mut-hintalways "$img" refup - mut-chgrp "$img" s16 - mut-order "$img" s17 -)
  done
  run_jobs fast "${list[@]}"
}

cmd_shapes() {
  local img
  for img in $IMAGES; do
    (
      ARM=fix IMAGE=$img TIMER=fast FMT=$(fmt_of "$img") BASE=fix-7.0.0 PERIOD=$FAST
      C="np-pkgtest-$RUNID-shapes-$img" JOBDIR="$OUT/logs/shapes-$img"
      mkdir -p "$JOBDIR"
      boot && user1000 && set_exit run && pm install "$BASE" || { say "shapes $img: $M"; exit 1; }
      if [ "$FMT" = deb ]; then post="/var/lib/dpkg/info/noports.postinst 1"; else
        x sh -c 'rpm -q --qf "%{POSTIN}" noports >/root/post.sh'
        post="/root/post.sh 1"
      fi
      x cp /etc/noports/sshnpd.yaml /root/shipped.yaml
      while IFS='|' read -r name expect sedexpr; do
        if [ "$name" = missing ]; then
          x rm -f /etc/noports/sshnpd.yaml
        else
          x sh -c 'sed "$1" /root/shipped.yaml >/etc/noports/sshnpd.yaml' sh "$sedexpr"
        fi
        got=no
        # NOTE each run restarts sshnpd, and runs this close together reach its start limit
        x systemctl reset-failed sshnpd.service
        x sh $post >"$JOBDIR/$name.out" 2>&1
        has_line "$JOBDIR/$name.out" "$L_CONFIG" && got=yes
        verdict=PASS
        [ "$got" = "$expect" ] || verdict=FAIL
        printf 'install line by yaml shape | %s | %s | printed=%s want=%s | %s\n' "$name" "$img" "$got" "$expect" "$verdict"
      done <<'EOF'
missing|yes|
shipped (atsign: with a trailing space)|yes|s/^x//
empty, no space (atsign:)|yes|s/^  atsign: $/  atsign:/
quoted empty ('')|yes|s/^  atsign: $/  atsign: ''/
double-quoted empty ("")|yes|s/^  atsign: $/  atsign: ""/
yaml null (~)|yes|s/^  atsign: $/  atsign: ~/
yaml null (null)|yes|s/^  atsign: $/  atsign: null/
a comment only|yes|s/^  atsign: $/  atsign: # to do/
only a commented line|yes|s/^  atsign: $/  # atsign: '@alice'/
quoted value|no|s/^  atsign: $/  atsign: '@alice'/
bare value|no|s/^  atsign: $/  atsign: alice/
value and comment|no|s/^  atsign: $/  atsign: "@alice" # mine/
value under another section only|yes|s/^  atsign: $/  atsign:/;s/^  policy:$/  atsign: '@alice'/
EOF
      docker rm -f "$C" >/dev/null 2>&1
    ) &
    pool
  done
  wait
}

cmd_detector() {
  local img
  for img in $IMAGES; do
    (
      ARM=fix IMAGE=$img TIMER=fast FMT=$(fmt_of "$img") PERIOD=$FAST
      C="np-pkgtest-$RUNID-detector-$img" JOBDIR="$OUT/logs/detector-$img"
      mkdir -p "$JOBDIR"
      boot && user1000 && set_exit run && pm install fix-7.0.0 || { say "detector $img: $M"; exit 1; }
      yaml configured
      pm upgrade fix-7.0.2
      rc=$?
      n=$(conffile_questions)
      line=$(grep -m1 -E "^Configuration file '|rpmnew|rpmsave" "$PMOUT")
      verdict=PASS
      [ "$n" -gt 0 ] || verdict=FAIL
      printf 'conffile detector, positive control: sshnpd.yaml changed in the package and on the host | fix-7.0.0 to fix-7.0.2 | %s | questions=%s pm-exit=%s line: %s | %s\n' "$img" "$n" "$rc" "$line" "$verdict"
      docker rm -f "$C" >/dev/null 2>&1
    ) &
    pool
  done
  wait
}

# The real sshnpd (atsc, compiled from this tree in a Dart container, and the
# sshnpd launcher), packaged and
# run under systemd with no network, for the cases that fail before any
# connection: the yaml shapes that exit 78, and a missing keys file.
cmd_real() {
  local dart_image=${DART_IMAGE:-dart:3.14.3}
  mkdir -p "$OUT/real"
  {
    echo "== tree: $(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" status --short -- packages/dart/noports_core packages/dart/noports_services packages/dart/sshnoports/lib packages/dart/sshnoports/bin
    git -C "$repo" diff --stat -- packages/dart/noports_core packages/dart/noports_services packages/dart/sshnoports/lib packages/dart/sshnoports/bin
  } >"$OUT/real/tree.txt"
  docker run --rm -v "$repo:/repo:ro" -v "$OUT/real:/out" "$dart_image" sh -c '
    set -e
    export HOME=/tmp/home PUB_CACHE=/tmp/pub-cache
    mkdir -p /build "$HOME"
    cd /repo/packages/dart
    tar --exclude=.dart_tool --exclude=build -cf - noports_core noports_services sshnoports | tar -xf - -C /build
    cd /build/sshnoports
    dart --version
    dart pub get --enforce-lockfile
    dart run build_runner build --delete-conflicting-outputs
    dart compile exe bin/atsc.dart -o /out/atsc
    sha256sum /out/atsc' >"$OUT/logs/real-build.log" 2>&1 || {
    say "real: the build failed, see $OUT/logs/real-build.log"
    return 1
  }
  stage real-7.0.0 tree 7.0.0 "" "$OUT/real/atsc" || return 1
  local img
  for img in $IMAGES; do
    (
      ARM=real IMAGE=$img TIMER=fast FMT=$(fmt_of "$img") PERIOD=$FAST
      C="np-pkgtest-$RUNID-real-$img" JOBDIR="$OUT/logs/real-$img"
      mkdir -p "$JOBDIR"
      M="" F=""
      boot && user1000 && pm install real-7.0.0 || { say "real $img: $M"; exit 1; }
      net="network=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$C"), interfaces not down: $(x sh -c 'for i in /sys/class/net/*/operstate; do s=$(cat "$i"); [ "$s" = down ] || printf "%s(%s) " "$(basename "$(dirname "$i")")" "$s"; done')"
      for shape in shipped atsign invalid bad-atsign bad-manager bad-root keys-missing; do
        M="" F=""
        x cp /root/shipped.yaml /etc/noports/sshnpd.yaml 2>/dev/null || x cp /etc/noports/sshnpd.yaml /root/shipped.yaml
        case $shape in
        keys-missing) yaml configured ;;
        *) yaml "$shape" ;;
        esac
        # NOTE these restarts follow one another closely enough to reach the start limit
        x systemctl reset-failed sshnpd.service
        x systemctl restart sshnpd.service
        id=$(prop sshnpd.service InvocationID)
        if [ "$shape" = keys-missing ]; then
          sleep 8
          want "status" "$(prop sshnpd.service ExecMainStatus)" 1
          n=$(prop sshnpd.service NRestarts)
          want_cmd "restarted by systemd (NRestarts=$n)" test "$n" -ge 1
        else
          probe wait-state sshnpd.service SubState failed 20
          settle 8
          want "sshnpd" "$(pstate sshnpd.service | cut -d' ' -f1-4)" "failed/failed result=exit-code status=78 restarts=0"
        fi
        # NOTE the first run of this invocation, as systemd restarts a daemon that exits 1
        x journalctl "_SYSTEMD_INVOCATION_ID=$id" + "INVOCATION_ID=$id" -o cat --no-pager >"$JOBDIR/$shape.journal" 2>&1
        usage=$(grep -c '^Usage: sshnpd' "$JOBDIR/$shape.journal")
        want "usage printed" "$usage" 0
        want "usage pointer printed" "$(grep -c '^Run sshnpd --help for usage\.$' "$JOBDIR/$shape.journal")" 1
        err=$(grep -m 1 '^/etc/noports/sshnpd\.yaml\|^Unable to find \.atKeys file\|^At least one of --managers' "$JOBDIR/$shape.journal")
        want_cmd "error printed" test -n "$err"
        exited=$(grep -m 1 'Main process exited' "$JOBDIR/$shape.journal" | sed 's/.*Main process exited, //')
        verdict=PASS
        [ -n "$F" ] && verdict=FAIL
        printf 'real sshnpd | %s | %s | %s | %s; journal of invocation %s: usage printed %s time(s); %s; %s | %s\n' \
          "$shape" "$img" "$net" "${M%; }" "${id:0:8}" "$usage" "$err" "$exited" "$verdict"
      done
      docker rm -f "$C" >/dev/null 2>&1
    ) &
    pool
  done
  wait
}

for c in "$@"; do
  case "$c" in
  images) cmd_images ;;
  packages) cmd_packages ;;
  scenarios) cmd_scenarios ;;
  full) cmd_full ;;
  shapes) cmd_shapes ;;
  detector) cmd_detector ;;
  mutants) cmd_mutants ;;
  real) cmd_real ;;
  tarballs) cmd_tarballs ;;
  tarball) cmd_tarball ;;
  all) cmd_images && cmd_packages && cmd_tarballs && cmd_scenarios && cmd_full && cmd_shapes && cmd_detector && cmd_mutants && cmd_real && cmd_tarball ;;
  *)
    say "unknown command $c"
    exit 2
    ;;
  esac
done
say "results: $OUT"
