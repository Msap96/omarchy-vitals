// Pure parsing and math for the vitals widget. Everything here is Qt-free so
// it can be unit tested under node. The QML owns timers, processes, and
// theme colors; this file turns raw /proc and /sys text into plain objects
// and numbers.

// ---- snapshot parsing --------------------------------------------------

// The collector script prints sections separated by "@@NAME" marker lines.
function splitSections(raw) {
  var out = {}
  var current = null
  var lines = String(raw || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var line = lines[i]
    if (line.indexOf("@@") === 0) {
      current = line.slice(2).trim()
      out[current] = []
    } else if (current !== null && line !== "") {
      out[current].push(line)
    }
  }
  return out
}

function parseSnapshot(raw) {
  var s = splitSections(raw)
  return {
    cpu: parseCpu(s["CPU"] || []),
    mem: parseMem(s["MEM"] || []),
    temps: parseTemps(s["TEMP"] || []),
    net: parseNet(s["NET"] || []),
    disks: parseDisks(s["DISK"] || []),
    bat: parseBattery(s["BAT"] || []),
    gpus: parseGpu(s["GPU"] || []),
    psi: parsePsi(s["PSI"] || []),
    load: parseLoad(s["LOAD"] || []),
    time: parseUptime(s["TIME"] || [])
  }
}

// Collector emits "cardN|busy%" per GPU that supports the busy counter;
// older silicon reports nothing and the list stays empty.
function parseGpu(lines) {
  var out = []
  for (var i = 0; i < lines.length; i++) {
    var parts = lines[i].split("|")
    if (parts.length < 2) continue
    var busy = parseInt(parts[1], 10)
    if (!isFinite(busy)) continue
    out.push({ name: parts[0], busy: Math.max(0, Math.min(100, busy)) })
  }
  return out
}

function gpuBusy(gpus) {
  var max = null
  for (var i = 0; i < gpus.length; i++)
    if (max === null || gpus[i].busy > max) max = gpus[i].busy
  return max
}

// /proc/pressure lines: "cpu|some avg10=1.23 avg60=... total=...". avg10
// is the share of the last 10s that at least one task spent stalled
// waiting for that resource — the kernel's own "is this machine
// struggling" verdict.
function parsePsi(lines) {
  var out = null
  for (var i = 0; i < lines.length; i++) {
    var m = lines[i].match(/^(\w+)\|some avg10=([\d.]+)/)
    if (!m) continue
    if (!out) out = {}
    out[m[1]] = parseFloat(m[2])
  }
  return out
}

// /proc/stat "cpu" lines: user nice system idle iowait irq softirq steal.
// idle time counts idle + iowait; total is the sum of all eight fields.
function parseCpu(lines) {
  var total = null
  var cores = []
  for (var i = 0; i < lines.length; i++) {
    var parts = lines[i].trim().split(/\s+/)
    if (!parts[0] || parts[0].indexOf("cpu") !== 0) continue
    var sum = 0
    for (var f = 1; f <= 8 && f < parts.length; f++) {
      var n = parseInt(parts[f], 10)
      if (isFinite(n)) sum += n
    }
    var idle = (parseInt(parts[4], 10) || 0) + (parseInt(parts[5], 10) || 0)
    var entry = { idle: idle, total: sum }
    if (parts[0] === "cpu") total = entry
    else cores.push(entry)
  }
  return { total: total, cores: cores }
}

// Usage percentages from two /proc/stat samples. Returns null until a
// second sample exists; a core count mismatch (CPU hotplug) falls back to
// the shorter list.
function cpuUsage(prev, cur) {
  if (!prev || !cur || !prev.total || !cur.total) return null
  function pct(a, b) {
    var dTotal = b.total - a.total
    var dIdle = b.idle - a.idle
    if (dTotal <= 0) return 0
    return Math.max(0, Math.min(100, Math.round(100 * (dTotal - dIdle) / dTotal)))
  }
  var cores = []
  var count = Math.min(prev.cores.length, cur.cores.length)
  for (var i = 0; i < count; i++) cores.push(pct(prev.cores[i], cur.cores[i]))
  return { total: pct(prev.total, cur.total), cores: cores }
}

// /proc/meminfo lines: "MemTotal:  32827544 kB" -> bytes.
function parseMem(lines) {
  var out = {}
  for (var i = 0; i < lines.length; i++) {
    var m = lines[i].match(/^(\w+):\s+(\d+)/)
    if (m) out[m[1]] = parseInt(m[2], 10) * 1024
  }
  return out
}

// "Used" follows the free(1) convention: total minus available, so page
// cache the kernel would drop under pressure doesn't read as pressure.
function memBreakdown(mem) {
  var total = mem.MemTotal || 0
  if (total <= 0) return null
  var available = mem.MemAvailable || 0
  var used = Math.max(0, total - available)
  var cached = (mem.Cached || 0) + (mem.SReclaimable || 0)
  var buffers = mem.Buffers || 0
  var free = mem.MemFree || 0
  var swapTotal = mem.SwapTotal || 0
  var swapUsed = Math.max(0, swapTotal - (mem.SwapFree || 0))
  return {
    total: total,
    used: used,
    cached: cached,
    buffers: buffers,
    free: free,
    swapTotal: swapTotal,
    swapUsed: swapUsed,
    pct: Math.round(100 * used / total)
  }
}

// Collector emits "chip|label|millidegrees|device" per sensor; device is
// the hwmon directory name, which tells two chips with the same name apart
// (a dual-GPU machine has two "amdgpu" entries).
function parseTemps(lines) {
  var out = []
  for (var i = 0; i < lines.length; i++) {
    var parts = lines[i].split("|")
    if (parts.length < 3) continue
    var c = parseInt(parts[2], 10) / 1000
    if (!isFinite(c) || c < -50 || c > 200) continue
    out.push({ chip: parts[0], label: parts[1], c: c, dev: parts[3] || parts[0] })
  }
  return out
}

// Preferred CPU temperature: the package sensor when the chip reports one,
// otherwise the hottest core, otherwise AMD's Tctl/Tdie.
function cpuTemp(temps) {
  var pick = null
  for (var i = 0; i < temps.length; i++) {
    var t = temps[i]
    if (t.chip === "coretemp" && /^Package/.test(t.label)) return t.c
    if ((t.chip === "k10temp" || t.chip === "zenpower") && /^(Tctl|Tdie)/.test(t.label)) return t.c
  }
  for (var j = 0; j < temps.length; j++) {
    var s = temps[j]
    if (s.chip === "coretemp" || s.chip === "k10temp" || s.chip === "zenpower")
      if (pick === null || s.c > pick) pick = s.c
  }
  return pick
}

// Hottest GPU edge/junction sensor across amdgpu/nouveau/nvidia chips.
function gpuTemp(temps) {
  var pick = null
  for (var i = 0; i < temps.length; i++) {
    var t = temps[i]
    if (t.chip === "amdgpu" || t.chip === "nouveau" || t.chip.indexOf("nvidia") === 0)
      if (pick === null || t.c > pick) pick = t.c
  }
  return pick
}

// One row per physical device instead of one per sensor: the CPU chip
// collapses to its package (or hottest core), each GPU to its hottest
// sensor, anything else (nvme, wifi) to its hottest reading. Grouping is
// by hwmon device, so a dual-GPU machine gets "GPU 1" and "GPU 2" rows.
function condenseTemps(temps) {
  var groups = []
  var byDev = {}
  for (var i = 0; i < temps.length; i++) {
    var t = temps[i]
    var cur = byDev[t.dev]
    if (!cur) {
      cur = { chip: t.chip, items: [] }
      byDev[t.dev] = cur
      groups.push(cur)
    }
    cur.items.push(t)
  }

  var rows = []
  for (var g = 0; g < groups.length; g++) {
    var group = groups[g]
    var isCpu = group.chip === "coretemp" || group.chip === "k10temp" || group.chip === "zenpower"
    var isGpu = group.chip === "amdgpu" || group.chip === "nouveau" || group.chip.indexOf("nvidia") === 0
    var value = null
    if (isCpu) {
      for (var p = 0; p < group.items.length; p++)
        if (/^(Package|Tctl|Tdie)/.test(group.items[p].label)) { value = group.items[p].c; break }
    }
    if (value === null)
      for (var m = 0; m < group.items.length; m++)
        if (value === null || group.items[m].c > value) value = group.items[m].c
    if (value === null) continue
    rows.push({ label: isCpu ? "CPU" : (isGpu ? "GPU" : group.chip), c: value })
  }

  var counts = {}
  for (var c = 0; c < rows.length; c++)
    counts[rows[c].label] = (counts[rows[c].label] || 0) + 1
  var seen = {}
  for (var r = 0; r < rows.length; r++) {
    var label = rows[r].label
    if (counts[label] > 1) {
      seen[label] = (seen[label] || 0) + 1
      rows[r].label = label + " " + seen[label]
    }
  }
  return rows
}

// The number worth coloring the bar by: whichever of CPU/GPU runs hotter.
function hottestTemp(temps) {
  var cpu = cpuTemp(temps)
  var gpu = gpuTemp(temps)
  if (cpu === null) return gpu
  if (gpu === null) return cpu
  return Math.max(cpu, gpu)
}

// /proc/net/dev after its two header lines: "iface: rx_bytes ... tx_bytes ..."
// rx bytes is field 1 after the colon, tx bytes is field 9.
function parseNet(lines) {
  var out = {}
  for (var i = 0; i < lines.length; i++) {
    var m = lines[i].match(/^\s*([^:\s]+):\s*(.*)$/)
    if (!m) continue
    var fields = m[2].trim().split(/\s+/)
    if (fields.length < 9) continue
    out[m[1]] = {
      rx: parseInt(fields[0], 10) || 0,
      tx: parseInt(fields[8], 10) || 0
    }
  }
  return out
}

function netTotals(net) {
  var rx = 0, tx = 0
  for (var name in net) {
    if (name === "lo") continue
    rx += net[name].rx
    tx += net[name].tx
  }
  return { rx: rx, tx: tx }
}

// Bytes/second between two snapshots. Counter resets (interface bounce)
// clamp to zero rather than producing a huge negative spike.
function netRates(prevNet, curNet, dt) {
  if (!prevNet || !curNet || !isFinite(dt) || dt <= 0) return null
  var a = netTotals(prevNet)
  var b = netTotals(curNet)
  return {
    rx: Math.max(0, (b.rx - a.rx) / dt),
    tx: Math.max(0, (b.tx - a.tx) / dt)
  }
}

// Per-interface rates for the panel, skipping lo and interfaces that moved
// no bytes since the last sample and hold none overall (never-used NICs).
function netPerInterface(prevNet, curNet, dt) {
  if (!prevNet || !curNet || !isFinite(dt) || dt <= 0) return []
  var out = []
  for (var name in curNet) {
    if (name === "lo" || !prevNet[name]) continue
    var cur = curNet[name]
    if (cur.rx + cur.tx === 0) continue
    out.push({
      name: name,
      rx: Math.max(0, (cur.rx - prevNet[name].rx) / dt),
      tx: Math.max(0, (cur.tx - prevNet[name].tx) / dt)
    })
  }
  out.sort(function(a, b) { return (b.rx + b.tx) - (a.rx + a.tx) })
  return out
}

// df output lines: "target size used" in bytes. Bind-mounted subvolumes of
// one filesystem (btrfs /, /home, /var/log ...) report identical size/used;
// keep only the shortest mount point of each identical pair.
function parseDisks(lines) {
  var seen = {}
  var out = []
  for (var i = 0; i < lines.length; i++) {
    var parts = lines[i].trim().split(/\s+/)
    if (parts.length < 3) continue
    var size = parseInt(parts[1], 10)
    var used = parseInt(parts[2], 10)
    if (!isFinite(size) || size <= 0) continue
    var key = size + ":" + used
    var entry = { target: parts[0], size: size, used: used, pct: Math.round(100 * used / size) }
    if (seen[key] !== undefined) {
      if (entry.target.length < out[seen[key]].target.length) out[seen[key]] = entry
      continue
    }
    seen[key] = out.length
    out.push(entry)
  }
  out.sort(function(a, b) { return b.size - a.size })
  return out
}

function rootDisk(disks) {
  for (var i = 0; i < disks.length; i++)
    if (disks[i].target === "/") return disks[i]
  return disks.length > 0 ? disks[0] : null
}

// Collector emits "key|value" lines for the first BAT* supply, nothing on
// desktops. power_now/energy_* are in micro-units.
function parseBattery(lines) {
  var raw = {}
  for (var i = 0; i < lines.length; i++) {
    var idx = lines[i].indexOf("|")
    if (idx > 0) raw[lines[i].slice(0, idx)] = lines[i].slice(idx + 1)
  }
  var capacity = parseInt(raw.capacity, 10)
  if (!isFinite(capacity)) return null
  var powerNow = parseInt(raw.power_now, 10)
  var full = parseInt(raw.energy_full, 10)
  var design = parseInt(raw.energy_full_design, 10)
  return {
    capacity: Math.max(0, Math.min(100, capacity)),
    status: String(raw.status || "").trim(),
    watts: isFinite(powerNow) ? powerNow / 1e6 : null,
    health: isFinite(full) && isFinite(design) && design > 0
      ? Math.round(100 * full / design) : null
  }
}

function parseLoad(lines) {
  var parts = String(lines[0] || "").trim().split(/\s+/)
  var one = parseFloat(parts[0])
  return isFinite(one) ? one : null
}

function parseUptime(lines) {
  var up = parseFloat(String(lines[0] || "").trim().split(/\s+/)[0])
  return isFinite(up) ? up : 0
}

// ps output lines after the header: "pid comm pcpu pmem". comm may contain
// spaces only when the kernel thread name does; take the middle greedily.
function parseTop(raw, max) {
  var lines = String(raw || "").split("\n")
  var out = []
  var cap = max || 8
  for (var i = 1; i < lines.length && out.length < cap; i++) {
    var m = lines[i].match(/^\s*(\d+)\s+(.+?)\s+([\d.]+)\s+([\d.]+)\s*$/)
    if (!m) continue
    out.push({
      pid: parseInt(m[1], 10),
      comm: m[2],
      cpu: parseFloat(m[3]),
      mem: parseFloat(m[4])
    })
  }
  return out
}

// ---- severity and formatting -------------------------------------------

// 0 = fine, 1 = worth a glance (yellow), 2 = problem (red).
function severity(value, warn, crit) {
  if (value === null || value === undefined || !isFinite(value)) return 0
  if (value >= crit) return 2
  if (value >= warn) return 1
  return 0
}

function cpuSeverity(pct) { return severity(pct, 70, 90) }
function gpuSeverity(pct) { return severity(pct, 80, 95) }
function psiSeverity(pct) { return severity(pct, 25, 60) }
function memSeverity(pct) { return severity(pct, 75, 90) }
function tempSeverity(c) { return severity(c, 70, 85) }
function diskSeverity(pct) { return severity(pct, 80, 92) }

// Discharging batteries alarm as they empty; anything on a charger is fine.
function batterySeverity(bat) {
  if (!bat || bat.status !== "Discharging") return 0
  return severity(100 - bat.capacity, 80, 90)
}

var UNITS = ["B", "K", "M", "G", "T", "P"]

function formatBytes(bytes) {
  var n = Number(bytes)
  if (!isFinite(n) || n < 0) return "--"
  var unit = 0
  while (n >= 1024 && unit < UNITS.length - 1) { n /= 1024; unit++ }
  var digits = n >= 100 || unit === 0 ? 0 : 1
  return n.toFixed(digits) + UNITS[unit]
}

// Compact bytes/second for the bar face: "1.2M", "340K", "0".
function formatRate(bps) {
  var n = Number(bps)
  if (!isFinite(n) || n < 0) return "--"
  if (n < 1024) return "0K"
  return formatBytes(n)
}

// Pressure values live mostly in the 0-30 range where tenths matter:
// "0.4%" is a real signal that "0%" would erase. Whole percents above 10.
function formatPsi(value) {
  var n = Number(value)
  if (!isFinite(n) || n < 0) return "--"
  if (n >= 10) return Math.round(n) + "%"
  if (n > 0) return n.toFixed(1) + "%"
  return "0%"
}

function formatUptime(seconds) {
  var s = Math.max(0, Math.floor(Number(seconds) || 0))
  var d = Math.floor(s / 86400)
  var h = Math.floor((s % 86400) / 3600)
  var m = Math.floor((s % 3600) / 60)
  if (d > 0) return d + "d " + h + "h"
  if (h > 0) return h + "h " + m + "m"
  return m + "m"
}

// Fixed-capacity history: append and drop the oldest, returning a new array
// so QML property bindings notice the change.
function pushHistory(arr, value, cap) {
  var out = (arr || []).slice()
  out.push(value)
  while (out.length > cap) out.shift()
  return out
}

if (typeof module !== "undefined") {
  module.exports = {
    splitSections: splitSections,
    parseSnapshot: parseSnapshot,
    parseCpu: parseCpu,
    cpuUsage: cpuUsage,
    parseMem: parseMem,
    memBreakdown: memBreakdown,
    parseTemps: parseTemps,
    condenseTemps: condenseTemps,
    cpuTemp: cpuTemp,
    gpuTemp: gpuTemp,
    hottestTemp: hottestTemp,
    parseNet: parseNet,
    netTotals: netTotals,
    netRates: netRates,
    netPerInterface: netPerInterface,
    parseDisks: parseDisks,
    rootDisk: rootDisk,
    parseBattery: parseBattery,
    parseGpu: parseGpu,
    gpuBusy: gpuBusy,
    parsePsi: parsePsi,
    gpuSeverity: gpuSeverity,
    psiSeverity: psiSeverity,
    parseLoad: parseLoad,
    parseUptime: parseUptime,
    parseTop: parseTop,
    severity: severity,
    cpuSeverity: cpuSeverity,
    memSeverity: memSeverity,
    tempSeverity: tempSeverity,
    diskSeverity: diskSeverity,
    batterySeverity: batterySeverity,
    formatBytes: formatBytes,
    formatRate: formatRate,
    formatPsi: formatPsi,
    formatUptime: formatUptime,
    pushHistory: pushHistory
  }
}
