"""
audio_bridge.py - Puente de audio para capturadoras HDMI USB
Permite escuchar el sonido de la Raspberry Pi a través de los altavoces de la laptop.
"""

import threading
import sounddevice as sd
import numpy as np

def list_audio_inputs():
    """Retorna lista de tuplas (índice, nombre) de dispositivos de entrada."""
    inputs = []
    try:
        devices = sd.query_devices()
        for idx, dev in enumerate(devices):
            if dev.get('max_input_channels', 0) > 0:
                name = dev.get('name', f'Entrada #{idx}')
                inputs.append((idx, name))
    except Exception as e:
        print(f"Error enumerando entradas de audio: {e}")
    return inputs

def list_audio_outputs():
    """Retorna lista de tuplas (índice, nombre) de dispositivos de salida."""
    outputs = []
    try:
        devices = sd.query_devices()
        for idx, dev in enumerate(devices):
            if dev.get('max_output_channels', 0) > 0:
                name = dev.get('name', f'Salida #{idx}')
                outputs.append((idx, name))
    except Exception as e:
        print(f"Error enumerando salidas de audio: {e}")
    return outputs

def auto_detect_capture_card_audio():
    """Busca automáticamente el dispositivo de audio correspondiente a la capturadora HDMI."""
    inputs = list_audio_inputs()
    keywords = ["usb audio", "digital audio", "interfaz de audio", "capture", "cam link", "hdmi", "uvc"]
    
    for idx, name in inputs:
        name_lower = name.lower()
        for kw in keywords:
            if kw in name_lower:
                return idx, name
                
    # Si no se encuentra ninguno específico pero hay más de un micrófono, sugerir el primero que contenga USB
    for idx, name in inputs:
        if "usb" in name.lower():
            return idx, name
            
    return None, None

class AudioBridge:
    def __init__(self):
        self.stream = None
        self.is_running = False
        self.input_device = None
        self.output_device = None
        self.volume = 1.0  # 0.0 a 1.0
        self.is_muted = False
        self.error_message = None
        self.sample_rate = 44100

    def start(self, input_device_index, output_device_index=None, sample_rate=44100):
        self.stop()
        self.input_device = input_device_index
        self.output_device = output_device_index
        self.sample_rate = sample_rate
        self.error_message = None

        try:
            # Obtener samplerate preferido por el dispositivo si es posible
            in_info = sd.query_devices(self.input_device)
            dev_sr = int(in_info.get('default_samplerate', 44100))
            if dev_sr in [44100, 48000]:
                self.sample_rate = dev_sr

            self.stream = sd.Stream(
                device=(self.input_device, self.output_device),
                samplerate=self.sample_rate,
                blocksize=512,  # Baja latencia (~11ms)
                channels=2,
                callback=self._audio_callback
            )
            self.stream.start()
            self.is_running = True
            return True, "Audio iniciado correctamente"
        except Exception as e:
            # Reintentar en mono si estéreo falla
            try:
                self.stream = sd.Stream(
                    device=(self.input_device, self.output_device),
                    samplerate=48000,
                    blocksize=1024,
                    channels=1,
                    callback=self._audio_callback_mono
                )
                self.stream.start()
                self.is_running = True
                return True, "Audio iniciado en modo compatible"
            except Exception as e2:
                self.error_message = f"Error al abrir stream de audio: {e2}"
                self.is_running = False
                return False, self.error_message

    def _audio_callback(self, indata, outdata, frames, time_info, status):
        if self.is_muted or self.volume <= 0.001:
            outdata.fill(0)
        else:
            if self.volume != 1.0:
                outdata[:] = indata * self.volume
            else:
                outdata[:] = indata

    def _audio_callback_mono(self, indata, outdata, frames, time_info, status):
        if self.is_muted or self.volume <= 0.001:
            outdata.fill(0)
        else:
            vol_data = indata * self.volume
            outdata[:] = vol_data

    def set_volume(self, volume: float):
        self.volume = max(0.0, min(1.0, volume))

    def toggle_mute(self):
        self.is_muted = not self.is_muted
        return self.is_muted

    def stop(self):
        self.is_running = False
        if self.stream is not None:
            try:
                self.stream.stop()
                self.stream.close()
            except Exception:
                pass
            self.stream = None
