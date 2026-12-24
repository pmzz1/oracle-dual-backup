#Requires -Version 5.1
$ErrorActionPreference = "Stop"

Write-Host "=== iCloud Drive 信任令牌续期 (约每 30 天) ===" -ForegroundColor Cyan
Write-Host "请确认 iPhone 上: 设置 -> Apple 账户 -> iCloud -> 在网页上访问 iCloud 数据 = 开启" -ForegroundColor Yellow
Write-Host ""
ssh -t oracle "sudo rclone --config /etc/oracle-backup/rclone.conf config reconnect icloud:; sudo rclone --config /etc/oracle-backup/rclone.conf lsd icloud:"
if ($LASTEXITCODE -eq 0) {
    Write-Host ""
    Write-Host "iCloud Drive 续期成功！" -ForegroundColor Green
} else {
    Write-Host ""
    Write-Host "ERROR: iCloud Drive 续期失败，请检查密码、2FA 验证码或网页访问开关。" -ForegroundColor Red
    exit 1
}
