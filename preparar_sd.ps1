# preparar_sd.ps1 - Configurador Plug & Play Blindado contra Error 1392 (Local Offline / Red)
param(
    [ValidateSet("Pi3", "Pi4_5")]
    [string]$BoardType = "Pi4_5",
    [ValidateSet("Ethernet", "AP", "USB")]
    [string]$ConnectMode = "USB",
    [ValidateSet("Local", "Online")]
    [string]$InstallMode = "Online",
    [string]$PiUser = "pi",
    [string]$PiPass = "pi",
    [string]$ApSsid = "",
    [string]$ApPass = "",
    [string]$WifiCountry = "",
    [string]$OfflineDebsDir = "",
    [string]$LogFile = ""
)

$ErrorActionPreference = "Stop"
Set-Location $env:TEMP

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Write-PrepLog([string]$msg) {
    if (-not $LogFile) { return }
    try {
        $dir = Split-Path -Parent $LogFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [System.IO.File]::AppendAllText($LogFile, ("[{0}] [SD] {1}`r`n" -f (Get-Date -Format 'HH:mm:ss'), $msg), $utf8NoBom)
    } catch {}
}

function Write-BytesDirect {
    param([string]$Path, [byte[]]$Bytes)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream(
            $Path,
            [System.IO.FileMode]::Create,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::None,
            4096,
            [System.IO.FileOptions]::WriteThrough
        )
        if ($Bytes -and $Bytes.Length -gt 0) {
            $fs.Write($Bytes, 0, $Bytes.Length)
        }
        $fs.Flush($true)
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Write-FileDirect {
    param([string]$Path, [string]$Content)
    Write-BytesDirect -Path $Path -Bytes ($utf8NoBom.GetBytes($Content))
}

function Test-BytesReadback {
    param([string]$Path, [byte[]]$ExpectedBytes, [switch]$AllowEmpty)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "El archivo '$Path' no existe tras escribir."
    }
    $actualBytes = $null
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream(
            $Path,
            [System.IO.FileMode]::Open,
            [System.IO.FileAccess]::Read,
            [System.IO.FileShare]::ReadWrite
        )
        if (-not $AllowEmpty -and $fs.Length -eq 0) {
            throw "El archivo '$Path' quedo con 0 bytes."
        }
        $actualBytes = New-Object byte[] $fs.Length
        $offset = 0
        while ($offset -lt $actualBytes.Length) {
            $read = $fs.Read($actualBytes, $offset, $actualBytes.Length - $offset)
            if ($read -le 0) { break }
            $offset += $read
        }
    } finally {
        if ($fs) { $fs.Dispose() }
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $h1 = [BitConverter]::ToString($sha.ComputeHash($ExpectedBytes))
        $h2 = [BitConverter]::ToString($sha.ComputeHash($actualBytes))
    } finally {
        $sha.Dispose()
    }
    if ($h1 -ne $h2) {
        throw "Verificacion SHA-256 fallida al releer '$Path' desde la microSD."
    }
}

function Test-FileReadback {
    param([string]$Path, [string]$ExpectedContent, [switch]$AllowEmpty)
    Test-BytesReadback -Path $Path -ExpectedBytes ($utf8NoBom.GetBytes($ExpectedContent)) -AllowEmpty:$AllowEmpty
}

function Get-RecentDiskErrors {
    param([datetime]$Since, [int]$DiskNumber = -1)
    try {
        $events = Get-WinEvent -FilterHashtable @{
            LogName   = 'System'
            StartTime = $Since
            Level     = 1, 2, 3
        } -ErrorAction SilentlyContinue | Where-Object {
            $_.ProviderName -in @('disk', 'USBSTOR', 'partmgr', 'fastfat', 'exfat') -and
            $_.Id -in @(7, 11, 51, 55, 140, 153, 157) -and
            ($DiskNumber -lt 0 -or $_.Message -notmatch 'Harddisk\d+' -or $_.Message -match "Harddisk$DiskNumber\b")
        }
        return @($events)
    } catch {
        return @()
    }
}

function Find-BootVolume {
    $bootDir = $null
    $bootLetter = $null
    $diskNumber = -1
    $unreadable = @()
    $blankDisks = @()

    foreach ($letter in [char[]]([char]'D'..[char]'Z')) {
        $root = "${letter}:\"
        $hasAccessError = $false
        if (Test-Path "$root" -ErrorAction SilentlyContinue) {
            try {
                Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop | Out-Null
            } catch {
                $hasAccessError = $true
            }
            if (-not $hasAccessError) {
                if ((Test-Path "$root\config.txt" -ErrorAction SilentlyContinue) -and (Test-Path "$root\cmdline.txt" -ErrorAction SilentlyContinue)) {
                    $bootDir = $root.TrimEnd('\'); $bootLetter = "$letter"; break
                }
                if ((Test-Path "$root\firmware\config.txt" -ErrorAction SilentlyContinue) -and (Test-Path "$root\firmware\cmdline.txt" -ErrorAction SilentlyContinue)) {
                    $bootDir = "$root\firmware"; $bootLetter = "$letter"; break
                }
            }
        }
        $vol = Get-Volume -DriveLetter $letter -ErrorAction SilentlyContinue
        if ($vol -and $vol.DriveType -eq 'Removable') {
            $part = Get-Partition -DriveLetter $letter -ErrorAction SilentlyContinue | Select-Object -First 1
            $partDisk = if ($part) { Get-Disk -Number $part.DiskNumber -ErrorAction SilentlyContinue } else { $null }
            if ($hasAccessError -or (($partDisk -and $partDisk.Size -gt 0) -and (-not $vol.FileSystem -or $vol.Size -eq 0))) {
                $unreadable += [PSCustomObject]@{
                    Letter     = "$letter"
                    DiskNumber = if ($part) { $part.DiskNumber } else { -1 }
                }
            }
        }
    }

    if ($bootLetter) {
        try {
            $p = Get-Partition -DriveLetter $bootLetter -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($p) { $diskNumber = $p.DiskNumber }
        } catch {}
    } else {
        $remDisks = Get-Disk -ErrorAction SilentlyContinue | Where-Object { $_.BusType -in @('USB', 'SD', 'MMC') -and $_.Size -gt 0 }
        foreach ($d in $remDisks) {
            $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue)
            if ($parts.Count -eq 0) {
                $blankDisks += $d
            } elseif ($unreadable.Count -eq 0) {
                $fatPart = $parts | Where-Object { $_.Type -match 'FAT' -or $_.PartitionNumber -eq 1 } | Select-Object -First 1
                if ($fatPart -and $fatPart.DriveLetter -match '^[D-Z]$') {
                    $fv = Get-Volume -DriveLetter $fatPart.DriveLetter -ErrorAction SilentlyContinue
                    if (-not $fv -or -not $fv.FileSystem -or $fv.Size -eq 0) {
                        $unreadable += [PSCustomObject]@{ Letter = "$($fatPart.DriveLetter)"; DiskNumber = $d.Number }
                    }
                }
            }
        }
    }

    return @{
        BootDir    = $bootDir
        Letter     = $bootLetter
        DiskNumber = $diskNumber
        Unreadable = $unreadable
        BlankDisks = $blankDisks
    }
}

function Invoke-FatAutoRepair {
    param([string]$DriveLetter)
    $logFile = Join-Path $env:TEMP "pi_chkdsk_$DriveLetter.log"
    Remove-Item $logFile -Force -ErrorAction SilentlyContinue
    $yesChar = if ([System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName -eq 'es') { 'S' } else { 'Y' }
    Write-Host "[*] Intentando reparacion automatica FAT32 en ${DriveLetter}: (acepta el permiso de Administrador)..." -ForegroundColor Cyan
    try {
        $cmdLine = "/c echo $yesChar| chkdsk ${DriveLetter}: /f /x > `"$logFile`" 2>&1"
        $proc = Start-Process -FilePath "cmd.exe" -ArgumentList $cmdLine -Verb RunAs -Wait -PassThru -WindowStyle Hidden
        if (Test-Path $logFile) {
            $out = Get-Content $logFile -Raw -ErrorAction SilentlyContinue
            if ($out) {
                $preview = ($out -split "`r?`n" | Where-Object { $_.Trim() -ne "" } | Select-Object -First 6) -join "`n    "
                Write-Host "    $preview" -ForegroundColor Gray
            }
        }
        return ($null -ne $proc)
    } catch {
        Write-Host "[!] No se pudo ejecutar chkdsk elevado en ${DriveLetter}:: $($_.Exception.Message)" -ForegroundColor Yellow
        return $false
    } finally {
        Remove-Item $logFile -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-PnpEjectType {
    if (-not ('PnpEjectHelper' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class PnpEjectHelper {
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern uint CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);

    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    public static extern uint CM_Request_Device_EjectW(uint dnDevInst, out int pVetoType, StringBuilder pszVetoName, int ulNameLength, uint ulFlags);
}
"@
    }
}

function Invoke-SafeEjectSd {
    param([string]$DriveLetter, [int]$DiskNumber)
    Set-Location $env:TEMP
    try { Write-VolumeCache -DriveLetter ([char]$DriveLetter[0]) -ErrorAction SilentlyContinue } catch {}

    $vetoInfo = ""
    if ($DiskNumber -ge 0) {
        try {
            Ensure-PnpEjectType
            $diskCim = Get-CimInstance Win32_DiskDrive -Filter "Index=$DiskNumber" -ErrorAction SilentlyContinue
            $diskObj = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
            if ($diskCim -and $diskCim.PNPDeviceID) {
                $targetNodeId = $diskCim.PNPDeviceID
                if ($diskObj -and $diskObj.BusType -eq 'USB') {
                    $parentData = (Get-PnpDeviceProperty -InstanceId $diskCim.PNPDeviceID -KeyName 'DEVPKEY_Device_Parent' -ErrorAction SilentlyContinue).Data
                    if ($parentData -and $parentData -like 'USB\*') {
                        $targetNodeId = $parentData
                    }
                }
                $devInst = [uint32]0
                if ([PnpEjectHelper]::CM_Locate_DevNodeW([ref]$devInst, $targetNodeId, 0) -eq 0) {
                    $vetoType = 0
                    $vetoSb = New-Object System.Text.StringBuilder 260
                    $rc = [PnpEjectHelper]::CM_Request_Device_EjectW($devInst, [ref]$vetoType, $vetoSb, 260, 0)
                    if ($rc -ne 0) {
                        $vetoInfo = "Codigo=$rc $($vetoSb.ToString())".Trim()
                    }
                }
            }
        } catch {
            $vetoInfo = $_.Exception.Message
        }
    }

    for ($i = 0; $i -lt 10; $i++) {
        if (-not (Test-Path "${DriveLetter}:\" -ErrorAction SilentlyContinue)) {
            return @{ Success = $true; Veto = "" }
        }
        Start-Sleep -Milliseconds 500
    }

    try {
        $shellApp = New-Object -ComObject Shell.Application
        $driveItem = $shellApp.Namespace(17).ParseName("${DriveLetter}:")
        if ($driveItem) { $driveItem.InvokeVerb("Eject") }
    } catch {}

    for ($i = 0; $i -lt 8; $i++) {
        if (-not (Test-Path "${DriveLetter}:\" -ErrorAction SilentlyContinue)) {
            return @{ Success = $true; Veto = "" }
        }
        Start-Sleep -Milliseconds 500
    }

    return @{ Success = $false; Veto = $vetoInfo }
}

function Update-PiConfigContent {
    param([string]$RawConfig, [string]$TargetBoard, [bool]$EnableUsbGadget = $false)
    $lines = $RawConfig -split "`r?`n"
    $out = New-Object System.Collections.Generic.List[string]
    $section = ""
    $seenPi4 = $false
    $seenPi5 = $false
    $hasPi4Dwc2 = $false
    $hasPi5Dwc2 = $false

    foreach ($line in $lines) {
        $trim = $line.Trim()
        if ($trim -match '^\[([^\]]+)\]$') {
            $section = $Matches[1].ToLowerInvariant()
            $out.Add($line)
            if ($EnableUsbGadget -and $TargetBoard -eq "Pi4_5") {
                if ($section -eq 'pi4' -and -not $seenPi4) {
                    $seenPi4 = $true
                    $out.Add('# Cable USB-C directo Pi 4')
                    $out.Add('dtoverlay=dwc2,dr_mode=peripheral')
                    $hasPi4Dwc2 = $true
                } elseif ($section -eq 'pi5' -and -not $seenPi5) {
                    $seenPi5 = $true
                    $out.Add('dtoverlay=dwc2,dr_mode=peripheral')
                    $hasPi5Dwc2 = $true
                }
            }
            continue
        }
        if ($trim -eq '# Cable USB-C directo Pi 4') { continue }
        # Evitar dwc2 en [all]/raiz siempre, y quitarlo de [pi4]/[pi5] si no se usa modo USB-C
        if ($trim -match '^dtoverlay=dwc2\b') { continue }
        # Evitar otg_mode=1 fuera de [cm4] cuando se usa modo USB-C gadget en Pi 4/5
        if ($EnableUsbGadget -and $trim -match '^otg_mode=1\b' -and $section -in @('', 'all', 'pi4', 'pi5')) {
            continue
        }
        $out.Add($line)
    }

    $normalized = ($out -join "`n").TrimEnd()
    if ($EnableUsbGadget -and $TargetBoard -eq "Pi4_5" -and (-not $hasPi4Dwc2 -or -not $hasPi5Dwc2)) {
        $add = ""
        if (-not $hasPi4Dwc2) { $add += "`n`n[pi4]`n# Cable USB-C directo Pi 4`ndtoverlay=dwc2,dr_mode=peripheral" }
        if (-not $hasPi5Dwc2) { $add += "`n`n[pi5]`ndtoverlay=dwc2,dr_mode=peripheral" }
        $normalized += "$add`n`n[all]"
    }
    return ($normalized + "`n")
}

function Update-CloudInitUserData {
    param(
        [string]$RawUserData,
        [string]$Username,
        [string]$Password,
        [string]$RuncmdLine,
        [bool]$EnableUsbGadget = $false
    )
    $safeU = if ($Username) { $Username.Replace("'", "''") } else { "pi" }
    $safeP = if ($Password) { $Password.Replace("'", "''") } else { "pi" }

    $text = if ($null -ne $RawUserData) { ($RawUserData -replace "`r`n", "`n").Trim() } else { "" }
    $hasMeaningfulYaml = $false
    if ($text) {
        foreach ($ln in ($text -split "`n")) {
            $t = $ln.Trim()
            if ($t -ne "" -and -not $t.StartsWith("#")) {
                $hasMeaningfulYaml = $true
                break
            }
        }
    }

    if (-not $hasMeaningfulYaml) {
        $rpiBlock = if ($EnableUsbGadget) { "`nrpi:`n  enable_usb_gadget: true" } else { "" }
        return @"
#cloud-config
users:
  - name: '$safeU'
    plain_text_passwd: '$safeP'
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [adm, dialout, cdrom, audio, video, plugdev, users, input, netdev, gpio, i2c, spi]
    shell: /bin/bash
ssh_pwauth: true
enable_ssh: true$rpiBlock
runcmd:
$RuncmdLine
"@ -replace "`r`n", "`n"
    }

    if ($text -notmatch '(?m)^#cloud-config\b') {
        $text = "#cloud-config`n" + $text
    }
    if ($text -notmatch '(?m)^(users|chpasswd):') {
        $text += @"


users:
  - name: '$safeU'
    plain_text_passwd: '$safeP'
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [adm, dialout, cdrom, audio, video, plugdev, users, input, netdev, gpio, i2c, spi]
    shell: /bin/bash
"@ -replace "`r`n", "`n"
    }

    if ($text -match '(?m)^ssh_pwauth:[ \t]*.*$') {
        $text = [regex]::Replace($text, '(?m)^ssh_pwauth:[ \t]*.*$', 'ssh_pwauth: true')
    } else {
        $text += "`nssh_pwauth: true"
    }

    if ($text -match '(?m)^enable_ssh:[ \t]*.*$') {
        $text = [regex]::Replace($text, '(?m)^enable_ssh:[ \t]*.*$', 'enable_ssh: true')
    } else {
        $text += "`nenable_ssh: true"
    }

    if ($text -match '(?m)^[ \t]+sudo:[ \t]*null\b.*$') {
        $text = [regex]::Replace($text, '(?m)^([ \t]+)sudo:[ \t]*null\b.*$', '${1}sudo: ALL=(ALL) NOPASSWD:ALL')
    }

    if ($EnableUsbGadget) {
        if ($text -match '(?m)^[ \t]+enable_usb_gadget:[ \t]*.*$') {
            $text = [regex]::Replace($text, '(?m)^([ \t]+)enable_usb_gadget:[ \t]*.*$', '${1}enable_usb_gadget: true')
        } elseif ($text -match '(?m)^rpi:[ \t]*(\{[ \t]*\})?[ \t]*(#.*)?$') {
            $text = [regex]::Replace($text, '(?m)^rpi:[ \t]*(\{[ \t]*\})?[ \t]*(#.*)?$', "rpi:`n  enable_usb_gadget: true")
        } else {
            $text += "`nrpi:`n  enable_usb_gadget: true"
        }
    } elseif ($text -match '(?m)^[ \t]+enable_usb_gadget:[ \t]*.*$') {
        $text = [regex]::Replace($text, '(?m)^([ \t]+)enable_usb_gadget:[ \t]*.*$', '${1}enable_usb_gadget: false')
    }

    if ($text -notmatch 'pi_install\.sh') {
        if ($text -match '(?m)^runcmd:[ \t]*(\[[ \t]*\])?[ \t]*$') {
            $text = [regex]::Replace($text, '(?m)^runcmd:[ \t]*(\[[ \t]*\])?[ \t]*$', "runcmd:`n$RuncmdLine")
        } else {
            $text += "`nruncmd:`n$RuncmdLine"
        }
    }

    return ($text.TrimEnd() + "`n")
}

Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host "  Preparador Plug & Play Blindado de MicroSD ($BoardType / $ConnectMode)" -ForegroundColor Cyan
Write-Host "==============================================================" -ForegroundColor Cyan
Write-Host ""

# 1. Buscar la particion bootfs y diagnosticar/auto-reparar unidades con Error 1392
$scan = Find-BootVolume
if (-not $scan.BootDir -and $scan.Unreadable.Count -gt 0) {
    $drv = $scan.Unreadable[0].Letter
    $dsk = $scan.Unreadable[0].DiskNumber
    Write-Host "[!] Se detecto la particion ${drv}: ilegible (posible Error 1392 / FAT32 sucio)." -ForegroundColor Yellow

    $recentErrs = Get-RecentDiskErrors -Since (Get-Date).AddMinutes(-15) -DiskNumber $dsk
    if ($recentErrs.Count -gt 0) {
        Write-Host "[!] ALERTA HARDWARE: Windows registro $($recentErrs.Count) error(es) fisico(s) de disco (Event ID $($recentErrs[0].Id)) en los ultimos minutos." -ForegroundColor Red
        Write-Host "    Cambia primero de adaptador/puerto USB antes de seguir." -ForegroundColor Yellow
    }

    if (Invoke-FatAutoRepair -DriveLetter $drv) {
        Start-Sleep -Seconds 1
        $scan = Find-BootVolume
    }
}

$bootDir = $scan.BootDir
if (-not $bootDir) {
    if ($scan.BlankDisks.Count -gt 0) {
        $gb = [math]::Round($scan.BlankDisks[0].Size / 1GB, 1)
        Write-Host "[!] Se detecto la microSD (Disk $($scan.BlankDisks[0].Number), $gb GB), pero esta vacia / sin particiones." -ForegroundColor Red
        Write-Host "    Grabale primero Raspberry Pi OS (64-bit) con Raspberry Pi Imager (con Verificacion activada)." -ForegroundColor Yellow
    } elseif ($scan.Unreadable.Count -gt 0) {
        $letters = ($scan.Unreadable | ForEach-Object { "$($_.Letter):" }) -join ', '
        Write-Host "[!] La unidad ($letters) sigue danada / RAW tras intentar repararla." -ForegroundColor Red
        Write-Host "    Cambia de adaptador USB o vuelve a grabar Raspberry Pi OS (64-bit) con Raspberry Pi Imager." -ForegroundColor Yellow
    } else {
        Write-Host "[!] No se detecto ninguna tarjeta microSD con Raspberry Pi OS." -ForegroundColor Red
    }
    exit 1
}

$bootLetter = $scan.Letter
$diskNumber = $scan.DiskNumber
$cfgFile = Join-Path $bootDir "config.txt"
$cmdFile = Join-Path $bootDir "cmdline.txt"
$writeStart = Get-Date
Write-Host "[OK] MicroSD detectada en: $bootDir (Disk $diskNumber)" -ForegroundColor Green
Write-PrepLog "BootDir=$bootDir Letter=${bootLetter}: Disk=$diskNumber Board=$BoardType Mode=$ConnectMode Install=$InstallMode User=$PiUser"

# 2. Revisar telemetria previa en bootfs, detectar version base y configurar config.txt
$prevStatusFile = Join-Path $bootDir "pi_boot_status.log"
$prevStage = ""
if (Test-Path $prevStatusFile) {
    $prevRaw = Get-Content $prevStatusFile -Raw -ErrorAction SilentlyContinue
    if ($prevRaw) { Write-PrepLog ("--- PREV pi_boot_status.log ---`r`n" + $prevRaw.Trim() + "`r`n--- END PREV ---") }
    if ($prevRaw -match 'STAGE=([^\r\n]+)') {
        $prevStage = $Matches[1].Trim()
        if ($prevStage -eq "PREPARED_ON_WINDOWS") {
            Write-Host "[!] Diagnostico SD previa: la ultima vez fue preparada pero la Pi NUNCA ejecuto pi_install.sh." -ForegroundColor Yellow
            Write-Host "    Causas tipicas: (a) esta SD ya habia arrancado antes (cloud-init solo corre 1 vez), (b) grabaste Bookworm en vez de Trixie, o (c) la Pi no termino de arrancar por falta de corriente." -ForegroundColor Gray
        } else {
            Write-Host "[i] Telemetria del ultimo arranque en la Pi -> $prevStage" -ForegroundColor Cyan
            if ($prevRaw -match 'OS_PRETTY=([^\r\n]+)') { Write-Host "    SO: $($Matches[1])" -ForegroundColor Gray }
            if ($prevRaw -match 'THROTTLED(?:_END)?=(0x[0-9a-fA-F]+)') {
                $tHex = $Matches[1]
                $tInt = try { [Convert]::ToInt32($tHex, 16) } catch { 0 }
                if (($tInt -band 0x50005) -ne 0) {
                    Write-Host "[!] ALERTA DE ENERGIA: En ese arranque la Pi sufrio BAJO VOLTAJE (get_throttled=$tHex)!" -ForegroundColor Red
                    Write-Host "    El puerto USB del laptop no dio suficiente corriente para esa Pi. Usa cargador 5V 3A + Ethernet/AP." -ForegroundColor Yellow
                    Write-PrepLog "ALERTA HARDWARE PREVIA: undervoltage get_throttled=$tHex"
                }
            }
            Write-Host "[!] Aviso: esta SD ya corrio cloud-init anteriormente. Si fallaba USB-C, re-grabala limpia en Raspberry Pi Imager." -ForegroundColor Yellow
        }
    }
} elseif (Test-Path (Join-Path $bootDir "pi_install.sh")) {
    Write-PrepLog "SD previa sin pi_boot_status.log pero con pi_install.sh presente"
    Write-Host "[!] Aviso: esta SD ya tenia configuracion previa de Monitor Pi. Si ya encendiste la Pi antes, re-graba Trixie limpia en Imager." -ForegroundColor Yellow
}

$isTrixieSeed = (Test-Path (Join-Path $bootDir "meta-data")) -or (Test-Path (Join-Path $bootDir "network-config"))
$hasPrevSetup = ($prevStage -ne "") -or (Test-Path (Join-Path $bootDir "pi_install.sh"))
$forceTrixieFirstrun = ($isTrixieSeed -and $hasPrevSetup)
$newInstanceId = "pimonitor-" + (Get-Date -Format "yyyyMMddHHmmss")
Write-PrepLog "isTrixieSeed=$isTrixieSeed prevStage=$prevStage hasPrevSetup=$hasPrevSetup forceTrixieFirstrun=$forceTrixieFirstrun instanceId=$newInstanceId"
if ($forceTrixieFirstrun) {
    Write-Host "[!] SD reutilizada/previa detectada: activando arranque directo systemd.run + cloud-init para aplicar cambios al instante." -ForegroundColor Yellow
}
if (-not $isTrixieSeed -and $InstallMode -eq "Local") {
    Write-Host "[!] Aviso: no detecte meta-data/network-config de Raspberry Pi OS Trixie en la SD." -ForegroundColor Yellow
    Write-Host "    Si grabaste Bookworm o 32-bit, los .deb locales de Trixie se omitiran y usara red en el 1er arranque (soporte automatico activo)." -ForegroundColor Yellow
}

$enableUsbGadget = ($BoardType -eq "Pi4_5" -and $ConnectMode -eq "USB")
$cfgUpdated = Update-PiConfigContent -RawConfig (Get-Content $cfgFile -Raw) -TargetBoard $BoardType -EnableUsbGadget $enableUsbGadget
Write-FileDirect -Path $cfgFile -Content $cfgUpdated
if ($enableUsbGadget) {
    $usbFlavor = if ($isTrixieSeed) { "rpi-usb-gadget / libcomposite Trixie" } else { "dwc2 + libcomposite MS OS Bookworm" }
    Write-Host "[OK] config.txt configurado para Raspberry Pi 4 / 5 ($usbFlavor)." -ForegroundColor Green
} else {
    Write-Host "[OK] config.txt optimizado para $BoardType en modo $ConnectMode (Ethernet y USB libres)." -ForegroundColor Green
}

# 3. Configurar cmdline.txt + arranque inicial compatible con Trixie (cloud-init) y Bookworm (firstrun/systemd.run)
$cmdRaw = (Get-Content $cmdFile -Raw)
$cmdContent = ($cmdRaw -replace "[\r\n]+", " ").Trim()
$fwPrefix = if ((Test-Path (Join-Path $bootDir "kernel_2712.img")) -or ($cmdRaw -match '/boot/firmware/') -or $isTrixieSeed) { "/boot/firmware" } else { "/boot" }
$existingFirstrunPath = Join-Path $bootDir "firstrun.sh"
$hasExistingFirstrun = (-not $isTrixieSeed) -and (Test-Path $existingFirstrunPath)

$cmdContent = ($cmdContent -replace "\s*modules-load=dwc2(?:,g_ether|,libcomposite)?\b", "").Trim()
$cmdContent = (($cmdContent -replace "\s*systemd\.run=[^\s]+", "") -replace "\s*systemd\.run_success_action=[^\s]+", "").Trim()
if ($isTrixieSeed) {
    # Rotar siempre instance-id en ds=nocloud para que cloud-init ejecute runcmd aunque esta SD ya haya arrancado antes
    if ($cmdContent -match '(?<!\S)ds=nocloud([^\s]*)') {
        $dsSuf = $Matches[1]
        if ($dsSuf -match '(^|;)i=[^;]*') {
            $dsNewSuf = [regex]::Replace($dsSuf, '(^|;)i=[^;]*', ('$1i=' + $newInstanceId))
        } else {
            $dsNewSuf = $dsSuf + ";i=$newInstanceId"
        }
        $cmdContent = [regex]::Replace($cmdContent, '(?<!\S)ds=nocloud[^\s]*', ("ds=nocloud" + $dsNewSuf), 1)
    }
    if ($forceTrixieFirstrun) {
        $cmdContent = "$cmdContent systemd.run=$fwPrefix/pi_firstrun.sh systemd.run_success_action=reboot"
    }
} else {
    if ($enableUsbGadget) {
        if ($cmdContent -match "\brootwait\b") {
            $cmdContent = $cmdContent -replace "\brootwait\b", "rootwait modules-load=dwc2,libcomposite"
        } else {
            $cmdContent = "$cmdContent modules-load=dwc2,libcomposite"
        }
    }
    if (-not $hasExistingFirstrun) {
        $cmdContent = "$cmdContent systemd.run=$fwPrefix/pi_firstrun.sh systemd.run_success_action=reboot"
    } elseif ($cmdContent -notmatch "\bsystemd\.run=") {
        $cmdContent = "$cmdContent systemd.run=$fwPrefix/firstrun.sh systemd.run_success_action=reboot"
    }
}
if (-not $WifiCountry -or $WifiCountry -notmatch '^[A-Za-z]{2}$') {
    try {
        $reg = [System.Globalization.RegionInfo]::CurrentRegion.TwoLetterISORegionName
        $WifiCountry = if ($reg -match '^[A-Za-z]{2}$') { $reg.ToUpperInvariant() } else { "US" }
    } catch {
        $WifiCountry = "US"
    }
} else {
    $WifiCountry = $WifiCountry.ToUpperInvariant()
}
if ($cmdContent -notmatch "\bcfg80211\.ieee80211_regdom=") {
    $cmdContent = "$cmdContent cfg80211.ieee80211_regdom=$WifiCountry"
}
if ($cmdContent -notmatch "\bfsck\.repair=yes\b") {
    $cmdContent = "$cmdContent fsck.repair=yes"
}
$cmdFinal = ($cmdContent.Trim() + "`n")
Write-FileDirect -Path $cmdFile -Content $cmdFinal
Write-Host "[OK] cmdline.txt actualizado (con fsck.repair=yes anti-corrupcion)." -ForegroundColor Green

# 4. Guardar parametros Wi-Fi/AP y script de primer arranque

$safeUser = if ($PiUser) { $PiUser } else { "pi" }
$safePass = if ($PiPass) { $PiPass } else { "pi" }
$apSsidB64 = if ($ApSsid) { [Convert]::ToBase64String($utf8NoBom.GetBytes($ApSsid)) } else { "" }
$apPassB64 = if ($ApPass) { [Convert]::ToBase64String($utf8NoBom.GetBytes($ApPass)) } else { "" }
$piUserB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes($safeUser))
$piPassB64 = if (-not $isTrixieSeed) { [Convert]::ToBase64String($utf8NoBom.GetBytes($safePass)) } else { "" }
$piWifiEnvBody = ("CONNECT_MODE=$ConnectMode`nWIFI_COUNTRY=$WifiCountry`nAP_SSID_B64=$apSsidB64`nAP_PASS_B64=$apPassB64`nPI_USER_B64=$piUserB64`nPI_PASS_B64=$piPassB64`n")
$piWifiEnvFile = Join-Path $bootDir "pi_wifi.env"
Write-FileDirect -Path $piWifiEnvFile -Content $piWifiEnvBody

$piInstallBody = @'
#!/bin/sh
ENV_FILE=""
if [ -f /boot/firmware/pi_wifi.env ]; then
  ENV_FILE="/boot/firmware/pi_wifi.env"
elif [ -f /boot/pi_wifi.env ]; then
  ENV_FILE="/boot/pi_wifi.env"
fi
if [ -n "$ENV_FILE" ]; then
  . "$ENV_FILE"
fi

STATUS_LOG=""
if [ -d /boot/firmware ]; then STATUS_LOG="/boot/firmware/pi_boot_status.log"
elif [ -d /boot ]; then STATUS_LOG="/boot/pi_boot_status.log"; fi
if [ -z "$PI_FIRSTRUN_BOOT" ] && [ -n "$STATUS_LOG" ] && [ -f "$STATUS_LOG" ] && grep -q '^FIRSTRUN_HANDLED=1$' "$STATUS_LOG" 2>/dev/null; then
  if [ -f /etc/systemd/system/pi-monitor-setup.service ] || command -v xrdp >/dev/null 2>&1; then
    exit 0
  fi
fi
if [ -n "$STATUS_LOG" ]; then
  OS_PRETTY=$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')
  THROT=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2 || true)
  UDC_LIST=$(ls /sys/class/udc 2>/dev/null | tr '\n' ' ')
  UDC_ST=$(cat /sys/class/udc/*/state 2>/dev/null | tr '\n' ' ')
  {
    echo "STAGE=PI_INSTALL_STARTED"
    [ -n "$PI_FIRSTRUN_BOOT" ] && echo "FIRSTRUN_HANDLED=1"
    echo "OS_PRETTY=$OS_PRETTY"
    echo "ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)"
    echo "MODEL=$(tr -d '\0' </proc/device-tree/model 2>/dev/null || echo unknown)"
    echo "THROTTLED=${THROT:-N/A}"
    echo "UDC=${UDC_LIST:-none}"
    echo "UDC_STATE=${UDC_ST:-none}"
    echo "--- DMESG USB/PWR ---"
    dmesg 2>/dev/null | grep -iE 'dwc2|usb|g_ether|libcomposite|udc|under.?voltage|throttl|over.?current' | tail -n 15 || true
  } > "$STATUS_LOG" 2>/dev/null || true
fi

# Asegurar grupos/sudo NOPASSWD (repara bug sudo: null de Imager en Trixie y crea usuario en Bookworm)
if [ -n "$PI_USER_B64" ]; then
  P_USER=$(printf '%s' "$PI_USER_B64" | base64 -d 2>/dev/null || true)
  P_PASS=$(printf '%s' "$PI_PASS_B64" | base64 -d 2>/dev/null || true)
  if [ -n "$P_USER" ]; then
    if ! id "$P_USER" >/dev/null 2>&1; then
      useradd -m -s /bin/bash -G adm,dialout,cdrom,audio,video,plugdev,users,input,netdev,gpio,i2c,spi,sudo "$P_USER" 2>/dev/null || true
    else
      usermod -aG adm,dialout,cdrom,audio,video,plugdev,users,input,netdev,gpio,i2c,spi,sudo "$P_USER" 2>/dev/null || true
    fi
    if [ -n "$P_PASS" ]; then
      printf '%s:%s\n' "$P_USER" "$P_PASS" | chpasswd 2>/dev/null || true
    fi
    printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$P_USER" > "/etc/sudoers.d/090_pimonitor_$P_USER" 2>/dev/null || true
    chmod 0440 "/etc/sudoers.d/090_pimonitor_$P_USER" 2>/dev/null || true
  fi
  if [ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ]; then
    sed -i '/^PI_PASS_B64=/d' "$ENV_FILE" 2>/dev/null || true
  fi
fi

if [ -n "$WIFI_COUNTRY" ]; then
  raspi-config nonint do_wifi_country "$WIFI_COUNTRY" 2>/dev/null || true
fi
rfkill unblock wifi 2>/dev/null || true
raspi-config nonint do_vnc 0 2>/dev/null || true
raspi-config nonint do_boot_behaviour B1 2>/dev/null || true
systemctl enable ssh >/dev/null 2>&1 || systemctl enable openssh-server >/dev/null 2>&1 || true
systemctl enable avahi-daemon >/dev/null 2>&1 || true
if [ -z "$PI_FIRSTRUN_BOOT" ]; then
  systemctl start ssh >/dev/null 2>&1 || systemctl start openssh-server >/dev/null 2>&1 || true
  systemctl start avahi-daemon >/dev/null 2>&1 || true
fi

# Gadget USB-C universal: usa rpi-usb-gadget nativo en Trixie si existe y enlaza UDC, o fallback libcomposite con descriptores MS OS 1.0 (RNDIS automatico en Win 10/11)
HAS_RPI_GADGET=0
if command -v rpi-usb-gadget >/dev/null 2>&1; then
  HAS_RPI_GADGET=1
  if [ "$CONNECT_MODE" = "USB" ]; then
    rpi-usb-gadget on >/dev/null 2>&1 || true
  fi
fi

cat <<'GADEV' > /usr/local/sbin/pi-usb-gadget.sh
#!/bin/sh
set -e
modprobe dwc2 2>/dev/null || true
modprobe libcomposite 2>/dev/null || true
modprobe usb_f_rndis 2>/dev/null || true
mountpoint -q /sys/kernel/config 2>/dev/null || mount -t configfs none /sys/kernel/config 2>/dev/null || true
if [ ! -d /sys/kernel/config/usb_gadget ]; then
  modprobe g_ether 2>/dev/null || true
  exit 0
fi
if grep -q '[a-zA-Z0-9]' /sys/kernel/config/usb_gadget/*/UDC 2>/dev/null; then
  exit 0
fi
rmmod g_ether 2>/dev/null || true
UDC=$(ls /sys/class/udc 2>/dev/null | head -n1)
[ -n "$UDC" ] || exit 0
G=/sys/kernel/config/usb_gadget/pi_monitor
if [ ! -d "$G" ]; then
  mkdir -p "$G"
  echo 0x1d6b > "$G/idVendor"
  echo 0x0104 > "$G/idProduct"
  echo 0x0200 > "$G/bcdUSB"
  echo 0x0320 > "$G/bcdDevice"
  echo 0xEF > "$G/bDeviceClass"
  echo 0x02 > "$G/bDeviceSubClass"
  echo 0x01 > "$G/bDeviceProtocol"
  mkdir -p "$G/strings/0x409"
  SER=$(tr -d '\0' </proc/device-tree/serial-number 2>/dev/null || echo "pi-monitor-01")
  echo "$SER" > "$G/strings/0x409/serialnumber"
  echo "Raspberry Pi" > "$G/strings/0x409/manufacturer"
  echo "Pi USB Monitor RNDIS" > "$G/strings/0x409/product"
  if [ -d "$G/os_desc" ]; then
    echo 1 > "$G/os_desc/use" 2>/dev/null || true
    echo 0xcd > "$G/os_desc/b_vendor_code" 2>/dev/null || true
    echo "MSFT100" > "$G/os_desc/qw_sign" 2>/dev/null || true
  fi
  mkdir -p "$G/functions/rndis.usb0"
  if [ -d "$G/functions/rndis.usb0/os_desc/interface.rndis" ]; then
    echo "RNDIS" > "$G/functions/rndis.usb0/os_desc/interface.rndis/compatible_id" 2>/dev/null || true
    echo "5162001" > "$G/functions/rndis.usb0/os_desc/interface.rndis/sub_compatible_id" 2>/dev/null || true
  fi
  H=$(printf '%s' "$SER" | md5sum | cut -c1-10)
  b1=$(echo "$H" | cut -c1-2); b2=$(echo "$H" | cut -c3-4); b3=$(echo "$H" | cut -c5-6); b4=$(echo "$H" | cut -c7-8); b5=$(echo "$H" | cut -c9-10)
  echo "02:$b1:$b2:$b3:$b4:$b5" > "$G/functions/rndis.usb0/dev_addr" 2>/dev/null || true
  echo "06:$b1:$b2:$b3:$b4:$b5" > "$G/functions/rndis.usb0/host_addr" 2>/dev/null || true
  echo 0xef > "$G/functions/rndis.usb0/class" 2>/dev/null || true
  echo 0x04 > "$G/functions/rndis.usb0/subclass" 2>/dev/null || true
  echo 0x01 > "$G/functions/rndis.usb0/protocol" 2>/dev/null || true
  mkdir -p "$G/configs/c.1/strings/0x409"
  echo "RNDIS" > "$G/configs/c.1/strings/0x409/configuration"
  echo 250 > "$G/configs/c.1/MaxPower"
  ln -sf "$G/functions/rndis.usb0" "$G/configs/c.1/"
  [ -d "$G/os_desc" ] && ln -sf "$G/configs/c.1" "$G/os_desc/" 2>/dev/null || true
fi
echo "$UDC" > "$G/UDC" 2>/dev/null || true
GADEV
chmod +x /usr/local/sbin/pi-usb-gadget.sh

cat <<'GADSVC' > /etc/systemd/system/pi-usb-gadget.service
[Unit]
Description=Pi Monitor USB RNDIS Gadget (libcomposite MS OS 1.0)
After=systemd-modules-load.service local-fs.target
Before=NetworkManager.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/pi-usb-gadget.sh
[Install]
WantedBy=multi-user.target
GADSVC

if [ "$CONNECT_MODE" = "USB" ]; then
  systemctl enable pi-usb-gadget.service >/dev/null 2>&1 || true
  if [ -z "$PI_FIRSTRUN_BOOT" ]; then
    systemctl daemon-reload 2>/dev/null || true
    /usr/local/sbin/pi-usb-gadget.sh >/dev/null 2>&1 || true
  fi
else
  systemctl disable pi-usb-gadget.service >/dev/null 2>&1 || true
fi

# Desactivar ahorro de energia Wi-Fi globalmente para eliminar desfase/lag en AP (Pi 3)
mkdir -p /etc/NetworkManager/conf.d /etc/NetworkManager/dnsmasq-shared.d
cat <<'NMEOF' > /etc/NetworkManager/conf.d/wifi-low-latency.conf
[connection]
wifi.powersave = 2
NMEOF

cat <<'DMEOF' > /etc/NetworkManager/dnsmasq-shared.d/pi-usb0-nogw.conf
dhcp-option=interface:usb0,3
dhcp-option=interface:usb0,6
DMEOF

# Script idempotente de red (se aplica ahora si NetworkManager corre, y tras el reinicio en Bookworm)
cat <<'NETEOF' > /usr/local/sbin/pi-monitor-net.sh
#!/bin/sh
command -v nmcli >/dev/null 2>&1 || exit 0
systemctl is-active --quiet NetworkManager 2>/dev/null || exit 0
ENV_FILE=""
if [ -f /boot/firmware/pi_wifi.env ]; then ENV_FILE="/boot/firmware/pi_wifi.env"
elif [ -f /boot/pi_wifi.env ]; then ENV_FILE="/boot/pi_wifi.env"; fi
[ -n "$ENV_FILE" ] && . "$ENV_FILE" 2>/dev/null || true

HAS_RPI_GADGET=0
command -v rpi-usb-gadget >/dev/null 2>&1 && HAS_RPI_GADGET=1

rfkill unblock wifi >/dev/null 2>&1 || true
[ -n "$WIFI_COUNTRY" ] && iw reg set "$WIFI_COUNTRY" >/dev/null 2>&1 || true
nmcli radio wifi on >/dev/null 2>&1 || true
if [ "$HAS_RPI_GADGET" = "1" ] && nmcli -t -f NAME con show 2>/dev/null | grep -qi 'USB Gadget'; then
  nmcli con show usb-gadget >/dev/null 2>&1 || nmcli con add type ethernet ifname usb0 con-name usb-gadget ipv4.method link-local ipv6.method link-local connection.autoconnect yes connection.autoconnect-priority -20 >/dev/null 2>&1 || true
elif command -v dnsmasq >/dev/null 2>&1; then
  if ! nmcli -t -f NAME,IPV4.METHOD con show usb-gadget 2>/dev/null | grep -q 'shared'; then
    nmcli con delete usb-gadget >/dev/null 2>&1 || true
    nmcli con add type ethernet ifname usb0 con-name usb-gadget ipv4.method shared ipv4.addresses 10.55.0.1/24 ipv6.method link-local connection.autoconnect yes connection.autoconnect-priority 100 >/dev/null 2>&1 || true
  fi
  (nmcli con up usb-gadget >/dev/null 2>&1 || true) &
else
  nmcli con show usb-gadget >/dev/null 2>&1 || nmcli con add type ethernet ifname usb0 con-name usb-gadget ipv4.method link-local ipv6.method link-local connection.autoconnect yes connection.autoconnect-priority 100 >/dev/null 2>&1 || true
fi
nmcli con show eth-direct >/dev/null 2>&1 || nmcli con add type ethernet ifname eth0 con-name eth-direct ipv4.method link-local ipv6.method link-local connection.autoconnect yes connection.autoconnect-priority -10 >/dev/null 2>&1 || true

nmcli -t -f NAME,TYPE con show 2>/dev/null | awk -F: '$2=="802-3-ethernet" && $1!="eth-direct" && $1!="usb-gadget" {print $1}' | while IFS= read -r ec; do
  nmcli con modify "$ec" ipv4.dhcp-timeout 8 >/dev/null 2>&1 || true
done

nmcli con delete laptop-ap >/dev/null 2>&1 || true
AP_SSID_VAL=""
AP_PASS_VAL=""
if [ -n "$AP_SSID_B64" ] && [ -n "$AP_PASS_B64" ]; then
  AP_SSID_VAL=$(printf '%s' "$AP_SSID_B64" | base64 -d 2>/dev/null || true)
  AP_PASS_VAL=$(printf '%s' "$AP_PASS_B64" | base64 -d 2>/dev/null || true)
fi

if [ "$CONNECT_MODE" = "AP" ] && [ -n "$AP_SSID_VAL" ] && [ -n "$AP_PASS_VAL" ]; then
  WIFI_IF=""
  w=0
  while [ "$w" -lt 15 ]; do
    WIFI_IF=$(nmcli -t -f DEVICE,TYPE,STATE dev 2>/dev/null | awk -F: '$2=="wifi" && $3!="unavailable" && $3!="unmanaged" {print $1; exit}')
    [ -n "$WIFI_IF" ] && break
    sleep 1
    w=$((w + 1))
  done
  [ -n "$WIFI_IF" ] || WIFI_IF=$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}')
  [ -n "$WIFI_IF" ] || WIFI_IF="wlan0"

  FB_SSID="$AP_SSID_VAL"
  FB_PASS="$AP_PASS_VAL"
  AP_PRIO=200

  NET_STAMP="${CONNECT_MODE}|${WIFI_IF}|${FB_SSID}|${FB_PASS}|${AP_PRIO}"
  OLD_STAMP=$(cat /etc/pimonitor-net.stamp 2>/dev/null || true)
  if [ "$NET_STAMP" != "$OLD_STAMP" ] || ! nmcli con show pi-fallback-ap >/dev/null 2>&1; then
    nmcli con delete pi-fallback-ap >/dev/null 2>&1 || true
    if nmcli con add type wifi ifname "$WIFI_IF" con-name pi-fallback-ap autoconnect yes ssid "$FB_SSID" >/dev/null 2>&1; then
      nmcli con modify pi-fallback-ap 802-11-wireless.mode ap 802-11-wireless.band bg 802-11-wireless.channel 6 wifi-sec.key-mgmt wpa-psk wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp wifi-sec.psk "$FB_PASS" ipv4.method shared ipv4.addresses 192.168.50.1/24 ipv6.method disabled connection.autoconnect-priority "$AP_PRIO" >/dev/null 2>&1 || true
    fi
    printf '%s\n' "$NET_STAMP" > /etc/pimonitor-net.stamp 2>/dev/null || true
  fi

  if command -v dnsmasq >/dev/null 2>&1; then
    a=0
    while [ "$a" -lt 3 ]; do
      if nmcli -t -f NAME con show --active 2>/dev/null | grep -qx 'pi-fallback-ap'; then
        break
      fi
      nmcli con up pi-fallback-ap >>/var/log/pi-monitor-setup.log 2>&1 && break
      sleep 2
      a=$((a + 1))
    done
    S_LOG=""
    if [ -d /boot/firmware ]; then S_LOG="/boot/firmware/pi_boot_status.log"; elif [ -d /boot ]; then S_LOG="/boot/pi_boot_status.log"; fi
    if [ -n "$S_LOG" ]; then
      AP_ACT=$(nmcli -t -f NAME con show --active 2>/dev/null | grep -qx 'pi-fallback-ap' && echo yes || echo no)
      {
        echo "AP_IF=$WIFI_IF"
        echo "AP_SSID=$FB_SSID"
        echo "AP_ACTIVE=$AP_ACT"
        echo "NET_AP=$(ip -br a show dev "$WIFI_IF" 2>/dev/null | tr '\n' ';' || true)"
      } >> "$S_LOG" 2>/dev/null || true
    fi
  fi
  iw dev "$WIFI_IF" set power_save off 2>/dev/null || true
else
  # En modos USB / Ethernet nunca activar AP Monitor-Pi automaticamente (ahorra corriente USB y evita confusiones)
  nmcli con delete pi-fallback-ap >/dev/null 2>&1 || true
  printf '%s\n' "${CONNECT_MODE}|noap" > /etc/pimonitor-net.stamp 2>/dev/null || true
fi
NETEOF
chmod +x /usr/local/sbin/pi-monitor-net.sh
cat <<'NETSVC' > /etc/systemd/system/pi-monitor-net.service
[Unit]
Description=Pi Monitor Network and AP Profile Service
After=NetworkManager.service
[Service]
Type=oneshot
ExecStart=/usr/local/sbin/pi-monitor-net.sh
[Install]
WantedBy=multi-user.target
NETSVC
if [ -z "$PI_FIRSTRUN_BOOT" ]; then
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable pi-monitor-net.service >/dev/null 2>&1 || true
  /usr/local/sbin/pi-monitor-net.sh >/dev/null 2>&1 || true
else
  systemctl enable pi-monitor-net.service >/dev/null 2>&1 || true
fi

# Proteger particion FAT32 (/boot/firmware o /boot) con flush inmediato para evitar Error 1392 ante cortes de corriente
BOOT_MNT=""
for mp in /boot/firmware /boot; do
  if mountpoint -q "$mp" 2>/dev/null; then
    BOOT_MNT="$mp"
    break
  fi
done
if [ -n "$BOOT_MNT" ] && [ -f /etc/fstab ]; then
  if mount -o remount,flush,noatime "$BOOT_MNT" 2>/dev/null; then
    cp /etc/fstab /etc/fstab.bak-pimonitor 2>/dev/null || true
    awk -v mp="$BOOT_MNT" '
      $0 !~ /^#/ && $2 == mp && $3 == "vfat" {
        opts = $4
        if (opts !~ /(^|,)flush(,|$)/) opts = opts ",flush"
        if (opts !~ /(^|,)noatime(,|$)/) opts = opts ",noatime"
        $4 = opts
        if ($6 == 0) $6 = 2
      }
      { print }
    ' /etc/fstab > /etc/fstab.tmp-pimonitor && mv /etc/fstab.tmp-pimonitor /etc/fstab
    if command -v findmnt >/dev/null 2>&1 && ! findmnt --verify --fstab >/dev/null 2>&1; then
      cp /etc/fstab.bak-pimonitor /etc/fstab 2>/dev/null || true
    fi
    rm -f /etc/fstab.bak-pimonitor /etc/fstab.tmp-pimonitor
  fi
fi

# Boton seguro de apagado en el menu y escritorios para no desenchufar en caliente
mkdir -p /usr/share/applications /etc/skel/Desktop
cat <<'PWREOF' > /usr/share/applications/apagar-pi.desktop
[Desktop Entry]
Version=1.0
Type=Application
Name=Apagar Raspberry Pi
Comment=Apagar de forma segura para proteger la microSD
Exec=sh -c "sync && (sudo -n systemctl poweroff || systemctl poweroff)"
Icon=system-shutdown
Terminal=false
Categories=System;
PWREOF
chmod 0755 /usr/share/applications/apagar-pi.desktop
cp /usr/share/applications/apagar-pi.desktop /etc/skel/Desktop/Apagar_Raspberry_Pi.desktop 2>/dev/null || true
chmod 0755 /etc/skel/Desktop/Apagar_Raspberry_Pi.desktop 2>/dev/null || true
for d in /home/*; do
  [ -d "$d" ] || continue
  u=$(basename "$d")
  mkdir -p "$d/Desktop"
  cp /usr/share/applications/apagar-pi.desktop "$d/Desktop/Apagar_Raspberry_Pi.desktop" 2>/dev/null || true
  chmod 0755 "$d/Desktop/Apagar_Raspberry_Pi.desktop" 2>/dev/null || true
  chown "$u:$u" "$d/Desktop" "$d/Desktop/Apagar_Raspberry_Pi.desktop" 2>/dev/null || chown "$u" "$d/Desktop/Apagar_Raspberry_Pi.desktop" 2>/dev/null || true
done

cat <<'EOF' > /usr/local/sbin/pi-monitor-setup.sh
#!/bin/sh
mkdir /run/pi-monitor-setup.lock 2>/dev/null || exit 0
trap 'rmdir /run/pi-monitor-setup.lock 2>/dev/null || true' EXIT
if command -v xrdp >/dev/null 2>&1 && command -v dnsmasq >/dev/null 2>&1 && [ -f /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml ]; then
  [ -x /usr/local/sbin/pi-monitor-net.sh ] && /usr/local/sbin/pi-monitor-net.sh >>/var/log/pi-monitor-setup.log 2>&1 || true
  systemctl enable --now xrdp >>/var/log/pi-monitor-setup.log 2>&1 || true
  S_LOG=""
  if [ -d /boot/firmware ]; then S_LOG="/boot/firmware/pi_boot_status.log"; elif [ -d /boot ]; then S_LOG="/boot/pi_boot_status.log"; fi
  if [ -n "$S_LOG" ]; then
    {
      echo "STAGE=XRDP_READY"
      echo "XRDP_ACTIVE=$(systemctl is-active xrdp 2>/dev/null || echo inactive)"
      echo "NET_END=$(ip -br a 2>/dev/null | tr '\n' ';' || true)"
    } >> "$S_LOG" 2>/dev/null || true
  fi
  systemctl disable pi-monitor-setup.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/pi-monitor-setup.service /usr/local/sbin/pi-monitor-setup.sh
  sync
  exit 0
fi

DEB_ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
IS_TRIXIE=0
if grep -qiE 'trixie|VERSION_ID="?13"?' /etc/os-release 2>/dev/null; then
  IS_TRIXIE=1
fi

DEB_DIR=""
if [ "$DEB_ARCH" = "arm64" ] && [ "$IS_TRIXIE" = "1" ]; then
  for dd in /boot/firmware/offline_debs /boot/offline_debs; do
    if [ -d "$dd" ] && ls "$dd"/*.deb >/dev/null 2>&1; then
      DEB_DIR="$dd"
      break
    fi
  done
elif [ -d /boot/firmware/offline_debs ] || [ -d /boot/offline_debs ]; then
  echo "[!] offline_debs omitido: requiere Raspberry Pi OS Trixie arm64 (detectado: arch=$DEB_ARCH trixie=$IS_TRIXIE)." >>/var/log/pi-monitor-setup.log
  S_LOG=""
  if [ -d /boot/firmware ]; then S_LOG="/boot/firmware/pi_boot_status.log"; elif [ -d /boot ]; then S_LOG="/boot/pi_boot_status.log"; fi
  [ -n "$S_LOG" ] && echo "STAGE=OFFLINE_OS_MISMATCH" >> "$S_LOG" 2>/dev/null || true
fi

export DEBIAN_FRONTEND=noninteractive
if [ -n "$DEB_DIR" ]; then
  dpkg -i -E -G --force-confdef --force-confold "$DEB_DIR"/*.deb >/var/log/pi-monitor-setup.log 2>&1 || true
  dpkg --configure -a --force-confdef --force-confold >>/var/log/pi-monitor-setup.log 2>&1 || true
  if ! command -v xrdp >/dev/null 2>&1 || ! dpkg --audit >/dev/null 2>&1; then
    # Respaldo con red solo si faltara alguna sub-dependencia en imagenes minimas
    if ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1 || (sleep 25 && ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1); then
      apt-get update -y >>/var/log/pi-monitor-setup.log 2>&1 || true
      apt-get install -f -y >>/var/log/pi-monitor-setup.log 2>&1 || true
      apt-get install -y xrdp xorgxrdp xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-terminal thunar dnsmasq-base avahi-daemon >>/var/log/pi-monitor-setup.log 2>&1 || true
    fi
  fi
  command -v xrdp >/dev/null 2>&1 || {
    S_LOG=""
    if [ -d /boot/firmware ]; then S_LOG="/boot/firmware/pi_boot_status.log"; elif [ -d /boot ]; then S_LOG="/boot/pi_boot_status.log"; fi
    if [ -n "$S_LOG" ]; then
      echo "STAGE=XRDP_FAILED" >> "$S_LOG" 2>/dev/null || true
      echo "--- SETUP LOG TAIL ---" >> "$S_LOG" 2>/dev/null || true
      tail -n 20 /var/log/pi-monitor-setup.log >> "$S_LOG" 2>/dev/null || true
    fi
    exit 1
  }
  rm -rf "$DEB_DIR"
else
  while ! ping -c 1 -W 2 1.1.1.1 >/dev/null 2>&1; do
    sleep 10
  done

  apt-get update -y >/var/log/pi-monitor-setup.log 2>&1 || exit 1
  apt-get install -y xrdp xorgxrdp xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-terminal thunar dnsmasq-base avahi-daemon >>/var/log/pi-monitor-setup.log 2>&1 || exit 1
fi
adduser xrdp ssl-cert >>/var/log/pi-monitor-setup.log 2>&1 || true
raspi-config nonint do_boot_behaviour B1 >>/var/log/pi-monitor-setup.log 2>&1 || true
systemctl enable --now avahi-daemon >>/var/log/pi-monitor-setup.log 2>&1 || true
[ -x /usr/local/sbin/pi-monitor-net.sh ] && /usr/local/sbin/pi-monitor-net.sh >>/var/log/pi-monitor-setup.log 2>&1 || true

mkdir -p /etc/xdg/xfce4/xfconf/xfce-perchannel-xml
cat <<'XFEOF' > /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="use_compositing" type="bool" value="false"/>
  </property>
</channel>
XFEOF

cat <<'WMEOF' > /etc/xrdp/startwm.sh
#!/bin/sh
unset DBUS_SESSION_BUS_ADDRESS
unset XDG_RUNTIME_DIR
mkdir -p "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml"
if [ ! -f "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" ]; then
  cp /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" 2>/dev/null || true
fi
exec startxfce4
WMEOF
chmod +x /etc/xrdp/startwm.sh
sed -i 's/^max_bpp=.*/max_bpp=16/; s/^tcp_nodelay=.*/tcp_nodelay=true/; s/^use_compression=.*/use_compression=yes/; s/^crypt_level=.*/crypt_level=low/; s/^bitmap_cache=.*/bitmap_cache=true/' /etc/xrdp/xrdp.ini 2>/dev/null || true
grep -q '^tcp_send_buffer_bytes=' /etc/xrdp/xrdp.ini 2>/dev/null || sed -i '/^\[Globals\]/a tcp_send_buffer_bytes=4194304' /etc/xrdp/xrdp.ini 2>/dev/null || true

systemctl enable --now xrdp >>/var/log/pi-monitor-setup.log 2>&1
S_LOG=""
if [ -d /boot/firmware ]; then S_LOG="/boot/firmware/pi_boot_status.log"; elif [ -d /boot ]; then S_LOG="/boot/pi_boot_status.log"; fi
if [ -n "$S_LOG" ]; then
  THROT_END=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2 || true)
  UDC_END=$(cat /sys/class/udc/*/state 2>/dev/null | tr '\n' ' ')
  XRDP_ST=$(systemctl is-active xrdp 2>/dev/null || echo inactive)
  {
    echo "STAGE=XRDP_READY"
    echo "XRDP_ACTIVE=$XRDP_ST"
    echo "THROTTLED_END=${THROT_END:-N/A}"
    echo "UDC_STATE_END=${UDC_END:-none}"
    echo "NET_END=$(ip -br a 2>/dev/null | tr '\n' ';' || true)"
    echo "--- SETUP LOG TAIL ---"
    tail -n 15 /var/log/pi-monitor-setup.log 2>/dev/null || true
  } >> "$S_LOG" 2>/dev/null || true
fi
systemctl disable pi-monitor-setup.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/pi-monitor-setup.service /usr/local/sbin/pi-monitor-setup.sh
sync
exit 0
EOF
chmod +x /usr/local/sbin/pi-monitor-setup.sh

cat <<'SVCEOF' > /etc/systemd/system/pi-monitor-setup.service
[Unit]
Description=Esperar internet e instalar monitor automaticamente
After=network.target
[Service]
Type=simple
ExecStart=/usr/local/sbin/pi-monitor-setup.sh
Restart=on-failure
RestartSec=15
[Install]
WantedBy=multi-user.target
SVCEOF
if [ -z "$PI_FIRSTRUN_BOOT" ]; then
  systemctl daemon-reload 2>/dev/null || true
  systemctl enable --now pi-monitor-setup.service 2>/dev/null || true
else
  systemctl enable pi-monitor-setup.service 2>/dev/null || true
fi
sync
'@ -replace "`r`n", "`n"
$piInstallFile = Join-Path $bootDir "pi_install.sh"
Write-FileDirect -Path $piInstallFile -Content $piInstallBody

$firstRunCheckFile = $null
$firstRunCheckBody = $null
$needFirstrunWrapper = (-not $isTrixieSeed) -or $forceTrixieFirstrun
if ($needFirstrunWrapper) {
    if (-not $isTrixieSeed -and $hasExistingFirstrun) {
        $frRaw = (Get-Content $existingFirstrunPath -Raw) -replace "`r`n", "`n"
        if ($frRaw -notmatch 'pi_install\.sh') {
            $injectCall = "export PI_FIRSTRUN_BOOT=1; chmod +x /boot/firmware/pi_install.sh /boot/pi_install.sh 2>/dev/null; (/boot/firmware/pi_install.sh || /boot/pi_install.sh || true)`n"
            if ($frRaw -match '(?m)^rm -f\b') {
                $frUpdated = [regex]::Replace($frRaw, '(?m)(^rm -f\b)', ($injectCall + '$1'), 1)
            } elseif ($frRaw -match '(?m)^exit 0\b') {
                $frUpdated = [regex]::Replace($frRaw, '(?m)(^exit 0\b)', ($injectCall + '$1'), 1)
            } else {
                $frUpdated = $frRaw.TrimEnd() + "`n" + $injectCall + "exit 0`n"
            }
            Write-FileDirect -Path $existingFirstrunPath -Content $frUpdated
            $firstRunCheckFile = $existingFirstrunPath
            $firstRunCheckBody = $frUpdated
        }
    } else {
        $piFirstRunBody = @'
#!/bin/sh
export PI_FIRSTRUN_BOOT=1
mount -o remount,rw / 2>/dev/null || true
for mp in /boot/firmware /boot; do [ -d "$mp" ] && mount -o remount,rw "$mp" 2>/dev/null || true; done
chmod +x /boot/firmware/pi_install.sh /boot/pi_install.sh 2>/dev/null
(/boot/firmware/pi_install.sh || /boot/pi_install.sh || true)
for cf in /boot/firmware/cmdline.txt /boot/cmdline.txt; do
  if [ -f "$cf" ]; then
    sed -i -E 's/[[:space:]]*systemd\.run=[^[:space:]]+//g; s/[[:space:]]*systemd\.run_success_action=[^[:space:]]+//g' "$cf" 2>/dev/null || true
  fi
done
rm -f /boot/firmware/pi_firstrun.sh /boot/pi_firstrun.sh 2>/dev/null || true
sync
exit 0
'@ -replace "`r`n", "`n"
        $piFirstRunFile = Join-Path $bootDir "pi_firstrun.sh"
        Write-FileDirect -Path $piFirstRunFile -Content $piFirstRunBody
        $firstRunCheckFile = $piFirstRunFile
        $firstRunCheckBody = $piFirstRunBody
    }
} else {
    $staleFr = Join-Path $bootDir "pi_firstrun.sh"
    if (Test-Path $staleFr) { Remove-Item $staleFr -Force -ErrorAction SilentlyContinue }
}

# 5. Configurar cloud-init (user-data + meta-data) sin perder usuario, enable_ssh ni rpi.enable_usb_gadget
$userDataFile = Join-Path $bootDir "user-data"
$metaDataFile = Join-Path $bootDir "meta-data"
$runcmdLine = '  - [ sh, -c, "chmod +x /boot/firmware/pi_install.sh /boot/pi_install.sh 2>/dev/null; (/boot/firmware/pi_install.sh || /boot/pi_install.sh)" ]'
$rawUserData = if (Test-Path $userDataFile) { Get-Content $userDataFile -Raw } else { "" }
$userDataFinal = Update-CloudInitUserData -RawUserData $rawUserData -Username $safeUser -Password $safePass -RuncmdLine $runcmdLine -EnableUsbGadget $enableUsbGadget
Write-FileDirect -Path $userDataFile -Content $userDataFinal
if ($rawUserData) {
    Write-Host "[OK] user-data (cloud-init) actualizado (enable_ssh=true + usuario)." -ForegroundColor Green
} else {
    Write-Host "[OK] user-data creado con tu perfil '$safeUser' y SSH habilitado." -ForegroundColor Green
}

$metaDataFinal = $null
if ($isTrixieSeed) {
    $rawMeta = if (Test-Path $metaDataFile) { Get-Content $metaDataFile -Raw -ErrorAction SilentlyContinue } else { "" }
    if ($null -eq $rawMeta) { $rawMeta = "" }
    $rawMeta = $rawMeta -replace "`r`n", "`n"
    if ($rawMeta -match '(?m)^instance-id:[ \t]*.*$') {
        $metaDataFinal = [regex]::Replace($rawMeta, '(?m)^instance-id:[ \t]*.*$', "instance-id: $newInstanceId")
    } elseif ($rawMeta.Trim() -ne "") {
        $metaDataFinal = "instance-id: $newInstanceId`n" + $rawMeta.TrimStart()
    } else {
        $metaDataFinal = "instance-id: $newInstanceId`nlocal-hostname: raspberrypi`n"
    }
    $metaDataFinal = $metaDataFinal.TrimEnd() + "`n"
    Write-FileDirect -Path $metaDataFile -Content $metaDataFinal
}

# 6. Habilitar ssh y dejar marcador inicial de telemetria
$sshFile = Join-Path $bootDir "ssh"
Write-FileDirect -Path $sshFile -Content ""
$bootStatusInit = ("STAGE=PREPARED_ON_WINDOWS`nBOARD=$BoardType`nCONNECT_MODE=$ConnectMode`nINSTALL_MODE=$InstallMode`nTRIXIE_SEED=$isTrixieSeed`n")
$bootStatusFile = Join-Path $bootDir "pi_boot_status.log"
Write-FileDirect -Path $bootStatusFile -Content $bootStatusInit

# 6b. Copiar paquete offline de .deb (xrdp + XFCE4 + dnsmasq-base) si InstallMode = Local
$sdDebDir = Join-Path $bootDir "offline_debs"
$copiedDebRecords = @()
if ($InstallMode -eq "Local") {
    $resolvedDebDir = if ($OfflineDebsDir -and (Test-Path $OfflineDebsDir)) {
        $OfflineDebsDir
    } elseif ($PSScriptRoot -and (Test-Path (Join-Path $PSScriptRoot "offline_debs"))) {
        Join-Path $PSScriptRoot "offline_debs"
    } else { $null }

    if ($resolvedDebDir) {
        $debFiles = @(Get-ChildItem -LiteralPath $resolvedDebDir -Filter "*.deb" -ErrorAction SilentlyContinue)
        if ($debFiles.Count -gt 0) {
            $needBytes = ($debFiles | Measure-Object -Property Length -Sum).Sum
            $bootVol = Get-Volume -DriveLetter $bootLetter -ErrorAction SilentlyContinue
            if ($bootVol -and $bootVol.SizeRemaining -lt ($needBytes + 10MB)) {
                $freeMb = [math]::Round($bootVol.SizeRemaining / 1MB, 1)
                $needMb = [math]::Round($needBytes / 1MB, 1)
                Write-Host "[!] Espacio insuficiente en ${bootLetter}: ($freeMb MB libres, se requieren $needMb MB)." -ForegroundColor Red
                exit 1
            }
            Write-Host "[*] Copiando $($debFiles.Count) paquetes offline (xrdp + XFCE4) directo a $sdDebDir..." -ForegroundColor Cyan
            New-Item -ItemType Directory -Path $sdDebDir -Force | Out-Null
            Get-ChildItem -LiteralPath $sdDebDir -Filter "*.deb" -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
            foreach ($df in $debFiles) {
                $bytes = [System.IO.File]::ReadAllBytes($df.FullName)
                $dst = Join-Path $sdDebDir $df.Name
                Write-BytesDirect -Path $dst -Bytes $bytes
                $copiedDebRecords += [PSCustomObject]@{ Dst = $dst; Bytes = $bytes }
            }
            Write-Host "[OK] Paquetes offline copiados en la SD (0 internet requerido al arrancar la Pi)." -ForegroundColor Green
        }
    }
} elseif (Test-Path $sdDebDir) {
    Remove-Item $sdDebDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 7. Vaciar cache de volumen, releer SHA-256 y vigilar Event ID 7/51/153 tras escribir
try { Write-VolumeCache -DriveLetter ([char]$bootLetter[0]) -ErrorAction SilentlyContinue } catch {}

try {
    Test-FileReadback -Path $cfgFile -ExpectedContent $cfgUpdated
    Test-FileReadback -Path $cmdFile -ExpectedContent $cmdFinal
    Test-FileReadback -Path $piWifiEnvFile -ExpectedContent $piWifiEnvBody
    Test-FileReadback -Path $piInstallFile -ExpectedContent $piInstallBody
    if ($firstRunCheckFile -and $null -ne $firstRunCheckBody) {
        Test-FileReadback -Path $firstRunCheckFile -ExpectedContent $firstRunCheckBody
    }
    Test-FileReadback -Path $userDataFile -ExpectedContent $userDataFinal
    if ($null -ne $metaDataFinal) { Test-FileReadback -Path $metaDataFile -ExpectedContent $metaDataFinal }
    Test-FileReadback -Path $sshFile -ExpectedContent "" -AllowEmpty
    Test-FileReadback -Path $bootStatusFile -ExpectedContent $bootStatusInit
    foreach ($rec in $copiedDebRecords) {
        Test-BytesReadback -Path $rec.Dst -ExpectedBytes $rec.Bytes
    }
} catch {
    Write-PrepLog "ERROR readback: $($_.Exception.Message)"
    Write-Host "[!] Error de verificacion al releer la microSD: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "    Posible fallo del adaptador USB o microSD. No la retires sin revisar!" -ForegroundColor Yellow
    exit 1
}

$writeErrors = Get-RecentDiskErrors -Since $writeStart.AddSeconds(-2) -DiskNumber $diskNumber
if ($writeErrors.Count -gt 0) {
    Write-PrepLog "ALERTA HARDWARE Event ID $($writeErrors[0].Id) count=$($writeErrors.Count) Disk=$diskNumber"
    Write-Host "[!] ALERTA HARDWARE: Windows registro $($writeErrors.Count) error(es) de escritura (Event ID $($writeErrors[0].Id)) en Disk $diskNumber al guardar!" -ForegroundColor Red
    Write-Host "    Cambia de adaptador USB o microSD antes de ponerla en la Raspberry Pi." -ForegroundColor Yellow
    exit 1
}

Write-PrepLog "Readback SHA-256 OK | DiskErrors=0 | DebsCount=$($copiedDebRecords.Count)"
# 8. Expulsion fisica USB confirmada (nunca dice [OK] si Windows sigue montando la letra)
$ejectResult = Invoke-SafeEjectSd -DriveLetter $bootLetter -DiskNumber $diskNumber
while (-not $ejectResult.Success) {
    Write-PrepLog "Eject failed veto=$($ejectResult.Veto)"
    Write-Host ""
    Write-Host "[!] Archivos verificados por SHA-256, pero Windows no pudo expulsar ${bootLetter}: aun ($($ejectResult.Veto))." -ForegroundColor Yellow
    $ans = Read-Host "    Cierra ventanas abiertas en ${bootLetter}: y presiona ENTER para reintentar expulsion (o escribe 'omitir')"
    if ($ans -eq "omitir") {
        Write-PrepLog "Eject skipped manually by user"
        Write-Host "[!] Usa 'Quitar hardware de forma segura' en el reloj de Windows antes de sacar la SD!" -ForegroundColor Yellow
        exit 0
    }
    $ejectResult = Invoke-SafeEjectSd -DriveLetter $bootLetter -DiskNumber $diskNumber
}

Write-PrepLog "MicroSD configurada y expulsada OK (${bootLetter}:)"
Write-Host "[OK] MicroSD verificada (SHA-256 + 0 errores de disco) y expulsada de forma segura (${bootLetter}:)!" -ForegroundColor Green
exit 0
