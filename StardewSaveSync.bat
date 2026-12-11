@echo off
setlocal
title Stardew Save Sync
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0StardewSaveSync.ps1" %*
set "EXITCODE=%ERRORLEVEL%"
echo.
if not "%EXITCODE%"=="0" echo Sync ended with an error (code %EXITCODE%). See the messages above and the log in %%LOCALAPPDATA%%\StardewSaveSync.
pause
exit /b %EXITCODE%
