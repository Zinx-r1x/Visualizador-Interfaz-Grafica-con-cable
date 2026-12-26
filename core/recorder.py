"""
recorder.py - Grabación de video y capturas de pantalla de la Raspberry Pi
"""

import os
import time
import datetime
import threading
import queue
import cv2

class MediaRecorder:
    def __init__(self, output_dir=None):
        if output_dir is None:
            self.output_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "captures")
        else:
            self.output_dir = output_dir
            
        os.makedirs(self.output_dir, exist_ok=True)
        self.is_recording = False
        self.video_writer = None
        self.frame_queue = queue.Queue(maxsize=120)
        self.record_thread = None
        self.current_video_path = None
        self.record_start_time = 0
        self.frames_recorded = 0

    def take_screenshot(self, frame_bgr):
        """Guarda una captura de pantalla en formato PNG."""
        if frame_bgr is None:
            return None, "No hay frame disponible para capturar"
            
        timestamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
        filename = f"pi_screenshot_{timestamp}.png"
        filepath = os.path.join(self.output_dir, filename)
        
        try:
            cv2.imwrite(filepath, frame_bgr)
            return filepath, f"Captura guardada en: {filename}"
        except Exception as e:
            return None, f"Error al guardar captura: {e}"

    def start_recording(self, width, height, fps=30):
        """Inicia la grabación de video en segundo plano."""
        if self.is_recording:
            return False, "Ya hay una grabación en curso"
            
        timestamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
        filename = f"pi_recording_{timestamp}.mp4"
        self.current_video_path = os.path.join(self.output_dir, filename)
        
        # Códec MP4V estándar compatible con todos los reproductores de Windows
        fourcc = cv2.VideoWriter_fourcc(*'mp4v')
        actual_fps = max(15, min(fps, 60))
        
        try:
            self.video_writer = cv2.VideoWriter(
                self.current_video_path,
                fourcc,
                actual_fps,
                (width, height)
            )
            if not self.video_writer.isOpened():
                return False, "No se pudo inicializar el codificador de video MP4"
                
            self.is_recording = True
            self.record_start_time = time.time()
            self.frames_recorded = 0
            
            # Limpiar cola
            while not self.frame_queue.empty():
                try:
                    self.frame_queue.get_nowait()
                except queue.Empty:
                    break
                    
            self.record_thread = threading.Thread(target=self._record_worker, daemon=True)
            self.record_thread.start()
            return True, f"Grabando: {filename}"
        except Exception as e:
            self.is_recording = False
            return False, f"Error iniciando grabación: {e}"

    def push_frame(self, frame_bgr):
        """Agrega un frame a la cola de grabación de forma no bloqueante."""
        if not self.is_recording:
            return
        try:
            self.frame_queue.put_nowait(frame_bgr)
        except queue.Full:
            pass  # Descartar si el disco está lento para no trabar el monitor

    def stop_recording(self):
        """Detiene la grabación y finaliza el archivo MP4."""
        if not self.is_recording:
            return None, 0
            
        self.is_recording = False
        if self.record_thread and self.record_thread.is_alive():
            self.record_thread.join(timeout=2.0)
            
        duration = round(time.time() - self.record_start_time, 1)
        path = self.current_video_path
        self.current_video_path = None
        return path, duration

    def _record_worker(self):
        while self.is_recording or not self.frame_queue.empty():
            try:
                frame = self.frame_queue.get(timeout=0.1)
                if self.video_writer is not None:
                    self.video_writer.write(frame)
                    self.frames_recorded += 1
            except queue.Empty:
                continue
            except Exception as e:
                print(f"Error escribiendo frame en video: {e}")
                break
                
        if self.video_writer is not None:
            try:
                self.video_writer.release()
            except Exception:
                pass
            self.video_writer = None
