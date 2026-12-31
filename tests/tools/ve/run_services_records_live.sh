#!/usr/bin/env bash
# Runs packages/dart/sshnoports/test/services_records_live_test.dart against a
# virtual environment (VE) started for the run and removed after it.
#
# Usage: tests/tools/ve/run_services_records_live.sh
#
#   VE_IMAGE              the VE image, pulled at the start of every run
#                         (default atsigncompany/virtualenv:vip)
#   VIRTUALENV_BASE_PORT  the atDirectory's port, with the atServers on the 40
#                         ports after it; unset, 64 and 25000-25039
#
# Needs `127.0.0.1 vip.ve.atsign.zone` in /etc/hosts, Docker, Dart, and
# `dart pub get` run once in packages/dart/sshnoports. The run activates, with
# their CRAM secrets, @gareth (an endpoint's Atsign, post-quantum), @jeremy (an
# endpoint's Atsign, legacy), @denise (the endpoints' config Atsign) and @don
# (another Atsign: it shares records with the endpoints, publishes no key for
# their status, and stands for an Atsign no program has used yet), so it needs
# a VE of its own: pkamLoad is never started. The test stops and starts
# @denise's and @gareth's atServers inside the VE's container, which it is given
# as NOPORTS_VE_CONTAINER. Exits with the test's exit code.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/../../.." && pwd)"
PACKAGE="$REPO/packages/dart/sshnoports"
VE_IMAGE="${VE_IMAGE:-atsigncompany/virtualenv:vip}"
BASE="${VIRTUALENV_BASE_PORT:-}"
PQ_ATSIGN=gareth
LEGACY_ATSIGN=jeremy
CONFIG_ATSIGN=denise
OTHER_ATSIGN=don

if [ -n "$BASE" ]; then
  ROOT_PORT=$BASE
  FIRST=$BASE
  LAST=$((BASE + 40))
  PORT_ARGS=(-p "$FIRST-$LAST:$FIRST-$LAST" -e "VIRTUALENV_BASE_PORT=$BASE")
else
  ROOT_PORT=64
  PORT_ARGS=(-p 64:64 -p 25000-25039:25000-25039)
fi
NAME="np-cfgrec-${BASE:-default}-$$"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/np-cfgrec.XXXXXX")"
PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}"
DOCKER_CONFIG="${DOCKER_CONFIG:-$HOME/.docker}"

# Runs "$@" for at most $1 seconds, sending TERM and then KILL from here,
# since docker ignores SIGALRM.
bounded() {
  local secs=$1 rc=0
  shift
  "$@" &
  local pid=$!
  (
    for ((i = 0; i < secs; i++)); do
      kill -0 "$pid" 2>/dev/null || exit 0
      sleep 1
    done
    kill -TERM "$pid" 2>/dev/null
    sleep 5
    kill -KILL "$pid" 2>/dev/null
  ) &
  local watcher=$!
  wait "$pid" || rc=$?
  wait "$watcher" 2>/dev/null || true
  return "$rc"
}

cleanup() {
  bounded 60 docker rm -f "$NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}

if ! grep -q 'vip.ve.atsign.zone' /etc/hosts 2>/dev/null; then
  echo "ERROR: /etc/hosts must contain: 127.0.0.1 vip.ve.atsign.zone"
  exit 1
fi

trap cleanup EXIT

echo "=== image $VE_IMAGE"
bounded 120 docker pull "$VE_IMAGE"
bounded 30 docker image inspect "$VE_IMAGE" --format \
  'id {{.Id}} revision {{index .Config.Labels "org.opencontainers.image.revision"}} created {{index .Config.Labels "org.opencontainers.image.created"}}'
echo "=== container $NAME, atDirectory vip.ve.atsign.zone:$ROOT_PORT"
bounded 120 docker run -d --name "$NAME" "${PORT_ARGS[@]}" \
  --add-host "vip.ve.atsign.zone:127.0.0.1" "$VE_IMAGE" >/dev/null

ready=""
for _ in $(seq 1 90); do
  status="$(bounded 10 docker exec "$NAME" supervisorctl status 2>/dev/null || true)"
  if grep -q "_root.*RUNNING\|root.*RUNNING" <<<"$status" &&
    grep -q "@$PQ_ATSIGN .*RUNNING" <<<"$status" &&
    grep -q "@$LEGACY_ATSIGN .*RUNNING" <<<"$status" &&
    grep -q "@$CONFIG_ATSIGN .*RUNNING" <<<"$status" &&
    grep -q "@$OTHER_ATSIGN .*RUNNING" <<<"$status"; then
    ready=yes
    break
  fi
  sleep 1
done
if [ -z "$ready" ]; then
  echo "ERROR: the VE's atDirectory and atServers were not running after 90 s"
  echo "$status"
  exit 1
fi
for _ in $(seq 1 60); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$ROOT_PORT") 2>/dev/null; then break; fi
  sleep 1
done

umask 077
mkdir -p "$WORK/cram" "$WORK/run" "$WORK/home"
for atsign in "$PQ_ATSIGN" "$LEGACY_ATSIGN" "$CONFIG_ATSIGN" "$OTHER_ATSIGN"; do
  secret="$(bounded 10 docker exec "$NAME" sh -c \
    "grep -h -- '-a @$atsign ' /etc/supervisor/conf.d/*.conf" |
    awk '{ for (i = 1; i < NF; i++) if ($i == "-s") print $(i + 1) }')"
  if [[ ! $secret =~ ^[A-Za-z0-9-]{32,}$ ]]; then
    echo "ERROR: no CRAM secret found for @$atsign in the VE"
    exit 1
  fi
  printf '%s\n' "$secret" >"$WORK/cram/$atsign.cram"
done

set +e
(
  cd "$PACKAGE" &&
    env HOME="$WORK/home" PUB_CACHE="$PUB_CACHE" \
      DOCKER_CONFIG="$DOCKER_CONFIG" \
      NOPORTS_VE_ROOT="vip.ve.atsign.zone:$ROOT_PORT" \
      NOPORTS_VE_PQ_ATSIGN="@$PQ_ATSIGN" \
      NOPORTS_VE_LEGACY_ATSIGN="@$LEGACY_ATSIGN" \
      NOPORTS_VE_CONFIG_ATSIGN="@$CONFIG_ATSIGN" \
      NOPORTS_VE_OTHER_ATSIGN="@$OTHER_ATSIGN" \
      NOPORTS_VE_CONTAINER="$NAME" \
      NOPORTS_VE_CRAM_DIR="$WORK/cram" \
      NOPORTS_VE_WORK_DIR="$WORK/run" \
      perl -e 'alarm 1500; exec @ARGV' -- \
      dart test --concurrency=1 --reporter expanded \
      test/services_records_live_test.dart
)
rc=$?
set -e
echo "=== test exit code $rc"
exit "$rc"
