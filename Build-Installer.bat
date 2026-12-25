@echo off
rem Double-click to build the installer (Setup.exe + .msi) into the dist folder  -  Power by NEKOFLY
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Build-Installer.ps1" %*
echo.
pause
