#!/usr/bin/env python3
"""
pi_streamer.py - Servidor de streaming y KVM para Raspberry Pi
Transmite la pantalla de la Raspberry Pi a través de cable USB-C (Gadget), Ethernet o Wi-Fi,
e inyecta eventos de teclado y ratón recibidos desde la laptop.
También incluye un servidor web MJPEG accesible en el navegador en el puerto 8080.
"""

import os
import sys
import time
import json
import struct
import socket
import threading
import argparse
from http.server import HTTPServer, BaseHTTPRequestHandler

# Intentar importar librerías de captura de pantalla
try:
    import mss
    HAS_MSS = True
except ImportError:
    HAS_MSS = False

try:
    from PIL import Image, ImageGrab
    import io
    HAS_PIL = True
except ImportError:
    HAS_PIL = False

try:
    import cv2
    import numpy as np
    HAS_CV2 = True
except ImportError:
    HAS_CV2 = False

# Intentar importar inyección de teclado y ratón
try:
    import pyautogui
    pyautogui.FAILSAFE = False
    HAS_PYAUTOGUI = True
except ImportError:
    HAS_PYAUTOGUI = False

class ScreenCaptureEngine:
    def __init__(self, quality=75, max_fps=30):
        self.quality = quality
        self.max_fps = max_fps
        self.interval = 1.0 / max_fps
        self.sct = None
        self.monitor = None
        self.screen_width = 1920
        self.screen_height = 1080

        if HAS_MSS:
            self.sct = mss.mss()
            self.monitor = self.sct.monitors[1]
            self.screen_width = self.monitor["width"]
            self.screen_height = self.monitor["height"]
        elif HAS_PIL:
            shot = ImageGrab.grab()
            self.screen_width, self.screen_height = shot.size

    def capture_jpeg(self):
        """Captura un frame y lo codifica en JPEG con baja latencia."""
        try:
            if HAS_MSS and self.sct:
                sct_img = self.sct.grab(self.monitor)
                if HAS_CV2:
                    frame = np.array(sct_img)
                    # Convertir BGRA a BGR
                    frame_bgr = cv2.cvtColor(frame, cv2.COLOR_BGRA2BGR)
                    ret, jpeg = cv2.imencode('.jpg', frame_bgr, [int(cv2.IMWRITE_JPEG_QUALITY), self.quality])
                    if ret:
                        return jpeg.tobytes()
                elif HAS_PIL:
                    img = Image.frombytes("RGB", sct_img.size, sct_img.bgra, "raw", "BGRX")
                    buf = io.BytesIO()
                    img.save(buf, format="JPEG", quality=self.quality, optimize=False)
                    return buf.getvalue()

            elif HAS_PIL:
                img = ImageGrab.grab()
                if HAS_CV2:
                    frame = np.array(img)
                    frame_bgr = cv2.cvtColor(frame, cv2.COLOR_RGB2BGR)
                    ret, jpeg = cv2.imencode('.jpg', frame_bgr, [int(cv2.IMWRITE_JPEG_QUALITY), self.quality])
                    if ret:
                        return jpeg.tobytes()
                else:
                    buf = io.BytesIO()
                    img.save(buf, format="JPEG", quality=self.quality, optimize=False)
                    return buf.getvalue()

        except Exception as e:
            # Fallback o captura con scrot / xwd si estamos en X11
            pass

        return None

def inject_input(event_data):
    """Ejecuta los eventos de ratón y teclado recibidos."""
    if not HAS_PYAUTOGUI:
        return

    try:
        ev_type = event_data.get("type")
        sw, sh = pyautogui.size()

        if ev_type == "mouse_move":
            # Coordenadas normalizadas (0.0 a 1.0)
            norm_x = float(event_data.get("x", 0))
            norm_y = float(event_data.get("y", 0))
            target_x = int(norm_x * sw)
            target_y = int(norm_y * sh)
            pyautogui.moveTo(target_x, target_y)

        elif ev_type == "mouse_down":
            btn = event_data.get("button", "left").lower()
            pyautogui.mouseDown(button=btn)

        elif ev_type == "mouse_up":
            btn = event_data.get("button", "left").lower()
            pyautogui.mouseUp(button=btn)

        elif ev_type == "mouse_click":
            btn = event_data.get("button", "left").lower()
            pyautogui.click(button=btn)

        elif ev_type == "mouse_scroll":
            dy = int(event_data.get("dy", 0))
            pyautogui.scroll(dy * 100)

        elif ev_type == "key_down":
            key = event_data.get("key", "").lower()
            if key:
                pyautogui.keyDown(key)

        elif ev_type == "key_up":
            key = event_data.get("key", "").lower()
            if key:
                pyautogui.keyUp(key)

        elif ev_type == "key_press":
            key = event_data.get("key", "")
            if key:
                pyautogui.press(key)

    except Exception as e:
        pass

# Variable global para compartir el último frame JPEG con el servidor web
GLOBAL_LATEST_JPEG = None
GLOBAL_LOCK = threading.Lock()

class WebStreamHandler(BaseHTTPRequestHandler):
    """Servidor web HTTP simple para ver el streaming en cualquier navegador."""
    def do_GET(self):
        global GLOBAL_LATEST_JPEG
        if self.path == '/':
            self.send_response(200)
            self.send_header('Content-type', 'text/html')
            self.end_headers()
            html = """<!DOCTYPE html>
<html>
<head>
    <title>Raspberry Pi Monitor</title>
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
        body { margin: 0; background: #000; display: flex; justify-content: center; align-items: center; height: 100vh; overflow: hidden; }
        img { max-width: 100%; max-height: 100%; object-fit: contain; }
    </style>
</head>
<body>
    <img src="/stream.mjpg" alt="Raspberry Pi Display">
</body>
</html>"""
            self.wfile.write(html.encode('utf-8'))

        elif self.path == '/stream.mjpg':
            self.send_response(200)
            self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
            self.end_headers()
            try:
                while True:
                    with GLOBAL_LOCK:
                        frame = GLOBAL_LATEST_JPEG
                    if frame:
                        self.wfile.write(b'--frame\r\n')
                        self.send_header('Content-Type', 'image/jpeg')
                        self.send_header('Content-Length', str(len(frame)))
                        self.end_headers()
                        self.wfile.write(frame)
                        self.wfile.write(b'\r\n')
                    time.sleep(0.033)
            except Exception:
                pass
        else:
            self.send_response(404)
            self.end_headers()

def run_web_server(port=8080):
    try:
        server = HTTPServer(('0.0.0.0', port), WebStreamHandler)
        print(f"[*] Servidor Web MJPEG disponible en: http://0.0.0.0:{port}/")
        server.serve_forever()
    except Exception as e:
        print(f"[!] Error iniciando servidor web: {e}")

def handle_native_client(conn, addr, engine):
    """Maneja la conexión de un cliente nativo (PiScreen Studio)."""
    global GLOBAL_LATEST_JPEG
    print(f"[+] Cliente conectado desde {addr}")
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    # Hilo para recibir eventos de teclado y ratón
    stop_event = threading.Event()

    def input_receiver():
        while not stop_event.is_set():
            try:
                raw_len = conn.recv(4)
                if not raw_len or len(raw_len) < 4:
                    break
                length = struct.unpack(">I", raw_len)[0]
                if length <= 0 or length > 65536:
                    break
                payload = bytearray()
                while len(payload) < length:
                    packet = conn.recv(length - len(payload))
                    if not packet:
                        break
                    payload.extend(packet)
                if len(payload) == length:
                    data = json.loads(payload.decode('utf-8'))
                    inject_input(data)
            except Exception:
                break
        stop_event.set()

    input_thread = threading.Thread(target=input_receiver, daemon=True)
    input_thread.start()

    try:
        while not stop_event.is_set():
            t0 = time.time()
            jpeg = engine.capture_jpeg()
            if jpeg:
                with GLOBAL_LOCK:
                    GLOBAL_LATEST_JPEG = jpeg
                # Enviar 4 bytes de longitud + JPEG
                header = struct.pack(">I", len(jpeg))
                conn.sendall(header + jpeg)

            elapsed = time.time() - t0
            sleep_time = max(0.001, engine.interval - elapsed)
            time.sleep(sleep_time)
    except Exception as e:
        pass
    finally:
        stop_event.set()
        try:
            conn.close()
        except Exception:
            pass
        print(f"[-] Cliente desconectado {addr}")

def main():
    parser = argparse.ArgumentParser(description="Raspberry Pi Display Streamer & KVM")
    parser.add_argument("--port", type=int, default=5905, help="Puerto TCP nativo (predeterminado: 5905)")
    parser.add_argument("--web-port", type=int, default=8080, help="Puerto Web MJPEG (predeterminado: 8080)")
    parser.add_argument("--fps", type=int, default=30, help="FPS objetivo (predeterminado: 30)")
    parser.add_argument("--quality", type=int, default=75, help="Calidad JPEG 1-100 (predeterminado: 75)")
    args = parser.parse_args()

    print("==================================================")
    print("      Raspberry Pi Monitor Server & KVM           ")
    print("==================================================")
    print(f"FPS Objetivo: {args.fps} | Calidad: {args.quality}%")
    print(f"Librerías detectadas: MSS={HAS_MSS}, PIL={HAS_PIL}, OpenCV={HAS_CV2}, PyAutoGUI={HAS_PYAUTOGUI}")

    engine = ScreenCaptureEngine(quality=args.quality, max_fps=args.fps)

    # Iniciar servidor web en segundo plano
    web_thread = threading.Thread(target=run_web_server, args=(args.web_port,), daemon=True)
    web_thread.start()

    # Servidor de streaming nativo
    server_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server_sock.bind(('0.0.0.0', args.port))
    server_sock.listen(5)
    print(f"[*] Servidor Nativo KVM escuchando en el puerto TCP {args.port}...")

    # Bucle capturador de fondo para el servidor web si no hay clientes nativos conectados
    def background_capture():
        global GLOBAL_LATEST_JPEG
        while True:
            jpeg = engine.capture_jpeg()
            if jpeg:
                with GLOBAL_LOCK:
                    GLOBAL_LATEST_JPEG = jpeg
            time.sleep(engine.interval)

    bg_thread = threading.Thread(target=background_capture, daemon=True)
    bg_thread.start()

    try:
        while True:
            conn, addr = server_sock.accept()
            t = threading.Thread(target=handle_native_client, args=(conn, addr, engine), daemon=True)
            t.start()
    except KeyboardInterrupt:
        print("\nCerrando servidor...")
    finally:
        server_sock.close()

if __name__ == '__main__':
    main()
