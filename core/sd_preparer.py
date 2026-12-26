"""
sd_preparer.py - Preparador automático de tarjeta MicroSD para conexión USB directa
Permite configurar la Raspberry Pi 4 / 5 / Zero para usarla directamente con un cable USB
a la laptop sin necesidad de monitor previo, teclado, ni comandos SSH ($0 costo).
"""

import os
import string
import re

def get_pi_sd_drives():
    """Busca unidades extraíbles que contengan la partición de arranque (bootfs) de Raspberry Pi OS."""
    candidates = []
    for letter in string.ascii_uppercase:
        drive_path = f"{letter}:\\"
        if not os.path.exists(drive_path):
            continue

        cfg1 = os.path.join(drive_path, "config.txt")
        cfg2 = os.path.join(drive_path, "firmware", "config.txt")
        cmd1 = os.path.join(drive_path, "cmdline.txt")
        cmd2 = os.path.join(drive_path, "firmware", "cmdline.txt")

        if (os.path.exists(cfg1) or os.path.exists(cfg2)) and (os.path.exists(cmd1) or os.path.exists(cmd2)):
            candidates.append(drive_path)

    return candidates

def _is_bookworm_boot(boot_dir):
    """Detecta si la partición bootfs corresponde a Raspberry Pi OS Bookworm o posterior."""
    # En Bookworm suele existir kernel_2712.img o bcm2712-rpi-5-b.dtb
    if os.path.exists(os.path.join(boot_dir, "kernel_2712.img")) or os.path.exists(os.path.join(boot_dir, "bcm2712-rpi-5-b.dtb")):
        return True
    issue_path = os.path.join(boot_dir, "issue.txt")
    if os.path.exists(issue_path):
        try:
            with open(issue_path, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()
            if "2023" in txt or "2024" in txt or "2025" in txt or "2026" in txt or "bookworm" in txt.lower():
                return True
        except Exception:
            pass
    return False

def configure_sd_for_usb_cable_monitor(drive_path):
    """
    Configura la tarjeta SD para:
    1. Activar modo Gadget Ethernet por cable USB-C directo en Raspberry Pi 4 / 5 / Zero.
    2. Activar la pantalla gráfica VNC automáticamente en el primer arranque (sin usar SSH).
    3. Habilitar SSH por compatibilidad interna sin requerir intervención del usuario.
    """
    if not os.path.exists(drive_path):
        return False, f"La unidad {drive_path} no existe o fue desconectada."

    nested_firmware = os.path.exists(os.path.join(drive_path, "firmware", "config.txt"))
    boot_dir = os.path.join(drive_path, "firmware") if nested_firmware else drive_path

    cfg_file = os.path.join(boot_dir, "config.txt")
    cmd_file = os.path.join(boot_dir, "cmdline.txt")
    is_bookworm = _is_bookworm_boot(boot_dir)

    try:
        # 1. Modificar config.txt bajo [all] para que aplique correctamente a Raspberry Pi 4
        with open(cfg_file, "r", encoding="utf-8", errors="ignore") as f:
            cfg_content = f.read()

        if not re.search(r"(?m)^dtoverlay=dwc2,dr_mode=peripheral\s*$", cfg_content):
            with open(cfg_file, "a", encoding="utf-8") as f:
                f.write("\n[all]\n# Habilitado por PiScreen Studio para conexion directa por Cable USB\ndtoverlay=dwc2,dr_mode=peripheral\n")

        # 2. Modificar cmdline.txt (todo en una única línea)
        with open(cmd_file, "r", encoding="utf-8", errors="ignore") as f:
            cmd_content = " ".join(f.read().splitlines()).strip()

        if "modules-load=dwc2,g_ether" not in cmd_content:
            if "rootwait" in cmd_content:
                cmd_content = cmd_content.replace("rootwait", "rootwait modules-load=dwc2,g_ether", 1)
            else:
                cmd_content = f"{cmd_content} modules-load=dwc2,g_ether"

        firstrun_script_name = "firstrun_monitor.sh"
        firstrun_path_linux = f"/boot/firmware/{firstrun_script_name}" if is_bookworm else f"/boot/{firstrun_script_name}"

        if "systemd.run=" not in cmd_content:
            cmd_content = f"{cmd_content} systemd.run={firstrun_path_linux} systemd.run_success_action=reboot"

        with open(cmd_file, "w", newline="\n", encoding="utf-8") as f:
            f.write(cmd_content + "\n")

        # 3. Script de primer arranque que activa VNC y limpia cmdline.txt antes de reiniciar
        firstrun_local_path = os.path.join(boot_dir, firstrun_script_name)
        firstrun_code = f"""#!/bin/sh
raspi-config nonint do_vnc 0 2>/dev/null || true
systemctl enable wayvnc 2>/dev/null || true
systemctl enable vncserver-x11-serviced 2>/dev/null || true
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g' /boot/firmware/cmdline.txt /boot/cmdline.txt 2>/dev/null || true
rm -f /boot/firmware/{firstrun_script_name} /boot/{firstrun_script_name}
exit 0
"""
        with open(firstrun_local_path, "w", newline="\n", encoding="utf-8") as f:
            f.write(firstrun_code)

        # 4. Crear archivo 'ssh' vacío por compatibilidad
        ssh_file = os.path.join(boot_dir, "ssh")
        if not os.path.exists(ssh_file):
            with open(ssh_file, "w") as f:
                pass

        return True, "¡Tarjeta SD configurada exitosamente para Raspberry Pi 4 (Cable USB + VNC automático)!"
    except Exception as e:
        return False, f"Error modificando tarjeta SD: {e}"

# Alias para compatibilidad
configure_sd_for_usb_gadget = configure_sd_for_usb_cable_monitor
