@echo off
title PiScreen Studio - Monitor para Raspberry Pi
cd /d "%~dp0"
echo ========================================================
echo         Iniciando PiScreen Studio para Windows          
echo ========================================================
python main.py
if %ERRORLEVEL% NEQ 0 (
    echo.
    echo [!] Hubo un error al ejecutar la aplicacion.
    echo Asegurate de tener instalados los paquetes requeridos:
    echo pip install -r requirements.txt
    pause
)
