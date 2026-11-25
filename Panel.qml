import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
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
    "fit_recommendation": "Checking VRAM...",
    "presets": [],
    "servers": []
  })

  property bool isSamplerRefreshing: false
  property var pendingStops: ({})
  property bool releasingAll: false
  property string launchingPresetId: ""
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
        if (root.activeCtlKind === "add-preset") {
          root.showAddPresetForm = false
          presetNameInput.text = ""
          presetPatternInput.text = ""
          presetCmdInput.text = ""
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
    root.launchingPresetId = preset.id
    root.showToast(strings.t("starting", "Starting...") + " " + preset.name, false)
    root.enqueueCtl(["start", preset.id], "start", preset.id, "Started " + preset.name)
  }

  function addPreset(id, name, pattern, cmd) {
    root.enqueueCtl(["add-preset", id, name, pattern, cmd], "add-preset", id, "Added preset: " + name)
  }

  function submitAddPreset() {
    var n = presetNameInput.text.trim()
    var pat = presetPatternInput.text.trim()
    var c = presetCmdInput.text.trim()
    if (!n || !c) {
      root.showToast(strings.t("fillPresetFields", "Enter a preset name and command"), true)
      return
    }
    var id = n.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "")
    if (!id) id = "custom-preset"
    root.addPreset(id, n, pat, c)
    keyCatcher.forceActiveFocus()
  }

  function removePreset(id) {
    root.enqueueCtl(["remove-preset", id], "remove-preset", id, "Removed preset: " + id)
  }

  function copyToClipboard(url) {
    root.enqueueCtl(["copy", url], "copy", url, "Copied: " + url)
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
      blocked: presetNameInput.activeFocus || presetPatternInput.activeFocus || presetCmdInput.activeFocus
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
                color: Color.foreground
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
                color: Util.alpha(Color.foreground, 0.08)
                border.width: 1
                border.color: Util.alpha(Color.foreground, 0.14)
                anchors.verticalCenter: parent.verticalCenter

                Text {
                  id: gpuNameText
                  anchors.centerIn: parent
                  text: root.aiData.gpu_name || ""
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Color.foreground, 0.78)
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
            }
          }

          // ----------------- Toast Banner -----------------
          Rectangle {
            visible: root.toastMessage.length > 0
            width: parent.width
            implicitHeight: Math.max(Style.space(26), toastLabel.implicitHeight + Style.space(10))
            radius: root.getRounding(5)
            color: root.toastIsError ? Util.alpha(Color.urgent, 0.22) : Util.alpha(Color.accent, 0.20)
            border.width: 1
            border.color: root.toastIsError ? Color.urgent : Color.accent

            Text {
              id: toastLabel
              anchors.centerIn: parent
              width: parent.width - Style.space(16)
              horizontalAlignment: Text.AlignHCenter
              text: root.toastMessage
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
              color: root.toastIsError ? Color.urgent : Color.accent
              elide: Text.ElideRight
            }
          }

          // ----------------- GPU & VRAM Hero Card -----------------
          Rectangle {
            width: parent.width
            implicitHeight: heroCol.implicitHeight + Style.space(22)
            radius: root.getRounding(10)
            color: Util.alpha(Color.foreground, 0.06)
            border.width: 1
            border.color: root.aiData.is_warning ? Color.urgent : Util.alpha(Color.foreground, 0.16)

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
                  color: Util.alpha(Color.foreground, 0.70)
                  Layout.fillWidth: true
                }
                Text {
                  text: root.aiData.gpu_available
                    ? (root.aiData.gpu_used_gb + " / " + root.aiData.gpu_total_gb + " (" + root.aiData.gpu_used_pct + "%)")
                    : "N/A"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.aiData.is_warning ? Color.urgent : Color.accent
                }
              }

              // 3-Tier Segmented VRAM Bar: [ System VRAM | AI VRAM | Free Track ]
              Rectangle {
                id: vramBarTrack
                width: parent.width
                height: Style.space(10)
                radius: root.getRounding(5)
                color: Util.alpha(Color.foreground, 0.10)
                clip: true

                Row {
                  anchors.fill: parent

                  Rectangle {
                    width: Math.max(0, Math.min(vramBarTrack.width, vramBarTrack.width * (root.aiData.system_vram_pct / 100.0)))
                    height: parent.height
                    color: Util.alpha(Color.foreground, 0.36)
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }

                  Rectangle {
                    width: Math.max(0, Math.min(vramBarTrack.width, vramBarTrack.width * (root.aiData.ai_vram_pct / 100.0)))
                    height: parent.height
                    color: root.aiData.is_warning ? Color.urgent : Color.accent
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
                    color: root.aiData.is_warning ? Color.urgent : Color.accent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("aiLabel", "AI") + ": " + (root.aiData.total_ai_vram_gb || "0 MB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Color.foreground
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("systemLabel", "System") + ": " + (root.aiData.system_vram_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Color.foreground, 0.72)
                  }
                }

                Row {
                  spacing: Style.space(5)
                  Rectangle {
                    width: Style.space(7)
                    height: Style.space(7)
                    radius: Style.space(3)
                    color: Util.alpha(Color.foreground, 0.12)
                    border.width: 1
                    border.color: Util.alpha(Color.foreground, 0.42)
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: strings.t("freeLabel", "Free") + ": " + (root.aiData.gpu_free_gb || "0 GB")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Color.foreground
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
                  color: Util.alpha(Color.foreground, 0.75)
                }

                Rectangle {
                  id: computeTrack
                  Layout.fillWidth: true
                  height: Style.space(4)
                  radius: Style.space(2)
                  color: Util.alpha(Color.foreground, 0.10)
                  clip: true

                  Rectangle {
                    width: Math.max(0, Math.min(parent.width, parent.width * ((root.aiData.gpu_compute_pct || 0) / 100.0)))
                    height: parent.height
                    radius: parent.radius
                    color: (root.aiData.gpu_compute_pct || 0) >= 85 ? Color.warning : Color.accent
                    Behavior on width { NumberAnimation { duration: Style.duration(180) } }
                  }
                }

                Text {
                  visible: root.aiData.gpu_temp_c !== null && root.aiData.gpu_temp_c !== undefined
                  text: root.aiData.gpu_temp_c + "°C"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: (root.aiData.gpu_temp_c >= 80) ? Color.urgent : Util.alpha(Color.foreground, 0.75)
                }

                Text {
                  visible: root.aiData.gpu_power_w !== null && root.aiData.gpu_power_w !== undefined
                  text: root.aiData.gpu_power_w + "W"
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Util.alpha(Color.foreground, 0.75)
                }
              }

              // Model Fit Advisor Pill
              Rectangle {
                width: parent.width
                height: Style.space(24)
                radius: root.getRounding(5)
                color: Util.alpha(Color.foreground, 0.05)
                border.width: 1
                border.color: Util.alpha(Color.foreground, 0.12)

                Text {
                  anchors.centerIn: parent
                  text: root.aiData.fit_recommendation || "Computing headroom..."
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                  color: root.aiData.is_warning ? Color.urgent : Color.foreground
                }
              }

              // Emergency Free All VRAM button
              Rectangle {
                id: panicBtn
                readonly property bool hasActive: root.aiData.server_count > 0
                width: parent.width
                height: Style.space(34)
                radius: root.getRounding(6)
                color: root.releasingAll
                  ? Color.urgent
                  : (freeArea.containsMouse
                    ? Color.urgent
                    : (hasActive ? Util.alpha(Color.urgent, 0.22) : Util.alpha(Color.foreground, 0.06)))
                border.width: 1
                border.color: (hasActive || freeArea.containsMouse || root.releasingAll)
                  ? Color.urgent
                  : Util.alpha(Color.foreground, 0.18)

                Row {
                  anchors.centerIn: parent
                  spacing: Style.space(6)
                  Text {
                    text: root.releasingAll ? "⏳" : "⏹"
                    font.pixelSize: Style.font.caption
                    color: (freeArea.containsMouse || root.releasingAll)
                      ? "#ffffff"
                      : (panicBtn.hasActive ? Color.urgent : Util.alpha(Color.foreground, 0.75))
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
                      : (panicBtn.hasActive ? Color.urgent : Util.alpha(Color.foreground, 0.80))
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
              color: Util.alpha(Color.foreground, 0.65)
              anchors.verticalCenter: parent.verticalCenter
            }
          }

          // Empty state
          Rectangle {
            visible: root.aiData.server_count === 0
            width: parent.width
            height: Style.space(64)
            radius: root.getRounding(8)
            color: Util.alpha(Color.foreground, 0.04)
            border.width: 1
            border.color: Util.alpha(Color.foreground, 0.10)

            Column {
              anchors.centerIn: parent
              spacing: Style.space(3)
              Text {
                text: strings.t("noServers", "No AI servers running")
                font.family: Style.font.family
                font.pixelSize: Style.font.body
                font.bold: true
                color: Color.foreground
                anchors.horizontalCenter: parent.horizontalCenter
              }
              Text {
                text: strings.t("vramClear", "VRAM is completely clear for games & apps")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                color: Util.alpha(Color.foreground, 0.65)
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
              color: isStopping ? Util.alpha(Color.foreground, 0.05) : Util.alpha(Color.accent, 0.10)
              border.width: 1
              border.color: isStopping ? Util.alpha(Color.foreground, 0.20) : Util.alpha(Color.accent, 0.35)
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
                      color: serverCard.isStopping ? Color.warning : Color.accent
                      font.pixelSize: Style.font.caption
                      anchors.verticalCenter: parent.verticalCenter
                    }
                    Text {
                      text: modelData.name + (modelData.pid ? " (PID " + modelData.pid + ")" : "")
                      font.family: Style.font.family
                      font.pixelSize: Style.font.body
                      font.bold: true
                      color: Color.foreground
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
                      color: Util.alpha(Color.foreground, 0.10)
                      border.width: 1
                      border.color: Util.alpha(Color.foreground, 0.18)
                      anchors.verticalCenter: parent.verticalCenter

                      Text {
                        id: svcBadgeText
                        anchors.centerIn: parent
                        text: "systemd"
                        font.family: Style.font.family
                        font.pixelSize: Math.max(9, Style.font.caption - 2)
                        color: Util.alpha(Color.foreground, 0.75)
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
                      color: copyArea.containsMouse ? Util.alpha(Color.foreground, 0.22) : Util.alpha(Color.foreground, 0.12)
                      border.width: 1
                      border.color: Util.alpha(Color.foreground, 0.20)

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
                          color: Color.foreground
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
                      color: pinArea.containsMouse ? Util.alpha(Color.accent, 0.35) : Util.alpha(Color.accent, 0.20)
                      border.width: 1
                      border.color: Color.accent

                      Text {
                        anchors.centerIn: parent
                        text: strings.t("pin", "+ Pin")
                        font.family: Style.font.family
                        font.pixelSize: Style.font.caption
                        font.bold: true
                        color: Color.accent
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
                      width: serverCard.isStopping ? Style.space(82) : Style.space(56)
                      height: Style.space(24)
                      radius: root.getRounding(4)
                      color: serverCard.isStopping ? Color.warning : (stopArea.containsMouse ? Qt.darker(Color.urgent, 1.15) : Color.urgent)

                      Text {
                        anchors.centerIn: parent
                        text: serverCard.isStopping ? strings.t("stopping", "Stopping...") : strings.t("stop", "STOP")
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
                  }
                }

                // Model info
                Text {
                  width: parent.width
                  text: strings.t("modelLabel", "Model") + ": " + modelData.model
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  color: Color.foreground
                  elide: Text.ElideRight
                }

                // Details badge row
                Row {
                  spacing: Style.space(12)
                  Text {
                    text: strings.t("vramLabel", "VRAM") + ": " + modelData.vram_gb
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Color.accent
                  }
                  Text {
                    visible: modelData.rss_mib > 0
                    text: strings.t("ramLabel", "RAM") + ": " + modelData.ram_gb
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Color.foreground, 0.72)
                  }
                  Text {
                    text: strings.t("portLabel", "Port") + ": " + modelData.port
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Color.foreground, 0.72)
                  }
                  Text {
                    text: strings.t("cpuLabel", "CPU") + ": " + modelData.cpu_pct + "%"
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    color: Util.alpha(Color.foreground, 0.72)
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
              color: Util.alpha(Color.foreground, 0.65)
            }

            Rectangle {
              id: addPresetBtn
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              width: addPresetText.implicitWidth + Style.space(16)
              height: Style.space(22)
              radius: root.getRounding(4)
              color: addPresetArea.containsMouse ? Util.alpha(Color.accent, 0.25) : Util.alpha(Color.accent, 0.12)
              border.width: 1
              border.color: Util.alpha(Color.accent, 0.30)

              Text {
                id: addPresetText
                anchors.centerIn: parent
                text: root.showAddPresetForm ? strings.t("cancel", "✕ Cancel") : strings.t("addPreset", "+ Add Preset")
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
                color: Color.accent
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
            color: Util.alpha(Color.foreground, 0.07)
            border.width: 1
            border.color: Util.alpha(Color.accent, 0.40)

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
                color: Color.foreground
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
                spacing: Style.space(8)

                Rectangle {
                  width: saveLabel.implicitWidth + Style.space(22)
                  height: Style.space(26)
                  radius: root.getRounding(4)
                  color: saveArea.containsMouse ? Qt.lighter(Color.accent, 1.1) : Color.accent

                  Text {
                    id: saveLabel
                    anchors.centerIn: parent
                    text: strings.t("save", "Save")
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: true
                    color: Color.background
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
                height: Style.space(34)
                radius: root.getRounding(6)
                color: isLaunching ? Util.alpha(Color.accent, 0.25) : (pArea.containsMouse ? Util.alpha(Color.foreground, 0.16) : Util.alpha(Color.foreground, 0.08))
                border.width: 1
                border.color: isOnline ? Color.accent : Util.alpha(Color.foreground, 0.20)

                Row {
                  anchors.centerIn: parent
                  spacing: Style.space(4)
                  width: parent.width - Style.space(12)

                  Text {
                    text: isLaunching ? "⏳" : (isOnline ? "●" : "▶")
                    font.pixelSize: Style.font.caption
                    color: isOnline ? "#10b981" : Color.accent
                    anchors.verticalCenter: parent.verticalCenter
                  }
                  Text {
                    text: isLaunching ? strings.t("starting", "Starting...") : modelData.name
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                    font.bold: isOnline || isLaunching
                    color: Color.foreground
                    elide: Text.ElideRight
                    width: parent.width - Style.space(14)
                    anchors.verticalCenter: parent.verticalCenter
                  }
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
                  color: delArea.containsMouse ? Color.urgent : Util.alpha(Color.foreground, 0.25)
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
        }
      }
    }
  }
}
