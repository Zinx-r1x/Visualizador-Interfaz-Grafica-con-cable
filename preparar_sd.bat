@echo off
title Preparar MicroSD Raspberry Pi 4 (Sin Python)
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0preparar_sd.ps1"
echo.
pause
