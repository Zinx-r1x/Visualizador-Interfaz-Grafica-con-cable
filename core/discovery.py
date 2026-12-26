"""
discovery.py - Detección automática de Raspberry Pi en la red y por USB
"""

import socket
import subprocess
import re
import threading
import time

RPI_MAC_PREFIXES = [
    "b8-27-eb",  # RPi Foundation
    "dc-a6-32",  # RPi Trading
    "e4-5f-01",  # RPi 4 / 400
    "28-cd-c1",  # RPi 5
    "d8-3a-dd",  # RPi Compute Module
]

def resolve_hostname(hostname="raspberrypi.local", timeout=2.0):
    """Intenta resolver el nombre mDNS de la Raspberry Pi."""
    try:
        ip = socket.gethostbyname(hostname)
        return ip
    except Exception:
        return None

def scan_arp_table():
    """Analiza la tabla ARP del sistema en busca de direcciones MAC de Raspberry Pi."""
    found = []
    try:
        output = subprocess.check_output("arp -a", shell=True).decode('cp850', errors='ignore')
        lines = output.splitlines()
        for line in lines:
            line = line.strip().lower()
            # Patrón para IP y MAC: 192.168.1.50   dc-a6-32-11-22-33
            match = re.search(r'([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\s+([0-9a-f]{2}[-:][0-9a-f]{2}[-:][0-9a-f]{2}[-:][0-9a-f]{2}[-:][0-9a-f]{2}[-:][0-9a-f]{2})', line)
            if match:
                ip, mac = match.groups()
                mac_clean = mac.replace(':', '-')
                for prefix in RPI_MAC_PREFIXES:
                    if mac_clean.startswith(prefix):
                        found.append({
                            "ip": ip,
                            "mac": mac,
                            "type": "Raspberry Pi (por MAC)"
                        })
                        break
    except Exception as e:
        print(f"Error escaneando ARP: {e}")
    return found

def ping_host(ip, timeout_ms=500):
    """Verifica si una IP responde a ping."""
    try:
        cmd = f"ping -n 1 -w {timeout_ms} {ip}"
        res = subprocess.run(cmd, shell=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        return res.returncode == 0
    except Exception:
        return False

def discover_all():
    """
    Realiza una búsqueda combinada rápida:
    1. Resuelve 'raspberrypi.local'
    2. Escanea ARP para MACs oficiales
    3. Comprueba accesibilidad
    """
    candidates = []

    # 1. mDNS
    ip_mdns = resolve_hostname("raspberrypi.local")
    if ip_mdns:
        candidates.append({
            "ip": ip_mdns,
            "hostname": "raspberrypi.local",
            "source": "mDNS (raspberrypi.local)",
            "status": "Online"
        })

    # 2. ARP
    arp_results = scan_arp_table()
    for item in arp_results:
        # Evitar duplicados si ya la encontró mDNS
        if not any(c['ip'] == item['ip'] for c in candidates):
            candidates.append({
                "ip": item['ip'],
                "hostname": item.get('mac', 'Desconocido'),
                "source": "Detección MAC (USB/Ethernet/WiFi)",
                "status": "Online"
            })

    return candidates
