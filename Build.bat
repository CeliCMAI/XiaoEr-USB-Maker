@echo off
rem Double-click to build "XiaoEr USB-Maker.exe"  -  Power by NEKOFLY
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Build.ps1"
echo.
pause
