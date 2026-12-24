#Requires -Version 5.1
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Open-AuthBrowser([string]$Url) {
    $edgePaths = @(
        "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe",
        "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
        "$env:LOCALAPPDATA\Microsoft\Edge\Application\msedge.exe"
    )
    foreach ($ep in $edgePaths) {
        if (Test-Path $ep) {
            [void][System.Diagnostics.Process]::Start($ep, "`"$Url`"")
            return "Microsoft Edge"
        }
    }
    Start-Process "microsoft-edge:$Url"
    return "Microsoft Edge"
}

Write-Host "==============================================" -ForegroundColor Cyan
Write-Host "   Oracle 全量双备份 - 云端一键连接向导" -ForegroundColor Cyan
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host ""

# Step 1: Google Drive (Opens Chrome directly to accounts.google.com + auto tunnel + paste fallback)
Write-Host "[1/3] 检查 Google 云盘 (gdrive:) 授权状态..." -ForegroundColor Yellow
$null = ssh oracle "sudo -n rclone --config /etc/oracle-backup/rclone.conf about gdrive: >/dev/null 2>&1"
if ($LASTEXITCODE -eq 0) {
    Write-Host "  -> Google 云盘已授权且连接正常！" -ForegroundColor Green
} else {
    $stale = Get-NetTCPConnection -LocalPort 53682 -State Listen -ErrorAction SilentlyContinue
    if ($stale) {
        foreach ($conn in $stale) {
            $p = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
            if ($p -and $p.ProcessName -eq "ssh") {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
            }
        }
        Start-Sleep -Milliseconds 300
    }

    Write-Host "  -> 正在启动授权服务并直接用 Chrome 打开 Google 登录授权页..." -ForegroundColor Cyan

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
    $psi.Arguments = "-o ExitOnForwardFailure=yes -L 53682:127.0.0.1:53682 oracle `"sudo -n /usr/local/sbin/oracle-auth-gdrive.sh --recreate 2>&1`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $false
    $psi.CreateNoWindow = $false
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()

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
                        $bName = Open-AuthBrowser -Url $gUrl
                        Write-Host ""
                        Write-Host "  -> 已用 $bName 直接打开 Google 官方授权页，请在网页中点击【允许/Continue】！" -ForegroundColor Green
                        Write-Host ""
                        Write-Host "  [兜底提示] 若点完允许后自动跳回成功则无需操作；" -ForegroundColor Yellow
                        Write-Host "             若浏览器插件代理拦截了 127.0.0.1 导致显示「无法访问此网站」，" -ForegroundColor Yellow
                        Write-Host "             直接把浏览器地址栏里 http://127.0.0.1:53682/?... 整串网址复制粘贴到这里按回车即可：" -ForegroundColor Yellow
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
                        Write-Host "  -> 收到回调地址，正在通过服务器直接完成令牌交换..." -ForegroundColor Cyan
                        $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("http://127.0.0.1:53682$cbPath"))
                        $null = ssh oracle "u=`$(echo '$b64' | base64 -d); curl -sS `"`$u`" >/dev/null"
                    } elseif ($pasted.Length -gt 0) {
                        Write-Host "  -> 粘贴的地址不是 http://127.0.0.1:53682/... 开头，请复制回调后的完整地址栏网址。" -ForegroundColor Red
                    }
                }
            } catch {}
        }
        Start-Sleep -Milliseconds 150
    }

    $rest = $proc.StandardOutput.ReadToEnd(); if ($rest) { Write-Host $rest.TrimEnd() }; $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        Write-Host ""
        Write-Host "ERROR: Google 云盘授权未完成 (exit=$($proc.ExitCode))，请重新双击运行。" -ForegroundColor Red
        exit 1
    }
    Write-Host "  -> Google 云盘授权成功！" -ForegroundColor Green
}

Write-Host ""
# Step 2: iCloud Drive
Write-Host "[2/3] 检查 iCloud 云盘 (icloud:) 授权状态..." -ForegroundColor Yellow
$null = ssh oracle "sudo -n rclone --config /etc/oracle-backup/rclone.conf lsd icloud: >/dev/null 2>&1"
if ($LASTEXITCODE -eq 0) {
    Write-Host "  -> iCloud 云盘已授权且连接正常！" -ForegroundColor Green
} else {
    Write-Host "  -> Apple iCloud 无网页 OAuth 跳转，请直接在本窗口输入 Apple ID、主密码与手机 6 位验证码：" -ForegroundColor Cyan
    Write-Host "     (请先确认 iPhone: 设置 -> Apple 账户 -> iCloud -> 在网页上访问 iCloud 数据 = 开启)" -ForegroundColor White
    Write-Host ""
    ssh -t oracle "sudo /usr/local/sbin/oracle-auth-icloud.sh"
    if ($LASTEXITCODE -ne 0) {
        Write-Host ""
        Write-Host "ERROR: iCloud 云盘授权未完成，请检查网页访问开关或密码后重新双击运行。" -ForegroundColor Red
        exit 1
    }
    Write-Host "  -> iCloud 云盘授权成功！" -ForegroundColor Green
}

Write-Host ""
# Step 3: Verification Summary
Write-Host "[3/3] 双云盘连通性最终校验..." -ForegroundColor Yellow
Write-Host "--- Google 云盘空间 ---" -ForegroundColor Cyan
ssh oracle "sudo -n rclone --config /etc/oracle-backup/rclone.conf about gdrive:"
Write-Host "--- iCloud 云盘根目录 ---" -ForegroundColor Cyan
ssh oracle "sudo -n rclone --config /etc/oracle-backup/rclone.conf lsd icloud:"

Write-Host ""
Write-Host "======================================================" -ForegroundColor Green
Write-Host " 双云盘全部连接成功！现在回聊天窗口说一声即可开始备份" -ForegroundColor Green
Write-Host "======================================================" -ForegroundColor Green