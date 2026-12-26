"""
main.py - PiScreen Studio (Edición 100% Software - Sin compras de hardware)
Convierte la pantalla de tu laptop en un monitor externo interactivo para tu Raspberry Pi
utilizando únicamente tu cable USB existente, cable de red Ethernet o conexión Wi-Fi.
"""

import os
import sys
import time
import subprocess
import threading
import tkinter as tk
from tkinter import messagebox
import customtkinter as ctk
from PIL import Image, ImageTk
import cv2

# Importar módulos locales del núcleo
from core.capture_manager import VideoCaptureEngine, list_video_devices
from core.audio_bridge import AudioBridge, list_audio_inputs, list_audio_outputs, auto_detect_capture_card_audio
from core.recorder import MediaRecorder
from core.network_receiver import NetworkStreamClient, launch_rdp, open_web_stream
from core.discovery import discover_all, ping_host
from core.sd_preparer import get_pi_sd_drives, configure_sd_for_usb_gadget

# Configuración visual de CustomTkinter
ctk.set_appearance_mode("Dark")
ctk.set_default_color_theme("blue")

class PiScreenStudio(ctk.CTk):
    def __init__(self):
        super().__init__()

        self.title("PiScreen Studio - Monitor de Laptop para Raspberry Pi (100% Software)")
        self.geometry("1180x760")
        self.minsize(850, 580)

        # Configuración de rutas
        self.base_dir = os.path.dirname(os.path.abspath(__file__))
        self.captures_dir = os.path.join(self.base_dir, "captures")
        os.makedirs(self.captures_dir, exist_ok=True)

        # Motores
        self.net_client = NetworkStreamClient()
        self.capture_engine = VideoCaptureEngine()
        self.audio_bridge = AudioBridge()
        self.media_recorder = MediaRecorder(self.captures_dir)

        # Estado (Por defecto: Modo Red / Cable USB sin compras)
        self.current_mode = "network"
        self.is_fullscreen = False
        self.aspect_mode = "fit"
        self.rotation = 0
        self.kvm_enabled = True
        self.auto_reconnect = False
        self.tk_image_ref = None

        # Inicializar interfaz gráfica
        self._build_ui()
        self._setup_keybindings()

        # Iniciar bucle de renderizado a 60 FPS
        self.after(20, self._render_loop)

        # Iniciar escaneo inicial en segundo plano
        self.after(500, self._initial_auto_scan)

    def _build_ui(self):
        # ---------------- Barra Superior (Header & Quick Actions) ----------------
        self.header_frame = ctk.CTkFrame(self, height=52, corner_radius=0, fg_color="#18181b")
        self.header_frame.pack(fill="x", side="top")

        # Título y logotipo
        self.logo_label = ctk.CTkLabel(
            self.header_frame,
            text="🍓 PiScreen Studio",
            font=ctk.CTkFont(size=18, weight="bold"),
            text_color="#f43f5e"
        )
        self.logo_label.pack(side="left", padx=(16, 8), pady=8)

        self.subtitle_label = ctk.CTkLabel(
            self.header_frame,
            text="|  Monitor Externo (100% Software)",
            font=ctk.CTkFont(size=13),
            text_color="#94a3b8"
        )
        self.subtitle_label.pack(side="left", padx=(0, 16), pady=8)

        # Indicadores de estado
        self.status_badge = ctk.CTkLabel(
            self.header_frame,
            text="● Desconectado",
            font=ctk.CTkFont(size=12, weight="bold"),
            text_color="#94a3b8",
            fg_color="#27272a",
            corner_radius=6,
            padx=10,
            pady=3
        )
        self.status_badge.pack(side="left", padx=4)

        self.fps_badge = ctk.CTkLabel(
            self.header_frame,
            text="0.0 FPS",
            font=ctk.CTkFont(size=12, weight="bold"),
            text_color="#38bdf8",
            fg_color="#1e293b",
            corner_radius=6,
            padx=8,
            pady=3
        )
        self.fps_badge.pack(side="left", padx=4)

        self.res_badge = ctk.CTkLabel(
            self.header_frame,
            text="--- x ---",
            font=ctk.CTkFont(size=12),
            text_color="#a1a1aa",
            fg_color="#27272a",
            corner_radius=6,
            padx=8,
            pady=3
        )
        self.res_badge.pack(side="left", padx=4)

        # Botones de acción rápida a la derecha
        self.btn_fullscreen = ctk.CTkButton(
            self.header_frame,
            text="⛶ Pantalla Completa (F11)",
            width=150,
            height=32,
            fg_color="#e11d48",
            hover_color="#be123c",
            command=self.toggle_fullscreen
        )
        self.btn_fullscreen.pack(side="right", padx=(6, 16), pady=8)

        self.btn_record = ctk.CTkButton(
            self.header_frame,
            text="🔴 Grabar MP4",
            width=100,
            height=32,
            fg_color="#3f3f46",
            hover_color="#52525b",
            command=self.toggle_recording
        )
        self.btn_record.pack(side="right", padx=6, pady=8)

        self.btn_screenshot = ctk.CTkButton(
            self.header_frame,
            text="📸 Captura",
            width=85,
            height=32,
            fg_color="#3f3f46",
            hover_color="#52525b",
            command=self.take_screenshot
        )
        self.btn_screenshot.pack(side="right", padx=6, pady=8)

        self.btn_rotate = ctk.CTkButton(
            self.header_frame,
            text="🔄 0°",
            width=65,
            height=32,
            fg_color="#3f3f46",
            hover_color="#52525b",
            command=self._cycle_rotation
        )
        self.btn_rotate.pack(side="right", padx=6, pady=8)

        # ---------------- Contenedor Principal con Tabs ----------------
        self.tabview = ctk.CTkTabview(self, corner_radius=10, fg_color="#18181b")
        self.tabview.pack(fill="both", expand=True, padx=12, pady=(6, 12))

        # Pestaña Principal: Modo Software (Sin compras)
        self.tab_software = self.tabview.add("⚡ Monitor por Cable USB / Red (Sin Compras)")
        self.tab_sd = self.tabview.add("💾 Preparar SD (Sin Monitor Previo)")
        self.tab_guide = self.tabview.add("🧭 Instrucciones Paso a Paso")
        self.tab_hdmi = self.tabview.add("📹 Opcional: Capturadora HDMI USB")

        # Construir contenido de cada pestaña
        self._build_software_tab()
        self._build_sd_tab()
        self._build_guide_tab()
        self._build_hdmi_tab()

        self.tabview._segmented_button.configure(command=self._on_tab_changed)

        # Notificaciones Toast flotantes
        self.toast_label = ctk.CTkLabel(
            self,
            text="",
            font=ctk.CTkFont(size=12, weight="bold"),
            text_color="#ffffff",
            fg_color="#059669",
            corner_radius=8,
            padx=16,
            pady=6
        )

    # =========================================================================
    # PESTAÑA PRINCIPAL: MONITOR POR CABLE USB / RED (100% SOFTWARE)
    # =========================================================================
    def _build_software_tab(self):
        self.net_container = ctk.CTkFrame(self.tab_software, fg_color="transparent")
        self.net_container.pack(fill="both", expand=True)

        # Canvas para video interactivo con KVM
        self.canvas_net = tk.Canvas(self.net_container, bg="#09090b", highlightthickness=0)
        self.canvas_net.pack(fill="both", expand=True, padx=4, pady=4)
        self.canvas_net.bind("<Double-Button-1>", lambda e: self.toggle_fullscreen())

        # Bindings interactivos (KVM)
        self.canvas_net.bind("<Motion>", self._kvm_on_mouse_move)
        self.canvas_net.bind("<ButtonPress-1>", lambda e: self._kvm_on_mouse_btn(e, "left", True))
        self.canvas_net.bind("<ButtonRelease-1>", lambda e: self._kvm_on_mouse_btn(e, "left", False))
        self.canvas_net.bind("<ButtonPress-3>", lambda e: self._kvm_on_mouse_btn(e, "right", True))
        self.canvas_net.bind("<ButtonRelease-3>", lambda e: self._kvm_on_mouse_btn(e, "right", False))
        self.canvas_net.bind("<MouseWheel>", self._kvm_on_mouse_scroll)
        self.canvas_net.bind("<Key>", self._kvm_on_key)

        # Panel de conexión de red inferior
        ctrl_frame = ctk.CTkFrame(self.net_container, height=62, fg_color="#202024", corner_radius=8)
        ctrl_frame.pack(fill="x", padx=4, pady=(4, 0))

        lbl_ip = ctk.CTkLabel(ctrl_frame, text="Conexión Pi:", font=ctk.CTkFont(weight="bold"))
        lbl_ip.pack(side="left", padx=(12, 6), pady=8)

        self.entry_net_host = ctk.CTkEntry(ctrl_frame, width=170, placeholder_text="raspberrypi.local")
        self.entry_net_host.insert(0, "raspberrypi.local")
        self.entry_net_host.pack(side="left", padx=4, pady=8)

        self.btn_auto_discover = ctk.CTkButton(
            ctrl_frame,
            text="🔍 Buscar Pi",
            width=90,
            fg_color="#3f3f46",
            hover_color="#52525b",
            command=self._start_auto_discovery
        )
        self.btn_auto_discover.pack(side="left", padx=4, pady=8)

        # Switch KVM
        self.switch_kvm = ctk.CTkSwitch(
            ctrl_frame,
            text="Control KVM (Touchpad y Teclado)",
            command=self._toggle_kvm
        )
        self.switch_kvm.select()
        self.switch_kvm.pack(side="left", padx=(14, 8), pady=8)

        # Botón Monitor RDP Pantalla Completa (Nativo Windows 1080p60)
        btn_rdp_full = ctk.CTkButton(
            ctrl_frame,
            text="🖥️ Monitor RDP Fullscreen",
            width=150,
            fg_color="#2563eb",
            hover_color="#1d4ed8",
            command=self._launch_fullscreen_rdp
        )
        btn_rdp_full.pack(side="left", padx=6, pady=8)

        # Botón Web Stream
        btn_web = ctk.CTkButton(
            ctrl_frame,
            text="🌐 Web",
            width=65,
            fg_color="#4f46e5",
            hover_color="#4338ca",
            command=self._open_web_viewer
        )
        btn_web.pack(side="left", padx=4, pady=8)

        # Botón Conectar / Desconectar
        self.btn_toggle_net = ctk.CTkButton(
            ctrl_frame,
            text="Conectar Monitor",
            fg_color="#059669",
            hover_color="#047857",
            width=135,
            font=ctk.CTkFont(weight="bold"),
            command=self._toggle_net_stream
        )
        self.btn_toggle_net.pack(side="right", padx=(6, 12), pady=8)

    # =========================================================================
    # PESTAÑA: PREPARAR TARJETA SD (SOLUCIÓN SIN MONITOR PREVIO)
    # =========================================================================
    def _build_sd_tab(self):
        container = ctk.CTkScrollableFrame(self.tab_sd, fg_color="transparent")
        container.pack(fill="both", expand=True, padx=12, pady=12)

        title = ctk.CTkLabel(
            container,
            text="Configurador Automático de Tarjeta MicroSD ($0 Costo)",
            font=ctk.CTkFont(size=20, weight="bold"),
            text_color="#38bdf8"
        )
        title.pack(anchor="w", padx=12, pady=(8, 4))

        desc = ctk.CTkLabel(
            container,
            text=(
                "Si tu Raspberry Pi es nueva o no tienes ningún monitor físico para configurarla inicialmente,\n"
                "esta herramienta modifica tu tarjeta MicroSD en 1 segundo para que funcione con tu cable USB directamente:"
            ),
            font=ctk.CTkFont(size=13),
            text_color="#94a3b8",
            justify="left"
        )
        desc.pack(anchor="w", padx=12, pady=(0, 16))

        # Caja de Acción
        card = ctk.CTkFrame(container, fg_color="#1e1e24", corner_radius=10)
        card.pack(fill="x", padx=12, pady=8)

        lbl_step1 = ctk.CTkLabel(
            card,
            text="Paso 1: Inserta la tarjeta MicroSD de tu Raspberry Pi en tu laptop",
            font=ctk.CTkFont(size=15, weight="bold"),
            text_color="#f8fafc"
        )
        lbl_step1.pack(anchor="w", padx=16, pady=(16, 6))

        # Selector de Unidad
        drive_row = ctk.CTkFrame(card, fg_color="transparent")
        drive_row.pack(fill="x", padx=16, pady=8)

        lbl_d = ctk.CTkLabel(drive_row, text="Unidad SD detectada:", font=ctk.CTkFont(weight="bold"))
        lbl_d.pack(side="left", padx=(0, 8))

        self.combo_sd_drives = ctk.CTkComboBox(drive_row, values=["Buscando unidades..."], width=180)
        self.combo_sd_drives.pack(side="left", padx=4)

        btn_refresh_sd = ctk.CTkButton(
            drive_row,
            text="🔄 Detectar SD",
            width=110,
            fg_color="#3f3f46",
            command=self._refresh_sd_drives
        )
        btn_refresh_sd.pack(side="left", padx=8)

        # Botón de Parcheo
        lbl_step2 = ctk.CTkLabel(
            card,
            text="Paso 2: Haz clic en el botón para activar el Modo Monitor por Cable USB (Sin SSH)",
            font=ctk.CTkFont(size=15, weight="bold"),
            text_color="#f8fafc"
        )
        lbl_step2.pack(anchor="w", padx=16, pady=(16, 6))

        btn_patch = ctk.CTkButton(
            card,
            text="⚡ Activar Modo Monitor por Cable USB en la MicroSD",
            font=ctk.CTkFont(size=14, weight="bold"),
            height=40,
            fg_color="#0284c7",
            hover_color="#0369a1",
            command=self._patch_sd_card
        )
        btn_patch.pack(fill="x", padx=16, pady=(8, 16))

        # Paso 3
        card2 = ctk.CTkFrame(container, fg_color="#1e1e24", corner_radius=10)
        card2.pack(fill="x", padx=12, pady=12)

        lbl_step3 = ctk.CTkLabel(
            card2,
            text="Paso 3: Conexión física y visualización en tu pantalla",
            font=ctk.CTkFont(size=15, weight="bold"),
            text_color="#10b981"
        )
        lbl_step3.pack(anchor="w", padx=16, pady=(14, 6))

        steps_text = (
            "1. Retira la MicroSD de tu laptop y colócala en tu Raspberry Pi.\n"
            "2. Conecta un solo cable USB-C (o micro-USB en Pi Zero) desde el puerto de datos/energía de la Pi a tu laptop.\n"
            "   (La laptop le suministra energía y crea una red virtual ultrarrápida simultáneamente).\n"
            "3. Espera 45 segundos a que la Raspberry Pi inicie por primera vez.\n"
            "4. Regresa a la pestaña 'Monitor por Cable USB / Red' y haz clic en 'Conectar Monitor'."
        )
        lbl_steps = ctk.CTkLabel(card2, text=steps_text, justify="left", font=ctk.CTkFont(size=13), text_color="#cbd5e1")
        lbl_steps.pack(anchor="w", padx=16, pady=(0, 16))

        self.after(600, self._refresh_sd_drives)

    # =========================================================================
    # PESTAÑA: INSTRUCCIONES PASO A PASO (SIN COMPRAS)
    # =========================================================================
    def _build_guide_tab(self):
        scroll = ctk.CTkScrollableFrame(self.tab_guide, fg_color="transparent")
        scroll.pack(fill="both", expand=True, padx=8, pady=8)

        title = ctk.CTkLabel(
            scroll,
            text="3 Formas de Usar tu Laptop como Monitor (100% Gratis - Sin Compras)",
            font=ctk.CTkFont(size=20, weight="bold"),
            text_color="#f8fafc"
        )
        title.pack(anchor="w", padx=16, pady=(12, 4))

        # Método 1: Cable USB-C Directo
        c1 = ctk.CTkFrame(scroll, fg_color="#1e1e24", corner_radius=10)
        c1.pack(fill="x", padx=16, pady=8)
        lbl_c1_t = ctk.CTkLabel(c1, text="Método A: Con un Solo Cable USB (Alimentación + Pantalla)", font=ctk.CTkFont(size=16, weight="bold"), text_color="#38bdf8")
        lbl_c1_t.pack(anchor="w", padx=16, pady=(12, 4))
        txt_c1 = (
            "• Cable: Usa el cable USB que ya tienes para conectar tu teléfono o alimentar la Pi.\n"
            "• Conecta la Pi a la laptop: Windows detectará un adaptador de red virtual (RNDIS/Ethernet por USB).\n"
            "• Si tu Pi ya tiene sistema: Ejecuta 'sudo bash setup_pi.sh' dentro de la carpeta 'pi_server'.\n"
            "• Si tu Pi es nueva: Usa la pestaña 'Preparar SD' en esta aplicación para habilitarlo sin monitor previo."
        )
        ctk.CTkLabel(c1, text=txt_c1, justify="left", font=ctk.CTkFont(size=13), text_color="#e2e8f0").pack(anchor="w", padx=16, pady=(0, 12))

        # Método 2: Misma Red Wi-Fi o Cable Ethernet Directo + RDP
        c2 = ctk.CTkFrame(scroll, fg_color="#1e1e24", corner_radius=10)
        c2.pack(fill="x", padx=16, pady=8)
        lbl_c2_t = ctk.CTkLabel(c2, text="Método B: Escritorio Remoto Nativo de Windows (RDP / xrdp - 60 FPS)", font=ctk.CTkFont(size=16, weight="bold"), text_color="#a855f7")
        lbl_c2_t.pack(anchor="w", padx=16, pady=(12, 4))
        txt_c2 = (
            "• En la Raspberry Pi, instala el servidor xrdp con este comando:\n"
            "      sudo apt update && sudo apt install -y xrdp\n"
            "• En PiScreen Studio, presiona el botón '🖥️ Monitor RDP Fullscreen'.\n"
            "• Windows abrirá el monitor en Pantalla Completa nativa (1920x1080 @ 60 FPS) con aceleración por hardware.\n"
            "• Es idéntico a tener un monitor físico conectado con soporte total de sonido y teclado."
        )
        ctk.CTkLabel(c2, text=txt_c2, justify="left", font=ctk.CTkFont(size=13), text_color="#e2e8f0").pack(anchor="w", padx=16, pady=(0, 12))

        # Atajos
        c3 = ctk.CTkFrame(scroll, fg_color="#1e1e24", corner_radius=10)
        c3.pack(fill="x", padx=16, pady=8)
        lbl_c3_t = ctk.CTkLabel(c3, text="Atajos Rápidos de Pantalla", font=ctk.CTkFont(size=15, weight="bold"), text_color="#fbbf24")
        lbl_c3_t.pack(anchor="w", padx=16, pady=(12, 4))
        txt_c3 = (
            "• F11 o Doble Clic: Activa / Desactiva el modo PANTALLA COMPLETA (Monitor Puro sin bordes)\n"
            "• Esc: Salir de Pantalla Completa o liberar el control del ratón KVM\n"
            "• Ctrl + S: Guardar captura de pantalla en PNG en la carpeta 'captures/'\n"
            "• Ctrl + R: Iniciar o detener grabación de video en MP4"
        )
        ctk.CTkLabel(c3, text=txt_c3, justify="left", font=ctk.CTkFont(size=13), text_color="#e2e8f0").pack(anchor="w", padx=16, pady=(0, 12))

    # =========================================================================
    # PESTAÑA: CAPTURADORA HDMI (OPCIONAL)
    # =========================================================================
    def _build_hdmi_tab(self):
        self.hdmi_container = ctk.CTkFrame(self.tab_hdmi, fg_color="transparent")
        self.hdmi_container.pack(fill="both", expand=True)

        self.canvas_hdmi = tk.Canvas(self.hdmi_container, bg="#09090b", highlightthickness=0)
        self.canvas_hdmi.pack(fill="both", expand=True, padx=4, pady=4)
        self.canvas_hdmi.bind("<Double-Button-1>", lambda e: self.toggle_fullscreen())

        ctrl_frame = ctk.CTkFrame(self.hdmi_container, height=60, fg_color="#202024", corner_radius=8)
        ctrl_frame.pack(fill="x", padx=4, pady=(4, 0))

        lbl_dev = ctk.CTkLabel(ctrl_frame, text="Dispositivo:", font=ctk.CTkFont(weight="bold"))
        lbl_dev.pack(side="left", padx=(12, 6), pady=8)

        self.combo_video_dev = ctk.CTkComboBox(ctrl_frame, values=["Buscando..."], width=230)
        self.combo_video_dev.pack(side="left", padx=4, pady=8)

        btn_refresh = ctk.CTkButton(ctrl_frame, text="🔄", width=36, fg_color="#3f3f46", command=self._refresh_hardware_devices)
        btn_refresh.pack(side="left", padx=4, pady=8)

        self.btn_toggle_hdmi = ctk.CTkButton(
            ctrl_frame,
            text="Conectar HDMI",
            fg_color="#059669",
            hover_color="#047857",
            width=120,
            command=self._toggle_hdmi_stream
        )
        self.btn_toggle_hdmi.pack(side="right", padx=(6, 12), pady=8)

    # =========================================================================
    # LÓGICA DE CONTROL Y CONEXIONES
    # =========================================================================
    def _initial_auto_scan(self):
        """Intenta buscar si la Raspberry Pi ya está disponible por USB o red."""
        def worker():
            results = discover_all()
            if results:
                ip = results[0]["ip"]
                self.entry_net_host.delete(0, "end")
                self.entry_net_host.insert(0, ip)
                self.after(0, lambda: self._show_toast(f"Raspberry Pi detectada en {ip}"))
        threading.Thread(target=worker, daemon=True).start()

    def _toggle_net_stream(self):
        if self.net_client.is_connected:
            self.net_client.disconnect()
            self.btn_toggle_net.configure(text="Conectar Monitor", fg_color="#059669")
            self.status_badge.configure(text="● Desconectado", text_color="#94a3b8")
            self._show_toast("Monitor por Red/USB desconectado")
        else:
            host = self.entry_net_host.get().strip() or "raspberrypi.local"
            self.net_client.connect(host=host, port=5905)
            self.btn_toggle_net.configure(text="Desconectar", fg_color="#dc2626")
            self.status_badge.configure(text="● Conectando...", text_color="#f59e0b")
            self.current_mode = "network"
            self._show_toast(f"Conectando a {host}...")

    def _launch_fullscreen_rdp(self):
        """Abre el Escritorio Remoto nativo de Windows en Pantalla Completa (1080p)."""
        host = self.entry_net_host.get().strip() or "raspberrypi.local"
        try:
            # El modificador /f abre en pantalla completa real
            subprocess.Popen(f'mstsc.exe /v:{host} /f', shell=True)
            self._show_toast(f"Abriendo Monitor RDP Fullscreen hacia {host}...")
        except Exception as e:
            messagebox.showerror("Error RDP", f"No se pudo iniciar el Escritorio Remoto: {e}")

    def _open_web_viewer(self):
        host = self.entry_net_host.get().strip() or "raspberrypi.local"
        ok, msg = open_web_stream(host, 8080)
        self._show_toast(msg)

    def _start_auto_discovery(self):
        self.btn_auto_discover.configure(state="disabled", text="Buscando...")
        def worker():
            results = discover_all()
            self.after(0, lambda: self._on_discovery_finished(results))
        threading.Thread(target=worker, daemon=True).start()

    def _on_discovery_finished(self, results):
        self.btn_auto_discover.configure(state="normal", text="🔍 Buscar Pi")
        if results:
            ip = results[0]["ip"]
            self.entry_net_host.delete(0, "end")
            self.entry_net_host.insert(0, ip)
            self._show_toast(f"¡Raspberry Pi detectada en {ip}!")
        else:
            self._show_toast("No se detectó Raspberry Pi aún")

    def _refresh_sd_drives(self):
        drives = get_pi_sd_drives()
        if drives:
            self.combo_sd_drives.configure(values=drives)
            self.combo_sd_drives.set(drives[0])
            self._show_toast(f"Unidad SD detectada en {drives[0]}")
        else:
            # Listar todas las unidades disponibles como fallback
            import string
            all_d = [f"{l}:\\" for l in string.ascii_uppercase if os.path.exists(f"{l}:\\") and l != "C"]
            if all_d:
                self.combo_sd_drives.configure(values=all_d)
                self.combo_sd_drives.set(all_d[0])
            else:
                self.combo_sd_drives.configure(values=["No se detectó SD"])
                self.combo_sd_drives.set("No se detectó SD")

    def _patch_sd_card(self):
        drive = self.combo_sd_drives.get()
        if not drive or "No" in drive:
            messagebox.showwarning("Atención", "Inserta la tarjeta MicroSD de la Raspberry Pi en tu laptop primero.")
            return

        ok, msg = configure_sd_for_usb_gadget(drive)
        if ok:
            messagebox.showinfo("Configuración Completada", msg + "\n\nAhora puedes expulsar la tarjeta, colocarla en tu Raspberry Pi y conectarla con tu cable USB a la laptop.")
        else:
            messagebox.showerror("Error", msg)

    def _toggle_hdmi_stream(self):
        if self.capture_engine.is_running:
            self.capture_engine.stop()
            self.btn_toggle_hdmi.configure(text="Conectar HDMI", fg_color="#059669")
        else:
            self.capture_engine.start(device_index=0, width=1920, height=1080, fps=60)
            self.btn_toggle_hdmi.configure(text="Desconectar", fg_color="#dc2626")
            self.current_mode = "hdmi"

    def _refresh_hardware_devices(self):
        devs = list_video_devices()
        opts = [name for _, name in devs] if devs else ["Sin capturadora detectada"]
        self.combo_video_dev.configure(values=opts)
        self.combo_video_dev.set(opts[0])

    def _toggle_kvm(self):
        self.kvm_enabled = bool(self.switch_kvm.get())

    def _cycle_rotation(self):
        rotations = [0, 90, 180, 270]
        curr_idx = rotations.index(self.rotation)
        self.rotation = rotations[(curr_idx + 1) % len(rotations)]
        self.btn_rotate.configure(text=f"🔄 {self.rotation}°")

    def _on_tab_changed(self, choice):
        if "Capturadora" in choice:
            self.current_mode = "hdmi"
        else:
            self.current_mode = "network"

    # =========================================================================
    # EVENTOS KVM (RATÓN Y TECLADO)
    # =========================================================================
    def _kvm_on_mouse_move(self, event):
        if not self.kvm_enabled or not self.net_client.is_connected:
            return
        cw = max(1, self.canvas_net.winfo_width())
        ch = max(1, self.canvas_net.winfo_height())
        self.net_client.send_input_event({
            "type": "mouse_move",
            "x": max(0.0, min(1.0, event.x / cw)),
            "y": max(0.0, min(1.0, event.y / ch))
        })

    def _kvm_on_mouse_btn(self, event, button, pressed):
        if not self.kvm_enabled or not self.net_client.is_connected:
            return
        self.canvas_net.focus_set()
        self.net_client.send_input_event({
            "type": "mouse_down" if pressed else "mouse_up",
            "button": button
        })

    def _kvm_on_mouse_scroll(self, event):
        if not self.kvm_enabled or not self.net_client.is_connected:
            return
        dy = 1 if event.delta > 0 else -1
        self.net_client.send_input_event({"type": "mouse_scroll", "dy": dy})

    def _kvm_on_key(self, event):
        if not self.kvm_enabled or not self.net_client.is_connected:
            return
        if event.keysym == "Escape":
            self.switch_kvm.deselect()
            self._toggle_kvm()
            return
        self.net_client.send_input_event({"type": "key_press", "key": event.keysym})

    # =========================================================================
    # PANTALLA COMPLETA & GRABACIÓN & CAPTURAS
    # =========================================================================
    def _setup_keybindings(self):
        self.bind("<F11>", lambda e: self.toggle_fullscreen())
        self.bind("<Escape>", lambda e: self._on_escape_pressed())
        self.bind("<Control-s>", lambda e: self.take_screenshot())
        self.bind("<Control-S>", lambda e: self.take_screenshot())
        self.bind("<Control-r>", lambda e: self.toggle_recording())
        self.bind("<Control-R>", lambda e: self.toggle_recording())

    def _on_escape_pressed(self):
        if self.is_fullscreen:
            self.toggle_fullscreen()
        if self.kvm_enabled:
            self.switch_kvm.deselect()
            self._toggle_kvm()

    def toggle_fullscreen(self):
        self.is_fullscreen = not self.is_fullscreen
        self.attributes("-fullscreen", self.is_fullscreen)

        if self.is_fullscreen:
            self.header_frame.pack_forget()
            self.tabview.pack_forget()

            target_canvas = self.canvas_net if self.current_mode == "network" else self.canvas_hdmi
            target_canvas.pack_forget()
            target_canvas.pack(in_=self, fill="both", expand=True)
            self.btn_fullscreen.configure(text="⛶ Salir (Esc)")
            self._show_toast("Modo Monitor Completo (Pulsa Esc o F11 para salir)")
        else:
            if self.current_mode == "network":
                self.canvas_net.pack_forget()
                self.canvas_net.pack(in_=self.net_container, fill="both", expand=True, padx=4, pady=4)
            else:
                self.canvas_hdmi.pack_forget()
                self.canvas_hdmi.pack(in_=self.hdmi_container, fill="both", expand=True, padx=4, pady=4)

            self.header_frame.pack(fill="x", side="top", before=self.toast_label)
            self.tabview.pack(fill="both", expand=True, padx=12, pady=(6, 12))
            self.btn_fullscreen.configure(text="⛶ Pantalla Completa (F11)")

    def take_screenshot(self):
        engine = self.net_client if self.current_mode == "network" else self.capture_engine
        _, bgr = engine.get_processed_frame()
        if bgr is None:
            self._show_toast("No hay señal para capturar")
            return
        path, msg = self.media_recorder.take_screenshot(bgr)
        self._show_toast(msg)

    def toggle_recording(self):
        if self.media_recorder.is_recording:
            path, dur = self.media_recorder.stop_recording()
            self.btn_record.configure(text="🔴 Grabar MP4", fg_color="#3f3f46")
            self._show_toast(f"Video guardado ({dur}s)")
        else:
            engine = self.net_client if self.current_mode == "network" else self.capture_engine
            w = engine.raw_width or 1920
            h = engine.raw_height or 1080
            ok, msg = self.media_recorder.start_recording(w, h, fps=30)
            if ok:
                self.btn_record.configure(text="⏹ Detener Rec", fg_color="#dc2626")
                self._show_toast("Grabando...")
            else:
                self._show_toast(msg)

    def _show_toast(self, text, duration_ms=2500):
        self.toast_label.configure(text=f"  {text}  ")
        self.toast_label.place(relx=0.5, rely=0.08, anchor="center")
        self.after(duration_ms, lambda: self.toast_label.place_forget())

    # =========================================================================
    # BUCLE DE RENDERIZADO (~60 FPS)
    # =========================================================================
    def _render_loop(self):
        target_canvas = self.canvas_net if self.current_mode == "network" else self.canvas_hdmi
        engine = self.net_client if self.current_mode == "network" else self.capture_engine

        cw = target_canvas.winfo_width()
        ch = target_canvas.winfo_height()

        if cw > 10 and ch > 10:
            rgb_frame, bgr_orig = engine.get_processed_frame(
                target_w=cw,
                target_h=ch,
                aspect_mode=self.aspect_mode,
                rotation=self.rotation
            )

            if rgb_frame is not None:
                if self.media_recorder.is_recording and bgr_orig is not None:
                    self.media_recorder.push_frame(bgr_orig)

                pil_img = Image.fromarray(rgb_frame)
                self.tk_image_ref = ImageTk.PhotoImage(image=pil_img)

                target_canvas.delete("all")
                target_canvas.create_image(cw // 2, ch // 2, image=self.tk_image_ref, anchor="center")

                self.fps_badge.configure(text=f"{engine.measured_fps:.1f} FPS")
                self.res_badge.configure(text=f"{engine.raw_width}x{engine.raw_height}")
                self.status_badge.configure(text="● Activo (Monitor)", text_color="#10b981")
            else:
                if not getattr(engine, 'is_connected', False) and not getattr(engine, 'is_running', False):
                    if not target_canvas.find_withtag("no_signal"):
                        target_canvas.delete("all")
                        target_canvas.create_text(
                            cw // 2,
                            ch // 2,
                            text="CONECTA TU RASPBERRY PI CON EL CABLE USB\n\nPresiona 'Conectar Monitor' o 'Monitor RDP Fullscreen'",
                            fill="#52525b",
                            font=("Segoe UI", 15, "bold"),
                            justify="center",
                            tags="no_signal"
                        )
                    self.fps_badge.configure(text="0.0 FPS")

        self.after(16, self._render_loop)

    def on_closing(self):
        try:
            self.net_client.disconnect()
            self.capture_engine.stop()
            self.audio_bridge.stop()
            if self.media_recorder.is_recording:
                self.media_recorder.stop_recording()
        except Exception:
            pass
        self.destroy()

def main():
    app = PiScreenStudio()
    app.protocol("WM_DELETE_WINDOW", app.on_closing)
    app.mainloop()

if __name__ == "__main__":
    main()
