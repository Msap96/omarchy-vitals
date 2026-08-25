import QtQuick
import QtQuick.Controls
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

// System vitals bar widget + dashboard popup.
//
// Bar face: a single EKG pulse glyph — the vital sign. It beats with CPU
// load and takes the warning/critical color of the worst metric. Numbers
// live in the tooltip and the dashboard. Left click toggles the dashboard,
// right click opens btop. barMode "full" restores the classic
// multi-segment readout.
//
// Dashboard: triage first, depth second. A status hero says whether
// anything is wrong; a tile grid gives every headline number with its
// recent history; pressure-stall bars give the kernel's own struggle
// verdict; then CPU, memory, processes, temperatures, disks, network,
// and battery in priority order.
Panel {
  id: root
  moduleName: "mss.vitals"
  ipcTarget: "mss.vitals"
  manageIpc: false

  // ---- state -----------------------------------------------------------

  property var prevSnap: null
  property var cpu: null          // { total: pct, cores: [pct] }
  property var mem: null          // Model.memBreakdown result
  property var temps: []
  property var rates: null        // { rx, tx } bytes/sec
  property var ifaceRates: []
  property var disks: []
  property var bat: null
  property var gpus: []
  property var psi: null
  property var loadOne: null
  property real uptimeSecs: 0
  property var topProcs: []
  property var cpuHistory: []
  property var memHistory: []
  property var tempHistory: []
  property var gpuHistory: []
  property var rxHistory: []
  property var txHistory: []
  property var psiCpuHistory: []
  property var psiMemHistory: []
  property var psiIoHistory: []

  // Panel (unlike BarWidget) doesn't lift bar orientation off the host.
  readonly property bool vertical: bar ? bar.vertical : false

  readonly property int historyCap: 90
  readonly property int refreshIntervalSec: intSetting("refreshIntervalSec", 3, 1, 60)

  readonly property color fg: bar ? bar.foreground : Color.foreground
  readonly property color dim: Qt.darker(fg, 1.45)
  readonly property color critColor: bar ? bar.urgent : Color.urgent
  readonly property color warnColor: mixColors(fg, critColor, 0.6)
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  function intSetting(name, fallback, min, max) {
    var n = parseInt(String(setting(name, fallback)), 10)
    if (!isFinite(n)) n = fallback
    return Math.max(min, Math.min(max, n))
  }

  function mixColors(a, b, t) {
    return Qt.rgba(a.r + (b.r - a.r) * t, a.g + (b.g - a.g) * t, a.b + (b.b - a.b) * t, 1)
  }

  function sevColor(sev) {
    return sev >= 2 ? critColor : (sev === 1 ? warnColor : fg)
  }

  function faint(alpha) {
    return Qt.rgba(fg.r, fg.g, fg.b, alpha)
  }

  function batteryIcon(b) {
    if (!b) return "󰁹"
    if (b.status === "Charging") return "󰂄"
    var icons = ["󰁺", "󰁻", "󰁼", "󰁽", "󰁾", "󰁿", "󰂀", "󰂁", "󰂂", "󰁹"]
    return icons[Math.max(0, Math.min(9, Math.floor(b.capacity / 10)))]
  }

  // ---- bar face model ----------------------------------------------------

  // Every metric as a candidate segment, listed in escalation priority:
  // when two metrics alert at the same severity, the earlier one wins
  // (heat damages hardware; the rest degrade gracefully).
  readonly property var candidateSegments: {
    var out = []
    var t = Model.hottestTemp(temps)
    if (t !== null) out.push({ icon: "󰔏", text: Math.round(t) + "°", sev: Model.tempSeverity(t), key: "temp" })
    if (cpu) out.push({ icon: "󰻠", text: cpu.total + "%", sev: Model.cpuSeverity(cpu.total), key: "cpu" })
    var gb = Model.gpuBusy(gpus)
    if (gb !== null) out.push({ icon: "", text: gb + "%", sev: Model.gpuSeverity(gb), key: "gpu" })
    if (mem) out.push({ icon: "󰍛", text: mem.pct + "%", sev: Model.memSeverity(mem.pct), key: "mem" })
    var d = Model.rootDisk(disks)
    if (d) out.push({ icon: "󰋊", text: d.pct + "%", sev: Model.diskSeverity(d.pct), key: "disk" })
    if (bat) out.push({ icon: batteryIcon(bat), text: bat.capacity + "%", sev: Model.batterySeverity(bat), key: "bat" })
    return out
  }

  // "vital" (default): the bar shows only the pulse glyph — no numbers.
  // "full": every enabled metric side by side, the classic readout.
  readonly property bool vitalMode: setting("barMode", "vital") !== "full"

  // Overall health: the worst severity across every metric. This is what
  // colors the pulse and headlines the dashboard.
  readonly property int worstSev: {
    var s = 0
    for (var i = 0; i < candidateSegments.length; i++)
      s = Math.max(s, candidateSegments[i].sev)
    return s
  }

  readonly property var metricNames: ({ temp: "TEMP", cpu: "CPU", gpu: "GPU", mem: "MEM", disk: "DISK", bat: "BATTERY" })

  // The dashboard's one-line verdict: calm when healthy, otherwise the
  // alerting metrics with their values.
  readonly property string statusText: {
    if (worstSev === 0) return "ALL SYSTEMS NOMINAL"
    var parts = [worstSev >= 2 ? "CRITICAL" : "WARNING"]
    for (var i = 0; i < candidateSegments.length; i++) {
      var seg = candidateSegments[i]
      if (seg.sev > 0) parts.push(metricNames[seg.key] + " " + seg.text)
    }
    return parts.join(" · ")
  }

  // nf-md-pulse, the EKG trace. Spelled as a code point because the glyph
  // is invisible in most editors.
  readonly property string pulseGlyph: String.fromCodePoint(0xF0430)

  // Heartbeat period: idle breathes slowly (~2.2s), a pegged CPU races
  // (~0.6s), so the rhythm itself is a load readout. Quantized to 400ms
  // buckets because a running animation only picks up a new duration on
  // restart — coarse buckets keep restarts rare and the beat steady.
  readonly property int pulsePeriodMs: {
    var ms = cpu ? 2200 - 16 * Math.min(100, cpu.total) : 2200
    return Math.max(600, Math.round(ms / 400) * 400)
  }

  onPulsePeriodMsChanged: {
    if (pulseAnim.running) pulseAnim.restart()
    if (heroPulseAnim.running) heroPulseAnim.restart()
  }

  // Segments for full mode only; vital mode renders the pulse instead.
  readonly property var barSegments: {
    var out = []
    var enabled = { cpu: setting("showCpu", true), mem: setting("showMemory", true),
                    temp: setting("showTemp", true), disk: setting("showDisk", false),
                    bat: setting("showBattery", true) }
    for (var i = 0; i < candidateSegments.length; i++)
      if (enabled[candidateSegments[i].key]) out.push(candidateSegments[i])
    if (setting("showNet", true) && rates) {
      out.push({ icon: "󰇚", text: Model.formatRate(rates.rx), sev: 0 })
      out.push({ icon: "󰕒", text: Model.formatRate(rates.tx), sev: 0 })
    }
    return out
  }

  readonly property var tempRows: Model.condenseTemps(temps)

  readonly property real maxTopCpu: {
    var max = 1
    for (var i = 0; i < topProcs.length; i++) max = Math.max(max, topProcs[i].cpu)
    return max
  }

  readonly property string tooltipSummary: {
    var parts = []
    if (cpu) parts.push("CPU " + cpu.total + "%")
    if (mem) parts.push("MEM " + mem.pct + "%")
    var t = Model.hottestTemp(temps)
    if (t !== null) parts.push(Math.round(t) + "°C")
    var d = Model.rootDisk(disks)
    if (d) parts.push("DISK " + d.pct + "%")
    if (rates) parts.push("↓" + Model.formatRate(rates.rx) + " ↑" + Model.formatRate(rates.tx))
    return parts.join(" · ")
  }

  // ---- data collection ---------------------------------------------------

  readonly property string collectScript: [
    'echo @@CPU; grep "^cpu" /proc/stat',
    'echo @@MEM; grep -E "^(MemTotal|MemFree|MemAvailable|Buffers|Cached|SwapTotal|SwapFree|SReclaimable|Shmem):" /proc/meminfo',
    'echo @@TEMP; for h in /sys/class/hwmon/hwmon*; do n=$(cat "$h/name" 2>/dev/null); for t in "$h"/temp*_input; do [ -r "$t" ] || continue; v=$(cat "$t" 2>/dev/null) || continue; l=$(cat "${t%_input}_label" 2>/dev/null); echo "$n|${l:-temp}|$v|${h##*/}"; done; done',
    'echo @@NET; cat /proc/net/dev',
    'echo @@DISK; df -B1 -x tmpfs -x devtmpfs -x efivarfs -x overlay --output=target,size,used 2>/dev/null | tail -n +2',
    'echo @@BAT; for b in /sys/class/power_supply/BAT*; do [ -e "$b/capacity" ] || continue; echo "capacity|$(cat "$b/capacity")"; echo "status|$(cat "$b/status" 2>/dev/null)"; echo "power_now|$(cat "$b/power_now" 2>/dev/null)"; echo "energy_full|$(cat "$b/energy_full" 2>/dev/null)"; echo "energy_full_design|$(cat "$b/energy_full_design" 2>/dev/null)"; break; done',
    'echo @@GPU; for c in /sys/class/drm/card*/device/gpu_busy_percent; do v=$(cat "$c" 2>/dev/null) || continue; n=${c#/sys/class/drm/}; echo "${n%%/*}|$v"; done',
    'echo @@PSI; for k in cpu memory io; do [ -r "/proc/pressure/$k" ] && echo "$k|$(grep ^some /proc/pressure/$k)"; done',
    'echo @@LOAD; cat /proc/loadavg',
    'echo @@TIME; cat /proc/uptime'
  ].join("\n")

  function refresh() {
    if (!collectProc.running) collectProc.running = true
    if (opened && !topProc.running) topProc.running = true
  }

  function applySnapshot(text) {
    var snap = Model.parseSnapshot(text)
    var prev = root.prevSnap
    root.prevSnap = snap
    root.mem = Model.memBreakdown(snap.mem)
    root.temps = snap.temps
    root.disks = snap.disks
    root.bat = snap.bat
    root.gpus = snap.gpus
    root.psi = snap.psi
    root.loadOne = snap.load
    root.uptimeSecs = snap.time

    if (root.mem)
      root.memHistory = Model.pushHistory(root.memHistory, root.mem.pct, root.historyCap)
    var hot = Model.hottestTemp(snap.temps)
    if (hot !== null)
      root.tempHistory = Model.pushHistory(root.tempHistory, hot, root.historyCap)
    var busy = Model.gpuBusy(snap.gpus)
    if (busy !== null)
      root.gpuHistory = Model.pushHistory(root.gpuHistory, busy, root.historyCap)
    if (snap.psi) {
      root.psiCpuHistory = Model.pushHistory(root.psiCpuHistory, snap.psi.cpu || 0, root.historyCap)
      root.psiMemHistory = Model.pushHistory(root.psiMemHistory, snap.psi.memory || 0, root.historyCap)
      root.psiIoHistory = Model.pushHistory(root.psiIoHistory, snap.psi.io || 0, root.historyCap)
    }

    if (!prev) return

    var dt = snap.time - prev.time
    var usage = Model.cpuUsage(prev.cpu, snap.cpu)
    if (usage) {
      root.cpu = usage
      root.cpuHistory = Model.pushHistory(root.cpuHistory, usage.total, root.historyCap)
    }
    var r = Model.netRates(prev.net, snap.net, dt)
    if (r) {
      root.rates = r
      root.rxHistory = Model.pushHistory(root.rxHistory, r.rx, root.historyCap)
      root.txHistory = Model.pushHistory(root.txHistory, r.tx, root.historyCap)
    }
    root.ifaceRates = Model.netPerInterface(prev.net, snap.net, dt)
  }

  function stateIpc() {
    return JSON.stringify({
      cpu: root.cpu,
      mem: root.mem,
      temps: root.temps,
      net: root.rates,
      disks: root.disks,
      battery: root.bat,
      gpus: root.gpus,
      psi: root.psi,
      load: root.loadOne
    })
  }

  Process {
    id: collectProc
    command: ["bash", "-c", root.collectScript]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.applySnapshot(text)
    }
  }

  Process {
    id: topProc
    command: ["bash", "-c", "ps axo pid,comm,pcpu,pmem --sort=-pcpu | head -n 9"]
    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: root.topProcs = Model.parseTop(text, 8)
    }
  }

  Timer {
    interval: root.refreshIntervalSec * 1000
    running: true
    repeat: true
    onTriggered: root.refresh()
  }

  // CPU and network need two samples for a delta; a quick second poll fills
  // the bar right after load instead of one refresh interval later.
  Timer {
    interval: 900
    running: true
    repeat: false
    onTriggered: root.refresh()
  }

  Component.onCompleted: refresh()
  onOpenedChanged: if (opened) refresh()

  IpcHandler {
    target: "mss.vitals"

    function refresh(): void { root.refresh() }
    function state(): string { return root.stateIpc() }
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
  }

  // ---- bar face ----------------------------------------------------------

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  WidgetButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    labelVisible: false
    hasVisualContent: root.vitalMode || root.barSegments.length > 0
    fixedWidth: root.vertical ? -1
      : (root.vitalMode ? Style.bar.iconSlot : metricsRow.implicitWidth + 2 * Style.spaceReal(8.75))
    fixedHeight: root.vertical
      ? (root.vitalMode ? Style.bar.iconSlot : root.barSegments.length * Style.bar.iconSlot)
      : -1
    tooltipText: root.tooltipSummary

    onPressed: function(b) {
      if (b === Qt.RightButton) { if (root.bar) root.bar.run("omarchy-launch-or-focus-tui btop") }
      else root.toggle()
    }

    // The vital sign: one EKG glyph, beating with the CPU, colored by the
    // worst metric. No numbers — those live in the tooltip and the popup.
    OpticalGlyph {
      id: pulseIcon
      visible: root.vitalMode
      anchors.fill: parent
      text: root.pulseGlyph
      fontFamily: root.fontFamily
      fontSize: Style.font.body
      color: root.sevColor(root.worstSev)

      SequentialAnimation {
        id: pulseAnim
        running: root.vitalMode && pulseIcon.visible
        loops: Animation.Infinite

        NumberAnimation {
          target: pulseIcon
          property: "opacity"
          to: 0.45
          duration: root.pulsePeriodMs / 2
          easing.type: Easing.InOutSine
        }
        NumberAnimation {
          target: pulseIcon
          property: "opacity"
          to: 1.0
          duration: root.pulsePeriodMs / 2
          easing.type: Easing.InOutSine
        }
      }
    }

    Row {
      id: metricsRow
      visible: !root.vertical && !root.vitalMode
      anchors.centerIn: parent
      spacing: Style.space(9)

      Repeater {
        model: root.barSegments

        Row {
          required property var modelData
          spacing: Style.space(3)

          Text {
            text: parent.modelData.icon
            color: root.sevColor(parent.modelData.sev)
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            anchors.verticalCenter: parent.verticalCenter
          }

          Text {
            text: parent.modelData.text
            color: root.sevColor(parent.modelData.sev)
            font.family: root.fontFamily
            font.pixelSize: Style.font.body
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }
    }

    // Vertical bars have no room for numbers; one severity-colored icon per
    // metric, numbers in the tooltip and popup. (Full mode only — vital
    // mode's pulse glyph handles both orientations.)
    Column {
      visible: root.vertical && !root.vitalMode
      anchors.fill: parent

      Repeater {
        model: root.barSegments

        OpticalGlyph {
          required property var modelData
          width: button.width
          height: Style.bar.iconSlot
          text: modelData.icon
          fontFamily: root.fontFamily
          fontSize: Style.font.body
          color: root.sevColor(modelData.sev)
        }
      }
    }
  }

  // ---- dashboard popup ---------------------------------------------------

  function scrollBy(dy) {
    var flick = scrollArea.contentItem
    if (!flick || flick.contentY === undefined) return
    var max = Math.max(0, flick.contentHeight - flick.height)
    flick.contentY = Math.max(0, Math.min(max, flick.contentY + dy))
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(410))
    contentHeight: panel.fittedContentHeight(panelColumn.implicitHeight, Style.space(640))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      onMoveRequested: function(dx, dy) { root.scrollBy(dy * Style.space(48)) }
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      ScrollView {
        id: scrollArea
        anchors.fill: parent
        clip: true
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff
        ScrollBar.vertical.policy: panelColumn.implicitHeight > height ? ScrollBar.AsNeeded : ScrollBar.AlwaysOff
        Binding {
          target: scrollArea.contentItem
          property: "interactive"
          value: panelColumn.implicitHeight > scrollArea.height
        }

        Column {
          id: panelColumn
          width: scrollArea.availableWidth
          spacing: Style.space(14)

          // ---------- Hero: pulse · verdict · load/uptime ----------
          Item {
            width: parent.width
            implicitHeight: Math.max(heroPulse.implicitHeight, heroLabels.implicitHeight)

            OpticalGlyph {
              id: heroPulse
              width: Style.space(34)
              height: Style.space(34)
              text: root.pulseGlyph
              fontFamily: root.fontFamily
              fontSize: Style.font.display
              color: root.sevColor(root.worstSev)
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter

              SequentialAnimation {
                id: heroPulseAnim
                running: root.opened
                loops: Animation.Infinite

                NumberAnimation {
                  target: heroPulse
                  property: "opacity"
                  to: 0.45
                  duration: root.pulsePeriodMs / 2
                  easing.type: Easing.InOutSine
                }
                NumberAnimation {
                  target: heroPulse
                  property: "opacity"
                  to: 1.0
                  duration: root.pulsePeriodMs / 2
                  easing.type: Easing.InOutSine
                }
              }
            }

            Column {
              id: heroLabels
              anchors.left: heroPulse.right
              anchors.leftMargin: Style.space(14)
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(2)

              Text {
                text: root.statusText
                color: root.sevColor(root.worstSev)
                font.family: root.fontFamily
                font.pixelSize: Style.font.subtitle
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
                width: parent.width
              }

              Text {
                text: (root.loadOne !== null ? "LOAD " + root.loadOne.toFixed(2) + " · " : "")
                      + "UP " + Model.formatUptime(root.uptimeSecs).toUpperCase()
                color: root.dim
                font.family: root.fontFamily
                font.pixelSize: Style.font.caption
                font.bold: true
                font.letterSpacing: 1.2
                elide: Text.ElideRight
                width: parent.width
              }
            }
          }

          // ---------- Vitals tile grid ----------
          Grid {
            id: tileGrid
            width: parent.width
            columns: 3
            columnSpacing: Style.space(8)
            rowSpacing: Style.space(8)

            readonly property real cellWidth: (width - columnSpacing * (columns - 1)) / columns

            StatTile {
              width: tileGrid.cellWidth
              caption: "CPU"
              value: root.cpu ? root.cpu.total + "%" : "--"
              valueColor: root.cpu ? root.sevColor(Model.cpuSeverity(root.cpu.total)) : root.dim
              series: root.cpuHistory
              seriesMax: 100
            }

            StatTile {
              width: tileGrid.cellWidth
              caption: "MEMORY"
              value: root.mem ? root.mem.pct + "%" : "--"
              valueColor: root.mem ? root.sevColor(Model.memSeverity(root.mem.pct)) : root.dim
              series: root.memHistory
              seriesMax: 100
            }

            StatTile {
              width: tileGrid.cellWidth
              caption: "TEMP"
              value: {
                var t = Model.hottestTemp(root.temps)
                return t !== null ? Math.round(t) + "°" : "--"
              }
              valueColor: {
                var t = Model.hottestTemp(root.temps)
                return t !== null ? root.sevColor(Model.tempSeverity(t)) : root.dim
              }
              series: root.tempHistory
              seriesMax: 100
            }

            StatTile {
              visible: root.gpuHistory.length > 0
              width: tileGrid.cellWidth
              caption: "GPU"
              value: {
                var g = Model.gpuBusy(root.gpus)
                return g !== null ? g + "%" : "--"
              }
              valueColor: {
                var g = Model.gpuBusy(root.gpus)
                return g !== null ? root.sevColor(Model.gpuSeverity(g)) : root.dim
              }
              series: root.gpuHistory
              seriesMax: 100
            }

            StatTile {
              width: tileGrid.cellWidth
              caption: "DISK /"
              value: {
                var d = Model.rootDisk(root.disks)
                return d ? d.pct + "%" : "--"
              }
              valueColor: {
                var d = Model.rootDisk(root.disks)
                return d ? root.sevColor(Model.diskSeverity(d.pct)) : root.dim
              }
              barFraction: {
                var d = Model.rootDisk(root.disks)
                return d ? d.pct / 100 : 0
              }
            }

            StatTile {
              width: tileGrid.cellWidth
              caption: "DOWN"
              value: root.rates ? Model.formatRate(root.rates.rx) : "--"
              valueColor: root.rates ? root.fg : root.dim
              series: root.rxHistory
              seriesMax: 0
            }

            StatTile {
              width: tileGrid.cellWidth
              caption: "UP"
              value: root.rates ? Model.formatRate(root.rates.tx) : "--"
              valueColor: root.rates ? root.fg : root.dim
              series: root.txHistory
              seriesMax: 0
            }
          }

          // ---------- Pressure (PSI): the kernel's struggle meter ----------
          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.psi !== null

            PanelSectionHeader {
              text: "PRESSURE"
              foreground: root.fg
              fontFamily: root.fontFamily
            }

            Row {
              width: parent.width
              spacing: Style.space(10)

              readonly property real cellWidth: (width - spacing * 2) / 3

              PressureCell { width: parent.cellWidth; label: "CPU"; value: root.psi ? root.psi.cpu : 0; series: root.psiCpuHistory }
              PressureCell { width: parent.cellWidth; label: "MEM"; value: root.psi ? root.psi.memory : 0; series: root.psiMemHistory }
              PressureCell { width: parent.cellWidth; label: "I/O"; value: root.psi ? root.psi.io : 0; series: root.psiIoHistory }
            }
          }

          // ---------- CPU ----------
          PanelSeparator { foreground: root.fg }

          Column {
            width: parent.width
            spacing: Style.space(8)

            SectionRow {
              label: "CPU"
              value: root.cpu ? root.cpu.cores.length + " CORES" : ""
              valueColor: root.dim
            }

            Sparkline {
              width: parent.width
              height: Style.space(44)
              series: root.cpuHistory
              maxValue: 100
              lineColor: root.fg
            }

            Grid {
              id: coreGrid
              width: parent.width
              columns: root.cpu ? Math.min(root.cpu.cores.length, 16) : 1
              columnSpacing: Style.space(4)
              rowSpacing: Style.space(4)

              readonly property real cellWidth: columns > 0
                ? (width - columnSpacing * (columns - 1)) / columns
                : width

              Repeater {
                model: root.cpu ? root.cpu.cores : []

                Item {
                  required property var modelData
                  width: coreGrid.cellWidth
                  height: Style.space(30)

                  Rectangle {
                    anchors.fill: parent
                    radius: Style.space(2)
                    color: root.faint(0.12)
                  }

                  Rectangle {
                    anchors.left: parent.left
                    anchors.right: parent.right
                    anchors.bottom: parent.bottom
                    radius: Style.space(2)
                    height: Math.max(Style.space(2), parent.height * Math.min(100, modelData) / 100)
                    color: root.sevColor(Model.cpuSeverity(modelData))
                  }
                }
              }
            }
          }

          // ---------- Memory ----------
          PanelSeparator { foreground: root.fg }

          Column {
            width: parent.width
            spacing: Style.space(8)

            SectionRow {
              label: "MEMORY"
              value: root.mem
                ? Model.formatBytes(root.mem.used) + " / " + Model.formatBytes(root.mem.total)
                : "--"
              valueColor: root.mem ? root.sevColor(Model.memSeverity(root.mem.pct)) : root.dim
            }

            // Stacked used / cached / buffers bar; the remainder is free.
            Item {
              width: parent.width
              height: Style.space(10)

              Rectangle {
                anchors.fill: parent
                radius: height / 2
                color: root.faint(0.12)
              }

              Row {
                anchors.left: parent.left
                anchors.top: parent.top
                anchors.bottom: parent.bottom

                Rectangle {
                  width: root.mem ? panelColumn.width * root.mem.used / root.mem.total : 0
                  height: parent.height
                  color: root.fg
                }
                Rectangle {
                  width: root.mem ? panelColumn.width * root.mem.cached / root.mem.total : 0
                  height: parent.height
                  color: root.faint(0.45)
                }
                Rectangle {
                  width: root.mem ? panelColumn.width * root.mem.buffers / root.mem.total : 0
                  height: parent.height
                  color: root.faint(0.25)
                }
              }
            }

            Flow {
              width: parent.width
              spacing: Style.space(12)

              LegendEntry { swatch: root.fg; label: "used"; value: root.mem ? Model.formatBytes(root.mem.used) : "--" }
              LegendEntry { swatch: root.faint(0.45); label: "cached"; value: root.mem ? Model.formatBytes(root.mem.cached) : "--" }
              LegendEntry { swatch: root.faint(0.25); label: "buffers"; value: root.mem ? Model.formatBytes(root.mem.buffers) : "--" }
              LegendEntry { swatch: root.faint(0.12); label: "free"; value: root.mem ? Model.formatBytes(root.mem.free) : "--" }
            }

            Text {
              visible: root.mem !== null && root.mem.swapTotal > 0
              text: root.mem
                ? "SWAP " + Model.formatBytes(root.mem.swapUsed) + " / " + Model.formatBytes(root.mem.swapTotal)
                : ""
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
            }
          }

          // ---------- Top processes ----------
          PanelSeparator {
            visible: root.topProcs.length > 0
            foreground: root.fg
          }

          Column {
            width: parent.width
            spacing: Style.space(4)
            visible: root.topProcs.length > 0

            SectionRow {
              label: "TOP PROCESSES"
              value: "MEM · CPU"
              valueColor: root.dim
            }

            Repeater {
              model: root.topProcs

              // Each row doubles as a bar chart: the faint fill spans the
              // process's CPU share relative to the busiest process listed.
              Item {
                id: procRow
                required property var modelData
                width: panelColumn.width
                height: Style.space(22)

                Rectangle {
                  anchors.left: parent.left
                  anchors.top: parent.top
                  anchors.bottom: parent.bottom
                  radius: Style.space(3)
                  width: parent.width * Math.min(1, procRow.modelData.cpu / root.maxTopCpu)
                  color: root.faint(0.08)
                }

                Text {
                  id: procPid
                  text: String(procRow.modelData.pid)
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  width: Style.space(52)
                  anchors.left: parent.left
                  anchors.leftMargin: Style.space(4)
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  text: procRow.modelData.comm
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                  anchors.left: procPid.right
                  anchors.right: procMem.left
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  id: procMem
                  text: procRow.modelData.mem.toFixed(1) + "%"
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  width: Style.space(48)
                  horizontalAlignment: Text.AlignRight
                  anchors.right: procCpu.left
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  id: procCpu
                  text: procRow.modelData.cpu.toFixed(1) + "%"
                  color: root.sevColor(Model.cpuSeverity(procRow.modelData.cpu))
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  width: Style.space(52)
                  horizontalAlignment: Text.AlignRight
                  anchors.right: parent.right
                  anchors.rightMargin: Style.space(4)
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
            }
          }

          // ---------- Temperatures ----------
          PanelSeparator {
            visible: root.tempRows.length > 0
            foreground: root.fg
          }

          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.tempRows.length > 0

            PanelSectionHeader {
              text: "TEMPERATURES"
              foreground: root.fg
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.tempRows

              Column {
                required property var modelData
                width: panelColumn.width
                spacing: Style.space(3)

                Item {
                  width: parent.width
                  height: Style.space(16)

                  Text {
                    text: modelData.label
                    color: root.dim
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    elide: Text.ElideRight
                    anchors.left: parent.left
                    anchors.right: tempValue.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  Text {
                    id: tempValue
                    text: modelData.c.toFixed(0) + "°C"
                    color: root.sevColor(Model.tempSeverity(modelData.c))
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                Item {
                  width: parent.width
                  height: Style.space(4)

                  Rectangle {
                    anchors.fill: parent
                    radius: height / 2
                    color: root.faint(0.1)
                  }

                  Rectangle {
                    anchors.left: parent.left
                    anchors.top: parent.top
                    anchors.bottom: parent.bottom
                    radius: height / 2
                    width: parent.width * Math.min(1, modelData.c / 100)
                    color: root.sevColor(Model.tempSeverity(modelData.c))
                  }
                }
              }
            }
          }

          // ---------- Disks ----------
          PanelSeparator {
            visible: root.disks.length > 0
            foreground: root.fg
          }

          Column {
            width: parent.width
            spacing: Style.space(8)
            visible: root.disks.length > 0

            PanelSectionHeader {
              text: "DISKS"
              foreground: root.fg
              fontFamily: root.fontFamily
            }

            Repeater {
              model: root.disks

              Column {
                required property var modelData
                width: panelColumn.width
                spacing: Style.space(3)

                Item {
                  width: parent.width
                  height: Style.space(18)

                  Text {
                    text: modelData.target
                    color: root.fg
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.body
                    elide: Text.ElideRight
                    anchors.left: parent.left
                    anchors.right: diskValue.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                  }

                  Text {
                    id: diskValue
                    text: Model.formatBytes(modelData.used) + " / " + Model.formatBytes(modelData.size) + " · " + modelData.pct + "%"
                    color: root.sevColor(Model.diskSeverity(modelData.pct))
                    font.family: root.fontFamily
                    font.pixelSize: Style.font.caption
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                Item {
                  width: parent.width
                  height: Style.space(6)

                  Rectangle {
                    anchors.fill: parent
                    radius: height / 2
                    color: root.faint(0.12)
                  }

                  Rectangle {
                    anchors.left: parent.left
                    anchors.top: parent.top
                    anchors.bottom: parent.bottom
                    radius: height / 2
                    width: parent.width * Math.min(100, modelData.pct) / 100
                    color: root.sevColor(Model.diskSeverity(modelData.pct))
                  }
                }
              }
            }
          }

          // ---------- Network ----------
          PanelSeparator { foreground: root.fg }

          Column {
            width: parent.width
            spacing: Style.space(8)

            SectionRow {
              label: "NETWORK"
              value: root.rates
                ? "󰇚 " + Model.formatRate(root.rates.rx) + "/s   󰕒 " + Model.formatRate(root.rates.tx) + "/s"
                : "--"
              valueColor: root.fg
            }

            Sparkline {
              width: parent.width
              height: Style.space(44)
              series: root.rxHistory
              series2: root.txHistory
              maxValue: 0
              lineColor: root.fg
              line2Color: root.mixColors(root.fg, root.critColor, 0.45)
            }

            Repeater {
              model: root.ifaceRates.slice(0, 4)

              Item {
                required property var modelData
                width: panelColumn.width
                height: Style.space(18)

                Text {
                  text: modelData.name
                  color: root.dim
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.body
                  elide: Text.ElideRight
                  anchors.left: parent.left
                  anchors.right: ifaceValue.left
                  anchors.rightMargin: Style.space(8)
                  anchors.verticalCenter: parent.verticalCenter
                }

                Text {
                  id: ifaceValue
                  text: "󰇚 " + Model.formatRate(modelData.rx) + "/s   󰕒 " + Model.formatRate(modelData.tx) + "/s"
                  color: root.fg
                  font.family: root.fontFamily
                  font.pixelSize: Style.font.caption
                  anchors.right: parent.right
                  anchors.verticalCenter: parent.verticalCenter
                }
              }
            }
          }

          // ---------- Battery ----------
          PanelSeparator {
            visible: root.bat !== null
            foreground: root.fg
          }

          Column {
            width: parent.width
            spacing: Style.space(6)
            visible: root.bat !== null

            SectionRow {
              label: "BATTERY"
              value: root.bat ? root.bat.capacity + "% · " + root.bat.status : ""
              valueColor: root.bat ? root.sevColor(Model.batterySeverity(root.bat)) : root.fg
            }

            Text {
              visible: root.bat !== null && (root.bat.watts !== null || root.bat.health !== null)
              text: {
                if (!root.bat) return ""
                var parts = []
                if (root.bat.watts !== null) parts.push("DRAW " + root.bat.watts.toFixed(1) + "W")
                if (root.bat.health !== null) parts.push("HEALTH " + root.bat.health + "%")
                return parts.join(" · ")
              }
              color: root.dim
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
            }
          }

          Item {
            width: parent.width
            height: Style.space(4)
          }
        }
      }
    }
  }

  // ---- reusable pieces ---------------------------------------------------

  // At-a-glance card: caption, headline number, and either a history
  // sparkline or a fill bar along the bottom edge.
  component StatTile: Item {
    id: tile
    property string caption: ""
    property string value: ""
    property color valueColor: root.fg
    property var series: null
    property real seriesMax: 0
    property real barFraction: -1

    height: Style.space(64)

    Rectangle {
      anchors.fill: parent
      radius: Style.space(6)
      color: root.faint(0.06)
    }

    Column {
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.top: parent.top
      anchors.margins: Style.space(8)
      spacing: Style.space(2)

      Text {
        text: tile.caption
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.2
        elide: Text.ElideRight
        width: parent.width
      }

      Text {
        text: tile.value
        color: tile.valueColor
        font.family: root.fontFamily
        font.pixelSize: Style.font.title
        font.bold: true
        elide: Text.ElideRight
        width: parent.width
      }
    }

    Sparkline {
      visible: tile.series !== null
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.leftMargin: Style.space(6)
      anchors.rightMargin: Style.space(6)
      anchors.bottomMargin: Style.space(5)
      height: Style.space(14)
      series: tile.series || []
      maxValue: tile.seriesMax
      lineColor: tile.valueColor
    }

    Item {
      visible: tile.barFraction >= 0
      anchors.left: parent.left
      anchors.right: parent.right
      anchors.bottom: parent.bottom
      anchors.leftMargin: Style.space(8)
      anchors.rightMargin: Style.space(8)
      anchors.bottomMargin: Style.space(8)
      height: Style.space(5)

      Rectangle {
        anchors.fill: parent
        radius: height / 2
        color: root.faint(0.12)
      }

      Rectangle {
        anchors.left: parent.left
        anchors.top: parent.top
        anchors.bottom: parent.bottom
        radius: height / 2
        width: parent.width * Math.max(0, Math.min(1, tile.barFraction))
        color: tile.valueColor
      }
    }
  }

  // One pressure meter: share of the last 10s that tasks stalled on a
  // resource. The number is "now" (colored by severity), the sparkline is
  // the trend — autoscaled with a 10% floor so a quiet machine draws a
  // flat baseline instead of amplified noise, while real stalls spike
  // visibly.
  component PressureCell: Column {
    id: cell
    property string label: ""
    property real value: 0
    property var series: []

    spacing: Style.space(3)

    Item {
      width: parent.width
      height: Style.space(14)

      Text {
        text: cell.label
        color: root.dim
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        font.letterSpacing: 1.2
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
      }

      Text {
        text: Model.formatPsi(cell.value)
        color: root.sevColor(Model.psiSeverity(cell.value))
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        font.bold: true
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
      }
    }

    Sparkline {
      width: parent.width
      height: Style.space(16)
      series: cell.series
      maxValue: 0
      autoFloor: 10
      lineColor: root.sevColor(Model.psiSeverity(cell.value))
    }
  }

  // Section header with a live value on the right edge.
  component SectionRow: Item {
    property string label: ""
    property string value: ""
    property color valueColor: root.fg

    width: parent ? parent.width : 0
    implicitHeight: Math.max(rowHeader.implicitHeight, rowValue.implicitHeight)

    PanelSectionHeader {
      id: rowHeader
      text: parent.label
      foreground: root.fg
      fontFamily: root.fontFamily
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      id: rowValue
      text: parent.value
      color: parent.valueColor
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      font.bold: true
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
    }
  }

  component LegendEntry: Row {
    property color swatch: root.fg
    property string label: ""
    property string value: ""

    spacing: Style.space(4)

    Rectangle {
      width: Style.space(8)
      height: Style.space(8)
      radius: Style.space(2)
      color: parent.swatch
      anchors.verticalCenter: parent.verticalCenter
    }

    Text {
      text: parent.label + " " + parent.value
      color: root.dim
      font.family: root.fontFamily
      font.pixelSize: Style.font.caption
      anchors.verticalCenter: parent.verticalCenter
    }
  }

  // History chart, latest sample pinned to the right edge. maxValue 0 means
  // autoscale to the peak of both series.
  component Sparkline: Canvas {
    id: spark
    property var series: []
    property var series2: []
    property real maxValue: 0
    // Autoscale floor: the smallest peak an autoscaled chart will use.
    // Byte-rate charts keep the old 1K floor; percentage charts pass a
    // small floor so low-but-real values still register.
    property real autoFloor: 1024
    property color lineColor: root.fg
    property color line2Color: root.dim

    onSeriesChanged: requestPaint()
    onSeries2Changed: requestPaint()
    onWidthChanged: requestPaint()
    onLineColorChanged: requestPaint()

    onPaint: {
      var ctx = getContext("2d")
      ctx.clearRect(0, 0, width, height)

      var peak = maxValue
      if (peak <= 0) {
        peak = autoFloor
        for (var i = 0; i < series.length; i++) peak = Math.max(peak, series[i])
        for (var j = 0; j < series2.length; j++) peak = Math.max(peak, series2[j])
      }

      drawSeries(ctx, series, lineColor, peak, true)
      drawSeries(ctx, series2, line2Color, peak, false)
    }

    function drawSeries(ctx, data, color, peak, fill) {
      if (!data || data.length < 2) return
      var step = width / Math.max(1, root.historyCap - 1)
      var n = data.length

      ctx.beginPath()
      for (var i = 0; i < n; i++) {
        var x = width - (n - 1 - i) * step
        var y = height - 1 - (height - 2) * Math.min(1, data[i] / peak)
        if (i === 0) ctx.moveTo(x, y)
        else ctx.lineTo(x, y)
      }
      ctx.strokeStyle = String(color)
      ctx.lineWidth = 1.5
      ctx.stroke()

      if (fill) {
        ctx.lineTo(width, height)
        ctx.lineTo(width - (n - 1) * step, height)
        ctx.closePath()
        ctx.fillStyle = Qt.rgba(color.r, color.g, color.b, 0.12)
        ctx.fill()
      }
    }
  }
}
