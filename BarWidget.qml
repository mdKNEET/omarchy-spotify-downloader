import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Ui
import "Model.js" as Model

// Spotify & YouTube Downloader: paste a link, queue it, watch it download via
// spotDL (Spotify) or yt-dlp (YouTube and SoundCloud).
// Up to `maxConcurrent` lanes run a download in parallel (see the Repeater near
// the bottom); each lane owns one Process and claims the next queued job
// once free. root.jobs is the single source of truth for the popup's list;
// every mutation reassigns the whole array (the established pattern in this
// codebase, e.g. the Dropbox plugin's `files` list) so the Repeater re-renders.
BarWidget {
  id: root
  moduleName: "io.github.mdkneet.spotify-downloader"

  readonly property string homeDir: Quickshell.env("HOME") || ""
  readonly property string downloadDirRaw: root.setting("downloadDir", "~/Music/Spotify")
  readonly property string resolvedDir: Model.expandHome(downloadDirRaw, homeDir)
  readonly property int maxConcurrent: {
    var n = parseInt(root.setting("maxConcurrent", 3), 10)
    if (!isFinite(n)) n = 3
    return Math.max(1, Math.min(6, n))
  }
  readonly property string audioFormat: root.setting("audioFormat", "mp3")
  // Every site has its own format; without one it follows the Spotify format.
  readonly property string youtubeFormat: root.setting("youtubeFormat", audioFormat)
  readonly property string soundcloudFormat: root.setting("soundcloudFormat", audioFormat)
  readonly property string soundcloudLongFormat: root.setting("soundcloudLongFormat", "m4a")
  readonly property int soundcloudLongMinutes: {
    var n = parseInt(root.setting("soundcloudLongMinutes", 10), 10)
    return isFinite(n) ? Math.max(1, n) : 10
  }
  readonly property string youtubeMode: root.setting("youtubeMode", "audio")
  readonly property string serverScript: String(Qt.resolvedUrl("smb-share.py")).replace(/^file:\/\//, "")
  readonly property string jobScript: String(Qt.resolvedUrl("download-job.sh")).replace(/^file:\/\//, "")

  readonly property string bitrate: root.setting("bitrate", "192k")

  // Server (SMB) destination. "" for a local folder, otherwise "checking",
  // "connected", "auth" (login needed), "unreachable" or "error".
  readonly property string smbUser: root.setting("smbUser", "")
  readonly property string serverUri: Model.withUser(Model.smbUri(resolvedDir), smbUser)
  readonly property var serverInfo: Model.smbParts(serverUri)
  property string serverState: ""
  property string serverMessage: ""
  property string serverAccount: ""
  property bool loginOpen: false
  property bool rememberPassword: true
  readonly property bool loginVisible: serverUri !== "" && (loginOpen || serverState === "auth")
  readonly property bool serverProblem: serverUri !== ""
    && (serverState === "auth" || serverState === "unreachable" || serverState === "error")

  readonly property var bitrateOptions: ["128k", "192k", "256k", "320k"]
  readonly property var concurrencyOptions: ["1", "2", "3", "4", "5", "6"]
  readonly property var formatOptions: ["mp3", "flac", "opus", "m4a", "wav", "ogg"]
  readonly property var longMinutesOptions: ["5", "10", "15", "20", "30", "60"]
  readonly property var youtubeModeOptions: ["audio", "video"]

  property var jobs: []
  property int _nextId: 1
  property bool popupOpen: false
  property bool settingsOpen: false

  property bool spotdlChecked: false
  property bool spotdlMissing: false

  readonly property int downloadingCount: {
    var n = 0
    for (var i = 0; i < jobs.length; i++) if (jobs[i].status === "downloading") n++
    return n
  }
  readonly property int queuedCount: {
    var n = 0
    for (var i = 0; i < jobs.length; i++) if (jobs[i].status === "queued") n++
    return n
  }
  // open()/close()/opened let Bar.findPanelWidget route shell.summon/hide/toggle
  // (and therefore a user keybind) to this widget's popup, the same contract
  // the built-in weather/audio/network widgets use.
  readonly property bool opened: popupOpen
  function open() { popupOpen = true }
  function close() { popupOpen = false }

  // Only looks at the server when the popup is opened or the destination
  // changes, so an idle widget runs nothing.
  onPopupOpenChanged: {
    if (popupOpen) checkServer()
    else {
      loginOpen = false
      passwordField.text = ""
    }
  }
  onServerUriChanged: {
    serverState = ""
    serverMessage = ""
    serverAccount = ""
    if (popupOpen) checkServer()
  }

  function runServer(args, secret) {
    if (serverProc.running) return
    serverProc.target = root.serverUri
    serverProc.loginUser = secret === undefined ? "" : userField.text.trim()
    serverProc.secret = secret === undefined ? "" : secret
    serverProc.command = ["/usr/bin/python3", root.serverScript].concat(args)
    root.serverState = "checking"
    root.serverMessage = ""
    serverProc.running = true
  }

  function checkServer() {
    if (serverUri !== "") runServer(["connect", serverUri])
  }

  function login() {
    if (serverProc.running) return
    if (userField.text.trim() === "" || passwordField.text === "") {
      root.serverMessage = "Vul een gebruikersnaam en wachtwoord in"
      return
    }
    root.loginOpen = true
    var args = ["login", serverUri, userField.text.trim()]
    if (root.rememberPassword) args.push("--remember")
    runServer(args, passwordField.text)
    passwordField.text = ""
  }

  function finishServer(line) {
    var result = Model.parseServerLine(line)
    var user = serverProc.loginUser
    root.serverState = result.state
    root.serverMessage = result.message
    if (result.state !== "connected") {
      if (root.loginVisible) Qt.callLater(function() { passwordField.forceActiveFocus() })
      return
    }
    root.loginOpen = false
    root.serverAccount = Model.smbParts(result.uri).user
    if (user !== "" && user !== root.smbUser) root.saveSetting("smbUser", user)
    root.retryServerJobs()
  }

  // Jobs that failed only because of the server continue once it is back.
  function retryServerJobs() {
    var ids = root.jobs.filter(function(j) { return j.status === "error" && j.serverFailure }).map(function(j) { return j.id })
    for (var i = 0; i < ids.length; i++) root.retryJob(ids[i])
  }

  function checkSpotdl() {
    spotdlChecked = false
    checkProc.running = false
    checkProc.running = true
  }

  function updateJob(id, patch) {
    var idx = -1
    for (var i = 0; i < root.jobs.length; i++) {
      if (root.jobs[i].id === id) { idx = i; break }
    }
    if (idx === -1) return
    var arr = root.jobs.slice()
    var merged = {}
    for (var k in arr[idx]) merged[k] = arr[idx][k]
    for (var k2 in patch) merged[k2] = patch[k2]
    arr[idx] = merged
    root.jobs = arr
  }

  function pruneJobs() {
    var MAX = 10
    if (root.jobs.length <= MAX) return
    var arr = root.jobs.slice()
    var i = 0
    while (arr.length > MAX && i < arr.length) {
      if (arr[i].status === "done" || arr[i].status === "error") arr.splice(i, 1)
      else i++
    }
    root.jobs = arr
  }

  function nextQueuedJob() {
    for (var i = 0; i < root.jobs.length; i++) {
      if (root.jobs[i].status === "queued") return root.jobs[i]
    }
    return null
  }

  function pump() {
    for (var i = 0; i < root.maxConcurrent && i < laneRepeater.count; i++) {
      var lane = laneRepeater.itemAt(i)
      if (!lane || lane.jobId !== -1) continue
      var next = root.nextQueuedJob()
      if (!next) break
      lane.beginJob(next)
    }
  }

  function addUrl(rawUrl) {
    var links = Model.splitLinks(rawUrl)
    for (var i = 0; i < links.length; i++) root.addJob(links[i])
  }

  function addJob(url) {
    var job = {
      id: root._nextId++,
      url: url,
      title: Model.shortLabel(url),
      status: "queued",
      message: "In wachtrij",
      progress: 0
    }
    root.jobs = root.jobs.concat([job])
    root.pruneJobs()
    root.pump()
  }

  function removeJob(id) {
    root.jobs = root.jobs.filter(function(j) { return j.id !== id })
  }

  function cancelJob(id) {
    root.removeJob(id)
    for (var i = 0; i < laneRepeater.count; i++) {
      var lane = laneRepeater.itemAt(i)
      if (lane && lane.jobId === id) { lane.stop(); break }
    }
  }

  function retryJob(id) {
    updateJob(id, { status: "queued", message: "In wachtrij", progress: 0, serverFailure: false })
    pump()
  }

  function finishJob(id, exitCode, lastLine) {
    var success = exitCode === 0
    // download-job.sh: 77 is "login needed", 69 is "server unreachable".
    var serverFailure = exitCode === 77 || exitCode === 69
    if (serverFailure && !serverProc.running) {
      root.serverState = exitCode === 77 ? "auth" : "unreachable"
      root.serverMessage = lastLine || ""
    }
    var patch = {
      serverFailure: serverFailure,
      status: success ? "done" : "error",
      message: success
        ? (/^Opgeslagen op server/.test(lastLine || "") ? lastLine : "Klaar")
        : (lastLine || "Download mislukt")
    }
    if (success) patch.progress = 100
    updateJob(id, patch)
    pruneJobs()
  }

  function saveSetting(key, value) {
    var next = {}
    for (var k in root.settings) next[k] = root.settings[k]
    next[key] = value
    // The account belongs to one server.
    if (key === "downloadDir" && !Model.sameServer(root.serverUri, Model.smbUri(value))) delete next.smbUser
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function")
      root.bar.shell.updateEntryInline(root.moduleName, next)
  }

  function openDownloadFolder() {
    Qt.openUrlExternally(Model.fileUri(root.resolvedDir))
  }

  function installSpotdl() {
    if (root.bar) root.bar.run("omarchy-launch-floating-terminal-with-presentation " +
      Model.shq("command -v pipx >/dev/null 2>&1 || sudo pacman -S --noconfirm python-pipx; pipx install spotdl"))
  }

  function updateTools() {
    if (root.bar) root.bar.run("omarchy-launch-floating-terminal-with-presentation " +
      Model.shq("pipx upgrade spotdl; pipx runpip spotdl install --upgrade yt-dlp"))
  }

  Component.onCompleted: checkSpotdl()

  visible: true
  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Process {
    id: checkProc
    command: ["bash", "-lc", "command -v spotdl"]
    onExited: function(exitCode) {
      root.spotdlChecked = true
      root.spotdlMissing = exitCode !== 0
    }
  }

  // The password goes over stdin, never through the argument list.
  Process {
    id: serverProc
    property string target: ""
    property string loginUser: ""
    property string secret: ""
    stdinEnabled: true
    stdout: StdioCollector { id: serverStdout; waitForEnd: true }
    onStarted: {
      if (loginUser !== "") write(secret + "\n")
      secret = ""
    }
    onExited: function(exitCode) {
      // The destination changed meanwhile: this answer is about the old one.
      if (target !== root.serverUri) Qt.callLater(root.checkServer)
      else root.finishServer(serverStdout.text)
    }
  }

  // Fixed pool of worker lanes; pump() only ever hands work to the first
  // `maxConcurrent` of them. Keeping all six alive regardless of the current
  // setting means raising/lowering maxConcurrent never tears down a lane
  // that is mid-download.
  Repeater {
    id: laneRepeater
    model: 6

    Item {
      id: lane
      required property int index
      property int jobId: -1
      property bool cancelled: false
      property bool ytdlp: false

      function beginJob(job) {
        lane.jobId = job.id
        lane.cancelled = false
        lane.ytdlp = Model.usesYtdlp(job.url)
        root.updateJob(job.id, { status: "downloading", message: "Starten…" })
        proc.lastLine = ""
        proc.command = Model.buildCommand({ script: root.jobScript, url: job.url, dir: root.serverUri || root.resolvedDir, format: root.audioFormat, bitrate: root.bitrate, youtubeFormat: root.youtubeFormat, soundcloudFormat: root.soundcloudFormat, longFormat: root.soundcloudLongFormat, longMinutes: root.soundcloudLongMinutes, youtubeMode: root.youtubeMode })
        proc.running = true
      }

      function stop() {
        if (proc.running) {
          lane.cancelled = true
          proc.running = false
        }
      }

      function handleLine(raw) {
        var line = Model.cleanLine(raw)
        if (line === "" || /^Saved errors to /.test(line)) return
        proc.lastLine = line
        var youtubeUpdate = lane.ytdlp ? Model.parseYoutubeLine(line) : null
        if (youtubeUpdate) {
          root.updateJob(lane.jobId, youtubeUpdate)
          return
        }
        var stage = Model.parseStageLine(line)
        if (stage) {
          root.updateJob(lane.jobId, { title: stage.title, message: stage.stage, progress: stage.progress })
          return
        }
        if (/^Kopiëren naar server/.test(line)) {
          root.updateJob(lane.jobId, { message: line, progress: 98 })
          return
        }
        var title = Model.extractDownloadedTitle(line)
        if (title !== "") root.updateJob(lane.jobId, { title: title, message: "Klaar", progress: 100 })
        else root.updateJob(lane.jobId, { message: line })
      }

      Process {
        id: proc
        property string lastLine: ""
        stdout: SplitParser { onRead: function(line) { lane.handleLine(line) } }
        stderr: SplitParser { onRead: function(line) { lane.handleLine(line) } }
        onExited: function(exitCode) {
          var wasCancelled = lane.cancelled
          lane.cancelled = false
          if (!wasCancelled) root.finishJob(lane.jobId, exitCode, proc.lastLine)
          lane.jobId = -1
          root.pump()
        }
      }
    }
  }

  BarIconButton {
    id: button
    anchors.fill: parent
    bar: root.bar
    text: "󰝚"
    active: root.downloadingCount > 0
    slotSize: Style.bar.statusSlot
    fontSize: Style.font.caption
    tooltipText: root.downloadingCount > 0
      ? ("Spotify & YouTube Downloader: " + root.downloadingCount + " bezig, " + root.queuedCount + " in wachtrij")
      : "Spotify & YouTube Downloader"

    onPressed: function(b) {
      root.settingsOpen = false
      root.popupOpen = !root.popupOpen
    }
  }

  // KeyboardPanel (not PopupCard): PopupCard's xdg-popup window relies on
  // HyprlandFocusGrab for click/dismiss routing only and never actually
  // takes Wayland keyboard focus, so a TextField inside one shows a caret
  // but never receives real key events, so Ctrl+V silently went nowhere.
  // KeyboardPanel is Omarchy's own answer to that (see its header comment;
  // the network panel's wifi-password field relies on the same component
  // for exactly this reason): a PanelWindow that primes
  // WlrKeyboardFocus.Exclusive on open and drives `focusTarget` itself.
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: root.loginVisible ? passwordField : urlField
    contentWidth: popup.fittedContentWidth(Style.space(360))
    contentHeight: popup.fittedContentHeight(column.implicitHeight, Style.space(800))

    Column {
      id: column
      anchors.fill: parent
      spacing: Style.spacing.xl

      Item {
        width: parent.width
        height: gearButton.implicitHeight

        Text {
          textFormat: Text.PlainText
          text: "Spotify & YouTube Downloader"
          color: root.bar.foreground
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.subtitle
          font.bold: true
          anchors.left: parent.left
          anchors.verticalCenter: parent.verticalCenter
        }

        Button {
          id: gearButton
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          iconText: root.settingsOpen ? "" : "󰒓"
          text: root.settingsOpen ? "Terug" : ""
          tooltipText: root.settingsOpen ? "Terug naar downloads" : "Instellingen"
          foreground: root.bar.foreground
          onClicked: root.settingsOpen = !root.settingsOpen
        }
      }

      PanelSeparator { foreground: root.bar.foreground }

      // --- Dependency banner -------------------------------------------------
      Column {
        visible: root.spotdlChecked && root.spotdlMissing
        width: parent.width
        spacing: Style.spacing.md

        Text {
          textFormat: Text.PlainText
          text: "spotdl is niet gevonden op dit systeem."
          color: root.bar.urgent
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.Wrap
          width: parent.width
        }

        Row {
          spacing: Style.spacing.controlGap
          Button {
            text: "Installeren"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.installSpotdl()
          }
          Button {
            text: "Opnieuw controleren"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.checkSpotdl()
          }
        }
      }

      // --- Server login ------------------------------------------------------
      Column {
        visible: root.serverProblem || root.loginVisible
        width: parent.width
        spacing: Style.spacing.md

        PanelSectionHeader {
          text: root.loginVisible ? "INLOGGEN OP SERVER" : "SERVER"
          foreground: root.bar.foreground
        }

        Text {
          textFormat: Text.PlainText
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.Wrap
          width: parent.width
          text: root.serverInfo.host + " / " + root.serverInfo.share
          color: Qt.darker(root.bar.foreground, 1.3)
        }

        Text {
          textFormat: Text.PlainText
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
          wrapMode: Text.Wrap
          width: parent.width
          visible: text !== ""
          text: root.serverState === "checking" ? "Verbinden…"
            : root.serverState === "unreachable"
              ? "Server is niet bereikbaar. Zit je op het juiste netwerk, of moet je VPN aan?"
            : root.serverMessage
          color: root.serverState === "checking" ? Qt.darker(root.bar.foreground, 1.5) : root.bar.urgent
        }

        TextField {
          id: userField
          visible: root.loginVisible
          width: parent.width
          placeholderText: "Gebruikersnaam"
          text: root.smbUser || root.serverInfo.user || Quickshell.env("USER") || ""
          onAccepted: passwordField.forceActiveFocus()
          KeyNavigation.tab: passwordField
        }

        TextField {
          id: passwordField
          visible: root.loginVisible
          width: parent.width
          password: true
          placeholderText: "Wachtwoord"
          onAccepted: root.login()
          KeyNavigation.backtab: userField
        }

        Toggle {
          visible: root.loginVisible
          width: parent.width
          label: "Wachtwoord onthouden"
          titleSize: Style.font.bodySmall
          foreground: root.bar.foreground
          checked: root.rememberPassword
          onClicked: root.rememberPassword = !root.rememberPassword
        }

        Row {
          spacing: Style.spacing.controlGap

          Button {
            visible: root.loginVisible
            text: "Inloggen"
            foreground: root.bar.foreground
            bordered: true
            enabled: root.serverState !== "checking"
            onClicked: root.login()
          }
          Button {
            visible: !root.loginVisible
            text: "Opnieuw verbinden"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.checkServer()
          }
          Button {
            visible: !root.loginVisible
            text: "Inloggen…"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.loginOpen = true
          }
          Button {
            visible: root.loginOpen
            text: "Annuleren"
            foreground: root.bar.foreground
            bordered: true
            onClicked: {
              root.loginOpen = false
              root.checkServer()
            }
          }
        }

        PanelSeparator { foreground: root.bar.foreground }
      }

      // --- Main view -----------------------------------------------------------
      Column {
        visible: !root.settingsOpen && !(root.spotdlChecked && root.spotdlMissing)
        width: parent.width
        spacing: Style.spacing.lg

        Row {
          width: parent.width
          spacing: Style.spacing.controlGap

          TextField {
            id: urlField
            width: parent.width - downloadButton.implicitWidth - Style.spacing.controlGap
            placeholderText: "Plak een Spotify-, YouTube- of SoundCloud-link…"
            onAccepted: {
              root.addUrl(urlField.text)
              urlField.text = ""
            }
          }

          Button {
            id: downloadButton
            text: "Downloaden"
            foreground: root.bar.foreground
            bordered: true
            onClicked: {
              root.addUrl(urlField.text)
              urlField.text = ""
            }
          }
        }

        PanelSeparator { foreground: root.bar.foreground; visible: root.jobs.length > 0 }

        PanelSectionHeader {
          visible: root.jobs.length > 0
          text: "DOWNLOADS"
          foreground: root.bar.foreground
        }

        Text {
          textFormat: Text.PlainText
          visible: root.jobs.length === 0
          text: "Nog geen downloads."
          color: Qt.darker(root.bar.foreground, 1.5)
          font.family: root.bar.fontFamily
          font.pixelSize: Style.font.bodySmall
        }

        Column {
          width: parent.width
          spacing: Style.spacing.sm

          Repeater {
            model: root.jobs

            Row {
              id: jobRow
              required property var modelData
              width: parent.width
              spacing: Style.spacing.controlGap

              Text {
                textFormat: Text.PlainText
                width: Style.space(16)
                text: jobRow.modelData.status === "done" ? "✓"
                  : jobRow.modelData.status === "error" ? "✕"
                  : jobRow.modelData.status === "downloading" ? "↓"
                  : "•"
                color: jobRow.modelData.status === "done" ? root.bar.foreground
                  : jobRow.modelData.status === "error" ? root.bar.urgent
                  : jobRow.modelData.status === "downloading" ? Color.accent
                  : Qt.darker(root.bar.foreground, 1.6)
                font.family: root.bar.fontFamily
                font.pixelSize: Style.font.body
                horizontalAlignment: Text.AlignHCenter
                anchors.verticalCenter: parent.verticalCenter
              }

              Column {
                width: parent.width - Style.space(16) - removeButton.implicitWidth - Style.spacing.controlGap * 2
                  - (retryButton.visible ? retryButton.implicitWidth + Style.spacing.controlGap : 0)
                spacing: Style.spacing.xxs
                anchors.verticalCenter: parent.verticalCenter

                Text {
                  textFormat: Text.PlainText
                  text: jobRow.modelData.title
                  color: root.bar.foreground
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.bodySmall
                  elide: Text.ElideRight
                  width: parent.width
                }

                Text {
                  textFormat: Text.PlainText
                  text: jobRow.modelData.message
                  color: Qt.darker(root.bar.foreground, 1.5)
                  font.family: root.bar.fontFamily
                  font.pixelSize: Style.font.caption
                  elide: Text.ElideRight
                  width: parent.width
                }

                Rectangle {
                  visible: jobRow.modelData.status !== "queued"
                  width: parent.width
                  height: Style.space(4)
                  radius: height / 2
                  color: Qt.darker(root.bar.foreground, 2.2)

                  Rectangle {
                    height: parent.height
                    radius: parent.radius
                    color: jobRow.modelData.status === "error" ? root.bar.urgent : Color.accent
                    width: parent.width * (Math.max(0, Math.min(100, jobRow.modelData.progress || 0)) / 100)

                    Behavior on width {
                      NumberAnimation { duration: 220; easing.type: Easing.OutCubic }
                    }
                  }
                }
              }

              Button {
                id: retryButton
                visible: jobRow.modelData.status === "error"
                iconText: "󰑐"
                tooltipText: "Opnieuw proberen"
                foreground: Qt.darker(root.bar.foreground, 1.3)
                onClicked: root.retryJob(jobRow.modelData.id)
              }

              Button {
                id: removeButton
                iconText: "✕"
                tooltipText: jobRow.modelData.status === "downloading" || jobRow.modelData.status === "queued"
                  ? "Annuleren" : "Verwijderen"
                foreground: Qt.darker(root.bar.foreground, 1.3)
                onClicked: root.cancelJob(jobRow.modelData.id)
              }
            }
          }
        }

        PanelSeparator { foreground: root.bar.foreground }

        Row {
          width: parent.width
          spacing: Style.spacing.controlGap

          Text {
            textFormat: Text.PlainText
            width: parent.width - openFolderButton.implicitWidth - Style.spacing.controlGap
            text: root.downloadingCount + " bezig · " + root.queuedCount + " in wachtrij"
              + (root.serverState === "connected" ? " · server verbonden" : "")
            elide: Text.ElideRight
            color: Qt.darker(root.bar.foreground, 1.4)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            anchors.verticalCenter: parent.verticalCenter
          }

          Button {
            id: openFolderButton
            text: "Open map"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.openDownloadFolder()
          }
        }
      }

      // --- Settings view ---------------------------------------------------
      Column {
        visible: root.settingsOpen
        width: parent.width
        spacing: Style.spacing.lg

        PanelSectionHeader { text: "INSTELLINGEN"; foreground: root.bar.foreground }

        Column {
          width: parent.width
          spacing: Style.spacing.xs

          Text {
            textFormat: Text.PlainText
            text: "Downloadmap"
            color: Qt.darker(root.bar.foreground, 1.3)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
          }

          Row {
            width: parent.width
            spacing: Style.spacing.controlGap

            TextField {
              id: dirField
              width: parent.width - browseButton.implicitWidth - Style.spacing.controlGap
              text: root.downloadDirRaw
              onAccepted: root.saveSetting("downloadDir", dirField.text)
              onEditingFinished: root.saveSetting("downloadDir", dirField.text)
            }

            Button {
              id: browseButton
              text: "Bladeren…"
              foreground: root.bar.foreground
              bordered: true
              onClicked: {
                folderPickProc.command = ["bash", "-lc",
                  "zenity --file-selection --directory --title=" + Model.shq("Kies downloadmap") +
                  " --filename=" + Model.shq(root.resolvedDir + "/")]
                folderPickProc.running = true
              }
            }
          }
        }

        Row {
          visible: root.serverUri !== ""
          width: parent.width
          spacing: Style.spacing.controlGap

          Text {
            textFormat: Text.PlainText
            width: parent.width - accountButton.implicitWidth - Style.spacing.controlGap
            text: root.serverState === "connected"
              ? "Server verbonden" + (root.serverAccount !== "" ? " als " + root.serverAccount : "")
              : root.serverState === "checking" ? "Verbinden met server…" : "Server niet verbonden"
            color: Qt.darker(root.bar.foreground, 1.3)
            font.family: root.bar.fontFamily
            font.pixelSize: Style.font.caption
            elide: Text.ElideRight
            anchors.verticalCenter: parent.verticalCenter
          }

          Button {
            id: accountButton
            text: root.serverState === "connected" ? "Ander account…" : "Inloggen…"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.loginOpen = true
          }
        }

        Dropdown {
          width: parent.width
          label: "Max. gelijktijdige downloads"
          value: String(root.maxConcurrent)
          options: root.concurrencyOptions
          onChanged: function(v) { root.saveSetting("maxConcurrent", parseInt(v, 10)) }
        }

        Row {
          width: parent.width
          spacing: Style.spacing.controlGap

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "Spotify: formaat"
            value: root.audioFormat
            options: root.formatOptions
            onChanged: function(v) { root.saveSetting("audioFormat", v) }
          }

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "Spotify: kwaliteit"
            value: root.bitrate
            options: root.bitrateOptions
            onChanged: function(v) { root.saveSetting("bitrate", v) }
          }
        }

        Row {
          width: parent.width
          spacing: Style.spacing.controlGap

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "YouTube: opslaan als"
            value: root.youtubeMode
            options: root.youtubeModeOptions
            onChanged: function(v) { root.saveSetting("youtubeMode", v) }
          }

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "YouTube: audioformaat"
            value: root.youtubeFormat
            options: root.formatOptions
            onChanged: function(v) { root.saveSetting("youtubeFormat", v) }
          }
        }

        Row {
          width: parent.width
          spacing: Style.spacing.controlGap

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "SoundCloud: formaat"
            value: root.soundcloudFormat
            options: root.formatOptions
            onChanged: function(v) { root.saveSetting("soundcloudFormat", v) }
          }

          Dropdown {
            width: (parent.width - Style.spacing.controlGap) / 2
            label: "SoundCloud: lange sets"
            value: root.soundcloudLongFormat
            options: root.formatOptions
            onChanged: function(v) { root.saveSetting("soundcloudLongFormat", v) }
          }
        }

        Dropdown {
          width: parent.width
          label: "SoundCloud: lange set vanaf (minuten)"
          value: String(root.soundcloudLongMinutes)
          options: root.longMinutesOptions
          onChanged: function(v) { root.saveSetting("soundcloudLongMinutes", parseInt(v, 10)) }
        }

        Row {
          spacing: Style.spacing.controlGap
          Button {
            text: "Open map"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.openDownloadFolder()
          }
          Button {
            text: "spotDL bijwerken"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.updateTools()
          }
          Button {
            text: "Terug"
            foreground: root.bar.foreground
            bordered: true
            onClicked: root.settingsOpen = false
          }
        }
      }
    }
  }

  Process {
    id: folderPickProc
    stdout: StdioCollector {
      id: folderPickStdout
      waitForEnd: true
      onStreamFinished: {
        var chosen = String(text || "").trim()
        if (chosen !== "") {
          dirField.text = chosen
          root.saveSetting("downloadDir", chosen)
        }
      }
    }
  }
}
