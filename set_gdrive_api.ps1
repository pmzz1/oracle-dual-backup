#Requires -Version 5.1
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Open-EdgeBrowser([string]$Url) {
    $edgePaths = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
    )
    foreach ($ep in $edgePaths) {
        if (Test-Path $ep) {
            [void][System.Diagnostics.Process]::Start($ep, "`"$Url`"")
            return
        }
    }
    Start-Process "microsoft-edge:$Url"
}

Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host "  配置自建 Google Cloud OAuth Client ID (满速不限流)" -ForegroundColor Cyan
Write-Host "=====================================================" -ForegroundColor Cyan
Write-Host "请在 Google Cloud Console 提前完成：" -ForegroundColor Yellow
Write-Host "  1. 启用 Google Drive API" -ForegroundColor White
Write-Host "  2. OAuth 同意屏幕 -> 选择【发布应用 (Production)】(否则令牌7天过期)" -ForegroundColor White
Write-Host "  3. 凭据 -> 创建 OAuth 客户端 ID -> 应用类型选【桌面应用 (Desktop app)】" -ForegroundColor White
Write-Host ""

$clientId = (Read-Host "粘贴 Google Client ID").Trim()
if ([string]::IsNullOrWhiteSpace($clientId)) { Write-Host "Client ID 不能为空" -ForegroundColor Red; exit 1 }

$secSecure = Read-Host "粘贴 Google Client Secret (输入不回显)" -AsSecureString
$bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secSecure)
try {
    $clientSecret = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr).Trim()
} finally {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
}
if ([string]::IsNullOrWhiteSpace($clientSecret)) { Write-Host "Client Secret 不能为空" -ForegroundColor Red; exit 1 }

$stale = Get-NetTCPConnection -LocalPort 53682 -State Listen -ErrorAction SilentlyContinue
if ($stale) {
    foreach ($conn in $stale) {
        $p = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq "ssh") { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
    }
    Start-Sleep -Milliseconds 300
}

Write-Host ""
Write-Host "正在写入自建凭据并用 Microsoft Edge 打开 Google 授权页..." -ForegroundColor Cyan

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = "ssh.exe"
$psi.Arguments = "-o ExitOnForwardFailure=yes -L 53682:127.0.0.1:53682 oracle `"sudo -n /usr/local/sbin/oracle-auth-gdrive.sh --custom-client 2>&1`""
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $false
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi
[void]$proc.Start()

$proc.StandardInput.WriteLine($clientId)
$proc.StandardInput.WriteLine($clientSecret)
$proc.StandardInput.Flush()
$proc.StandardInput.Close()
$clientSecret = ""

$browserOpened = $false
$readTask = $proc.StandardOutput.ReadLineAsync()

while (-not $proc.HasExited -or -not $readTask.IsCompleted) {
    if ($readTask.IsCompleted) {
        $line = $readTask.Result
        if ($null -ne $line) {
            if ($line -match '^GOOGLE_AUTH_URL=(\S+)$') {
                $gUrl = $Matches[1]
                if (-not $browserOpened) {
                    $browserOpened = $true
                    Open-EdgeBrowser -Url $gUrl
                    Write-Host ""
                    Write-Host "  -> 已用 Microsoft Edge 打开授权页，请点【继续/允许】！" -ForegroundColor Green
                    Write-Host "     (若弹出“Google 尚未验证此应用”，点左下角【高级】->【转至...】即可)" -ForegroundColor Yellow
                    Write-Host "     若跳回 127.0.0.1:53682 显示无法访问，复制地址栏整串网址粘贴到这里按回车：" -ForegroundColor DarkGray
                }
            } else {
                Write-Host "  $line"
            }
        }
        if (-not $proc.HasExited) {
            $readTask = $proc.StandardOutput.ReadLineAsync()
        } else {
            break
        }
    }
    if ($browserOpened -and -not $proc.HasExited) {
        try {
            if ([Console]::KeyAvailable) {
                $pasted = [Console]::ReadLine().Trim()
                if ($pasted -match '^http://127\.0\.0\.1:53682(/\S*)$') {
                    $cbPath = $Matches[1]
                    Write-Host "  -> 收到回调地址，正在通过服务器完成令牌交换..." -ForegroundColor Cyan
                    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("http://127.0.0.1:53682$cbPath"))
                    $null = ssh oracle "u=`$(echo '$b64' | base64 -d); curl -sS `"`$u`" >/dev/null"
                }
            }
        } catch {}
    }
    Start-Sleep -Milliseconds 150
}

$rest = $proc.StandardOutput.ReadToEnd()
if ($rest) { Write-Host $rest.TrimEnd() }
$proc.WaitForExit()
if ($proc.ExitCode -ne 0) {
    Write-Host "ERROR: 授权失败 (exit=$($proc.ExitCode))" -ForegroundColor Red
    exit 1
}
Write-Host ""
Write-Host "自建 Google API 绑定成功！现在回聊天窗口告诉我即可续传剩余备份。" -ForegroundColor Green