import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons

// hearth-wallpaper-sync — keep the Obsidian Hearth background in sync with the
// current Omarchy wallpaper. Nothing is copied into the vault.
Item {
  id: root

  // Injected by omarchy-shell for third-party service plugins. This service
  // uses none of them, but declaring them keeps the loader's contract explicit.
  property var shell: null
  property var manifest: null
  property var pluginRegistry: null

  // The id comes from the injected manifest so it lives in exactly one place
  // (manifest.json) and the ShellIpc target can never drift from it.
  readonly property string pluginId: root.manifest && root.manifest.id ? String(root.manifest.id) : ""

  readonly property string home: Quickshell.env("HOME")
  readonly property string xdgStateHome: {
    var s = Quickshell.env("XDG_STATE_HOME")
    return s ? s : root.home + "/.local/state"
  }
  readonly property string xdgConfigHome: {
    var s = Quickshell.env("XDG_CONFIG_HOME")
    return s ? s : root.home + "/.config"
  }

  readonly property string backgroundLink: xdgStateHome + "/omarchy/current/background"
  readonly property string backgroundDir: xdgStateHome + "/omarchy/current"
  readonly property string obsidianConfig: xdgConfigHome + "/obsidian/obsidian.json"
  readonly property string stateDir: xdgStateHome + "/omarchy/hearth-wallpaper-sync"
  readonly property string backupsDir: stateDir + "/backups"

  // 1 MiB guard; Hearth's data.json is a few KiB in practice.
  readonly property int maxFileBytes: 1048576

  // Sync state, surfaced by status() over IPC.
  property bool busy: false
  property bool pending: false
  property bool pendingForce: false
  property bool force: false
  property bool mkdirDone: false
  property string wallpaper: ""
  property string lastWallpaper: ""
  property string lastKind: ""
  property string lastError: ""
  property string lastRunAt: ""
  property var lastVaults: []
  property var lastSyncedVaults: []
  property var backedUp: ({})

  // Asynchronous sync pipeline state.
  property var vaultQueue: []
  property int vaultIndex: 0
  property string vaultKind: ""
  property string vaultUrl: ""
  property string currentVault: ""
  property string pendingRaw: ""
  property var pendingUpdated: null
  property var pendingSynced: []
  property string phase: ""
  property int attempts: 0

  // Process stdout, captured on stream finish and read on process exit (the
  // tailscale service's pattern, which is robust to the two signal orderings).
  property string _resolveOutput: ""
  property string _mimeOutput: ""
  property string _statOutput: ""
  property string _statError: ""
  property string _readOutput: ""
  property int _readBytes: 0
  property string statStage: ""
  property string readPath: ""

  function nowIso() {
    return new Date().toISOString()
  }

  // ------------------------------------------------------------- triggers

  // Full re-sync: resolve, classify and write even when the wallpaper is
  // unchanged. Used on startup and from the IPC resync().
  function resync() {
    enqueue(true)
  }

  // Cheap safety-net poll: skip everything when the canonical path has not
  // changed since the last run, so no `file` process is spawned per tick.
  function poll() {
    enqueue(false)
  }

  function enqueue(force) {
    if (busy) {
      pending = true
      if (force) pendingForce = true
      return
    }
    busy = true
    runResolve(force)
  }

  function dequeue() {
    busy = false
    if (pending) {
      pending = false
      const f = pendingForce
      pendingForce = false
      enqueue(f)
    }
  }

  function runResolve(force) {
    root.force = force
    resolveProc.command = ["readlink", "-f", backgroundLink]
    resolveProc.running = true
  }

  function runMime(path) {
    mimeProc.command = ["file", "-b", "--mime-type", path]
    mimeProc.running = true
  }

  // -------------------------------------------------------------- vaults

  // `.vaults` is an object keyed by vault id in current Obsidian configs, but
  // older ones shipped it as an array; accept both.
  function vaultPaths(obsidian) {
    var paths = []
    var vaults = obsidian && obsidian.vaults ? obsidian.vaults : null
    if (!vaults) return paths
    if (Array.isArray(vaults)) {
      for (let i = 0; i < vaults.length; i++) {
        const v = vaults[i]
        if (v && typeof v.path === "string" && v.path) paths.push(v.path)
      }
    } else {
      for (const key in vaults) {
        const vv = vaults[key]
        if (vv && typeof vv.path === "string" && vv.path) paths.push(vv.path)
      }
    }
    return paths
  }

  // encodeURI leaves # and ? alone, which break a file:// URL; encode them
  // explicitly. % is already escaped to %25 by encodeURI, so the replacements
  // below are not re-encoded.
  function fileUrl(path) {
    var encoded = encodeURI(path).replace(/#/g, "%23").replace(/\?/g, "%3F")
    return "file://" + encoded
  }

  // A short deterministic hash of the full path keeps backup filenames unique
  // when two vault paths collapse to the same readable name after the filter
  // below (e.g. "my vault" vs "my_vault"). djb2 is enough: it only has to
  // separate a handful of paths, and the readable prefix disambiguates most.
  function hashPath(path) {
    var s = String(path)
    var h = 5381
    for (let i = 0; i < s.length; i++) {
      h = ((h * 33) + s.charCodeAt(i)) >>> 0
    }
    return ("00000000" + h.toString(16)).slice(-8)
  }

  function backupName(vault) {
    var base = String(vault).replace(/[^A-Za-z0-9._-]/g, "_").replace(/^_+/, "")
    return base + "-" + hashPath(vault)
  }

  function backupPathFor(vault) {
    return backupsDir + "/" + backupName(vault) + ".data.json"
  }

  // -------------------------------------------------------- bounded reads

  // A bounded read in two steps: `stat` proves the path is a regular file of a
  // sane size, then `head -c` reads at most maxFileBytes+1 bytes. The byte
  // limit is enforced on the read itself, so a file that grows or is swapped
  // after `stat` still cannot pull more than the limit into the shell. `stage`
  // names the read so the result handlers can route.
  function gateRead(path, stage) {
    statStage = stage
    readPath = path
    _statOutput = ""
    _statError = ""
    _readOutput = ""
    _readBytes = 0
    statProc.command = ["env", "LC_ALL=C", "stat", "-Lc", "%s %f", path]
    statProc.running = true
  }

  function startBoundedRead() {
    readProc.command = ["head", "-c", String(maxFileBytes + 1), readPath]
    readProc.running = true
  }

  // True only when the path is provably absent (stat reported ENOENT). Any
  // other lookup or parsing failure is ambiguous, so callers must not
  // overwrite a backup that may still exist.
  function statAbsent() {
    return /No such file or directory/.test(_statError || statErr.text)
  }

  function handleStatMissing() {
    if (statStage === "backup-check") {
      if (statAbsent()) {
        backupFile.setText(root.pendingRaw)  // provably absent → safe to create
      } else {
        root.lastError = "cannot check backup " + readPath
        console.warn("hearth-wallpaper-sync: " + root.lastError + "; skipped " + root.currentVault)
        root.nextVault()
      }
      return
    }
    if (statStage === "backup-verify") {
      root.lastError = "backup did not land for " + root.currentVault
      console.warn("hearth-wallpaper-sync: " + root.lastError)
      root.nextVault()
      return
    }
    if (statStage === "data-read") {
      root.nextVault()  // vault without Hearth → skip quietly
      return
    }
    console.warn("hearth-wallpaper-sync: cannot read " + readPath)
    if (statStage === "obsidian") root.finishSync()
    else root.nextVault()
  }

  function handleStatReject(reason) {
    console.warn("hearth-wallpaper-sync: " + readPath + " " + reason + "; skipped")
    if (statStage === "backup-check") root.lastError = "backup " + reason + ": " + readPath
    if (statStage === "obsidian") root.finishSync()
    else root.nextVault()
  }

  function handleContent(content) {
    if (statStage === "obsidian") processObsidian(content)
    else if (statStage === "data-read") processDataRead(content)
    else if (statStage === "data-recheck") processDataRecheck(content)
    else if (statStage === "backup-check") processBackupCheck(content)
    else if (statStage === "backup-verify") processBackupVerify(content)
  }

  // ------------------------------------------------------------ sync flow

  function beginSync(kind) {
    vaultKind = kind
    vaultUrl = fileUrl(wallpaper)
    pendingSynced = []
    gateRead(obsidianConfig, "obsidian")
  }

  function finishSync() {
    lastSyncedVaults = pendingSynced
    dequeue()
  }

  function nextVault() {
    if (vaultIndex >= vaultQueue.length) {
      finishSync()
      return
    }
    currentVault = vaultQueue[vaultIndex]
    vaultIndex++
    phase = "read"
    attempts = 0
    dataFile.path = currentVault + "/.obsidian/plugins/hearth/data.json"
    gateRead(dataFile.path, "data-read")
  }

  function processObsidian(content) {
    if (!content.trim()) {
      console.warn("hearth-wallpaper-sync: no Obsidian config at " + obsidianConfig + "; nothing to sync")
      finishSync()
      return
    }
    var obsidian
    try {
      obsidian = JSON.parse(content)
    } catch (error) {
      console.warn("hearth-wallpaper-sync: cannot parse " + obsidianConfig + ": "
        + (error && error.message ? error.message : error))
      finishSync()
      return
    }
    var vaults = vaultPaths(obsidian)
    if (vaults.length === 0) {
      console.warn("hearth-wallpaper-sync: no Obsidian vaults found")
      finishSync()
      return
    }
    lastVaults = vaults
    vaultQueue = vaults
    vaultIndex = 0
    nextVault()
  }

  function processDataRead(content) {
    if (!content.trim()) {
      nextVault()  // missing or empty → skip quietly
      return
    }
    var obj
    try {
      obj = JSON.parse(content)
    } catch (error) {
      console.warn("hearth-wallpaper-sync: cannot parse " + readPath + ": "
        + (error && error.message ? error.message : error))
      nextVault()
      return
    }
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) {
      console.warn("hearth-wallpaper-sync: unexpected shape in " + readPath)
      nextVault()
      return
    }
    var updated = updateData(obj, vaultKind, vaultUrl)
    if (!updated) {
      nextVault()  // already in sync
      return
    }
    pendingRaw = content
    pendingUpdated = updated
    ensureBackup()
  }

  function processDataRecheck(content) {
    if (content === pendingRaw) {
      phase = "commit"
      dataFile.setText(JSON.stringify(pendingUpdated, null, 2) + "\n")
      return
    }
    if (attempts >= 3) {
      console.warn("hearth-wallpaper-sync: " + readPath + " kept changing; skipped")
      nextVault()
      return
    }
    attempts++
    var obj
    try {
      obj = JSON.parse(content)
    } catch (error) {
      console.warn("hearth-wallpaper-sync: cannot re-parse " + readPath + ": "
        + (error && error.message ? error.message : error))
      nextVault()
      return
    }
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) {
      console.warn("hearth-wallpaper-sync: unexpected shape in " + readPath)
      nextVault()
      return
    }
    var updated = updateData(obj, vaultKind, vaultUrl)
    if (!updated) {
      nextVault()  // Hearth already wrote our target; nothing more to do
      return
    }
    pendingRaw = content
    pendingUpdated = updated
    gateRead(dataFile.path, "data-recheck")
  }

  function processBackupCheck(content) {
    if (content.trim()) {
      backedUp[backupFile.path] = true
      continueAfterBackup()
    } else {
      backupFile.setText(root.pendingRaw)
    }
  }

  function processBackupVerify(content) {
    if (content.trim()) {
      backedUp[backupFile.path] = true
      console.log("hearth-wallpaper-sync: backed up " + root.currentVault + " -> " + backupFile.path)
      continueAfterBackup()
    } else {
      root.lastError = "backup did not land for " + root.currentVault
      console.warn("hearth-wallpaper-sync: " + root.lastError)
      nextVault()
    }
  }

  function ensureBackup() {
    var path = backupPathFor(currentVault)
    if (backedUp[path]) {
      continueAfterBackup()
      return
    }
    if (!mkdirDone) {
      lastError = "backup folder not ready"
      console.warn("hearth-wallpaper-sync: " + lastError + "; skipped " + currentVault)
      nextVault()
      return
    }
    backupFile.path = path
    gateRead(path, "backup-check")
  }

  function continueAfterBackup() {
    phase = "recheck"
    gateRead(dataFile.path, "data-recheck")
  }

  // Mutate the parsed object in place; return it only when something changed.
  function updateData(obj, kind, url) {
    var changed = false
    if (obj.backgroundKind !== kind) { obj.backgroundKind = kind; changed = true }
    if (obj.backgroundValue !== url) { obj.backgroundValue = url; changed = true }
    if (Array.isArray(obj.dashboards)) {
      for (let i = 0; i < obj.dashboards.length; i++) {
        const board = obj.dashboards[i]
        if (!board || typeof board !== "object") continue
        const bg = board.background
        if (bg && typeof bg === "object" && (bg.kind === "image" || bg.kind === "video")) {
          if (bg.kind !== kind) { bg.kind = kind; changed = true }
          if (bg.value !== url) { bg.value = url; changed = true }
        }
      }
    }
    return changed ? obj : null
  }

  // ------------------------------------------------------------- processes

  Process {
    id: resolveProc
    stdout: StdioCollector {
      id: resolveOut
      waitForEnd: true
      onStreamFinished: root._resolveOutput = text
    }
    onExited: function(exitCode) {
      var target = String(resolveOut.text || root._resolveOutput || "").trim()
      if (exitCode !== 0 || !target) {
        root.lastError = "cannot resolve the Omarchy background symlink"
        root.lastRunAt = root.nowIso()
        console.warn("hearth-wallpaper-sync: " + root.lastError)
        root.dequeue()
        return
      }
      root.wallpaper = target
      if (!root.force && target === root.lastWallpaper) {
        root.dequeue()
        return
      }
      root.force = false
      root.runMime(target)
    }
  }

  Process {
    id: mimeProc
    stdout: StdioCollector {
      id: mimeOut
      waitForEnd: true
      onStreamFinished: root._mimeOutput = text
    }
    onExited: function(exitCode) {
      var mime = String(mimeOut.text || root._mimeOutput || "").trim()
      var kind = ""
      if (exitCode === 0) {
        if (mime.indexOf("image/") === 0) kind = "image"
        else if (mime.indexOf("video/") === 0) kind = "video"
      }

      // Remember the resolved path either way so a poll does not re-run `file`
      // every tick while a non-image wallpaper is active.
      root.lastWallpaper = root.wallpaper
      root.lastRunAt = root.nowIso()

      if (!kind) {
        root.lastKind = ""
        root.lastError = "wallpaper is neither an image nor a video: " + root.wallpaper
        root.lastSyncedVaults = []
        console.warn("hearth-wallpaper-sync: " + root.lastError)
        root.dequeue()
        return
      }

      root.lastKind = kind
      root.lastError = ""
      root.beginSync(kind)
    }
  }

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.backupsDir]
    onExited: function(exitCode) {
      if (exitCode === 0) {
        root.mkdirDone = true
      } else {
        root.lastError = "cannot create the backup folder " + root.backupsDir
        console.warn("hearth-wallpaper-sync: " + root.lastError)
      }
      root.resync()
    }
  }

  // Metadata gate for every read. `stat` reads only the inode (never the
  // contents). LC_ALL=C keeps the stderr message (used to detect "absent")
  // locale-independent; %f prints the mode in hex, which is already
  // locale-independent.
  Process {
    id: statProc
    stdout: StdioCollector {
      id: statOut
      waitForEnd: true
      onStreamFinished: root._statOutput = text
    }
    stderr: StdioCollector {
      id: statErr
      waitForEnd: true
      onStreamFinished: root._statError = text
    }
    onExited: function(exitCode) {
      var out = String(statOut.text || root._statOutput || "").trim()
      // S_IFMT & S_IFREG selects regular files.
      var m = /^([0-9]+) ([0-9a-fA-F]+)$/.exec(out)
      if (exitCode !== 0 || !m) {
        root.handleStatMissing()
        return
      }
      var size = parseInt(m[1], 10)
      var mode = parseInt(m[2], 16)
      if ((mode & 0xF000) !== 0x8000) {
        root.handleStatReject("is not a regular file")
        return
      }
      if (size > root.maxFileBytes) {
        root.handleStatReject("is too large (" + size + " bytes)")
        return
      }
      root.startBoundedRead()
    }
  }

  // The bounded content read: `head -c` reads at most maxFileBytes+1 bytes, so
  // the byte limit is enforced on the read itself, not just by the stat check.
  Process {
    id: readProc
    stdout: StdioCollector {
      id: readOut
      waitForEnd: true
      onStreamFinished: {
        root._readOutput = text
        root._readBytes = data && data.byteLength ? data.byteLength : 0
      }
    }
    onExited: function(exitCode) {
      var content = String(readOut.text || root._readOutput || "")
      var bytes = readOut.data && readOut.data.byteLength ? readOut.data.byteLength : root._readBytes
      if (exitCode !== 0) {
        root.handleStatMissing()
        return
      }
      // head -c returns maxFileBytes+1 bytes only when the file is larger; a
      // file that grew after stat is rejected here rather than loaded fully.
      if (bytes > root.maxFileBytes) {
        root.handleStatReject("is too large")
        return
      }
      root.handleContent(content)
    }
  }

  // ------------------------------------------------------------- file views

  // Write-only: the reads above go through the bounded head -c read, so these
  // FileViews only ever write (atomically) and report save completion.
  FileView {
    id: dataFile
    preload: false
    atomicWrites: true
    printErrors: false
    onSaved: Qt.callLater(function() {
      console.log("hearth-wallpaper-sync: synced " + root.currentVault + " -> " + root.vaultUrl + " (" + root.vaultKind + ")")
      if (root.pendingSynced.indexOf(root.currentVault) === -1) root.pendingSynced.push(root.currentVault)
      root.nextVault()
    })
    onSaveFailed: function(error) {
      console.warn("hearth-wallpaper-sync: cannot write " + dataFile.path + ": " + error)
      Qt.callLater(function() { root.nextVault() })
    }
  }

  FileView {
    id: backupFile
    preload: false
    atomicWrites: true
    printErrors: false
    onSaved: Qt.callLater(function() {
      root.phase = "backup-verify"
      root.gateRead(backupFile.path, "backup-verify")
    })
    onSaveFailed: function(error) {
      root.lastError = "backup failed for " + root.currentVault
      console.warn("hearth-wallpaper-sync: " + root.lastError)
      root.nextVault()
    }
  }

  // Watch the directory that holds the background symlink: `ln -nsf` unlinks
  // and recreates the symlink, which reads as a change to the directory. The
  // directory holds other files too, so a change triggers a cheap poll rather
  // than a forced sync — only a different canonical path proceeds past the
  // readlink short-circuit (the old inotifywait `--include 'background$'`).
  FileView {
    id: backgroundDirWatcher
    path: root.backgroundDir
    watchChanges: true
    printErrors: false
    onFileChanged: backgroundChangeDebounce.restart()
  }

  // --------------------------------------------------------------- timers

  Timer {
    id: backgroundChangeDebounce
    interval: 500
    repeat: false
    onTriggered: root.poll()
  }

  Timer {
    id: safetyNet
    interval: 5000
    running: root.mkdirDone
    repeat: true
    onTriggered: root.poll()
  }

  // ------------------------------------------------------------- lifecycle

  Component.onCompleted: {
    mkdirProc.running = true
  }

  // ------------------------------------------------------------------ ipc

  ShellIpc {
    target: root.pluginId

    function resync(): string {
      root.resync()
      return "resyncing"
    }

    function status(): string {
      return JSON.stringify({
        plugin: root.pluginId,
        busy: root.busy,
        lastRunAt: root.lastRunAt,
        lastKind: root.lastKind,
        lastWallpaper: root.lastWallpaper,
        lastError: root.lastError,
        lastVaults: root.lastVaults,
        lastSyncedVaults: root.lastSyncedVaults,
        backgroundLink: root.backgroundLink,
        obsidianConfig: root.obsidianConfig,
        backupsDir: root.backupsDir
      })
    }
  }
}
