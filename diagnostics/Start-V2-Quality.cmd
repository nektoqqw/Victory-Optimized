@echo off
setlocal
powershell.exe -NoLogo -NoProfile -File "%~dp0Run-Profile.ps1" -Profile V2Quality
pause
