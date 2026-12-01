.pragma library

// ---------------------------------------------------------------------------
// Battery helpers — ported from the built-in omarchy.power widget.
// ---------------------------------------------------------------------------

function clampIndex(index, length) {
  if (length <= 0) return 0
  return Math.max(0, Math.min(length - 1, index))
}

function selectProfileIndex(index, delta, list) {
  var values = Array.isArray(list) ? list : []
  if (values.length === 0) return 0
  return clampIndex(index + delta, values.length)
}

function parseKeyValue(raw) {
  var next = {}
  var lines = String(raw || "").split("\n")
  for (var i = 0; i < lines.length; i++) {
    var idx = lines[i].indexOf("\t")
    if (idx <= 0) continue
    next[lines[i].substring(0, idx)] = lines[i].substring(idx + 1).trim()
  }
  return next
}

function batteryFraction(device) {
  return device && device.isPresent ? Math.max(0, Math.min(1, device.percentage)) : 0
}

// rateFresh is false while the charge rate still dates from before external
// power arrived. A battery that reports its rate every half minute reads
// "charging at 0 W" until then, which is not a threshold holding it.
// limitState is the script's limit_state ("on"/"off"/"once"), so an
// explicitly disabled limit never reads as holding.
function chargeThresholdActive(device, onBattery, states, rateFresh, limitState) {
  var d = device || {}
  var s = states || {}
  if (!(d && d.isPresent && !onBattery)) return false

  var fraction = batteryFraction(d)
  if (d.state === s.Discharging) return false
  if (d.state === s.PendingCharge) return true
  if (d.state === s.FullyCharged && fraction < 0.99) return true
  if (d.state !== s.Charging || fraction >= 0.99) return false
  if (rateFresh === false) return false
  if (limitState === "off" || limitState === "once") return false

  return Number(d.changeRate || 0) <= 0.2 || Number(d.timeToFull || 0) >= 8 * 60 * 60
}

function batteryIcon(device, onBattery, states, rateFresh, limitState) {
  var d = device || {}
  if (!d.isPresent) return ""

  // fw13-hyprland battery glyphs: Font Awesome battery-empty → battery-full
  // (carried by the Nerd Font), with a bolt while charging.
  var levels = ["\uf244", "\uf243", "\uf242", "\uf241", "\uf240"]
  var chargingGlyph = "\uf0e7"
  var index = Math.max(0, Math.min(4, Math.round((Number(d.percentage) || 0) * 4)))
  var threshold = chargeThresholdActive(d, onBattery, states, rateFresh, limitState)

  if (threshold) return levels[index]
  if (d.state === states.FullyCharged) return levels[4]
  if (!onBattery) return chargingGlyph
  return levels[index]
}

function modeLabel(device, onBattery, states, rateFresh, limitState) {
  var d = device || {}
  if (!d.isPresent) return ""

  var percentage = d.isPresent ? d.percentage : 0
  if (chargeThresholdActive(d, onBattery, states, rateFresh, limitState)) return "Threshold"
  if (onBattery) return "On battery"
  if (!onBattery && percentage >= 1) return "Fully charged"
  return "Charging"
}

// ---------------------------------------------------------------------------
// Sleep telemetry written by the system sleep hook and reported by
// omarchy-battery-status. Empty strings when there is nothing to show, so the
// row can stay hidden on machines that do not log it.
// ---------------------------------------------------------------------------

function sleepDrainShort(batteryInfo) {
  var info = batteryInfo || {}
  if (!info.sleep_duration) return ""
  if (info.sleep_drain_pct_hr) return String(info.sleep_drain_pct_hr)
  if (info.sleep_drain_w) return String(info.sleep_drain_w)
  return String(info.sleep_duration)
}

function sleepDrainTooltip(batteryInfo) {
  var info = batteryInfo || {}
  if (!info.sleep_duration) return ""
  var parts = [String(info.sleep_duration)]
  if (info.sleep_drain_pct) parts.push("−" + info.sleep_drain_pct)
  if (info.sleep_drain_pct_hr) parts.push(String(info.sleep_drain_pct_hr))
  if (info.sleep_drain_w) parts.push(String(info.sleep_drain_w))
  if (info.sleep_mode === "s2idle" && info.sleep_s0ix) parts.push("S0ix " + info.sleep_s0ix)
  return parts.join(" · ")
}

function sleepLowS0ix(batteryInfo) {
  var info = batteryInfo || {}
  if (info.sleep_mode !== "s2idle" || !info.sleep_s0ix) return false
  var n = parseFloat(String(info.sleep_s0ix).replace("%", ""))
  return !isNaN(n) && n < 80
}

// ---------------------------------------------------------------------------
// auto-cpufreq helpers.
// ---------------------------------------------------------------------------

// Governor-override picker. "auto" clears the override (daemon decides),
// "powersave"/"performance" pin the governor via `auto-cpufreq --force`.
var MODES = [
  { id: "auto", label: "Auto", icon: "󰊚" },
  { id: "powersave", label: "Saver", icon: "󰌪" },
  { id: "performance", label: "Perf", icon: "󰓅" }
]

var TURBO_MODES = [
  { id: "auto", label: "Auto" },
  { id: "never", label: "Never" },
  { id: "always", label: "Always" }
]

function modes() {
  return MODES.slice()
}

function turboModes() {
  return TURBO_MODES.slice()
}

// The service reports force as "auto" | "powersave" | "performance".
function modeIndex(force) {
  for (var i = 0; i < MODES.length; i++)
    if (MODES[i].id === force) return i
  return 0
}

function turboIndex(override) {
  for (var i = 0; i < TURBO_MODES.length; i++)
    if (TURBO_MODES[i].id === override) return i
  return 0
}

function modeIcon(id) {
  for (var i = 0; i < MODES.length; i++)
    if (MODES[i].id === id) return MODES[i].icon
  return "󰊚"
}

// Human-friendly governor/EPP/platform strings.
function pretty(value) {
  var v = String(value === undefined || value === null ? "" : value).trim()
  if (v === "" || v === "-") return "—"
  return v.replace(/_/g, " ").replace(/\b\w/g, function(c) { return c.toUpperCase() })
}

// ---------------------------------------------------------------------------
// Drain estimate — for batteries whose firmware exposes no current_now /
// power_now. UPower then reports a zero energy-rate and no time-to-empty, so
// the plugin measures how fast `energy` moves over a rolling window instead.
// `samples` is [{ t: ms, e: Wh }] in time order.
// ---------------------------------------------------------------------------

function energyTrend(samples, now, minSpanMs) {
  var list = Array.isArray(samples) ? samples : []
  if (list.length < 2) return null
  var last = list[list.length - 1]
  if (!last || !(Number(last.e) > 0)) return null

  var span = Math.max(0, Number(minSpanMs) || 0)
  var base = null
  for (var i = 0; i < list.length; i++) {
    if (now - list[i].t >= span) {
      base = list[i]
      break
    }
  }
  if (!base) return null

  var hours = (now - base.t) / 3600000
  var delta = Number(last.e) - Number(base.e)
  if (!(hours > 0) || !(Math.abs(delta) > 0)) return null

  // Below roughly 0.1 W the reading is noise, not a trend.
  var watts = Math.abs(delta) / hours
  if (!(watts > 0.1)) return null
  return { watts: watts, rising: delta > 0 }
}

function formatHours(hours) {
  var value = Number(hours)
  if (!(value > 0) || !isFinite(value)) return ""
  var minutes = Math.round(value * 60)
  if (minutes < 1) return "<1m"
  if (minutes < 60) return minutes + "m"
  var h = Math.floor(minutes / 60)
  var m = minutes % 60
  return m === 0 ? h + "h" : h + "h " + m + "m"
}

function daemonLabel(installed, active) {
  if (installed !== "1") return "Not installed"
  return active === "1" ? "Running" : "Stopped"
}

if (typeof module !== "undefined") {
  module.exports = {
    clampIndex: clampIndex,
    selectProfileIndex: selectProfileIndex,
    parseKeyValue: parseKeyValue,
    batteryFraction: batteryFraction,
    chargeThresholdActive: chargeThresholdActive,
    batteryIcon: batteryIcon,
    modeLabel: modeLabel,
    sleepDrainShort: sleepDrainShort,
    sleepDrainTooltip: sleepDrainTooltip,
    sleepLowS0ix: sleepLowS0ix,
    modes: modes,
    turboModes: turboModes,
    modeIndex: modeIndex,
    turboIndex: turboIndex,
    modeIcon: modeIcon,
    pretty: pretty,
    energyTrend: energyTrend,
    formatHours: formatHours,
    daemonLabel: daemonLabel
  }
}
