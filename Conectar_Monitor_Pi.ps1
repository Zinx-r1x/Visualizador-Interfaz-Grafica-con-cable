# Conectar_Monitor_Pi.ps1 - Plug & Play Blindado (Raspberry Pi 3/4/5 y Orange Pi 5B Ubuntu)
param(
    [string]$ProfilePath = "",
    [switch]$ProvisionOrangePi,
    [switch]$RepairUsbWindows,
    [switch]$VerifyEnvironment,
    [switch]$ExportDiagnostics
)

$target = $null
$DriverUrl = "https://github.com/raspberrypi/rpi-usb-gadget/releases/latest/download/rpi-usb-gadget-driver-setup.exe"
$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($ProfilePath) { Split-Path -Parent $ProfilePath } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }
$LogDir = Join-Path $ScriptDir "logs"
$script:LogLines = New-Object System.Collections.Generic.List[string]
$script:SnapshotTaken = $false
$script:SessionStamp = Get-Date -Format "yyyyMMdd_HHmmss"
$script:PiGadgetPrefixes = @('USB\VID_2E8A&PID_0013*', 'USB\VID_0525&PID_A4A2*', 'USB\VID_1D6B&PID_0104*')

function Test-IsPiGadgetId([string]$InstanceId) {
    if (-not $InstanceId) { return $false }
    foreach ($pat in $script:PiGadgetPrefixes) {
        if ($InstanceId -like $pat) { return $true }
    }
    return $false
}

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    try {
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $script:LogLines.Add("[$ts] [$Level] $Message")
    } catch {}
}

function Write-Ui {
    param([string]$Message, [string]$Color = "Gray", [string]$Level = "INFO")
    Write-Host $Message -ForegroundColor $Color
    Write-Log -Message $Message -Level $Level
}

# Cargar perfil guardado (BoardType: Pi3/Pi4_5/OrangePi5B/Auto, ConnectMode: Ethernet/AP/USB/Auto, PiUser, PiPass, LastHost, ApSsid, ApPass)
$profileFile = if ($ProfilePath) { $ProfilePath } else { Join-Path $ScriptDir "profile.json" }
$profile = @{
    BoardType   = "Auto"
    ConnectMode = "Auto"
    PiUser      = "pi"
    PiPass      = ""
    LastHost    = ""
    ApSsid      = ""
    ApPass      = ""
}
if (Test-Path $profileFile) {
    try {
        $loaded = Get-Content $profileFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($loaded.BoardType)   { $profile.BoardType   = $loaded.BoardType }
        if ($loaded.ConnectMode) { $profile.ConnectMode = $loaded.ConnectMode }
        if ($loaded.PiUser)      { $profile.PiUser      = $loaded.PiUser }
        if ($loaded.PiPass)      { $profile.PiPass      = $loaded.PiPass }
        if ($loaded.LastHost)    { $profile.LastHost    = $loaded.LastHost }
        if ($loaded.ApSsid)      { $profile.ApSsid      = $loaded.ApSsid }
        if ($loaded.ApPass)      { $profile.ApPass      = $loaded.ApPass }
    } catch {}
}

$boardLabel = switch ($profile.BoardType) {
    "OrangePi5B" { "Orange Pi 5B" }
    "Pi3"        { "Raspberry Pi 3" }
    default      { "Raspberry Pi" }
}

function Save-Profile {
    try {
        $json = $profile | ConvertTo-Json -Compress
        [System.IO.File]::WriteAllText($profileFile, $json, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Test-TcpPort($ip, $port, $timeoutMs = 1200) {
    try {
        $ipObj = $null
        if ([System.Net.IPAddress]::TryParse($ip, [ref]$ipObj)) {
            $client = New-Object System.Net.Sockets.TcpClient($ipObj.AddressFamily)
            $ar = $client.BeginConnect($ipObj, $port, $null, $null)
        } else {
            $client = New-Object System.Net.Sockets.TcpClient([System.Net.Sockets.AddressFamily]::InterNetworkV6)
            $client.Client.DualMode = $true
            $ar = $client.BeginConnect($ip, $port, $null, $null)
        }
        $ok = $ar.AsyncWaitHandle.WaitOne($timeoutMs, $false)
        if ($ok -and $client.Connected) {
            $client.EndConnect($ar)
            $client.Close()
            return $true
        }
        $client.Close()
    } catch {}
    return $false
}

function Resolve-HostToIp($hostName) {
    $candidates = @($hostName)
    if ($hostName -notmatch '\.') { $candidates += "$hostName.local" }
    foreach ($c in $candidates) {
        try {
            $addrs = [System.Net.Dns]::GetHostAddresses($c)
            if ($addrs) {
                $v4 = $addrs | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                if ($v4) { return $v4.IPAddressToString }
                return $addrs[0].IPAddressToString
            }
        } catch {}
    }
    return $null
}

function Find-AdapterTarget($ifIndex, $label) {
    $selfV4 = @(Get-NetIPAddress -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue)
    $selfIps = @((Get-NetIPAddress -InterfaceIndex $ifIndex -ErrorAction SilentlyContinue).IPAddress)

    # 1. Probar IP gateway/punto .1 directo en subredes privadas locales (ej. 10.55.0.1 de usb0 / gadget)
    foreach ($s4 in $selfV4) {
        if ($s4.IPAddress -match '^(\d+\.\d+\.\d+)\.\d+$' -and $s4.IPAddress -notlike '169.254.*') {
            $gwCand = "$($Matches[1]).1"
            if ($gwCand -notin $selfIps) {
                if ((Test-TcpPort $gwCand 3389 550) -or (Test-TcpPort $gwCand 22 550)) {
                    Write-Host "[OK] Conectado por $label (IPv4 directo): $gwCand" -ForegroundColor Green
                    return $gwCand
                }
            }
        }
    }

    # 2. Revisar vecinos ARP IPv4 primero (mas rapido y estable en mstsc.exe Windows 10/11 que IPv6 literal)
    $nbrs4 = Get-NetNeighbor -InterfaceIndex $ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object {
        $_.State -in @('Reachable', 'Stale', 'Delay') -and
        $_.IPAddress -notmatch '^(224\.|239\.|255\.|169\.254\.255\.255|169\.254\.169\.254|\.255$)' -and
        $_.IPAddress -notin $selfIps -and
        $_.IPAddress -notmatch '\.255$'
    }
    foreach ($n4 in $nbrs4) {
        if ((Test-TcpPort $n4.IPAddress 3389 600) -or (Test-TcpPort $n4.IPAddress 22 600)) {
            Write-Host "[OK] Conectado por $label (IPv4): $($n4.IPAddress)" -ForegroundColor Green
            return $n4.IPAddress
        }
    }

    # 3. Respaldo IPv6 link-local multicast
    try { ping -6 -n 1 -w 300 "ff02::1%$ifIndex" | Out-Null } catch {}
    $nbrs6 = Get-NetNeighbor -InterfaceIndex $ifIndex -AddressFamily IPv6 -ErrorAction SilentlyContinue | Where-Object {
        $_.State -in @('Reachable', 'Stale', 'Delay') -and
        $_.IPAddress -like 'fe80::*' -and
        $_.LinkLayerAddress -ne '00-00-00-00-00-00' -and
        $_.IPAddress -notin $selfIps
    }
    foreach ($n6 in $nbrs6) {
        $cand6 = "$($n6.IPAddress)%$ifIndex"
        if ((Test-TcpPort $cand6 3389 600) -or (Test-TcpPort $cand6 22 600)) {
            Write-Host "[OK] Conectado por $label (IPv6 directo): $cand6" -ForegroundColor Green
            return $cand6
        }
    }
    return $null
}

function Get-ActiveInternetAdapter($excludeIfIndex) {
    $routes = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceIndex -ne $excludeIfIndex -and $_.NextHop -ne '0.0.0.0' } |
        Sort-Object { $_.RouteMetric + $_.InterfaceMetric }
    foreach ($r in $routes) {
        $ad = Get-NetAdapter -InterfaceIndex $r.InterfaceIndex -ErrorAction SilentlyContinue
        if ($ad -and $ad.Status -eq 'Up' -and $ad.InterfaceDescription -notmatch 'Wi-Fi Direct|RNDIS|Raspberry Pi|Loopback|Pseudo') {
            return $ad
        }
    }
    return $null
}

function Enable-EthernetIcsIfOnline($wiredAdapter) {
    $inetAdapter = Get-ActiveInternetAdapter -excludeIfIndex $wiredAdapter.ifIndex
    if (-not $inetAdapter) { return $false }

    $sa = Get-Service -Name SharedAccess -ErrorAction SilentlyContinue
    $hasIcsIp = (Get-NetIPAddress -InterfaceIndex $wiredAdapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -eq '192.168.137.1' })
    if ($sa -and $sa.Status -eq 'Running' -and $hasIcsIp) {
        return $true
    }

    Write-Host "[*] Detecte internet en '$($inetAdapter.Name)'. Compartiendolo hacia $boardLabel por '$($wiredAdapter.Name)' (acepta Administrador)..." -ForegroundColor Cyan
    $pubName = $inetAdapter.Name -replace "'", "''"
    $privName = $wiredAdapter.Name -replace "'", "''"
    $icsCmd = @"
`$m = New-Object -ComObject HNetCfg.HNetShare
`$pub = `$null; `$priv = `$null
foreach (`$c in @(`$m.EnumEveryConnection)) {
    try { `$m.INetSharingConfigurationForINetConnection(`$c).DisableSharing() } catch {}
    `$p = `$m.NetConnectionProps(`$c)
    if (`$p.Name -eq '$pubName') { `$pub = `$c }
    if (`$p.Name -eq '$privName') { `$priv = `$c }
}
if (`$pub -and `$priv) {
    `$m.INetSharingConfigurationForINetConnection(`$pub).EnableSharing(0)
    `$m.INetSharingConfigurationForINetConnection(`$priv).EnableSharing(1)
}
"@
    try {
        Start-Process powershell.exe -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", $icsCmd)
        Start-Sleep -Seconds 3
        return $true
    } catch {
        Write-Host "[i] Continuando en modo directo sin internet compartido." -ForegroundColor Yellow
        return $false
    }
}

function Register-BoardWifiProfile {
    param([string]$Ssid, [string]$Pass)
    if (-not $Ssid -or -not $Pass -or $Pass.Length -lt 8) { return $false }
    $escSsid = [System.Security.SecurityElement]::Escape($Ssid)
    $escPass = [System.Security.SecurityElement]::Escape($Pass)
    $xml = @"
<?xml version="1.0"?>
<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">
    <name>$escSsid</name>
    <SSIDConfig>
        <SSID>
            <name>$escSsid</name>
        </SSID>
    </SSIDConfig>
    <connectionType>ESS</connectionType>
    <connectionMode>auto</connectionMode>
    <MSM>
        <security>
            <authEncryption>
                <authentication>WPA2PSK</authentication>
                <encryption>AES</encryption>
                <useOneX>false</useOneX>
            </authEncryption>
            <sharedKey>
                <keyType>passPhrase</keyType>
                <protected>false</protected>
                <keyMaterial>$escPass</keyMaterial>
            </sharedKey>
        </security>
    </MSM>
</WLANProfile>
"@
    $tmpXml = Join-Path $env:TEMP ("pimon_wifi_" + [guid]::NewGuid().ToString("N") + ".xml")
    try {
        [System.IO.File]::WriteAllText($tmpXml, $xml, [System.Text.UTF8Encoding]::new($false))
        $null = (& netsh wlan add profile filename="$tmpXml" user=current 2>$null | Out-String)
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        Remove-Item $tmpXml -Force -ErrorAction SilentlyContinue
    }
}

function Connect-BoardWifiAp {
    param([string]$Ssid, [string]$Pass)
    $res = @{ FoundSsid = $false; Connected = $false; HasWifiAdapter = $false }
    try {
        $ifOut = (& netsh wlan show interfaces 2>$null | Out-String)
        if ($ifOut -and $ifOut -notmatch 'There is no wireless interface|No hay ninguna interfaz inal') {
            $res.HasWifiAdapter = $true
        }
        if (-not $res.HasWifiAdapter -or -not $Ssid) { return $res }

        if ($ifOut -match ("(?mi)^\s*SSID\s*:\s*" + [regex]::Escape($Ssid) + "\s*$")) {
            $res.FoundSsid = $true
            $res.Connected = $true
            return $res
        }

        $netsOut = (& netsh wlan show networks 2>$null | Out-String)
        if ($netsOut -match ("(?mi)^\s*SSID\s+\d+\s*:\s*" + [regex]::Escape($Ssid) + "\s*$")) {
            $res.FoundSsid = $true
            $null = Register-BoardWifiProfile -Ssid $Ssid -Pass $Pass
            $null = (& netsh wlan connect name="$Ssid" 2>$null | Out-String)
            if ($LASTEXITCODE -eq 0) { $res.Connected = $true }
        }
    } catch {}
    return $res
}

function Find-PiByMdnsOrArp {
    $mdnsCandidates = @()
    if ($profile.PiUser) {
        $mdnsCandidates += "$($profile.PiUser).local"
        $mdnsCandidates += $profile.PiUser
    }
    if ($profile.BoardType -in @("OrangePi5B", "Auto")) {
        $mdnsCandidates += @("orangepi5b.local", "orangepi5b", "orangepi.local", "orangepi")
    }
    if ($profile.BoardType -ne "OrangePi5B") {
        $mdnsCandidates += "raspberrypi.local"
    }
    if ($profile.LastHost) {
        $mdnsCandidates += $profile.LastHost
        if ($profile.LastHost -notmatch '\.') { $mdnsCandidates += "$($profile.LastHost).local" }
    }
    foreach ($h in ($mdnsCandidates | Select-Object -Unique)) {
        try {
            $addrs = [System.Net.Dns]::GetHostAddresses($h)
            if ($addrs) {
                $v4 = $addrs | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
                $cand = if ($v4) { $v4.IPAddressToString } else { $addrs[0].IPAddressToString }
                if ((Test-TcpPort $cand 3389 700) -or (Test-TcpPort $cand 22 700)) {
                    Write-Host "[OK] Encontrada por red/mDNS ($h): $cand" -ForegroundColor Green
                    return $cand
                }
            }
        } catch {}
    }
    if ($profile.BoardType -ne "OrangePi5B") {
        foreach ($line in (arp -a)) {
            if ($line -match '([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\s+(b8-27-eb|dc-a6-32|e4-5f-01|28-cd-c1|d8-3a-dd|2c-cf-67)') {
                $cand = $Matches[1]
                if ((Test-TcpPort $cand 3389 600) -or (Test-TcpPort $cand 22 600)) {
                    Write-Host "[OK] Encontrada por MAC Raspberry Pi en ARP: $cand" -ForegroundColor Green
                    return $cand
                }
            }
        }
    }
    return $null
}

function Get-OrangePiSetupScript($apSsid, $apPass, $debsDir = "") {
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $ssidB64 = if ($apSsid) { [Convert]::ToBase64String($utf8.GetBytes($apSsid)) } else { "" }
    $passB64 = if ($apPass) { [Convert]::ToBase64String($utf8.GetBytes($apPass)) } else { "" }

    $sh = @'
#!/bin/bash
set -e

TARGET_USER="${SUDO_USER:-$(logname 2>/dev/null || whoami)}"
AP_SSID=$(printf '%s' '__AP_SSID_B64__' | base64 -d 2>/dev/null || true)
AP_PASS=$(printf '%s' '__AP_PASS_B64__' | base64 -d 2>/dev/null || true)
DEBS_DIR="__OPI_DEBS_DIR__"

export DEBIAN_FRONTEND=noninteractive

echo "[*] Verificando e instalando xrdp + xorgxrdp + mDNS/AP en Orange Pi 5B..."
NEED_INSTALL=0
for pkg in xrdp xorgxrdp dnsmasq-base avahi-daemon; do
  if ! dpkg -s "$pkg" >/dev/null 2>&1; then
    NEED_INSTALL=1
    break
  fi
done
if [ "$NEED_INSTALL" -eq 1 ]; then
  if [ -n "$DEBS_DIR" ] && [ -d "$DEBS_DIR" ] && ls "$DEBS_DIR"/*.deb >/dev/null 2>&1; then
    echo "[*] Instalando paquetes offline desde $DEBS_DIR (0 internet requerido)..."
    for deb in "$DEBS_DIR"/*.deb; do
      [ -f "$deb" ] || continue
      p=$(dpkg-deb -f "$deb" Package 2>/dev/null || true)
      v=$(dpkg-deb -f "$deb" Version 2>/dev/null || true)
      [ -n "$p" ] || continue
      cur=$(dpkg-query -W -f='${Status}\t${Version}' "$p" 2>/dev/null || true)
      case "$cur" in
        *"install ok installed"*)
          iv=$(printf '%s' "$cur" | awk -F'\t' '{print $2}')
          if [ -n "$iv" ] && dpkg --compare-versions "$iv" ge "$v" 2>/dev/null; then
            rm -f "$deb"
          fi
          ;;
      esac
    done
    if ls "$DEBS_DIR"/*.deb >/dev/null 2>&1; then
      dpkg -i --force-confdef --force-confold "$DEBS_DIR"/*.deb || true
      dpkg --configure -a --force-confdef --force-confold || true
    fi
    rm -rf "$DEBS_DIR"
  fi
  STILL_MISSING=0
  for pkg in xrdp xorgxrdp dnsmasq-base avahi-daemon; do
    if ! dpkg -s "$pkg" >/dev/null 2>&1; then
      STILL_MISSING=1
      break
    fi
  done
  if [ "$STILL_MISSING" -eq 1 ] || ! dpkg --audit >/dev/null 2>&1; then
    echo "[*] Completando dependencias restantes via apt-get..."
    apt-get update -y
    apt-get install -f -y || true
    apt-get install -y xrdp xorgxrdp dnsmasq-base avahi-daemon
  fi
fi
adduser xrdp ssl-cert >/dev/null 2>&1 || true

# 1. Desactivar autologin local para que Ubuntu GNOME en HDMI (:0) no bloquee la sesion RDP (:10)
for f in /etc/lightdm/lightdm.conf /etc/lightdm/lightdm.conf.d/*.conf; do
  [ -f "$f" ] || continue
  sed -i 's/^[[:space:]]*autologin-user=/#autologin-user=/' "$f" 2>/dev/null || true
done
for gf in /etc/gdm3/custom.conf /etc/gdm3/daemon.conf; do
  [ -f "$gf" ] || continue
  sed -i -E 's/^[[:space:]]*AutomaticLoginEnable[[:space:]]*=.*/AutomaticLoginEnable = false/' "$gf" 2>/dev/null || true
  sed -i -E 's/^[[:space:]]*AutomaticLogin[[:space:]]*=/#AutomaticLogin=/' "$gf" 2>/dev/null || true
done

# 2. Configurar startwm.sh y .xsessionrc (GNOME clasico de Ubuntu si existe, o XFCE si aplica)
cat <<'WMEOF' > /etc/xrdp/startwm.sh
#!/bin/sh
unset DBUS_SESSION_BUS_ADDRESS
unset XDG_RUNTIME_DIR
if [ -r /etc/profile ]; then
  . /etc/profile
fi
if command -v gnome-shell >/dev/null 2>&1 && { [ -e /usr/share/xsessions/ubuntu-xorg.desktop ] || [ -e /usr/share/xsessions/ubuntu.desktop ]; }; then
  export GNOME_SHELL_SESSION_MODE=ubuntu
  export XDG_CURRENT_DESKTOP=ubuntu:GNOME
  export XDG_CONFIG_DIRS=/etc/xdg/xdg-ubuntu:/etc/xdg
  test -x /etc/X11/Xsession && exec /etc/X11/Xsession
  exec /bin/sh /etc/X11/Xsession
elif command -v startxfce4 >/dev/null 2>&1; then
  exec startxfce4
else
  test -x /etc/X11/Xsession && exec /etc/X11/Xsession
  exec /bin/sh /etc/X11/Xsession
fi
WMEOF
chmod +x /etc/xrdp/startwm.sh

if [ -n "$TARGET_USER" ] && [ -d "/home/$TARGET_USER" ]; then
  if command -v gnome-shell >/dev/null 2>&1; then
    cat <<'XSEOF' > "/home/$TARGET_USER/.xsessionrc"
export GNOME_SHELL_SESSION_MODE=ubuntu
export XDG_CURRENT_DESKTOP=ubuntu:GNOME
export XDG_CONFIG_DIRS=/etc/xdg/xdg-ubuntu:/etc/xdg
XSEOF
    chown "$TARGET_USER:$TARGET_USER" "/home/$TARGET_USER/.xsessionrc" 2>/dev/null || true
  fi
fi

# 3. Evitar conflicto de DRM/Mali en xorgxrdp y popups polkit (colord / apagado) en GNOME por RDP
if [ -f /etc/X11/xrdp/xorg.conf ]; then
  if grep -q 'Option "DRMDevice"' /etc/X11/xrdp/xorg.conf; then
    sed -i 's|Option "DRMDevice".*|Option "DRMDevice" ""|' /etc/X11/xrdp/xorg.conf 2>/dev/null || true
  else
    sed -i '/Driver "xrdpdev"/a\    Option "DRMDevice" ""' /etc/X11/xrdp/xorg.conf 2>/dev/null || true
  fi
fi

mkdir -p /etc/polkit-1/localauthority/50-local.d
cat <<'PKEOF' > /etc/polkit-1/localauthority/50-local.d/45-allow-colord.pkla
[Allow Colord all Users]
Identity=unix-user:*
Action=org.freedesktop.color-manager.create-device;org.freedesktop.color-manager.create-profile;org.freedesktop.color-manager.delete-device;org.freedesktop.color-manager.delete-profile;org.freedesktop.color-manager.modify-device;org.freedesktop.color-manager.modify-profile;org.freedesktop.login1.power-off;org.freedesktop.login1.power-off-multiple-sessions
ResultAny=yes
ResultInactive=yes
ResultActive=yes
PKEOF

# 4. Ajustes RDP de baja latencia y Wi-Fi sin ahorro de energia
sed -i 's/^max_bpp=.*/max_bpp=16/; s/^tcp_nodelay=.*/tcp_nodelay=true/; s/^use_compression=.*/use_compression=yes/; s/^crypt_level=.*/crypt_level=low/; s/^bitmap_cache=.*/bitmap_cache=true/' /etc/xrdp/xrdp.ini 2>/dev/null || true
grep -q '^tcp_send_buffer_bytes=' /etc/xrdp/xrdp.ini 2>/dev/null || sed -i '/^\[Globals\]/a tcp_send_buffer_bytes=4194304' /etc/xrdp/xrdp.ini 2>/dev/null || true

mkdir -p /etc/NetworkManager/conf.d
cat <<'NMEOF' > /etc/NetworkManager/conf.d/wifi-low-latency.conf
[connection]
wifi.powersave = 2
NMEOF

# 5. Red directa Ethernet (ICS/link-local) + AP (Hotspot del PC + respaldo offline)
if command -v nmcli >/dev/null 2>&1; then
  ETH_IF=$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="ethernet"{print $1; exit}')
  if [ -n "$ETH_IF" ]; then
    nmcli con show eth-direct >/dev/null 2>&1 || nmcli con add type ethernet ifname "$ETH_IF" con-name eth-direct ipv4.method link-local ipv6.method link-local connection.autoconnect yes connection.autoconnect-priority -10 >/dev/null 2>&1 || true
  fi
  nmcli -t -f NAME,TYPE con show 2>/dev/null | awk -F: '$2=="802-3-ethernet" && $1!="eth-direct" {print $1}' | while IFS= read -r ec; do
    nmcli con modify "$ec" ipv4.dhcp-timeout 8 >/dev/null 2>&1 || true
  done

  WIFI_IF=$(nmcli -t -f DEVICE,TYPE dev 2>/dev/null | awk -F: '$2=="wifi"{print $1; exit}')
  if [ -n "$WIFI_IF" ]; then
    rfkill unblock wifi >/dev/null 2>&1 || true
    nmcli radio wifi on >/dev/null 2>&1 || true
    nmcli con delete laptop-ap >/dev/null 2>&1 || true
    OPI_START_AP_NOW=0
    if [ -n "$AP_SSID" ] && [ -n "$AP_PASS" ]; then
      FB_SSID="$AP_SSID"
      FB_PASS="$AP_PASS"
      AP_PRIO=200
      OPI_START_AP_NOW=1
      nmcli con delete pi-fallback-ap >/dev/null 2>&1 || true
      if nmcli con add type wifi ifname "$WIFI_IF" con-name pi-fallback-ap autoconnect yes ssid "$FB_SSID" >/dev/null 2>&1; then
        nmcli con modify pi-fallback-ap 802-11-wireless.mode ap 802-11-wireless.band bg 802-11-wireless.channel 6 wifi-sec.key-mgmt wpa-psk wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp wifi-sec.psk "$FB_PASS" ipv4.method shared ipv4.addresses 192.168.50.1/24 ipv6.method disabled connection.autoconnect-priority "$AP_PRIO" >/dev/null 2>&1 || true
      fi
      iw dev "$WIFI_IF" set power_save off 2>/dev/null || true
    else
      nmcli con delete pi-fallback-ap >/dev/null 2>&1 || true
    fi
  fi
fi

# 6. Boton seguro de apagado para proteger la eMMC
mkdir -p /usr/share/applications
cat <<'PWREOF' > /usr/share/applications/apagar-opi.desktop
[Desktop Entry]
Version=1.0
Type=Application
Name=Apagar Orange Pi 5B
Comment=Apagar de forma segura
Exec=sh -c "sync && (sudo -n systemctl poweroff || systemctl poweroff)"
Icon=system-shutdown
Terminal=false
Categories=System;
PWREOF
chmod 0755 /usr/share/applications/apagar-opi.desktop
if [ -n "$TARGET_USER" ] && [ -d "/home/$TARGET_USER" ]; then
  for ddir in "/home/$TARGET_USER/Desktop" "/home/$TARGET_USER/Escritorio"; do
    [ -d "$ddir" ] || continue
    cp /usr/share/applications/apagar-opi.desktop "$ddir/Apagar_Orange_Pi.desktop" 2>/dev/null || true
    chmod 0755 "$ddir/Apagar_Orange_Pi.desktop" 2>/dev/null || true
    chown "$TARGET_USER:$TARGET_USER" "$ddir/Apagar_Orange_Pi.desktop" 2>/dev/null || true
  done
fi

systemctl enable --now avahi-daemon >/dev/null 2>&1 || true
systemctl enable --now xrdp
systemctl restart xrdp

if who | grep -Eq "^$TARGET_USER[[:space:]]+(:0|tty[0-9]+)"; then
  echo "[!] IMPORTANTE: '$TARGET_USER' tiene sesion local abierta en el HDMI ahora mismo."
  echo "    Cierra sesion en el HDMI (o ejecuta 'sudo reboot') antes de abrir la pantalla en el laptop."
fi
if [ "${OPI_START_AP_NOW:-0}" = "1" ]; then
  nohup sh -c 'sleep 2; nmcli con up pi-fallback-ap >/dev/null 2>&1 || true' >/dev/null 2>&1 &
fi
echo "[OK] Orange Pi 5B configurada para Monitor Laptop!"
'@
    return ($sh -replace '__AP_SSID_B64__', $ssidB64 -replace '__AP_PASS_B64__', $passB64 -replace '__OPI_DEBS_DIR__', $debsDir -replace "`r`n", "`n")
}

function Invoke-RemoteBashScript($targetHost, $user, $bashScript, $bannerText, $identityFile = "", $preCmd = "", $postCmd = "") {
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        Write-Ui "[!] Este PC Windows no tiene cliente OpenSSH (ssh.exe) instalado." "Red" "ERROR"
        Write-Host "    En Windows 10/11 abre PowerShell como Admin y ejecuta: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0" -ForegroundColor Yellow
        return $false
    }
    $shB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes(($bashScript -replace "`r`n", "`n")))
    Write-Host $bannerText -ForegroundColor Cyan
    if (-not $identityFile) {
        Write-Host "    (Te pedira la clave SSH / sudo de '$user' una vez)." -ForegroundColor Gray
    } else {
        Write-Host "    (Si sudo lo solicita, escribe tu clave de '$user' para aplicar permisos)." -ForegroundColor Gray
    }
    $sshArgs = @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL", "-o", "ConnectTimeout=10")
    if ($identityFile -and (Test-Path $identityFile)) { $sshArgs += @("-i", $identityFile) }
    $remoteCmd = "${preCmd}printf '%s' '$shB64' | base64 -d > /tmp/pimon_setup.sh && sudo bash /tmp/pimon_setup.sh; rc=`$?; rm -f /tmp/pimon_setup.sh; ${postCmd}exit `$rc"
    $sshArgs += @("-t", "$user@$targetHost", $remoteCmd)
    & ssh.exe @sshArgs
    return ($LASTEXITCODE -eq 0)
}

function Install-OrangePiMonitorRemote($targetHost, $profileObj) {
    $u = if ($profileObj.PiUser) { $profileObj.PiUser } else { "orangepi" }
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        Write-Ui "[!] Este PC Windows no tiene cliente OpenSSH (ssh.exe) instalado." "Red" "ERROR"
        return $false
    }

    $opiDebRoot = Join-Path $ScriptDir "offline_debs_ubuntu"
    $hasOfflineRepo = (Test-Path $opiDebRoot) -and (@(Get-ChildItem -LiteralPath $opiDebRoot -Directory -ErrorAction SilentlyContinue).Count -gt 0)
    if (-not $hasOfflineRepo) {
        $sh = Get-OrangePiSetupScript -apSsid $profileObj.ApSsid -apPass $profileObj.ApPass
        return (Invoke-RemoteBashScript -targetHost $targetHost -user $u -bashScript $sh -bannerText "[*] Configurando xrdp (Ubuntu) + red + energia en Orange Pi 5B ($u@$targetHost)...")
    }

    $uid = [guid]::NewGuid().ToString("N")
    $ephemKey = Join-Path $env:TEMP "pimon_k_$uid"
    $probeOut = Join-Path $env:TEMP "pimon_probe_$uid.txt"
    $tmpTar = Join-Path $env:TEMP "pimon_debs_$uid.tar"
    try {
        if (Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue) {
            Start-Process -FilePath "ssh-keygen.exe" -ArgumentList @("-t", "ed25519", "-N", '""', "-f", $ephemKey, "-q") -NoNewWindow -Wait -ErrorAction SilentlyContinue
        }
        $pubB64 = ""
        if (Test-Path "$ephemKey.pub") {
            $pubTxt = (Get-Content "$ephemKey.pub" -Raw -ErrorAction SilentlyContinue).Trim()
            if ($pubTxt) { $pubB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pubTxt)) }
        }

        Write-Host "[*] Detectando version Ubuntu y paquetes en Orange Pi 5B ($u@$targetHost)..." -ForegroundColor Cyan
        Write-Host "    (Te pedira la clave SSH de '$u' una vez)." -ForegroundColor Gray
        $probeSh = @"
CN=`$(grep -m1 '^VERSION_CODENAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')
ARCH=`$(dpkg --print-architecture 2>/dev/null || uname -m)
NEED=0
for pkg in xrdp xorgxrdp dnsmasq-base avahi-daemon; do dpkg -s "`$pkg" >/dev/null 2>&1 || NEED=1; done
if [ -n '$pubB64' ]; then
  mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
  PK=`$(printf '%s' '$pubB64' | base64 -d 2>/dev/null || true)
  [ -n "`$PK" ] && printf '%s pimon_tmp\n' "`$PK" >> ~/.ssh/authorized_keys
fi
echo "PIMON_PROBE:`${CN}:`${ARCH}:`${NEED}"
"@ -replace "`r`n", "`n"
        $probeB64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($probeSh))
        & ssh.exe -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o ConnectTimeout=10 "$u@$targetHost" "printf '%s' '$probeB64' | base64 -d | sh" > $probeOut
        $probeRc = $LASTEXITCODE
        $probeRaw = if (Test-Path $probeOut) { Get-Content $probeOut -Raw -ErrorAction SilentlyContinue } else { "" }
        if ($probeRc -ne 0 -or $probeRaw -notmatch 'PIMON_PROBE:([^:\r\n]*):([^:\r\n]*):([01])') {
            Write-Log "Fallo sonda SSH Orange Pi (rc=$probeRc)" "WARN"
            return $false
        }
        $codename = $Matches[1].Trim().ToLowerInvariant()
        $arch = $Matches[2].Trim()
        $needInstall = ($Matches[3] -eq "1")
        Write-Log "Sonda Orange Pi OK: codename=$codename arch=$arch need=$needInstall"

        $remoteDebsDir = ""
        $preCmd = ""
        $postCmd = "sed -i '/ pimon_tmp$/d' ~/.ssh/authorized_keys 2>/dev/null || true; "
        if ($needInstall) {
            $suiteDir = Join-Path $opiDebRoot $codename
            if ($arch -eq "arm64" -and (Test-Path $suiteDir) -and (Get-Command scp.exe -ErrorAction SilentlyContinue)) {
                $scpArgs = @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL", "-o", "ConnectTimeout=10")
                if (Test-Path $ephemKey) { $scpArgs += @("-i", $ephemKey) }
                if (Get-Command tar.exe -ErrorAction SilentlyContinue) {
                    & tar.exe -cf $tmpTar -C $suiteDir .
                    if ($LASTEXITCODE -eq 0 -and (Test-Path $tmpTar)) {
                        Write-Host "[*] Enviando paquetes offline Ubuntu ($codename arm64) a la Orange Pi 5B..." -ForegroundColor Cyan
                        & scp.exe @scpArgs $tmpTar "${u}@${targetHost}:/tmp/pimon_debs.tar"
                        if ($LASTEXITCODE -eq 0) {
                            $remoteDebsDir = "/tmp/pimon_opi_debs"
                            $preCmd = "rm -rf /tmp/pimon_opi_debs && mkdir -p /tmp/pimon_opi_debs && tar -xf /tmp/pimon_debs.tar -C /tmp/pimon_opi_debs && rm -f /tmp/pimon_debs.tar && "
                        }
                    }
                } else {
                    $debFiles = @(Get-ChildItem -LiteralPath $suiteDir -Filter "*.deb" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
                    if ($debFiles.Count -gt 0) {
                        Write-Host "[*] Enviando $($debFiles.Count) paquetes Ubuntu ($codename arm64) directo a la Orange Pi 5B..." -ForegroundColor Cyan
                        $mkArgs = @("-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL", "-o", "ConnectTimeout=10")
                        if (Test-Path $ephemKey) { $mkArgs += @("-i", $ephemKey) }
                        & ssh.exe @mkArgs "$u@$targetHost" "rm -rf /tmp/pimon_opi_debs && mkdir -p /tmp/pimon_opi_debs"
                        if ($LASTEXITCODE -eq 0) {
                            $scpMultiArgs = @($scpArgs) + $debFiles + @("${u}@${targetHost}:/tmp/pimon_opi_debs/")
                            & scp.exe @scpMultiArgs
                            if ($LASTEXITCODE -eq 0) { $remoteDebsDir = "/tmp/pimon_opi_debs" }
                        }
                    }
                }
            } else {
                Write-Ui "[i] Ubuntu '$codename' ($arch) sin paquete offline exacto; intentara descarga online." "Yellow" "WARN"
            }
        }

        $sh = Get-OrangePiSetupScript -apSsid $profileObj.ApSsid -apPass $profileObj.ApPass -debsDir $remoteDebsDir
        $idUse = if (Test-Path $ephemKey) { $ephemKey } else { "" }
        return (Invoke-RemoteBashScript -targetHost $targetHost -user $u -bashScript $sh -bannerText "[*] Configurando xrdp (Ubuntu) + red + energia en Orange Pi 5B ($u@$targetHost)..." -identityFile $idUse -preCmd $preCmd -postCmd $postCmd)
    } finally {
        Remove-Item $ephemKey, "$ephemKey.pub", $probeOut, $tmpTar -Force -ErrorAction SilentlyContinue
    }
}

function Get-RaspberryPiSetupScript {
    return @'
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

if systemctl is-active --quiet pi-monitor-setup.service 2>/dev/null; then
  echo "[*] Esperando instalacion de 1er arranque en curso..."
  i=0
  while systemctl is-active --quiet pi-monitor-setup.service 2>/dev/null && [ "$i" -lt 24 ]; do
    sleep 5
    i=$((i + 1))
  done
fi

if command -v xrdp >/dev/null 2>&1 && systemctl is-active --quiet xrdp 2>/dev/null; then
  exit 0
fi

BOOT_DIR=""
for bd in /boot/firmware /boot; do
  if [ -d "$bd" ]; then BOOT_DIR="$bd"; break; fi
done

if [ -n "$BOOT_DIR" ] && [ -f "$BOOT_DIR/pi_install.sh" ] && [ ! -f /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml ]; then
  chmod +x "$BOOT_DIR/pi_install.sh" 2>/dev/null || true
  "$BOOT_DIR/pi_install.sh" || true
  if systemctl is-active --quiet pi-monitor-setup.service 2>/dev/null; then
    i=0
    while systemctl is-active --quiet pi-monitor-setup.service 2>/dev/null && [ "$i" -lt 24 ]; do
      sleep 5
      i=$((i + 1))
    done
  fi
fi

if command -v xrdp >/dev/null 2>&1; then
  systemctl enable --now xrdp >/dev/null 2>&1 || true
  if systemctl is-active --quiet xrdp 2>/dev/null; then exit 0; fi
fi

DEB_ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)
IS_TRIXIE=0
if grep -qiE 'trixie|VERSION_ID="?13"?' /etc/os-release 2>/dev/null; then IS_TRIXIE=1; fi

if [ "$DEB_ARCH" = "arm64" ] && [ "$IS_TRIXIE" = "1" ] && [ -n "$BOOT_DIR" ] && ls "$BOOT_DIR/offline_debs"/*.deb >/dev/null 2>&1; then
  echo "[*] Instalando xrdp + XFCE4 desde paquetes locales offline..."
  dpkg -i -E -G --force-confdef --force-confold "$BOOT_DIR/offline_debs"/*.deb || true
  dpkg --configure -a --force-confdef --force-confold || true
fi

if ! command -v xrdp >/dev/null 2>&1; then
  apt-get update -y
  apt-get install -y xrdp xorgxrdp xfce4-session xfwm4 xfce4-panel xfdesktop4 xfce4-terminal thunar dnsmasq-base
fi

adduser xrdp ssl-cert 2>/dev/null || true
raspi-config nonint do_boot_behaviour B1 2>/dev/null || true
mkdir -p /etc/NetworkManager/conf.d /etc/xdg/xfce4/xfconf/xfce-perchannel-xml
printf '[connection]\nwifi.powersave = 2\n' > /etc/NetworkManager/conf.d/wifi-low-latency.conf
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
[ -f "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" ] || cp /etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml "$HOME/.config/xfce4/xfconf/xfce-perchannel-xml/xfwm4.xml" 2>/dev/null || true
exec startxfce4
WMEOF
chmod +x /etc/xrdp/startwm.sh
sed -i 's/^max_bpp=.*/max_bpp=16/; s/^tcp_nodelay=.*/tcp_nodelay=true/; s/^use_compression=.*/use_compression=yes/; s/^crypt_level=.*/crypt_level=low/; s/^bitmap_cache=.*/bitmap_cache=true/' /etc/xrdp/xrdp.ini 2>/dev/null || true
grep -q '^tcp_send_buffer_bytes=' /etc/xrdp/xrdp.ini 2>/dev/null || sed -i '/^\[Globals\]/a tcp_send_buffer_bytes=4194304' /etc/xrdp/xrdp.ini 2>/dev/null || true
systemctl enable --now xrdp
systemctl restart xrdp
'@
}

function Install-RaspberryPiMonitorRemote($targetHost, $profileObj) {
    $u = if ($profileObj.PiUser) { $profileObj.PiUser } else { "pi" }
    $sh = Get-RaspberryPiSetupScript
    return (Invoke-RemoteBashScript -targetHost $targetHost -user $u -bashScript $sh -bannerText "[*] Verificando/instalando xrdp + XFCE4 en Raspberry Pi ($u@$targetHost)...")
}

function Show-ThrottledTelemetry($hexText) {
    if ($hexText -match '(0x[0-9a-fA-F]+)') {
        $v = try { [Convert]::ToInt32($Matches[1], 16) } catch { 0 }
        if (($v -band 0x50005) -ne 0) {
            Write-Host "[!] ALERTA HARDWARE (get_throttled=$($Matches[1])): La Raspberry Pi reporto BAJO VOLTAJE de alimentacion." -ForegroundColor Red
            Write-Host "    El puerto USB / cargador no da suficiente corriente para Pi 4. Usa cargador 5V 3A + Ethernet o mejor puerto USB-C." -ForegroundColor Yellow
            return $true
        }
    }
    return $false
}

function Show-RemoteSshDiagnostics($targetHost, $profileObj) {
    $u = if ($profileObj.PiUser) { $profileObj.PiUser } else { "pi" }
    $diagSh = @'
echo "---PI_DIAG_START---"
echo "OS=$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')"
echo "ARCH=$(dpkg --print-architecture 2>/dev/null || uname -m)"
echo "THROTTLED=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2 || echo N/A)"
echo "UDC=$(cat /sys/class/udc/*/state 2>/dev/null | tr '\n' ' ')"
echo "XRDP=$(systemctl is-active xrdp 2>/dev/null || echo inactive)"
echo "CLOUD=$(cloud-init status 2>/dev/null || echo N/A)"
echo "LOG_TAIL:"
tail -n 12 /var/log/pi-monitor-setup.log 2>/dev/null || echo "(sin /var/log/pi-monitor-setup.log)"
echo "---PI_DIAG_END---"
'@ -replace "`r`n", "`n"
    if (-not (Get-Command ssh.exe -ErrorAction SilentlyContinue)) {
        Write-Ui "[!] No se encontro ssh.exe en este Windows para diagnosticar $targetHost." "Yellow" "WARN"
        return
    }
    $b64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes($diagSh))
    Write-Host "[*] Consultando diagnostico interno en $u@$targetHost..." -ForegroundColor Cyan
    $rawOut = & ssh.exe -o StrictHostKeyChecking=no -o UserKnownHostsFile=NUL -o ConnectTimeout=8 -t "$u@$targetHost" "printf '%s' '$b64' | base64 -d | bash" 2>&1
    $txt = ($rawOut | Out-String)
    foreach ($ln in ($txt -split "`r?`n")) {
        if ($ln.Trim() -ne "") { Write-Ui "    $ln" "Gray" "INFO" }
    }
    if ($txt -match 'THROTTLED=(0x[0-9a-fA-F]+)') {
        $null = Show-ThrottledTelemetry $Matches[1]
    }
    if ($txt -match 'ARCH=([^\r\n]+)') {
        $arch = $Matches[1].Trim()
        if ($arch -ne 'arm64' -and $arch -ne 'aarch64') {
            Write-Host "[!] Sistema $arch detectado: los .deb offline requieren Raspberry Pi OS 64-bit (arm64)." -ForegroundColor Red
        }
    }
}

function Find-UsbCNetworkTarget($usbTries) {
    $rndisAdapter = $null
    $printedWait = $false
    for ($uTry = 0; $uTry -lt $usbTries; $uTry++) {
        $rndisAdapter = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
            $_.Status -eq 'Up' -and ($_.InterfaceDescription -match 'Raspberry Pi|RNDIS|Remote NDIS|USB Ethernet')
        } | Select-Object -First 1

        if ($rndisAdapter) {
            $ipInfo = Get-NetIPAddress -InterfaceIndex $rndisAdapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ipInfo -and $ipInfo.IPAddress -eq '192.168.137.1' -and $ipInfo.PrefixOrigin -eq 'Manual') {
                Write-Host "[*] Restaurando DHCP automatico en cable USB-C '$($rndisAdapter.Name)'..." -ForegroundColor Yellow
                $adapterIdx = $rndisAdapter.ifIndex
                $adapterName = $rndisAdapter.Name
                $resetCmd = "`$m = New-Object -ComObject HNetCfg.HNetShare; foreach (`$c in @(`$m.EnumEveryConnection)) { try { `$m.INetSharingConfigurationForINetConnection(`$c).DisableSharing() } catch {} }; Set-NetIPInterface -InterfaceIndex $adapterIdx -Dhcp Enabled -ErrorAction SilentlyContinue; Remove-NetIPAddress -InterfaceIndex $adapterIdx -IPAddress 192.168.137.1 -Confirm:`$false -ErrorAction SilentlyContinue; ipconfig /renew `"$adapterName`" | Out-Null"
                Start-Process powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command `"$resetCmd`"" -Wait
                Start-Sleep -Seconds 4
            }

            $ipCfg = Get-NetIPConfiguration -InterfaceIndex $rndisAdapter.ifIndex -ErrorAction SilentlyContinue
            if ($ipCfg -and $ipCfg.IPv4DefaultGateway) {
                $gwCand = $ipCfg.IPv4DefaultGateway.NextHop
                if ((Test-TcpPort $gwCand 3389 700) -or (Test-TcpPort $gwCand 22 700)) {
                    if ($printedWait) { Write-Host "" }
                    Write-Host "[OK] Conectado por cable USB-C (Gateway): $gwCand" -ForegroundColor Green
                    return @{ Target = $gwCand; Adapter = $rndisAdapter }
                }
            }
            $found = Find-AdapterTarget -ifIndex $rndisAdapter.ifIndex -label "cable USB-C"
            if ($found) {
                if ($printedWait) { Write-Host "" }
                return @{ Target = $found; Adapter = $rndisAdapter }
            }
            if ($usbTries -gt 4 -and -not $printedWait) {
                $printedWait = $true
                Write-Host "[*] Adaptador USB-C '$($rndisAdapter.Name)' detectado; esperando a que Linux/xrdp termine de iniciar..." -ForegroundColor Cyan
            }
        }
        if ($uTry -lt ($usbTries - 1)) {
            if ($printedWait) { Write-Host "." -NoNewline }
            Start-Sleep -Seconds 3
        }
    }
    if ($printedWait) { Write-Host "" }
    return @{ Target = $null; Adapter = $rndisAdapter }
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $pr = New-Object Security.Principal.WindowsPrincipal($id)
        return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch {
        return $false
    }
}

function Invoke-ElevatedCommands {
    param(
        [System.Collections.Generic.List[string]]$Commands,
        [string]$PromptBanner = "[*] Aplicando ajustes del sistema en Windows (acepta permiso de Administrador)...",
        [string]$SuccessBanner = "[OK] Ajustes aplicados en Windows."
    )
    if (-not $Commands -or $Commands.Count -eq 0) { return $false }
    $scriptBody = ($Commands -join "`r`n")
    if (Test-IsAdmin) {
        Invoke-Expression $scriptBody
        Write-Host "$SuccessBanner (sin UAC extra)" -ForegroundColor Green
        return $true
    }
    $uid = [guid]::NewGuid().ToString("N")
    $tmpAdminPs = Join-Path $env:TEMP ("pi_usb_repair_" + $uid + ".ps1")
    $tmpAdminOut = Join-Path $env:TEMP ("pi_usb_repair_" + $uid + ".log")
    $safeAdminOut = $tmpAdminOut.Replace("'", "''")
    $scriptText = "`$ErrorActionPreference = 'Continue'`r`n& {`r`n$scriptBody`r`n} *>&1 | Out-File -FilePath '$safeAdminOut' -Encoding utf8"
    try {
        [System.IO.File]::WriteAllText($tmpAdminPs, $scriptText, [System.Text.UTF8Encoding]::new($true))
        Write-Host $PromptBanner -ForegroundColor Cyan
        Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $tmpAdminPs) -Verb RunAs -Wait
        if (Test-Path $tmpAdminOut) {
            $admOut = Get-Content $tmpAdminOut -Raw -ErrorAction SilentlyContinue
            if ($admOut -and $admOut.Trim()) {
                foreach ($ln in ($admOut -split "`r?`n")) {
                    if ($ln.Trim()) { Write-Log "[ADMIN] $($ln.Trim())" "WARN" }
                }
            }
        }
        Write-Host $SuccessBanner -ForegroundColor Green
        return $true
    } catch {
        Write-Ui "[!] No se obtuvo permiso de Administrador en Windows: $($_.Exception.Message)" "Yellow" "WARN"
        return $false
    } finally {
        Remove-Item $tmpAdminPs, $tmpAdminOut -Force -ErrorAction SilentlyContinue
    }
}

function Test-RdpClientAvailable {
    $mstscCmd = Get-Command mstsc.exe -ErrorAction SilentlyContinue
    $mstscSys = Join-Path $env:SystemRoot "System32\mstsc.exe"
    $mstscPath = if ($mstscCmd -and $mstscCmd.Source) { $mstscCmd.Source } elseif (Test-Path $mstscSys) { $mstscSys } else { $null }
    $hasMstsc = [bool]$mstscPath

    $hasAlt = $false
    $altInfo = ""
    try {
        $ext = Get-ItemProperty 'Registry::HKEY_CLASSES_ROOT\.rdp' -ErrorAction SilentlyContinue
        if ($ext -and $ext.'(default)') {
            $prog = $ext.'(default)'
            $openCmd = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\$prog\shell\Open\command" -ErrorAction SilentlyContinue).'(default)'
            if ($openCmd -and $openCmd -notmatch 'mstsc\.exe') {
                $hasAlt = $true
                $altInfo = $openCmd
            }
        }
        if (-not $hasAlt) {
            $rdpPkg = Get-AppxPackage -Name '*RemoteDesktop*','*WindowsApp*' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($rdpPkg) { $hasAlt = $true; $altInfo = $rdpPkg.Name }
        }
    } catch {}

    return @{
        Ok            = ($hasMstsc -or $hasAlt)
        HasMstsc      = $hasMstsc
        MstscPath     = $mstscPath
        HasAltHandler = $hasAlt
        AltInfo       = $altInfo
    }
}

function Get-UsbRepairPlan {
    param(
        [switch]$EnsureDriver,
        [switch]$ForceScan,
        [string]$DriverExePath = ""
    )

    $usbSub = "2a737441-1930-4402-8d77-b2bebba308a3"
    $usbSet = "48e6b7a6-50f5-4782-a5d4-53bb8f07e226"
    $needPowerFix = $false
    try {
        $pqOut = (powercfg /q SCHEME_CURRENT $usbSub $usbSet 2>$null | Out-String)
        if ($pqOut -match '0x00000001') { $needPowerFix = $true }
    } catch {}

    $badUsbDevs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
        $_.InstanceId -like 'USB\*' -and (
            $_.InstanceId -like 'USB\VID_0000*' -or
            ((Test-IsPiGadgetId $_.InstanceId) -and (-not $_.Present -or $_.Status -ne 'OK')) -or
            ($_.Status -ne 'OK' -and $_.FriendlyName -match 'Descriptor|Desconocido|Unknown USB')
        )
    })

    $presentPiMisclassified = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
        (Test-IsPiGadgetId $_.InstanceId) -and $_.Class -ne 'Net'
    })
    $needNetRndis = ($presentPiMisclassified.Count -gt 0)

    $usbFlagsPatterns = @('0525A4A2*', '1D6B0104*', '1D6B0100*', '2E8A0013*', '00000002*', '00000000*')
    $needUsbRegFix = $false
    try {
        $ufPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\usbflags'
        if (Test-Path $ufPath) {
            $ufHits = Get-ChildItem $ufPath -ErrorAction SilentlyContinue | Where-Object {
                $n = $_.PSChildName
                foreach ($ufp in $usbFlagsPatterns) { if ($n -like $ufp) { return $true } }
                return $false
            }
            if ($ufHits) { $needUsbRegFix = $true }
        }
    } catch {}

    $hasPiRndis = (pnputil /enum-drivers 2>$null | Out-String) -match "raspberrypi-rndis|Raspberry Pi Ltd"
    $exeToInstall = $null
    if ($EnsureDriver -or $needNetRndis) {
        if (-not $hasPiRndis -or $needNetRndis) {
            $localExe = Join-Path $ScriptDir "rpi-usb-gadget-driver-setup.exe"
            $tempExe = Join-Path $env:TEMP "rpi-usb-gadget-driver-setup.exe"
            if ($DriverExePath -and (Test-Path $DriverExePath)) { $exeToInstall = $DriverExePath }
            elseif (Test-Path $localExe) { $exeToInstall = $localExe }
            elseif (Test-Path $tempExe) { $exeToInstall = $tempExe }
            elseif ($EnsureDriver) {
                Write-Host "[*] Descargando driver oficial Raspberry Pi USB RNDIS..." -ForegroundColor Cyan
                try {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                    Invoke-WebRequest -Uri $DriverUrl -OutFile $tempExe -UseBasicParsing
                    $exeToInstall = $tempExe
                } catch {
                    Write-Host "[!] Sin internet para descargar driver RNDIS: $_" -ForegroundColor Yellow
                }
            }
        }
    }

    $needsWork = ($needPowerFix -or $badUsbDevs.Count -gt 0 -or $exeToInstall -or $needNetRndis -or $needUsbRegFix -or $ForceScan)
    $cmds = New-Object System.Collections.Generic.List[string]
    $notes = New-Object System.Collections.Generic.List[string]
    if ($needsWork) {
        if ($exeToInstall) {
            $notes.Add("[*] Instalando driver Raspberry Pi USB RNDIS...")
            $safeExe = $exeToInstall.Replace("'", "''")
            $cmds.Add("Start-Process -FilePath '$safeExe' -ArgumentList '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART' -Wait")
        }
        if ($needPowerFix -or $ForceScan) {
            $notes.Add("[*] Desactivando Suspension selectiva y ahorro USB en Windows 10/11...")
            foreach ($scheme in @('SCHEME_CURRENT', '381b4222-f694-41f0-9685-ff5bb260df2e', '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c', 'a1841308-3541-4fab-bc81-f71556f20b4a')) {
                $cmds.Add("powercfg /setacvalueindex $scheme $usbSub $usbSet 0 2>`$null | Out-Null")
                $cmds.Add("powercfg /setdcvalueindex $scheme $usbSub $usbSet 0 2>`$null | Out-Null")
            }
            $cmds.Add("powercfg /setactive SCHEME_CURRENT 2>`$null | Out-Null")
        }
        $cmds.Add(@'
foreach ($ufp in @('0525A4A2*','1D6B0104*','1D6B0100*','2E8A0013*','00000002*','00000000*')) {
    Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\usbflags' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -like $ufp } | ForEach-Object { Remove-Item $_.PSPath -Recurse -Force -ErrorAction SilentlyContinue }
}
Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Enum\USB' -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -match '^(VID_0525|VID_1D6B|VID_2E8A|VID_0000&PID_0002)' } | ForEach-Object {
    Get-ChildItem $_.PSPath -ErrorAction SilentlyContinue | ForEach-Object {
        $dp = Join-Path $_.PSPath 'Device Parameters'
        if (Test-Path $dp) {
            Set-ItemProperty -Path $dp -Name 'EnhancedPowerManagementEnabled' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $dp -Name 'SelectiveSuspendEnabled' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
            Set-ItemProperty -Path $dp -Name 'AllowIdleIrpInD3' -Value 0 -Type DWord -Force -ErrorAction SilentlyContinue
        }
    }
}
'@)
        if ($needNetRndis -or $ForceScan) {
            $rndisInf = Join-Path $env:SystemRoot "INF\netrndis.inf"
            $safeInf = $rndisInf.Replace("'", "''")
            $cmds.Add("if (Test-Path '$safeInf') { pnputil /add-driver '$safeInf' /install 2>`$null | Out-Null }")
        }
        $toRemoveIds = @((@($badUsbDevs) + @($presentPiMisclassified)) | Where-Object { $_.InstanceId } | Select-Object -ExpandProperty InstanceId -Unique)
        if ($toRemoveIds.Count -gt 0) {
            $notes.Add("[*] Limpiando $($toRemoveIds.Count) dispositivo(s) USB con error/cache o mal clasificados en Windows...")
            foreach ($rid in $toRemoveIds) {
                $safeId = $rid.Replace("'", "''")
                $cmds.Add("pnputil /remove-device '$safeId' 2>`$null | Out-Null")
            }
        }
        $cmds.Add("pnputil /scan-devices 2>`$null | Out-Null")
        $cmds.Add("Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { `$_.InterfaceDescription -match 'Raspberry Pi|RNDIS|Remote NDIS' } | ForEach-Object { Set-NetConnectionProfile -InterfaceIndex `$_.ifIndex -NetworkCategory Private -ErrorAction SilentlyContinue }")
    }

    return @{
        NeedsWork  = $needsWork
        HasPiRndis = $hasPiRndis
        Commands   = $cmds
        Notes      = $notes
    }
}

function Repair-WindowsUsbState {
    param(
        [switch]$EnsureDriver,
        [switch]$ForceScan,
        [string]$DriverExePath = ""
    )
    $plan = Get-UsbRepairPlan -EnsureDriver:$EnsureDriver -ForceScan:$ForceScan -DriverExePath:$DriverExePath
    if (-not $plan.NeedsWork) { return $false }
    foreach ($n in $plan.Notes) { Write-Host $n -ForegroundColor Cyan }
    return (Invoke-ElevatedCommands -Commands $plan.Commands -PromptBanner "[*] Aplicando ajustes USB en Windows (acepta permiso de Administrador)..." -SuccessBanner "[OK] Ajustes USB de Windows aplicados.")
}

function Sync-OpenSshSessionPath {
    $sshDir = Join-Path $env:SystemRoot "System32\OpenSSH"
    if (Test-Path (Join-Path $sshDir "ssh.exe")) {
        $parts = @($env:Path -split ';' | Where-Object { $_ })
        if ($parts -notcontains $sshDir) {
            $env:Path = "$env:Path;$sshDir"
        }
    }
}

function Invoke-WindowsPreflight {
    param(
        [string]$Board = "Auto",
        [string]$Mode = "Auto",
        [switch]$FullSetup,
        [switch]$IncludeUsbRepair
    )

    Sync-OpenSshSessionPath
    $cmds = New-Object System.Collections.Generic.List[string]
    $notes = New-Object System.Collections.Generic.List[string]

    # 1. Cliente Escritorio Remoto (mstsc.exe / .rdp)
    $rdpState = Test-RdpClientAvailable
    if (-not $rdpState.Ok) {
        $notes.Add("[!] Falta cliente RDP (mstsc.exe) -> intentando restaurar automaticamente en Windows...")
        $mstscTarget = Join-Path $env:SystemRoot "System32\mstsc.exe"
        $cmds.Add("sfc /scanfile='$mstscTarget' 2>`$null | Out-Null")
        $cmds.Add("try { Get-WindowsCapability -Online -ErrorAction SilentlyContinue | Where-Object { `$_.Name -match 'RemoteDesktop' -and `$_.State -ne 'Installed' } | ForEach-Object { Add-WindowsCapability -Online -Name `$_.Name -ErrorAction SilentlyContinue | Out-Null } } catch {}")
        $cmds.Add("if (-not (Test-Path '$mstscTarget')) { DISM /Online /Cleanup-Image /RestoreHealth /NoRestart 2>`$null | Out-Null; sfc /scanfile='$mstscTarget' 2>`$null | Out-Null }")
    }

    # 2. Cliente OpenSSH (necesario para Orange Pi 5B SSH/SCP y diagnostico remoto Raspberry Pi)
    $hasSsh = [bool](Get-Command ssh.exe -ErrorAction SilentlyContinue)
    $hasScp = [bool](Get-Command scp.exe -ErrorAction SilentlyContinue)
    $hasKeygen = [bool](Get-Command ssh-keygen.exe -ErrorAction SilentlyContinue)
    $needSshCheck = ($Board -eq "OrangePi5B" -or $FullSetup)
    if ($needSshCheck -and (-not $hasSsh -or -not $hasScp -or -not $hasKeygen)) {
        $notes.Add("[!] Falta OpenSSH Client (ssh/scp) -> instalando caracteristica oficial OpenSSH.Client...")
        $cmds.Add("try { Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0 -ErrorAction Stop | Out-Null } catch { dism /Online /Add-Capability /CapabilityName:OpenSSH.Client~~~~0.0.1.0 /NoRestart 2>`$null | Out-Null }")
    }

    # 3. Servicios de red / mDNS / Hotspot / ICS requeridos segun modo
    $svcChecks = New-Object System.Collections.Generic.List[string]
    $svcChecks.Add("Dnscache")
    if ($FullSetup -or $Mode -in @("Ethernet", "AP", "Auto")) { $svcChecks.Add("SharedAccess") }
    if ($FullSetup -or $Mode -in @("AP", "Auto")) { $svcChecks.Add("icssvc"); $svcChecks.Add("WlanSvc") }
    foreach ($svcName in ($svcChecks | Select-Object -Unique)) {
        try {
            $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
            if ($svc) {
                if ($svc.StartType -eq 'Disabled') {
                    $targetStart = if ($svcName -in @('Dnscache', 'WlanSvc')) { 'Automatic' } else { 'Manual' }
                    $notes.Add("[!] Servicio '$svcName' deshabilitado -> reactivando ($targetStart)...")
                    $cmds.Add("Set-Service -Name '$svcName' -StartupType $targetStart -ErrorAction SilentlyContinue")
                    if ($svcName -in @('Dnscache', 'WlanSvc')) {
                        $cmds.Add("Start-Service -Name '$svcName' -ErrorAction SilentlyContinue")
                    }
                } elseif ($svcName -in @('Dnscache', 'WlanSvc') -and $svc.Status -ne 'Running') {
                    $cmds.Add("Start-Service -Name '$svcName' -ErrorAction SilentlyContinue")
                }
            }
        } catch {}
    }

    # 4. Driver USB-C RNDIS + cache USB + energia USB (cuando es USB o -IncludeUsbRepair)
    $usbNeeded = ($IncludeUsbRepair -or ($Board -eq "Pi4_5" -and $Mode -eq "USB"))
    if ($usbNeeded) {
        $usbPlan = Get-UsbRepairPlan -EnsureDriver -ForceScan:$IncludeUsbRepair
        if ($usbPlan.NeedsWork) {
            foreach ($un in $usbPlan.Notes) { $notes.Add($un) }
            foreach ($uc in $usbPlan.Commands) { $cmds.Add($uc) }
        }
    }

    if ($cmds.Count -gt 0) {
        if ($FullSetup) {
            Write-Host "[*] Verificando e instalando requisitos faltantes en Windows 10/11..." -ForegroundColor Cyan
        }
        foreach ($nt in $notes) { Write-Ui $nt "Yellow" "INFO" }
        $null = Invoke-ElevatedCommands -Commands $cmds -PromptBanner "[*] Aplicando reparaciones e instalaciones en Windows (acepta Administrador)..." -SuccessBanner "[OK] Requisitos de Windows verificados y aplicados."
    }

    # Re-evaluacion final post-reparacion
    Sync-OpenSshSessionPath
    $rdpPost = Test-RdpClientAvailable
    $sshPost = [bool](Get-Command ssh.exe -ErrorAction SilentlyContinue)
    $scpPost = [bool](Get-Command scp.exe -ErrorAction SilentlyContinue)
    $tarPost = [bool](Get-Command tar.exe -ErrorAction SilentlyContinue)
    $infPost = Test-Path (Join-Path $env:SystemRoot "INF\netrndis.inf")
    $rndisPost = (pnputil /enum-drivers 2>$null | Out-String) -match "raspberrypi-rndis|Raspberry Pi Ltd"
    $summary = "Preflight | RDP=$($rdpPost.Ok)(mstsc=$($rdpPost.HasMstsc)) SSH=$sshPost SCP=$scpPost tar=$tarPost netrndis=$infPost piRndis=$rndisPost"
    Write-Log $summary

    $missingCritical = New-Object System.Collections.Generic.List[string]
    if (-not $rdpPost.Ok) { $missingCritical.Add("Cliente RDP (mstsc.exe)") }
    if ($Board -eq "OrangePi5B" -and (-not $sshPost -or -not $scpPost)) { $missingCritical.Add("OpenSSH Client (ssh.exe/scp.exe)") }

    if ($FullSetup) {
        Write-Host ""
        Write-Host "--- Verificacion de Requisitos en este PC (Windows 10/11) ---" -ForegroundColor Cyan
        Write-Host ("  [$(if ($rdpPost.Ok) {'OK'} else {'X '})] Conexion a Escritorio remoto (mstsc.exe / RDP)") -ForegroundColor $(if ($rdpPost.Ok) {'Green'} else {'Red'})
        Write-Host ("  [$(if ($sshPost -and $scpPost) {'OK'} else {'! '})] Cliente OpenSSH (ssh.exe / scp.exe)") -ForegroundColor $(if ($sshPost -and $scpPost) {'Green'} else {'Yellow'})
        Write-Host ("  [$(if ($tarPost) {'OK'} else {'i '})] Utilidad tar.exe $(if (-not $tarPost) {'(usara envio directo scp sin tar)'})") -ForegroundColor $(if ($tarPost) {'Green'} else {'Gray'})
        if ($usbNeeded) {
            Write-Host ("  [$(if ($rndisPost -or $infPost) {'OK'} else {'X '})] Drivers USB RNDIS (Raspberry Pi INF / netrndis.inf)") -ForegroundColor $(if ($rndisPost -or $infPost) {'Green'} else {'Red'})
        }
    }

    return @{
        AllCriticalOk = ($missingCritical.Count -eq 0)
        Missing       = @($missingCritical)
        HasMstsc      = $rdpPost.HasMstsc
        HasSsh        = $sshPost
    }
}

function Invoke-UsbCDiagnostics($rndisAdapter) {
    Write-Host ""
    Write-Ui "--- Diagnostico USB-C en Windows ---" "Cyan"

    $allUsb = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'USB\*' })
    Write-Log ("USB PnP activos detectados: count={0}" -f $allUsb.Count)
    $bootMode = @($allUsb | Where-Object { $_.InstanceId -like 'USB\VID_2E8A&PID_0003*' -or $_.InstanceId -like 'USB\VID_0A5C*' -or $_.FriendlyName -match 'BCM2708 Boot|BCM2711 Boot|BCM2712 Boot|RP2 Boot' })
    if ($bootMode.Count -gt 0) {
        Write-Ui "[DIAGNOSTICO] La Pi entro en modo USB Bootloader ($($bootMode[0].FriendlyName)) sin sistema valido en la microSD." "Red" "ERROR"
        Write-Ui "    Causa: microSD vacia, mal grabada o sin formato Raspberry Pi OS valido." "Yellow" "WARN"
        return $null
    }

    $usbErrors = @($allUsb | Where-Object {
        $_.InstanceId -like 'USB\VID_0000*' -or $_.Status -in @('Error', 'Degraded', 'Unknown') -or ($_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -ne 'CM_PROB_NONE')
    })
    if ($usbErrors.Count -gt 0) {
        Write-Ui "[DIAGNOSTICO] Windows detecto un error de comunicacion USB:" "Red" "ERROR"
        foreach ($ue in $usbErrors) {
            Write-Ui "    - $($ue.FriendlyName) | $($ue.InstanceId) | $($ue.Status) / $($ue.ConfigManagerErrorCode)" "Yellow" "ERROR"
        }
        Write-Host "    Ya se desactivo Suspension selectiva USB, EnhancedPowerManagementEnabled=0 y cache usbflags/PnP." -ForegroundColor Gray
        Write-Host "    Si persiste VID_0000&PID_0002, realiza estas pruebas fisicas:" -ForegroundColor Yellow
        Write-Host "    1) Usa cable USB-A a USB-C en puerto USB-A (evita defecto CC/e-marked de Pi 4 rev 1.1 y confusiones VBUS DRP en puertos C-a-C)." -ForegroundColor Gray
        Write-Host "    2) Enchufa primero la Pi 4 ~35s y RECEN ahi conecta el USB al PC (evita carrera dwc2/gadget al arrancar)." -ForegroundColor Gray
        Write-Host "    3) Power Drain / Reinicio limpio (si Root Hub quedo trabado) o usa cargador 5V 3A + cable Ethernet directo." -ForegroundColor Gray
        $askReboot = Read-Host "Deseas REINICIAR Windows ahora (salta Inicio Rapido) para destrabar Root Hubs? (si/N)"
        if ($askReboot -imatch '^(s|si)$') {
            Write-Log "Usuario solicito Restart-Computer tras error USB" "WARN"
            Export-DiagnosticReport -ExitCode 1 -Reason "Reinicio solicitado por error USB" -SkipPrompt
            Restart-Computer -Force
            return $null
        }
        return $null
    }

    $vpns = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and ($_.InterfaceDescription -match 'WireGuard|TAP-|TUN|Nord|Proton|Cloudflare|Cisco|Tailscale|OpenVPN|VPN' -or $_.Name -match 'Tailscale|WireGuard|VPN')
    })
    if ($vpns.Count -gt 0) {
        $vpnList = ($vpns | ForEach-Object { "$($_.Name) ($($_.InterfaceDescription))" }) -join ', '
        Write-Ui "[!] Aviso: detecte VPN activa [$vpnList], que puede bloquear o desviar enlaces locales USB." "Yellow" "WARN"
        if ($vpnList -match 'Tailscale') {
            Write-Host "    Si usas Tailscale con Exit Node o rutas 10.x.x.x activas, prueba pausar Tailscale 10s y reintentar." -ForegroundColor Gray
        }
    }

    $piUsb = @($allUsb | Where-Object { Test-IsPiGadgetId $_.InstanceId })
    if ($piUsb.Count -gt 0) {
        $nonNet = @($piUsb | Where-Object { $_.Class -ne 'Net' })
        if ($nonNet.Count -gt 0) {
            Write-Ui "[DIAGNOSTICO] Cable de DATOS OK y Pi encendida, pero Windows clasifico la Pi como '$($nonNet[0].Class)' ($($nonNet[0].FriendlyName)) en lugar de Red." "Yellow" "WARN"
            Write-Host "    Solucion: Administrador de dispositivos -> clic derecho -> Actualizar controlador -> Elegir de lista -> Adaptadores de red -> Microsoft -> Remote NDIS Compatible Device." -ForegroundColor Gray
            return $null
        }
        Write-Ui "[DIAGNOSTICO] Cable USB-C y driver Windows RNDIS OK ($($piUsb[0].FriendlyName)), pero Linux dentro de la Pi no respondio puertos 22/3389." "Yellow" "WARN"
        Write-Host "    Causas posibles:" -ForegroundColor Gray
        Write-Host "    1) La Pi sigue terminando su 1er arranque/reinicio (~90-120s): espera 20s y vuelve a abrir Monitor Raspberry Pi." -ForegroundColor Gray
        Write-Host "    2) Si activaste Exit Node / VPN arriba (ej. Tailscale), pausala brevemente o verifica alimentacion 5V." -ForegroundColor Gray
        return $null
    }

    if ($rndisAdapter) {
        Write-Ui "[DIAGNOSTICO] Adaptador '$($rndisAdapter.Name)' presente pero sin red SSH/XRDP en la Pi (posible SD no preparada o Bookworm/arranque previo)." "Yellow" "WARN"
        return $null
    }

    try {
        $usbEvents = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddMinutes(-10); Level = 1, 2, 3 } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match 'USB|PnP|Hub' } | Select-Object -First 3)
        if ($usbEvents.Count -gt 0) {
            Write-Ui "[i] Ultimos eventos de error USB en Windows:" "Yellow" "WARN"
            foreach ($ev in $usbEvents) {
                $shortMsg = (($ev.Message -split "`r?`n")[0]).Trim()
                Write-Ui "    - [$($ev.TimeCreated.ToString('HH:mm:ss'))] $($ev.ProviderName): $shortMsg" "Gray" "WARN"
            }
        }
    } catch {}

    Write-Ui "[DIAGNOSTICO] Windows no recibio NINGUN dispositivo ni error USB de la Raspberry Pi (0 coincidencias PnP)." "Red" "ERROR"
    $runProbe = Read-Host "Deseas hacer la prueba de 8s para distinguir cable solo-carga vs energia/SD? (S/n)"
    if ($runProbe -eq "" -or $runProbe -match "^[sS]") {
        $null = Read-Host "  1) DESENCHUFA el cable USB-C de la Raspberry Pi y presiona ENTER"
        Start-Sleep -Seconds 1
        $beforeIds = @((Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'USB\*' }).InstanceId)
        Write-Host "  2) Ahora ENCHUFA el cable en el puerto USB-C de la Pi y espera 8 segundos..." -ForegroundColor Cyan
        Start-Sleep -Seconds 8
        $afterUsb = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -like 'USB\*' })
        $added = @($afterUsb | Where-Object { $_.InstanceId -notin $beforeIds })

        if ($added.Count -eq 0) {
            Write-Ui "[VEREDICTO] 0 cambios USB en Windows al enchufar la Pi (cable solo-carga / USB-A en Pi / Pi sin energia)." "Red" "ERROR"
            Write-Host "    - El cable USB-C es SOLO DE CARGA (sin hilos de datos), O lo conectaste a un USB-A rectangular de la Pi," -ForegroundColor Yellow
            Write-Host "    - O la Pi 4 no recibe suficiente corriente del laptop ni para arrancar USB (mira si el LED rojo parpadea/no prende," -ForegroundColor Yellow
            Write-Host "      o si ya arrancaste esa SD antes sin re-grabar Trixie). Prueba cargador 5V 3A + cable Ethernet directo." -ForegroundColor Yellow
        } else {
            Write-Ui "[VEREDICTO] Windows SI recibio senal USB al enchufar ($($added.Count) dispositivo(s)):" "Green" "INFO"
            foreach ($nd in $added) {
                Write-Ui "    -> $($nd.FriendlyName) | $($nd.Class) | $($nd.Status) | $($nd.InstanceId)" "Cyan" "INFO"
            }
            if ($added | Where-Object { $_.InstanceId -like 'USB\VID_0000*' -or $_.Status -ne 'OK' }) {
                Write-Ui "    Fallo durante la enumeracion USB -> bajo voltaje en Pi 4 o cable defectuoso." "Yellow" "WARN"
            } elseif ($added | Where-Object { $_.InstanceId -like 'USB\VID_2E8A&PID_0013*' -or $_.Class -eq 'Net' }) {
                $retryUsb = Find-UsbCNetworkTarget -usbTries 4
                return $retryUsb.Target
            }
        }
    }
    return $null
}

function Save-WindowsSystemSnapshot {
    if ($script:SnapshotTaken) { return }
    $script:SnapshotTaken = $true
    Write-Log "=== SNAPSHOT DEL SISTEMA WINDOWS (SIN CONTRASENAS) ==="
    try {
        Write-Log ("OS={0} | PS={1} | IsAdmin={2}" -f [Environment]::OSVersion.VersionString, $PSVersionTable.PSVersion, (Test-IsAdmin))
        Write-Log ("Perfil: Board=$($profile.BoardType) Mode=$($profile.ConnectMode) User=$($profile.PiUser) LastHost=$($profile.LastHost) ApSsid=$($profile.ApSsid)")
        $rdpSnap = Test-RdpClientAvailable
        $sshSnap = [bool](Get-Command ssh.exe -ErrorAction SilentlyContinue)
        $scpSnap = [bool](Get-Command scp.exe -ErrorAction SilentlyContinue)
        $tarSnap = [bool](Get-Command tar.exe -ErrorAction SilentlyContinue)
        $svcSnap = (@('Dnscache','SharedAccess','icssvc','WlanSvc') | ForEach-Object {
            $s = Get-Service -Name $_ -ErrorAction SilentlyContinue
            if ($s) { "$_=$($s.Status)/$($s.StartType)" } else { "$_=N/A" }
        }) -join ' '
        Write-Log ("Herramientas PC: RDP=$($rdpSnap.Ok)(mstsc=$($rdpSnap.HasMstsc)) SSH=$sshSnap SCP=$scpSnap tar=$tarSnap | Servicios: $svcSnap")
    } catch {}
    try {
        $pq = (powercfg /q SCHEME_CURRENT 2a737441-1930-4402-8d77-b2bebba308a3 48e6b7a6-50f5-4782-a5d4-53bb8f07e226 2>$null | Out-String)
        $acdc = ([regex]::Matches($pq, '0x[0-9a-fA-F]{8}') | ForEach-Object { $_.Value }) -join ','
        Write-Log ("PowerCfg USB Selective Suspend values={0}" -f $(if ($acdc) { $acdc } else { "N/A" }))
    } catch {}
    try {
        $drv = (pnputil /enum-drivers 2>$null | Select-String -Pattern 'raspberrypi|rndis|Raspberry Pi' -Context 1,2 | Out-String).Trim()
        Write-Log ("Drivers RNDIS en Windows:`r`n" + $(if ($drv) { $drv } else { "(ninguno detectado)" }))
    } catch {}
    try {
        $usbDevs = @(Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
            $_.InstanceId -like 'USB\*' -and ($_.Present -or $_.InstanceId -like 'USB\VID_0000*' -or $_.InstanceId -like 'USB\VID_2E8A*' -or $_.InstanceId -like 'USB\VID_0525*' -or $_.InstanceId -like 'USB\VID_1D6B*')
        })
        Write-Log ("Dispositivos USB (Present o Pi/Error, count={0}):" -f $usbDevs.Count)
        foreach ($d in $usbDevs) {
            Write-Log ("  Present=$($d.Present) Status=$($d.Status) Problem=$($d.ConfigManagerErrorCode) Class=$($d.Class) Name=$($d.FriendlyName) Id=$($d.InstanceId)")
        }
    } catch {}
    try {
        $ads = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' -or $_.InterfaceDescription -match 'Raspberry Pi|RNDIS|Remote NDIS|Ethernet|Wi-Fi' })
        Write-Log "Adaptadores de red relevantes:"
        foreach ($a in $ads) {
            $ips = @((Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).IPAddress) -join ','
            Write-Log ("  If=$($a.ifIndex) Name='$($a.Name)' Status=$($a.Status) Desc='$($a.InterfaceDescription)' IPv4=[$ips]")
        }
    } catch {}
    try {
        $evs = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; StartTime = (Get-Date).AddMinutes(-30); Level = 1, 2, 3 } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match 'USB|PnP|Hub|disk|USBSTOR' } | Select-Object -First 8)
        if ($evs.Count -gt 0) {
            Write-Log "Eventos System USB/PnP/Disk (ultimos 30 min):"
            foreach ($ev in $evs) {
                $m = (($ev.Message -split "`r?`n")[0]).Trim()
                Write-Log ("  [$($ev.TimeCreated.ToString('HH:mm:ss'))] $($ev.ProviderName) (ID $($ev.Id)): $m")
            }
        }
    } catch {}
    try {
        foreach ($ltr in [char[]]([char]'D'..[char]'Z')) {
            foreach ($sub in @("pi_boot_status.log", "firmware\pi_boot_status.log")) {
                $cand = "${ltr}:\$sub"
                if (Test-Path -LiteralPath $cand -ErrorAction SilentlyContinue) {
                    $sdLog = (Get-Content -LiteralPath $cand -Raw -ErrorAction SilentlyContinue)
                    Write-Log ("Lectura directa desde microSD ($cand):`r`n" + $sdLog)
                }
            }
        }
    } catch {}
}

function Export-DiagnosticReport {
    param([int]$ExitCode = 0, [string]$Reason = "", [switch]$SkipPrompt)
    try {
        $utf8 = [System.Text.UTF8Encoding]::new($false)
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
        if ($Reason) { Write-Log "Fin de sesion (exit=$ExitCode): $Reason" }
        if ($ExitCode -ne 0 -or $ExportDiagnostics) { Save-WindowsSystemSnapshot }

        $prefix = if ($RepairUsbWindows -or $VerifyEnvironment) { "repair" } elseif ($ExportDiagnostics) { "diagnostico" } else { "conector" }
        $sessionPath = Join-Path $LogDir ("{0}_{1}.log" -f $prefix, $script:SessionStamp)
        $body = ($script:LogLines -join "`r`n") + "`r`n"
        [System.IO.File]::WriteAllText($sessionPath, $body, $utf8)
        if ($RepairUsbWindows -or $VerifyEnvironment) {
            $instLog = Join-Path $LogDir "ultimo_instalador.log"
            if (Test-Path $instLog) { [System.IO.File]::AppendAllText($instLog, $body, $utf8) }
        } elseif (-not $ExportDiagnostics) {
            [System.IO.File]::WriteAllText((Join-Path $LogDir "ultimo_conector.log"), $body, $utf8)
        }

        $old = @(Get-ChildItem -LiteralPath $LogDir -Filter "${prefix}_*.log" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 10)
        foreach ($f in $old) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }

        if ($ExitCode -ne 0 -or $ExportDiagnostics) {
            $connTail = ""
            if ($ExportDiagnostics) {
                $lastConn = Join-Path $LogDir "ultimo_conector.log"
                if (Test-Path $lastConn) {
                    $connTail = "`r`n=== LOG DEL ULTIMO CONECTOR ===`r`n" + (Get-Content -LiteralPath $lastConn -Raw -ErrorAction SilentlyContinue)
                }
            }
            $instTail = ""
            $lastInst = Join-Path $LogDir "ultimo_instalador.log"
            if (Test-Path $lastInst) {
                $instTail = "`r`n=== LOG DEL ULTIMO INSTALADOR (.BAT) ===`r`n" + (Get-Content -LiteralPath $lastInst -Raw -ErrorAction SilentlyContinue)
            }
            $fullReport = $body + $connTail + $instTail
            $repInLogs = Join-Path $LogDir "Reporte_Fallo_Monitor_Pi.txt"
            [System.IO.File]::WriteAllText($repInLogs, $fullReport, $utf8)

            $desk = [Environment]::GetFolderPath("Desktop")
            $repDesktop = if ($desk -and (Test-Path $desk)) { Join-Path $desk "Reporte_Fallo_Monitor_Pi.txt" } else { $repInLogs }
            if ($repDesktop -ne $repInLogs) {
                [System.IO.File]::WriteAllText($repDesktop, $fullReport, $utf8)
            }

            Write-Host ""
            Write-Host "[LOG] Reporte completo guardado en:" -ForegroundColor Cyan
            Write-Host "      $repDesktop" -ForegroundColor Green
            Write-Host "      (Sin contrasenas. Envia ese archivo para ver exactamente que fallo)." -ForegroundColor Gray
            if (-not $SkipPrompt -and -not $ExportDiagnostics) {
                $openAns = Read-Host "Deseas abrir el reporte en Bloc de notas ahora? (s/N)"
                if ($openAns -imatch '^(s|si)$') {
                    Start-Process notepad.exe -ArgumentList "`"$repDesktop`""
                }
            }
        }
    } catch {}
}

function Exit-Monitor {
    param([int]$Code = 0, [string]$Reason = "")
    Export-DiagnosticReport -ExitCode $Code -Reason $Reason
    exit $Code
}

$modeLabel = if ($profile.ConnectMode -and $profile.ConnectMode -ne "Auto") { "$($profile.BoardType) / $($profile.ConnectMode)" } else { $profile.BoardType }
Write-Host "========================================================" -ForegroundColor Cyan
Write-Host "  Monitor Plug & Play ($modeLabel)" -ForegroundColor Cyan
Write-Host "  Usuario configurado: $($profile.PiUser)" -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan
Write-Log "Inicio sesion ($modeLabel) | User=$($profile.PiUser) | ProvisionOpi=$ProvisionOrangePi | RepairUsb=$RepairUsbWindows"

if ($ExportDiagnostics) {
    Exit-Monitor -Code 0 -Reason "Exportacion manual de diagnosticos"
}

if ($VerifyEnvironment -or $RepairUsbWindows) {
    $preRes = Invoke-WindowsPreflight -Board $profile.BoardType -Mode $profile.ConnectMode -FullSetup -IncludeUsbRepair:$RepairUsbWindows
    $rc = if ($preRes.AllCriticalOk) { 0 } else { 1 }
    $reason = if ($preRes.AllCriticalOk) { "Preflight Windows OK (UsbRepair=$RepairUsbWindows)" } else { "Faltan requisitos en Windows: $($preRes.Missing -join ', ')" }
    Export-DiagnosticReport -ExitCode $rc -Reason $reason -SkipPrompt
    exit $rc
}

# Autoverificacion rapida al conectar (<5ms si todo OK; repara automaticamente si falta cliente/driver/servicio)
$null = Invoke-WindowsPreflight -Board $profile.BoardType -Mode $profile.ConnectMode

$usbComBlocked = $false
$rndisAdapter = $null
# MODO PI 4 / 5: Conexion por cable USB tipo C (rpi-usb-gadget / libcomposite MS OS / g_ether RNDIS)
if ($profile.BoardType -eq "Pi4_5" -or ($profile.BoardType -eq "Auto" -and $profile.ConnectMode -in @("USB", "Auto"))) {
    if ($profile.ConnectMode -in @("USB", "Auto")) {
        $pnpUsbGadgets = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { Test-IsPiGadgetId $_.InstanceId })

        $presentUsbErrs = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
            $_.InstanceId -like 'USB\VID_0000*' -or ($_.Status -ne 'OK' -and $_.FriendlyName -match 'Descriptor|Desconocido|Unknown USB')
        })
        if ($presentUsbErrs.Count -gt 0) {
            Write-Host ""
            Write-Ui "[!] Detecte error de descriptor USB ($($presentUsbErrs[0].InstanceId)). Limpiando cache usbflags/PnP y re-enumerando..." "Yellow" "WARN"
            if (Repair-WindowsUsbState -EnsureDriver -ForceScan) {
                Start-Sleep -Seconds 6
                $pnpUsbGadgets = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { Test-IsPiGadgetId $_.InstanceId })
            }
        }

        $misPiGadget = @($pnpUsbGadgets | Where-Object { $_.Class -ne 'Net' })
        if ($misPiGadget.Count -gt 0) {
            Write-Host ""
            Write-Ui "[!] Detecte la Pi por USB-C ($($misPiGadget[0].InstanceId)), pero Windows la clasifico como '$($misPiGadget[0].Class)' ($($misPiGadget[0].FriendlyName))." "Yellow" "WARN"
            if (Repair-WindowsUsbState -EnsureDriver -ForceScan) {
                Start-Sleep -Seconds 5
                $pnpUsbGadgets = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { Test-IsPiGadgetId $_.InstanceId })
                $misPiGadget = @($pnpUsbGadgets | Where-Object { $_.Class -ne 'Net' })
            }
        }

        $netPiGadgets = @($pnpUsbGadgets | Where-Object { $_.Class -eq 'Net' })
        $usbTries = if ($netPiGadgets.Count -gt 0) { 10 } elseif ($pnpUsbGadgets.Count -gt 0) { 4 } else { 3 }
        $usbRes = Find-UsbCNetworkTarget -usbTries $usbTries
        $target = $usbRes.Target
        $rndisAdapter = $usbRes.Adapter
        Write-Log ("Fase USB-C: pnpPi={0} target={1} adapter={2}" -f $pnpUsbGadgets.Count, $(if ($target) { $target } else { "none" }), $(if ($rndisAdapter) { $rndisAdapter.Name } else { "none" }))

        if (-not $target -and $misPiGadget.Count -gt 0 -and -not $rndisAdapter) {
            $usbComBlocked = $true
            Write-Host ""
            Write-Ui "[!] Windows sigue reteniendo el gadget USB como '$($misPiGadget[0].FriendlyName)' en vez de Adaptador de red." "Yellow" "WARN"
            Write-Host "    Solucion rapida (1 vez): Administrador de dispositivos -> clic derecho -> Actualizar controlador ->" -ForegroundColor Gray
            Write-Host "    Buscar en mi equipo -> Elegir de una lista -> Adaptadores de red -> Microsoft -> Remote NDIS Compatible Device." -ForegroundColor Gray
        }
    }
}

# MODO INALAMBRICO (AP emitido directamente por la placa en 192.168.50.1)
if (-not $target -and $profile.ConnectMode -eq "AP") {
    $apDefault = if ($profile.BoardType -eq "OrangePi5B") { "Monitor-OPi5B" } else { "Monitor-Pi" }
    $apSsidUse = if ($profile.ApSsid) { $profile.ApSsid } else { $apDefault }
    $apPassUse = if ($profile.ApPass) { $profile.ApPass } else { "MonitorPi2026" }
    if ((Test-TcpPort "192.168.50.1" 3389 600) -or (Test-TcpPort "192.168.50.1" 22 600)) {
        $target = "192.168.50.1"
        Write-Host "[OK] Conectado por Wi-Fi AP '$apSsidUse' de $boardLabel ($target)" -ForegroundColor Green
    } elseif (-not $ProvisionOrangePi) {
        $null = Register-BoardWifiProfile -Ssid $apSsidUse -Pass $apPassUse
        Write-Host "[*] Buscando red Wi-Fi '$apSsidUse' emitida por $boardLabel..." -ForegroundColor Cyan
        $maxApPolls = 5
        $connectIssued = $false
        for ($i = 0; $i -lt $maxApPolls -and -not $target; $i++) {
            $apConn = Connect-BoardWifiAp -Ssid $apSsidUse -Pass $apPassUse
            if ($apConn.FoundSsid -and -not $connectIssued) {
                $connectIssued = $true
                Write-Host "[OK] Red Wi-Fi '$apSsidUse' visible en Windows! Conectando a $boardLabel..." -ForegroundColor Green
                Start-Sleep -Seconds 3
            }
            if ((Test-TcpPort "192.168.50.1" 3389 700) -or (Test-TcpPort "192.168.50.1" 22 700)) {
                $target = "192.168.50.1"
                Write-Host "[OK] Conectado al Wi-Fi AP '$apSsidUse': $target" -ForegroundColor Green
                break
            }
            if ($i -lt ($maxApPolls - 1)) {
                Write-Host "." -NoNewline
                Start-Sleep -Seconds 4
            }
        }
        if (-not $target) {
            Write-Host ""
            Write-Host "[!] Todavia no estas conectado al Wi-Fi de ${boardLabel}." -ForegroundColor Yellow
            Write-Host "    1) Enciende $boardLabel y espera ~60-90s en el primer arranque." -ForegroundColor Gray
            Write-Host "    2) En Windows abre 'Redes disponibles' (Wi-Fi) y conectate a '$apSsidUse' (clave: '$apPassUse')." -ForegroundColor Gray
            Write-Host "    3) O si prefieres, enchufa un cable Ethernet al PC." -ForegroundColor Gray
        }
    }
}

# MODO CABLE ETHERNET (Pi 3, 4, 5 o Orange Pi 5B: funciona offline por link-local y comparte internet si hay)
if (-not $target -and ($profile.ConnectMode -eq "Ethernet" -or $profile.BoardType -ne "Pi4_5" -or $profile.ConnectMode -eq "Auto" -or $ProvisionOrangePi)) {
    $wiredAdapters = Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
        $_.Status -eq 'Up' -and ($_.InterfaceDescription -match 'Ethernet|Realtek PCIe') -and ($_.InterfaceDescription -notmatch 'Raspberry Pi|RNDIS|Remote NDIS|Wi-Fi Direct') -and $_.Name -notmatch 'Wi-Fi'
    }
    foreach ($wa in $wiredAdapters) {
        if ($profile.ConnectMode -ne "AP" -or $ProvisionOrangePi) {
            $null = Enable-EthernetIcsIfOnline -wiredAdapter $wa
        }
        $ethRetries = if ($ProvisionOrangePi) { 2 } else { 3 }
        for ($retry = 0; $retry -lt $ethRetries -and -not $target; $retry++) {
            $target = Find-AdapterTarget -ifIndex $wa.ifIndex -label "cable Ethernet ($($wa.Name))"
            if (-not $target -and $retry -lt ($ethRetries - 1)) { Start-Sleep -Seconds 3 }
        }
        if ($target) { break }
    }
}

# Respaldo universal: mDNS (<usuario>.local / orangepi5b.local / raspberrypi.local), ARP MAC y AP de respaldo
if (-not $target) {
    $target = Find-PiByMdnsOrArp
}
if (-not $target -and ($profile.ConnectMode -in @("AP", "Auto")) -and ((Test-TcpPort "192.168.50.1" 3389 600) -or (Test-TcpPort "192.168.50.1" 22 600))) {
    $target = "192.168.50.1"
    Write-Host "[OK] Encontrada en AP de respaldo: $target" -ForegroundColor Green
}

# Si sigue sin encontrarse, diagnosticar a fondo USB-C y pedir nombre/IP una vez
$manualEntryUsed = $false
if (-not $target -and ($profile.ConnectMode -eq "USB") -and ($profile.BoardType -ne "OrangePi5B") -and -not $ProvisionOrangePi) {
    $diagTarget = Invoke-UsbCDiagnostics -rndisAdapter $rndisAdapter
    if ($diagTarget) { $target = $diagTarget }
}

if (-not $target) {
    Write-Host ""
    Write-Host "[!] No se detecto automaticamente $boardLabel." -ForegroundColor Yellow
    if ($usbComBlocked) {
        Write-Host "    (Causa probable: Windows dejo el cable USB-C en modo puerto COM; aplica el cambio de driver arriba o usa Ethernet)." -ForegroundColor Yellow
    }
    if ($ProvisionOrangePi) {
        Write-Host "    Para configurar tu Orange Pi 5B por primera vez:" -ForegroundColor Gray
        Write-Host "    - Conectala al mismo Wi-Fi de tu casa o por cable Ethernet al PC." -ForegroundColor Gray
        Write-Host "    - Ejecuta 'hostname -I' en la Orange Pi para ver su IP (y si faltara SSH: sudo apt install -y openssh-server)." -ForegroundColor Gray
        $manual = Read-Host "Escribe el nombre o IP de la Orange Pi 5B (o 'salir' para hacerlo luego)"
        if (-not $manual -or $manual -eq "salir") { Exit-Monitor 1 "Provision Orange Pi cancelado manualmente (sin host)" }
    } else {
        Write-Host "    Comprueba que la placa este encendida (~60-90s en el 1er arranque)." -ForegroundColor Gray
        $manualHint = if ($profile.BoardType -eq "OrangePi5B") { "ej: orangepi5b, 192.168.1.X" } else { "ej: pi, raspberrypi" }
        $manual = Read-Host "Escribe el nombre ($manualHint) o su IP (o 'salir')"
        if (-not $manual -or $manual -eq "salir") { Exit-Monitor 1 "Deteccion fallida y usuario cancelo ingreso manual" }
    }
    $manualEntryUsed = $true
    $target = $manual.Trim()
    Write-Log "Host manual ingresado: $target"

    $resolved = Resolve-HostToIp $target
    if ($resolved) {
        $target = $resolved
        Write-Log "Resuelto manualmente a IP: $target"
    } else {
        $ipParsed = $null
        if (-not [System.Net.IPAddress]::TryParse(($target -split '%')[0], [ref]$ipParsed)) {
            Write-Ui "[!] No se encontro '$target' en la red ni por mDNS." "Red" "ERROR"
            Exit-Monitor 1 "No se pudo resolver '$target' por red ni mDNS"
        }
    }
    $profile.LastHost = $target
    Save-Profile
}

# MODO PROVISIONAMIENTO INITIAL PARA ORANGE PI 5B
if ($ProvisionOrangePi) {
    if (-not (Test-TcpPort $target 22 2000)) {
        Write-Ui "[!] No responde el puerto SSH (22) en $target." "Red" "ERROR"
        Write-Host "    En la Orange Pi 5B ejecuta: sudo apt update && sudo apt install -y openssh-server" -ForegroundColor Yellow
        Exit-Monitor 1 "Puerto 22 SSH sin respuesta en Orange Pi ($target)"
    }
    $okOpi = Install-OrangePiMonitorRemote -targetHost $target -profileObj $profile
    if (-not $okOpi) {
        Write-Ui "[!] Hubo un error configurando la Orange Pi 5B por SSH." "Red" "ERROR"
        Exit-Monitor 1 "Fallo configuracion SSH en Orange Pi ($target)"
    }
    if (Test-TcpPort $target 3389 2000) {
        Write-Ui "[OK] Puerto 3389 (pantalla remota) activo y verificado en $target!" "Green" "INFO"
    } else {
        Write-Ui "[!] xrdp se instalo pero el puerto 3389 aun no respondio en $target." "Yellow" "WARN"
    }
    $profile.LastHost = $target
    Save-Profile
    Exit-Monitor 0 "Provisionamiento Orange Pi OK ($target)"
}

# Esperar puerto 3389 (xrdp) si acaba de encender (hasta 75s en arranque normal, 15s si fue IP manual sin puerto 22)
if (-not (Test-TcpPort $target 3389 1500)) {
    $sshEarly = Test-TcpPort $target 22 1000
    Write-Log "Puerto 3389 cerrado inicialmente en $target (sshEarly=$sshEarly manual=$manualEntryUsed)" "WARN"
    $waitLoops = if ($manualEntryUsed -and -not $sshEarly) { 3 } else { 15 }
    Write-Host "[*] Esperando a que el servicio de pantalla (xrdp) este listo en $target..." -ForegroundColor Yellow
    $tries = 0
    while (-not (Test-TcpPort $target 3389 1500) -and $tries -lt $waitLoops) {
        Start-Sleep -Seconds 5
        $tries++
        Write-Host "." -NoNewline
    }
    Write-Host ""

    # Respaldo automatico si xrdp aun no esta instalado pero la placa responde por SSH
    $sshNow = Test-TcpPort $target 22 1500
    if (-not (Test-TcpPort $target 3389 1500) -and $sshNow) {
        Write-Host ""
        Write-Ui "[i] $boardLabel ya responde por SSH, pero el puerto de pantalla (3389) aun no esta activo." "Yellow" "WARN"
        $inst = Read-Host "Deseas verificar/instalar xrdp automaticamente por SSH ahora? (S/n)"
        if ($inst -eq "" -or $inst -match "^[sS]") {
            if ($profile.BoardType -eq "OrangePi5B") {
                $null = Install-OrangePiMonitorRemote -targetHost $target -profileObj $profile
            } else {
                $null = Install-RaspberryPiMonitorRemote -targetHost $target -profileObj $profile
            }
        }
    }

    if (-not (Test-TcpPort $target 3389 1500)) {
        $sshFinal = Test-TcpPort $target 22 1000
        Write-Ui "[!] El puerto 3389 no responde en $target (sshFinal=$sshFinal)." "Red" "ERROR"
        if ($profile.BoardType -eq "OrangePi5B") {
            Write-Host "    Asegurate de que Orange Pi tenga SSH activo (sudo apt install -y openssh-server) para terminar xrdp." -ForegroundColor Yellow
        } elseif (-not $sshFinal) {
            Write-Host "    No hay comunicacion por SSH (22) ni pantalla (3389) con '$target'." -ForegroundColor Yellow
            if ($profile.ConnectMode -eq "USB") {
                Write-Host "    Si usas Pi 4/5 por USB-C:" -ForegroundColor Yellow
                Write-Host "    - Verifica que el cable USB-C transmita datos y que el puerto del laptop entregue buena corriente (Pi 4 pide 2.5A-3A)." -ForegroundColor Gray
                Write-Host "    - Revisa en Administrador de dispositivos si quedo en Puertos (COM) en lugar de Remote NDIS." -ForegroundColor Gray
                Write-Host "    - Si persiste, usa cargador oficial + cable Ethernet directo (respaldo automatico)." -ForegroundColor Gray
            }
        } else {
            Write-Host "    SSH (22) si responde en $target, pero xrdp no pudo quedar activo." -ForegroundColor Yellow
            $wantDiag = Read-Host "Deseas ver por SSH el diagnostico interno (voltaje, SO, log de xrdp)? (S/n)"
            if ($wantDiag -eq "" -or $wantDiag -match "^[sS]") {
                Show-RemoteSshDiagnostics -targetHost $target -profileObj $profile
            }
        }
        Exit-Monitor 1 "Puerto 3389 sin respuesta en $target (sshFinal=$sshFinal)"
    }
}

$profile.LastHost = $target
Save-Profile

$rdpTarget = if ($target -match ':') {
    ($target.Trim('[', ']') -replace ':', '-' -replace '%', 's') + ".ipv6-literal.net"
} else {
    $target
}

if ($profile.PiUser -and $profile.PiPass) {
    try {
        & cmdkey /generic:"TERMSRV/$rdpTarget" /user:"$($profile.PiUser)" /pass:"$($profile.PiPass)" | Out-Null
    } catch {}
}

Write-Host ""
Write-Ui "[OK] Monitor listo! Abriendo Pantalla Completa hacia $target (usuario: $($profile.PiUser))..." "Green" "INFO"
$connType = if ($profile.ConnectMode -eq "AP") { 5 } else { 6 }
$rdpPrefix = if ($profile.BoardType -eq "OrangePi5B") { "opi" } else { "pi" }
$rdpFile = Join-Path $env:TEMP "${rdpPrefix}_monitor_fast.rdp"
$rdpConfig = @"
screen mode id:i:2
use multimon:i:0
session bpp:i:16
compression:i:1
keyboardhook:i:2
audiocapturemode:i:0
videoplaybackmode:i:1
connection type:i:$connType
networkautodetect:i:1
bandwidthautodetect:i:1
displayconnectionbar:i:1
disable wallpaper:i:1
allow font smoothing:i:0
allow desktop composition:i:0
disable full window drag:i:1
disable menu anims:i:1
disable themes:i:1
bitmapcachepersistenable:i:1
username:s:$($profile.PiUser)
full address:s:$rdpTarget
"@
[System.IO.File]::WriteAllText($rdpFile, $rdpConfig, [System.Text.UTF8Encoding]::new($false))
$rdpAvail = Test-RdpClientAvailable
if (-not $rdpAvail.Ok) {
    Write-Ui "[!] Falta cliente de Escritorio Remoto (mstsc.exe). Intentando reparacion automatica..." "Yellow" "WARN"
    $null = Invoke-WindowsPreflight -Board $profile.BoardType -Mode $profile.ConnectMode -FullSetup
    $rdpAvail = Test-RdpClientAvailable
}
$rdpLaunched = $false
if ($rdpAvail.HasMstsc) {
    try {
        Start-Process -FilePath $rdpAvail.MstscPath -ArgumentList "`"$rdpFile`"" -ErrorAction Stop
        $rdpLaunched = $true
    } catch {
        Write-Log "Error ejecutando $($rdpAvail.MstscPath): $($_.Exception.Message)" "ERROR"
    }
}
if (-not $rdpLaunched -and $rdpAvail.HasAltHandler) {
    try {
        Invoke-Item -LiteralPath $rdpFile -ErrorAction Stop
        $rdpLaunched = $true
    } catch {
        Write-Log "Error abriendo .rdp con cliente alternativo: $($_.Exception.Message)" "ERROR"
    }
}
if (-not $rdpLaunched) {
    Write-Ui "[ERROR] No se pudo abrir ningun cliente de Escritorio Remoto (mstsc.exe / Windows App)." "Red" "ERROR"
    Write-Host "    Soluciones en Windows 10/11:" -ForegroundColor Yellow
    Write-Host "    1) En Terminal (Administrador): sfc /scannow  y  DISM /Online /Cleanup-Image /RestoreHealth" -ForegroundColor Gray
    Write-Host "    2) O instala gratis 'Windows App' / 'Microsoft Remote Desktop' desde Microsoft Store." -ForegroundColor Gray
    Exit-Monitor 1 "Falta cliente RDP (mstsc.exe) o fallo al iniciar pantalla remota"
}
Exit-Monitor 0 "RDP lanzado hacia $target"
