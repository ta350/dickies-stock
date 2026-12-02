@echo off
rem For Group Policy computer startup script (runs as SYSTEM, no prompts)
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0PDFgear_S7_Fix.ps1" -Mode Apply
exit /b 0
