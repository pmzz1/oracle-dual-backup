#!/opt/oci-amd-watcher/venv/bin/python3
"""Send rate-limited OCI ONS email alert when cloud backup fails or iCloud 30-day token expires."""
import json
import os
import sys
import time
from pathlib import Path

import oci

OCI_CONFIG = "/opt/oci-amd-watcher/config"
TOPIC_FILE = "/opt/oci-amd-watcher/ons_topic_id.txt"
STATE_FILE = Path("/var/lib/oracle-backup/last_alert.json")
COOLDOWN_SEC = 20 * 3600


def main() -> int:
    status_path = Path(sys.argv[1] if len(sys.argv) > 1 else "/var/lib/oracle-backup/status.json")
    if not status_path.is_file() or not os.path.exists(OCI_CONFIG) or not os.path.exists(TOPIC_FILE):
        return 0

    data = json.loads(status_path.read_text(encoding="utf-8"))
    overall = data.get("overall_status", "ok")
    if overall == "ok":
        return 0

    now = time.time()
    if STATE_FILE.is_file():
        try:
            prev = json.loads(STATE_FILE.read_text(encoding="utf-8"))
            if prev.get("overall") == overall and (now - float(prev.get("sent_at", 0))) < COOLDOWN_SEC:
                return 0
        except Exception:
            pass

    targets = data.get("targets") or {}
    lines = [f"备份时间 (UTC): {data.get('updated_at')}", f"总体状态: {overall}", ""]
    for name, info in targets.items():
        lines.append(f"- {name}: {info.get('status')} ({info.get('message')})")

    if overall == "auth_expired":
        title = "[Oracle 备份提醒] iCloud 30天令牌已到期，请双击续期"
        lines.extend([
            "",
            "Google Drive 每日备份不受影响，仍正常执行。",
            "请在电脑上打开 20261223_Oracle全量双备份 文件夹，双击「双击续期iCloud.cmd」输入一次 6 位验证码即可续期 30 天。",
        ])
    else:
        title = "[Oracle 备份异常] 云端全量双备份任务存在失败项"
        lines.extend(["", "请登录服务器检查 /var/log/oracle-backup.log。"])

    topic_id = Path(TOPIC_FILE).read_text(encoding="utf-8").strip()
    if not topic_id:
        return 0

    cfg = oci.config.from_file(OCI_CONFIG, "DEFAULT")
    dp = oci.ons.NotificationDataPlaneClient(cfg)
    dp.publish_message(
        topic_id=topic_id,
        message_details=oci.ons.models.MessageDetails(title=title, body="\n".join(lines)),
    )

    STATE_FILE.write_text(json.dumps({"overall": overall, "sent_at": now}), encoding="utf-8")
    os.chmod(STATE_FILE, 0o600)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as exc:
        print(f"WARN: ONS notify skipped: {exc}", file=sys.stderr)
        raise SystemExit(0)
