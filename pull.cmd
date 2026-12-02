@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Pull-EpFiles.ps1"
set "pull_exit_code=%ERRORLEVEL%"
echo.
if not "%pull_exit_code%"=="0" echo Pull stopped safely. Exit code: %pull_exit_code%
if "%pull_exit_code%"=="1" choice /c YN /n /m "Repair this PC now? Files that differ from GitHub are copied to _backup first. [Y/N] "
if "%pull_exit_code%"=="1" if not errorlevel 2 powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Repair-EpFiles.ps1" -Yes
pause
exit /b %pull_exit_code%
