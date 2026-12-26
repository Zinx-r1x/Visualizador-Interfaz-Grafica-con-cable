"""
capture_manager.py - Gestor de captura de video de ultra baja latencia
Soporta capturadoras HDMI USB (DirectShow) con buffer mínimo para respuesta en tiempo real.
"""

import threading
import time
import cv2
import numpy as np

def list_video_devices(max_devices=6):
    """
    Encuentra los dispositivos de captura de video disponibles y sus nombres amigables.
    """
    friendly_names = []
    try:
        import win32com.client
        wmi = win32com.client.GetObject('winmgmts:')
        for item in wmi.InstancesOf('Win32_PnPEntity'):
            if item.PNPClass in ['Camera', 'Image']:
                friendly_names.append(str(item.Name))
    except Exception:
        pass

    devices = []
    for i in range(max_devices):
        cap = cv2.VideoCapture(i, cv2.CAP_DSHOW)
        if cap.isOpened():
            # Intentar asociar nombre amigable
            name = f"Dispositivo #{i}"
            if i < len(friendly_names):
                name = f"#{i}: {friendly_names[i]}"
            elif any("USB" in fn or "Capture" in fn for fn in friendly_names):
                # Sugerir si hay alguno coincidente
                matched = [fn for fn in friendly_names if "Video" in fn or "Capture" in fn or "Cam" in fn]
                if matched:
                    name = f"#{i}: {matched[min(i, len(matched)-1)]}"

            devices.append((i, name))
            cap.release()
            
    return devices

class VideoCaptureEngine:
    def __init__(self):
        self.device_index = None
        self.cap = None
        self.is_running = False
        self.thread = None
        self.lock = threading.Lock()
        
        self.latest_frame = None
        self.raw_width = 0
        self.raw_height = 0
        self.measured_fps = 0.0
        self.frame_counter = 0
        self.fps_timer = time.time()
        
        self.target_width = 1920
        self.target_height = 1080
        self.target_fps = 60
        self.rotation = 0  # 0, 90, 180, 270
        self.error_message = None

    def start(self, device_index=0, width=1920, height=1080, fps=60):
        self.stop()
        self.device_index = device_index
        self.target_width = width
        self.target_height = height
        self.target_fps = fps
        self.error_message = None
        self.is_running = True
        
        self.thread = threading.Thread(target=self._capture_worker, daemon=True)
        self.thread.start()

    def stop(self):
        self.is_running = False
        if self.thread and self.thread.is_alive():
            self.thread.join(timeout=1.0)
        self.thread = None
        
        with self.lock:
            if self.cap:
                try:
                    self.cap.release()
                except Exception:
                    pass
                self.cap = None
            self.latest_frame = None
            self.measured_fps = 0.0

    def _capture_worker(self):
        try:
            self.cap = cv2.VideoCapture(self.device_index, cv2.CAP_DSHOW)
            if not self.cap.isOpened():
                self.error_message = f"No se pudo abrir el dispositivo #{self.device_index}"
                self.is_running = False
                return

            # Intentar usar compresión MJPG para 1080p60 si la capturadora lo soporta
            try:
                self.cap.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*'MJPG'))
            except Exception:
                pass
                
            self.cap.set(cv2.CAP_PROP_FRAME_WIDTH, self.target_width)
            self.cap.set(cv2.CAP_PROP_FRAME_HEIGHT, self.target_height)
            self.cap.set(cv2.CAP_PROP_FPS, self.target_fps)
            # Buffer mínimo para cero latencia (<20ms)
            self.cap.set(cv2.CAP_PROP_BUFFERSIZE, 1)

            # Obtener resolución real negociada
            self.raw_width = int(self.cap.get(cv2.CAP_PROP_FRAME_WIDTH) or self.target_width)
            self.raw_height = int(self.cap.get(cv2.CAP_PROP_FRAME_HEIGHT) or self.target_height)
            
            self.fps_timer = time.time()
            self.frame_counter = 0

            while self.is_running:
                ret, frame = self.cap.read()
                if not ret or frame is None:
                    time.sleep(0.005)
                    continue

                with self.lock:
                    self.latest_frame = frame
                    self.frame_counter += 1
                    
                # Cálculo de FPS cada 0.5s
                now = time.time()
                elapsed = now - self.fps_timer
                if elapsed >= 0.5:
                    self.measured_fps = round(self.frame_counter / elapsed, 1)
                    self.frame_counter = 0
                    self.fps_timer = now

        except Exception as e:
            self.error_message = str(e)
        finally:
            with self.lock:
                if self.cap:
                    try:
                        self.cap.release()
                    except Exception:
                        pass
                    self.cap = None
            self.is_running = False

    def get_processed_frame(self, target_w=None, target_h=None, aspect_mode="fit", rotation=0):
        """
        Retorna el frame procesado (RGB) listo para mostrar en el canvas.
        Retorna (frame_rgb, original_bgr) o (None, None).
        """
        with self.lock:
            if self.latest_frame is None:
                return None, None
            raw = self.latest_frame.copy()

        # Rotación si aplica
        if rotation == 90:
            raw = cv2.rotate(raw, cv2.ROTATE_90_CLOCKWISE)
        elif rotation == 180:
            raw = cv2.rotate(raw, cv2.ROTATE_180)
        elif rotation == 270:
            raw = cv2.rotate(raw, cv2.ROTATE_90_COUNTERCLOCKWISE)

        orig_h, orig_w = raw.shape[:2]

        if not target_w or not target_h or target_w <= 10 or target_h <= 10:
            rgb = cv2.cvtColor(raw, cv2.COLOR_BGR2RGB)
            return rgb, raw

        # Modo de ajuste de aspecto
        if aspect_mode == "stretch":
            resized = cv2.resize(raw, (target_w, target_h), interpolation=cv2.INTER_LINEAR)
        elif aspect_mode == "fill":
            # Recortar bordes para llenar todo el canvas
            scale = max(target_w / orig_w, target_h / orig_h)
            new_w = int(orig_w * scale)
            new_h = int(orig_h * scale)
            scaled = cv2.resize(raw, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
            
            x1 = (new_w - target_w) // 2
            y1 = (new_h - target_h) // 2
            resized = scaled[y1:y1 + target_h, x1:x1 + target_w]
        else: # "fit" (ajuste manteniendo relación de aspecto original)
            scale = min(target_w / orig_w, target_h / orig_h)
            new_w = max(1, int(orig_w * scale))
            new_h = max(1, int(orig_h * scale))
            resized = cv2.resize(raw, (new_w, new_h), interpolation=cv2.INTER_LINEAR)

        rgb = cv2.cvtColor(resized, cv2.COLOR_BGR2RGB)
        return rgb, raw
