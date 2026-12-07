import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

Panel {
  id: root
  moduleName: "omarchy-ai-sentinel"
  manageIpc: false

  Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n")
  }

  property var anchorItem: null
  property var hostWidget: null
  property var parentWidget: null
  readonly property var barIdentity: hostWidget || root

  property var aiData: ({
    "status": "idle",
    "badge_text": "AI",
    "server_count": 0,
    "gpu_available": true,
    "gpu_name": "",
    "gpu_temp_c": null,
    "gpu_power_w": null,
    "total_ai_vram_gb": "0 MB",
    "system_vram_gb": "0 GB",
    "gpu_used_gb": "0 GB",
    "gpu_free_gb": "0 GB",
    "gpu_total_gb": "0 GB",
    "gpu_used_pct": 0,
    "ai_vram_pct": 0,
    "system_vram_pct": 0,
    "free_vram_pct": 100,
    "gpu_compute_pct": 0,
    "is_warning": false,
    "ram_total_gb": "0 GB",
    "ram_used_gb": "0 GB",
    "ram_free_gb": "0 GB",
    "total_ai_ram_gb": "0 MB",
    "system_ram_gb": "0 GB",
    "ram_used_pct": 0,
    "ai_ram_pct": 0,
    "system_ram_pct": 0,
    "free_ram_pct": 100,
    "is_ram_warning": false,
    "fit_recommendation": "Checking VRAM...",
    "presets": [],
    "servers": [],
    "recent_events": []
  })

  property bool isSamplerRefreshing: false
  property var pendingStops: ({})
  property bool releasingAll: false
  property string launchingPresetId: ""
  property string pendingLaunchPresetId: ""
  property string toastMessage: ""
  property bool toastIsError: false
  property bool showAddPresetForm: false
  property var ctlQueue: []
  property string activeCtlFallback: ""
  property string activeCtlKind: ""
  property string activeCtlTarget: ""

  readonly property string ctlPath: Qt.resolvedUrl("scripts/ai-ctl.py").toString().replace(/^(qs|file):\/\//, "")

  function getRounding(r) {
    return Style.cornerRadius > 0 ? Math.min(Style.cornerRadius, Style.space(r)) : Style.space(r)
  }

  function readyServerCount() {
    var servers = root.aiData.servers || []
    var count = 0
    for (var i = 0; i < servers.length; i++) {
      if (servers[i].health_status === "ready") count++
    }
    return count
  }

  function showToast(msg, isError) {
    root.toastIsError = isError === true
    root.toastMessage = msg
    toastTimer.restart()
  }

  Timer {
    id: toastTimer
    interval: 2800
    repeat: false
    onTriggered: {
      root.toastMessage = ""
      root.toastIsError = false
    }
  }

  Timer {
    id: launchConfirmTimer
    interval: 5000
    repeat: false
    onTriggered: root.pendingLaunchPresetId = ""
  }

  function open() {
    root.controller.show()
    root.refresh()
  }

  function close() {
    root.showAddPresetForm = false
    root.controller.hide()
  }

  function toggle() {
    if (root.opened) {
      root.close()
    } else {
      root.open()
    }
  }

  function switchPanel(direction) {
    if (root.bar && typeof root.bar.switchPanelFrom === "function")
      return root.bar.switchPanelFrom(root.hostWidget || root, direction)
    return false
  }

  function refresh() {
    if (root.parentWidget && typeof root.parentWidget.refresh === "function") {
      root.parentWidget.refresh()
    }
  }

  function triggerBurstRefresh() {
    root.refresh()
    burstTimer1.restart()
    burstTimer2.restart()
    burstTimer3.restart()
    burstTimer4.restart()
  }

  Timer {
    id: burstTimer1
    interval: 220
    repeat: false
    onTriggered: root.refresh()
  }

  Timer {
    id: burstTimer2
    interval: 600
    repeat: false
    onTriggered: root.refresh()
  }

  Timer {
    id: burstTimer3
    interval: 1200
    repeat: false
    onTriggered: {
      root.refresh()
      root.releasingAll = false
      root.launchingPresetId = ""
    }
  }

  Timer {
    id: burstTimer4
    interval: 2400
    repeat: false
    onTriggered: {
      root.refresh()
      root.pendingStops = ({})
    }
  }

  function enqueueCtl(args, kind, targetKey, fallbackMsg) {
    var job = {
      "args": args,
      "kind": kind || "",
      "target": targetKey || "",
      "fallback": fallbackMsg || ""
    }
    if (ctlProcess.running) {
      var q = root.ctlQueue.slice()
      q.push(job)
      root.ctlQueue = q
    } else {
      runCtlJob(job)
    }
  }

  function runCtlJob(job) {
    root.activeCtlKind = job.kind
    root.activeCtlTarget = job.target
    root.activeCtlFallback = job.fallback
    ctlProcess.command = ["python3", root.ctlPath].concat(job.args)
    ctlProcess.running = true
  }

  Process {
    id: ctlProcess
    property string stdoutText: ""
    property string stderrText: ""

    stdout: StdioCollector {
      waitForEnd: true
      onStreamFinished: ctlProcess.stdoutText = text.trim()
    }
    stderr: StdioCollector {
      waitForEnd: true
      onStreamFinished: ctlProcess.stderrText = text.trim()
    }

    onExited: function(exitCode, exitStatus) {
      var outLines = ctlProcess.stdoutText ? ctlProcess.stdoutText.split("\n") : []
      var errLines = ctlProcess.stderrText ? ctlProcess.stderrText.split("\n") : []
      var msg = outLines.length > 0 ? outLines[outLines.length - 1].trim() : ""
      if (!msg && errLines.length > 0) msg = errLines[errLines.length - 1].trim()
      if (!msg) msg = root.activeCtlFallback

      if (exitCode !== 0) {
        root.showToast(msg || "Action failed", true)
        if (root.activeCtlKind === "start") root.launchingPresetId = ""
        if (root.activeCtlKind === "stop-all") root.releasingAll = false
        if (root.activeCtlKind === "stop" && root.activeCtlTarget) {
          var p = Object.assign({}, root.pendingStops)
          delete p[root.activeCtlTarget]
          root.pendingStops = p
        }
      } else {
        if (msg) root.showToast(msg, false)
        if (root.activeCtlKind === "start") root.launchingPresetId = ""
        if (root.activeCtlKind === "add-preset") {
          root.showAddPresetForm = false
          presetNameInput.text = ""
          presetPatternInput.text = ""
          presetCmdInput.text = ""
          presetBudgetInput.text = ""
          presetContextInput.text = ""
        }
      }

      ctlProcess.stdoutText = ""
      ctlProcess.stderrText = ""
      root.triggerBurstRefresh()

      if (root.ctlQueue.length > 0) {
        var next = root.ctlQueue[0]
        root.ctlQueue = root.ctlQueue.slice(1)
        Qt.callLater(function() { root.runCtlJob(next) })
      }
    }
  }

  function isPendingStop(targetId) {
    return root.releasingAll || (root.pendingStops && root.pendingStops[String(targetId)] === true)
  }

  function stopServer(targetId) {
    var key = String(targetId)
    var p = Object.assign({}, root.pendingStops)
    p[key] = true
    root.pendingStops = p

    root.showToast(strings.t("stopping", "Stopping...") + " " + key, false)
    root.enqueueCtl(["stop", key], "stop", key, "Stopped " + key)
  }

  function stopAll() {
    root.releasingAll = true
    root.showToast(strings.t("releasingAll", "Liberating VRAM & Stopping All AI..."), false)
    root.enqueueCtl(["stop-all"], "stop-all", "", "VRAM released")
  }

  function startEngine(preset) {
    if (!preset) return
    if (preset.is_active === true) {
      root.showToast(preset.name + " " + strings.t("alreadyRunning", "is already running"), false)
      return
    }
    var overBudget = preset.gpu_budget_mib > 0 && root.aiData.gpu_available === true && preset.gpu_budget_mib > (root.aiData.gpu_free_mib || 0)
    var force = overBudget && root.pendingLaunchPresetId === preset.id
    if (overBudget && !force) {
      root.pendingLaunchPresetId = preset.id
      launchConfirmTimer.restart()
      root.showToast(strings.t("budgetWarning", "Profile budget exceeds free VRAM. Click again to launch anyway."), true)
      return
    }
    launchConfirmTimer.stop()
    root.pendingLaunchPresetId = ""
    root.launchingPresetId = preset.id
    root.showToast(strings.t("starting", "Starting...") + " " + preset.name, false)
    root.enqueueCtl(force ? ["start", preset.id, "--force"] : ["start", preset.id], "start", preset.id, "Started " + preset.name)
  }

  function addPreset(id, name, pattern, cmd, budget, context) {
    root.enqueueCtl(["add-preset", id, name, pattern, cmd, budget || "0", context || "0"], "add-preset", id, "Added preset: " + name)
  }

  function submitAddPreset() {
    var n = presetNameInput.text.trim()
    var pat = presetPatternInput.text.trim()
    var c = presetCmdInput.text.trim()
    var budget = presetBudgetInput.text.trim() || "0"
    var context = presetContextInput.text.trim() || "0"
    if (!n || !c) {
      root.showToast(strings.t("fillPresetFields", "Enter a preset name and command"), true)
      return
    }
    var id = n.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "")
    if (!id) id = "custom-preset"
    if (!/^\d+$/.test(budget) || !/^\d+$/.test(context)) {
      root.showToast(strings.t("numericPresetFields", "GPU budget and context must be whole numbers"), true)
      return
    }
    root.addPreset(id, n, pat, c, budget, context)
    keyCatcher.forceActiveFocus()
  }

  function removePreset(id) {
    root.enqueueCtl(["remove-preset", id], "remove-preset", id, "Removed preset: " + id)
  }

  function copyToClipboard(url) {
    root.enqueueCtl(["copy", url], "copy", url, "Copied: " + url)
  }

  function copyDiagnostics() {
    root.enqueueCtl(["copy-diagnostics"], "copy-diagnostics", "", strings.t("diagnosticsCopied", "Diagnostics copied"))
  }

  KeyboardPanel {
    id: panel
    anchorItem: root.anchorItem
    owner: root.barIdentity
    bar: root.bar
    open: root.opened
    focusTarget: keyCatcher
    contentWidth: panel.fittedContentWidth(Style.space(440))
    contentHeight: panel.fittedContentHeight(mainColumn.implicitHeight, Style.space(720))

    PanelKeyCatcher {
      id: keyCatcher
      anchors.fill: parent
      blocked: presetNameInput.activeFocus || presetPatternInput.activeFocus || presetCmdInput.activeFocus || presetBudgetInput.activeFocus || presetContextInput.activeFocus
      onCloseRequested: {
        if (root.showAddPresetForm) {
          root.showAddPresetForm = false
        } else {
          root.close()
        }
      }
      onTabRequested: function(dir) { root.switchPanel(dir) }
      onTextKey: function(t, modifiers) {
        if (t === "r" || t === "R") {
          spinAnim.restart()
          root.triggerBurstRefresh()
        }
      }

      Flickable {
        id: scrollArea
        anchors.fill: parent
        contentWidth: width
        contentHeight: mainColumn.implicitHeight
        clip: true
        boundsBehavior: Flickable.StopAtBounds
        flickableDirection: Flickable.VerticalFlick

        WheelHandler {
          target: null
          acceptedDevices: PointerDevice.Mouse | PointerDevice.TouchPad
          onWheel: function(event) {
            var dy = event.pixelDelta.y !== 0 ? event.pixelDelta.y : (event.angleDelta.y / 120) * Style.space(60)
            scrollArea.contentY = Math.max(0, Math.min(scrollArea.contentHeight - scrollArea.height, scrollArea.contentY - dy))
          }
        }

        Column {
          id: mainColumn
          width: scrollArea.width
          spacing: Style.space(12)
          topPadding: Style.space(8)
          bottomPadding: Style.space(8)

          // ----------------- Header -----------------
          Item {
            width: parent.width
            height: Style.space(26)

            Row {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(8)

              Text {
                text: "🧠 " + strings.t("title", "AI Sentinel")
                color: Commons.Color.foreground
                font.family: Style.font.family
                font.pixelSize: Style.font.subtitle
                font.bold: true
                anchors.verticalCenter: parent.verticalCenter
              }

              Rectangle {
                visible: !!root.aiData.gpu_name && root.aiData.gpu_name.length > 0
                height: Style.space(18)
                width: gpuNameText.implicitWidth + Style.space(10)
                radius: root.getRounding(4)
                color: Util.alpha(Commons.Color.foreground, 0.08)
                border.width: 1
                border.color: Util.alpha(Commons.Color.foreground, 0.14)
                anchors.verticalCenter: parent.verticalCenter

                Text {
                  id: gpuNameText
                  textFormat: Text.PlainText
                  anchors.centerIn: parent
                  text: root.aiData.gpu_name || ""
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.78)
                }
              }
            }

            Row {
              id: headerActions
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              spacing: Style.space(6)

              PanelActionButton {
                id: refreshBtn
                iconText: "↻"
                tooltipText: strings.t("refreshTooltip", "Refresh GPU & AI Status (R)")
                onClicked: {
                  spinAnim.restart()
                  root.triggerBurstRefresh()
                }

                NumberAnimation on rotation {
                  id: spinAnim
                  from: 0
                  to: 360
                  duration: Style.duration(420)
                  easing.type: Easing.OutCubic
                  running: false
                  onStopped: refreshBtn.rotation = 0
                }
              }

              PanelActionButton {
                iconText: "▤"
                tooltipText: strings.t("copyDiagnostics", "Copy diagnostics")
                onClicked: root.copyDiagnostics()
              }
            }
          }

          // At-a-glance state: separate service availability from GPU usage.
          Rectangle {
            width: parent.width
            height: Style.space(58)
            radius: root.getRounding(9)
            color: Util.alpha(root.aiData.server_count > 0 ? Commons.Color.accent : Commons.Color.foreground, 0.09)
            border.width: 1
            border.color: Util.alpha(root.aiData.server_count > 0 ? Commons.Color.accent : Commons.Color.foreground, 0.24)

            Rectangle {
              width: Style.space(3)
              radius: root.getRounding(2)
              anchors.left: parent.left
              anchors.top: parent.top
              anchors.bottom: parent.bottom
              color: root.aiData.server_count > 0 ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.28)
            }

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(14)
              anchors.rightMargin: Style.space(12)
              spacing: Style.space(10)

              Rectangle {
                width: Style.space(28)
                height: Style.space(28)
                Layout.alignment: Qt.AlignVCenter
                radius: root.getRounding(8)
                color: Util.alpha(root.aiData.server_count > 0 ? Commons.Color.accent : Commons.Color.foreground, 0.16)
                Text {
                  anchors.centerIn: parent
                  text: root.aiData.server_count > 0 ? "●" : "○"
                  font.pixelSize: Style.font.body
                  color: root.aiData.server_count > 0 ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.65)
                }
              }

              Column {
                Layout.fillWidth: true
                spacing: Style.space(2)
                Text {
                  text: root.aiData.server_count === 0
                    ? strings.t("noServerOnline", "NO LOCAL SERVER ONLINE")
                    : (root.readyServerCount() > 0 ? strings.t("serverReady", "LOCAL SERVER READY") : strings.t("serverStarting", "LOCAL SERVER STARTING"))
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: Commons.Color.foreground
                }
                Text {
                  text: root.aiData.server_count === 0
                    ? strings.t("startFromPresets", "Start one from Quick Start below")
                    : (root.readyServerCount() + " " + strings.t("readyCount", "ready") + " · " + root.aiData.server_count + " " + strings.t("serverCount", "server(s) detected"))
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  color: Util.alpha(Commons.Color.foreground, 0.68)
                }
              }

              Text {
                Layout.alignment: Qt.AlignVCenter
                text: root.aiData.gpu_available ? strings.t("gpuConnected", "GPU CONNECTED") : strings.t("gpuUnavailable", "GPU NOT DETECTED")
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 2)
                font.bold: true
                color: root.aiData.gpu_available ? Commons.Color.accent : Commons.Color.warning
              }
            }
          }

          // ----------------- Toast Banner -----------------
          Rectangle {
            visible: root.toastMessage.length > 0
            width: parent.width
            implicitHeight: Math.max(Style.space(26), toastLabel.implicitHeight + Style.space(10))
            radius: root.getRounding(5)
            color: root.toastIsError ? Util.alpha(Commons.Color.urgent, 0.22) : Util.alpha(Commons.Color.accent, 0.20)
            border.width: 1
            border.color: root.toastIsError ? Commons.Color.urgent : Commons.Color.accent

            Text {
              id: toastLabel
              textFormat: Text.PlainText
              anchors.centerIn: parent
              width: parent.width - Style.space(16)
              horizontalAlignment: Text.AlignHCenter
              text: root.toastMessage
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
              color: root.toastIsError ? Commons.Color.urgent : Commons.Color.accent
              elide: Text.ElideRight
            }
          }

          // ----------------- GPU & VRAM Hero Card -----------------
          Rectangle {
            width: parent.width
            implicitHeight: heroCol.implicitHeight + Style.space(22)
            radius: root.getRounding(10)
            color: Util.alpha(Commons.Color.foreground, 0.06)
            border.width: 1
            border.color: root.aiData.is_warning ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.16)

            Column {
              id: heroCol
              anchors.fill: parent
              anchors.margins: Style.space(12)
              spacing: Style.space(10)

              // Usage & Total Row
              RowLayout {
                width: parent.width
                spacing: Style.space(8)

                Text {
                  text: strings.t("gpuVram", "GPU VRAM USAGE")
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: Util.alpha(Commons.Color.foreground, 0.70)
                  Layout.fillWidth: true
                }
                Text {
                  text: root.aiData.gpu_available
                    ? (root.aiData.gpu_used_gb + " / " + root.aiData.gpu_total_gb + " (" + root.aiData.gpu_used_pct + "%)")
                    : "N/A"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.aiData.is_warning ? Commons.Color.urgent : Commons.Color.accent
                }
              }

              // 3-Tier Segmented VRAM Bar: [ System VRAM | AI VRAM | Free Track ]
              Rectangle {
                id: vramBarTrack
                width: parent.width
                height: Style.space(10)
                radius: root.getRounding(5)
                color: Util.alpha(Commons.Color.foreground, 0.10)
                clip: true

                Row {
                  anchors.fill: parent

                  Rectangle {
                    width: Math.max(0, Math.min(vramBarTrack.width, vramBarTrack.width * (root.aiData.system_vram_pct / 100.0)))
                    height: parent.height
                    color: Util.alpha(Commons.Color.foreground, 0.36)
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }

                  Rectangle {
                    width: Math.max(0, Math.min(vramBarTrack.width, vramBarTrack.width * (root.aiData.ai_vram_pct / 100.0)))
                    height: parent.height
                    color: root.aiData.is_warning ? Commons.Color.urgent : Commons.Color.accent
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }
                }
              }

              // Legend Row
              Row {
                width: parent.width
                spacing: Style.space(12)

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: root.aiData.is_warning ? Commons.Color.urgent : Commons.Color.accent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("aiLabel", "AI") + ": " + (root.aiData.total_ai_vram_gb || "0 MB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Commons.Color.foreground
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Commons.Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("systemLabel", "System") + ": " + (root.aiData.system_vram_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.72)
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Commons.Color.foreground, 0.12)
                    border.width: 1
                    border.color: Util.alpha(Commons.Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("freeLabel", "Free") + ": " + (root.aiData.gpu_free_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Commons.Color.foreground
                  }
                }
              }

              // System RAM Bar: mirrors the VRAM breakdown (AI | other system | free)
              RowLayout {
                width: parent.width
                spacing: Style.space(8)

                Text {
                  text: strings.t("ramUsage", "SYSTEM RAM USAGE")
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: Util.alpha(Commons.Color.foreground, 0.70)
                  Layout.fillWidth: true
                }
                Text {
                  text: (root.aiData.ram_used_gb || "0 GB") + " / " + (root.aiData.ram_total_gb || "0 GB") + " (" + (root.aiData.ram_used_pct || 0) + "%)"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.aiData.is_ram_warning ? Commons.Color.urgent : Commons.Color.accent
                }
              }

              Rectangle {
                id: ramBarTrack
                width: parent.width
                height: Style.space(10)
                radius: root.getRounding(5)
                color: Util.alpha(Commons.Color.foreground, 0.10)
                clip: true

                Row {
                  anchors.fill: parent

                  Rectangle {
                    width: Math.max(0, Math.min(ramBarTrack.width, ramBarTrack.width * ((root.aiData.system_ram_pct || 0) / 100.0)))
                    height: parent.height
                    color: Util.alpha(Commons.Color.foreground, 0.36)
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }

                  Rectangle {
                    width: Math.max(0, Math.min(ramBarTrack.width, ramBarTrack.width * ((root.aiData.ai_ram_pct || 0) / 100.0)))
                    height: parent.height
                    color: root.aiData.is_ram_warning ? Commons.Color.urgent : Commons.Color.accent
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }
                }
              }

              Row {
                width: parent.width
                spacing: Style.space(12)

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: root.aiData.is_ram_warning ? Commons.Color.urgent : Commons.Color.accent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("aiLabel", "AI") + ": " + (root.aiData.total_ai_ram_gb || "0 MB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Commons.Color.foreground
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Commons.Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("systemLabel", "System") + ": " + (root.aiData.system_ram_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.72)
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Commons.Color.foreground, 0.12)
                    border.width: 1
                    border.color: Util.alpha(Commons.Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("freeLabel", "Free") + ": " + (root.aiData.ram_free_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Commons.Color.foreground
                  }
                }
              }

              // GPU Compute / Temp / Power Telemetry Row
              RowLayout {
                visible: root.aiData.gpu_available === true
                width: parent.width
                spacing: Style.space(8)

                Text {
                  text: strings.t("gpuCompute", "Compute") + ": " + (root.aiData.gpu_compute_pct || 0) + "%"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.75)
                }

                Rectangle {
                  id: computeTrack
                  Layout.fillWidth: true
                  height: Style.space(4)
                  radius: Style.space(2)
                  color: Util.alpha(Commons.Color.foreground, 0.10)
                  clip: true

                  Rectangle {
                    width: Math.max(0, Math.min(parent.width, parent.width * ((root.aiData.gpu_compute_pct || 0) / 100.0)))
                    height: parent.height
                    radius: parent.radius
                    color: (root.aiData.gpu_compute_pct || 0) >= 85 ? Commons.Color.warning : Commons.Color.accent
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }
                }

                Text {
                  visible: root.aiData.gpu_temp_c !== null && root.aiData.gpu_temp_c !== undefined
                  text: root.aiData.gpu_temp_c + "°C"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: (root.aiData.gpu_temp_c >= 80) ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.75)
                }

                Text {
                  visible: root.aiData.gpu_power_w !== null && root.aiData.gpu_power_w !== undefined
                  text: root.aiData.gpu_power_w + "W"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.75)
                }
              }

              // Model Fit Advisor Pill
              Rectangle {
                width: parent.width
                height: Style.space(24)
                radius: root.getRounding(5)
                color: Util.alpha(Commons.Color.foreground, 0.05)
                border.width: 1
                border.color: Util.alpha(Commons.Color.foreground, 0.12)

                Text {
                  anchors.centerIn: parent
                  text: root.aiData.fit_recommendation || "Computing headroom..."
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.aiData.is_warning ? Commons.Color.urgent : Commons.Color.foreground
                }
              }

              // Emergency Free All VRAM button
              Rectangle {
                id: panicBtn
                readonly property bool hasActive: (root.aiData.servers || []).some(function(server) { return server.can_stop !== false })
                width: parent.width
                height: Style.space(34)
                radius: root.getRounding(6)
                color: root.releasingAll
                  ? Commons.Color.urgent
                  : (freeArea.containsMouse
                    ? Commons.Color.urgent
                    : (hasActive ? Util.alpha(Commons.Color.urgent, 0.22) : Util.alpha(Commons.Color.foreground, 0.06)))
                border.width: 1
                border.color: (hasActive || freeArea.containsMouse || root.releasingAll)
                  ? Commons.Color.urgent
                  : Util.alpha(Commons.Color.foreground, 0.18)

                Row {
                  anchors.centerIn: parent
                  spacing: Style.space(6)
                  Text {
                    text: root.releasingAll ? "⏳" : "⏹"
                    font.pixelSize: Style.font.caption
                    color: (freeArea.containsMouse || root.releasingAll)
                      ? "#ffffff"
                      : (panicBtn.hasActive ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.75))
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: root.releasingAll
                      ? strings.t("releasingAll", "Liberating VRAM & Stopping All AI...")
                      : (panicBtn.hasActive
                        ? strings.t("freeAll", "Release All VRAM & Stop AI Servers")
                        : strings.t("freeAllIdle", "Flush AI Cache & Background Services"))
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: (freeArea.containsMouse || root.releasingAll)
                      ? "#ffffff"
                      : (panicBtn.hasActive ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.80))
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                MouseArea {
                  id: freeArea
                  anchors.fill: parent
                  hoverEnabled: !root.releasingAll
                  cursorShape: root.releasingAll ? Qt.ArrowCursor : Qt.PointingHandCursor
                  onClicked: {
                    if (!root.releasingAll) root.stopAll()
                  }
                }
              }
            }
          }

          // ----------------- Active Servers Section -----------------
          Row {
            width: parent.width
            spacing: Style.space(6)

            Text {
              text: strings.t("activeServers", "ACTIVE AI SERVERS") + " (" + root.aiData.server_count + ")"
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
              color: Util.alpha(Commons.Color.foreground, 0.65)
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          // Empty state
          Rectangle {
            visible: root.aiData.server_count === 0
            width: parent.width
            height: Style.space(64)
            radius: root.getRounding(8)
            color: Util.alpha(Commons.Color.foreground, 0.04)
            border.width: 1
            border.color: Util.alpha(Commons.Color.foreground, 0.10)

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)
              Text {
                text: strings.t("noServers", "No AI servers running")
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: true
                color: Commons.Color.foreground
                anchors.horizontalCenter: parent.horizontalCenter
              }
              Text {
                text: strings.t("vramClear", "VRAM is completely clear for games & apps")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                color: Util.alpha(Commons.Color.foreground, 0.65)
                anchors.horizontalCenter: parent.horizontalCenter
              }
            }
          }

          // Active Servers List
          Repeater {
            model: root.aiData.servers
            delegate: Rectangle {
              id: serverCard
              readonly property bool isStopping: root.isPendingStop(modelData.target_id || modelData.pid)
              width: mainColumn.width
              implicitHeight: sCol.implicitHeight + Style.space(22)
              radius: root.getRounding(8)
              color: isStopping ? Util.alpha(Commons.Color.foreground, 0.05) : Util.alpha(Commons.Color.accent, 0.10)
              border.width: 1
              border.color: isStopping ? Util.alpha(Commons.Color.foreground, 0.20) : Util.alpha(Commons.Color.accent, 0.35)
              opacity: isStopping ? 0.65 : 1.0
              Behavior on opacity { NumberAnimation { duration: Style.duration(150) } }

              Column {
                id: sCol
                anchors.fill: parent
                anchors.margins: Style.space(12)
                spacing: Style.space(8)

                // Header Row with STOP and Action buttons
                Item {
                  width: parent.width
                  height: Style.space(26)

                  Row {
                    anchors.left: parent.left
                    anchors.right: actionsRow.left
                    anchors.rightMargin: Style.space(8)
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(6)
                    clip: true

                    Text {
                      text: "●"
                      color: serverCard.isStopping ? Commons.Color.warning : Commons.Color.accent
                      font.pixelSize: Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }
                    Text {
                      textFormat: Text.PlainText
                      text: modelData.name + (modelData.pid ? " (PID " + modelData.pid + ")" : "")
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      font.bold: true
                      color: Commons.Color.foreground
                      elide: Text.ElideRight
                      width: Math.min(implicitWidth, parent.width - Style.space(14) - (svcBadge.visible ? svcBadge.width + Style.space(6) : 0))
                      anchors.verticalCenter: parent.verticalCenter
                    }
                    Rectangle {
                      id: svcBadge
                      visible: !!modelData.service_unit
                      height: Style.space(16)
                      width: svcBadgeText.implicitWidth + Style.space(8)
                      radius: root.getRounding(3)
                      color: Util.alpha(Commons.Color.foreground, 0.10)
                      border.width: 1
                      border.color: Util.alpha(Commons.Color.foreground, 0.18)
                      anchors.verticalCenter: parent.verticalCenter

                      Text {
                        id: svcBadgeText
                        anchors.centerIn: parent
                        text: "systemd · " + (modelData.service_scope || "?")
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 2)
                        color: Util.alpha(Commons.Color.foreground, 0.75)
                      }
                    }
                  }

                  Row {
                    id: actionsRow
                    anchors.right: parent.right
                    anchors.verticalCenter: parent.verticalCenter
                    spacing: Style.space(6)

                    // Copy Endpoint button
                    Rectangle {
                      visible: modelData.endpoint_url && modelData.endpoint_url.length > 0
                      width: Style.space(62)
                      height: Style.space(24)
                      radius: root.getRounding(4)
                      color: copyArea.containsMouse ? Util.alpha(Commons.Color.foreground, 0.22) : Util.alpha(Commons.Color.foreground, 0.12)
                      border.width: 1
                      border.color: Util.alpha(Commons.Color.foreground, 0.20)

                      Row {
                        anchors.centerIn: parent
                        spacing: Style.space(3)
                        Text {
                          text: "📋"
                          font.pixelSize: Style.font.caption
                          anchors.verticalCenter: parent.verticalCenter
                        }
                        Text {
                          text: strings.t("url", "URL")
                          font.family: Style.font.family
                          font.pixelSize: Style.font.caption
                          font.bold: true
                          color: Commons.Color.foreground
                          anchors.verticalCenter: parent.verticalCenter
                        }
                      }

                      MouseArea {
                        id: copyArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.copyToClipboard(modelData.endpoint_url)
                      }
                    }

                    // Save / Pin button if not already a saved preset
                    Rectangle {
                      visible: !modelData.is_saved
                      width: Style.space(56)
                      height: Style.space(24)
                      radius: root.getRounding(4)
                      color: pinArea.containsMouse ? Util.alpha(Commons.Color.accent, 0.35) : Util.alpha(Commons.Color.accent, 0.20)
                      border.width: 1
                      border.color: Commons.Color.accent

                      Text {
                        anchors.centerIn: parent
                        text: strings.t("pin", "+ Pin")
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        color: Commons.Color.accent
                      }

                      MouseArea {
                        id: pinArea
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.PointingHandCursor
                        onClicked: root.addPreset(
                          modelData.pin_id || modelData.comm.toLowerCase(),
                          modelData.pin_name || modelData.name,
                          modelData.pin_pattern || modelData.comm,
                          modelData.cmd
                        )
                      }
                    }

                    // Stop Button
                    Rectangle {
                      id: stopBtn
                      visible: modelData.can_stop !== false
                      width: serverCard.isStopping ? Style.space(82) : Style.space(56)
                      height: Style.space(24)
                      radius: root.getRounding(4)
                      color: serverCard.isStopping ? Commons.Color.warning : (stopArea.containsMouse ? Qt.darker(Commons.Color.urgent, 1.15) : Commons.Color.urgent)

                      Text {
                        anchors.centerIn: parent
                        text: serverCard.isStopping
                          ? strings.t("stopping", "Stopping...")
                          : (modelData.engine === "ollama" && modelData.model_tag ? strings.t("unload", "UNLOAD") : strings.t("stop", "STOP"))
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        color: "#ffffff"
                      }

                      MouseArea {
                        id: stopArea
                        anchors.fill: parent
                        hoverEnabled: !serverCard.isStopping
                        cursorShape: serverCard.isStopping ? Qt.ArrowCursor : Qt.PointingHandCursor
                        onClicked: {
                          if (!serverCard.isStopping) {
                            root.stopServer(modelData.target_id || modelData.pid)
                          }
                        }
                      }
                    }

                    Rectangle {
                      visible: modelData.can_stop === false
                      width: Style.space(58)
                      height: Style.space(24)
                      radius: root.getRounding(4)
                      color: Util.alpha(Commons.Color.accent, 0.14)
                      border.width: 1
                      border.color: Util.alpha(Commons.Color.accent, 0.45)
                      Text {
                        textFormat: Text.PlainText
                        anchors.centerIn: parent
                        text: strings.t("online", "ONLINE")
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        color: Commons.Color.accent
                      }
                    }
                  }
                }

                // Model info
                Text {
                  textFormat: Text.PlainText
                  width: parent.width
                  text: strings.t("modelLabel", "Model") + ": " + modelData.model
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Commons.Color.foreground
                  elide: Text.ElideRight
                }

                Row {
                  width: parent.width
                  spacing: Style.space(7)
                  Rectangle {
                    height: Style.space(18)
                    width: healthBadgeLabel.implicitWidth + Style.space(12)
                    radius: root.getRounding(5)
                    color: Util.alpha(modelData.health_status === "ready" ? Commons.Color.accent : (modelData.health_status === "degraded" ? Commons.Color.urgent : Commons.Color.warning), 0.16)
                    border.width: 1
                    border.color: Util.alpha(modelData.health_status === "ready" ? Commons.Color.accent : (modelData.health_status === "degraded" ? Commons.Color.urgent : Commons.Color.warning), 0.42)
                    Text {
                      id: healthBadgeLabel
                      anchors.centerIn: parent
                      text: (modelData.health_status || "unknown").toUpperCase()
                      font.family: Style.font.family
                      font.pixelSize: Math.max(9, Style.font.caption - 2)
                      font.bold: true
                      color: modelData.health_status === "ready" ? Commons.Color.accent : (modelData.health_status === "degraded" ? Commons.Color.urgent : Commons.Color.warning)
                    }
                  }
                  Text {
                    textFormat: Text.PlainText
                    text: modelData.health_detail || strings.t("healthPending", "Waiting for local API response")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.68)
                    elide: Text.ElideRight
                    width: parent.width - Style.space(90)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                // Details badge row
                Row {
                  spacing: Style.space(12)
                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("vramLabel", "VRAM") + ": " + modelData.vram_gb
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Commons.Color.accent
                  }
                  Text {
                    textFormat: Text.PlainText
                    visible: modelData.rss_mib > 0
                    text: strings.t("ramLabel", "RAM") + ": " + modelData.ram_gb
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.72)
                  }
                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("portLabel", "Port") + ": " + modelData.port
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.72)
                  }
                  Text {
                    textFormat: Text.PlainText
                    text: strings.t("cpuLabel", "CPU") + ": " + modelData.cpu_pct + "%"
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Commons.Color.foreground, 0.72)
                  }
                }
              }
            }
          }

          // ----------------- Quick Start Presets -----------------
          Item {
            width: parent.width
            height: Style.space(24)

            Text {
              anchors.left: parent.left
              anchors.verticalCenter: parent.verticalCenter
              text: strings.t("quickStart", "QUICK START PRESETS")
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
              color: Util.alpha(Commons.Color.foreground, 0.65)
            }

            Rectangle {
              id: addPresetBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              width: addPresetText.implicitWidth + Style.space(16)
              height: Style.space(22)
              radius: root.getRounding(4)
              color: addPresetArea.containsMouse ? Util.alpha(Commons.Color.accent, 0.25) : Util.alpha(Commons.Color.accent, 0.12)
              border.width: 1
              border.color: Util.alpha(Commons.Color.accent, 0.30)

              Text {
                id: addPresetText
                anchors.centerIn: parent
                text: root.showAddPresetForm ? strings.t("cancel", "✕ Cancel") : strings.t("addPreset", "+ Add Preset")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                color: Commons.Color.accent
              }

              MouseArea {
                id: addPresetArea
                anchors.fill: parent
                hoverEnabled: true
                cursorShape: Qt.PointingHandCursor
                onClicked: {
                  root.showAddPresetForm = !root.showAddPresetForm
                  if (root.showAddPresetForm) {
                    Qt.callLater(function() { presetNameInput.forceActiveFocus() })
                  } else {
                    keyCatcher.forceActiveFocus()
                  }
                }
              }
            }
          }

          // Expandable Add Preset Form
          Rectangle {
            visible: root.showAddPresetForm
            width: parent.width
            implicitHeight: formCol.implicitHeight + Style.space(18)
            radius: root.getRounding(8)
            color: Util.alpha(Commons.Color.foreground, 0.07)
            border.width: 1
            border.color: Util.alpha(Commons.Color.accent, 0.40)

            Column {
              id: formCol
              anchors.fill: parent
              anchors.margins: Style.space(10)
              spacing: Style.space(8)

              Text {
                text: strings.t("createPreset", "Create Custom AI Preset")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                color: Commons.Color.foreground
              }

              Row {
                width: parent.width
                spacing: Style.space(8)

                TextField {
                  id: presetNameInput
                  width: (parent.width - Style.space(8)) * 0.50
                  font.pixelSize: Style.font.caption
                  verticalPadding: Style.space(5)
                  placeholderText: strings.t("presetNamePlaceholder", "Name (e.g. Qwen 9B)")
                  KeyNavigation.tab: presetPatternInput
                  Keys.onEscapePressed: {
                    root.showAddPresetForm = false
                    keyCatcher.forceActiveFocus()
                  }
                  Keys.onReturnPressed: root.submitAddPreset()
                  Keys.onEnterPressed: root.submitAddPreset()
                }

                TextField {
                  id: presetPatternInput
                  width: (parent.width - Style.space(8)) * 0.50
                  font.pixelSize: Style.font.caption
                  verticalPadding: Style.space(5)
                  placeholderText: strings.t("presetPatternPlaceholder", "Match pattern (optional)")
                  KeyNavigation.tab: presetCmdInput
                  Keys.onEscapePressed: {
                    root.showAddPresetForm = false
                    keyCatcher.forceActiveFocus()
                  }
                  Keys.onReturnPressed: root.submitAddPreset()
                  Keys.onEnterPressed: root.submitAddPreset()
                }
              }

              TextField {
                id: presetCmdInput
                width: parent.width
                font.pixelSize: Style.font.caption
                verticalPadding: Style.space(5)
                placeholderText: strings.t("presetCmdPlaceholder", "Command (e.g. llama-server -m ...)")
                KeyNavigation.tab: presetNameInput
                Keys.onEscapePressed: {
                  root.showAddPresetForm = false
                  keyCatcher.forceActiveFocus()
                }
                Keys.onReturnPressed: root.submitAddPreset()
                Keys.onEnterPressed: root.submitAddPreset()
              }

              Row {
                width: parent.width
                spacing: Style.space(8)
                TextField {
                  id: presetBudgetInput
                  width: (parent.width - Style.space(8)) / 2
                  font.pixelSize: Style.font.caption
                  verticalPadding: Style.space(5)
                  placeholderText: strings.t("gpuBudgetPlaceholder", "GPU budget (MiB, optional)")
                  inputMethodHints: Qt.ImhDigitsOnly
                  KeyNavigation.tab: presetContextInput
                  Keys.onReturnPressed: root.submitAddPreset()
                  Keys.onEnterPressed: root.submitAddPreset()
                }
                TextField {
                  id: presetContextInput
                  width: (parent.width - Style.space(8)) / 2
                  font.pixelSize: Style.font.caption
                  verticalPadding: Style.space(5)
                  placeholderText: strings.t("contextPlaceholder", "Context tokens (optional)")
                  inputMethodHints: Qt.ImhDigitsOnly
                  KeyNavigation.tab: presetNameInput
                  Keys.onReturnPressed: root.submitAddPreset()
                  Keys.onEnterPressed: root.submitAddPreset()
                }
              }

              Row {
                spacing: Style.space(8)

                Rectangle {
                  width: saveLabel.implicitWidth + Style.space(22)
                  height: Style.space(26)
                  radius: root.getRounding(4)
                  color: saveArea.containsMouse ? Qt.lighter(Commons.Color.accent, 1.1) : Commons.Color.accent

                  Text {
                    id: saveLabel
                    anchors.centerIn: parent
                    text: strings.t("save", "Save")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Commons.Color.background
                  }

                  MouseArea {
                    id: saveArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.submitAddPreset()
                  }
                }
              }
            }
          }

          Grid {
            id: presetsGrid
            width: parent.width
            columns: 3
            columnSpacing: Style.space(6)
            rowSpacing: Style.space(6)

            Repeater {
              model: root.aiData.presets || []
              delegate: Rectangle {
                readonly property bool isLaunching: root.launchingPresetId === modelData.id
                readonly property bool isOnline: modelData.is_active === true
                width: Math.floor((mainColumn.width - (Style.space(6) * 2)) / 3)
                height: Style.space(48)
                radius: root.getRounding(6)
                color: isLaunching ? Util.alpha(Commons.Color.accent, 0.25) : (pArea.containsMouse ? Util.alpha(Commons.Color.foreground, 0.16) : Util.alpha(Commons.Color.foreground, 0.08))
                border.width: 1
                border.color: isOnline ? Commons.Color.accent : Util.alpha(Commons.Color.foreground, 0.20)

                Row {
                  anchors.top: parent.top
                  anchors.topMargin: Style.space(4)
                  anchors.horizontalCenter: parent.horizontalCenter
                  spacing: Style.space(4)
                  width: parent.width - Style.space(12)

                  Text {
                    text: isLaunching ? "⏳" : (isOnline ? "●" : "▶")
                    font.pixelSize: Style.font.caption
                    color: isOnline ? "#10b981" : Commons.Color.accent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    textFormat: Text.PlainText
                    text: isLaunching ? strings.t("starting", "Starting...") : (root.pendingLaunchPresetId === modelData.id ? strings.t("startAnyway", "START ANYWAY") : modelData.name)
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: isOnline || isLaunching
                    color: Commons.Color.foreground
                    elide: Text.ElideRight
                    width: parent.width - Style.space(14)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                }

                Text {
                  anchors.bottom: parent.bottom
                  anchors.bottomMargin: Style.space(4)
                  anchors.horizontalCenter: parent.horizontalCenter
                  textFormat: Text.PlainText
                  text: modelData.service_state === "failed"
                    ? strings.t("serviceFailed", "SERVICE FAILED")
                    : ((modelData.gpu_budget_mib > 0 ? (modelData.gpu_budget_mib + " MiB") : "") + (modelData.context_size > 0 ? " · " + (modelData.context_size / 1000).toFixed(0) + "k ctx" : ""))
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 2)
                  color: modelData.service_state === "failed" ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.62)
                  elide: Text.ElideRight
                  width: parent.width - Style.space(10)
                  horizontalAlignment: Text.AlignHCenter
                }

                MouseArea {
                  id: pArea
                  anchors.fill: parent
                  hoverEnabled: true
                  cursorShape: Qt.PointingHandCursor
                  onClicked: root.startEngine(modelData)
                }

                // Delete button for custom pinned presets
                Rectangle {
                  visible: modelData.is_custom === true
                  z: 2
                  width: Style.space(14)
                  height: Style.space(14)
                  radius: root.getRounding(3)
                  color: delArea.containsMouse ? Commons.Color.urgent : Util.alpha(Commons.Color.foreground, 0.25)
                  anchors.top: parent.top
                  anchors.right: parent.right
                  anchors.topMargin: Style.space(2)
                  anchors.rightMargin: Style.space(2)

                  Text {
                    anchors.centerIn: parent
                    text: "×"
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: "#ffffff"
                  }

                  MouseArea {
                    id: delArea
                    anchors.fill: parent
                    hoverEnabled: true
                    cursorShape: Qt.PointingHandCursor
                    onClicked: root.removePreset(modelData.id)
                  }
                }
              }
            }
          }

          Rectangle {
            visible: (root.aiData.recent_events || []).length > 0
            width: parent.width
            implicitHeight: eventsCol.implicitHeight + Style.space(16)
            radius: root.getRounding(8)
            color: Util.alpha(Commons.Color.foreground, 0.04)
            border.width: 1
            border.color: Util.alpha(Commons.Color.foreground, 0.12)
            Column {
              id: eventsCol
              anchors.fill: parent
              anchors.margins: Style.space(8)
              spacing: Style.space(4)
              Text {
                text: strings.t("recentActivity", "RECENT ACTIVITY")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                color: Util.alpha(Commons.Color.foreground, 0.65)
              }
              Repeater {
                model: (root.aiData.recent_events || []).slice(0, 6)
                delegate: Text {
                  width: eventsCol.width
                  textFormat: Text.PlainText
                  text: (modelData.kind || "event").toUpperCase() + " · " + (modelData.message || "")
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Commons.Color.foreground, 0.78)
                  elide: Text.ElideRight
                }
              }
            }
          }
        }
      }
    }
  }
}
