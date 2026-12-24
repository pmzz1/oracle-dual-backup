#!/usr/bin/env bash
set -euo pipefail
umask 077

RCLONE_CONF="/etc/oracle-backup/rclone.conf"
RECREATE=0

if [[ "${1:-}" == "--recreate" ]]; then
  RECREATE=1
fi

if [[ "$EUID" -ne 0 ]]; then
  echo "ERROR: please run with sudo" >&2
  exit 1
fi

mkdir -p /etc/oracle-backup
touch "$RCLONE_CONF"
chown root:root "$RCLONE_CONF"
chmod 0600 "$RCLONE_CONF"

echo "已切换为国区 iCloud (云上贵州 icloud.com.cn / region=china) 模式！"
echo "继续前请确认 iPhone 上已开启："
echo "  设置 -> Apple 账户 -> iCloud -> 在网页上访问 iCloud 数据 = 开启"
echo ""

NEED_CREATE=0
if [[ "$RECREATE" -eq 1 ]]; then
  NEED_CREATE=1
elif ! rclone --config "$RCLONE_CONF" listremotes 2>/dev/null | grep -Fxq "icloud:"; then
  NEED_CREATE=1
elif ! grep -Fq "region = china" "$RCLONE_CONF" 2>/dev/null; then
  NEED_CREATE=1
fi

if [[ "$NEED_CREATE" -eq 1 ]]; then
  read -rp "国区 Apple ID (邮箱或手机号): " APPLE_ID
  if [[ -z "$APPLE_ID" ]]; then
    echo "ERROR: Apple ID cannot be empty" >&2
    exit 1
  fi
  read -rsp "Apple ID 主密码 (输入不回显): " APPLE_PW
  echo ""
  if [[ -z "$APPLE_PW" ]]; then
    echo "ERROR: password cannot be empty" >&2
    exit 1
  fi

  OBSCURED_PW=$(printf '%s\n' "$APPLE_PW" | rclone obscure -)
  unset APPLE_PW

  python3 - "$RCLONE_CONF" "$APPLE_ID" "$OBSCURED_PW" <<'PYEOF'
import configparser
import os
import sys
from pathlib import Path

conf_path = Path(sys.argv[1])
apple_id = sys.argv[2]
obscured_pw = sys.argv[3]

cp = configparser.RawConfigParser()
cp.optionxform = str
if conf_path.is_file() and conf_path.stat().st_size > 0:
    cp.read(conf_path, encoding="utf-8")

cp["icloud"] = {
    "type": "iclouddrive",
    "service": "drive",
    "region": "china",
    "apple_id": apple_id,
    "password": obscured_pw,
}

tmp = conf_path.with_suffix(".conf.tmp")
with tmp.open("w", encoding="utf-8") as fh:
    cp.write(fh)
os.chmod(tmp, 0o600)
os.replace(tmp, conf_path)
PYEOF
  unset OBSCURED_PW
  chown root:root "$RCLONE_CONF"
  chmod 0600 "$RCLONE_CONF"
  echo "已保存国区 [icloud] (region=china) 配置。"
fi

echo ""
echo "正在连接国区 iCloud (icloud.com.cn) 触发双重认证..."
rclone --config "$RCLONE_CONF" config reconnect icloud:

chown root:root "$RCLONE_CONF"
chmod 0600 "$RCLONE_CONF"

echo ""
echo "正在验证国区 iCloud 云盘目录读取..."
rclone --config "$RCLONE_CONF" lsd icloud:
echo "国区 iCloud 云盘授权成功！"
