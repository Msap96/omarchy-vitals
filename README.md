# mss.vitals

System vitals for the Omarchy bar: a compact live readout plus a detailed
dashboard popup. No daemons — everything runs inside `omarchy-shell` and
reads `/proc` and `/sys` directly.

![The pulse in the bar](screenshots/bar-pulse.png)

![Dashboard](screenshots/dashboard.png)
![Dashboard under load](screenshots/dashboard-critical.png)

## Install

```bash
omarchy plugin add https://github.com/Msap96/omarchy-vitals --enable
```

Or manually: clone/unzip into `~/.config/omarchy/plugins/mss.vitals/`
(the folder name must match the plugin id), then
`omarchy plugin enable mss.vitals right`. See `INSTALL.md`.

## Bar face

One vital sign: a single EKG pulse glyph, nothing else.

- **Rhythm** — the glyph beats with CPU load: a slow ~2.2s breath when
  idle, racing at ~0.6s when the CPU is pegged.
- **Color** — theme foreground while every metric is healthy; the
  foreground/urgent blend when any metric crosses its warning threshold;
  the theme urgent color when one goes critical. Watched thresholds:
  temperature (70°/85°), CPU (70/90%), memory (75/90%), root filesystem
  (80/92%), battery (low while discharging; auto-hidden on desktops).

Numbers live in the hover tooltip (full one-line summary) and the popup.
The classic multi-segment readout is available with `barMode: "full"`.

**Left click** opens the dashboard, **right click** opens btop.

## Dashboard

Triage first, depth second:

1. **Status hero** — the beating pulse plus a one-line verdict: "ALL
   SYSTEMS NOMINAL", or "WARNING · CPU 84% · TEMP 78°" naming exactly
   what crossed a threshold, colored to match.
2. **Vitals grid** — six stat tiles (CPU, memory, temp, GPU when the
   driver reports utilization, root disk, net down/up), each with its
   headline number and a mini history sparkline (the disk tile carries a
   fill bar instead).
3. **Pressure** — /proc/pressure stall meters for CPU, memory, and I/O:
   the kernel's own measure of how often tasks waited on each resource
   in the last 10s. Anything visibly filled explains sluggishness.
4. **CPU** — full-width history sparkline plus per-core bars.
5. **Memory** — used / cached / buffers / free composition bar and swap.
6. **Top processes** — each row doubles as a bar chart: the faint fill
   spans the process's CPU share relative to the busiest one listed.
7. **Temperatures** (one severity-colored row + bar per device),
   **disks**, **network** (dual-line history + per-interface), and
   **battery** when present.

`j`/`k` scroll, `Esc` closes, `Tab` switches panels.

## Settings

Configured inline in `~/.config/omarchy/shell.json` (or via the bar's
widget settings UI): `refreshIntervalSec` (default 3) and `showCpu`,
`showMemory`, `showTemp`, `showDisk`, `showNet`, `showBattery` toggles.

## IPC

```bash
omarchy-shell mss.vitals toggle    # open/close the dashboard
omarchy-shell mss.vitals state     # current metrics as JSON
omarchy-shell mss.vitals refresh   # force a poll
```

## Files

- `manifest.json` — plugin manifest and settings schema
- `Panel.qml` — bar face, popup, timers, and processes
- `Model.js` — pure JS parsing of /proc/stat, /proc/meminfo, hwmon,
  /proc/net/dev, df, and /sys battery data (node-testable)
