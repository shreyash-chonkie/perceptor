# Perceptor

Ultra-lightweight, 100% local attention & presence daemon for Apple Silicon Macs (M2–M4+).

Perceptor keeps your Mac's display awake while you are reading or looking at the screen — without disabling display sleep, draining battery, or streaming data anywhere.

## Core Principles

- **100% Local**: Zero network calls, zero telemetry, zero frames written to disk.
- **Idle-Gated (~0% Overhead)**: Completely asleep while you are typing or moving the mouse. Only wakes up seconds before macOS would dim/sleep the display.
- **Sensor Cascade**: Uses zero-LED hardware sensors first (SPU IMU, lid angle, trackpad touch, power/display context) and only falls back to a sub-second on-demand single-frame Vision check when you are sitting completely still.
- **Clamshell & Laptop Aware**: Works seamlessly whether your MacBook is open on your lap/desk or closed in clamshell mode with an external monitor and webcam.

See [`docs/PLAN.md`](docs/PLAN.md) for the complete hardware research findings, sensor trade-off analysis, power math, and implementation roadmap.
