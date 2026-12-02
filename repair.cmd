@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Repair-EpFiles.ps1" %*
set "repair_exit_code=%ERRORLEVEL%"
echo.
if not "%repair_exit_code%"=="0" echo Repair stopped. Exit code: %repair_exit_code%
pause
exit /b %repair_exit_code%
