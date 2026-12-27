import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import "Promoter.js" as Promoter

// Key Promoter for Omarchy.
//
// Notices when something that has a keybinding is started some other way, and
// shows the shortcut in a small themed toast. Each kind of start has to show it
// came from the shell, not from the keybinding itself:
//   - apps from the menu, the dock or the app grid: all of them go through
//     `uwsm-app -- gtk-launch -- <id>.desktop`, and keybindings never do.
//     bin/launches reports the id the moment that happens, so this needs no
//     window: an app that only gets focused, or is slow to open, counts too.
//   - terminal apps, and menu entries that run a launcher script: not started
//     by gtk-launch, so their window is traced to its process, which has to be
//     new and carry the QS_* variables omarchy-launch-shell sets and
//     Hyprland's environment never has.
//   - omarchy-* scripts (screenshot, lock): the same variables, looked for in
//     the process table for a short window after the menu closes.
//   - layers (emojis, clipboard): no trace survives, so these rely on that
//     time window alone.
//
// Bindings are read from this machine, not from Omarchy's defaults, via
// bin/keybinds, which reuses the resolver behind SUPER + K.
Item {
  id: service

  // Injected by omarchy-shell.
  property var shell: null
  property var manifest: null
  property string omarchyPath: Quickshell.env("OMARCHY_PATH")

  readonly property string home: Quickshell.env("HOME")
  readonly property string pluginId: manifest && manifest.id ? String(manifest.id) : "fkcodes.key-promoter"
  readonly property string pluginDir: String(Qt.resolvedUrl(".")).replace(/^file:\/\//, "").replace(/\/$/, "")
  readonly property string statePath: home + "/.local/state/omarchy/key-promoter.json"

  // Settings, inline on this plugin's entry in ~/.config/omarchy/shell.json:
  //   { "id": "fkcodes.key-promoter", "duration": 3500, "position": "bottom-right", "window": 3000, "showCount": true }
  // position: top-left | top-center | top-right | bottom-left | bottom-center | bottom-right
  property int duration: 3500
  property string position: "bottom-right"
  readonly property var positions: ["top-left", "top-center", "top-right", "bottom-left", "bottom-center", "bottom-right"]
  property int window: 3000
  property bool showCount: true

  property var binds: []
  property var defaults: ({})
  property var counts: ({})
  property double armedAt: 0
  property int psRuns: 0

  // Launch-origin evidence, see the header comment.
  // Where uwsm puts app scopes: .../user@UID.service/app.slice/app-graphical.slice
  readonly property string appSlice: {
    var m = /\/run\/user\/(\d+)/.exec(Quickshell.env("XDG_RUNTIME_DIR") || "")
    return m ? "/sys/fs/cgroup/user.slice/user-" + m[1] + ".slice/user@" + m[1] + ".service/app.slice/app-graphical.slice" : ""
  }
  // An environment variable only shell-started processes carry. Read off this
  // very process, so if omarchy-launch-shell stops setting it we notice and
  // fall back to the time window instead of never promoting a script again.
  readonly property string shellMarker: {
    var names = ["QS_NO_RELOAD_POPUP", "QS_DISABLE_FILE_WATCHER"]
    for (var i = 0; i < names.length; i++) if (Quickshell.env(names[i])) return names[i]
    return ""
  }
  property bool launchWatchOk: false
  property int launchWatchRetries: 0
  property double launcherAt: 0
  property string launcherId: ""
  // How long after a launch its window may still turn up (as in the dock).
  readonly property int launchTimeout: 10000
  property string promotedCombo: ""
  property double promotedAt: 0

  function applySettings(raw) {
    try {
      var cfg = JSON.parse(raw || "{}")
      var list = Array.isArray(cfg.plugins) ? cfg.plugins : []
      for (var i = 0; i < list.length; i++) {
        var e = list[i]
        if (!e || e.id !== service.pluginId) continue
        if (e.duration !== undefined) duration = Math.max(500, parseInt(e.duration, 10) || 3500)
        if (e.position !== undefined) {
          var pos = String(e.position)
          if (pos === "top" || pos === "bottom") pos += "-center"
          if (positions.indexOf(pos) !== -1) position = pos
        }
        if (e.window !== undefined) window = Math.max(500, parseInt(e.window, 10) || 3000)
        if (e.showCount !== undefined) showCount = e.showCount !== false
        return
      }
    } catch (err) {}
  }

  function loadBinds(raw) {
    try {
      var data = JSON.parse(raw || "{}")
      defaults = data.defaults || {}
      binds = Promoter.prepare(data)
    } catch (err) {
      console.warn("key-promoter: could not parse keybinds:", err)
    }
  }

  function loadCounts(raw) {
    try { counts = JSON.parse(raw || "{}") || {} } catch (err) { counts = {} }
  }

  function bump(combo) {
    var next = {}
    for (var k in counts) next[k] = counts[k]
    next[combo] = (next[combo] || 0) + 1
    counts = next
    stateFile.setText(JSON.stringify(counts, null, 2) + "\n")
    return next[combo]
  }

  function arm() {
    armedAt = Date.now()
    psRuns = 0
    psTimer.restart()
  }

  function armed() { return armedAt > 0 && Date.now() - armedAt <= window }

  function disarm() {
    armedAt = 0
    psTimer.stop()
  }

  // The shell started an app; "?" means its id could not be read in time.
  function launched(id) {
    launcherId = id === "?" ? "" : id
    launcherAt = Date.now()
    if (!launcherId) return
    var hit = Promoter.matchLaunch(binds, launcherId, DesktopEntries.byId(launcherId), defaults)
    if (hit) promote(hit)
  }

  // A window of an app with a keybinding opened. Was it the shell's doing?
  function windowOpened(address, entryId, bind) {
    // Already announced when it was launched.
    if (bind.combo === promotedCombo && Date.now() - promotedAt < launchTimeout) return
    // The app launched last, when its command alone matched no bind (a wrapper
    // script), or any window when the launched id could not be read.
    var justLaunched = launcherAt > 0 && Date.now() - launcherAt < launchTimeout
      && (!launcherId || launcherId === entryId)
    if (launchWatchOk ? justLaunched : armed()) {
      launcherAt = 0
      promote(bind)
    } else if (shellMarker && !originProc.running) {
      originProc.bind = bind
      originProc.address = address
      originProc.running = true
    }
  }

  function promote(bind) {
    disarm()
    promotedCombo = bind.combo
    promotedAt = Date.now()
    toast.show(bind.combo, bind.description, bump(bind.combo))
  }

  Component.onCompleted: {
    bindsProc.running = true
    if (appSlice) launchWatch.running = true
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = String(event.name)
      var data = String(event.data)
      if (name === "configreloaded") { bindsProc.running = true; return }
      if (name === "closelayer") { if (data === "omarchy-menu") service.arm(); return }
      if (name === "openwindow") {
        var parts = event.parse(4)
        var cls = parts.length > 2 ? parts[2] : ""
        var entry = cls ? DesktopEntries.heuristicLookup(cls) : null
        var hit = Promoter.matchWindow(service.binds, cls, entry)
        if (hit) service.windowOpened(parts[0], entry ? String(entry.id) : "", hit)
      } else if (name === "openlayer" && service.armed()) {
        // The menu reopened (submenu, launcher); wait for what it does next.
        if (data === "omarchy-menu") { service.disarm(); return }
        var layerHit = Promoter.matchLayer(service.binds, data)
        if (layerHit) service.promote(layerHit)
      }
    }
  }

  // Scripts with no window of their own show up only in the process table.
  Timer {
    id: psTimer
    interval: 350
    repeat: true
    onTriggered: {
      if (!service.armed() || service.psRuns >= 3) { psTimer.stop(); return }
      service.psRuns++
      psProc.running = true
    }
  }

  // Prints "<etimes> <shell|-> <args>" for processes younger than 4s, where
  // "shell" means the process environment carries the shell marker.
  Process {
    id: psProc
    command: ["bash", "-c", [
      "ps -eo etimes=,pid=,args= | while read -r et pid args; do",
      "  [ \"$et\" -le 3 ] || continue",
      "  tag=-",
      "  if [ -n \"$1\" ] && grep -qsz \"^$1=\" \"/proc/$pid/environ\"; then tag=shell; fi",
      "  printf '%s %s %s\\n' \"$et\" \"$tag\" \"$args\"",
      "done"
    ].join("\n"), "ps-scan", service.shellMarker]
    stdout: StdioCollector {
      onStreamFinished: {
        if (!service.armed()) return
        var hit = Promoter.matchProcesses(service.binds, text, 3, service.shellMarker !== "")
        if (hit) service.promote(hit)
      }
    }
  }

  // Exits 0 when the window belongs to a process that is new and was started by
  // the shell. New matters: every later window of a browser once started from
  // the dock belongs to that same process, keybinding or not.
  Process {
    id: originProc
    property var bind: null
    property string address: ""
    command: ["bash", "-c", [
      "pid=$(hyprctl clients -j | jq -r --arg a \"0x${1#0x}\" '.[] | select(.address == $a) | .pid')",
      "[[ $pid =~ ^[1-9][0-9]*$ ]] || exit 1",
      "(( $(ps -o etimes= -p \"$pid\") * 1000 <= $3 )) && grep -qsz \"^$2=\" \"/proc/$pid/environ\""
    ].join("\n"), "origin", originProc.address, service.shellMarker, String(service.launchTimeout)]
    onExited: function(exitCode) { if (exitCode === 0 && originProc.bind) service.promote(originProc.bind) }
  }

  // Desktop ids of apps the shell launches, one per line. pdeathsig, here and in
  // the script, so a shell that is killed or restarted leaves no watcher behind.
  Process {
    id: launchWatch
    command: ["setpriv", "--pdeathsig", "TERM", "bash", service.pluginDir + "/bin/launches", service.appSlice]
    onStarted: { service.launchWatchOk = true; service.launchWatchRetries = 0 }
    onExited: {
      service.launchWatchOk = false
      if (service.launchWatchRetries++ < 5) launchWatchRetry.restart()
      else console.warn("key-promoter: launch watcher gave up; falling back to the time window alone")
    }
    stdout: SplitParser {
      onRead: function(line) { if (line) service.launched(line) }
    }
    stderr: StdioCollector { onStreamFinished: if (text.length) console.warn("key-promoter launches:", text) }
  }

  Timer {
    id: launchWatchRetry
    interval: 5000
    onTriggered: launchWatch.running = true
  }

  Process {
    id: bindsProc
    command: ["bash", service.pluginDir + "/bin/keybinds"]
    stdout: StdioCollector { onStreamFinished: service.loadBinds(text) }
    stderr: StdioCollector { onStreamFinished: if (text.length) console.warn("key-promoter keybinds:", text) }
  }

  FileView {
    id: shellConfig
    path: service.home + "/.config/omarchy/shell.json"
    watchChanges: true
    printErrors: false
    onLoaded: service.applySettings(text())
    onFileChanged: reload()
  }

  FileView {
    id: stateFile
    path: service.statePath
    watchChanges: false
    atomicWrites: true
    printErrors: false
    onLoaded: service.loadCounts(text())
  }

  Toast {
    id: toast
    shell: service.shell
    duration: service.duration
    position: service.position
    showCount: service.showCount
  }

  IpcHandler {
    target: "key-promoter"
    function ping(): string { return "ok" }
    function reload(): string { bindsProc.running = true; return "ok" }
    function show(combo: string, description: string): string { toast.show(combo, description, 0); return "ok" }
    function hide(): string { toast.hide(); return "ok" }
    function stats(): string { return JSON.stringify(service.counts) }
    function state(): string {
      return JSON.stringify({
        armed: service.armed(),
        launchWatch: service.launchWatchOk,
        appSlice: service.appSlice,
        shellMarker: service.shellMarker,
        lastLaunch: service.launcherId,
        msSinceLauncher: service.launcherAt ? Date.now() - service.launcherAt : null
      })
    }
    function resolved(): string {
      var out = []
      for (var i = 0; i < service.binds.length; i++) {
        var b = service.binds[i]
        if (b.sig && b.sig.kind !== "menu") out.push({ combo: b.combo, description: b.description, sig: b.sig })
      }
      return JSON.stringify(out)
    }
  }
}
