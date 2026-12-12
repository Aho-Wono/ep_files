@echo off
setlocal
cd /d "%~dp0"
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\Publish-EpFiles.ps1"
set "push_exit_code=%ERRORLEVEL%"
echo.
if not "%push_exit_code%"=="0" echo Push stopped safely. Exit code: %push_exit_code%
rem On success the window closes by itself; on failure it stays open so the message can be read.
if "%push_exit_code%"=="0" echo This window closes in 3 seconds.
if "%push_exit_code%"=="0" timeout /t 3 >nul 2>&1
if not "%push_exit_code%"=="0" pause
exit /b %push_exit_code%
