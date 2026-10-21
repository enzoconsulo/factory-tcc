@echo off
REM Double-click launcher: runs start.ps1 without tripping over PowerShell's execution policy,
REM which blocks .ps1 files by default on many machines.
REM chcp 65001 = UTF-8, otherwise accented characters from the server come out garbled.
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0start.ps1" %*
if errorlevel 1 (
  echo.
  echo The factory exited with an error. This window stays open so you can read the message above.
  pause
)
