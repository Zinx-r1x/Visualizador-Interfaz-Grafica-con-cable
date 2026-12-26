@echo off
title Conectar Monitor Raspberry Pi (Windows Nativo)
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Conectar_Monitor_Pi.ps1"
if %ERRORLEVEL% NEQ 0 pause
