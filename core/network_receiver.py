"""
network_receiver.py - Cliente de streaming y KVM por red / USB-C
Permite recibir la pantalla de la Raspberry Pi y enviar eventos de teclado y ratón.
"""

import socket
import struct
import json
import threading
import time
import subprocess
import webbrowser
import cv2
import numpy as np

class NetworkStreamClient:
    def __init__(self):
        self.host = "raspberrypi.local"
        self.port = 5905
        self.sock = None
        self.is_connected = False
        self.thread = None
        self.lock = threading.Lock()
        
        self.latest_frame = None
        self.raw_width = 0
        self.raw_height = 0
        self.measured_fps = 0.0
        self.frame_counter = 0
        self.fps_timer = time.time()
        self.error_message = None

    def connect(self, host="raspberrypi.local", port=5905):
        self.disconnect()
        self.host = host
        self.port = int(port)
        self.error_message = None
        self.is_connected = True
        
        self.thread = threading.Thread(target=self._receive_worker, daemon=True)
        self.thread.start()

    def disconnect(self):
        self.is_connected = False
        if self.sock:
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
                self.sock.close()
            except Exception:
                pass
            self.sock = None
            
        if self.thread and self.thread.is_alive():
            self.thread.join(timeout=1.0)
        self.thread = None
        
        with self.lock:
            self.latest_frame = None
            self.measured_fps = 0.0

    def send_input_event(self, event_data: dict):
        """Envía un comando de teclado o ratón al servidor de la Raspberry Pi."""
        if not self.is_connected or not self.sock:
            return
        try:
            payload = json.dumps(event_data).encode('utf-8')
            # Prefijo de 4 bytes con longitud del mensaje (Big-Endian)
            header = struct.pack(">I", len(payload))
            self.sock.sendall(header + payload)
        except Exception as e:
            # Error de socket, ignorar o desconectar
            pass

    def _recvall(self, n):
        """Helper para leer exactamente n bytes del socket."""
        data = bytearray()
        while len(data) < n:
            if not self.is_connected or not self.sock:
                return None
            try:
                packet = self.sock.recv(n - len(data))
                if not packet:
                    return None
                data.extend(packet)
            except Exception:
                return None
        return data

    def _receive_worker(self):
        try:
            self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            self.sock.settimeout(5.0)
            self.sock.connect((self.host, self.port))
            # Quitar timeout para recepción continua
            self.sock.settimeout(None)
            self.sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

            self.fps_timer = time.time()
            self.frame_counter = 0

            while self.is_connected:
                # Leer tamaño del frame JPEG (4 bytes)
                raw_len = self._recvall(4)
                if not raw_len:
                    break
                frame_len = struct.unpack(">I", raw_len)[0]

                if frame_len <= 0 or frame_len > 25000000:
                    break

                # Leer datos del JPEG
                jpeg_data = self._recvall(frame_len)
                if not jpeg_data:
                    break

                # Decodificar JPEG
                np_arr = np.frombuffer(jpeg_data, dtype=np.uint8)
                frame = cv2.imdecode(np_arr, cv2.IMREAD_COLOR)

                if frame is not None:
                    with self.lock:
                        self.latest_frame = frame
                        self.raw_height, self.raw_width = frame.shape[:2]
                        self.frame_counter += 1

                now = time.time()
                elapsed = now - self.fps_timer
                if elapsed >= 0.5:
                    self.measured_fps = round(self.frame_counter / elapsed, 1)
                    self.frame_counter = 0
                    self.fps_timer = now

        except Exception as e:
            self.error_message = f"Error de conexión: {e}"
        finally:
            self.is_connected = False
            if self.sock:
                try:
                    self.sock.close()
                except Exception:
                    pass
                self.sock = None

    def get_processed_frame(self, target_w=None, target_h=None, aspect_mode="fit", rotation=0):
        with self.lock:
            if self.latest_frame is None:
                return None, None
            raw = self.latest_frame.copy()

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

        if aspect_mode == "stretch":
            resized = cv2.resize(raw, (target_w, target_h), interpolation=cv2.INTER_LINEAR)
        elif aspect_mode == "fill":
            scale = max(target_w / orig_w, target_h / orig_h)
            new_w = int(orig_w * scale)
            new_h = int(orig_h * scale)
            scaled = cv2.resize(raw, (new_w, new_h), interpolation=cv2.INTER_LINEAR)
            x1 = (new_w - target_w) // 2
            y1 = (new_h - target_h) // 2
            resized = scaled[y1:y1 + target_h, x1:x1 + target_w]
        else: # "fit"
            scale = min(target_w / orig_w, target_h / orig_h)
            new_w = max(1, int(orig_w * scale))
            new_h = max(1, int(orig_h * scale))
            resized = cv2.resize(raw, (new_w, new_h), interpolation=cv2.INTER_LINEAR)

        rgb = cv2.cvtColor(resized, cv2.COLOR_BGR2RGB)
        return rgb, raw

def launch_rdp(host="raspberrypi.local"):
    """Abre el cliente nativo de Escritorio Remoto de Windows apuntando a la Raspberry Pi."""
    try:
        subprocess.Popen(f'mstsc.exe /v:{host}', shell=True)
        return True, f"Iniciando Escritorio Remoto de Windows hacia {host}..."
    except Exception as e:
        return False, f"Error iniciando RDP: {e}"

def open_web_stream(host="raspberrypi.local", port=8080):
    """Abre la interfaz web de streaming en el navegador predeterminado."""
    url = f"http://{host}:{port}"
    try:
        webbrowser.open(url)
        return True, f"Abriendo {url} en el navegador..."
    except Exception as e:
        return False, f"Error abriendo navegador: {e}"
