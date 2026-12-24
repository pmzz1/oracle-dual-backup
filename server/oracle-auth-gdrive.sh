#!/usr/bin/env bash
set -euo pipefail
umask 077

RCLONE_CONF="/etc/oracle-backup/rclone.conf"
RECREATE=0
CUSTOM_CLIENT=0

for arg in "$@"; do
  case "$arg" in
    --recreate) RECREATE=1 ;;
    --custom-client) CUSTOM_CLIENT=1; RECREATE=1 ;;
  esac
done

if [[ "$EUID" -ne 0 ]]; then
  echo "ERROR: please run with sudo" >&2
  exit 1
fi

mkdir -p /etc/oracle-backup
touch "$RCLONE_CONF"
chown root:root "$RCLONE_CONF"
chmod 0600 "$RCLONE_CONF"

if [[ "$RECREATE" -eq 0 ]]; then
  if rclone --config "$RCLONE_CONF" listremotes 2>/dev/null | grep -Fxq "gdrive:"; then
    if rclone --config "$RCLONE_CONF" about gdrive: >/dev/null 2>&1; then
      echo "Google Drive (gdrive:) is already connected and working."
      rclone --config "$RCLONE_CONF" about gdrive:
      exit 0
    fi
  fi
fi

pkill -f '[r]clone.*(config create gdrive|config reconnect gdrive)' 2>/dev/null || true

CLIENT_ID=""
CLIENT_SECRET=""
if [[ "$CUSTOM_CLIENT" -eq 1 ]]; then
  # Read client_id and client_secret from stdin (2 lines) or prompt if tty
  IFS= read -r CLIENT_ID
  IFS= read -r CLIENT_SECRET
  CLIENT_ID="${CLIENT_ID//$'\r'/}"
  CLIENT_SECRET="${CLIENT_SECRET//$'\r'/}"
  if [[ -z "$CLIENT_ID" || -z "$CLIENT_SECRET" ]]; then
    echo "ERROR: client_id and client_secret cannot be empty" >&2
    exit 1
  fi
fi

python3 - "$RCLONE_CONF" "$CLIENT_ID" "$CLIENT_SECRET" <<'PYEOF'
import configparser
import os
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
cid = sys.argv[2]
csec = sys.argv[3]

cp = configparser.RawConfigParser()
cp.optionxform = str
if conf_path.is_file() and conf_path.stat().st_size > 0:
    cp.read(conf_path, encoding="utf-8")

section = {
    "type": "drive",
    "scope": "drive",
}
if cid and csec:
    section["client_id"] = cid
    section["client_secret"] = csec

cp["gdrive"] = section

tmp = conf_path.with_suffix(".conf.tmp")
with tmp.open("w", encoding="utf-8") as fh:
    cp.write(fh)
os.chmod(tmp, 0o600)
os.replace(tmp, conf_path)
PYEOF
unset CLIENT_ID CLIENT_SECRET
chown root:root "$RCLONE_CONF"
chmod 0600 "$RCLONE_CONF"

ERR_LOG=$(mktemp)
RPID=""
cleanup() {
  rm -f "$ERR_LOG"
  if [[ -n "$RPID" ]] && kill -0 "$RPID" 2>/dev/null; then
    kill "$RPID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# Use config reconnect gdrive: with non-empty config_is_local=true via --drive-scope / stdin answer 'y'
printf 'y\n' | rclone --config "$RCLONE_CONF" config reconnect gdrive: >/dev/null 2>"$ERR_LOG" &
RPID=$!

LOCAL_URL=""
for _ in $(seq 1 40); do
  LOCAL_URL=$(grep -Eo 'http://127\.0\.0\.1:53682/auth\?[^[:space:]]+' "$ERR_LOG" 2>/dev/null || true)
  if [[ -n "$LOCAL_URL" ]]; then
    break
  fi
  sleep 0.2
done

if [[ -z "$LOCAL_URL" ]]; then
  echo "ERROR: Failed to start rclone local OAuth listener" >&2
  cat "$ERR_LOG" >&2 || true
  exit 1
fi

GOOGLE_URL=$(curl -sI "$LOCAL_URL" | awk 'tolower($1)=="location:" {sub(/\r$/,"",$2); print $2}')
if [[ -n "$GOOGLE_URL" ]]; then
  echo "GOOGLE_AUTH_URL=$GOOGLE_URL"
else
  echo "GOOGLE_AUTH_URL=$LOCAL_URL"
fi

wait "$RPID"
RC=$?
RPID=""
if [[ "$RC" -ne 0 ]]; then
  echo "ERROR: rclone Google OAuth failed (rc=$RC)" >&2
  exit "$RC"
fi

chown root:root "$RCLONE_CONF"
chmod 0600 "$RCLONE_CONF"

echo "Verifying Google Drive connection..."
rclone --config "$RCLONE_CONF" about gdrive:
echo "Google Drive authorization OK."
