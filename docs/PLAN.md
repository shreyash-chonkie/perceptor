# Perceptor — Hardware Research & Architecture Plan

## 1. Problem Statement

macOS puts the display to sleep after a short idle timeout (`displaysleep`, e.g., 3 minutes) whenever there is no keyboard or mouse input. Reading long articles, papers, or code without touching the trackpad/keyboard triggers premature dimming and screen lock. Disabling display sleep wastes battery and leaves the machine unlocked when you walk away.

**Goal:** A tiny, 100% local background service for Apple Silicon Macs (M2–M4+) that detects when *you* are looking at the screen and extends display wakefulness — while imposing virtually zero CPU/battery overhead and respecting privacy.

---

## 2. Live Hardware Findings (Measured on Apple M4 Pro, macOS 26.6.2)

We probed the IOKit registry, SPU HID stack, power management preferences, displays, and cameras directly on this machine. Key empirical discoveries:

1. **All SPU Hardware Sensors Are Accessible Without Root (`sudo`)**
   Direct `IOHIDManager` / `IORegistryEntrySetCFProperty` tests on `AppleSPUHIDDriver` succeeded unprivileged (`ok=8 fail=0`), streaming live reports at:
   - **3-axis Accelerometer** (`0xFF00 / 0x03`): ~100 Hz (22-byte reports)
   - **3-axis Gyroscope** (`0xFF00 / 0x09`): ~100 Hz
   - **Ambient Light & Color Sensor (`AppleSPUVD6286`)** (`0xFF00 / 0x04`): ~10 Hz + `CurrentLux` readable directly from IOKit
   - **Lid Angle Sensor (`las`)** (`0x0020 / 0x008A`): feature report readable on demand
   - *Compatibility note:* All M2, M3, and M4 MacBook Air/Pro models (plus 14"/16" M1 Pro/Max) contain this SPU IMU + lid angle + ALS stack. Original 2020 M1 Air / 13" M1 Pro lack the SPU IMU.

2. **Clamshell / External Monitor Setup Is Critical**
   On this machine right now, `AppleClamshellState = Yes`, the built-in display and built-in `MacBook Pro Camera` are suspended, `CurrentLux = 0`, and the active setup is an external 4K display (`DELL P3223QE`) with an external USB webcam (`Logitech Webcam C925e`), external keyboard (`Flow84@Lofree`), and BLE mouse (`MX Master 3`).
   - Any design relying solely on MacBook bezel sensors (ALS, trackpad, built-in camera) fails completely in clamshell mode.
   - Continuity Camera (`iPhone Camera`) also enumerates as an external video device — Perceptor **must explicitly exclude Continuity Camera** so it never wakes or hijacks your phone.

3. **Zero-Cost Idle & Timeout Inspection**
   - `IOHIDSystem` exposes nanosecond-accurate `HIDIdleTime` with zero permissions.
   - `/Library/Preferences/com.apple.PowerManagement.plist` stores exact AC & Battery `Display Sleep Timer` values (currently `3` minutes on both), and `IOPSCopyPowerSourcesInfo()` identifies AC vs. Battery instantaneously.
   - `IOPMAssertionDeclareUserActivity` cleanly resets macOS's native display idle timer (identical to a keypress/mouse move) without creating a stuck indefinite sleep-prevention assertion.

---

## 3. Honest Verdict: Can We Avoid the Camera?

**Short answer: Not reliably if you want true "I'm sitting still and looking at the screen" detection — especially on a desk or in clamshell mode.**

Here is every sensor on M2–M4 MacBooks evaluated honestly:

| Sensor / Signal | Clamshell Mode? | Still Reader on Desk? | Still Reader on Lap? | Detects Gaze ("Looking")? | Detects "*Me*"? | Notes & Trade-offs |
|---|---|---|---|---|---|---|
| **HID Idle Time** (`IOHIDSystem`) | Yes | Trigger | Trigger | No | No | Core zero-power scheduler gate |
| **SPU IMU** (Accel + Gyro) | Weak (desk only) | **No** (noise floor if hands off desk) | **Yes** (breathing / micro-sway) | No | No | Zero LED, zero root, great Tier-1 check when open |
| **Lid Angle Sensor** (`las`) | Detects closed | Only on lid move | Only on lid move | No | No | Zero-cost context gate |
| **Ambient Light Sensor** (`als`) | **No** (covered = 0 lux) | **No** (still body = ~0 Δlux; clouds/screen content cause false positives) | **No** | No | No | Too noisy alone; minor context cue only |
| **Trackpad Raw Touch** | **No** (closed) | Yes *only if* palm/finger rests | Yes *if* finger rests | No | No | Great Tier-1 shortcut when open (resting finger does not reset macOS idle timer) |
| **BLE RSSI** (Watch / iPhone / AirPods) | Yes | **No** (phone left on desk = false positive; phone in other room = false negative) | Partial | No | Partial | Useful optional **walk-away** negative signal, unreliable as sole presence signal |
| **Ultrasonic Sonar** (18–20 kHz Speaker + Mic) | Fragile | Detects body/chest breathing | Yes | **No** (body ≠ gaze) | No | Triggers macOS orange mic indicator, breaks with AirPods/USB DACs, audible to pets/young ears — **worse UX than brief camera snapshot** |
| **Wi-Fi CSI** | N/A | N/A | N/A | No | No | Locked down in Apple Silicon Wi-Fi drivers; infeasible natively |
| **Camera (Idle-Gated Single Snapshot + ANE Vision)** | **Yes** (uses USB webcam when clamshell, built-in when open) | **Yes** | **Yes** | **Yes** (head yaw/pitch/roll + eye/face landmarks) | **Optional Yes** (local face embedding) | **Only sensor that truly solves the problem.** Camera is OFF >99.5% of the time; brief ~0.4–0.6s green LED pulse only right before screen would sleep |

### Why Camera Isn't Battery-Costly (When Done Right)

Continuous camera tracking (30 FPS) drains 1.5–3W nonstop. **Perceptor never streams.**

Instead, Perceptor is **idle-gated**:
- While you type/scroll/move the mouse, Perceptor is completely asleep (0.0% CPU, 0 camera wakeups).
- It wakes up only when `HIDIdleTime` reaches `displaysleep - 25s` (e.g., at `2m 35s` of a 3-minute timeout).
- If Tier-1 non-camera sensors (trackpad touch, IMU lap sway, lid movement) already confirm presence → **camera is never opened**.
- Only when you are completely motionless right before sleep does Perceptor capture **1 auto-exposed 640×480 frame** (~400–600 ms camera on-time), run Apple Vision on the Apple Neural Engine (~10 ms), immediately shut down the camera, and zero the buffer in RAM.

**Battery Math (30 minutes of completely motionless hands-free reading):**
- ~12 single-frame checks × 0.5 s × ~1.5 W = **9 Joules = 0.0025 Wh**
- On a 72–100 Wh MacBook Pro battery: **~0.003% battery per 30 minutes** (< 0.05% over an entire 8-hour day).
- By contrast, leaving the display on for just 10 extra minutes after walking away wastes ~1.5 Wh (~500× more energy).

---

## 4. Proposed Architecture

### Language & Runtime
- **Pure Swift (compiled native `arm64` binary, zero external dependencies)**
  - Direct native access to `IOKit`, `CoreGraphics`, `AVFoundation`, `Vision`, `CoreBluetooth`, `Security` (Keychain), and `AppKit` (optional tiny menu bar icon).
  - Footprint: ~5–15 MB RSS when idle, **0.0% CPU** between checks (driven by a single `DispatchSourceTimer` with generous leeway so macOS coalesces wakeups onto Efficiency cores).
  - Runs as a user `LaunchAgent` (`~/Library/LaunchAgents/com.perceptor.agent.plist`) — no root daemon needed.
  - Zero network entitlements / zero socket code — provably offline.

### Tiered Decision Pipeline

```
[Sleep on DispatchSourceTimer until HIDIdleTime >= displaysleep - 25s]
                           │
                           ▼
         ┌─────────────────────────────────┐
         │  Stage 0: System Pre-Checks     │  (0 ms, 0 mW)
         │  • Screen locked / asleep? → ∅  │
         │  • Another app holds Display    │
         │    Sleep assertion? → ∅         │
         │  • Camera already in use? → ∅   │
         └────────────────┬────────────────┘
                          ▼
         ┌─────────────────────────────────┐
         │  Stage 1: Zero-Camera Sensors   │  (≤ 1.5s burst, no LED)
         │  • Clamshell / Lid Angle state  │
         │  • Trackpad raw touch (if open) │──▶ Present? → Extend Awake
         │  • SPU IMU micro-motion (open)  │               (Skip Camera!)
         │  • Optional BLE walk-away gate  │──▶ Walked away? → Let Sleep
         └────────────────┬────────────────┘
                          │ (Inconclusive: motionless on desk / clamshell)
                          ▼
         ┌─────────────────────────────────┐
         │  Stage 2: Single-Frame Vision   │  (~450 ms, ANE, RAM-only)
         │  • Pick active camera:          │
         │    - Open: built-in FaceTime    │
         │    - Clamshell: USB webcam      │
         │    - Never Continuity Camera    │
         │  • Drop dark AE warm-up frames, │
         │    grab 1 exposed frame, STOP   │
         │  • Vision VNDetectFaceRectangles│
         │    + yaw/pitch/roll & min size  │
         │  • Optional owner face matching │
         │    (local embedding in Keychain)│
         │  • Zero pixel buffer in RAM     │
         └────────────────┬────────────────┘
                          │
              ┌───────────┴───────────┐
              ▼                       ▼
       Attending = YES          Attending = NO
    IOPMAssertionDeclare     Do nothing → macOS
        UserActivity          dims & locks on
    (re-check in ~60s)           schedule
```

### Privacy & Security Guarantees
1. **Zero Network Code**: No `URLSession`, no sockets, no telemetry.
2. **RAM-Only Frame Handling**: Captured `CVPixelBuffer` is analyzed in-process by Apple's on-device `Vision` framework and immediately released/zeroed — never encoded to JPEG/PNG, never written to disk.
3. **Optional Owner Recognition ("Detect *Me*")**: Local-only enrollment computes a face embedding vector stored in macOS Keychain (never storing a photo). Configurable: off (any attentive face facing the screen) or on (only enrolled owner).
4. **Hardware Transparency**: Because macOS hardwires the camera LED, the brief sub-second flash only occurs right before display sleep when motionless — serving as a physical guarantee the camera is never running secretly.
5. **Camera-Off Mode**: Users who strictly want zero camera usage can run `--mode sensors-only` (IMU + trackpad + lid + optional BLE), understanding its physical limitation on a motionless desk setup.

---

## 5. Phased Implementation Plan

### Phase 1 — Core Daemon, Scheduler & Power Management
- SwiftPM package (`perceptor` CLI/daemon) targeting macOS 14+ / arm64 (Apple Silicon).
- Dynamic `displaysleep` reader (AC vs. Battery from `com.apple.PowerManagement.plist` + `IOPSCopyPowerSourcesInfo`).
- `HIDIdleTime` monitor + `CGSessionCopyCurrentDictionary` lock detection + existing `IOPMAssertion` check.
- `DispatchSourceTimer` adaptive sleep loop (sleeps until `max(5s, displaysleep - leadTime - hidIdle)`).
- `IOPMAssertionDeclareUserActivity` keep-awake trigger + reading-mode re-check cadence (e.g., 60s when held awake so walk-away still locks quickly).

### Phase 2 — Tier-1 Non-Camera Sensors (M2–M4 SPU + Context)
- `SPUSensorMonitor`: Non-root `AppleSPUHIDDriver` burst sampler (opens for 1.5s only during a check, then closes so SPU does not stream continuously!). Computes RMS acceleration/gyro variance above calibrated desk-noise baseline.
- `LidAngleMonitor`: Reads lid angle + `AppleClamshellState` + `CGGetOnlineDisplayList` to distinguish laptop mode vs. clamshell mode.
- `ALSMonitor`: Reads `CurrentLux` as supplementary context (e.g., very dark room detection to adjust camera exposure wait frames).
- Optional `BLEProximityGate` (`CoreBluetooth`): tracks paired device walk-away RSSI if user opts in.

### Phase 3 — Tier-2 Single-Frame On-Demand Vision Engine
- `CameraSelector`: Built-in camera when lid open; external USB webcam when in clamshell mode; strictly excludes Continuity Camera (`AVCaptureDevice.DeviceType.continuityCamera` / iPhone).
- `SingleFrameCapture`: Low-res (`640×480`) burst capture that inspects frame luminance/AE convergence, grabs the first properly exposed frame (typically frame 5–8, ~350–500 ms), and immediately calls `stopRunning()`.
- `AttentionAnalyzer`: Apple `Vision` (`VNDetectFaceRectanglesRequest` + optional landmarks) checking:
  - Face present & bounding box ≥ proximity threshold (ignores people walking behind you).
  - Head pose within attention cone (`|yaw| ≤ 30°`, `|pitch| ≤ 25°`).
- Optional **Owner Verification (`perceptor enroll`)**: Local face feature print / lightweight CoreML embedding stored in macOS Keychain to verify it is *you*.

### Phase 4 — UX, Packaging & Verification
- Tiny native macOS menu bar indicator (optional / headless-capable): shows idle/active/paused state, pause toggle, last check reason (e.g. `IMU`, `Vision`, `Idle`), and live sensor diagnostics (`perceptor doctor`).
- `launchd` `LaunchAgent` installer (`perceptor install` / `uninstall` / `status`).
- Automated power & CPU benchmark script using `powermetrics` / `top` to verify ~0.0% idle CPU and negligible energy impact across both laptop mode and clamshell mode.
