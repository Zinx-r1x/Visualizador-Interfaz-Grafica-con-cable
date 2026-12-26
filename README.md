# Monitor Raspberry Pi / Orange Pi 5B (Plug & Play en Windows)

Convierte la pantalla de tu laptop Windows 10/11 en el **monitor externo interactivo** (pantalla, teclado y mouse) de tu **Raspberry Pi** u **Orange Pi 5B** sin comprar monitor HDMI ni capturadora.

---

## Requisitos Previos (Muy Importante)

- **La tarjeta microSD NO puede estar vacía (virgen).** Primero debes instalarle el sistema operativo usando **Raspberry Pi Imager** (recomendado: **Raspberry Pi OS 64-bit**).
- **Sistemas probados:**
  - Todas las pruebas en **Raspberry Pi (3, 4 y 5)** se realizaron en **Raspberry Pi OS 64-bit**.
  - Las pruebas en **Orange Pi 5B** se realizaron en **Ubuntu** (sobre memoria `eMMC` interna).
- **PC con Windows 10 o Windows 11**.

---

## Compatibilidad por Placa y Método de Conexión

| Placa | 1 Cable USB-C | Cable Ethernet | Wi-Fi AP (sin cables al PC) | Notas |
|---|:---:|:---:|:---:|---|
| **Raspberry Pi 4 / 5** | Sí | Sí | Sí | USB-C de datos lleva energía + pantalla en 1 solo cable |
| **Raspberry Pi 3** | No | Sí | Sí | Su puerto `MicroUSB` solo lleva electricidad, no datos |
| **Orange Pi 5B** | No | Sí | Sí | Probado en **Ubuntu** (`eMMC`). Usa cargador `5V 4A` |

```mermaid
flowchart TD
    A["1. microSD con Raspberry Pi OS 64-bit (desde Raspberry Pi Imager)"] --> B["2. Insertar microSD en tu PC Windows"]
    B --> C["3. Ejecutar Instalar_Monitor_Pi_1Archivo.bat"]
    C --> D["4. Elegir placa (Pi 3 / Pi 4-5 / Orange Pi 5B) y conexion"]
    D --> E["5. Pasar la microSD a la Pi y conectar (USB-C, Ethernet o Wi-Fi AP)"]
    E --> F["6. Abrir acceso directo en el Escritorio (Monitor Raspberry Pi)"]
```

---

## Guía Rápida Paso a Paso

### 1. Descarga el instalador todo-en-uno
Ve a la sección **Releases** de este repositorio y descarga **`Instalar_Monitor_Pi_1Archivo.bat`**.
*(También puedes usar los scripts fuente `.ps1` / `.bat` incluidos en el repositorio si quieres revisar o ejecutar el código directamente.)*

### 2. Prepara la tarjeta (o la Orange Pi 5B)
- **Para Raspberry Pi 3 / 4 / 5:**
  1. Asegúrate de que la **microSD ya tenga Raspberry Pi OS (64 bits)** instalado con **Raspberry Pi Imager**.
  2. **Deja la microSD insertada dentro de tu computador** (lector SD o adaptador USB).
  3. Ejecuta **`Instalar_Monitor_Pi_1Archivo.bat`** y elige tu placa, modo de conexión (`USB-C`, `Ethernet` o `Wi-Fi AP`), usuario y contraseña.
  4. Espera a que el programa configure y expulse la microSD de forma segura.
  5. Saca la microSD del PC e insértala en tu Raspberry Pi.
- **Para Orange Pi 5B (Ubuntu / eMMC):**
  1. No sacas ninguna tarjeta: su memoria `eMMC` está integrada con **Ubuntu**.
  2. Enchufa la Orange Pi a su cargador `5V 4A` y conéctala por cable **Ethernet** al PC.
  3. Ejecuta **`Instalar_Monitor_Pi_1Archivo.bat`**, elige **Orange Pi 5B** y sigue las instrucciones para enviar los paquetes por SSH.

### 3. Conecta y abre el monitor
- **USB-C (solo Pi 4 / 5):** conecta 1 cable USB-C de **datos** entre el PC y la Pi. Espera ~60–90 segundos en el primer arranque.
- **Ethernet (todas las placas):** conecta cargador en la placa + cable de red directo al PC.
- **Wi-Fi AP (todas las placas):** conecta solo el cargador en la placa, únete desde Windows a la red Wi-Fi que crea la placa (mismo nombre que tu usuario Linux) y espera ~60–90 segundos.
- Haz doble clic en el acceso directo creado en tu Escritorio (**`Monitor Raspberry Pi`** o **`Monitor Orange Pi 5B`**) para abrir la pantalla completa nativa (RDP / `xrdp`).

---

## Estructura del Repositorio

- `Conectar_Monitor_Pi.ps1` / `.bat` — conector automático (detección USB RNDIS, Ethernet, Wi-Fi AP, mDNS y diagnóstico).
- `preparar_sd.ps1` / `.bat` — aprovisionamiento de la tarjeta microSD en Windows.
- `instalar_todo.ps1` / `.bat` — instalación modular de entorno y dependencias.
- `docs/` — guía interactiva animada (si se incluye al publicar).
- `main.py`, `run.bat`, `core/`, `pi_server/` — versión Python anterior (**legacy**, conservada solo como referencia).
- **Releases** — contiene `Instalar_Monitor_Pi_1Archivo.bat` (con paquetes offline embebidos) y `rpi-usb-gadget-driver-setup.exe`.

---

## Licencia y Uso

Proyecto pensado para uso educativo y makers. Revisa los scripts `.ps1` y `.bat` antes de ejecutarlos en tu equipo.
