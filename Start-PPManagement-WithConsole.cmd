@echo off
rem Same as Start-PPManagement.cmd but keeps the console visible (useful for troubleshooting).
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Start-PPManagement.ps1" %*
pause
