@echo off
setlocal EnableExtensions
cd /d "%~dp0"
title Minecraft 26.1.2 + OptiFine

set "LAUNCHER=%~dp0McLauncher.ps1"

if not exist "%LAUNCHER%" (
    echo [ERROR] McLauncher.ps1 not found next to this .bat
    echo.
    pause
    exit /b 1
)

where pwsh.exe >nul 2>&1
if not errorlevel 1 (
    pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%LAUNCHER%" %*
) else (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%LAUNCHER%" %*
)

set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
    echo.
    echo [ERROR] launcher exited with code %RC%
    echo [HINT ] log: %~dp0logs\launcher-*.log
    echo.
    pause
)

exit /b %RC%
