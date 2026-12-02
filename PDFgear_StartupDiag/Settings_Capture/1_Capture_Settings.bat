@echo off
rem PDFgear settings location capture (read-only). Run as the user who uses PDFgear. No admin needed.
setlocal
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0PDFgear_SettingsCapture.ps1"
echo.
pause
