@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Setup-EpAutoPull.ps1" %*
set "setup_exit_code=%ERRORLEVEL%"
echo.
pause
exit /b %setup_exit_code%
