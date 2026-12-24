# Oracle 服务器全量双云加密备份与灾备恢复手册

本目录存放 Oracle ARM64 服务器（`oracle` / `<your-server-ip>`）向 **Google Drive** 与 **iCloud Drive** 执行每日全量加密双备份的本地授权工具与灾备恢复密钥。

## 1. 本地关键文件

- `RESTIC_RECOVERY_KEY.secret`：**灾备恢复主密钥**（与服务器 `/etc/oracle-backup/restic.key` 一致，仅当前 Windows 用户可读）。若服务器彻底损毁，需凭此密钥文件解密 Google 云盘或 iCloud 云盘中的备份仓库，请妥善保留。
- `双击连接双云盘.cmd` / `connect_clouds.ps1`：首次连接 Google Drive 与国区 iCloud Drive 的交互式授权向导（密码与验证码仅通过本机 SSH 直传服务器与官方认证接口，不经过任何第三方）。
- `双击配置自建Google_API.cmd` / `set_gdrive_api.ps1`：为 Google Drive 绑定或更换自建 Google Cloud OAuth Client ID（消除公共凭据限流）。
- `双击续期iCloud.cmd` / `reconnect_icloud.ps1`：约每 30 天 iCloud 网页信任令牌到期时的一键续期脚本（到期当天服务器会自动发邮件提醒）。
- `双击查看备份状态.cmd` / `check_backup_status.ps1`：一键查看服务器最近一次双云备份结果、每日定时任务下次触发时间，以及 Google 云盘与国区 iCloud 云盘的最新快照列表。

## 2. 备份架构与覆盖范围

- **备份引擎**：`restic v0.20.0`（AES-256-CTR + Poly1305 端到端加密、zstd 压缩、`32 MiB` 分包块级去重）+ 官方 `rclone v1.77.0-beta`（原生支持国区云上贵州 `icloud.com.cn` `region = china`）。
- **双云独立容错**：
  - Google Drive 仓库：`gdrive:Oracle-Full-Backup/restic-repo`（长期免维护自动运行）
  - iCloud Drive 仓库：`icloud:Oracle-Full-Backup/restic-repo`（每 30 天令牌到期时仅发邮件提醒，**绝不阻塞 Google Drive 备份**）
- **在线零停机一致性热备（`/usr/local/sbin/oracle-stage-snapshots.py`）**：
  - 全部 14 个运行中 SQLite 数据库（Uptime Kuma、FileCodeBox、Token Rank、AC Hub、3x-ui、dot-box、1Panel 等）均通过 Python `sqlite3` 在线热备并逐个校验 `PRAGMA integrity_check = ok`。
  - `sub2api` PostgreSQL 全库导出（`pg_dumpall` + `zstd`）与 Redis 快照、`token-monitor-portal` 协调快照。
  - 系统软件包清单、systemd 单元、防火墙规则、Docker 拓扑与 loopback 磁盘 UUID。
- **全量目录覆盖（去重压缩后总占用约 `3.94 GiB`）**：
  - `/opt` 全量服务与数据（含 `web-suite` 全站及 1.8GB 车包/1.2GB 语音模型、`token-monitor-hub`、`ac-hub`、`ac-server*`、`sub2api*`、`3x-ui`、`hysteria2`、`dsh`、`muse-box`、`dot-box`、`oci-amd-watcher`、`1panel`）
  - `/home/ubuntu`（含 `zynq7035_linux_build`、`Steam`、`.ssh`）、`/root`
  - `/usr/local/sbin`、`/usr/local/bin` 自定义脚本
  - `/etc/systemd/system`、`/etc/cron*`、`/var/spool/cron/crontabs`、`/etc/ufw`、`/etc/ssh/sshd_config*`、`/etc/sysctl*`、`/etc/fstab`、`/etc/hosts`
- **保留策略与定时调度**：
  - `oracle-backup.timer` 每日 `04:30` 自动执行，保留最近 **14 天日快照 + 8 周周快照 + 6 个月月快照**，并接入 OCI ONS 邮件异常提醒（`/usr/local/sbin/oracle-backup-notify.py`）。

## 3. 常用运维与恢复命令

### 手动触发一次双云全量备份
```bash
ssh oracle "sudo /usr/local/sbin/oracle-full-backup.sh"
```

### 查看最近一次备份状态与快照列表
```bash
ssh oracle "cat /var/lib/oracle-backup/status.json"
ssh oracle "sudo RCLONE_CONFIG=/etc/oracle-backup/rclone.conf RESTIC_PASSWORD_FILE=/etc/oracle-backup/restic.key restic -r rclone:gdrive:Oracle-Full-Backup/restic-repo snapshots"
ssh oracle "sudo RCLONE_CONFIG=/etc/oracle-backup/rclone.conf RESTIC_PASSWORD_FILE=/etc/oracle-backup/restic.key restic -r rclone:icloud:Oracle-Full-Backup/restic-repo snapshots"
```

### 按需恢复单个目录或整机恢复（以 Google Drive 为例，iCloud 仅需将 `gdrive` 换为 `icloud`）
```bash
# 恢复指定路径到 /tmp/restore-test
sudo RCLONE_CONFIG=/etc/oracle-backup/rclone.conf \
     RESTIC_PASSWORD_FILE=/etc/oracle-backup/restic.key \
     restic -r rclone:gdrive:Oracle-Full-Backup/restic-repo \
     restore latest --target /tmp/restore-test --include /opt/web-suite
```
（新机裸机完整恢复步骤详见双云盘 `Oracle-Full-Backup/HOW_TO_RESTORE.txt`。）
