"""
DuoScreen - Windows PC Server (CustomTkinter GUI + WebSocket Screen Streamer)

Streams any Windows monitor over local Wi-Fi as low-latency binary JPEG frames
with QR-code pairing, optional PIN authentication, flow-control backpressure,
cursor overlay, and bidirectional touch-to-mouse remote control.

Binary frame layout (big-endian, 14-byte header + raw JPEG payload):
    magic   : 2 bytes  (b"DS")
    seq     : uint32   (monotonic frame sequence number)
    orig_w  : uint16   (source monitor pixel width)
    orig_h  : uint16   (source monitor pixel height)
    ts_ms   : uint32   (capture timestamp in ms, modulo 2**32)
    payload : bytes    (JPEG-encoded frame)
"""

from __future__ import annotations

import asyncio
import ctypes
import io
import json
import os
import queue
import random
import socket
import struct
import sys
import threading
import time
import urllib.parse
from dataclasses import dataclass, field
from datetime import datetime
from typing import Any, Dict, List, Optional, Tuple

# Ensure sharp coordinates and pixel-accurate cursor mapping on HiDPI displays.
if sys.platform == "win32":
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(2)  # PROCESS_PER_MONITOR_DPI_AWARE
    except Exception:
        try:
            ctypes.windll.user32.SetProcessDPIAware()
        except Exception:
            pass

import customtkinter as ctk
import mss
import pyautogui
import qrcode
from PIL import Image, ImageDraw

try:
    import psutil
except ImportError:
    psutil = None

# Support both websockets >= 14 (websockets.asyncio.server) and 12–13 (websockets.server).
try:
    from websockets.asyncio.server import serve as ws_serve
except ImportError:
    from websockets.server import serve as ws_serve

# Disable pyautogui's default 0.1s pause and handle failsafe cleanly.
pyautogui.PAUSE = 0.0
pyautogui.FAILSAFE = False

APP_TITLE = "DuoScreen Server"
APP_VERSION = "1.0.0"
DEFAULT_PORT = 8765
FRAME_MAGIC = b"DS"
FRAME_HEADER = struct.Struct(">2sIHHI")  # 14 bytes

SCALE_OPTIONS: Dict[str, Tuple[str, Optional[float], Optional[int]]] = {
    "100% (Native)": ("factor", 1.0, None),
    "85%": ("factor", 0.85, None),
    "75%": ("factor", 0.75, None),
    "50%": ("factor", 0.50, None),
    "Max 1920px": ("max_w", None, 1920),
    "Max 1600px": ("max_w", None, 1600),
    "Max 1280px": ("max_w", None, 1280),
    "Max 960px": ("max_w", None, 960),
}

ALLOWED_KEYS = {
    "enter": "enter",
    "return": "enter",
    "esc": "esc",
    "escape": "esc",
    "tab": "tab",
    "space": "space",
    "backspace": "backspace",
    "delete": "delete",
    "up": "up",
    "down": "down",
    "left": "left",
    "right": "right",
    "home": "home",
    "end": "end",
    "pageup": "pageup",
    "pagedown": "pagedown",
    "ctrl": "ctrl",
    "alt": "alt",
    "shift": "shift",
    "win": "win",
    "playpause": "playpause",
    "volumemute": "volumemute",
    "volumeup": "volumeup",
    "volumedown": "volumedown",
    "c": "c",
    "v": "v",
    "x": "x",
    "z": "z",
    "y": "y",
    "a": "a",
    "s": "s",
    "w": "w",
    "t": "t",
    "f": "f",
    "d": "d",
    "l": "l",
    "f4": "f4",
    "f5": "f5",
    "f11": "f11",
}


class _POINT(ctypes.Structure):
    _fields_ = [("x", ctypes.c_long), ("y", ctypes.c_long)]


def get_cursor_position() -> Tuple[int, int]:
    """Return global cursor position in physical screen pixels."""
    if sys.platform == "win32":
        pt = _POINT()
        if ctypes.windll.user32.GetCursorPos(ctypes.byref(pt)):
            return int(pt.x), int(pt.y)
    pos = pyautogui.position()
    return int(pos.x), int(pos.y)


def generate_pin() -> str:
    """Generate a random 6-digit pairing PIN."""
    return f"{random.randint(0, 999999):06d}"


def get_default_outbound_ip() -> Optional[str]:
    """Find the IPv4 address used for the default outbound route (no packet sent)."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect(("8.8.8.8", 80))
        ip = sock.getsockname()[0]
        if ip and not ip.startswith("127."):
            return ip
    except OSError:
        pass
    finally:
        sock.close()
    return None


def _score_ip_candidate(ip: str, iface_name: str, default_ip: Optional[str]) -> int:
    score = 0
    low = iface_name.lower()
    if ip == default_ip:
        score += 100
    if ip.startswith("192.168."):
        score += 40
    elif ip.startswith("10."):
        score += 30
    elif ip.startswith("172."):
        parts = ip.split(".")
        if len(parts) == 4 and parts[1].isdigit() and 16 <= int(parts[1]) <= 31:
            score += 25
    elif ip.startswith("169.254."):
        score -= 50
    elif ip.startswith("127."):
        score -= 100

    if any(k in low for k in ("wi-fi", "wifi", "wlan", "wireless")):
        score += 35
    elif any(k in low for k in ("ethernet", "lan")):
        score += 25

    if any(k in low for k in ("vethernet", "wsl", "hyper-v", "virtualbox", "vmware", "docker", "loopback", "bluetooth", "vpn", "tun", "tap")):
        score -= 60
    return score


def list_local_ipv4_addresses() -> List[Tuple[str, str]]:
    """Return sorted list of (label, ip) tuples for local IPv4 interfaces."""
    default_ip = get_default_outbound_ip()
    seen: Dict[str, str] = {}

    if psutil is not None:
        try:
            addrs = psutil.net_if_addrs()
            stats = psutil.net_if_stats()
            for iface, addr_list in addrs.items():
                iface_stat = stats.get(iface)
                if iface_stat is not None and not iface_stat.isup:
                    continue
                for addr in addr_list:
                    if addr.family == socket.AF_INET:
                        ip = addr.address
                        if ip.startswith("127.") or ip.startswith("0."):
                            continue
                        seen[ip] = iface
        except Exception:
            pass

    if not seen:
        if default_ip:
            seen[default_ip] = "Primary LAN"
        try:
            for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
                ip = info[4][0]
                if not ip.startswith("127.") and ip not in seen:
                    seen[ip] = "Network"
        except socket.gaierror:
            pass

    if not seen:
        return [("Loopback (127.0.0.1)", "127.0.0.1")]

    ranked = sorted(
        seen.items(),
        key=lambda item: _score_ip_candidate(item[0], item[1], default_ip),
        reverse=True,
    )
    return [(f"{ip}  ({iface})", ip) for ip, iface in ranked]


def enumerate_monitors() -> List[Dict[str, Any]]:
    """Return list of monitor descriptors from mss (index 0 = all combined)."""
    monitors: List[Dict[str, Any]] = []
    with mss.mss() as sct:
        for idx, mon in enumerate(sct.monitors):
            if idx == 0:
                label = f"All Monitors ({mon['width']}x{mon['height']})"
            else:
                label = f"Monitor {idx} ({mon['width']}x{mon['height']})"
            monitors.append(
                {
                    "index": idx,
                    "label": label,
                    "left": int(mon["left"]),
                    "top": int(mon["top"]),
                    "width": int(mon["width"]),
                    "height": int(mon["height"]),
                }
            )
    return monitors


@dataclass
class StreamConfig:
    monitor_index: int = 1
    fps: int = 30
    quality: int = 70
    scale_label: str = "Max 1280px"
    draw_cursor: bool = True
    allow_touch: bool = True
    require_pin: bool = True
    pin: str = field(default_factory=generate_pin)
    adaptive_backpressure: bool = True


@dataclass
class ClientSession:
    websocket: Any
    ip: str
    device_name: str = "Android Device"
    connected_at: float = field(default_factory=time.monotonic)
    authenticated: bool = False
    last_sent_seq: int = 0
    last_ack_seq: int = 0
    last_send_time: float = 0.0
    last_rtt_ms: Optional[float] = None
    frames_sent: int = 0
    bytes_sent: int = 0


@dataclass
class EncodedFrame:
    seq: int
    packet: bytes
    jpeg_bytes: int
    orig_w: int
    orig_h: int
    out_w: int
    out_h: int
    captured_at: float


class DuoScreenEngine:
    """Thread-safe screen capture + asyncio WebSocket server engine."""

    def __init__(self, ui_queue: "queue.Queue[Tuple[str, Any]]") -> None:
        self._ui_queue = ui_queue
        self._lock = threading.Lock()
        self.config = StreamConfig()
        self.monitors: List[Dict[str, Any]] = enumerate_monitors()
        if len(self.monitors) > 1:
            self.config.monitor_index = 1
        else:
            self.config.monitor_index = 0

        self._running = False
        self._stop_event = threading.Event()
        self._frame_cond = threading.Condition()
        self._latest_frame: Optional[EncodedFrame] = None
        self._seq_counter = 0

        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._server_thread: Optional[threading.Thread] = None
        self._capture_thread: Optional[threading.Thread] = None
        self._ws_server: Any = None
        self._clients: Dict[int, ClientSession] = {}
        self._clients_lock = threading.Lock()

        # Rolling telemetry counters
        self._window_start = time.monotonic()
        self._window_frames = 0
        self._window_bytes = 0
        self._window_capture_ms_sum = 0.0
        self._last_bind_host = "0.0.0.0"
        self._last_bind_port = DEFAULT_PORT
        self._server_name = socket.gethostname()

    @property
    def is_running(self) -> bool:
        return self._running

    def _emit(self, kind: str, payload: Any) -> None:
        try:
            self._ui_queue.put_nowait((kind, payload))
        except queue.Full:
            pass

    def log(self, message: str, level: str = "INFO") -> None:
        ts = datetime.now().strftime("%H:%M:%S")
        self._emit("log", f"[{ts}] [{level}] {message}")

    def refresh_monitors(self) -> List[Dict[str, Any]]:
        try:
            monitors = enumerate_monitors()
            with self._lock:
                self.monitors = monitors
                if self.config.monitor_index >= len(monitors):
                    self.config.monitor_index = 1 if len(monitors) > 1 else 0
            return monitors
        except Exception as exc:
            self.log(f"Failed to enumerate monitors: {exc}", "ERROR")
            return self.monitors

    def get_active_monitor(self) -> Dict[str, Any]:
        with self._lock:
            idx = self.config.monitor_index
            if 0 <= idx < len(self.monitors):
                return dict(self.monitors[idx])
            if self.monitors:
                return dict(self.monitors[0])
            return {"index": 0, "label": "Primary", "left": 0, "top": 0, "width": 1920, "height": 1080}

    def update_config(self, **kwargs: Any) -> None:
        notify_clients = False
        with self._lock:
            for key, value in kwargs.items():
                if hasattr(self.config, key):
                    if getattr(self.config, key) != value:
                        setattr(self.config, key, value)
                        if key in ("monitor_index", "allow_touch", "fps", "quality", "scale_label"):
                            notify_clients = True
        if notify_clients and self._loop and self._running:
            asyncio.run_coroutine_threadsafe(self._broadcast_config(), self._loop)

    def _build_welcome_payload(self, msg_type: str = "welcome") -> Dict[str, Any]:
        mon = self.get_active_monitor()
        with self._lock:
            monitors_copy = [dict(m) for m in self.monitors]
            cfg = self.config
            return {
                "type": msg_type,
                "serverName": self._server_name,
                "version": APP_VERSION,
                "monitorIndex": mon["index"],
                "monitorWidth": mon["width"],
                "monitorHeight": mon["height"],
                "monitors": [
                    {"index": m["index"], "label": m["label"], "width": m["width"], "height": m["height"]}
                    for m in monitors_copy
                ],
                "allowTouch": cfg.allow_touch,
                "fps": cfg.fps,
                "quality": cfg.quality,
                "scale": cfg.scale_label,
            }

    async def _broadcast_config(self) -> None:
        payload = json.dumps(self._build_welcome_payload("config"))
        with self._clients_lock:
            targets = [s.websocket for s in self._clients.values() if s.authenticated]
        for ws in targets:
            try:
                await ws.send(payload)
            except Exception:
                pass

    def start(self, host: str, port: int) -> None:
        if self._running:
            return
        self._last_bind_host = host
        self._last_bind_port = port
        self._stop_event.clear()
        self._running = True
        self._window_start = time.monotonic()
        self._window_frames = 0
        self._window_bytes = 0
        self._window_capture_ms_sum = 0.0

        self._emit("status", ("STARTING", f"Starting on {host}:{port}..."))
        self._capture_thread = threading.Thread(target=self._capture_loop, name="DuoScreenCapture", daemon=True)
        self._server_thread = threading.Thread(
            target=self._run_server_thread,
            args=(port,),
            name="DuoScreenWS",
            daemon=True,
        )
        self._capture_thread.start()
        self._server_thread.start()

    def stop(self) -> None:
        if not self._running:
            return
        self._running = False
        self._stop_event.set()
        with self._frame_cond:
            self._frame_cond.notify_all()

        loop = self._loop
        if loop and loop.is_running():
            loop.call_soon_threadsafe(self._schedule_shutdown)

        if self._server_thread and self._server_thread.is_alive():
            self._server_thread.join(timeout=2.5)
        if self._capture_thread and self._capture_thread.is_alive():
            self._capture_thread.join(timeout=2.0)

        with self._clients_lock:
            self._clients.clear()

        self._emit("status", ("STOPPED", "Server stopped"))
        self._emit("stats", self._empty_stats())
        self.log("Server stopped cleanly.")

    def _schedule_shutdown(self) -> None:
        asyncio.create_task(self._async_shutdown())

    async def _async_shutdown(self) -> None:
        with self._clients_lock:
            sessions = list(self._clients.values())
        for session in sessions:
            try:
                await session.websocket.close(code=1001, reason="Server stopping")
            except Exception:
                pass
        if self._ws_server is not None:
            try:
                self._ws_server.close()
                await self._ws_server.wait_closed()
            except Exception:
                pass
        if self._loop is not None:
            self._loop.stop()

    def _empty_stats(self) -> Dict[str, Any]:
        return {
            "clients": 0,
            "client_label": "None",
            "uptime_s": 0,
            "fps": 0.0,
            "mbps": 0.0,
            "avg_kb": 0.0,
            "rtt_ms": None,
            "resolution": "-",
            "capture_ms": 0.0,
        }

    def _draw_cursor(self, img: Image.Image, mon: Dict[str, Any]) -> None:
        cx, cy = get_cursor_position()
        rx = cx - mon["left"]
        ry = cy - mon["top"]
        if rx < 0 or ry < 0 or rx >= mon["width"] or ry >= mon["height"]:
            return

        draw = ImageDraw.Draw(img)
        # Scale cursor slightly for high-res displays so it remains crisp after downscaling.
        s = max(1.0, min(2.2, mon["width"] / 1280.0))
        pts = [
            (rx, ry),
            (rx, ry + 18 * s),
            (rx + 5 * s, ry + 14 * s),
            (rx + 9 * s, ry + 22 * s),
            (rx + 12 * s, ry + 20 * s),
            (rx + 8 * s, ry + 13 * s),
            (rx + 14 * s, ry + 13 * s),
        ]
        draw.polygon(pts, fill=(255, 255, 255), outline=(15, 23, 42))

    def _resize_image(self, img: Image.Image, scale_label: str) -> Image.Image:
        mode, factor, max_w = SCALE_OPTIONS.get(scale_label, ("max_w", None, 1280))
        w, h = img.size
        if mode == "factor" and factor is not None and factor < 0.999:
            new_w = max(320, int(round(w * factor)))
            new_h = max(180, int(round(h * factor)))
            return img.resize((new_w, new_h), Image.Resampling.BILINEAR)
        if mode == "max_w" and max_w is not None and w > max_w:
            ratio = max_w / float(w)
            new_w = max_w
            new_h = max(180, int(round(h * ratio)))
            return img.resize((new_w, new_h), Image.Resampling.BILINEAR)
        return img

    def _capture_loop(self) -> None:
        buf = io.BytesIO()
        last_stats_emit = time.monotonic()

        try:
            with mss.mss() as sct:
                while not self._stop_event.is_set():
                    with self._clients_lock:
                        has_authed_client = any(s.authenticated for s in self._clients.values())

                    now = time.monotonic()
                    if now - last_stats_emit >= 0.6:
                        self._emit_stats(now)
                        last_stats_emit = now

                    if not has_authed_client:
                        self._stop_event.wait(0.08)
                        continue

                    with self._lock:
                        fps = max(1, min(60, int(self.config.fps)))
                        quality = max(20, min(95, int(self.config.quality)))
                        scale_label = self.config.scale_label
                        draw_cursor = self.config.draw_cursor
                        mon_idx = self.config.monitor_index

                    interval = 1.0 / float(fps)
                    t0 = time.perf_counter()

                    try:
                        if 0 <= mon_idx < len(sct.monitors):
                            mon = sct.monitors[mon_idx]
                        else:
                            mon = sct.monitors[1] if len(sct.monitors) > 1 else sct.monitors[0]

                        shot = sct.grab(mon)
                        img = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

                        if draw_cursor:
                            self._draw_cursor(img, mon)

                        orig_w, orig_h = img.size
                        img = self._resize_image(img, scale_label)
                        out_w, out_h = img.size

                        buf.seek(0)
                        buf.truncate(0)
                        img.save(buf, format="JPEG", quality=quality, subsampling=1)
                        jpeg_bytes = buf.getvalue()

                        self._seq_counter = (self._seq_counter + 1) & 0xFFFFFFFF
                        ts_ms = int(time.time() * 1000) & 0xFFFFFFFF
                        header = FRAME_HEADER.pack(
                            FRAME_MAGIC,
                            self._seq_counter,
                            min(orig_w, 65535),
                            min(orig_h, 65535),
                            ts_ms,
                        )
                        frame = EncodedFrame(
                            seq=self._seq_counter,
                            packet=header + jpeg_bytes,
                            jpeg_bytes=len(jpeg_bytes),
                            orig_w=orig_w,
                            orig_h=orig_h,
                            out_w=out_w,
                            out_h=out_h,
                            captured_at=time.monotonic(),
                        )

                        with self._frame_cond:
                            self._latest_frame = frame
                            self._frame_cond.notify_all()

                        elapsed_ms = (time.perf_counter() - t0) * 1000.0
                        self._window_capture_ms_sum += elapsed_ms
                        self._window_frames += 1

                    except Exception as exc:
                        self.log(f"Capture error: {exc}", "WARN")
                        self._stop_event.wait(0.25)
                        continue

                    spent = time.perf_counter() - t0
                    sleep_for = interval - spent
                    if sleep_for > 0.001:
                        self._stop_event.wait(sleep_for)
        except Exception as exc:
            self.log(f"Fatal capture thread error: {exc}", "ERROR")

    def _emit_stats(self, now: float) -> None:
        dt = max(0.001, now - self._window_start)
        with self._clients_lock:
            authed = [s for s in self._clients.values() if s.authenticated]
        count = len(authed)
        fps = self._window_frames / dt if count > 0 else 0.0
        mbps = (self._window_bytes * 8.0) / (dt * 1_000_000.0) if count > 0 else 0.0
        avg_kb = (self._window_bytes / self._window_frames) / 1024.0 if self._window_frames > 0 else 0.0
        capture_ms = self._window_capture_ms_sum / self._window_frames if self._window_frames > 0 else 0.0

        with self._frame_cond:
            lf = self._latest_frame
        resolution = f"{lf.out_w}x{lf.out_h}" if (lf and count > 0) else "-"

        if authed:
            primary = authed[0]
            client_label = f"{primary.device_name} ({primary.ip})"
            if count > 1:
                client_label += f" +{count - 1}"
            uptime_s = int(max(0, now - primary.connected_at))
            rtt_ms = primary.last_rtt_ms
        else:
            client_label = "Waiting for phone..."
            uptime_s = 0
            rtt_ms = None

        self._window_start = now
        self._window_frames = 0
        self._window_bytes = 0
        self._window_capture_ms_sum = 0.0

        self._emit(
            "stats",
            {
                "clients": count,
                "client_label": client_label,
                "uptime_s": uptime_s,
                "fps": fps,
                "mbps": mbps,
                "avg_kb": avg_kb,
                "rtt_ms": rtt_ms,
                "resolution": resolution,
                "capture_ms": capture_ms,
            },
        )

    def _run_server_thread(self, port: int) -> None:
        loop = asyncio.new_event_loop()
        asyncio.set_event_loop(loop)
        self._loop = loop
        try:
            loop.run_until_complete(self._start_ws_server(port))
            loop.run_forever()
        except OSError as exc:
            self._running = False
            self.log(f"Cannot bind port {port}: {exc}", "ERROR")
            self._emit("status", ("ERROR", f"Port {port} unavailable"))
            self._emit("server_failed", str(exc))
        except Exception as exc:
            self._running = False
            self.log(f"Server error: {exc}", "ERROR")
            self._emit("status", ("ERROR", "Server error"))
            self._emit("server_failed", str(exc))
        finally:
            try:
                pending = asyncio.all_tasks(loop)
                for task in pending:
                    task.cancel()
                if pending:
                    loop.run_until_complete(asyncio.gather(*pending, return_exceptions=True))
                loop.close()
            except Exception:
                pass
            self._loop = None

    async def _start_ws_server(self, port: int) -> None:
        # Listen on 0.0.0.0 so any LAN Wi-Fi/Ethernet interface accepts connections.
        self._ws_server = await ws_serve(
            self._handle_client,
            "0.0.0.0",
            port,
            max_size=4 * 1024 * 1024,
            ping_interval=15,
            ping_timeout=15,
            compression=None,  # JPEG is already compressed; skip deflate CPU overhead.
        )
        self.log(f"WebSocket server listening on ws://0.0.0.0:{port} (selected {self._last_bind_host}:{port})")
        self._emit("status", ("LISTENING", f"Listening on port {port}"))

    async def _handle_client(self, websocket: Any, path: Optional[str] = None) -> None:
        remote = getattr(websocket, "remote_address", None)
        client_ip = str(remote[0]) if remote else "unknown"

        req = getattr(websocket, "request", None)
        raw_path = getattr(req, "path", None) or path or "/"
        parsed = urllib.parse.urlparse(raw_path)
        query = urllib.parse.parse_qs(parsed.query)
        token_param = (query.get("token") or [""])[0].strip()
        device_param = (query.get("device") or ["Android Device"])[0].strip()[:48] or "Android Device"

        session = ClientSession(websocket=websocket, ip=client_ip, device_name=device_param)
        cid = id(session)
        with self._clients_lock:
            self._clients[cid] = session

        self.log(f"Incoming connection from {client_ip} ({device_param})")

        try:
            with self._lock:
                require_pin = self.config.require_pin
                expected_pin = self.config.pin.strip()

            if require_pin and expected_pin:
                if token_param == expected_pin:
                    session.authenticated = True
                else:
                    # Allow client 6 seconds to send an {"type":"auth","token":"..."} frame.
                    try:
                        raw_msg = await asyncio.wait_for(websocket.recv(), timeout=6.0)
                        data = json.loads(raw_msg) if isinstance(raw_msg, str) else {}
                        if data.get("type") == "auth" and str(data.get("token", "")).strip() == expected_pin:
                            session.authenticated = True
                            if data.get("device"):
                                session.device_name = str(data["device"])[:48]
                        else:
                            await websocket.send(json.dumps({"type": "auth_error", "message": "Invalid pairing PIN."}))
                            self.log(f"Rejected {client_ip}: invalid PIN", "WARN")
                            await websocket.close(code=4001, reason="Invalid PIN")
                            return
                    except asyncio.TimeoutError:
                        await websocket.send(json.dumps({"type": "auth_error", "message": "Authentication timed out."}))
                        self.log(f"Rejected {client_ip}: auth timeout", "WARN")
                        await websocket.close(code=4001, reason="Auth timeout")
                        return
            else:
                session.authenticated = True

            await websocket.send(json.dumps(self._build_welcome_payload("welcome")))
            self.log(f"Paired with {session.device_name} ({client_ip})")
            self._emit("status", ("CONNECTED", f"Connected: {session.device_name} ({client_ip})"))

            send_task = asyncio.create_task(self._send_frames_loop(session))
            recv_task = asyncio.create_task(self._receive_commands_loop(session))
            done, pending = await asyncio.wait({send_task, recv_task}, return_when=asyncio.FIRST_COMPLETED)
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
            for task in done:
                exc = task.exception()
                if exc and not self._stop_event.is_set():
                    self.log(f"Client {client_ip} stream ended: {exc}", "INFO")
        except Exception as exc:
            if not self._stop_event.is_set():
                self.log(f"Connection error with {client_ip}: {exc}", "WARN")
        finally:
            with self._clients_lock:
                self._clients.pop(cid, None)
                remaining = [s for s in self._clients.values() if s.authenticated]
            self.log(f"Disconnected: {session.device_name} ({client_ip})")
            if self._running:
                if remaining:
                    nxt = remaining[0]
                    self._emit("status", ("CONNECTED", f"Connected: {nxt.device_name} ({nxt.ip})"))
                else:
                    self._emit("status", ("LISTENING", f"Listening on port {self._last_bind_port}"))

    async def _send_frames_loop(self, session: ClientSession) -> None:
        last_seq = -1
        while not self._stop_event.is_set():
            frame = await asyncio.to_thread(self._wait_for_next_frame, last_seq)
            if frame is None:
                continue

            with self._lock:
                adaptive = self.config.adaptive_backpressure

            # Prevent bufferbloat on congested Wi-Fi: allow at most 2 unacked frames,
            # with a 0.45s fallback timeout so a dropped ack never stalls streaming.
            if adaptive and session.last_sent_seq > 0:
                in_flight = (session.last_sent_seq - session.last_ack_seq) & 0xFFFFFFFF
                # Ignore wrap-around negative differences
                if 2 <= in_flight < 10000 and (time.monotonic() - session.last_send_time) < 0.45:
                    await asyncio.sleep(0.01)
                    continue

            await session.websocket.send(frame.packet)
            last_seq = frame.seq
            session.last_sent_seq = frame.seq
            session.last_send_time = time.monotonic()
            session.frames_sent += 1
            session.bytes_sent += len(frame.packet)
            self._window_bytes += len(frame.packet)

    def _wait_for_next_frame(self, last_seq: int) -> Optional[EncodedFrame]:
        with self._frame_cond:
            self._frame_cond.wait_for(
                lambda: self._stop_event.is_set()
                or (self._latest_frame is not None and self._latest_frame.seq != last_seq),
                timeout=0.25,
            )
            if self._stop_event.is_set() or self._latest_frame is None:
                return None
            if self._latest_frame.seq == last_seq:
                return None
            return self._latest_frame

    async def _receive_commands_loop(self, session: ClientSession) -> None:
        async for message in session.websocket:
            if not isinstance(message, str):
                continue
            try:
                data = json.loads(message)
            except json.JSONDecodeError:
                continue

            msg_type = data.get("type")
            if msg_type == "ack":
                seq = data.get("seq")
                if isinstance(seq, int):
                    session.last_ack_seq = seq
            elif msg_type == "ping":
                client_t = data.get("t")
                if isinstance(data.get("lastRttMs"), (int, float)):
                    session.last_rtt_ms = float(data["lastRttMs"])
                await session.websocket.send(
                    json.dumps({"type": "pong", "t": client_t, "serverT": int(time.time() * 1000)})
                )
            elif msg_type == "pointer":
                self._handle_pointer(data)
            elif msg_type == "key":
                self._handle_key(data)
            elif msg_type == "text":
                self._handle_text(data)
            elif msg_type == "monitor":
                idx = data.get("index")
                if isinstance(idx, int) and 0 <= idx < len(self.monitors):
                    self.update_config(monitor_index=idx)
                    self._emit("monitor_changed", idx)
                    self.log(f"{session.device_name} switched to monitor {idx}")
            elif msg_type == "settings":
                updates: Dict[str, Any] = {}
                if isinstance(data.get("fps"), (int, float)):
                    updates["fps"] = max(5, min(60, int(data["fps"])))
                if isinstance(data.get("quality"), (int, float)):
                    updates["quality"] = max(20, min(95, int(data["quality"])))
                if isinstance(data.get("scale"), str) and data["scale"] in SCALE_OPTIONS:
                    updates["scale_label"] = data["scale"]
                if updates:
                    self.update_config(**updates)
                    self._emit("settings_changed", updates)

    def _map_normalized_point(self, nx: float, ny: float) -> Tuple[int, int]:
        mon = self.get_active_monitor()
        clamped_x = max(0.0, min(1.0, float(nx)))
        clamped_y = max(0.0, min(1.0, float(ny)))
        x = int(mon["left"] + clamped_x * max(1, mon["width"] - 1))
        y = int(mon["top"] + clamped_y * max(1, mon["height"] - 1))
        return x, y

    def _handle_pointer(self, data: Dict[str, Any]) -> None:
        with self._lock:
            if not self.config.allow_touch:
                return
        action = data.get("action")
        try:
            if action == "scroll":
                dy = int(max(-20, min(20, round(float(data.get("dy", 0))))))
                if dy != 0:
                    pyautogui.scroll(dy * 120)
                return

            button = "right" if data.get("button") == "right" else "left"
            if action == "up" and ("x" not in data or "y" not in data):
                pyautogui.mouseUp(button=button, _pause=False)
                return

            if "x" not in data or "y" not in data:
                return
            x, y = self._map_normalized_point(data["x"], data["y"])

            if action == "move":
                pyautogui.moveTo(x, y, _pause=False)
            elif action == "down":
                pyautogui.moveTo(x, y, _pause=False)
                pyautogui.mouseDown(x=x, y=y, button=button, _pause=False)
            elif action == "up":
                pyautogui.moveTo(x, y, _pause=False)
                pyautogui.mouseUp(x=x, y=y, button=button, _pause=False)
            elif action == "click":
                pyautogui.click(x=x, y=y, button=button, _pause=False)
            elif action == "double_click":
                pyautogui.doubleClick(x=x, y=y, button=button, _pause=False)
            elif action == "right_click":
                pyautogui.rightClick(x=x, y=y, _pause=False)
        except pyautogui.FailSafeException:
            pass
        except Exception as exc:
            self.log(f"Pointer input error: {exc}", "WARN")

    def _handle_key(self, data: Dict[str, Any]) -> None:
        with self._lock:
            if not self.config.allow_touch:
                return
        combo = data.get("combo")
        if not isinstance(combo, list) or not combo:
            return
        safe_keys = [ALLOWED_KEYS[str(k).lower()] for k in combo if str(k).lower() in ALLOWED_KEYS]
        if not safe_keys:
            return
        try:
            if len(safe_keys) == 1:
                pyautogui.press(safe_keys[0], _pause=False)
            else:
                pyautogui.hotkey(*safe_keys, _pause=False)
        except Exception as exc:
            self.log(f"Key input error: {exc}", "WARN")

    def _handle_text(self, data: Dict[str, Any]) -> None:
        with self._lock:
            if not self.config.allow_touch:
                return
        val = data.get("value")
        if not isinstance(val, str) or not val:
            return
        try:
            pyautogui.write(val[:256], interval=0.0, _pause=False)
        except Exception as exc:
            self.log(f"Text input error: {exc}", "WARN")


class DuoScreenApp(ctk.CTk):
    """Modern dark CustomTkinter desktop UI for DuoScreen Server."""

    def __init__(self) -> None:
        super().__init__()
        ctk.set_appearance_mode("dark")
        ctk.set_default_color_theme("blue")

        self.title(f"{APP_TITLE} v{APP_VERSION}")
        self.geometry("1040x710")
        self.minsize(940, 640)
        self.configure(fg_color="#0B1120")

        self._ui_queue: "queue.Queue[Tuple[str, Any]]" = queue.Queue(maxsize=500)
        self.engine = DuoScreenEngine(self._ui_queue)

        self._ip_entries: List[Tuple[str, str]] = list_local_ipv4_addresses()
        self._selected_ip: str = self._ip_entries[0][1]
        self._qr_ctk_image: Optional[ctk.CTkImage] = None
        self._copy_reset_after: Optional[str] = None

        self._build_layout()
        self._update_qr_and_url()
        self.protocol("WM_DELETE_WINDOW", self._on_close)
        self.after(150, self._poll_ui_events)
        self.engine.log("Ready. Click 'Start Server' and scan the QR code with the DuoScreen Android app.")

    # ---------- UI Construction ----------

    def _build_layout(self) -> None:
        self.grid_columnconfigure(0, weight=1)
        self.grid_rowconfigure(1, weight=1)

        # Header
        header = ctk.CTkFrame(self, fg_color="#111827", corner_radius=0, height=70)
        header.grid(row=0, column=0, sticky="ew")
        header.grid_columnconfigure(1, weight=1)

        brand_frame = ctk.CTkFrame(header, fg_color="transparent")
        brand_frame.grid(row=0, column=0, padx=22, pady=14, sticky="w")
        ctk.CTkLabel(
            brand_frame,
            text="DuoScreen",
            font=ctk.CTkFont(family="Segoe UI", size=24, weight="bold"),
            text_color="#F8FAFC",
        ).pack(side="left")
        ctk.CTkLabel(
            brand_frame,
            text="  PC SERVER",
            font=ctk.CTkFont(family="Segoe UI", size=12, weight="bold"),
            text_color="#38BDF8",
        ).pack(side="left", pady=(6, 0))

        right_header = ctk.CTkFrame(header, fg_color="transparent")
        right_header.grid(row=0, column=2, padx=22, pady=14, sticky="e")

        self.status_badge = ctk.CTkLabel(
            right_header,
            text="  ● STOPPED  ",
            font=ctk.CTkFont(size=12, weight="bold"),
            text_color="#94A3B8",
            fg_color="#1E293B",
            corner_radius=14,
            height=30,
        )
        self.status_badge.pack(side="left", padx=(0, 14))

        self.toggle_btn = ctk.CTkButton(
            right_header,
            text="Start Server",
            font=ctk.CTkFont(size=14, weight="bold"),
            width=142,
            height=38,
            corner_radius=10,
            fg_color="#2563EB",
            hover_color="#1D4ED8",
            command=self._toggle_server,
        )
        self.toggle_btn.pack(side="left")

        # Main Content Grid (2 columns)
        body = ctk.CTkFrame(self, fg_color="transparent")
        body.grid(row=1, column=0, padx=18, pady=16, sticky="nsew")
        body.grid_columnconfigure(0, weight=5)
        body.grid_columnconfigure(1, weight=6)
        body.grid_rowconfigure(0, weight=1)

        self._build_left_card(body)
        self._build_right_panel(body)

        # Bottom Log Panel
        self._build_log_panel()

    def _build_left_card(self, parent: ctk.CTkFrame) -> None:
        card = ctk.CTkFrame(parent, fg_color="#111827", corner_radius=14, border_width=1, border_color="#1E293B")
        card.grid(row=0, column=0, padx=(0, 10), sticky="nsew")
        card.grid_columnconfigure(0, weight=1)

        ctk.CTkLabel(
            card,
            text="QR Pairing & Connection",
            font=ctk.CTkFont(size=16, weight="bold"),
            text_color="#F1F5F9",
        ).grid(row=0, column=0, padx=18, pady=(16, 4), sticky="w")

        ctk.CTkLabel(
            card,
            text="Scan with DuoScreen on Android over the same Wi-Fi network.",
            font=ctk.CTkFont(size=12),
            text_color="#94A3B8",
        ).grid(row=1, column=0, padx=18, pady=(0, 12), sticky="w")

        # White quiet-zone frame makes QR scans instant on any Android camera
        qr_wrap = ctk.CTkFrame(card, fg_color="#FFFFFF", corner_radius=14, width=228, height=228)
        qr_wrap.grid(row=2, column=0, pady=(4, 12))
        qr_wrap.grid_propagate(False)
        self.qr_label = ctk.CTkLabel(qr_wrap, text="", fg_color="#FFFFFF")
        self.qr_label.place(relx=0.5, rely=0.5, anchor="center")

        # URL box + Copy button
        url_row = ctk.CTkFrame(card, fg_color="#0F172A", corner_radius=10, border_width=1, border_color="#1E293B")
        url_row.grid(row=3, column=0, padx=18, pady=(0, 12), sticky="ew")
        url_row.grid_columnconfigure(0, weight=1)

        self.url_var = ctk.StringVar(value="")
        ctk.CTkLabel(
            url_row,
            textvariable=self.url_var,
            font=ctk.CTkFont(family="Consolas", size=12, weight="bold"),
            text_color="#38BDF8",
            anchor="w",
        ).grid(row=0, column=0, padx=12, pady=8, sticky="ew")

        self.copy_btn = ctk.CTkButton(
            url_row,
            text="Copy",
            width=64,
            height=28,
            corner_radius=7,
            fg_color="#1E293B",
            hover_color="#334155",
            font=ctk.CTkFont(size=12),
            command=self._copy_url,
        )
        self.copy_btn.grid(row=0, column=1, padx=6, pady=6)

        # Network adapter selector
        net_frame = ctk.CTkFrame(card, fg_color="transparent")
        net_frame.grid(row=4, column=0, padx=18, pady=(0, 8), sticky="ew")
        net_frame.grid_columnconfigure(0, weight=1)

        ctk.CTkLabel(net_frame, text="Network Interface (LAN IP)", font=ctk.CTkFont(size=12), text_color="#CBD5E1").grid(
            row=0, column=0, columnspan=2, sticky="w", pady=(0, 4)
        )
        self.ip_menu = ctk.CTkOptionMenu(
            net_frame,
            values=[label for label, _ in self._ip_entries],
            command=self._on_ip_selected,
            fg_color="#1E293B",
            button_color="#334155",
            button_hover_color="#475569",
            height=34,
        )
        self.ip_menu.grid(row=1, column=0, sticky="ew", padx=(0, 8))
        ctk.CTkButton(
            net_frame,
            text="Refresh",
            width=74,
            height=34,
            fg_color="#1E293B",
            hover_color="#334155",
            command=self._refresh_ips,
        ).grid(row=1, column=1)

        # Port & Pairing PIN row
        auth_row = ctk.CTkFrame(card, fg_color="transparent")
        auth_row.grid(row=5, column=0, padx=18, pady=(4, 14), sticky="ew")
        auth_row.grid_columnconfigure(0, weight=1)
        auth_row.grid_columnconfigure(1, weight=2)

        port_box = ctk.CTkFrame(auth_row, fg_color="transparent")
        port_box.grid(row=0, column=0, sticky="ew", padx=(0, 10))
        ctk.CTkLabel(port_box, text="Port", font=ctk.CTkFont(size=12), text_color="#CBD5E1").pack(anchor="w")
        self.port_entry = ctk.CTkEntry(
            port_box,
            height=34,
            fg_color="#0F172A",
            border_color="#334155",
            font=ctk.CTkFont(family="Consolas", size=13),
        )
        self.port_entry.insert(0, str(DEFAULT_PORT))
        self.port_entry.pack(fill="x", pady=(4, 0))
        self.port_entry.bind("<KeyRelease>", lambda _e: self._update_qr_and_url())

        pin_box = ctk.CTkFrame(auth_row, fg_color="transparent")
        pin_box.grid(row=0, column=1, sticky="ew")
        pin_head = ctk.CTkFrame(pin_box, fg_color="transparent")
        pin_head.pack(fill="x")
        ctk.CTkLabel(pin_head, text="Pairing PIN", font=ctk.CTkFont(size=12), text_color="#CBD5E1").pack(side="left")
        self.pin_switch_var = ctk.BooleanVar(value=True)
        ctk.CTkSwitch(
            pin_head,
            text="Required",
            variable=self.pin_switch_var,
            font=ctk.CTkFont(size=11),
            width=40,
            command=self._on_pin_toggle,
        ).pack(side="right")

        pin_ctrl = ctk.CTkFrame(pin_box, fg_color="transparent")
        pin_ctrl.pack(fill="x", pady=(4, 0))
        self.pin_label = ctk.CTkLabel(
            pin_ctrl,
            text=self.engine.config.pin,
            font=ctk.CTkFont(family="Consolas", size=16, weight="bold"),
            text_color="#FDE047",
            fg_color="#0F172A",
            corner_radius=8,
            height=34,
        )
        self.pin_label.pack(side="left", fill="x", expand=True, padx=(0, 8))
        ctk.CTkButton(
            pin_ctrl,
            text="New",
            width=54,
            height=34,
            fg_color="#1E293B",
            hover_color="#334155",
            command=self._regenerate_pin,
        ).pack(side="right")

    def _build_right_panel(self, parent: ctk.CTkFrame) -> None:
        right = ctk.CTkFrame(parent, fg_color="transparent")
        right.grid(row=0, column=1, padx=(10, 0), sticky="nsew")
        right.grid_columnconfigure(0, weight=1)
        right.grid_rowconfigure(1, weight=1)

        # Controls Card
        ctrl = ctk.CTkFrame(right, fg_color="#111827", corner_radius=14, border_width=1, border_color="#1E293B")
        ctrl.grid(row=0, column=0, pady=(0, 12), sticky="ew")
        ctrl.grid_columnconfigure(0, weight=1)

        ctk.CTkLabel(
            ctrl,
            text="Display & Stream Controls",
            font=ctk.CTkFont(size=16, weight="bold"),
            text_color="#F1F5F9",
        ).grid(row=0, column=0, padx=18, pady=(16, 10), sticky="w")

        # Monitor selector
        mon_row = ctk.CTkFrame(ctrl, fg_color="transparent")
        mon_row.grid(row=1, column=0, padx=18, pady=(0, 12), sticky="ew")
        mon_row.grid_columnconfigure(0, weight=1)
        ctk.CTkLabel(mon_row, text="Capture Display", font=ctk.CTkFont(size=12), text_color="#CBD5E1").grid(
            row=0, column=0, columnspan=2, sticky="w", pady=(0, 4)
        )
        mon_labels = [m["label"] for m in self.engine.monitors]
        self.monitor_menu = ctk.CTkOptionMenu(
            mon_row,
            values=mon_labels,
            command=self._on_monitor_selected,
            fg_color="#1E293B",
            button_color="#334155",
            button_hover_color="#475569",
            height=34,
        )
        default_idx = self.engine.config.monitor_index
        if 0 <= default_idx < len(mon_labels):
            self.monitor_menu.set(mon_labels[default_idx])
        self.monitor_menu.grid(row=1, column=0, sticky="ew", padx=(0, 8))
        ctk.CTkButton(
            mon_row,
            text="Detect",
            width=74,
            height=34,
            fg_color="#1E293B",
            hover_color="#334155",
            command=self._refresh_monitors,
        ).grid(row=1, column=1)

        # FPS Slider
        fps_head = ctk.CTkFrame(ctrl, fg_color="transparent")
        fps_head.grid(row=2, column=0, padx=18, sticky="ew")
        ctk.CTkLabel(fps_head, text="Target Frame Rate", font=ctk.CTkFont(size=12), text_color="#CBD5E1").pack(side="left")
        self.fps_val_label = ctk.CTkLabel(fps_head, text="30 FPS", font=ctk.CTkFont(size=12, weight="bold"), text_color="#38BDF8")
        self.fps_val_label.pack(side="right")

        self.fps_slider = ctk.CTkSlider(
            ctrl, from_=5, to=60, number_of_steps=55, command=self._on_fps_changed
        )
        self.fps_slider.set(self.engine.config.fps)
        self.fps_slider.grid(row=3, column=0, padx=18, pady=(4, 12), sticky="ew")

        # Quality Slider
        q_head = ctk.CTkFrame(ctrl, fg_color="transparent")
        q_head.grid(row=4, column=0, padx=18, sticky="ew")
        ctk.CTkLabel(q_head, text="JPEG Quality", font=ctk.CTkFont(size=12), text_color="#CBD5E1").pack(side="left")
        self.quality_val_label = ctk.CTkLabel(
            q_head, text="70%", font=ctk.CTkFont(size=12, weight="bold"), text_color="#38BDF8"
        )
        self.quality_val_label.pack(side="right")

        self.quality_slider = ctk.CTkSlider(
            ctrl, from_=20, to=95, number_of_steps=75, command=self._on_quality_changed
        )
        self.quality_slider.set(self.engine.config.quality)
        self.quality_slider.grid(row=5, column=0, padx=18, pady=(4, 12), sticky="ew")

        # Resolution Scale
        scale_row = ctk.CTkFrame(ctrl, fg_color="transparent")
        scale_row.grid(row=6, column=0, padx=18, pady=(0, 14), sticky="ew")
        ctk.CTkLabel(scale_row, text="Output Resolution Cap", font=ctk.CTkFont(size=12), text_color="#CBD5E1").pack(
            side="left"
        )
        self.scale_menu = ctk.CTkOptionMenu(
            scale_row,
            values=list(SCALE_OPTIONS.keys()),
            command=self._on_scale_selected,
            width=150,
            fg_color="#1E293B",
            button_color="#334155",
            button_hover_color="#475569",
        )
        self.scale_menu.set(self.engine.config.scale_label)
        self.scale_menu.pack(side="right")

        # Feature Toggles
        toggles = ctk.CTkFrame(ctrl, fg_color="#0F172A", corner_radius=10)
        toggles.grid(row=7, column=0, padx=18, pady=(0, 16), sticky="ew")
        toggles.grid_columnconfigure((0, 1, 2), weight=1)

        self.cursor_var = ctk.BooleanVar(value=True)
        ctk.CTkSwitch(
            toggles,
            text="Draw Cursor",
            variable=self.cursor_var,
            font=ctk.CTkFont(size=12),
            command=lambda: self.engine.update_config(draw_cursor=self.cursor_var.get()),
        ).grid(row=0, column=0, padx=12, pady=12, sticky="w")

        self.touch_var = ctk.BooleanVar(value=True)
        ctk.CTkSwitch(
            toggles,
            text="Touch Mouse",
            variable=self.touch_var,
            font=ctk.CTkFont(size=12),
            command=lambda: self.engine.update_config(allow_touch=self.touch_var.get()),
        ).grid(row=0, column=1, padx=12, pady=12, sticky="w")

        self.adaptive_var = ctk.BooleanVar(value=True)
        ctk.CTkSwitch(
            toggles,
            text="Low-Latency",
            variable=self.adaptive_var,
            font=ctk.CTkFont(size=12),
            command=lambda: self.engine.update_config(adaptive_backpressure=self.adaptive_var.get()),
        ).grid(row=0, column=2, padx=12, pady=12, sticky="w")

        # Live Telemetry Card
        tel = ctk.CTkFrame(right, fg_color="#111827", corner_radius=14, border_width=1, border_color="#1E293B")
        tel.grid(row=1, column=0, sticky="nsew")
        tel.grid_columnconfigure((0, 1, 2), weight=1)

        ctk.CTkLabel(
            tel,
            text="Live Stream Telemetry",
            font=ctk.CTkFont(size=15, weight="bold"),
            text_color="#F1F5F9",
        ).grid(row=0, column=0, columnspan=2, padx=18, pady=(14, 6), sticky="w")

        self.client_label = ctk.CTkLabel(
            tel,
            text="Client: None",
            font=ctk.CTkFont(size=12),
            text_color="#94A3B8",
            anchor="e",
        )
        self.client_label.grid(row=0, column=2, padx=18, pady=(14, 6), sticky="e")

        self.stat_fps = self._create_stat_tile(tel, 1, 0, "FPS", "0.0")
        self.stat_bw = self._create_stat_tile(tel, 1, 1, "BANDWIDTH", "0.0 Mbps")
        self.stat_rtt = self._create_stat_tile(tel, 1, 2, "LATENCY", "—")
        self.stat_res = self._create_stat_tile(tel, 2, 0, "STREAM RES", "—")
        self.stat_size = self._create_stat_tile(tel, 2, 1, "FRAME SIZE", "0 KB")
        self.stat_cap = self._create_stat_tile(tel, 2, 2, "CAPTURE", "0 ms")

    def _create_stat_tile(self, parent: ctk.CTkFrame, row: int, col: int, title: str, initial: str) -> ctk.CTkLabel:
        tile = ctk.CTkFrame(parent, fg_color="#0F172A", corner_radius=10)
        tile.grid(row=row, column=col, padx=(16 if col == 0 else 6, 16 if col == 2 else 6), pady=6, sticky="nsew")
        ctk.CTkLabel(tile, text=title, font=ctk.CTkFont(size=10, weight="bold"), text_color="#64748B").pack(
            anchor="w", padx=12, pady=(8, 0)
        )
        val = ctk.CTkLabel(
            tile,
            text=initial,
            font=ctk.CTkFont(family="Consolas", size=16, weight="bold"),
            text_color="#E2E8F0",
        )
        val.pack(anchor="w", padx=12, pady=(2, 10))
        return val

    def _build_log_panel(self) -> None:
        log_card = ctk.CTkFrame(self, fg_color="#111827", corner_radius=14, border_width=1, border_color="#1E293B")
        log_card.grid(row=2, column=0, padx=18, pady=(0, 16), sticky="ew")
        log_card.grid_columnconfigure(0, weight=1)

        head = ctk.CTkFrame(log_card, fg_color="transparent")
        head.grid(row=0, column=0, padx=16, pady=(10, 4), sticky="ew")
        ctk.CTkLabel(head, text="Activity Log", font=ctk.CTkFont(size=13, weight="bold"), text_color="#CBD5E1").pack(
            side="left"
        )
        ctk.CTkButton(
            head,
            text="Clear",
            width=62,
            height=24,
            fg_color="#1E293B",
            hover_color="#334155",
            font=ctk.CTkFont(size=11),
            command=self._clear_log,
        ).pack(side="right")

        self.log_box = ctk.CTkTextbox(
            log_card,
            height=110,
            fg_color="#090D16",
            text_color="#CBD5E1",
            font=ctk.CTkFont(family="Consolas", size=11),
            corner_radius=8,
            state="disabled",
        )
        self.log_box.grid(row=1, column=0, padx=14, pady=(0, 12), sticky="ew")

    # ---------- Event Handlers ----------

    def _get_port(self) -> int:
        raw = self.port_entry.get().strip()
        try:
            port = int(raw)
            if 1024 <= port <= 65535:
                return port
        except ValueError:
            pass
        return DEFAULT_PORT

    def _toggle_server(self) -> None:
        if self.engine.is_running:
            self.toggle_btn.configure(state="disabled", text="Stopping...")
            self.update_idletasks()
            self.engine.stop()
            self.port_entry.configure(state="normal")
            self.toggle_btn.configure(
                state="normal",
                text="Start Server",
                fg_color="#2563EB",
                hover_color="#1D4ED8",
            )
        else:
            port = self._get_port()
            self.port_entry.delete(0, "end")
            self.port_entry.insert(0, str(port))
            self.port_entry.configure(state="disabled")
            self.toggle_btn.configure(
                text="Stop Server",
                fg_color="#DC2626",
                hover_color="#B91C1C",
            )
            self._update_qr_and_url()
            self.engine.start(self._selected_ip, port)

    def _on_ip_selected(self, label: str) -> None:
        for entry_label, ip in self._ip_entries:
            if entry_label == label:
                self._selected_ip = ip
                break
        self._update_qr_and_url()

    def _refresh_ips(self) -> None:
        self._ip_entries = list_local_ipv4_addresses()
        labels = [label for label, _ in self._ip_entries]
        self.ip_menu.configure(values=labels)
        self.ip_menu.set(labels[0])
        self._selected_ip = self._ip_entries[0][1]
        self._update_qr_and_url()
        self.engine.log(f"Refreshed network interfaces. Selected {self._selected_ip}")

    def _refresh_monitors(self) -> None:
        monitors = self.engine.refresh_monitors()
        labels = [m["label"] for m in monitors]
        self.monitor_menu.configure(values=labels)
        idx = self.engine.config.monitor_index
        if 0 <= idx < len(labels):
            self.monitor_menu.set(labels[idx])
        self.engine.log(f"Detected {max(1, len(monitors) - 1)} monitor(s).")

    def _on_monitor_selected(self, label: str) -> None:
        for m in self.engine.monitors:
            if m["label"] == label:
                self.engine.update_config(monitor_index=m["index"])
                self.engine.log(f"Switched capture to {label}")
                break

    def _on_fps_changed(self, value: float) -> None:
        fps = int(round(value))
        self.fps_val_label.configure(text=f"{fps} FPS")
        self.engine.update_config(fps=fps)

    def _on_quality_changed(self, value: float) -> None:
        q = int(round(value))
        self.quality_val_label.configure(text=f"{q}%")
        self.engine.update_config(quality=q)

    def _on_scale_selected(self, label: str) -> None:
        self.engine.update_config(scale_label=label)

    def _on_pin_toggle(self) -> None:
        required = self.pin_switch_var.get()
        self.engine.update_config(require_pin=required)
        self.pin_label.configure(text_color="#FDE047" if required else "#475569")
        self._update_qr_and_url()

    def _regenerate_pin(self) -> None:
        new_pin = generate_pin()
        self.engine.update_config(pin=new_pin)
        self.pin_label.configure(text=new_pin)
        self._update_qr_and_url()
        self.engine.log(f"Generated new pairing PIN: {new_pin}")

    def _update_qr_and_url(self) -> None:
        port = self._get_port()
        pin = self.engine.config.pin if self.pin_switch_var.get() else ""
        ws_url = f"ws://{self._selected_ip}:{port}"
        self.url_var.set(ws_url)

        qr_payload = json.dumps(
            {
                "v": 1,
                "host": self._selected_ip,
                "port": port,
                "token": pin,
                "name": socket.gethostname(),
            },
            separators=(",", ":"),
        )
        qr = qrcode.QRCode(
            version=None,
            error_correction=qrcode.constants.ERROR_CORRECT_M,
            box_size=8,
            border=1,
        )
        qr.add_data(qr_payload)
        qr.make(fit=True)
        pil_img = qr.make_image(fill_color="#0F172A", back_color="#FFFFFF").convert("RGB")
        self._qr_ctk_image = ctk.CTkImage(light_image=pil_img, dark_image=pil_img, size=(206, 206))
        self.qr_label.configure(image=self._qr_ctk_image)

    def _copy_url(self) -> None:
        url = self.url_var.get()
        self.clipboard_clear()
        self.clipboard_append(url)
        self.copy_btn.configure(text="Copied!")
        if self._copy_reset_after is not None:
            self.after_cancel(self._copy_reset_after)
        self._copy_reset_after = self.after(1500, lambda: self.copy_btn.configure(text="Copy"))

    def _append_log(self, line: str) -> None:
        self.log_box.configure(state="normal")
        self.log_box.insert("end", line + "\n")
        self.log_box.see("end")
        self.log_box.configure(state="disabled")

    def _clear_log(self) -> None:
        self.log_box.configure(state="normal")
        self.log_box.delete("1.0", "end")
        self.log_box.configure(state="disabled")

    def _apply_status(self, state: str, _detail: str) -> None:
        palette = {
            "STOPPED": ("  ● STOPPED  ", "#94A3B8", "#1E293B"),
            "STARTING": ("  ● STARTING  ", "#FBBF24", "#3B2F13"),
            "LISTENING": ("  ● LISTENING  ", "#38BDF8", "#0C2D48"),
            "CONNECTED": ("  ● CONNECTED  ", "#34D399", "#064E3B"),
            "ERROR": ("  ● ERROR  ", "#F87171", "#450A0A"),
        }
        text, fg, bg = palette.get(state, palette["STOPPED"])
        self.status_badge.configure(text=text, text_color=fg, fg_color=bg)

    def _apply_stats(self, stats: Dict[str, Any]) -> None:
        self.client_label.configure(text=f"Client: {stats['client_label']}")
        self.stat_fps.configure(text=f"{stats['fps']:.1f}")
        self.stat_bw.configure(text=f"{stats['mbps']:.2f} Mbps")
        rtt = stats["rtt_ms"]
        self.stat_rtt.configure(text=f"{rtt:.0f} ms" if rtt is not None else "—")
        self.stat_res.configure(text=str(stats["resolution"]))
        self.stat_size.configure(text=f"{stats['avg_kb']:.1f} KB")
        self.stat_cap.configure(text=f"{stats['capture_ms']:.1f} ms")

    def _poll_ui_events(self) -> None:
        processed = 0
        while processed < 60:
            try:
                kind, payload = self._ui_queue.get_nowait()
            except queue.Empty:
                break
            processed += 1
            if kind == "log":
                self._append_log(payload)
            elif kind == "status":
                self._apply_status(payload[0], payload[1])
            elif kind == "stats":
                self._apply_stats(payload)
            elif kind == "monitor_changed":
                idx = payload
                if 0 <= idx < len(self.engine.monitors):
                    self.monitor_menu.set(self.engine.monitors[idx]["label"])
            elif kind == "settings_changed":
                if "fps" in payload:
                    self.fps_slider.set(payload["fps"])
                    self.fps_val_label.configure(text=f"{payload['fps']} FPS")
                if "quality" in payload:
                    self.quality_slider.set(payload["quality"])
                    self.quality_val_label.configure(text=f"{payload['quality']}%")
                if "scale_label" in payload:
                    self.scale_menu.set(payload["scale_label"])
            elif kind == "server_failed":
                self.port_entry.configure(state="normal")
                self.toggle_btn.configure(
                    state="normal",
                    text="Start Server",
                    fg_color="#2563EB",
                    hover_color="#1D4ED8",
                )
        self.after(150, self._poll_ui_events)

    def _on_close(self) -> None:
        try:
            self.engine.stop()
        finally:
            self.destroy()


def main() -> None:
    app = DuoScreenApp()
    app.mainloop()


if __name__ == "__main__":
    main()
