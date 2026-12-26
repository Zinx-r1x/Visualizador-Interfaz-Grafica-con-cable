# instalar_todo.ps1 - Instalador Maestro Completo (PC + Raspberry Pi 3 / 4 / 5)
# Instala automaticamente Python + dependencias en el PC si faltan,
# crea accesos directos en el Escritorio y configura la microSD con todo listo.

$ErrorActionPreference = "Continue"
$RootDir = $PSScriptRoot

function Test-RealPython {
    try {
        $cmd = Get-Command python -ErrorAction SilentlyContinue
        if (-not $cmd) { return $false }
        if ($cmd.Source -like "*WindowsApps*") { return $false }
        $ver = & python --version 2>&1
        return ($LASTEXITCODE -eq 0 -and $ver -match "Python 3\.")
    } catch {
        return $false
    }
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "   Instalador Todo-en-Uno: Monitor de Laptop para RasPi     " -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# 1. Verificar e instalar Python automaticamente si falta en el PC
if (-not (Test-RealPython)) {
    Write-Host "[*] Python 3 no esta instalado en este PC. Instalando automaticamente..." -ForegroundColor Yellow

    $installed = $false
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        Write-Host "[*] Instalando Python 3.12 mediante winget..." -ForegroundColor Cyan
        & winget install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements --silent
        if ($LASTEXITCODE -eq 0) { $installed = $true }
    }

    if (-not $installed) {
        $pyUrl = "https://www.python.org/ftp/python/3.12.8/python-3.12.8-amd64.exe"
        $pyInstaller = Join-Path $env:TEMP "python-3.12.8-amd64.exe"
        Write-Host "[*] Descargando instalador oficial de Python 3.12 desde python.org..." -ForegroundColor Cyan
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $pyUrl -OutFile $pyInstaller -UseBasicParsing
            Write-Host "[*] Instalando Python 3.12 silenciosamente (esto tarda ~30-60 seg)..." -ForegroundColor Cyan
            $proc = Start-Process -FilePath $pyInstaller -ArgumentList "/quiet InstallAllUsers=0 PrependPath=1 Include_pip=1 Include_test=0" -Wait -PassThru
            if ($proc.ExitCode -eq 0) {
                $installed = $true
            } else {
                Write-Host "[!] El instalador de Python termino con codigo $($proc.ExitCode)." -ForegroundColor Red
            }
            Remove-Item $pyInstaller -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Host "[!] Error descargando o instalando Python: $_" -ForegroundColor Red
        }
    }

    # Refrescar PATH en la sesion actual
    $env:PATH = [Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [Environment]::GetEnvironmentVariable("Path", "User")
    if (-not (Test-RealPython)) {
        $fallbackPy = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312"
        if (Test-Path (Join-Path $fallbackPy "python.exe")) {
            $env:PATH = "$fallbackPy;$fallbackPy\Scripts;$env:PATH"
        }
    }
}

# 2. Instalar dependencias Python de PiScreen Studio
if (Test-RealPython) {
    Write-Host "[OK] Python detectado: $(& python --version)" -ForegroundColor Green
    Write-Host "[*] Instalando librerias necesarias en el PC (requirements.txt)..." -ForegroundColor Cyan
    & python -m pip install --upgrade pip --quiet
    & python -m pip install -r (Join-Path $RootDir "requirements.txt")
    if ($LASTEXITCODE -eq 0) {
        Write-Host "[OK] Todas las librerias de Python quedaron instaladas." -ForegroundColor Green
    } else {
        Write-Host "[!] Hubo un problema instalando algunas librerias de requirements.txt." -ForegroundColor Yellow
    }
} else {
    Write-Host "[!] No se pudo verificar Python en esta sesion. El acceso directo RDP nativo seguira funcionando sin Python." -ForegroundColor Yellow
}

# 3. Crear accesos directos en el Escritorio del PC
Write-Host ""
$desktop = [Environment]::GetFolderPath("Desktop")
try {
    $shell = New-Object -ComObject WScript.Shell

    $sc1 = $shell.CreateShortcut((Join-Path $desktop "Monitor Raspberry Pi.lnk"))
    $sc1.TargetPath = Join-Path $RootDir "Conectar_Monitor_Pi.bat"
    $sc1.WorkingDirectory = $RootDir
    $sc1.Description = "Conectar pantalla de laptop como monitor de Raspberry Pi (RDP Fullscreen)"
    $sc1.Save()

    $sc2 = $shell.CreateShortcut((Join-Path $desktop "PiScreen Studio.lnk"))
    $sc2.TargetPath = Join-Path $RootDir "run.bat"
    $sc2.WorkingDirectory = $RootDir
    $sc2.Description = "Abrir PiScreen Studio (Monitor KVM, capturas y grabacion MP4)"
    $sc2.Save()

    Write-Host "[OK] Accesos directos creados en tu Escritorio: 'Monitor Raspberry Pi' y 'PiScreen Studio'." -ForegroundColor Green
} catch {
    Write-Host "[!] No se pudieron crear los accesos directos: $_" -ForegroundColor Yellow
}

# 4. Configurar Wi-Fi opcional (muy util para Raspberry Pi 3 sin cable Ethernet)
Write-Host ""
Write-Host "--- Configuracion de la tarjeta MicroSD de la Raspberry Pi ---" -ForegroundColor Cyan
$wifiResp = Read-Host "Deseas preconfigurar una red Wi-Fi en la SD (recomendado para Pi 3)? (s/N)"
$ssid = ""
$pass = ""
if ($wifiResp -match "^[sS]") {
    $ssid = Read-Host "Nombre de la red Wi-Fi (SSID)"
    $pass = Read-Host "Contrasena del Wi-Fi"
}

# 5. Preparar microSD si esta insertada (o esperar a que el usuario la inserte)
while ($true) {
    $found = $false
    foreach ($letter in [char[]]([char]'D'..[char]'Z')) {
        if ((Test-Path "${letter}:\config.txt") -or (Test-Path "${letter}:\firmware\config.txt")) {
            $found = $true
            break
        }
    }

    if ($found) {
        & (Join-Path $RootDir "preparar_sd.ps1") -WifiSSID $ssid -WifiPass $pass
        break
    } else {
        Write-Host ""
        Write-Host "[!] No se detecto ninguna tarjeta microSD insertada." -ForegroundColor Yellow
        $retry = Read-Host "Inserta la microSD en tu PC y presiona ENTER para prepararla (o escribe 'salir' para omitir)"
        if ($retry -eq "salir") {
            Write-Host "[i] Preparacion de SD omitida. Puedes ejecutar 'preparar_sd.bat' cuando la insertes." -ForegroundColor Gray
            break
        }
    }
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Green
Write-Host "  INSTALACION COMPLETA (PC + RASPBERRY PI)                  " -ForegroundColor Green
Write-Host "============================================================" -ForegroundColor Green
Write-Host "1. Inserta la microSD en tu Raspberry Pi (3, 4 o 5) y enciendela con internet."
Write-Host "2. Espera ~2 minutos en el primer arranque (instalara xrdp, VNC y pi_streamer solos)."
Write-Host "3. Abre 'Monitor Raspberry Pi' o 'PiScreen Studio' desde tu Escritorio."
Write-Host "   Usuario: pi  |  Contrasena: pi"
