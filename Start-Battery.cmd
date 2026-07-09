@echo off
set SCRIPT=%~dp0ClaudeCodexBattery.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%SCRIPT%"
