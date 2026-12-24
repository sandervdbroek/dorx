@echo off
rem DORX in a window. You can drop a deck (.inp) or a folder on this file.
rem Everything is on one line, because an update can replace this file while it runs.
start "DORX" /min powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0dorx-window.ps1" %* & exit /b
