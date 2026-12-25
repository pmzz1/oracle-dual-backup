#!/usr/bin/env bash
set -euo pipefail
umask 077

LOCK_FILE="/run/oracle-full-backup.lock"
LOG_FILE="/var/log/oracle-backup.log"
STATUS_FILE="/var/lib/oracle-backup/status.json"
RCLONE_CONF="/etc/oracle-backup/rclone.conf"
RESTIC_KEY="/etc/oracle-backup/restic.key"
EXCLUDES_FILE="/etc/oracle-backup/excludes.txt"
RESTORE_GUIDE="/etc/oracle-backup/HOW_TO_RESTORE.txt"
STAGE_SCRIPT="/usr/local/sbin/oracle-stage-snapshots.py"
CACHE_DIR="/var/cache/oracle-backup-restic"
REMOTE_BASE="Oracle-Full-Backup"

BACKUP_PATHS=(
  /var/lib/oracle-backup/staging
  /opt
  /home/ubuntu
  /root
  /usr/local/sbin
  /usr/local/bin
  /etc/systemd/system
  /etc/cron.d
  /etc/crontab
  /var/spool/cron/crontabs
  /etc/ufw
  /etc/ssh/sshd_config
  /etc/ssh/sshd_config.d
  /etc/sysctl.conf
  /etc/sysctl.d
  /etc/fstab
  /etc/hosts
)

ONLY=""
STAGE_ONLY=0
SKIP_PRUNE=0

usage() {
  cat <<'EOF'
Usage: oracle-full-backup.sh [--only gdrive|icloud] [--stage-only] [--skip-prune]
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --only)
      [[ $# -ge 2 ]] || { echo "ERROR: --only requires a target" >&2; exit 1; }
      ONLY="$2"
      if [[ "$ONLY" != "gdrive" && "$ONLY" != "icloud" ]]; then
        echo "ERROR: invalid --only value: $ONLY (expected gdrive or icloud)" >&2
        exit 1
      fi
      shift 2
      ;;
    --stage-only)
      STAGE_ONLY=1
      shift
      ;;
    --skip-prune)
      SKIP_PRUNE=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

touch "$LOG_FILE"
chown root:root "$LOG_FILE"
chmod 0600 "$LOG_FILE"

log() {
  local line
  line="[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"
  printf '%s\n' "$line" >> "$LOG_FILE"
  printf '%s\n' "$line"
}

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "ERROR: another oracle-full-backup instance is already running"
  exit 1
fi

if [[ ! -f "$RESTIC_KEY" ]]; then
  log "ERROR: missing restic key: $RESTIC_KEY"
  exit 1
fi

mkdir -p "$CACHE_DIR"
chown root:root "$CACHE_DIR"
chmod 0700 "$CACHE_DIR"

export RCLONE_CONFIG="$RCLONE_CONF"
export RESTIC_PASSWORD_FILE="$RESTIC_KEY"
export RESTIC_CACHE_DIR="$CACHE_DIR"

log "=== Starting oracle-full-backup (only=${ONLY:-both}, stage_only=$STAGE_ONLY, skip_prune=$SKIP_PRUNE) ==="

STAGE_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
if ! "$STAGE_SCRIPT" >>"$LOG_FILE" 2>&1; then
  log "ERROR: staging snapshots failed (see $LOG_FILE)"
  exit 1
fi
STAGE_END=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log "Staging completed successfully"

if [[ "$STAGE_ONLY" -eq 1 ]]; then
  log "Stage-only mode finished"
  exit 0
fi

VALID_PATHS=()
for p in "${BACKUP_PATHS[@]}"; do
  if [[ -e "$p" ]]; then
    VALID_PATHS+=("$p")
  else
    log "WARN: backup path missing, skipping: $p"
  fi
done

if [[ -n "$ONLY" ]]; then
  TARGETS=("$ONLY")
else
  TARGETS=("gdrive" "icloud")
fi

RESULTS_TMP=$(mktemp)
trap 'rm -f "$RESULTS_TMP"' EXIT

is_auth_error() {
  local txt="$1"
  grep -qiE 'trust[ _-]?token|invalid_grant|unauthorized|unauthenticated|auth(entication|orization)? (error|failed|expired)|token.{0,20}(expired|invalid|revoked)|401|403|421|530|2fa|two[- ]factor|pcs|web access|access icloud data|cookie|login failed|invalid credentials' <<< "$txt"
}

run_target() {
  local target="$1"
  local t_start t_end repo err_file lsd_err bkp_err prune_err rc msg partial_warn
  t_start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  repo="rclone:${target}:${REMOTE_BASE}/restic-repo"
  err_file=$(mktemp)
  partial_warn=0

  log "--- Target: $target ---"
  if ! rclone --config "$RCLONE_CONF" listremotes 2>/dev/null | grep -Fxq "${target}:"; then
    t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    msg="remote '${target}:' not configured in rclone.conf"
    log "ERROR [$target]: $msg"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "not_configured" "$t_start" "$t_end" "$partial_warn" "$msg" >> "$RESULTS_TMP"
    rm -f "$err_file"
    return
  fi

  if ! timeout 60 rclone --config "$RCLONE_CONF" lsd "${target}:" >/dev/null 2>"$err_file"; then
    lsd_err=$(head -c 500 "$err_file" | tr '\r\n\t' '   ')
    t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if is_auth_error "$lsd_err"; then
      msg="authentication/trust token expired or rejected"
      log "WARN [$target]: auth_expired ($msg)"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "auth_expired" "$t_start" "$t_end" "$partial_warn" "$msg" >> "$RESULTS_TMP"
    else
      msg="connectivity check failed: ${lsd_err}"
      log "ERROR [$target]: $msg"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "$msg" >> "$RESULTS_TMP"
    fi
    rm -f "$err_file"
    return
  fi

  if ! timeout 120 rclone --config "$RCLONE_CONF" mkdir "${target}:${REMOTE_BASE}" 2>"$err_file"; then
    mk_err=$(head -c 300 "$err_file" | tr '\r\n\t' '   ')
    t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if is_auth_error "$mk_err"; then
      msg="authentication/trust token expired or rejected"
      log "WARN [$target]: auth_expired creating ${REMOTE_BASE} ($msg)"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "auth_expired" "$t_start" "$t_end" "$partial_warn" "$msg" >> "$RESULTS_TMP"
    else
      msg="failed creating ${REMOTE_BASE}: ${mk_err}"
      log "ERROR [$target]: $msg"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "$msg" >> "$RESULTS_TMP"
    fi
    rm -f "$err_file"
    return
  fi

  if [[ -f "$RESTORE_GUIDE" ]]; then
    if ! timeout 120 rclone --config "$RCLONE_CONF" copyto "$RESTORE_GUIDE" "${target}:${REMOTE_BASE}/HOW_TO_RESTORE.txt" 2>"$err_file"; then
      log "WARN [$target]: failed to upload HOW_TO_RESTORE.txt: $(head -c 200 "$err_file" | tr '\r\n' '  ')"
    fi
  fi

  if ! restic -r "$repo" cat config >/dev/null 2>"$err_file"; then
    # Check whether repository truly does not exist yet before calling init.
    if rclone --config "$RCLONE_CONF" lsf "${target}:${REMOTE_BASE}/restic-repo/config" 2>/dev/null | grep -Fxq "config"; then
      bkp_err=$(head -c 300 "$err_file" | tr '\r\n\t' '   ')
      t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      if is_auth_error "$bkp_err"; then
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "auth_expired" "$t_start" "$t_end" "$partial_warn" "auth error reading existing repo config" >> "$RESULTS_TMP"
      else
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "existing repo config unreadable: ${bkp_err}" >> "$RESULTS_TMP"
      fi
      rm -f "$err_file"
      return
    fi
    log "[$target] Initializing new restic repository at $repo"
    if ! restic -r "$repo" init >>"$LOG_FILE" 2>"$err_file"; then
      bkp_err=$(head -c 300 "$err_file" | tr '\r\n\t' '   ')
      t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      log "ERROR [$target]: restic init failed: $bkp_err"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "restic init failed: ${bkp_err}" >> "$RESULTS_TMP"
      rm -f "$err_file"
      return
    fi
  fi

  log "[$target] Clearing stale restic locks (if any)"
  if ! restic -r "$repo" unlock >>"$LOG_FILE" 2>"$err_file"; then
    log "WARN [$target]: restic unlock returned non-zero: $(tail -c 200 "$err_file" | tr '\r\n\t' '   ')"
  fi

  log "[$target] Running restic backup"
  set +e
  restic -r "$repo" backup \
    --pack-size 32 \
    --compression auto \
    --exclude-file "$EXCLUDES_FILE" \
    --tag full-auto \
    "${VALID_PATHS[@]}" >>"$LOG_FILE" 2>"$err_file"
  rc=$?
  set -e
  if [[ "$rc" -ne 0 ]]; then
    cat "$err_file" >> "$LOG_FILE"
  fi
  if [[ "$rc" -eq 3 ]]; then
    partial_warn=1
    log "WARN [$target]: restic backup returned 3 (some source files could not be read; snapshot created)"
  elif [[ "$rc" -ne 0 ]]; then
    bkp_err=$(tail -c 400 "$err_file" | tr '\r\n\t' '   ')
    t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if is_auth_error "$bkp_err"; then
      log "WARN [$target]: auth_expired during backup"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "auth_expired" "$t_start" "$t_end" "$partial_warn" "authentication expired during backup" >> "$RESULTS_TMP"
    else
      log "ERROR [$target]: restic backup failed (rc=$rc): $bkp_err"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "restic backup rc=${rc}: ${bkp_err}" >> "$RESULTS_TMP"
    fi
    rm -f "$err_file"
    return
  fi

  if [[ "$SKIP_PRUNE" -eq 0 ]]; then
    log "[$target] Running restic forget --prune"
    if ! restic -r "$repo" forget --prune --pack-size 32 --keep-daily 14 --keep-weekly 8 --keep-monthly 6 >>"$LOG_FILE" 2>"$err_file"; then
      cat "$err_file" >> "$LOG_FILE"
      prune_err=$(tail -c 300 "$err_file" | tr '\r\n\t' '   ')
      t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      log "ERROR [$target]: restic forget/prune failed: $prune_err"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "failed" "$t_start" "$t_end" "$partial_warn" "restic forget/prune failed: ${prune_err}" >> "$RESULTS_TMP"
      rm -f "$err_file"
      return
    fi
  fi

  t_end=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  log "[$target] Backup succeeded"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$target" "ok" "$t_start" "$t_end" "$partial_warn" "ok" >> "$RESULTS_TMP"
  rm -f "$err_file"
}

for t in "${TARGETS[@]}"; do
  run_target "$t"
done

EXIT_CODE=$(python3 - "$STATUS_FILE" "$RESULTS_TMP" "$STAGE_START" "$STAGE_END" "$SKIP_PRUNE" "${ONLY:-both}" <<'PYEOF'
import datetime as dt
import json
import os
import sys
from pathlib import Path

status_path = Path(sys.argv[1])
results_path = Path(sys.argv[2])
stage_start = sys.argv[3]
stage_end = sys.argv[4]
skip_prune = sys.argv[5] == "1"
scope = sys.argv[6]

existing = {}
if status_path.is_file():
    try:
        existing = json.loads(status_path.read_text(encoding="utf-8"))
    except Exception:
        existing = {}

targets = dict(existing.get("targets") or {})
run_statuses = []

for line in results_path.read_text(encoding="utf-8").splitlines():
    if not line.strip():
        continue
    name, status, started, ended, partial, msg = line.split("\t", 5)
    targets[name] = {
        "status": status,
        "started_at": started,
        "finished_at": ended,
        "partial_read_warning": partial == "1",
        "message": msg[:300],
    }
    run_statuses.append(status)

if any(s in ("failed", "not_configured") for s in run_statuses):
    overall = "failed"
    code = 1
elif any(s == "auth_expired" for s in run_statuses):
    overall = "auth_expired"
    code = 2
else:
    overall = "ok"
    code = 0

manifest_summary = {}
manifest_file = Path("/var/lib/oracle-backup/staging/staging-manifest.json")
if manifest_file.is_file():
    try:
        m = json.loads(manifest_file.read_text(encoding="utf-8"))
        manifest_summary = {
            "sqlite_count": m.get("sqlite_count"),
            "sqlite_all_ok": m.get("sqlite_all_ok"),
            "postgres_bytes": (m.get("postgres") or {}).get("bytes"),
            "redis_files": len((m.get("redis") or {}).get("files") or []),
        }
    except Exception:
        pass

payload = {
    "updated_at": dt.datetime.now(dt.timezone.utc).isoformat(),
    "last_scope": scope,
    "skip_prune": skip_prune,
    "overall_status": overall,
    "stage_started_at": stage_start,
    "stage_finished_at": stage_end,
    "staging": manifest_summary,
    "targets": targets,
}
tmp_path = status_path.with_suffix(".json.tmp")
tmp_path.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
os.chmod(tmp_path, 0o644)
os.replace(tmp_path, status_path)
print(code)
PYEOF
)

log "=== Finished oracle-full-backup (exit=$EXIT_CODE) ==="
if [[ "$EXIT_CODE" -ne 0 && -x /usr/local/sbin/oracle-backup-notify.py ]]; then
  /usr/local/sbin/oracle-backup-notify.py "$STATUS_FILE" >>"$LOG_FILE" 2>&1 || true
fi
exit "$EXIT_CODE"
