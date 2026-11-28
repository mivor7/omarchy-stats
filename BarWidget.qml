import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Minimal system monitor for the top bar (CPU · GPU · RAM) + glassy telemetry popup (CPU · GPU · RAM · SSD).
// - Clean two-tone typographic readout on the glassy bar: muted caption short-name
//   paired on a shared baseline with crisp tabular figures, stabilized against digit-width
//   jitter so neighboring bar items never shift.
// - Interactions: Left-click toggles popup · Middle-click opens btop ·
//   Clicking Storage in the popup opens mcdu.
Panel {
  id: root
  moduleName: "io.github.mivor7.stats"
  ipcTarget: "io.github.mivor7.stats"
  manageIpc: false

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  readonly property bool vertical: !!bar && bar.vertical
  readonly property int intervalSec: {
    var n = parseInt(setting("intervalSec", 2), 10)
    return isFinite(n) ? Math.max(1, Math.min(15, n)) : 2
  }

  // Live telemetry state
  property real cpuPct: 0
  property real gpuPct: 0
  property real ramPct: 0
  property real ssdPct: 0
  property int gpuFreqMhz: 0
  property int gpuMaxFreqMhz: 0
  property string gpuName: "GPU"
  property real ramUsedGb: 0
  property real ramTotalGb: 0
  property real ramFreeGb: 0
  property real swapUsedGb: 0
  property real swapTotalGb: 0
  property real ssdUsedGb: 0
  property real ssdTotalGb: 0
  property real ssdFreeGb: 0
  property int threads: 4
  property real freqGhz: 0
  property int tempC: -1
  property real load1: 0
  property real load5: 0
  property real load15: 0
  property int uptimeSec: 0
  property bool hasSample: false

  // Keyboard / hover cursor inside the popup (row 0 = Storage/mcdu, row 1 = Activity monitor button)
  property bool cursorActive: false
  property int focusRow: 0

  readonly property real realDpr: {
    var monitor = Hyprland.focusedMonitor
    var scale = monitor && monitor.lastIpcObject ? Number(monitor.lastIpcObject.scale) : 0
    return scale > 0 ? scale : 1.25
  }
  readonly property real d: root.realDpr

  readonly property int barExtent: root.bar ? root.bar.barSize : Style.bar.sizeHorizontal
  readonly property color fgColor: root.bar ? root.bar.barForeground : Commons.Color.foreground
  readonly property color panelFg: root.bar ? root.bar.foreground : Commons.Color.popups.text
  readonly property color urgentColor: root.bar ? root.bar.urgent : Commons.Color.urgent
  readonly property string barFontFamily: root.bar ? root.bar.fontFamily : Style.font.family

  readonly property var metricsList: [
    {
      key: "cpu",
      shortName: strings.t("shortCpu"),
      miniName: strings.t("miniCpu"),
      pct: root.cpuPct,
      urgent: root.cpuPct >= 90
    },
    {
      key: "gpu",
      shortName: strings.t("shortGpu"),
      miniName: strings.t("miniGpu"),
      pct: root.gpuPct,
      urgent: root.gpuPct >= 92
    },
    {
      key: "ram",
      shortName: strings.t("shortRam"),
      miniName: strings.t("miniRam"),
      pct: root.ramPct,
      urgent: root.ramPct >= 90
    }
  ]

  readonly property string barTooltip: strings.t("tooltip")
    .arg(Commons.I18n.formatNumber(Math.round(root.cpuPct)))
    .arg(Commons.I18n.formatNumber(Math.round(root.gpuPct)))
    .arg(Commons.I18n.formatNumber(Math.round(root.ramPct)))
    .arg(Commons.I18n.formatNumber(Math.round(root.ssdPct)))

  readonly property real minValSlotWidth: Math.ceil(widestValMetrics.advanceWidth)

  readonly property real horizontalWidth: Math.ceil(readoutRow.implicitWidth + Style.spaceReal(15))
  readonly property real verticalHeight: Math.ceil(verticalStack.implicitHeight + Style.spaceReal(12))

  readonly property real openPanelIndicatorWidth: Math.max(Style.space(14), Math.round(readoutRow.implicitWidth * 0.65))
  readonly property real openPanelIndicatorHeight: Math.max(Style.space(10), Math.round(Style.bar.iconSlot * 0.55))

  readonly property string probePath: {
    var url = String(Qt.resolvedUrl("probe.py"))
    return url.indexOf("file://") === 0 ? url.slice(7) : url
  }

  function hex(c) {
    var parts = [c.r, c.g, c.b].map(function(v) {
      return ("0" + Math.round(Math.max(0, Math.min(1, v)) * 255).toString(16)).slice(-2)
    })
    return "#" + parts.join("")
  }

  // Sculpted 4x-supersampled monochrome chip icon for the popup hero header
  function heroChipSvg(col) {
    var fg = root.hex(col)
    return "data:image/svg+xml;utf8," + encodeURIComponent(
      '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
      + '<rect x="5.5" y="5.5" width="13" height="13" rx="3" stroke="' + fg + '" stroke-width="1.75"/>'
      + '<rect x="9.2" y="9.2" width="5.6" height="5.6" rx="1.2" fill="' + fg + '" fill-opacity="0.88"/>'
      + '<path d="M9.5 2.8V5.2M14.5 2.8V5.2M9.5 18.8V21.2M14.5 18.8V21.2M2.8 9.5H5.2M2.8 14.5H5.2M18.8 9.5H21.2M18.8 14.5H21.2" stroke="' + fg + '" stroke-width="1.65" stroke-linecap="round"/>'
      + '</svg>'
    )
  }

  function openActivityMonitor() {
    root.close()
    if (root.bar) root.bar.run("omarchy-launch-or-focus-tui btop")
    else Util.execDetached("omarchy-launch-or-focus-tui btop")
  }

  function openDiskAnalyzer() {
    root.close()
    if (root.bar) root.bar.run("omarchy-launch-or-focus-tui mcdu")
    else Util.execDetached("omarchy-launch-or-focus-tui mcdu")
  }

  function formatUptime(sec) {
    var totalMin = Math.max(1, Math.floor(sec / 60))
    var days = Math.floor(totalMin / 1440)
    var hours = Math.floor((totalMin % 1440) / 60)
    var mins = totalMin % 60
    if (days > 0) {
      return strings.t("uptimeDays")
        .arg(Commons.I18n.formatNumber(days))
        .arg(Commons.I18n.formatNumber(hours))
    }
    if (hours > 0) {
      return strings.t("uptimeHours")
        .arg(Commons.I18n.formatNumber(hours))
        .arg(Commons.I18n.formatNumber(mins))
    }
    return strings.t("uptimeMinutes").arg(Commons.I18n.formatNumber(mins))
  }

  function applySample(line) {
    var trimmed = String(line || "").trim()
    if (!trimmed || trimmed.length > 4096) return
    try {
      var obj = JSON.parse(trimmed)
      if (typeof obj !== "object" || obj === null) return
      root.cpuPct = Util.clamp(Number(obj.cpuPct || 0), 0, 100)
      root.gpuPct = Util.clamp(Number(obj.gpuPct || 0), 0, 100)
      root.ramPct = Util.clamp(Number(obj.ramPct || 0), 0, 100)
      root.ssdPct = Util.clamp(Number(obj.ssdPct || 0), 0, 100)
      root.gpuFreqMhz = Math.max(0, parseInt(obj.gpuFreqMhz || 0, 10))
      root.gpuMaxFreqMhz = Math.max(0, parseInt(obj.gpuMaxFreqMhz || 0, 10))
      if (typeof obj.gpuName === "string" && obj.gpuName.length > 0) {
        root.gpuName = obj.gpuName.slice(0, 36)
      }
      root.ramUsedGb = Math.max(0, Number(obj.ramUsedGb || 0))
      root.ramTotalGb = Math.max(0, Number(obj.ramTotalGb || 0))
      root.ramFreeGb = Math.max(0, Number(obj.ramFreeGb || 0))
      root.swapUsedGb = Math.max(0, Number(obj.swapUsedGb || 0))
      root.swapTotalGb = Math.max(0, Number(obj.swapTotalGb || 0))
      root.ssdUsedGb = Math.max(0, Number(obj.ssdUsedGb || 0))
      root.ssdTotalGb = Math.max(0, Number(obj.ssdTotalGb || 0))
      root.ssdFreeGb = Math.max(0, Number(obj.ssdFreeGb || 0))
      root.threads = Math.max(1, parseInt(obj.threads || 1, 10))
      root.freqGhz = Math.max(0, Number(obj.freqGhz || 0))
      root.tempC = typeof obj.tempC === "number" ? Math.round(obj.tempC) : -1
      root.load1 = Math.max(0, Number(obj.load1 || 0))
      root.load5 = Math.max(0, Number(obj.load5 || 0))
      root.load15 = Math.max(0, Number(obj.load15 || 0))
      root.uptimeSec = Math.max(0, parseInt(obj.uptimeSec || 0, 10))
      root.hasSample = true
    } catch (e) {
      // Ignore malformed line
    }
  }

  function moveCursor(dx, dy) {
    if (!root.cursorActive) {
      root.cursorActive = true
      root.focusRow = 0
      return
    }
    if (dy !== 0) {
      root.focusRow = Util.clamp(root.focusRow + dy, 0, 1)
    }
  }

  function activateCursor() {
    if (!root.cursorActive) return
    if (root.focusRow === 0) root.openDiskAnalyzer()
    else root.openActivityMonitor()
  }

  onOpenedChanged: {
    if (opened) {
      barButton.hideOwnTooltip()
      root.cursorActive = false
      root.focusRow = 0
    }
  }

  onIntervalSecChanged: {
    if (probeProc.running) {
      probeProc.running = false
      restartTimer.interval = 120
      restartTimer.restart()
    }
  }

  implicitWidth: root.vertical ? root.barExtent : root.horizontalWidth
  implicitHeight: root.vertical ? root.verticalHeight : root.barExtent

  ShellIpc {
    target: "io.github.mivor7.stats"

    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function state(): string {
      return JSON.stringify({
        cpuPct: root.cpuPct,
        gpuPct: root.gpuPct,
        ramPct: root.ramPct,
        ssdPct: root.ssdPct,
        tempC: root.tempC
      })
    }
  }

  Timer {
    id: restartTimer
    interval: 2000
    repeat: false
    onTriggered: {
      restartTimer.interval = 2000
      if (!probeProc.running) probeProc.running = true
    }
  }

  Process {
    id: probeProc
    command: ["python3", "-B", "-u", root.probePath, String(root.intervalSec)]
    running: true
    stdout: SplitParser {
      onRead: function(data) { root.applySample(data) }
    }
    onExited: restartTimer.restart()
  }

  Component.onDestruction: {
    restartTimer.stop()
    probeProc.running = false
  }

  // ---- Bare Two-Tone Typographic Top-Bar Readout ----

  // Exact figure center ("0", measured at 256 px) snapped to physical pixels,
  // matching m.clock and m.workspaces so all top-bar text shares one baseline.
  TextMetrics {
    id: figureExact
    font.family: root.barFontFamily
    font.pixelSize: 256
    text: "0"
  }
  readonly property real figureCenter: -(figureExact.tightBoundingRect.y + figureExact.tightBoundingRect.height / 2) * Style.font.body / 256

  TextMetrics {
    id: widestValMetrics
    font.family: root.barFontFamily
    font.pixelSize: Style.font.body
    text: "00"
  }

  WidgetButton {
    id: barButton
    anchors.fill: parent
    bar: root.bar
    labelVisible: false
    hasVisualContent: true
    fixedWidth: root.vertical ? root.barExtent : root.horizontalWidth
    fixedHeight: root.vertical ? root.verticalHeight : root.barExtent
    tooltipText: root.opened ? "" : root.barTooltip
    // Text readout like the clock: click opens popup without shrinking text
    pressFeedbackButtons: Qt.NoButton

    onPressed: function(btn) {
      if (btn === Qt.MiddleButton) root.openActivityMonitor()
      else root.toggle()
    }

    // Horizontal bar: CPU 16  GPU 4  RAM 29
    Row {
      id: readoutRow
      visible: !root.vertical
      anchors.centerIn: parent
      spacing: Style.space(7)

      Repeater {
        model: root.metricsList

        Item {
          id: metricPair
          required property var modelData
          readonly property string formattedVal: Commons.I18n.formatNumber(Math.round(metricPair.modelData.pct))
          readonly property real pairGap: Style.spaceReal(2.5)

          width: lblTxt.implicitWidth + pairGap + Math.max(root.minValSlotWidth, valTxt.implicitWidth)
          height: barButton.height

          Text {
            id: valTxt
            x: lblTxt.implicitWidth + metricPair.pairGap
            y: (Math.round((parent.height / 2 - valTxt.baselineOffset + root.figureCenter) * root.d) - 1) / root.d
            textFormat: Text.PlainText
            text: metricPair.formattedVal
            color: metricPair.modelData.urgent ? root.urgentColor : root.fgColor
            opacity: metricPair.modelData.urgent || barButton.tooltipHovered || root.opened ? 1.0 : 0.94
            font.family: root.barFontFamily
            font.pixelSize: Style.font.body
            font.features: ({ "tnum": 1 })
            renderType: Text.NativeRendering
            Behavior on color { ColorAnimation { duration: Style.duration(160) } }
            Behavior on opacity { NumberAnimation { duration: Style.duration(120) } }
          }

          Text {
            id: lblTxt
            x: 0
            anchors.baseline: valTxt.baseline
            textFormat: Text.PlainText
            text: metricPair.modelData.shortName
            color: metricPair.modelData.urgent ? root.urgentColor : root.fgColor
            opacity: metricPair.modelData.urgent ? 0.85 : ((barButton.tooltipHovered || root.opened) ? 0.68 : 0.50)
            font.family: root.barFontFamily
            font.pixelSize: Style.font.caption
            font.bold: true
            renderType: Text.NativeRendering
            Behavior on color { ColorAnimation { duration: Style.duration(160) } }
            Behavior on opacity { NumberAnimation { duration: Style.duration(120) } }
          }
        }
      }
    }

    // Vertical bar fallback
    Column {
      id: verticalStack
      visible: root.vertical
      anchors.centerIn: parent
      spacing: Style.space(3)

      Repeater {
        model: root.metricsList

        Column {
          id: vItem
          required property var modelData
          anchors.horizontalCenter: parent.horizontalCenter
          spacing: 0

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            textFormat: Text.PlainText
            text: vItem.modelData.miniName
            color: vItem.modelData.urgent ? root.urgentColor : root.fgColor
            opacity: 0.48
            font.family: root.barFontFamily
            font.pixelSize: Math.max(7, Style.font.caption - 1)
            font.bold: true
          }

          Text {
            anchors.horizontalCenter: parent.horizontalCenter
            textFormat: Text.PlainText
            text: Commons.I18n.formatNumber(Math.round(vItem.modelData.pct))
            color: vItem.modelData.urgent ? root.urgentColor : root.fgColor
            font.family: root.barFontFamily
            font.pixelSize: Style.font.caption
            font.features: ({ "tnum": 1 })
          }
        }
      }
    }
  }

  // ---- Glassy System Telemetry Popup (matches omarchy.power & m.monitor) ----

  KeyboardPanel {
    id: panel
    anchorItem: barButton
    owner: root
    bar: root.bar
    open: root.opened
    focusTarget: panel.loadedContent
    contentWidth: panel.fittedContentWidth(Style.space(324))
    contentHeight: panel.fittedContentHeight(panel.loadedContentHeight)

    content: PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      implicitHeight: popupCol.implicitHeight
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }
      onMoveRequested: function(dx, dy) { root.moveCursor(dx, dy) }
      onActivateRequested: root.activateCursor()
      onTextKey: function(t) {
        if (t === "b" || t === "B") root.openActivityMonitor()
        else if (t === "d" || t === "D") root.openDiskAnalyzer()
      }

      Column {
        id: popupCol
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        spacing: Style.space(12)

        // ---------- Hero: sculpted chip glyph · title/uptime/load · CPU temp ----------
        Item {
          width: parent.width
          implicitHeight: Math.max(heroIcon.height, heroLabels.implicitHeight, heroTemp.implicitHeight)

          Image {
            id: heroIcon
            width: Style.space(24)
            height: Style.space(24)
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            sourceSize: Qt.size(Math.max(32, Math.round(width * root.d * 4)), Math.max(32, Math.round(height * root.d * 4)))
            source: root.heroChipSvg(root.panelFg)
            smooth: true
            mipmap: true
          }

          Column {
            id: heroLabels
            anchors.left: heroIcon.right
            anchors.leftMargin: Style.space(12)
            anchors.right: heroTemp.visible ? heroTemp.left : parent.right
            anchors.rightMargin: heroTemp.visible ? Style.space(10) : 0
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: strings.t("title")
              color: root.panelFg
              font.family: root.barFontFamily
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              textFormat: Text.PlainText
              text: strings.t("uptimeLoad")
                .arg(root.formatUptime(root.uptimeSec))
                .arg(Commons.I18n.formatNumber(root.load1, 2))
                .toUpperCase()
              color: Qt.darker(root.panelFg, 1.4)
              font.family: root.barFontFamily
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.1
              font.features: ({ "tnum": 1 })
              elide: Text.ElideRight
            }
          }

          Text {
            id: heroTemp
            visible: root.tempC > 0
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: Commons.I18n.formatNumber(root.tempC) + "°C"
            color: root.tempC >= 88 ? root.urgentColor : root.panelFg
            font.family: root.barFontFamily
            font.pixelSize: Style.font.heading
            font.bold: true
            font.features: ({ "tnum": 1 })
            Behavior on color { ColorAnimation { duration: Style.duration(180) } }
          }
        }

        PanelSeparator {
          foreground: root.panelFg
        }

        // ---------- CPU Section ----------
        MetricSection {
          label: strings.t("cpu")
          percent: root.cpuPct
          urgentThreshold: 90
          leftDetail: {
            var threadText = strings.tn("threads", root.threads).arg(Commons.I18n.formatNumber(root.threads))
            if (root.freqGhz > 0) {
              return strings.t("freqGhz").arg(Commons.I18n.formatNumber(root.freqGhz, 2)) + " · " + threadText
            }
            return threadText
          }
          rightDetail: strings.t("loadTriple")
            .arg(Commons.I18n.formatNumber(root.load1, 2))
            .arg(Commons.I18n.formatNumber(root.load5, 2))
            .arg(Commons.I18n.formatNumber(root.load15, 2))
        }

        // ---------- GPU Section ----------
        MetricSection {
          label: strings.t("gpu")
          percent: root.gpuPct
          urgentThreshold: 92
          leftDetail: root.gpuName
          rightDetail: {
            if (root.gpuFreqMhz > 0 && root.gpuMaxFreqMhz > 0) {
              return strings.t("gpuFreqRange")
                .arg(Commons.I18n.formatNumber(root.gpuFreqMhz))
                .arg(Commons.I18n.formatNumber(root.gpuMaxFreqMhz))
            }
            if (root.gpuFreqMhz > 0) {
              return strings.t("gpuFreqMhz").arg(Commons.I18n.formatNumber(root.gpuFreqMhz))
            }
            return ""
          }
        }

        // ---------- Memory Section ----------
        MetricSection {
          label: strings.t("memory")
          percent: root.ramPct
          urgentThreshold: 90
          leftDetail: strings.t("usedOfTotal")
            .arg(Commons.I18n.formatNumber(root.ramUsedGb, 1))
            .arg(Commons.I18n.formatNumber(root.ramTotalGb, 1))
          rightDetail: root.swapUsedGb >= 0.1
            ? strings.t("swapGb").arg(Commons.I18n.formatNumber(root.swapUsedGb, 1))
            : strings.t("freeGb").arg(Commons.I18n.formatNumber(root.ramFreeGb, 1))
        }

        // ---------- Storage (SSD) Section (click to open mcdu) ----------
        Item {
          width: parent.width
          implicitHeight: storageSurface.implicitHeight

          CursorSurface {
            id: storageSurface
            x: -Style.space(8)
            width: parent.width + Style.space(16)
            implicitHeight: storageSection.implicitHeight + Style.space(10)
            height: implicitHeight
            foreground: root.panelFg
            hasCursor: root.cursorActive && root.focusRow === 0

            MetricSection {
              id: storageSection
              x: Style.space(8)
              y: Style.space(5)
              width: parent.width - Style.space(16)
              label: strings.t("storage")
              actionGlyph: "↗"
              actionActive: storageSurface.hasCursor
              percent: root.ssdPct
              urgentThreshold: 92
              leftDetail: strings.t("usedOfTotal")
                .arg(Commons.I18n.formatNumber(root.ssdUsedGb, 1))
                .arg(Commons.I18n.formatNumber(root.ssdTotalGb, root.ssdTotalGb >= 100 ? 0 : 1))
              rightDetail: strings.t("freeGb").arg(Commons.I18n.formatNumber(root.ssdFreeGb, 1))
            }

            MouseArea {
              anchors.fill: parent
              hoverEnabled: true
              cursorShape: Qt.PointingHandCursor
              onEntered: {
                root.cursorActive = true
                root.focusRow = 0
              }
              onExited: {
                if (root.focusRow === 0) root.cursorActive = false
              }
              onClicked: root.openDiskAnalyzer()
            }
          }
        }

        PanelSeparator {
          foreground: root.panelFg
        }

        // ---------- Activity Monitor Action ----------
        Button {
          width: parent.width
          iconText: "󰍛"
          iconSize: Style.font.body
          text: strings.t("openMonitor")
          fontSize: Style.font.bodySmall
          foreground: root.panelFg
          fontFamily: root.barFontFamily
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY + Style.space(1)
          bordered: true
          hasCursor: root.cursorActive && root.focusRow === 1
          onClicked: root.openActivityMonitor()
          onHovered: function(h) {
            if (h) {
              root.cursorActive = true
              root.focusRow = 1
            } else if (root.focusRow === 1) {
              root.cursorActive = false
            }
          }
        }
      }
    }
  }

  component MetricSection: Column {
    id: section
    property string label: ""
    property string actionGlyph: ""
    property bool actionActive: false
    property real percent: 0
    property real urgentThreshold: 90
    property string leftDetail: ""
    property string rightDetail: ""

    readonly property real clampedRatio: Util.clamp(percent / 100.0, 0, 1)
    readonly property bool isUrgent: percent >= urgentThreshold

    width: parent ? parent.width : 0
    spacing: Style.space(5)

    Item {
      width: parent.width
      implicitHeight: Math.max(secHeader.implicitHeight, secValue.implicitHeight)

      Row {
        id: secHeader
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        spacing: Style.space(4)

        PanelSectionHeader {
          text: section.label
          foreground: root.panelFg
          fontFamily: root.barFontFamily
          anchors.verticalCenter: parent.verticalCenter
        }

        Text {
          visible: section.actionGlyph !== ""
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: section.actionGlyph
          color: root.panelFg
          opacity: section.actionActive ? 0.85 : 0.38
          font.family: root.barFontFamily
          font.pixelSize: Style.font.caption
          Behavior on opacity { NumberAnimation { duration: Style.duration(120) } }
        }
      }

      Text {
        id: secValue
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: Commons.I18n.formatNumber(Math.round(section.percent)) + "%"
        color: section.isUrgent ? root.urgentColor : root.panelFg
        font.family: root.barFontFamily
        font.pixelSize: Style.font.bodySmall
        font.bold: true
        font.features: ({ "tnum": 1 })
        Behavior on color { ColorAnimation { duration: Style.duration(180) } }
      }
    }

    Item {
      width: parent.width
      implicitHeight: Style.space(6)

      Rectangle {
        id: trackRect
        anchors.fill: parent
        radius: height / 2
        color: Util.alpha(root.panelFg, 0.12)
      }

      Rectangle {
        anchors.left: trackRect.left
        anchors.verticalCenter: trackRect.verticalCenter
        height: trackRect.height
        radius: trackRect.radius
        width: section.clampedRatio <= 0.005
          ? 0
          : Math.max(trackRect.height, Math.round(trackRect.width * section.clampedRatio))
        color: section.isUrgent ? root.urgentColor : root.panelFg

        Behavior on width {
          NumberAnimation { duration: Style.duration(240); easing.type: Easing.OutCubic }
        }
        Behavior on color {
          ColorAnimation { duration: Style.duration(180) }
        }
      }
    }

    Item {
      width: parent.width
      implicitHeight: Math.max(leftTxt.implicitHeight, rightTxt.implicitHeight)

      Text {
        id: leftTxt
        anchors.left: parent.left
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: section.leftDetail
        color: root.panelFg
        opacity: 0.58
        font.family: root.barFontFamily
        font.pixelSize: Style.font.caption
        font.features: ({ "tnum": 1 })
        elide: Text.ElideRight
      }

      Text {
        id: rightTxt
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        textFormat: Text.PlainText
        text: section.rightDetail
        color: root.panelFg
        opacity: 0.58
        font.family: root.barFontFamily
        font.pixelSize: Style.font.caption
        font.features: ({ "tnum": 1 })
        elide: Text.ElideRight
      }
    }
  }
}
