@echo off
rem DORX: DOcker Runner for calculiX. You can drop a deck (.inp) or a folder on this file.
rem Everything is on one line, because an update can replace this file while it runs.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0dorx.ps1" %* & echo. & pause & exit /b
