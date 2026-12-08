@echo off
rem Starts Power Platform Management (WPF) in Windows PowerShell 5.1, STA, without changing the machine execution policy.
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0Start-PPManagement.ps1" %*
