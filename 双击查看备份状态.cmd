@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0check_backup_status.ps1"
echo.
pause
