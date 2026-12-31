# Perceptor

Ultra-lightweight, 100% local attention & presence service for Apple Silicon Macs (M2–M4+).

Perceptor keeps your Mac's display awake while you are reading or looking at the screen — without disabling display sleep, draining battery, or sending a single byte over the network.

---

## Get Started

Requires **macOS 14+** on **Apple Silicon (M2–M4+)**.

### Option 1: Download the `.dmg` (Recommended)

1. [**Download Perceptor for Apple Silicon (.dmg)**](https://github.com/shreyash-chonkie/perceptor/releases/latest/download/Perceptor-arm64.dmg)
2. Open `Perceptor-arm64.dmg` and drag **Perceptor** into **Applications**.
3. Because Perceptor is open-source and ad-hoc signed (not notarized with a paid Apple Developer ID), allow first launch via either:
   - **System Settings (no Terminal):** Open **Perceptor** from Applications → click **Done** → open **System Settings → Privacy & Security** → scroll down to **Security** → click **Open Anyway**.
   - **Or Terminal (before first launch):**
     ```bash
     xattr -cr /Applications/Perceptor.app
     ```
4. Open **Perceptor** from Applications, click **Allow** on the one-time camera prompt, and click the **Perceptor icon** in your menu bar → **Owner Only → Enroll Face…** (takes 3 seconds; zero photos saved).

### Option 2: Install via `curl`

```bash
curl -fsSL https://raw.githubusercontent.com/shreyash-chonkie/perceptor/main/install.sh | sh
```

### Option 3: Build from Source

Requires Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/shreyash-chonkie/perceptor.git
cd perceptor
make install
open /Applications/Perceptor.app
```

```bash
perceptor doctor   # Live hardware, display, SPU, camera & enrollment report
make test          # Run PerceptorCore unit tests
```

---

## Uninstall

### Option 1: Uninstall from the Menu Bar (Recommended)

1. Click the **Perceptor icon** in your menu bar → **Preferences → Uninstall Perceptor** → **Uninstall**.

This stops Perceptor, removes Login Items, deletes your local settings and enrolled face vectors, resets camera permissions, removes the CLI symlink, and moves `Perceptor.app` to the Trash.

### Option 2: Uninstall via `curl`

```bash
curl -fsSL https://raw.githubusercontent.com/shreyash-chonkie/perceptor/main/scripts/uninstall.sh | sh
```

### Option 3: If You Built from Source

```bash
make uninstall
```

---

## How the Smart Cascade Works

While you are typing, scrolling, or moving the mouse, Perceptor sleeps on a single idle-gated timer (**~0.0% CPU, zero wakeups, camera OFF**). It wakes up only seconds before macOS would dim the display (`displaysleep - 15s`, e.g., at `165s` on a 3-minute display sleep timer) and runs a tiered cascade:

1. **Stage 0 — Zero-Cost Pre-Checks (<0.2 ms)**:
   - Skips immediately if the screen is locked/off-console, displays are already asleep, macOS Display Sleep is set to Never, or another app holds a `PreventUserIdleDisplaySleep` assertion (video playback, calls, `caffeinate`).
2. **Stage 1 — Non-Camera Sensors (Laptop Mode Only, Zero LEDs)**:
   - **Trackpad Multitouch** (`MultitouchSupport`): detects a resting palm or finger that doesn't reset macOS's HID timer.
   - **SPU Accelerometer** (1.5s burst at 100 Hz on Apple Silicon M2–M4+): detects subtle lap sway or desk touch, then immediately writes `ReportInterval = 0` so the SPU returns to `0.0 Hz` with zero power leak.
   - In **Clamshell Mode** (lid closed on external monitor), Stage 1 is skipped automatically.
3. **Stage 2 — Ephemeral Single-Frame Vision Helper (`perceptor-vision`)**:
   - Invoked only when you are completely motionless right before display sleep.
   - **Deterministic Physical Camera Routing**: prefers the built-in FaceTime camera in Laptop Mode and your wired USB webcam in Clamshell Mode. Strictly excludes Continuity Camera (`'othr'`, iPhone/iPad) and Desk View, and skips if the camera is already in use.
   - Captures **one** `640×480` frame (~440–600 ms camera-on; with a 300 ms blink-safe retry if eyes are the only failing gate), immediately calls `stopRunning()`, evaluates face pose/gaze (yaw, pitch, eye aspect ratio, pupil position, chin-down ratio) plus optional local **Owner Only** matching on the Apple Neural Engine, zeroes every plane of the `CVPixelBuffer` in RAM, and exits immediately.
   - If you are looking at the screen, Perceptor calls `IOPMAssertionDeclareUserActivity` to cleanly reset macOS's native display timer without holding a sticky assertion. Otherwise, macOS dims and locks right on schedule.

---

## Privacy & Battery Guarantees (Measured on Apple M4 Pro)

- **100% Local Processing**: Sensor and Vision modules contain zero network code. Perceptor never sends telemetry or camera data anywhere — the only external request is checking GitHub Releases for updates when Automatic Updates (on by default, toggleable under **Preferences**) or **Check for Updates** is used.
- **Zero Photos Saved**: No JPEG/PNG encoding or image disk writes. Every `CVPixelBuffer` is explicitly `memset`-zeroed in RAM before exiting. Owner enrollment stores only 768-dimensional Vision FeaturePrint vectors strictly locally in `~/Library/Application Support/Perceptor/owner-profile.json` (`0600` permissions, zero network, zero iCloud, zero Keychain ACL popups).
- **Upfront Permissions Only**: Camera access is requested once at launch / setup (`perceptor setup` or `Grant Camera Access…`) — background checks never interrupt you with permission dialogs mid-reading.
- **Isolated Memory Footprint**: `Perceptor.app` and `PerceptorCore` do **not** link `AVFoundation` or `Vision`. CoreMediaIO/Vision memory (~25–144 MB) lives strictly inside the ephemeral `perceptor-vision` subprocess and disappears the instant a check finishes, keeping `Perceptor.app` lightweight and idle at **~0.0% CPU**.
- **Negligible Energy Impact**:
  - Apple Vision ANE inference: **5.1 ms** warm (**8.0 ms** with Owner FeaturePrint) at `640×480`.
  - 30 minutes of completely motionless reading ≈ **~0.003% battery** (<0.05% across an 8-hour workday).
  - SPU accelerometer returns to **0.0 Hz** immediately after every burst (`ReportInterval = 0`).

---

## Menu Bar Controls

`Perceptor.app` runs as a pure menu bar utility (`LSUIElement = true`, no Dock icon) using the Perceptor rising-dome & display-bar icon:

- **Solid dome + outlined bar** — Running (monitoring)
- **Solid dome + solid bar** — Running (actively keeping display awake)
- **Outlined dome + outlined bar** — Inactive (paused or macOS Display Sleep set to Never)
- **Outlined icon + dot** — Inactive (no wired camera in clamshell, camera permission needed, or face enrollment needed)

From the menu bar dropdown you can see `Perceptor is Running` / `Perceptor is Inactive`, the last check result, and the next scheduled check time, plus **Pause/Resume Perceptor**, **Keep Awake** (`Keep Awake` / `While Audio is Playing`), **Run Perceptor Now**, **Enable Owner Only** / **Owner Only** (`Enable Owner Only`, `Re-enroll Face…`, `Clear Enrolled Face`), **Camera Fallback**, and **Preferences** (`Start at Login` / `Remove from Login Items` enabled by default, `Enable/Disable Automatic Updates`, `Check for Updates`, and `Uninstall Perceptor`).

---

## CLI Reference

```bash
perceptor setup                                # Request camera permission upfront & verify readiness
perceptor doctor                               # Live hardware, display, SPU, camera & enrollment report
perceptor check [--json]                       # Run 1 full pipeline check immediately
perceptor enroll [--samples 5]                 # Enroll your face locally (0600 file, zero photos saved)
perceptor unenroll                             # Delete enrolled face vectors from local storage
perceptor status                               # Show current config, enrollment & LaunchAgent status
perceptor config [options]                     # View or update config.json
  --owner-only on|off                          # Require enrolled owner match (default: on)
  --camera on|off                              # Enable/disable camera fallback (off = Sensors-Only)
  --audio-guard on|off                         # Keep awake while audio output is playing
  --pause | --resume                           # Pause or resume monitoring
perceptor install                              # Install & start LaunchAgent (com.shreyash.perceptor)
perceptor uninstall                            # Stop & remove LaunchAgent
```

See [`docs/PLAN.md`](docs/PLAN.md) for the complete empirical M4 Pro hardware research notes and sensor trade-off measurements.
