@echo off
setlocal
set "SCRIPT=%~dp0MassWipe-GUI.ps1"

if not exist "%SCRIPT%" (
    echo MassWipe-GUI.ps1 was not found beside this launcher.
    pause
    exit /b 1
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell.exe -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File ""%SCRIPT%""'"
exit /b %ERRORLEVEL%
