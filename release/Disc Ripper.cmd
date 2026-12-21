@echo off
rem Disc Ripper - double-click to start it.
rem Each time, this makes (or refreshes) the Disc Ripper shortcut in this folder and in the Start menu,
rem then starts Disc Ripper from it. After the first run you can use the shortcut, the Start menu or
rem a pinned taskbar button instead: they start Disc Ripper without a console window.
rem The execution-policy bypass applies to Disc Ripper's own run only; no Windows settings are changed.
rem If Disc Ripper doesn't open, run   "Disc Ripper.cmd" debug   to start it in this window and see any errors.
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if /i "%~1"=="debug" (
    "%PS%" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0Disc-Ripper.ps1"
    pause
    exit /b
)
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0New-DiscRipperShortcut.ps1" -Launch
if errorlevel 1 pause
