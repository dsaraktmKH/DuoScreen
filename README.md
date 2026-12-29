# DuoScreen

Turn your Android phone or tablet into a **low-latency wireless display & touch controller** for your Windows PC over local Wi-Fi — with instant **QR-code pairing**, PIN protection, live telemetry, multi-monitor switching, and zero cloud dependencies.

---

## Project Structure

```text
DuoScreen/
├── server-windows/
│   ├── requirements.txt
│   ├── server_gui.py
│   └── start_server.bat
├── client-android/
│   ├── pubspec.yaml
│   ├── android/app/src/main/AndroidManifest.xml
│   └── lib/main.dart
├── .github/
│   └── workflows/
│       └── build-android-apk.yml
└── README.md
```

---

## Features

### Windows PC Server (`server-windows/`)
- **Modern Dark CustomTkinter GUI** with live status badge (`STOPPED` / `LISTENING` / `CONNECTED`).
- **Instant QR Pairing** encoding host IP, port, 6-digit pairing PIN, and PC hostname (with optional PIN enforcement and regenerate button).
- **Smart LAN IP Detection** using `psutil` (prefers Wi-Fi / Ethernet over WSL, Hyper-V, VPN, and virtual adapters).
- **Dedicated Single-Thread MSS Capture Engine** for safe multi-monitor Windows screen grabbing with HiDPI awareness.
- **Crisp Binary Framing + Backpressure Flow Control** (`14`-byte header + raw JPEG) to eliminate Wi-Fi bufferbloat and keep latency low.
- **Cursor Overlay** rendered at real physical pixel coordinates via Win32 `GetCursorPos`.
- **Live Controls**: capture monitor selector, target FPS (5–60), JPEG quality (20–95%), resolution cap presets, cursor toggle, touch-mouse toggle, and low-latency throttle toggle.
- **Real-Time Telemetry**: connected client info, effective FPS, Mbps bandwidth, RTT latency, output resolution, average frame size, and capture time.

### Android Client (`client-android/`)
- **Built-in QR Code Scanner** (`mobile_scanner` 5.x) with torch toggle, camera switcher, and error fallback.
- **Manual Connection Fallback** with `SharedPreferences` persistence for your last IP, port, PIN, and device name.
- **Immersive Full-Screen Viewer** (`gaplessPlayback: true`, `WakelockPlus` screen wake lock, landscape lock toggle).
- **Accurate Touch-to-Mouse Mapping** accounting for `BoxFit.contain` letterboxing across any phone aspect ratio:
  - **Tap**: left-click
  - **Double-tap**: double-click
  - **Long-press**: right-click (with haptic feedback)
  - **Touch Mode**: direct drag (mouse down → move → up, including cancel release safety)
  - **Hover Mode**: move cursor without clicking
  - **Scroll Mode**: vertical scroll wheel
  - **Zoom Mode**: pinch-to-zoom (`InteractiveViewer` 1×–5×)
- **Collapsible HUD Bar**: switch Windows monitors, tweak FPS/quality/resolution cap on the fly, and send quick PC shortcuts (`Esc`, `Enter`, `Space`, `Alt+Tab`, `Win+D`, `Ctrl+C`, `Ctrl+V`, `Ctrl+Z`, media controls).

---

## Quick Start — Windows Server

### Requirements
- Windows 10 or Windows 11
- Python **3.10+** (with *"Add Python to PATH"* enabled)

### Launch (One Click)
Double-click:
```text
DuoScreen\server-windows\start_server.bat
```
The launcher automatically:
1. Creates a local `.venv` virtual environment.
2. Installs/verifies packages from `requirements.txt` (cached using a SHA-256 stamp so repeat launches are instant).
3. Starts `server_gui.py`.

### Manual Launch
```powershell
cd DuoScreen\server-windows
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements.txt
python server_gui.py
```

### Windows Defender Firewall (First Time)
If your Android device cannot reach your PC, allow TCP port `8765` on Private networks by running PowerShell **as Administrator**:
```powershell
New-NetFirewallRule -DisplayName "DuoScreen Server (TCP 8765)" -Direction Inbound -Protocol TCP -LocalPort 8765 -Action Allow -Profile Private
```

---

## Build & Install — Android Client

### Option 1: Build APK Automatically on GitHub Actions (No Local Flutter Required)
1. Initialize a Git repository inside `DuoScreen/` and push it to GitHub:
   ```bash
   cd DuoScreen
   git init
   git add .
   git commit -m "Initial DuoScreen monorepo"
   git branch -M main
   git remote add origin https://github.com/<your-user>/<your-repo>.git
   git push -u origin main
   ```
2. Open the **Actions** tab on GitHub and run (or wait for) **Build DuoScreen Android APK**.
   - Because `client-android/` only tracks the minimal source files (`pubspec.yaml`, `AndroidManifest.xml`, `lib/main.dart`), the workflow automatically bootstraps the Android Gradle scaffolding via `flutter create`, restores your custom files, enforces `minSdk 21`, runs `flutter analyze`, and builds the release APK.
3. Download the **DuoScreen-Android-APK** artifact (`DuoScreen-release.apk`) and install it on your Android device.

### Option 2: Build Locally with Flutter
Requires Flutter **3.24+** (tested against **3.27.4**) and Android SDK.
```bash
cd DuoScreen/client-android

# Bootstrap Gradle files once (preserving custom files)
cp pubspec.yaml /tmp/pubspec.yaml
cp lib/main.dart /tmp/main.dart
cp android/app/src/main/AndroidManifest.xml /tmp/AndroidManifest.xml
flutter create --platforms=android --org com.duoscreen --project-name duoscreen_client --overwrite .
cp /tmp/pubspec.yaml pubspec.yaml
cp /tmp/main.dart lib/main.dart
cp /tmp/AndroidManifest.xml android/app/src/main/AndroidManifest.xml

flutter pub get
flutter build apk --release
```
The compiled APK is saved to `build/app/outputs/flutter-apk/app-release.apk`.

---

## Wire Protocol

### Binary Video Frame (Server → Client, Big-Endian)
| Offset | Size | Type | Field |
|---:|---:|---|---|
| 0 | 2 B | ASCII | Magic bytes `DS` (`0x44 0x53`) |
| 2 | 4 B | `uint32` | Monotonic frame sequence number (`seq`) |
| 6 | 2 B | `uint16` | Source monitor width (px) |
| 8 | 2 B | `uint16` | Source monitor height (px) |
| 10 | 4 B | `uint32` | Capture timestamp (`ms mod 2^32`) |
| 14 | N B | bytes | Raw JPEG image payload |

### JSON Control Messages
- **Server → Client**:
  - `welcome` / `config`: server name, active monitor index & size, monitor list, FPS, quality, scale preset, touch permission.
  - `pong`: echoes client timestamp `t` with `serverT`.
  - `auth_error`: authentication failure reason.
- **Client → Server**:
  - `auth`: `{ "type": "auth", "token": "123456", "device": "Pixel" }` (also accepted as `?token=...` query parameter on connect).
  - `ack`: `{ "type": "ack", "seq": 42 }` (backpressure acknowledgment).
  - `ping`: `{ "type": "ping", "t": 1700000000000, "lastRttMs": 14 }`.
  - `pointer`: `{ "type": "pointer", "action": "click|double_click|right_click|down|move|up|scroll", "x": 0.5, "y": 0.5, "dy": -3 }`.
  - `key`: `{ "type": "key", "combo": ["ctrl", "c"] }` (allowlisted keys only).
  - `monitor`: `{ "type": "monitor", "index": 1 }`.
  - `settings`: `{ "type": "settings", "fps": 30, "quality": 70, "scale": "Max 1280px" }`.

---

## Troubleshooting

| Issue | Solution |
|---|---|
| Phone times out connecting | Confirm both devices are on the **same Wi-Fi subnet** (not Guest/AP-isolated Wi-Fi) and check the Windows Firewall rule for TCP `8765`. |
| Wrong IP shown in QR code | Open the **Network Interface** dropdown on the server GUI and pick your Wi-Fi / Ethernet IPv4 address (not WSL/Hyper-V/VPN). |
| Laggy or choppy video | Lower **Output Resolution Cap** (e.g., `Max 960px`) or **JPEG Quality** (e.g., `55%`), and keep **Low-Latency** enabled. |
| Camera won't open in QR scanner | Grant Camera permission to DuoScreen in Android App Settings, or use the **Manual Connection** form. |
| `start_server.bat` says Python not found | Install Python 3.10+ from python.org and enable **Add Python to PATH**, then reopen `start_server.bat`. |
