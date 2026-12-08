import QtQuick
import QtMultimedia
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui

// Frigate cameras: one icon in the bar, the pictures in the panel.
//
// The bar shows nothing but a camera glyph, lit while Frigate reports a
// detection, so a camera that sees something is noticeable out of the corner
// of your eye without a video feed sitting in the bar all day. Everything
// you would actually look at lives in the panel: the selected camera large,
// the rest as thumbnails underneath.
//
// The selected camera plays as real video, straight off Frigate's go2rtc
// restream, and only while the panel is open. The thumbnails stay stills
// refreshed every few seconds. A still is also what fills the large view
// while the stream connects, which takes a second or two.
//
// All the talking to Frigate is in `bin/frigate`. Nothing here knows a
// credential, and nothing here talks to the cameras themselves.
//
// Glyphs are \u escapes rather than literal characters, so the source
// survives editors and patches that mangle private-use codepoints.
Panel {
  id: root

  moduleName: "gbyx3.frigate"
  ipcTarget: "gbyx3.frigate"

  readonly property string iconCamera: "\uf03d"

  readonly property string script: {
    var s = Qt.resolvedUrl("bin/frigate").toString()
    if (s.indexOf("file://") === 0)
      s = decodeURIComponent(s.substring("file://".length))
    if (s.indexOf("localhost/") === 0)
      s = s.substring("localhost".length)
    if (s.charAt(0) !== "/")
      s = "/" + s
    return s
  }

  readonly property int rtspPort: setting("rtspPort", 8554)
  readonly property int archiveKeep: setting("archiveKeep", 60)
  readonly property string viewerCommand: setting("viewerCommand", "xdg-open {path}")
  FileView {
    id: hostFile
    path: Quickshell.env("HOME") + "/.config/frigate/host"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: Qt.callLater(root.refreshCameras)
  }

  FileView {
    id: proxyFile
    path: Quickshell.env("HOME") + "/.config/frigate/proxy"
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: Qt.callLater(root.refreshCameras)
  }

  readonly property string host: {
    var fromSettings = String(setting("host", "") || "").trim()
    if (fromSettings !== "") return fromSettings
    try {
      return String(hostFile.text() || "").trim().split(/\n/)[0]
    } catch (e) {
      return ""
    }
  }

  readonly property string proxy: {
    var fromSettings = String(setting("proxy", "") || "").trim()
    if (fromSettings !== "") return fromSettings
    try {
      return String(proxyFile.text() || "").trim().split(/\n/)[0]
    } catch (e) {
      return ""
    }
  }
  // Live video cannot go through an HTTP proxy; SOCKS5 gets a local MPEG-TS
  // front so Qt never has to speak SOCKS or RTSP-over-UDP itself.
  readonly property bool socksProxy: {
    var p = String(proxy).trim().toLowerCase()
    if (p === "") return false
    if (p.indexOf("http://") === 0 || p.indexOf("https://") === 0) return false
    return true
  }
  property bool mediaProxyReady: false
  property int mediaProxyBackoff: 2000

  readonly property bool verifySsl: {
    var v = setting("verifySsl", true)
    if (v === false || v === 0 || String(v).toLowerCase() === "false")
      return false
    return true
  }

  function cmd(args) {
    var c = [root.script,
             "--rtsp-port", String(root.rtspPort),
             "--archive-keep", String(root.archiveKeep),
             "--viewer", root.viewerCommand]
    if (root.host !== "")
      c = c.concat(["--host", root.host])
    if (root.proxy !== "")
      c = c.concat(["--proxy", root.proxy])
    if (!root.verifySsl)
      c = c.concat(["--no-verify-ssl"])
    return c.concat(args)
  }

  readonly property color foreground: bar ? bar.foreground : Commons.Color.foreground
  readonly property string fontFamily: bar ? bar.fontFamily : Style.font.family

  readonly property int panelWidth: setting("panelWidth", 800)
  readonly property int refreshMs: setting("refreshMs", 1000)
  readonly property int motionHoldMs: setting("motionHoldMs", 45000)

  property var cameras: []
  property bool reachable: false
  property string lastError: ""
  property bool listDirty: false
  property string selectedId: ""
  property var frames: ({})
  property var streams: ({})
  property var events: []
  property string reviewPath: ""
  property var lastCapture: ({})
  property string motionId: ""

  readonly property var alertCameras: {
    var raw = setting("alertCameras", "")
    var parts = Array.isArray(raw) ? raw : String(raw).split(",")
    var names = []
    for (var i = 0; i < parts.length; i++) {
      var name = String(parts[i]).trim()
      if (name !== "") names.push(name.toLowerCase())
    }
    return names
  }

  function alerts(id) {
    if (alertCameras.length === 0) return true
    var name = nameOf(id).toLowerCase()
    var key = String(id).toLowerCase()
    for (var i = 0; i < alertCameras.length; i++) {
      if (alertCameras[i] === name || alertCameras[i] === key) return true
    }
    return false
  }

  readonly property bool hasCameras: cameras.length > 0

  function cameraById(id) {
    for (var i = 0; i < cameras.length; i++) if (cameras[i].id === id) return cameras[i]
    return null
  }

  readonly property var selected: cameraById(selectedId)
  readonly property var motionCamera: cameraById(motionId)

  readonly property bool reviewing: reviewPath !== ""
  readonly property var reviewEvent: {
    for (var i = 0; i < events.length; i++)
      if (events[i].path === reviewPath) return events[i]
    return null
  }
  readonly property string reviewCamera: reviewEvent ? reviewEvent.camera : ""
  readonly property int reviewTs: reviewEvent ? reviewEvent.ts : 0

  function frameFor(id) {
    var p = frames[id]
    return p ? "file://" + p : ""
  }

  function setFrame(id, path) {
    var next = {}
    for (var k in frames) next[k] = frames[k]
    next[id] = path
    frames = next
  }

  function setStream(id, url) {
    var next = {}
    for (var k in streams) next[k] = streams[k]
    next[id] = url
    streams = next
  }

  readonly property string selectedStream: selectedId !== "" && streams[selectedId]
    ? streams[selectedId] : ""

  Process {
    id: streamProc
    property string cameraId: ""
    stdout: StdioCollector {
      onStreamFinished: {
        var url = text.trim()
        if (url.indexOf("rtsp://") === 0 || url.indexOf("http://127.0.0.1:") === 0)
          root.setStream(streamProc.cameraId, url)
      }
    }
  }

  function resolveStream(id) {
    if (id === "" || streams[id] || streamProc.running) return
    if (root.socksProxy && !root.mediaProxyReady) return
    streamProc.cameraId = id
    streamProc.command = root.cmd(["stream", id])
    streamProc.running = true
  }

  Process {
    id: mediaProxy
    running: root.socksProxy && root.opened
    command: root.cmd(["media-proxy"])
    stdout: SplitParser {
      onRead: function(line) {
        try {
          var data = JSON.parse(line)
          root.mediaProxyReady = data.ok === true && !!data.http
          if (root.mediaProxyReady) {
            root.mediaProxyBackoff = 2000
            if (root.selectedId !== "")
              root.resolveStream(root.selectedId)
          }
        } catch (e) {
        }
      }
    }
    onExited: {
      root.mediaProxyReady = false
      root.streams = ({})
      if (root.socksProxy && root.opened) {
        mediaProxyRestart.interval = root.mediaProxyBackoff
        mediaProxyRestart.start()
        root.mediaProxyBackoff = Math.min(root.mediaProxyBackoff * 2, 60000)
      }
    }
  }

  Timer {
    id: mediaProxyRestart
    onTriggered: if (root.socksProxy && root.opened && !mediaProxy.running) mediaProxy.running = true
  }

  // Bar geometry. Panel, unlike BarWidget, does not define these, and the
  // host only injects fixedEdge into a widget that declares it.
  property string fixedEdge: "center"
  readonly property bool vertical: bar ? bar.vertical : false
  readonly property int barSize: bar ? bar.barSize : Style.bar.sizeHorizontal

  // On a left/right bar there is no room for the camera name beside the icon,
  // so the widget falls back to the icon alone (lit, with the name in the
  // tooltip), as the built-in widgets do.
  readonly property bool showLabel: hasAlert && !vertical
  // In a section whose end stays put, the name opens before the icon so the
  // icon itself does not move when a detection starts or ends.
  readonly property bool labelFirst: fixedEdge === "end"

  implicitWidth: vertical
    ? barSize
    : button.implicitWidth + (showLabel ? label.implicitWidth + Style.space(6) : 0)
  implicitHeight: button.implicitHeight

  readonly property bool hasAlert: motionId !== "" && motionCamera !== null

  Behavior on implicitWidth {
    enabled: !root.vertical
    NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic }
  }

  function parseHelperJson(text) {
    var lines = String(text || "").trim().split(/\n/)
    for (var i = lines.length - 1; i >= 0; i--) {
      var line = lines[i].trim()
      if (line.charAt(0) !== "{") continue
      try {
        return JSON.parse(line)
      } catch (e) {
      }
    }
    return null
  }

  function refreshCameras() {
    if (listProc.running) {
      root.listDirty = true
      return
    }
    listProc.command = root.cmd(["list"])
    listProc.running = true
  }

  property bool watchOn: true

  onSettingsChanged: Qt.callLater(root.refreshCameras)
  onProxyChanged: {
    watchOn = false
    Qt.callLater(function() {
      watchOn = true
      root.refreshCameras()
    })
  }
  onHostChanged: Qt.callLater(root.refreshCameras)

  Process {
    id: listProc
    stdout: StdioCollector {
      onStreamFinished: {
        var data = root.parseHelperJson(text)
        if (!data) {
          root.reachable = false
          if (String(text).trim() !== "")
            root.lastError = String(text).trim().split(/\n/).pop()
          return
        }
        root.reachable = data.ok === true
        root.cameras = data.cameras || []
        root.lastError = data.ok === true ? "" : String(data.error || "Frigate unreachable")
        if (root.selectedId === "" && root.cameras.length > 0)
          root.selectedId = root.cameras[0].id
      }
    }
    stderr: StdioCollector {
      onStreamFinished: {
        var t = String(text).trim()
        if (t !== "" && !root.reachable)
          root.lastError = t.split(/\n/).pop()
      }
    }
    onExited: function(exitCode) {
      if (root.listDirty) {
        root.listDirty = false
        Qt.callLater(root.refreshCameras)
      }
    }
  }

  Timer {
    interval: root.reachable ? 600000 : 8000
    running: true
    repeat: true
    triggeredOnStart: true
    onTriggered: root.refreshCameras()
  }

  Process {
    id: mainShot
    property string cameraId: ""
    stdout: StdioCollector {
      onStreamFinished: {
        var path = text.trim()
        if (path !== "" && path.charAt(0) === "/") root.setFrame(mainShot.cameraId, path)
      }
    }
  }

  Process {
    id: thumbShot
    property string cameraId: ""
    stdout: StdioCollector {
      onStreamFinished: {
        var path = text.trim()
        if (path !== "" && path.charAt(0) === "/") root.setFrame(thumbShot.cameraId, path)
      }
    }
  }

  function grab(proc, id) {
    if (id === "" || proc.running) return
    proc.cameraId = id
    proc.command = root.cmd(["snapshot", id])
    proc.running = true
  }

  Timer {
    id: mainTimer
    interval: root.refreshMs
    running: root.opened && root.selectedId !== ""
      && player.playbackState !== MediaPlayer.PlayingState
    repeat: true
    triggeredOnStart: true
    onTriggered: root.grab(mainShot, root.selectedId)
  }

  Timer {
    id: thumbTimer
    property int cursor: 0
    interval: 1500
    running: root.opened && root.cameras.length > 1
    repeat: true
    triggeredOnStart: true
    onTriggered: {
      if (root.cameras.length === 0) return
      cursor = (cursor + 1) % root.cameras.length
      var id = root.cameras[cursor].id
      if (id !== root.selectedId) root.grab(thumbShot, id)
    }
  }

  onOpenedChanged: {
    if (opened) {
      thumbTimer.cursor = 0
      root.grab(mainShot, root.selectedId)
      root.resolveStream(root.selectedId)
      root.refreshEvents()
    } else {
      root.reviewPath = ""
      player.stop()
    }
  }

  Process {
    id: watchProc
    running: root.watchOn
    command: root.cmd(["watch"])
    stdout: SplitParser {
      onRead: function(line) {
        var event
        try {
          event = JSON.parse(line)
        } catch (e) {
          return
        }
        if (event.type !== "motion" || !event.camera) return
        if (!root.alerts(event.camera)) return
        root.onMotion(event.camera, event.id || "")
      }
    }
  }

  Timer {
    id: motionTimer
    interval: root.motionHoldMs
    onTriggered: root.motionId = ""
  }

  function onMotion(id, eventId) {
    motionId = id
    motionTimer.restart()
    capture(id, eventId)
    if (opened) archiveTimer.restart()
  }

  Timer {
    id: archiveTimer
    interval: 4000
    onTriggered: root.refreshEvents()
  }

  readonly property int captureThrottleMs: setting("captureThrottleMs", 25000)

  Process {
    id: captureProc
  }

  readonly property bool notify: setting("notify", true)

  function capture(id, eventId) {
    var now = Date.now()
    if (lastCapture[id] && now - lastCapture[id] < captureThrottleMs) return
    if (captureProc.running) return

    var next = {}
    for (var k in lastCapture) next[k] = lastCapture[k]
    next[id] = now
    lastCapture = next

    var args = notify
      ? ["capture", id, nameOf(id)]
      : ["capture", id, ""]
    if (eventId)
      args.push(String(eventId))
    captureProc.command = root.cmd(args)
    captureProc.running = true
  }

  Process {
    id: eventsProc
    stdout: StdioCollector {
      onStreamFinished: {
        try {
          var data = JSON.parse(text)
          root.events = data.events || []
        } catch (e) {
          root.events = []
        }
      }
    }
  }

  function refreshEvents() {
    if (eventsProc.running) return
    eventsProc.command = root.cmd(["events", "12"])
    eventsProc.running = true
  }

  property double now: Date.now()

  Timer {
    interval: 10000
    running: root.opened
    repeat: true
    triggeredOnStart: true
    onTriggered: root.now = Date.now()
  }

  function agoOf(ts) {
    var secs = Math.max(0, Math.round((now - ts * 1000) / 1000))
    if (secs < 60) return secs + "s"
    if (secs < 3600) return Math.floor(secs / 60) + "m"
    if (secs < 86400) return Math.floor(secs / 3600) + "h"
    return Math.floor(secs / 86400) + "d"
  }

  function agoLongOf(ts) {
    var secs = Math.max(0, Math.round((now - ts * 1000) / 1000))
    if (secs < 10) return "just now"
    if (secs < 60) return secs + " seconds ago"
    if (secs < 120) return "a minute ago"
    if (secs < 3600) return Math.floor(secs / 60) + " minutes ago"
    if (secs < 7200) return "an hour ago"
    if (secs < 86400) return Math.floor(secs / 3600) + " hours ago"
    if (secs < 172800) return "yesterday"
    return Math.floor(secs / 86400) + " days ago"
  }

  function nameOf(id) {
    var c = cameraById(id)
    return c ? c.name : id
  }

  function plain(s) {
    return String(s === undefined || s === null ? "" : s).replace(/[<>]/g, "")
  }

  IpcHandler {
    target: "gbyx3.frigate.test"

    function motion(name: string): string {
      for (var i = 0; i < root.cameras.length; i++) {
        var cam = root.cameras[i]
        if (cam.name.toLowerCase() !== name.toLowerCase()
            && cam.id.toLowerCase() !== name.toLowerCase()) continue
        var id = cam.id
        if (!root.alerts(id)) return cam.name + " is not in alertCameras"
        root.onMotion(id, "")
        return "motion on " + cam.name
      }
      return "no camera named " + name
    }

    function clear(): string {
      root.motionId = ""
      motionTimer.stop()
      return "off"
    }
  }

  readonly property string eventsUrl: setting("eventsUrl", "http://{host}/review")

  Process {
    id: browserProc
  }

  function openFrigate(id) {
    var url = eventsUrl.replace("{host}", host).replace("{camera}", id || "")
    browserProc.command = root.cmd(["open", id || "", url])
    browserProc.running = true
    root.close()
  }

  BarIconButton {
    id: button
    anchors.left: root.vertical || !root.labelFirst ? parent.left : undefined
    anchors.right: root.vertical || root.labelFirst ? parent.right : undefined
    anchors.top: parent.top
    anchors.bottom: parent.bottom
    bar: root.bar
    text: root.iconCamera
    active: root.motionId !== ""
    dimmed: root.motionId === "" || !root.reachable
    tooltipText: !root.reachable
      ? root.plain(root.lastError !== "" ? "Frigate: " + root.lastError : "Frigate unreachable")
      : (root.motionCamera
         ? root.plain("Detection at " + root.motionCamera.name)
         : "Cameras")

    onPressed: function(b) {
      if (b === Qt.MiddleButton) {
        root.openFrigate(root.motionId !== "" ? root.motionId : root.selectedId)
        return
      }
      if (!root.opened && root.motionId !== "") root.selectedId = root.motionId
      root.toggle()
    }
  }

  Text {
    id: label
    textFormat: Text.PlainText
    anchors.left: root.labelFirst ? undefined : button.right
    anchors.leftMargin: Style.space(2)
    anchors.right: root.labelFirst ? button.left : undefined
    anchors.rightMargin: Style.space(2)
    anchors.verticalCenter: parent.verticalCenter
    visible: root.showLabel
    text: root.hasAlert ? root.motionCamera.name : ""
    font.family: root.fontFamily
    font.pixelSize: Style.font.bodySmall
    color: root.bar ? root.bar.urgent : Commons.Color.urgent

    MouseArea {
      anchors.fill: parent
      cursorShape: Qt.PointingHandCursor
      onClicked: {
        root.selectedId = root.motionId
        root.toggle()
      }
    }
  }

  PopupCard {
    id: popup
    anchorItem: button
    bar: root.bar
    owner: root
    open: root.opened
    triggerMode: "click"
    contentWidth: popup.fittedContentWidth(Style.space(root.panelWidth))
    contentHeight: popup.fittedContentHeight(content.implicitHeight)

    Column {
      id: content
      anchors.fill: parent
      spacing: Style.space(8)

      PanelSectionHeader {
        width: parent.width
        text: root.reviewing
          ? root.plain(root.nameOf(root.reviewCamera).toUpperCase() + "  \u00b7  "
                       + root.agoLongOf(root.reviewTs))
          : (root.selected ? root.plain(root.selected.name.toUpperCase()) : "CAMERAS")
        foreground: root.foreground
        fontFamily: root.fontFamily
      }

      Rectangle {
        width: parent.width
        height: Math.round(width * 9 / 16)
        radius: Style.space(6)
        color: Qt.rgba(0, 0, 0, 0.35)
        clip: true

        SmoothFrame {
          id: mainImage
          anchors.fill: parent
          source: root.reviewing
            ? "file://" + root.reviewPath
            : (root.selected ? root.frameFor(root.selected.id) : "")
          visible: ready
        }

        VideoOutput {
          id: video
          anchors.fill: parent
          fillMode: VideoOutput.PreserveAspectCrop
          visible: !root.reviewing && player.playbackState === MediaPlayer.PlayingState
        }

        MediaPlayer {
          id: player
          videoOutput: video
          source: root.opened && !root.reviewing ? root.selectedStream : ""
          onSourceChanged: if (source != "") play(); else stop()
          onErrorOccurred: function(err, str) {
            console.log("gbyx3.frigate: stream error", err, str)
          }
        }

        Text {
          textFormat: Text.PlainText
          anchors.centerIn: parent
          visible: !mainImage.visible && !video.visible
          text: root.reachable ? "Connecting" : (root.lastError !== "" ? root.lastError : "Frigate unreachable")
          font.family: root.fontFamily
          font.pixelSize: Style.font.caption
          color: root.foreground
          opacity: 0.6
        }

        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: root.openFrigate(root.reviewing ? root.reviewCamera : root.selectedId)
        }

        Rectangle {
          anchors.left: parent.left
          anchors.top: parent.top
          anchors.margins: Style.space(6)
          visible: root.reviewing
          width: backLabel.implicitWidth + Style.space(12)
          height: backLabel.implicitHeight + Style.space(6)
          radius: height / 2
          color: Qt.rgba(0, 0, 0, 0.6)

          Text {
            id: backLabel
            textFormat: Text.PlainText
            anchors.centerIn: parent
            text: "\u2190 live"
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            color: root.foreground
          }

          MouseArea {
            anchors.fill: parent
            cursorShape: Qt.PointingHandCursor
            onClicked: root.reviewPath = ""
          }
        }

        Rectangle {
          anchors.right: parent.right
          anchors.top: parent.top
          anchors.margins: Style.space(6)
          visible: !root.reviewing && root.motionId !== "" && root.selected
            && root.motionId === root.selected.id
          width: motionLabel.implicitWidth + Style.space(10)
          height: motionLabel.implicitHeight + Style.space(4)
          radius: height / 2
          color: Qt.rgba(0, 0, 0, 0.55)

          Text {
            id: motionLabel
            textFormat: Text.PlainText
            anchors.centerIn: parent
            text: "detection"
            font.family: root.fontFamily
            font.pixelSize: Style.font.caption
            color: root.foreground
          }
        }
      }

      Flow {
        width: parent.width
        spacing: Style.space(6)
        visible: root.cameras.length > 1

        Repeater {
          model: root.cameras

          Rectangle {
            required property var modelData

            readonly property bool isSelected: modelData.id === root.selectedId
            readonly property bool hasMotion: modelData.id === root.motionId
            readonly property int cols: Math.max(1, Math.min(4, root.cameras.length))

            width: Math.floor((content.width - Style.space(6) * (cols - 1)) / cols)
            height: Math.round(width * 9 / 16)
            radius: Style.space(4)
            color: Qt.rgba(0, 0, 0, 0.35)
            clip: true

            border.width: hasMotion ? Style.space(2) : (isSelected ? Style.space(1) : 0)
            border.color: root.foreground
            opacity: isSelected || hasMotion ? 1 : 0.55

            SmoothFrame {
              anchors.fill: parent
              anchors.margins: parent.border.width
              source: root.frameFor(modelData.id)
            }

            Text {
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.bottom: parent.bottom
              anchors.margins: Style.space(4)
              text: modelData.name
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              color: root.foreground
              style: Text.Outline
              styleColor: Qt.rgba(0, 0, 0, 0.7)
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: {
                root.selectedId = modelData.id
                root.grab(mainShot, modelData.id)
                root.resolveStream(modelData.id)
              }
            }
          }
        }
      }

      PanelSectionHeader {
        width: parent.width
        visible: root.events.length > 0
        text: "RECENTLY SEEN"
        foreground: root.foreground
        fontFamily: root.fontFamily
      }

      Row {
        width: parent.width
        spacing: Style.space(6)
        visible: root.events.length > 0

        Repeater {
          model: root.events.slice(0, 4)

          Rectangle {
            required property var modelData

            readonly property bool isReviewed: modelData.path === root.reviewPath

            width: Math.floor((content.width - Style.space(6) * 3) / 4)
            height: Math.round(width * 9 / 16)
            radius: Style.space(4)
            color: Qt.rgba(0, 0, 0, 0.35)
            clip: true

            border.width: isReviewed ? Style.space(1) : 0
            border.color: root.foreground
            opacity: isReviewed ? 1 : 0.75

            SmoothFrame {
              anchors.fill: parent
              anchors.margins: parent.border.width
              source: "file://" + modelData.path
            }

            Text {
              textFormat: Text.PlainText
              anchors.left: parent.left
              anchors.bottom: parent.bottom
              anchors.margins: Style.space(4)
              text: root.agoOf(modelData.ts) + "  " + root.nameOf(modelData.camera)
              font.family: root.fontFamily
              font.pixelSize: Style.font.caption
              color: root.foreground
              style: Text.Outline
              styleColor: Qt.rgba(0, 0, 0, 0.7)
            }

            MouseArea {
              anchors.fill: parent
              cursorShape: Qt.PointingHandCursor
              onClicked: root.reviewPath = isReviewed ? "" : modelData.path
            }
          }
        }
      }

      Text {
        textFormat: Text.PlainText
        width: parent.width
        visible: !root.hasCameras
        text: root.reachable ? "No cameras found" : (root.lastError !== "" ? root.lastError : "Frigate unreachable")
        horizontalAlignment: Text.AlignHCenter
        font.family: root.fontFamily
        font.pixelSize: Style.font.caption
        color: root.foreground
        opacity: 0.6
      }
    }
  }
}
