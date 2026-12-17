@echo off
setlocal DisableDelayedExpansion
where.exe pwsh.exe >nul 2>nul
if errorlevel 1 (
  echo Install PowerShell 7.6 or newer, then open a new terminal. 1>&2
  exit /b 1
)
rem Pass JSON -Options with doubled quotes in cmd.exe, e.g. -Options "{""Analyzer"":false}", to avoid cmd metacharacter splitting.
pwsh.exe -NoLogo -NoProfile -File "%~dp0pwsh-harness.ps1" %*
exit /b %errorlevel%
