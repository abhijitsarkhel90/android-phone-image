@echo off
cd /d "%~dp0"
rem Runs under this PC's normal PowerShell execution policy (no Bypass).
powershell.exe -NoProfile -STA -File "%~dp0PhoneImage.ps1"
if errorlevel 1 (
  echo.
  echo PhoneImage could not start. If the message above mentions "execution policy"
  echo or "not digitally signed", your PC's policy blocks unsigned scripts - ask IT.
  pause
)
