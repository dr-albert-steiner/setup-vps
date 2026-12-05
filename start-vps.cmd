@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-vps.ps1"
set "vps_exit=%ERRORLEVEL%"
echo.
pause
exit /b %vps_exit%
