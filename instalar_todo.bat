@echo off
title Instalador Todo-en-Uno - Monitor Raspberry Pi
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0instalar_todo.ps1"
echo.
pause
