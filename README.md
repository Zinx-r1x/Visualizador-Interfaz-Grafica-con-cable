# 🍓 PiScreen Studio (Edición 100% Software - $0 Costo)

Convierte la pantalla de tu laptop en el **monitor externo interactivo** de tu Raspberry Pi sin comprar adaptadores, capturadoras ni ningún componente adicional.

Solo necesitas lo que ya tienes: **tu laptop, tu Raspberry Pi y un cable USB (o cable de red / Wi-Fi)**.

---

## ⚡ 3 Formas de Conectar Sin Gastar Nada

```mermaid
flowchart TD
    subgraph OpcionA["Método 1: Un solo cable USB (Recomendado)"]
        Pi1["Raspberry Pi 4 / 5 / Zero"] -->|Cable USB de datos/carga| Laptop1["Laptop (USB)"]
        Laptop1 -->|"PiScreen Studio"| Mon1["Alimentación + Pantalla Completa F11 + Touchpad y Teclado"]
    end

    subgraph OpcionB["Método 2: Monitor RDP Nativo de Windows (60 FPS)"]
        Pi2["Raspberry Pi (xrdp)"] -->|Misma Wi-Fi o Cable Ethernet| Laptop2["Laptop (Windows)"]
        Laptop2 -->|"mstsc /v:raspberrypi.local /f"| Mon2["Monitor Nativo 1080p60 a Pantalla Completa"]
    end

    subgraph OpcionC["Herramienta: ¿Pi nueva sin monitor previo?"]
        SD["Tarjeta MicroSD"] -->|Insertar en Laptop| Tool["PiScreen Studio: Pestaña 'Preparar SD'"]
        Tool -->|"1 Clic: Parchear SD"| Auto["Listo para conectar por USB directamente"]
    end
```

---

## 🚀 Guía Rápida: Cómo Usarlo Paso a Paso

### Si tu Raspberry Pi es nueva o no tienes monitor para configurarla:
1. Inserta la tarjeta **MicroSD** en tu laptop.
2. Abre **PiScreen Studio** haciendo doble clic en `run.bat`.
3. Ve a la pestaña **`💾 Preparar SD (Sin Monitor Previo)`**.
4. Haz clic en **`⚡ Activar Modo Monitor por Cable USB en la MicroSD`**.
5. Coloca la MicroSD en tu Raspberry Pi y conéctala a tu laptop con el cable USB.

### Si tu Raspberry Pi ya tiene sistema operativo instalado:
En la terminal de la Raspberry Pi (por SSH o directamente si ya tienes acceso), ejecuta:
```bash
sudo apt update && sudo apt install -y xrdp
```

### Para ver la pantalla de tu Raspberry Pi en tu laptop:
1. En tu laptop, abre **PiScreen Studio** (`run.bat` o `python main.py`).
2. Tienes dos opciones directas:
   - **Opción A (Visor Nativo PiScreen):** Haz clic en **`Conectar Monitor`** y presiona **`F11`** para pantalla completa.
   - **Opción B (Monitor RDP Fullscreen Nativo):** Haz clic en el botón azul **`🖥️ Monitor RDP Fullscreen`**. Windows abrirá la pantalla completa nativa de tu laptop a 1080p 60 FPS con sonido y control de periféricos.

---

## ⌨️ Atajos de Teclado

- **`F11` o Doble Clic:** Entrar / Salir de Pantalla Completa (modo monitor puro).
- **`Esc`:** Salir de pantalla completa o liberar el foco del ratón.
- **`Ctrl + S`:** Guardar una captura de pantalla en PNG en la carpeta `captures/`.
- **`Ctrl + R`:** Grabar video de la pantalla en formato MP4.
