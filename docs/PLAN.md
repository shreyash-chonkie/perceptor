# Perceptor — Empirical Hardware Research & Architecture Plan

## 1. Problem Statement

macOS puts the display to sleep after a short idle timeout (`displaysleep`, currently **3 minutes** on both AC and Battery on this machine) whenever there is no keyboard or mouse input. Reading long articles, papers, or code without touching the keyboard/mouse triggers dimming (`t = 180s`) and display sleep (`t = 190s`). Disabling display sleep wastes battery and creates a security risk when you walk away.

**Goal:** An ultra-lightweight, 100% local background service for Apple Silicon Macs (**M2–M4+**) that detects when *you* are looking at the screen and keeps it awake — otherwise lets macOS dim and lock right on schedule — with virtually **0% CPU/battery impact**.

---

## 2. Empirical Hardware Findings (Measured Live on Apple M4 Pro, macOS 26.6.2)

We ran live non-intrusive experiments directly on this MacBook Pro (currently in clamshell mode with a Dell P3223QE 4K monitor, Logitech C925e USB webcam, Scarlett Solo 4th Gen, Flow84@Lofree keyboard, and MX Master 3 mouse). Every decision below is backed by hard measurements:

### A. Non-Camera Sensors — What Works vs. What Fails

| Sensor / Signal | Non-Root / Zero TCC? | Measured Reality on M4 Pro (macOS 26.6.2) | Laptop Mode (Lid Open) | Clamshell Mode (Lid Closed) | Verdict |
|---|---|---|---|---|---|
| **HID Idle Time** (`IOHIDSystem`) | Yes | Nanosecond-accurate idle timer; agrees with `CGEventSource` within 0.14s. | **Core trigger** | **Core trigger** | **GO** |
| **Clamshell & Lid Angle** (`IOPMrootDomain` + `0x0020/0x8A`) | Yes | `AppleClamshellState=1`; MagAlpha `ma781` lid angle reads `359°` closed (wraps mod 360° → normalize `>350 ? a-360 : a`). | **Mode gate** | **Mode gate** | **GO** |
| **Trackpad Raw Multitouch** (`MultitouchSupport.framework`) | Yes (`dlopen`, 0 TCC) | Resolves cleanly on arm64 macOS 26.6.2; detects resting palm/finger (which does *not* reset macOS idle timer). `0` frames in clamshell. | **Tier-1 Primary** | N/A (closed) | **GO (Laptop mode)** |
| **SPU Accelerometer** (`0xFF00/3`, Bosch BMI286, M2–M4+) | Yes | 22B HID report (`int32_le` Q16.16 in g). Desk noise floor = **1.34 mg** RMS; 1.5s burst CPU = **2.7 ms** (0.18% of 1 core). **CRITICAL GOTCHA:** `IOHIDDeviceClose` & `ReportingState=0` do *not* stop SPU streaming — must explicitly write **`ReportInterval=0`** or it leaks 50–100 Hz forever! | **Tier-1 Burst** (catches lap sway/breathing/desk touch) | Weak (closed Mac sits untouched on desk) | **GO (Laptop mode)** |
| **SPU Gyroscope** (`0xFF00/9`, Bosch BMI286) | Yes | Coarse `0.061 deg/s` LSB, `0.130 deg/s` RMS floor; adds nothing over accel. | Redundant | No | **NO-GO** |
| **Ambient Light Sensor** (`AppleSPUVD6286` `CurrentLux`) | Yes | Already polled by `WindowServer` at 2.6 Hz (zero extra power). `CurrentLux = 0` in clamshell. Too noisy standalone for still readers (clouds/screen brightness). | Context cue only (e.g., dark-room detection) | N/A (`0 lux`) | **Context only** |
| **Bluetooth / BLE RSSI** | **No** (BT TCC required) | `MX Master 3` exposes no RSSI; passive Continuity BLE RSSI for iPhone was frozen between beacons and swung **11 dB** (`-54` to `-65 dBm`) while stationary. Fails if phone stays on desk; cannot detect gaze. | Unreliable | Unreliable | **NO-GO** |
| **Ultrasonic Sonar** (18–20 kHz Speaker + Mic) | **No** (Mic TCC + orange dot) | Clamshell **physically disconnects** built-in mic; `Logitech C925e` caps at **32 kHz (16 kHz Nyquist)** — physically cannot sample 18–22 kHz; conflicts with AirPods/Scarlett Solo; forces permanent orange mic privacy dot. | Bad UX / breaks with AirPods | Physically impossible | **HARD NO-GO** |
| **Wi-Fi CSI** | N/A | Locked down in Apple Silicon Wi-Fi drivers; requires external ESP32 hardware. | Infeasible | Infeasible | **HARD NO-GO** |
| **macOS PrivateFrameworks** (`AttentionAwareness`, `Proximity`, `WirelessProximity`, `SensorAccess`) | **No** | Verified read-only: `AttentionAwareness` returns `supportedEvents = 0x0` (entitlement-gated + camera-backed anyway); `Proximity` (`PRRangingDevice.isSupported = 0`, no UWB on M4 Pro MBP); `WirelessProximity` (`supportsRanging = 0`); `SensorAccess` is iOS indicator policy only. | Unavailable | Unavailable | **HARD NO-GO** |

### B. Honest Answer: Can We Avoid the Camera?

**No — not if you want reliable "I'm sitting still and looking at the screen" detection.**

- **When your MacBook is open on your lap or your hand rests on the trackpad**, Tier-1 non-camera sensors (`MultitouchSupport` resting touch + 1.5s SPU Accelerometer lap/desk sway) can confirm presence with **zero camera usage and zero LEDs**.
- **When you are sitting motionless reading at a desk — and especially in clamshell mode with your Dell 4K monitor — there is NO non-camera sensor on an M2–M4 Mac that can distinguish "you calmly reading" from "you walked out of the room."**
- The **only** sensor on the machine that can actually verify both **attention/gaze ("looking at the screen")** and optionally **identity ("detect *me*")** is an **idle-gated, single-frame camera snapshot** processed locally on the **Apple Neural Engine (ANE)**.

### C. Why Idle-Gated Single-Frame Camera Is Neither Battery-Costly Nor Creepy

1. **Zero Streaming — Off >99.5% of the Time**:
   - While you are typing, scrolling, or moving the mouse, Perceptor is completely asleep (**0.0% CPU, 0 wakeups, camera OFF**).
   - It wakes up **only** 15 seconds before macOS would dim the display (e.g., at `t = 165s` on your 3-minute `displaysleep`).
   - If Tier-1 sensors (open laptop trackpad touch or IMU lap movement) already confirm presence, the camera is **never touched**.
   - Only when motionless right before sleep does it open the camera for **~400–600 ms** (just long enough for auto-exposure to settle on 1 `640×480` `'420v'` frame), run Vision on the ANE (**5.1 ms** warm / **85–105 ms** cold), immediately call `stopRunning()`, and zero the pixel buffer in RAM.

2. **Measured Battery & Memory Cost**:
   - **Apple Vision ANE Latency (measured on this M4 Pro, `640×480` `'420v'`)**:
     - `VNDetectFaceRectanglesRequest` (Rev 3, gives `yaw`, `pitch`, `roll`, `boundingBox`, `confidence`) + `VNDetectFaceLandmarksRequest` (76 pts incl. eyes/pupils): **5.14 ms** warm (`85.9 ms` cold).
     - Adding `VNGenerateImageFeaturePrintRequest` (Rev 2, 768-dim local owner embedding on face crop): **8.04 ms** warm (`105.2 ms` cold).
   - **Energy Math**: 30 minutes of completely motionless hands-free reading = ~12–15 single-frame bursts × 0.5 s × ~1.5 W = **~10 Joules = 0.0028 Wh** = **~0.003% of a MacBook Pro battery** (< 0.05% over an entire 8-hour day).
   - **Memory Isolation**: Because Apple's Vision framework retains ~21–25 MB `phys_footprint` in-process after first use, isolating camera + Vision inside a **short-lived helper subprocess/XPC** keeps the persistent `perceptor` daemon at **~2–4 MB RAM** and **0.0% CPU**!
   - **Privacy & Transparency**:
     - Zero network code / zero sockets — provably 100% local.
     - Zero images ever encoded or written to disk; pixel buffer is zeroed in RAM immediately after inference.
     - The hardware green camera LED flashes briefly (~0.5s) *only* right when your screen would have dimmed — acting as a physical proof that the camera is never silently streaming.

---

## 3. Verified macOS System & Camera Architecture Details

### Exact Display Dimming & Sleep Timing (Measured Across 13 Cycles on This Mac)
- **Reading `displaysleep` without spawning `pmset`**: `IOPMCopyActivePMPreferences()` (exported in `IOKit.framework`, works non-root) returns the exact merged AC & Battery dictionaries matching `pmset -g custom`, paired with `IOPSCopyPowerSourcesInfo()` + `IOPSGetProvidingPowerSourceType()` for live AC vs. Battery state.
- **Exact Dim-to-Sleep Timeline**:
  - At `t = displaysleep × 60` (`180.0s`), `powerd` expires `UserIsActive` and `WindowServer` broadcasts `Will Dim` (`T: 10.00s`).
  - Exactly `10.0–10.7s` later (`190s`), `WindowServer` turns the display off (`Will Sleep`).
- **Lead-Time Trigger**: Wake and check at **`t = displaysleep × 60 - 15s`** (clamped to `min(15s, timeout * 0.25)` for 1-minute timers) — catching the user **before the screen ever visibly dims**.
- **Clean Keep-Awake Mechanism**: Call `IOPMAssertionDeclareUserActivity` when presence/attention is confirmed. This cleanly resets macOS's native `UserIsActive` countdown without holding a persistent assertion that could leak if the daemon stops.
- **Smart Dormancy**: Check `IOPMCopyAssertionsStatus` (`PreventUserIdleDisplaySleep > 0`) and `CGSessionCopyCurrentDictionary` (`CGSSessionScreenIsLocked`, `kCGSSessionOnConsoleKey`) so Perceptor never runs during video playback, calls, caffeinate, or lock screen.

### Deterministic Camera Routing (Clamshell + Laptop + Continuity Camera Safe)
Empirical probing caught a major macOS 26 gotcha: `AVCaptureDevice.DiscoverySession(deviceTypes: [.continuityCamera])` returns **0 devices** — `iPhone Continuity Camera` actually registers under `.external` with `transportType == 'othr'`, and `iPhone Desk View` even reports `isContinuityCamera == false`!

**Deterministic Selection Rule:**
1. Query `[.builtInWideAngleCamera, .external]` (excludes `.deskViewCamera`).
2. **Hard filter**: `isConnected && !isSuspended && !isContinuityCamera` AND physical `transportType` whitelist (`'bltn'` for built-in; `'usb '`, `'thun'`, `'pci '`, `'hdmi'`, `'dprt'` for wired external — **strictly reject `'othr'`** so Continuity Camera and virtual cameras like OBS are never touched). Also skip if `isInUseByAnotherApplication == true`.
3. **Mode routing**:
   - **Lid open** (`AppleClamshellState == false` and built-in display online): prefer built-in FaceTime camera (`'bltn'`), fallback to wired external.
   - **Clamshell** (`AppleClamshellState == true` or built-in camera `isSuspended == true`): pick wired external USB webcam (e.g., `Logitech Webcam C925e`).
   - **No eligible physical camera**: return `nil` (never call `AVCaptureDevice.default(for: .video)`).
4. Capture natively at **`640×480` `'420v'`** (supported natively by both MacBook Pro Camera and Logitech C925e — zero pixel conversion).

---

## 4. End-to-End Decision Pipeline

```
[Daemon sleeps on single DispatchSourceTimer until HIDIdleTime >= displaysleep - 15s]
   (~2–4 MB RAM, 0.0% CPU, zero wakeups while typing/mousing)
                                │
                                ▼
          ┌──────────────────────────────────────────┐
          │ Stage 0: Zero-Cost Pre-Checks (<0.2 ms)  │
          │ • Screen locked / off-console? → Sleep   │
          │ • Display already asleep? → Sleep        │
          │ • PreventUserIdleDisplaySleep > 0? → Skip│
          └────────────────────┬─────────────────────┘
                               ▼
          ┌──────────────────────────────────────────┐
          │ Stage 1: Non-Camera Sensors (Laptop Mode)│
          │ (Skipped immediately in Clamshell mode)  │
          │ • Multitouch: resting palm/finger?       │──▶ YES: Extend Awake
          │ • SPU Accel (1.5s burst, then            │         (NO camera!)
          │   ReportInterval=0!): RMS > desk floor?  │
          └────────────────────┬─────────────────────┘
                               │ (Inconclusive: motionless on desk or Clamshell)
                               ▼
          ┌──────────────────────────────────────────┐
          │ Stage 2: Short-Lived Vision Helper       │
          │ (~400–600 ms camera + ~5–105 ms ANE)     │
          │ • Deterministic physical camera select   │
          │ • Skip if camera already in use          │
          │ • Wait for AE convergence, grab 1 frame  │
          │   (640×480 420v), immediately STOP cam   │
          │ • Vision FaceRectangles (Rev 3):         │
          │   - Face size ≥ proximity threshold      │
          │   - |yaw| ≤ 30°, |pitch| ≤ 25° (looking) │
          │ • Optional: Owner FeaturePrint match     │
          │ • Zero pixel buffer in RAM & exit helper │
          └────────────────────┬─────────────────────┘
                               │
                 ┌─────────────┴─────────────┐
                 ▼                           ▼
          Attending = YES             Attending = NO
      IOPMAssertionDeclare         Do nothing → macOS
         UserActivity              dims at T+15s and
      (re-check in ~60–90s)        locks at T+25s
```

---

## 5. Phased Implementation Plan

### Architecture & Packaging
- **Pure Swift (`arm64` native binary, SwiftPM, zero third-party dependencies)** targeting macOS 14+ on Apple Silicon (M2–M4+).
- **Two-binary architecture for minimal RSS**:
  1. `perceptord` (~2–4 MB idle RAM, 0.0% CPU): scheduler, power/idle monitor, clamshell/lid/multitouch/SPU Tier-1 sensor engine, and `IOPMAssertionDeclareUserActivity` controller.
  2. `perceptor-vision` (ephemeral helper invoked only on Stage 2 misses, exits immediately): AVFoundation single-frame capture + Apple Vision ANE pose/gaze + optional Keychain owner FeaturePrint matching.
- **`perceptor` CLI & optional Menu Bar utility**:
  - `perceptor doctor` — live hardware diagnostic showing detected displays, clamshell state, SPU sensors, eligible cameras, and current `displaysleep` timer.
  - `perceptor run` / `perceptor install` / `perceptor uninstall` — manages user `LaunchAgent` (`~/Library/LaunchAgents/com.perceptor.agent.plist`), no root required.
  - `perceptor enroll` (optional) — captures 3–5 local face crops in RAM, stores only the 768-dim Vision FeaturePrint vectors in macOS Keychain (never saves photos) for "detect *me* only" mode.
  - Configurable modes: `--mode smart` (default: Tier-1 sensors → Vision fallback), `--mode sensors-only` (zero camera, laptop-only), `--owner-only` (require enrolled owner match).

### Build Milestones
1. **Phase 1 — Core Daemon & Power Scheduler (`perceptord`)**:
   - `PowerMonitor`: `IOPMCopyActivePMPreferences`, AC/Battery source, `IOPMCopyAssertionsStatus`, `CGSessionCopyCurrentDictionary`, `IOHIDSystem` `HIDIdleTime`, `IOPMAssertionDeclareUserActivity`.
   - Adaptive `DispatchSourceTimer` loop with display wake/sleep notifications (`NSWorkspace`) so it never polls needlessly.
2. **Phase 2 — Tier-1 Non-Camera Sensors (`M2–M4` SPU + Multitouch)**:
   - `ClamshellLidMonitor`: `AppleClamshellState` + wrap-normalized MagAlpha lid angle.
   - `MultitouchMonitor`: `dlopen` wrapper for `MultitouchSupport.framework` resting-touch check.
   - `SPUAccelBurstSampler`: 1.5s burst at 100 Hz with ironclad **`ReportInterval=0`** teardown (normal exit + `SIGINT`/`SIGTERM` + startup reset).
3. **Phase 3 — Ephemeral Vision Helper (`perceptor-vision`)**:
   - Deterministic physical camera selector (clamshell vs. open, zero Continuity Camera).
   - Auto-exposure convergence detector (drops dark initial frames, captures first properly exposed `640×480` `'420v'` frame, immediately stops camera).
   - Vision Rev 3 face detection + head pose cone (`yaw`/`pitch`/`roll` + proximity bounding-box gate) + optional Keychain FeaturePrint owner matcher + explicit buffer zeroing.
4. **Phase 4 — Verification, CLI, LaunchAgent & Power Profiling**:
   - `perceptor doctor`, `perceptor enroll`, `perceptor install`/`uninstall`, optional lightweight menu bar status app.
   - Empirical verification of idle RSS (< 5 MB), idle CPU (~0.0%), SPU clean reset (`0.0 Hz` after burst), and live clamshell + laptop reading tests.
