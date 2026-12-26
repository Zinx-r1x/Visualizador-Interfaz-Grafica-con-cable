# Raspberry Pi - Servidor de Pantalla y KVM

Esta carpeta contiene los scripts para configurar la Raspberry Pi para que transmita su pantalla a la laptop.

## Métodos de Conexión Soportados

### Método 1: Conexión por Cable USB Directo (Modo Gadget OTG) - ¡Recomendado!
Con un solo cable USB (USB-C para Pi 4/5, microUSB para Pi Zero):
- Proporciona alimentación y red virtual de alta velocidad simultáneamente.
- No necesitas router, ni Wi-Fi, ni cables adicionales.

#### Instalación en 1 comando en la Raspberry Pi:
```bash
sudo bash setup_pi.sh
sudo reboot
```

### Método 2: Por Red Local (Wi-Fi o Cable Ethernet)
Si la Raspberry Pi ya está conectada a tu misma red Wi-Fi o mediante un cable de red Ethernet común a tu laptop:
Simplemente ejecuta:
```bash
python3 pi_streamer.py
```
O deja instalado el servicio systemd con `setup_pi.sh`.

### Método 3: Conexión mediante Tarjeta Capturadora HDMI USB
Si usas una tarjeta de captura USB (adaptador HDMI a USB de \$5-\$10 USD):
- **¡No necesitas instalar nada en la Raspberry Pi!**
- Funciona directamente conectando el HDMI de la Raspberry Pi a la capturadora en la laptop.
- Muestra el arranque, la BIOS, el logotipo de la frambuesa y cualquier sistema operativo (Raspberry Pi OS, RetroPie, Ubuntu, Kali, etc.).
