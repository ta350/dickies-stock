@echo off
rem PDFgear startup diagnostics - run as current user (no admin, limited diagnostics)
setlocal
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0PDFgear_StartupDiag.ps1" %*
echo.
pause
