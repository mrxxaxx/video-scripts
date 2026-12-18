@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0tune.ps1" %*
echo.
pause
