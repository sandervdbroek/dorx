@echo off
rem DORX: DOcker Runner for calculiX. You can drop a deck (.inp) or a folder on this file.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0dorx.ps1" %*
set code=%errorlevel%
echo.
pause
exit /b %code%
