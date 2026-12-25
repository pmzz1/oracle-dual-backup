#Requires -Version 5.1
$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "   Oracle 全量双备份 - 实时状态与快照巡检" -ForegroundColor Cyan
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

Write-Host "[1/4] 最近一次备份状态 (status.json):" -ForegroundColor Yellow
ssh oracle "cat /var/lib/oracle-backup/status.json 2>/dev/null || echo '尚无 status.json 记录'"

Write-Host ""
Write-Host "[2/4] 每日自动定时任务状态 (oracle-backup.timer):" -ForegroundColor Yellow
ssh oracle "systemctl list-timers oracle-backup.timer --no-pager"

Write-Host ""
Write-Host "[3/4] Google 云盘 (gdrive:Oracle-Full-Backup) 最新快照:" -ForegroundColor Yellow
ssh oracle "sudo -n RCLONE_CONFIG=/etc/oracle-backup/rclone.conf RESTIC_PASSWORD_FILE=/etc/oracle-backup/restic.key restic -r rclone:gdrive:Oracle-Full-Backup/restic-repo snapshots --no-lock --latest 5 2>&1"

Write-Host ""
Write-Host "[4/4] 国区 iCloud 云盘 (icloud:Oracle-Full-Backup) 最新快照:" -ForegroundColor Yellow
ssh oracle "sudo -n RCLONE_CONFIG=/etc/oracle-backup/rclone.conf RESTIC_PASSWORD_FILE=/etc/oracle-backup/restic.key restic -r rclone:icloud:Oracle-Full-Backup/restic-repo snapshots --no-lock --latest 5 2>&1"