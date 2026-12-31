#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONTAINER_NAME="${1:-ve_npe2e}"
VE_IMAGE="${VE_IMAGE:-atsigncompany/virtualenv:vip}"
# NOTE: with VIRTUALENV_BASE_PORT set, the atDirectory listens on it and the
# atServers on the 40 ports after it; unset, on 64 and 25000-25039
BASE="${VIRTUALENV_BASE_PORT:-}"
if [ -n "$BASE" ]; then
  PORT_ARGS=(-p "$BASE-$((BASE + 40)):$BASE-$((BASE + 40))" -e "VIRTUALENV_BASE_PORT=$BASE")
  ROOT_DOMAIN="vip.ve.atsign.zone:$BASE"
else
  PORT_ARGS=(-p 64:64 -p 25000-25039:25000-25039)
  ROOT_DOMAIN="vip.ve.atsign.zone"
fi
PKAM_LOAD_TIMEOUT=120

ATKEYS_DIR="$HOME/.atsign/keys"

VE_ATSIGNS=(
  colin barbara chris curtly denise don gareth gary jeremy xavier
  relay1 relay2 policy2 cloudvm1
)

usage() {
  echo "Usage: $0 [container_name]"
  echo ""
  echo "Starts an atPlatform virtual environment and downloads demo atKeys."
  echo "  container_name  Docker container name (default: ve_npe2e)"
  echo ""
  echo "VE_IMAGE overrides the image. VIRTUALENV_BASE_PORT moves the atDirectory"
  echo "to that port and the atServers to the 40 ports after it."
  echo ""
  echo "Prerequisites: 127.0.0.1 vip.ve.atsign.zone in /etc/hosts"
  exit 1
}

if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
  usage
fi

if ! grep -q 'vip.ve.atsign.zone' /etc/hosts 2>/dev/null; then
  echo "ERROR: /etc/hosts must contain: 127.0.0.1 vip.ve.atsign.zone"
  echo "Run: echo '127.0.0.1 vip.ve.atsign.zone' | sudo tee -a /etc/hosts"
  exit 1
fi

echo "=== VE Setup: $CONTAINER_NAME ==="

if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  echo "VE container '$CONTAINER_NAME' is already running."
else
  docker rm -f "$CONTAINER_NAME" 2>/dev/null || true
  echo "Starting VE container '$CONTAINER_NAME'..."
  docker run -d \
    --name "$CONTAINER_NAME" \
    "${PORT_ARGS[@]}" \
    --add-host "vip.ve.atsign.zone:127.0.0.1" \
    "$VE_IMAGE"
  echo "VE container started."
fi

echo "Waiting for supervisor to be ready..."
for i in $(seq 1 30); do
  if docker exec "$CONTAINER_NAME" supervisorctl status >/dev/null 2>&1; then
    echo "Supervisor ready after ${i}s"
    break
  fi
  sleep 1
done

echo "Starting pkamLoad..."
docker exec "$CONTAINER_NAME" supervisorctl start pkamLoad 2>/dev/null || true

# NOTE pkamLoad stays RUNNING while it installs keys, and a client refused
# before its atSign's keys land does not retry, so wait for every atSign.
echo "Waiting for pkamLoad to install PKAM keys..."

start=$SECONDS
while :; do
  missing=()
  for atsign in "${VE_ATSIGNS[@]}"; do
    if ! docker exec "$CONTAINER_NAME" grep -qE \
      "cramAndPkamAuth successful for @${atsign}( |\$)" /apps/logs/pkam.log; then
      missing+=("@${atsign}")
    fi
  done
  elapsed=$((SECONDS - start))
  if [ "${#missing[@]}" -eq 0 ]; then
    echo "pkamLoad installed keys for all ${#VE_ATSIGNS[@]} atSigns (${elapsed}s)"
    break
  fi
  if [ "$elapsed" -ge "$PKAM_LOAD_TIMEOUT" ]; then
    echo "ERROR: after ${PKAM_LOAD_TIMEOUT}s pkamLoad has not installed keys for: ${missing[*]}"
    exit 1
  fi
  sleep 2
done

mkdir -p "$ATKEYS_DIR"
echo "Downloading VE atKeys to $ATKEYS_DIR..."
for atsign in "${VE_ATSIGNS[@]}"; do
  dest="$ATKEYS_DIR/@${atsign}_key.atKeys"
  if [ -f "$dest" ]; then
    echo "  @${atsign}: already exists, skipping"
    continue
  fi
  url="https://raw.githubusercontent.com/atsign-foundation/at_demos/trunk/packages/at_demo_data/lib/assets/atkeys/%40${atsign}.atKeys"
  if curl -sSfL --retry 3 --retry-all-errors -o "$dest.tmp" "$url"; then
    mv "$dest.tmp" "$dest"
    echo "  @${atsign}: downloaded"
  else
    rm -f "$dest.tmp"
    echo "ERROR: @${atsign}: FAILED to download from $url"
    exit 1
  fi
done

echo ""
echo "=== VE Setup Complete ==="
echo "Root domain: $ROOT_DOMAIN"
echo "Container:   $CONTAINER_NAME"
echo "atKeys:      $ATKEYS_DIR"
