#!/usr/bin/env bash
# ==============================================================================
# setup_pi.sh - Configuración Automática de Raspberry Pi como Monitor Externo
# ==============================================================================
# Este script:
# 1. Habilita el modo USB Gadget Ethernet (conexión directa por cable USB-C a la laptop)
# 2. Instala las dependencias de captura y streaming con baja latencia
# 3. Configura el servicio del sistema (systemd) para inicio automático
# ==============================================================================

set -e

echo "============================================================"
echo "    Configurador de Raspberry Pi para Monitor de Laptop    "
echo "============================================================"

# Verificar privilegios root
if [ "$EUID" -ne 0 ]; then
  echo "[!] Por favor ejecuta este script con sudo: sudo bash setup_pi.sh"
  exit 1
fi

# Detectar ruta del archivo de configuración de arranque
CONFIG_TXT="/boot/firmware/config.txt"
CMDLINE_TXT="/boot/firmware/cmdline.txt"

if [ ! -f "$CONFIG_TXT" ]; then
    CONFIG_TXT="/boot/config.txt"
    CMDLINE_TXT="/boot/cmdline.txt"
fi

echo "[*] Archivo de configuración detectado: $CONFIG_TXT"

# 1. Habilitar overlay dwc2 para USB OTG Gadget
if ! grep -q "dtoverlay=dwc2" "$CONFIG_TXT"; then
    echo "[*] Añadiendo dtoverlay=dwc2 a $CONFIG_TXT..."
    echo "" >> "$CONFIG_TXT"
    echo "# Habilitar modo USB Gadget Ethernet para conectar a laptop" >> "$CONFIG_TXT"
    echo "dtoverlay=dwc2" >> "$CONFIG_TXT"
else
    echo "[✓] dtoverlay=dwc2 ya está configurado en $CONFIG_TXT."
fi

# 2. Habilitar módulos g_ether en cmdline.txt
if ! grep -q "modules-load=dwc2,g_ether" "$CMDLINE_TXT"; then
    echo "[*] Configurando módulos dwc2 y g_ether en $CMDLINE_TXT..."
    sed -i 's/rootwait/rootwait modules-load=dwc2,g_ether/' "$CMDLINE_TXT"
else
    echo "[✓] modules-load=dwc2,g_ether ya está configurado en $CMDLINE_TXT."
fi

# 3. Instalar paquetes necesarios
echo "[*] Actualizando repositorios e instalando paquetes necesarios..."
apt-get update -y
apt-get install -y python3-pip python3-pil python3-opencv python3-pyautogui scrot xdotool || true

echo "[*] Instalando mss para captura de pantalla de alto rendimiento..."
python3 -m pip install mss --break-system-packages 2>/dev/null || pip3 install mss || true

# 4. Copiar script del servidor a /usr/local/bin
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SERVER_SRC="$SCRIPT_DIR/pi_streamer.py"

if [ -f "$SERVER_SRC" ]; then
    echo "[*] Instalando pi_streamer en /usr/local/bin/pi_streamer.py..."
    cp "$SERVER_SRC" /usr/local/bin/pi_streamer.py
    chmod +x /usr/local/bin/pi_streamer.py
else
    echo "[!] Advertencia: no se encontró pi_streamer.py en $SCRIPT_DIR"
fi

# 5. Crear e instalar servicio systemd
SERVICE_FILE="/etc/systemd/system/pi-screen.service"
echo "[*] Creando servicio systemd en $SERVICE_FILE..."

# Obtener usuario principal (generalmente pi o el primer usuario no root)
REAL_USER=$(logname 2>/dev/null || echo "pi")

cat <<EOF > "$SERVICE_FILE"
[Unit]
Description=Raspberry Pi Display Streamer & KVM
After=network.target graphical.target

[Service]
Type=simple
User=$REAL_USER
Environment=DISPLAY=:0
Environment=XAUTHORITY=/home/$REAL_USER/.Xauthority
ExecStart=/usr/bin/python3 /usr/local/bin/pi_streamer.py --fps 30 --quality 75
Restart=always
RestartSec=3

[Install]
WantedBy=graphical.target
EOF

systemctl daemon-reload
systemctl enable pi-screen.service

echo ""
echo "============================================================"
echo "          ¡Configuración completada con éxito!              "
echo "============================================================"
echo "Pasos siguientes:"
echo "1. Reinicia la Raspberry Pi: sudo reboot"
echo "2. Conecta un cable USB-C (o microUSB) desde el puerto de datos"
echo "   de la Raspberry Pi hacia tu laptop."
echo "3. Abre PiScreen Studio en tu laptop y conéctate a 'raspberrypi.local'"
echo "============================================================"
