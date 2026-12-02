import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import qs.Commons
import qs.Ui
import "Model.js" as Model

// Auto CPU Freq — bar widget.
//
// The backend is unchanged: the shared Service.qml polls
// bin/autocpufreq-status and the battery details come from
// omarchy-battery-status. The popover borrows preamp's design language: its
// own theme Tokens, PText, thin LineBar tracks, sections split by hairlines
// and chips filled with the accent.
Panel {
  id: root

  moduleName: "othmane-wadi.autocpufreq"
  ipcTarget: moduleName
  // manageIpc: false so this panel can own the single IpcHandler the target
  // permits — needed for refresh() and togglePercentage() below.
  manageIpc: false

  property var batteryInfo: ({})
  property var localState: ({})
  property int modeIndex: 0
  property bool cursorActive: false

  readonly property bool vertical: bar ? bar.vertical : false
  readonly property string binDir: String(Qt.resolvedUrl("bin")).replace(/^file:\/\//, "")

  // The plugin's process-wide service. Falls back to a widget-local poll when
  // the service has not been published yet, so the popout is never blank.
  readonly property var svc: bar && bar.shell ? bar.shell.serviceFor(root.moduleName) : null
  readonly property var st: svc ? (svc.status || ({})) : localState

  // The shell's battery service keeps the 24-hour tallies the chart reads in
  // its state directory. Third-party plugins cannot look first-party services
  // up, so read the file it writes; a missing file just hides the chart.
  readonly property string stateHome: {
    var value = String(Quickshell.env("XDG_STATE_HOME") || "")
    if (value !== "") return value
    return String(Quickshell.env("HOME") || "") + "/.local/state"
  }
  property var usage: Model.usageChart(null, 0)
  readonly property bool usageMeasured: !!root.usage && root.usage.measured > 0
  // Rebuild only when the file or the hour changed, so a hover on the chart
  // is not torn down by the five-second refresh.
  property string usageRaw: ""
  property int usageHour: -1

  FileView {
    id: usageFile
    path: root.stateHome + "/omarchy/battery/usage.json"
    watchChanges: true
    blockLoading: true
    printErrors: false
    onLoaded: root.loadUsage()
    onFileChanged: root.loadUsage()
  }

  readonly property var modes: Model.modes()
  readonly property var turboModes: Model.turboModes()

  readonly property bool installed: (st.installed || "0") === "1"
  readonly property bool daemonActive: (st.active || "0") === "1"
  readonly property string version: st.version && st.version !== "-" ? st.version : ""
  readonly property string force: st.force || "auto"
  readonly property string turboOverride: st.turbo_override || "auto"

  readonly property bool showPercentage: setting("showPercentage", false) === true
  readonly property bool batteryPresent: {
    var device = UPower.displayDevice
    return !!(device && device.isPresent)
  }

  // Two popover layouts share one backend:
  //   clean  — compact, native Omarchy panels and only the controls that
  //            change something (default)
  //   preamp — the original denser layout with phrases and live views
  readonly property string popoverStyle: {
    var value = String(setting("style", "Clean")).toLowerCase()
    return value === "preamp" ? "preamp" : "clean"
  }
  readonly property color barFg: root.bar ? root.bar.foreground : pal.fg
  readonly property string barFont: root.bar ? root.bar.fontFamily : Style.font.family

  Tokens { id: pal }

  function upowerStates() {
    return {
      Charging: UPowerDeviceState.Charging,
      Discharging: UPowerDeviceState.Discharging,
      FullyCharged: UPowerDeviceState.FullyCharged,
      PendingCharge: UPowerDeviceState.PendingCharge
    }
  }

  function selectProfileByDelta(delta) {
    modeIndex = Model.selectProfileIndex(modeIndex, delta, modes)
  }

  function activateSelectedMode() {
    if (modeIndex < 0 || modeIndex >= modes.length) return
    setMode(modes[modeIndex].id)
  }

  function modeLabel() {
    return Model.modeLabel(UPower.displayDevice, root.discharging, upowerStates(),
      root.chargeRateFresh, root.batteryInfo.limit_state)
  }

  function batteryIcon() {
    return Model.batteryIcon(UPower.displayDevice, root.discharging, upowerStates(),
      root.chargeRateFresh, root.batteryInfo.limit_state)
  }

  function tooltip() {
    var state = !root.installed ? "not installed"
      : !root.daemonActive ? "stopped"
      : Model.pretty(root.force)
    var charge = root.batteryPresent ? " · " + Math.round(root.batteryFraction * 100) + "%" : ""
    return "Auto CPU Freq · " + state + charge
  }

  readonly property bool fullyCharged: {
    var device = UPower.displayDevice
    return device && device.isPresent && device.state === UPowerDeviceState.FullyCharged && !root.chargeThresholdActive
  }
  readonly property bool discharging: {
    var device = UPower.displayDevice
    return !!(device && device.isPresent && UPower.onBattery)
  }
  // The battery script marks a charge limit holding the level as "holding";
  // trust that first, then fall back to UPower's state and rate.
  readonly property bool chargeThresholdActive: {
    if (root.batteryInfo.state === "holding") return true
    var device = UPower.displayDevice
    return Model.chargeThresholdActive(device, root.discharging, upowerStates(),
      root.chargeRateFresh, root.batteryInfo.limit_state)
  }
  readonly property bool batteryFull: fullyCharged || (!root.discharging && batteryFraction >= 1)
  readonly property bool batteryFlowIdle: batteryFull || chargeThresholdActive
  readonly property real batteryFraction: Model.batteryFraction(UPower.displayDevice)
  readonly property bool charging: {
    var d = UPower.displayDevice
    return d && d.isPresent && !UPower.onBattery && !root.batteryFlowIdle
  }

  // False from the moment external power arrives until the battery has had
  // time to report a charge rate measured with it. Some batteries refresh the
  // rate only every half minute, and until then it reads 0 W.
  property bool chargeRateFresh: true
  Timer {
    id: chargeRateSettle
    interval: 90000
    onTriggered: root.chargeRateFresh = true
  }

  // -------------------------------------------------------------------------
  // Time left / time to full.
  //
  // Many laptops report neither current_now nor power_now, so UPower hands us
  // energy-rate 0 W and no timeToEmpty. When the daemon's `time` is empty we
  // measure how fast the battery's energy moves over a rolling window and
  // estimate the remaining time from that.
  // -------------------------------------------------------------------------
  readonly property real batteryEnergy: {
    var d = UPower.displayDevice
    return d && d.isPresent ? Number(d.energy) || 0 : 0
  }
  readonly property real batteryEnergyFull: {
    var d = UPower.displayDevice
    return d && d.isPresent ? Number(d.energyCapacity) || 0 : 0
  }

  property var drainSamples: []
  property real drainWatts: 0
  property real drainHoursLeft: 0
  property real drainHoursToFull: 0

  function resetDrain() {
    root.drainSamples = []
    root.drainWatts = 0
    root.drainHoursLeft = 0
    root.drainHoursToFull = 0
  }

  function sampleDrain() {
    if (!root.batteryPresent) return
    var energy = root.batteryEnergy
    if (!(energy > 0)) return

    var now = Date.now()
    var list = root.drainSamples.slice()
    list.push({ t: now, e: energy })

    // Keep ten minutes: enough for a steady trend without growing forever.
    var cutoff = now - 10 * 60 * 1000
    while (list.length > 2 && list[0].t < cutoff) list.shift()
    root.drainSamples = list

    var trend = Model.energyTrend(list, now, 60000)
    if (!trend) return

    if (root.discharging && !trend.rising) {
      root.drainWatts = trend.watts
      root.drainHoursLeft = trend.watts > 0 ? energy / trend.watts : 0
    } else if (root.charging && trend.rising) {
      root.drainWatts = trend.watts
      var room = root.batteryEnergyFull - energy
      root.drainHoursToFull = trend.watts > 0 && room > 0 ? room / trend.watts : 0
    }
  }

  onDischargingChanged: {
    root.resetDrain()
    root.chargeRateFresh = root.discharging
    if (root.discharging) chargeRateSettle.stop()
    else chargeRateSettle.restart()
  }

  Timer {
    interval: 30000
    running: root.batteryPresent
    repeat: true
    triggeredOnStart: true
    onTriggered: root.sampleDrain()
  }

  function wattsFrom(text) {
    var m = String(text || "").match(/([0-9]+(?:\.[0-9]+)?)\s*W/i)
    return m ? Number(m[1]) : 0
  }

  readonly property string timeLeftText: {
    if (!root.discharging || root.chargeThresholdActive) return "—"
    var reported = String(root.batteryInfo.time || "").trim()
    if (reported !== "") return reported
    if (root.drainHoursLeft > 0) return Model.formatHours(root.drainHoursLeft)
    return root.drainSamples.length > 0 ? "estimating…" : "—"
  }

  readonly property string timeToFullText: {
    if (root.discharging || root.batteryFlowIdle) return "—"
    var reported = String(root.batteryInfo.time || "").trim()
    if (reported !== "") return reported
    if (root.drainHoursToFull > 0) return Model.formatHours(root.drainHoursToFull)
    return root.drainSamples.length > 0 ? "estimating…" : "—"
  }

  readonly property string rateText: {
    if (root.batteryFlowIdle) return "—"
    var reported = root.wattsFrom(root.batteryInfo.rate)
    if (reported > 0.1) return String(root.batteryInfo.rate).trim()
    if (root.drainWatts > 0.1) return root.drainWatts.toFixed(1) + "W"
    return "—"
  }

  // Battery health and the last sleep's drain come straight from the script;
  // both are optional, so their rows hide when the machine has no figures.
  readonly property string healthText: String(root.batteryInfo.health || "").trim()
  readonly property string sleepShort: Model.sleepDrainShort(root.batteryInfo)
  readonly property string sleepTooltip: Model.sleepDrainTooltip(root.batteryInfo)
  readonly property bool sleepLowS0ix: Model.sleepLowS0ix(root.batteryInfo)

  readonly property var chargingPhrases: [
    "Pumping power", "Injecting electrons", "Pouring juice",
    "Amassing watts", "Hoarding joules", "Topping reserves", "Soaking amps"
  ]
  readonly property var onBatteryPhrases: [
    "Slurping power", "Spending joules", "Draining watts",
    "Burning electrons", "Sipping juice", "Spending coulombs", "Bleeding amps"
  ]
  property int phraseIndex: 0
  readonly property var activePhrases: {
    if (fullyCharged) return []
    if (charging) return chargingPhrases
    if (discharging) return onBatteryPhrases
    return []
  }
  readonly property bool rotatingPhrases: activePhrases.length > 0
  readonly property string heroStatusText: {
    if (chargeThresholdActive) {
      var limit = String(root.batteryInfo.threshold || "").trim()
      return limit !== "" ? "Holding at " + limit : "Holding"
    }
    if (fullyCharged) return "Fully charged"
    if (rotatingPhrases) return activePhrases[phraseIndex % activePhrases.length]
    return modeLabel()
  }

  function loadUsage() {
    var raw = usageFile.text()
    var hour = Math.floor(Date.now() / 3600000)
    if (raw === root.usageRaw && hour === root.usageHour) return
    root.usageRaw = raw
    root.usageHour = hour
    root.usage = Model.usageChart(Model.parseUsage(raw),
      Math.floor(Date.now() / 1000))
  }

  function refresh() {
    root.loadUsage()
    if (!root.batteryPresent) return
    if (!batteryProc.running) batteryProc.running = true
    if (svc) svc.refresh()
    else if (!statusProc.running) statusProc.running = true
  }

  // "18:00" in the shell's locale, for the chart's hover tooltip.
  function usageTime(seconds) {
    return Qt.locale().toString(new Date(seconds * 1000), "HH:mm")
  }

  function usageTooltip(hour) {
    if (!hour) return ""
    var from = root.usageTime(hour.start)
    var to = root.usageTime(hour.start + 3600)
    // A single-digit change keeps a decimal, unless that decimal is zero.
    var change = Math.abs(hour.change) < 9.95 ? Math.round(hour.change * 10) / 10 : Math.round(hour.change)
    if (hour.level < 0 || change === 0) return from + " – " + to
    return from + " – " + to + (change > 0 ? " gained " : " used ") + Math.abs(change) + "%"
  }

  readonly property string usageScreenText: root.usageMeasured
    ? (root.usage.screen > 0 ? Model.formatHours(root.usage.screen / 3600) : "0m")
    : ""
  readonly property string usageUsedText: root.usageMeasured ? Math.round(root.usage.used) + "%" : ""

  function updateBattery(raw) {
    var next = Model.parseKeyValue(raw)
    if (Object.keys(next).length === 0) return
    batteryInfo = next
  }

  function updateLocalState(raw) {
    var next = Model.parseKeyValue(raw)
    if (Object.keys(next).length === 0) return
    localState = next
  }

  function runAction(verb, arg) {
    if (!binDir || actionProc.running) return
    actionProc.command = [root.binDir + "/autocpufreq-action", String(verb), String(arg || "")]
    actionProc.running = true
  }

  function setMode(id) {
    runAction("mode", id)
  }

  function setTurbo(id) {
    runAction("turbo", id)
  }

  function openTerminal(which) {
    if (!binDir) return
    Quickshell.execDetached([root.binDir + "/autocpufreq-action", String(which)])
  }

  function togglePercentage() {
    root.settings = Object.assign({}, root.settings, { showPercentage: !root.showPercentage })
    if (bar && bar.shell && bar.shell.updateEntryInline) bar.shell.updateEntryInline(root.moduleName, root.settings)
  }

  IpcHandler {
    target: root.ipcTarget
    function open(): void { root.open() }
    function close(): void { root.close() }
    function show(): void { root.open() }
    function hide(): void { root.close() }
    function toggle(): void { root.toggle() }
    function refresh(): void { root.refresh(); if (root.svc) root.svc.refresh() }
    function togglePercentage(): void { root.togglePercentage() }
  }

  onOpenedChanged: {
    if (opened) {
      if (!batteryPresent) {
        close()
        return
      }
      refresh()
      var idx = svc ? Model.modeIndex(svc.force) : 0
      modeIndex = idx >= 0 ? idx : 0
      cursorActive = false
    }
  }
  onBatteryPresentChanged: if (!batteryPresent) close()

  visible: batteryPresent
  implicitWidth: batteryPresent ? button.implicitWidth : 0
  implicitHeight: batteryPresent ? button.implicitHeight : 0

  Process {
    id: batteryProc
    command: ["omarchy-battery-status", "--shell"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.updateBattery(text) }
  }

  Process {
    id: statusProc
    command: [root.binDir + "/autocpufreq-status"]
    stdout: StdioCollector { waitForEnd: true; onStreamFinished: root.updateLocalState(text) }
  }

  Process {
    id: actionProc
    onExited: {
      root.refresh()
      if (root.svc) root.svc.refresh()
    }
  }

  Timer { interval: 5000; running: root.opened; repeat: true; onTriggered: root.refresh() }

  Timer {
    id: phraseTimer
    interval: 2800
    running: root.opened && root.rotatingPhrases
    repeat: true
    onTriggered: phraseSwap.restart()
  }

  SequentialAnimation {
    id: phraseSwap
    PropertyAnimation { target: heroStatus; property: "opacity"; to: 0.0; duration: 180; easing.type: Easing.OutQuad }
    ScriptAction {
      script: {
        var n = root.activePhrases.length
        if (n > 0) root.phraseIndex = (root.phraseIndex + 1) % n
      }
    }
    PropertyAnimation { target: heroStatus; property: "opacity"; to: 1.0; duration: 260; easing.type: Easing.InQuad }
  }

  Connections {
    target: root
    function onRotatingPhrasesChanged() {
      if (!root.rotatingPhrases) {
        phraseSwap.stop()
        heroStatus.opacity = 1.0
      }
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: root.batteryIcon()
    labelText: root.showPercentage && !vertical
      ? Math.round(root.batteryFraction * 100) + "%"
      : ""
    slotSize: Style.bar.iconSlot * (root.showPercentage && !vertical ? 2 : 1)
    tooltipText: root.tooltip()

    onPressed: function(b) {
      if (!root.batteryPresent) return
      if (b === Qt.RightButton) root.togglePercentage()
      else root.toggle()
    }

    Rectangle {
      anchors.fill: parent
      z: -1
      color: pal.hl
      visible: root.opened
    }
  }

  KeyboardPanel {
    id: panel
    anchorItem: button
    owner: root
    bar: root.bar
    open: root.opened && root.batteryPresent
    padding: 0
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(root.popoverStyle === "clean" ? 360 : 384)
    contentHeight: panel.fittedContentHeight(
      root.popoverStyle === "clean"
        ? cleanColumn.implicitHeight + Style.spacing.panelGap * 2
        : column.implicitHeight)

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      implicitHeight: root.popoverStyle === "clean"
        ? cleanColumn.implicitHeight + Style.spacing.panelGap * 2
        : column.implicitHeight
      onMoveRequested: function(dx, dy) {
        if (!root.cursorActive) { root.cursorActive = true; return }
        if (dx !== 0) root.selectProfileByDelta(dx)
        else if (dy !== 0) root.selectProfileByDelta(dy)
      }
      onActivateRequested: if (root.cursorActive) root.activateSelectedMode()
      onCloseRequested: root.close()
      onTabRequested: function(direction) { root.switchPanel(direction) }

      Column {
        id: column
        visible: root.popoverStyle === "preamp"
        width: parent.width

        // ---------- Hero: mark · state · battery percentage ----------
        Section {
          Item {
            width: parent.width
            height: Math.max(heroMark.height, heroText.implicitHeight, heroPercent.height)

            Text {
              id: heroMark
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              color: pal.fg
              font.family: Style.font.family
              font.pixelSize: 24
              renderType: Text.NativeRendering
              text: root.batteryIcon()
            }

            Column {
              id: heroText
              anchors.left: heroMark.right
              anchors.leftMargin: 12
              anchors.right: heroPercent.left
              anchors.rightMargin: 8
              anchors.verticalCenter: parent.verticalCenter
              spacing: 1

              PText {
                width: parent.width
                elide: Text.ElideRight
                color: pal.fg
                font.pixelSize: 14
                text: "Auto CPU Freq"
              }

              PText {
                id: heroStatus
                width: parent.width
                elide: Text.ElideRight
                color: pal.mu
                font.pixelSize: 12
                text: root.heroStatusText.toUpperCase()
              }
            }

            PText {
              id: heroPercent
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              color: pal.fg
              font.pixelSize: 28
              text: root.batteryInfo.percentage || "—"
            }
          }
        }
        Rule { color: pal.ln }

        // ---------- Battery ----------
        Section {
          spacing: 8

          Item {
            width: parent.width
            height: 16
            PText {
              font.pixelSize: 12
              color: pal.mu
              text: "battery"
            }
            PText {
              anchors.right: parent.right
              color: pal.fg
              text: root.chargeThresholdActive ? "holding" : root.rateText
            }
          }

          LineBar {
            width: parent.width
            pal: pal
            fraction: root.batteryFraction
            fill: root.batteryFlowIdle ? pal.mu : (root.discharging ? pal.yl : pal.ac)
          }

          Row {
            width: parent.width
            spacing: 20

            Column {
              width: (parent.width - parent.spacing) / 2
              spacing: 4
              InfoPair { label: "Battery size"; value: root.batteryInfo.size || "" }
              InfoPair {
                visible: root.healthText !== ""
                label: "Battery health"
                value: root.healthText
              }
              InfoPair { label: "Charge cycles"; value: root.batteryInfo.cycles || "—" }
            }

            Column {
              width: (parent.width - parent.spacing) / 2
              spacing: 4
              InfoPair {
                label: root.chargeThresholdActive ? "Charge limit" : (root.discharging ? "Time left" : "Time to full")
                value: root.chargeThresholdActive ? (root.batteryInfo.threshold || "-")
                  : (root.discharging ? root.timeLeftText : root.timeToFullText)
              }
              InfoPair {
                label: root.chargeThresholdActive ? "Battery state" : (root.discharging ? "Discharging" : "Charging")
                value: root.chargeThresholdActive ? "Holding" : root.rateText
              }

              // Last sleep's drain, with the full breakdown on hover. Hidden
              // when the sleep hook has not recorded a session yet.
              Item {
                visible: root.sleepShort !== ""
                width: parent.width
                implicitHeight: sleepPair.implicitHeight

                InfoPair {
                  id: sleepPair
                  label: "Last sleep"
                  value: root.sleepShort
                  valueColor: root.sleepLowS0ix ? pal.rd : pal.fg
                }

                MouseArea {
                  id: sleepMouse
                  anchors.fill: parent
                  hoverEnabled: true
                }

                PanelToolTip {
                  visible: root.sleepTooltip !== "" && sleepMouse.containsMouse
                  text: root.sleepTooltip
                  fontFamily: root.barFont
                }
              }
            }
          }
        }
        Rule { color: pal.ln }

        // ---------- auto-cpufreq ----------
        Section {
          spacing: 10

          PText {
            width: parent.width
            font.pixelSize: 12
            color: pal.mu
            text: "auto-cpufreq"
          }

          InfoPair {
            label: "Daemon"
            value: root.installed
              ? Model.daemonLabel(root.st.installed || "0", root.st.active || "0") + (root.version ? " · v" + root.version : "")
              : "Not installed"
          }

          Row {
            id: modeRow
            width: parent.width
            spacing: 6
            readonly property real cellWidth: root.modes.length > 0
              ? (width - spacing * (root.modes.length - 1)) / root.modes.length
              : 0

            Repeater {
              model: root.modes
              Chip {
                required property var modelData
                required property int index
                width: modeRow.cellWidth
                option: modelData
                isSelected: root.force === modelData.id
                cursorHere: root.cursorActive && root.modeIndex === index
                onHoveredChanged: if (hovered) {
                  root.cursorActive = true
                  root.modeIndex = index
                }
                onPicked: root.setMode(modelData.id)
              }
            }
          }

          InfoPair { label: "Turbo"; value: Model.pretty(root.st.turbo) }

          Row {
            id: turboRow
            width: parent.width
            spacing: 6
            readonly property real cellWidth: root.turboModes.length > 0
              ? (width - spacing * (root.turboModes.length - 1)) / root.turboModes.length
              : 0

            Repeater {
              model: root.turboModes
              Chip {
                required property var modelData
                width: turboRow.cellWidth
                option: modelData
                isSelected: root.turboOverride === modelData.id
                onPicked: root.setTurbo(modelData.id)
              }
            }
          }

          InfoPair { label: "Governor"; value: Model.pretty(root.st.governor) }
          InfoPair { label: "EPP"; value: Model.pretty(root.st.epp) }
          InfoPair { label: "Platform"; value: Model.pretty(root.st.platform_profile) }

          PText {
            visible: !root.installed
            width: parent.width
            color: pal.mu
            font.pixelSize: 12
            wrapMode: Text.WordWrap
            text: "Install the daemon with extras/install.sh to take over the governor."
          }
        }
        Rule { color: pal.ln }

        // ---------- Actions ----------
        Section {
          spacing: 9

          Row {
            width: parent.width
            spacing: 8

            ActionButton {
              width: (parent.width - parent.spacing) / 2
              label: "Live stats"
              onClicked: { root.openTerminal("stats"); root.close() }
            }

            ActionButton {
              width: (parent.width - parent.spacing) / 2
              label: "Monitor"
              enabled: root.installed
              onClicked: { root.openTerminal("monitor"); root.close() }
            }
          }
        }
      }

      // ---------- Clean: compact, native Omarchy layout ----------
      // Same data, fewer things on screen: battery state, charge level, the
      // two pickers that change behavior, and the daemon's own status.
      Column {
        id: cleanColumn
        visible: root.popoverStyle === "clean"
        x: 14
        y: Style.spacing.panelGap
        width: parent.width - 28
        spacing: Style.spacing.panelGap

        // Battery icon · title/state · percentage
        Item {
          width: parent.width
          implicitHeight: Math.max(cleanIcon.implicitHeight, cleanLabels.implicitHeight, cleanPercent.implicitHeight)

          Text {
            id: cleanIcon
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
            text: root.batteryIcon()
            color: root.barFg
            font.family: root.barFont
            font.pixelSize: Style.font.display
          }

          Column {
            id: cleanLabels
            anchors.left: cleanIcon.right
            anchors.leftMargin: Style.space(14)
            anchors.right: cleanPercent.left
            anchors.rightMargin: Style.space(10)
            anchors.verticalCenter: parent.verticalCenter
            spacing: Style.space(2)

            Text {
              width: parent.width
              text: "Battery"
              color: root.barFg
              font.family: root.barFont
              font.pixelSize: Style.font.title
              font.bold: true
              elide: Text.ElideRight
            }

            Text {
              width: parent.width
              text: (root.chargeThresholdActive
                ? (String(root.batteryInfo.threshold || "").trim() !== ""
                  ? "Holding at " + root.batteryInfo.threshold
                  : "Holding")
                : root.modeLabel()).toUpperCase()
              color: Qt.darker(root.barFg, 1.4)
              font.family: root.barFont
              font.pixelSize: Style.font.caption
              font.bold: true
              font.letterSpacing: 1.2
              elide: Text.ElideRight
            }
          }

          Text {
            id: cleanPercent
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.batteryInfo.percentage || "—"
            color: root.barFg
            font.family: root.barFont
            font.pixelSize: Style.font.displayLarge
            font.bold: true
          }
        }

        // Charge level
        Item {
          width: parent.width
          implicitHeight: Style.space(4)

          Rectangle {
            id: cleanTrack
            anchors.fill: parent
            radius: height / 2
            color: Qt.rgba(root.barFg.r, root.barFg.g, root.barFg.b, 0.12)
          }

          Rectangle {
            id: cleanFill
            anchors.left: cleanTrack.left
            anchors.verticalCenter: cleanTrack.verticalCenter
            height: cleanTrack.height
            radius: cleanTrack.radius
            color: root.barFg
            width: Math.max(cleanTrack.height, cleanTrack.width * root.batteryFraction)
            Behavior on width {
              NumberAnimation { duration: Style.duration(320); easing.type: Easing.OutCubic }
            }

            // Subtle pulse while charging — visible signal that energy is
            // flowing in, as the built-in power panel does.
            SequentialAnimation on opacity {
              running: root.charging && !root.fullyCharged && root.opened && !Style.reduceMotion
              loops: Animation.Infinite
              alwaysRunToEnd: true
              NumberAnimation { from: 1.0; to: 0.55; duration: Style.duration(950); easing.type: Easing.InOutSine }
              NumberAnimation { from: 0.55; to: 1.0; duration: Style.duration(950); easing.type: Easing.InOutSine }
            }
          }
        }

        // Time and flow
        Column {
          width: parent.width
          spacing: Style.spacing.labelGap

          CleanPair {
            label: "Time left"
            value: root.timeLeftText
          }

          CleanPair {
            label: "Time to full"
            value: root.timeToFullText
          }

          CleanPair {
            label: "Rate"
            value: root.rateText
          }

          CleanPair {
            visible: root.healthText !== ""
            label: "Health"
            value: root.healthText
          }
        }

        // Last 24 hours, from the shell's battery service: one column per
        // hour for the charge level, a strip for the time on external power,
        // and the hour's numbers on hover.
        PanelSeparator {
          visible: root.usageMeasured
          foreground: root.barFg
        }

        Column {
          visible: root.usageMeasured
          width: parent.width
          spacing: Style.spacing.xl

          PanelSectionHeader {
            text: "BATTERY HISTORY"
            foreground: root.barFg
            fontFamily: root.barFont
          }

          Item {
            id: historyChart
            width: parent.width
            implicitHeight: levelHeight + Style.space(3) + stripHeight

            readonly property real slot: width / 24
            readonly property int levelHeight: Style.space(36)
            readonly property int stripHeight: Style.space(3)
            readonly property int hoveredIndex: chartMouse.containsMouse
              ? Math.max(0, Math.min(23, Math.floor(chartMouse.mouseX / slot))) : -1
            readonly property var hovered: hoveredIndex >= 0
              ? root.usage.columns[hoveredIndex] : null

            Repeater {
              model: root.usage.columns

              Item {
                id: hourColumn
                required property var modelData
                required property int index

                x: Math.round(index * historyChart.slot)
                width: Math.round((index + 1) * historyChart.slot) - x - 1
                height: historyChart.implicitHeight

                Rectangle {
                  visible: historyChart.hoveredIndex === hourColumn.index
                  x: -1
                  y: -Style.space(2)
                  width: parent.width + 2
                  height: parent.height + Style.space(4)
                  radius: Style.space(2)
                  color: Qt.rgba(root.barFg.r, root.barFg.g, root.barFg.b, 0.14)
                }

                Rectangle {
                  visible: hourColumn.modelData.level >= 0
                  width: parent.width
                  height: Math.max(1, Math.round(historyChart.levelHeight
                    * hourColumn.modelData.level / 100))
                  y: historyChart.levelHeight - height
                  radius: 1
                  color: root.barFg
                  opacity: hourColumn.modelData.measured ? 0.9 : 0.3
                }

                Rectangle {
                  y: historyChart.implicitHeight - height
                  width: parent.width
                  height: historyChart.stripHeight
                  color: Qt.rgba(root.barFg.r, root.barFg.g, root.barFg.b, 0.12)

                  Rectangle {
                    width: Math.round(parent.width * hourColumn.modelData.plugged / 3600)
                    height: parent.height
                    color: Style.selectedStateColor(root.barFg, Color.accent)
                  }
                }
              }
            }

            MouseArea {
              id: chartMouse
              anchors.fill: parent
              hoverEnabled: true
            }

            // An in-scene label rather than a ToolTip popup: a popup over the
            // chart takes the pointer hover away from the MouseArea and the
            // label flickers. Styled from the theme's tooltip tokens.
            Rectangle {
              id: historyTip
              visible: historyChart.hovered !== null
              width: historyTipLabel.implicitWidth + Style.spacing.controlPaddingX * 2
              height: historyTipLabel.implicitHeight + Style.spacing.controlPaddingY * 2
              x: Math.max(0, Math.min(historyChart.width - width,
                (historyChart.hoveredIndex + 0.5) * historyChart.slot - width / 2))
              y: -height - Style.space(6)
              radius: Style.cornerRadius
              color: Color.tooltip.background
              border.width: Style.normalBorderWidth
              border.color: Color.tooltip.border

              Text {
                id: historyTipLabel
                anchors.centerIn: parent
                text: root.usageTooltip(historyChart.hovered)
                textFormat: Text.PlainText
                color: Color.tooltip.text
                font.family: root.barFont
                font.pixelSize: Style.font.bodySmall
              }
            }
          }

          Row {
            width: parent.width
            spacing: Style.space(20)

            CleanPair {
              width: (parent.width - parent.spacing) / 2
              label: "Screen on (24h)"
              value: root.usageScreenText
            }

            CleanPair {
              width: (parent.width - parent.spacing) / 2
              label: "Used (24h)"
              value: root.usageUsedText
            }
          }
        }

        PanelSeparator { foreground: root.barFg }

        // Governor override
        Column {
          width: parent.width
          spacing: Style.spacing.xl

          PanelSectionHeader {
            text: "POWER MODE"
            foreground: root.barFg
            fontFamily: root.barFont
          }

          Segmented {
            width: parent.width
            options: root.modes
            value: root.force
            cursorIndex: root.cursorActive ? root.modeIndex : -1
            onPicked: function(id) { root.setMode(id) }
            onHoveredIndex: function(index) {
              root.cursorActive = true
              root.modeIndex = index
            }
          }
        }

        // Turbo policy
        Column {
          width: parent.width
          spacing: Style.spacing.xl

          PanelSectionHeader {
            text: "TURBO BOOST"
            foreground: root.barFg
            fontFamily: root.barFont
          }

          Segmented {
            width: parent.width
            options: root.turboModes
            value: root.turboOverride
            onPicked: function(id) { root.setTurbo(id) }
          }
        }

        PanelSeparator { foreground: root.barFg }

        // Daemon state
        CleanPair {
          label: "auto-cpufreq" + (root.version ? " " + root.version : "")
          value: root.installed ? (root.daemonActive ? "Running" : "Stopped") : "Not installed"
        }

        Text {
          visible: !root.installed
          width: parent.width
          text: "Run extras/install.sh to install the daemon and enable these controls."
          color: Qt.darker(root.barFg, 1.4)
          font.family: root.barFont
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.WordWrap
        }
      }
    }
  }

  component Rule: Rectangle {
    width: parent ? parent.width : 0
    height: 1
  }

  // A block with the popover's 14 px side inset and its own vertical padding,
  // split from the next one by a hairline, as preamp lays out its sections.
  component Section: Item {
    default property alias content: inner.data
    property real spacing: 0
    property real padY: 12
    width: parent ? parent.width : 0
    height: inner.implicitHeight + padY * 2

    Column {
      id: inner
      x: 14
      y: parent.padY
      width: parent.width - 28
      spacing: parent.spacing
    }
  }

  // Pick-one chip. Filled with the accent when chosen, a hairline border
  // otherwise, and the border brightens while the keyboard or pointer is here.
  component Chip: Rectangle {
    id: chip

    property var option: null
    property bool isSelected: false
    property bool cursorHere: false
    readonly property bool hovered: area.containsMouse

    signal picked()

    height: 24
    radius: Style.cornerRadius
    color: chip.isSelected ? pal.ac : "transparent"
    border.width: 1
    border.color: chip.isSelected ? pal.ac : (chip.cursorHere || chip.hovered ? pal.fg : pal.ln)

    PText {
      anchors.centerIn: parent
      color: chip.isSelected ? pal.bg : pal.fg
      text: chip.option ? String(chip.option.label) : ""
    }

    MouseArea {
      id: area
      anchors.fill: parent
      hoverEnabled: true
      cursorShape: Qt.PointingHandCursor
      onClicked: chip.picked()
    }
  }

  component ActionButton: Rectangle {
    id: act

    property string label: ""
    signal clicked()
    height: 24
    radius: Style.cornerRadius
    color: "transparent"
    border.width: 1
    border.color: !act.enabled ? pal.ln : (area.containsMouse ? pal.fg : pal.ln)

    PText {
      anchors.centerIn: parent
      color: act.enabled ? pal.fg : pal.mu
      text: act.label
    }

    MouseArea {
      id: area
      anchors.fill: parent
      hoverEnabled: true
      enabled: act.enabled
      cursorShape: Qt.PointingHandCursor
      onClicked: act.clicked()
    }
  }

  // Equal-width row of native Omarchy buttons. The clean style uses it for
  // the governor and turbo pickers so they match the rest of the shell.
  component Segmented: Row {
    id: seg

    property var options: []
    property string value: ""
    property int cursorIndex: -1

    signal picked(string id)
    signal hoveredIndex(int index)

    spacing: Style.spacing.md
    readonly property real cellWidth: options.length > 0
      ? (width - spacing * (options.length - 1)) / options.length
      : 0

    // The theme's selected-border color, with the alpha already applied.
    readonly property color selectedBorderColor: Border.controlSpec(
      "selected", root.barFg, Color.accent).color

    Repeater {
      model: seg.options

      delegate: Item {
        id: cell
        required property var modelData
        required property int index

        width: seg.cellWidth
        height: chip.implicitHeight

        // The kit's selected fill is deliberately subtle. Lift it a little
        // so the current option is obvious at a glance without going full
        // accent.
        Rectangle {
          anchors.fill: parent
          radius: Style.cornerRadius
          visible: chip.selected
          color: Qt.rgba(root.barFg.r, root.barFg.g, root.barFg.b, 0.12)
        }

        Button {
          id: chip
          anchors.fill: parent
          text: String(cell.modelData.label)
          iconText: String(cell.modelData.icon || "")
          iconSize: Style.font.bodySmall
          fontSize: Style.font.bodySmall
          fontFamily: root.barFont
          foreground: root.barFg
          background: "transparent"
          bordered: true
          selected: seg.value === String(cell.modelData.id)
          hasCursor: seg.cursorIndex === cell.index
          horizontalPadding: Style.spacing.controlPaddingX
          verticalPadding: Style.spacing.controlPaddingY + Style.space(2)
          onClicked: seg.picked(String(cell.modelData.id))
          onHovered: function(hovered) { if (hovered) seg.hoveredIndex(cell.index) }
        }

        // The theme ships selected-border-width = 0, so the kit paints no
        // outline on a selected button. Force a hairline in the theme's
        // selected-border color, over the hover/focus border the Button draws.
        BorderSurface {
          anchors.fill: parent
          radius: Style.cornerRadius
          visible: chip.selected
          color: "transparent"
          borderSpec: Border.flat(seg.selectedBorderColor, 1)
        }
      }
    }
  }

  // Label on the left, value on the right, as the built-in panels pair them.
  component CleanPair: Row {
    id: pair

    property string label: ""
    property string value: ""

    width: parent ? parent.width : 0
    spacing: Style.space(8)

    Text {
      id: pairLabel
      text: pair.label
      color: root.barFg
      opacity: 0.6
      font.family: root.barFont
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
    }

    Item {
      width: Math.max(0, pair.width - pairLabel.implicitWidth - pairValue.implicitWidth - pair.spacing * 2)
      height: 1
    }

    Text {
      id: pairValue
      text: pair.value
      color: root.barFg
      font.family: root.barFont
      font.pixelSize: Style.font.bodySmall
      elide: Text.ElideRight
    }
  }

  component InfoPair: Item {
    property string label: ""
    property string value: ""
    property color valueColor: pal.fg

    width: parent ? parent.width : 0
    height: Math.max(labelText.implicitHeight, valueText.implicitHeight)

    PText {
      id: labelText
      anchors.left: parent.left
      anchors.verticalCenter: parent.verticalCenter
      color: pal.mu
      font.pixelSize: 12
      text: parent.label
    }

    PText {
      id: valueText
      anchors.right: parent.right
      anchors.verticalCenter: parent.verticalCenter
      width: Math.max(0, parent.width - labelText.implicitWidth - 16)
      horizontalAlignment: Text.AlignRight
      elide: Text.ElideRight
      color: parent.valueColor
      font.pixelSize: 12
      text: parent.value
    }
  }
}
