@echo off
rem Run XiaoEr USB-Maker without building the exe (asks for admin rights)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0XiaoErUSBMaker.ps1"
