import QtQuick
import Quickshell
import Quickshell.Io
import qs.Commons

// hearth-wallpaper-sync — keep the Obsidian Hearth plugin's background in sync
// with the current Omarchy wallpaper.
//
// A headless `service` plugin. It watches Omarchy's background symlink, resolves
// the wallpaper to its canonical path, classifies it as image or video, and
// points every Obsidian vault's Hearth plugin at it with a file:// URL. Nothing
// is copied into the vault and no symlink is created.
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

  // Process stdout, captured on stream finish and read on process exit (the
  // tailscale service's pattern, which is robust to the two signal orderings).
  property string _resolveOutput: ""
  property string _mimeOutput: ""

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

  function backupName(vault) {
    return String(vault).replace(/[^A-Za-z0-9._-]/g, "_").replace(/^_+/, "")
  }

  function backupPathFor(vault) {
    return backupsDir + "/" + backupName(vault) + ".data.json"
  }

  function syncVaults(kind) {
    var url = fileUrl(wallpaper)
    obsidianFile.reload()
    var rawConfig = obsidianFile.text()
    if (!rawConfig.trim()) {
      console.warn("hearth-wallpaper-sync: no Obsidian config at " + obsidianConfig + "; nothing to sync")
      return
    }
    var obsidian
    try {
      obsidian = JSON.parse(rawConfig)
    } catch (error) {
      console.warn("hearth-wallpaper-sync: cannot parse " + obsidianConfig + ": "
        + (error && error.message ? error.message : error))
      return
    }
    var vaults = vaultPaths(obsidian)
    if (vaults.length === 0) {
      console.warn("hearth-wallpaper-sync: no Obsidian vaults found")
      return
    }
    lastVaults = vaults
    var synced = []
    for (let i = 0; i < vaults.length; i++) {
      if (syncVault(vaults[i], kind, url)) synced.push(vaults[i])
    }
    lastSyncedVaults = synced
  }

  function syncVault(vault, kind, url) {
    var dataPath = vault + "/.obsidian/plugins/hearth/data.json"
    dataFile.path = dataPath
    // Reload before reading: FileView.text() otherwise returns the content
    // cached from the previous read, which would clobber a dashboard Hearth
    // wrote in the meantime.
    dataFile.reload()
    var raw = dataFile.text()
    if (!raw.trim()) return false  // missing or empty → skip quietly

    var obj
    try {
      obj = JSON.parse(raw)
    } catch (error) {
      console.warn("hearth-wallpaper-sync: cannot parse " + dataPath + ": "
        + (error && error.message ? error.message : error))
      return false
    }
    if (!obj || typeof obj !== "object" || Array.isArray(obj)) {
      console.warn("hearth-wallpaper-sync: unexpected shape in " + dataPath)
      return false
    }

    if (!updateData(obj, kind, url)) return false  // already in sync

    ensureBackup(vault, raw)
    dataFile.setText(JSON.stringify(obj, null, 2) + "\n")
    console.log("hearth-wallpaper-sync: synced " + vault + " -> " + url + " (" + kind + ")")
    return true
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

  function ensureBackup(vault, originalRaw) {
    if (!mkdirDone) return
    var path = backupPathFor(vault)
    if (backedUp[path]) return
    backupFile.path = path
    backupFile.reload()
    if (backupFile.text().trim()) {
      backedUp[path] = true
      return
    }
    backupFile.setText(originalRaw)
    backedUp[path] = true
    console.log("hearth-wallpaper-sync: backed up " + vault + " -> " + path)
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
      root.syncVaults(kind)
      root.dequeue()
    }
  }

  Process {
    id: mkdirProc
    command: ["mkdir", "-p", root.backupsDir]
    onExited: function() {
      root.mkdirDone = true
      root.resync()
    }
  }

  // ------------------------------------------------------------- file views

  FileView {
    id: obsidianFile
    path: root.obsidianConfig
    preload: false
    blockAllReads: true
    printErrors: false
  }

  FileView {
    id: dataFile
    preload: false
    blockAllReads: true
    atomicWrites: true
    printErrors: false
  }

  FileView {
    id: backupFile
    preload: false
    blockAllReads: true
    atomicWrites: true
    printErrors: false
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
