// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 mac-i3 contributors

import AppKit
import ApplicationServices
import I3Config
import I3Core

public struct ManagerOptions {
    /// Only manage apps matching one of these names / bundle ids (empty = all apps).
    public var only: [String] = []
    public var exclude: [String] = []
    public var configPath: String?
    public var verbose = false
    public init() {}
}

/// The daemon: mirrors OS windows into an `I3Core.Tree`, applies the computed layout through the
/// Accessibility API, and turns key chords / IPC messages into i3 commands.
public final class WindowManager {
    struct Win {
        let element: AXUIElement
        let pid: pid_t
    }

    let opts: ManagerOptions
    var tree: Tree
    var config = Config()
    var mode = "default"
    var bindingIndex: [String: [UInt32: KeyBinding]] = [:]

    var wins: [WindowID: Win] = [:]
    var applied: [WindowID: Rect] = [:]
    var retries: [WindowID: Int] = [:]
    var parked = Set<WindowID>()
    var observers: [pid_t: AXObserver] = [:]
    /// Where each removed window was, so it goes back there if it turns up again (see `recoverReturning`):
    /// a snapshot of the tree taken just before each batch of removals, and which batch each removed window
    /// belongs to. The saved layout on disk cannot serve here — it is rewritten right after the removal.
    var recoveryBatches: [Int: TreeSnapshot] = [:]
    var recovery: [WindowID: (batch: Int, at: Date)] = [:]
    var nextRecoveryBatch = 0
    /// Tracked windows currently in macOS's own fullscreen (in a Space of their own, so not listed with the
    /// app's other windows): they keep their place in the tree, and are left alone by the layout until they return.
    var nativeFullscreen = Set<WindowID>()
    /// Displays currently showing an app's macOS-fullscreen Space. Nothing on them is moved or raised meanwhile (doing
    /// so pulls the user out of the fullscreen Space), and their bars are hidden.
    var fullscreenOutputs = Set<String>()
    /// For `reparkStrayHidden`: when it last looked, and which hidden windows were in view then.
    var lastHiddenCheck = Date.distantPast
    var hiddenInView = Set<WindowID>()
    /// The screen can't be trusted to show windows: the system or its displays are asleep, or the screen is
    /// locked. Every app's window list can come back short then, so no window is removed until it is over.
    var systemAsleep = false, screensAsleep = false, screenLocked = false
    var quiet: Bool { systemAsleep || screensAsleep || screenLocked }

    var lastOSFocus: WindowID?
    /// The tree's focused window at the last layout pass; a change means we must move OS focus.
    var lastAppliedFocus: WindowID?
    var focusPushedAt = Date.distantPast
    /// Set when focus moved (by us or the user); the next layout re-raises the floating windows.
    var floatRaisePending = false
    /// Until then macOS may still be shuffling windows around after a display change, wake or unlock.
    var settleUntil = Date.distantPast
    var lastCoveredCheckRaise = Date.distantPast
    /// When the user last ran a command (key binding or `mac-i3 msg`).
    var lastCommandAt = Date.distantPast
    /// When a window was last seen closed.
    var lastCloseAt = Date.distantPast
    var reconcilePending = false
    /// Set when a rule moved a new window away from the focus, so OS focus must be restored, not adopted.
    var reclaimFocus = false
    var lastOutputs: [String] = []
    var mouseMonitor: Any?
    /// `start()` has run (windows are being managed). Guards against starting twice and against sweeping windows on quit.
    var started = false
    var permissionTimer: Timer?
    /// The workspace list in the menu bar.
    var bar: WorkspaceBarController?
    /// Set when a command (closing a window) will move focus a moment later: the cursor should follow then.
    var warpUntil = Date.distantPast
    var warpAway: WindowID?
    /// When a known window was first not listed (see `reconcile`); cleared once it is seen again.
    var missingSince: [WindowID: Date] = [:]
    /// When a known window's owning process was first observed missing from `NSWorkspace.runningApplications`;
    /// cleared the moment that process is seen alive again (see `reconcile`).
    var ownerMissingSince: [WindowID: Date] = [:]
    /// While `Date() < sleepGuardUntil`, no window is ever removed, regardless of what any AX call reports.
    /// Observed on real hardware: as the system begins to sleep, `AXUIElementCopyAttributeValue` returns
    /// `.invalidUIElement` for *every* window at once — the display/WindowServer connection tearing down, not
    /// the windows actually closing — which briefly makes every "is this really gone?" signal this file relies
    /// on lie at the same time. Nothing computed from AX can be trusted to tell that moment apart from a real
    /// closure, so this guard uses the one authoritative, non-AX source instead: the OS's own sleep/wake
    /// notifications (plus a large gap between reconcile ticks, in case a notification is ever missed).
    var sleepGuardUntil = Date.distantPast
    var lastReconcileAt = Date()
    var gesture: Gesture?
    /// Frame verification pauses while the mouse is in use, so it cannot undo a drag before it is read.
    var lastMouseActivity = Date.distantPast

    let keyTap = KeyTap()
    let ipc = IPCServer()
    var overlay: OverlayController?
    let myPid = getpid()

    public init(options: ManagerOptions) {
        opts = options
        tree = Tree(outputs: Displays.outputs())
        lastOutputs = describeOutputs(Displays.outputs())
        tree.setOutputLabels(Displays.labels(), primary: Displays.primaryName())
    }

    /// The CLI's `-v` (`opts.verbose`, fixed for the process) or the config's `verbose` (`config.verbose`,
    /// toggles live on `reload` -- the only way to turn this on for a packaged `.app`, which has no command line).
    func log(_ s: String) { if opts.verbose || config.verbose { FileHandle.standardError.write(Data(("[mac-i3] " + s + "\n").utf8)) } }

    // MARK: - Lifecycle

    /// Starts everything and runs the main loop forever.
    public func run() -> Never {
        AppInfo.redirectLogsIfBundled()
        if IPC.send("ping", timeout: 1) == "pong" {
            if AppInfo.isBundled {
                NSApplication.shared.setActivationPolicy(.accessory)
                AppInfo.alert("mac-i3 is already running", "Look for its icon in the menu bar.", buttons: ["OK"])
            } else {
                FileHandle.standardError.write(Data("mac-i3: already running.\n".utf8))
            }
            exit(1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        installSignalHandlers()
        if !AXIsProcessTrusted() {
            guard AppInfo.isBundled else {
                FileHandle.standardError.write(Data("mac-i3: Accessibility permission missing for the app that launched it (your terminal). Run `mac-i3 doctor`.\n".utf8))
                exit(1)
            }
            waitForPermissions()
        } else {
            start()
        }
        app.run()
        exit(0)
    }

    /// Running as an app without access yet: keep a warning glyph in the menu bar, explain once, register in the
    /// Privacy lists, and start by itself the moment Accessibility is granted. The watcher is started first and runs
    /// in every run-loop mode, so it notices the grant even while the explanation is still on screen.
    func waitForPermissions() {
        ensureBar().setNeedsPermission(true)
        AppInfo.note("Accessibility permission missing: waiting for it (Input Monitoring: \(AppInfo.inputMonitoringAllowed ? "allowed" : "not allowed"))")
        var alertOpen = false
        let watcher = Timer(timeInterval: 1, repeats: true) { [weak self] t in
            guard let self, AppInfo.accessibilityAllowed else { return }
            t.invalidate()
            self.permissionTimer = nil
            AppInfo.note("Accessibility permission granted")
            if alertOpen { NSApp.abortModal() }
            self.start()
        }
        RunLoop.main.add(watcher, forMode: .common)
        permissionTimer = watcher

        alertOpen = true
        let choice = AppInfo.alert(
            "mac-i3 needs two permissions",
            "macOS only lets an app move windows and see keyboard shortcuts after you allow it:\n\n"
            + "• Accessibility: to move, resize and focus windows\n"
            + "• Input Monitoring: to react to your key bindings\n\n"
            + "Click Continue, then turn on “mac-i3” in each list. It starts by itself as soon as access is granted.\n\n"
            + "If mac-i3 is already in a list (even switched on) from an earlier install, select it and click − to remove it, "
            + "then quit and reopen mac-i3. macOS ties the permission to the exact build.",
            buttons: ["Continue", "Quit"])
        alertOpen = false
        if choice == 1 { exit(0) }
        if choice == 0 && !started {
            AppInfo.requestPermissions()
            AppInfo.openSettings(AppInfo.accessibilityPane)
        }
    }

    /// Everything that needs the permissions: the tree, config, key tap, mouse monitor, timers.
    func start() {
        guard !started else { return }
        started = true
        let ov = OverlayController()
        ov.onTabClick = { [weak self] id in
            guard let self else { return }
            self.tree.focusWindow(id)
            self.applyLayout()
        }
        overlay = ov

        loadConfig()
        guard ipc.start() else { die("cannot open IPC socket at \(IPC.socketPath)") }
        ipc.handler = { [weak self] req in self?.handleIPC(req) ?? "error" }

        keyTap.handler = { [weak self] code, mods, down in self?.handleKey(code, mods, down) ?? false }
        if keyTap.start() {
            bar?.setNeedsPermission(false)
        } else if AppInfo.isBundled {
            AppInfo.note("key tap could not start yet (Accessibility \(AppInfo.accessibilityAllowed ? "allowed" : "not allowed"), Input Monitoring \(AppInfo.inputMonitoringAllowed ? "allowed" : "not allowed")); retrying")
            bar?.setNeedsPermission(true)
            var waited = 0
            var told = false
            let retry = Timer(timeInterval: 2, repeats: true) { [weak self] t in
                guard let self else { return }
                if self.keyTap.start() {
                    t.invalidate()
                    AppInfo.note("key bindings active")
                    self.bar?.setNeedsPermission(false)
                    return
                }
                waited += 2
                // macOS says Input Monitoring is allowed, yet the tap still cannot start: it applies the grant to a
                // freshly launched process, so relaunch once automatically (never in a loop).
                if waited >= 6, AppInfo.inputMonitoringAllowed {
                    if ProcessInfo.processInfo.environment["MAC_I3_RELAUNCHED"] == nil {
                        AppInfo.note("Input Monitoring is allowed but not applied to this process yet: relaunching once")
                        setenv("MAC_I3_RELAUNCHED", "1", 1)
                        self.perform(.restart)
                    } else if !told {
                        told = true
                        AppInfo.note("key tap still failing after a relaunch")
                        AppInfo.alert("Please quit and reopen mac-i3",
                                      "macOS has allowed Input Monitoring, but it only takes effect after mac-i3 is opened again. Choose Quit mac-i3 from its menu bar item and open it from Applications.",
                                      buttons: ["OK"])
                    }
                }
            }
            RunLoop.main.add(retry, forMode: .common)
        } else {
            FileHandle.standardError.write(Data("mac-i3: could not create key tap (Input Monitoring permission?). Key bindings disabled.\n".utf8))
        }

        installMouseMonitor()
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                  NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in self?.requestReconcile() }
        }
        nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.requestReconcile()   // into or out of a fullscreen Space: bars and hands-off state follow
        }
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            // Someone else brought an app forward (a click, Cmd-Tab): put the floats back on top.
            // Wait a beat so we never swap the frontmost app in the middle of the click that caused this.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, Date().timeIntervalSince(self.focusPushedAt) > 0.5 else { return }
                self.floatRaisePending = true
                self.requestReconcile()
            }
            self?.requestReconcile()
            self?.bar?.refit()   // without a notch, the frontmost app's menus decide how much room the bar has
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.requestReconcile()
        }
        // Asleep, displays off, or locked: while any of these holds, window lists can't be trusted. Seen in the
        // log: locking the screen emptied every app's window list at once, and each window was then dropped as
        // gone five seconds later — although none had closed.
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.systemAsleep = true; self?.quietChanged("system is going to sleep")
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.systemAsleep = false; self?.quietChanged("system woke up")
        }
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = true; self?.quietChanged("displays went to sleep")
        }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.screensAsleep = false; self?.quietChanged("displays woke up")
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = true; self?.quietChanged("screen locked")
        }
        dnc.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.screenLocked = false; self?.quietChanged("screen unlocked")
        }
        Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.reconcile() }
        // A general safety net, independent of the display-change hook above: covers any other way the item
        // could end up missing that a display reconfiguration is not the trigger for. Not while the screen is
        // off or locked: the menu bar is not drawn then, so the item always looks missing.
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self, !self.quiet else { return }
            self.bar?.verifyPresence()
        }

        restoreOffscreenWindows(quiet: true)   // recover from a previous crash
        let restore = attemptRestore()
        reconcile(prefetched: restore.map { ($0.found, $0.unavailable) }, forceApply: (restore?.restored ?? 0) > 0)
        for cmd in config.startup { execShell(cmd) }
        log("running; \(tree.allWindowIDs.count) windows managed")
    }

    /// Entering a quiet period freezes window removal; leaving the last one gives every window a fresh grace
    /// period (AX needs a moment to settle after a wake or unlock) before anything can be removed again.
    func quietChanged(_ reason: String) {
        if quiet {
            AppInfo.note("\(reason): no window will be removed until the screen is back")
            sleepGuardUntil = .distantFuture
        } else {
            AppInfo.note("\(reason): giving every window a fresh grace period before reconciling")
            missingSince.removeAll()
            ownerMissingSince.removeAll()
            sleepGuardUntil = Date().addingTimeInterval(4)
            lastReconcileAt = Date()
            requestReconcile()
            // A display attached while locked or asleep was laid out behind the lock screen, where windows do not
            // reliably go where they are put (and macOS moves them again on unlock).
            settle()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.bar?.verifyPresence() }
        }
    }

    /// Displays just changed, or the screen came back: for a few seconds, put back whatever macOS moves.
    func settle() {
        settleUntil = Date().addingTimeInterval(6)
        for delay in [0.7, 2.5, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.placeStrayWindows() }
        }
    }

    /// Place again every window that is not where the layout last put it (and only those). `applied` and `parked`
    /// record what was asked for, which is not always what happened.
    func placeStrayWindows() {
        guard !quiet, NSEvent.pressedMouseButtons == 0 else { return }
        retries.removeAll()
        var strays: [WindowID] = []
        for (id, want) in applied {
            guard !nativeFullscreen.contains(id), let w = wins[id], let actual = AX.frame(w.element) else { continue }
            // As in `verifyFrames`: a tiled app that snaps to its own sizes is close enough.
            if tree.find(id)?.isFloating == true {
                // Floats move themselves (popups) and get dragged: only one that macOS left on another display is astray.
                let there = tree.outputAt(x: actual.midX, y: actual.midY), here = tree.outputAt(x: want.midX, y: want.midY)
                guard there !== here, lastMouseActivity < settleUntil.addingTimeInterval(-6) else { continue }
                applied[id] = nil
                strays.append(id)
                continue
            }
            let off = abs(actual.x - want.x) > 3 || abs(actual.y - want.y) > 3 || abs(actual.w - want.w) > 40 || abs(actual.h - want.h) > 40
            guard off else { continue }
            applied[id] = nil
            strays.append(id)
        }
        let screens = Displays.fullFrames()
        for id in parked {
            guard let w = wins[id], AX.frame(w.element)?.isInView(on: screens) == true else { continue }
            parked.remove(id)
            strays.append(id)
        }
        guard !strays.isEmpty else { return }
        AppInfo.note("placing \(strays.count) window(s) again after a display change or unlock")
        applyLayout()
    }

    // MARK: - Layout persistence

    /// One-shot: reconstructs the tree from the last saved snapshot before the very first `reconcile()`,
    /// so windows that already existed land back in their saved splits/tabs/stacks instead of getting
    /// tiled in fresh. Windows the snapshot does not account for are simply left for `reconcile()` to add
    /// in the usual way, right after this returns.
    /// Returns the enumeration it had to do anyway (to match the snapshot against what is actually running),
    /// so the caller's first `reconcile()` can reuse it instead of paying for a second full AX pass over every
    /// app — otherwise the bar sits on its startup placeholder for twice as long after every `restart`.
    @discardableResult
    func attemptRestore() -> (found: [Found], unavailable: Set<pid_t>, restored: Int)? {
        guard config.layoutPersistence,
              let data = try? Data(contentsOf: URL(fileURLWithPath: AppInfo.statePath)),
              let snapshot = try? JSONDecoder().decode(TreeSnapshot.self, from: data) else { return nil }
        let result = enumerate()
        for f in result.found { wins[f.id] = Win(element: f.element, pid: f.pid) }
        let live = result.found.map { LiveWindow(id: $0.id, appName: $0.appName, title: $0.title) }
        let (restored, dropped) = tree.restore(from: snapshot, live: live)
        if restored > 0 {
            log("restored \(restored) window(s) from the saved layout" + (dropped > 0 ? " (\(dropped) no longer present)" : ""))
        }
        return (result.found, result.unavailable, restored)
    }

    func currentSnapshot() -> TreeSnapshot {
        tree.snapshot { [wins] id in wins[id].flatMap { NSRunningApplication(processIdentifier: $0.pid)?.localizedName } }
    }

    /// Writes the current tree to disk, so the next `restart` (or a relaunch after a crash) can restore it.
    func saveSnapshot() {
        guard config.layoutPersistence else { return }
        guard let data = try? JSONEncoder().encode(currentSnapshot()) else { return }
        let path = AppInfo.statePath
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// How long, and for how many windows, a removed window's place is remembered in case it comes back (a
    /// window an app hid and reshowed, a lock screen). Window IDs are not reused within a login session, so
    /// these only bound memory: most removed windows really did close and never come back.
    static let recoveryWindow: TimeInterval = 12 * 3600
    static let recoveryLimit = 200

    func pruneRecovery() {
        let now = Date()
        recovery = recovery.filter { now.timeIntervalSince($0.value.at) < WindowManager.recoveryWindow }
        if recovery.count > WindowManager.recoveryLimit {
            for (id, _) in recovery.sorted(by: { $0.value.at < $1.value.at }).prefix(recovery.count - WindowManager.recoveryLimit) {
                recovery[id] = nil
            }
        }
        let referenced = Set(recovery.values.map(\.batch))
        recoveryBatches = recoveryBatches.filter { referenced.contains($0.key) }
    }

    /// Puts windows the tree dropped (however wrongly) back where they were the moment before, matched by
    /// window ID. Returns how many it placed; the rest are left for the caller to tile in as new windows.
    func recoverReturning(_ unknown: [Found]) -> Int {
        pruneRecovery()
        let byBatch = Dictionary(grouping: unknown.filter { recovery[$0.id] != nil }) { recovery[$0.id]!.batch }
        var placed = 0
        for batch in byBatch.keys.sorted(by: >) {   // most recent removal first: the closest picture of now
            guard let snap = recoveryBatches[batch], let returning = byBatch[batch] else { continue }
            placed += tree.reinsert(from: snap, live: returning.map { LiveWindow(id: $0.id, appName: $0.appName, title: $0.title) })
        }
        for f in unknown where tree.find(f.id) != nil { recovery[f.id] = nil }
        pruneRecovery()
        return placed
    }

    func die(_ msg: String) -> Never {
        FileHandle.standardError.write(Data("mac-i3: \(msg)\n".utf8))
        exit(1)
    }

    var signalSources: [DispatchSourceSignal] = []
    func installSignalHandlers() {
        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler { [weak self] in self?.shutdown() }
            s.resume()
            signalSources.append(s)
        }
    }

    func shutdown() -> Never {
        log("shutting down")
        keyTap.stop()
        ipc.stop()
        overlay?.hideAll()
        bar?.remove()
        if started { restoreOffscreenWindows(quiet: true) }   // nothing was parked if we never started managing
        exit(0)
    }

    // MARK: - Config

    func loadConfig() {
        var text = DefaultConfig.text
        let path = opts.configPath ?? NSString(string: "~/.config/mac-i3/config").expandingTildeInPath
        if let user = try? String(contentsOfFile: path, encoding: .utf8) {
            text = user
            log("config: \(path)")
        } else if opts.configPath != nil {
            FileHandle.standardError.write(Data("mac-i3: cannot read config \(path)\n".utf8))
        }
        let r = ConfigParser.parse(text)
        for e in r.errors { FileHandle.standardError.write(Data("mac-i3 config: \(e)\n".utf8)) }
        config = r.config
        bindingIndex = [:]
        for (m, list) in config.modes {
            var idx: [UInt32: KeyBinding] = [:]
            for b in list where !b.release { idx[b.lookupKey] = b }
            bindingIndex[m] = idx
        }
        tree.innerGap = config.innerGap
        tree.outerGap = config.outerGap
        tree.focusWrapping = config.focusWrapping
        tree.setWorkspaceOutputs(config.workspaceOutputs)
        if bindingIndex[mode] == nil { mode = "default" }
        configureBar()
    }

    // MARK: - Workspace bar

    func configureBar() {
        let b = ensureBar()
        b.configure(enabled: config.workspaceBar, icons: config.workspaceBarIcons, layout: config.workspaceBarLayout,
                    position: config.workspaceBarPosition, glyphWhenDisabled: AppInfo.isBundled)
        b.setPanelFrames(barPanelFrames())
        updateBar()
    }

    /// A `top`/`bottom` workspace bar takes this edge of every display (nil: the bar is in the menu bar, or off).
    var barEdge: String? {
        config.workspaceBar && (config.workspaceBarPosition == "top" || config.workspaceBarPosition == "bottom")
            ? config.workspaceBarPosition : nil
    }

    /// The displays' usable areas, less the strip a `top`/`bottom` workspace bar takes: what windows tile into.
    /// The outer gap is taken out of that strip, so windows and tab bars sit flush against the bar.
    func managedOutputs() -> [(name: String, rect: Rect)] {
        let h = max(0, Double(WorkspaceBarController.panelHeight) - tree.outerGap)
        return Displays.outputs().map { o in
            switch barEdge {
            case "top": return (o.name, Rect(o.rect.x, o.rect.y + h, o.rect.w, o.rect.h - h))
            case "bottom": return (o.name, Rect(o.rect.x, o.rect.y, o.rect.w, o.rect.h - h))
            default: return o
            }
        }
    }

    /// Where each display's own bar goes: the strip `managedOutputs()` leaves out.
    func barPanelFrames() -> [String: Rect] {
        guard let edge = barEdge else { return [:] }
        let h = Double(WorkspaceBarController.panelHeight)
        var out: [String: Rect] = [:]
        for o in Displays.outputs() {
            out[o.name] = Rect(o.rect.x, edge == "top" ? o.rect.y : o.rect.maxY - h, o.rect.w, h)
        }
        return out
    }

    /// The menu bar item; created early so it can also show "needs permission" before the daemon starts.
    @discardableResult
    func ensureBar() -> WorkspaceBarController {
        if let bar { return bar }
        let b = WorkspaceBarController()
        // Clicks on the bar are mouse actions: apply them directly, so `mouse_warping` does not move the cursor.
        b.onSwitch = { [weak self] name in
            guard let self else { return }
            self.tree.switchWorkspace(name)
            self.applyLayout()
        }
        b.onFocusWindow = { [weak self] id in
            guard let self else { return }
            self.tree.focusWindow(id)
            self.applyLayout()
        }
        b.actions = AppActions(reload: { [weak self] in _ = self?.execute("reload") },
                               restart: { [weak self] in self?.perform(.restart) },
                               quit: { [weak self] in self?.shutdown() })
        b.onDiagnostic = { [weak self] msg in AppInfo.note("workspace bar: \(msg)") }
        bar = b
        return b
    }

    func updateBar() {
        guard let bar else { return }
        let summary = tree.barSummary(mode: mode)
        var info: [WindowID: BarWindowInfo] = [:]
        for o in summary.outputs { for w in o.workspaces { for id in w.windows {
            let pid = wins[id]?.pid ?? 0
            info[id] = BarWindowInfo(title: tree.find(id)?.title ?? "", pid: pid,
                                     appName: NSRunningApplication(processIdentifier: pid)?.localizedName ?? "")
        } } }
        bar.update(summary, info: info)
    }

    // MARK: - Input

    func handleKey(_ code: UInt16, _ mods: Modifiers, _ down: Bool) -> Bool {
        guard down, let b = bindingIndex[mode]?[UInt32(mods.rawValue) << 16 | UInt32(code)] else { return false }
        let command = b.command
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Bindings never reach us at the lock screen or with the displays off: if a notification that the
            // screen came back was missed, this is proof that it did.
            if self.quiet {
                self.systemAsleep = false; self.screensAsleep = false; self.screenLocked = false
                self.quietChanged("key binding used")
            }
            self.log("key \(b.chord) -> \(command)")
            _ = self.execute(command)
        }
        return true
    }

    @discardableResult
    func execute(_ line: String) -> String {
        var errs: [String] = []
        lastCommandAt = Date()
        let before = focusSnapshot()
        let actions = tree.run(line, errors: &errs)
        for a in actions { perform(a) }
        let res = applyLayout()
        warpAfterCommand(before: before, layout: res)
        return errs.isEmpty ? "ok" : "error: " + errs.joined(separator: "; ")
    }

    func perform(_ a: Action) {
        switch a {
        case .exec(let cmd): execShell(cmd)
        case .kill(let id):
            closeWindow(id)
            warpAway = id
            warpUntil = Date().addingTimeInterval(2.5)   // focus moves to a neighbour once the window is gone
        case .mode(let m):
            if bindingIndex[m] != nil { mode = m } else { log("unknown mode \(m)") }
        case .reload:
            loadConfig()
            log("config reloaded")
        case .restart:
            keyTap.stop(); ipc.stop()
            restoreOffscreenWindows(quiet: true)
            bar?.remove()
            // A genuinely new process, not execv(): execv keeps this process's PID but does not reset its
            // existing Mach-level connections to WindowServer, and NSStatusBar was observed (reproducibly)
            // to come back permanently broken in the same process after it — no amount of tearing down and
            // recreating the status item fixed it. A fresh child process never inherits that state.
            let exe = Bundle.main.executablePath ?? CommandLine.arguments[0]
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = Array(CommandLine.arguments.dropFirst())
            do {
                try p.run()
                exit(0)
            } catch {
                die("restart failed: \(error)")
            }
        case .exit:
            shutdown()
        }
    }

    func execShell(_ cmd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { log("exec failed: \(cmd)") }
    }

    func closeWindow(_ id: WindowID) {
        guard let w = wins[id] else { return }
        if let btn = AX.attr(w.element, kAXCloseButtonAttribute) {
            AXUIElementPerformAction(btn as! AXUIElement, kAXPressAction as CFString)
        }
    }

    // MARK: - IPC

    func handleIPC(_ req: String) -> String {
        let r = req.trimmingCharacters(in: .whitespacesAndNewlines)
        switch r {
        case "ping": return "pong"
        case "tree":
            return json(tree.jsonTree())
        case "bar":
            return json(bar?.debugDictionary() ?? ["enabled": false])
        case "state":
            reconcile()
            return json(stateDictionary())
        case "reconcile":
            reconcile()
            return "ok"
        case "debug-simulate-sleep":
            // Test-only: exercises the exact same guard the real willSleep/didWake notifications set, without
            // needing an actual system suspend. Never reachable except by deliberately sending this over IPC.
            systemAsleep = true; quietChanged("simulated sleep")
            return "ok"
        case "debug-simulate-wake":
            systemAsleep = false; quietChanged("simulated wake")
            return "ok"
        case "debug-simulate-lock":
            screenLocked = true; quietChanged("simulated lock")
            return "ok"
        case "debug-simulate-unlock":
            screenLocked = false; quietChanged("simulated unlock")
            return "ok"
        case "debug-break-bar":
            // Test-only: reproduces "macOS silently dropped the status item" without needing a real display
            // change, by pulling the item out from under our own bookkeeping's feet.
            bar?.debugBreak()
            return "ok"
        case "debug-verify-bar":
            bar?.verifyPresence()
            return "ok"
        case "shape":
            return tree.outputs.map { o in tree.currentWorkspace(of: o) }.map { "\($0.name): \(tree.shape($0))" }.joined(separator: "\n")
        default:
            return execute(r)
        }
    }

    func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return "{}" }
        return String(data: d, encoding: .utf8) ?? "{}"
    }

    /// Ground truth for tests: model shape plus the frames the OS reports right now.
    func stateDictionary() -> [String: Any] {
        var windows: [[String: Any]] = []
        for id in tree.allWindowIDs.sorted() {
            guard let con = tree.find(id) else { continue }
            var d: [String: Any] = ["id": Int(id), "title": con.title, "floating": con.isFloating,
                                    "workspace": con.workspace?.name ?? "", "focused": tree.focusedWindowID == id,
                                    "parked": parked.contains(id)]
            if let w = wins[id], let f = AX.frame(w.element) {
                d["frame"] = ["x": f.x, "y": f.y, "w": f.w, "h": f.h]
            }
            if let r = applied[id] { d["desired"] = ["x": r.x, "y": r.y, "w": r.w, "h": r.h] }
            windows.append(d)
        }
        return [
            "mode": mode,
            "osFocus": osFocusedWindowID().map { Int($0) } ?? NSNull(),
            "workspace": tree.activeWorkspace.name,
            "output": tree.activeOutput.name,
            "shape": tree.outputs.map { "\($0.name)/\(tree.currentWorkspace(of: $0).name): \(tree.shape(tree.currentWorkspace(of: $0)))" },
            "workspaces": tree.outputs.flatMap { $0.children.map { "\($0.name): \(tree.shape($0))" } },
            "outputs": tree.outputs.map { out in ["name": out.name, "label": out.title, "number": (tree.numberedOutputs.firstIndex(where: { $0 === out }) ?? 0) + 1, "primary": out.name == tree.primaryOutputName,
                                           "workspace": tree.currentWorkspace(of: out).name,
                                           "x": out.rect.x, "y": out.rect.y, "w": out.rect.w, "h": out.rect.h] as [String: Any] },
            "windows": windows,
        ]
    }

    // MARK: - Window discovery

    func matches(_ app: NSRunningApplication) -> Bool {
        let names = [app.localizedName, app.bundleIdentifier, app.executableURL?.lastPathComponent]
            .compactMap { $0?.lowercased() }
        if !opts.only.isEmpty && !opts.only.contains(where: { names.contains($0.lowercased()) }) { return false }
        if opts.exclude.contains(where: { names.contains($0.lowercased()) }) { return false }
        return true
    }

    struct Found {
        let id: WindowID
        let element: AXUIElement
        let pid: pid_t
        let title: String
        let floating: Bool
        let frame: Rect?
        let appName: String
    }

    /// `unavailable`: pids whose window list could not be retrieved this pass (app busy, suspended, or still
    /// waking from sleep) — the caller must not treat any of their previously known windows as removed.
    func enumerate() -> (found: [Found], unavailable: Set<pid_t>) {
        var out: [Found] = []
        var unavailable: Set<pid_t> = []
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular && app.processIdentifier != myPid && !app.isTerminated && !app.isHidden && matches(app) {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.5)
            ensureObserver(app, axApp)
            guard let list = AX.attr(axApp, kAXWindowsAttribute) as? [AXUIElement] else {
                log("AX window list unavailable for \(app.localizedName ?? "?") (pid \(app.processIdentifier))")
                unavailable.insert(app.processIdentifier)
                continue
            }
            for w in list {
                guard AX.string(w, kAXRoleAttribute) == kAXWindowRole,
                      AX.bool(w, kAXMinimizedAttribute) != true,
                      AX.bool(w, "AXFullScreen") != true,
                      let id = AX.windowID(w) else { continue }
                let subrole = AX.string(w, kAXSubroleAttribute) ?? ""
                var floating = false
                switch subrole {
                case kAXStandardWindowSubrole: floating = !AX.isSettable(w, kAXSizeAttribute)
                case kAXDialogSubrole, kAXFloatingWindowSubrole, kAXSystemDialogSubrole: floating = true
                default: continue
                }
                AX.boundMessaging(w)   // never let a later call through this cached reference hang the daemon
                if let f = AX.frame(w), f.w < 60 || f.h < 40 { continue }
                out.append(Found(id: id, element: w, pid: app.processIdentifier,
                                 title: AX.string(w, kAXTitleAttribute) ?? "", floating: floating,
                                 frame: AX.frame(w), appName: app.localizedName ?? ""))
            }
        }
        return (out, unavailable)
    }

    // MARK: - Observers

    func ensureObserver(_ app: NSRunningApplication, _ axApp: AXUIElement) {
        let pid = app.processIdentifier
        guard observers[pid] == nil else { return }
        var obs: AXObserver?
        guard AXObserverCreate(pid, axObserverCallback, &obs) == .success, let o = obs else { return }
        let ref = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXWindowCreatedNotification, kAXFocusedWindowChangedNotification, kAXMainWindowChangedNotification,
                  kAXApplicationHiddenNotification, kAXApplicationShownNotification, kAXWindowMiniaturizedNotification,
                  kAXWindowDeminiaturizedNotification] {
            AXObserverAddNotification(o, axApp, n as CFString, ref)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        observers[pid] = o
    }

    func pruneObservers(_ alive: Set<pid_t>) {
        for pid in observers.keys where !alive.contains(pid) { observers[pid] = nil }
    }

    func requestReconcile() {
        guard !reconcilePending else { return }
        reconcilePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.reconcilePending = false
            self?.reconcile()
        }
    }

    // MARK: - Reconcile OS state into the tree

    /// `forceApply`: a restored snapshot changed the tree's structure without the OS-facing signals below ever
    /// seeing a window added, removed or moved — nothing here would otherwise set `changed`, so the restored
    /// layout (and the bar) would never actually get pushed out until something unrelated forced an `applyLayout()`.
    func reconcile(prefetched: (found: [Found], unavailable: Set<pid_t>)? = nil, forceApply: Bool = false) {
        // A gap much larger than the 0.4s timer cadence is circumstantial evidence of a suspend we may not have
        // received (or not yet processed) a notification for — guard defensively, the same as an explicit one.
        let now = Date()
        if now.timeIntervalSince(lastReconcileAt) > 2, sleepGuardUntil < now.addingTimeInterval(4) {
            AppInfo.note("reconcile was delayed \(Int(now.timeIntervalSince(lastReconcileAt)))s — likely a suspend; guarding removals defensively")
            sleepGuardUntil = now.addingTimeInterval(4)
        }
        lastReconcileAt = now

        // A pid missing here usually means its whole process has exited — the fastest available signal that any
        // of its windows are gone — but a single reading of this list is not enough to act on (see below).
        let alivePids = Set(NSWorkspace.shared.runningApplications.map { $0.processIdentifier })
        pruneObservers(alivePids)
        var changed = forceApply

        let fs = Displays.fullscreenOutputs()
        if fs != fullscreenOutputs {
            log("fullscreen Space on: \(fs.sorted())")
            fullscreenOutputs = fs
            bar?.setFullscreenOutputs(fs)
            changed = true
        }

        // The tiling area: it also changes when a `top`/`bottom` bar is turned on or off by a config reload.
        let outs = managedOutputs()
        let desc = describeOutputs(outs)
        if desc != lastOutputs {
            AppInfo.note("tiling area changed (displays or bar position): \(lastOutputs) -> \(desc)")
            lastOutputs = desc
            tree.updateOutputs(outs, labels: Displays.labels(), primary: Displays.primaryName())
            bar?.setPanelFrames(barPanelFrames())
            // Every window gets placed again, hidden ones included: the park point (past the screens' far corner)
            // has moved, and macOS pulls windows it finds off-screen back onto a display when one is added. Parked
            // windows used to be skipped as "already parked" and stayed in view until their workspace was visited.
            // macOS can keep nudging windows for a moment after the change, so this is repeated once it settles.
            applied.removeAll()
            parked.removeAll()
            changed = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                // Not floats: one that opened meanwhile must not be pushed back to where it first showed up.
                self.applied = self.applied.filter { self.tree.find($0.key)?.isFloating == true }
                self.parked.removeAll()
                self.applyLayout()
            }
            settle()
            // The status item is anchored to a particular screen's menu bar; give macOS a moment to finish
            // laying that out after the reconfiguration before checking whether ours survived it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.bar?.verifyPresence() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { [weak self] in self?.bar?.verifyPresence() }
        }

        let (found, unavailableApps) = prefetched ?? enumerate()
        let foundIDs = Set(found.map { $0.id })
        for id in foundIDs { missingSince[id] = nil }
        for id in foundIDs where wins[id].map({ alivePids.contains($0.pid) }) ?? true { ownerMissingSince[id] = nil }
        for id in foundIDs where nativeFullscreen.remove(id) != nil {
            log("~ window \(id) left fullscreen")
            applied[id] = nil   // its frame is whatever macOS restored: lay it out again
            changed = true
        }
        var removalSnapshot: Int?
        // Showing another app's fullscreen Space: every window on the desktop drops out of its app's window list
        // (lists cover the current Space only) until the user comes back, so none of them is judged gone meanwhile.
        let inFullscreenSpace = tree.allWindowIDs.contains { !foundIDs.contains($0) } && frontmostIsFullscreen()
        for id in tree.allWindowIDs where !foundIDs.contains(id) {
            // Mid-sleep, or shortly after waking: every AX signal below is suspect (see `sleepGuardUntil`), so no
            // verdict is reached at all this pass — not even the generous grace period is allowed to expire.
            if Date() < sleepGuardUntil || inFullscreenSpace { missingSince[id] = nil; continue }
            // Its app could not even list its windows this pass (busy, suspended, or still waking from sleep):
            // we have no information at all about this window, so it is left exactly as it is.
            if let pid = wins[id]?.pid, unavailableApps.contains(pid) { continue }
            // In macOS's own fullscreen, a window lives in a Space of its own and drops out of its app's window
            // list, for as long as it stays there. It keeps its place in the tree; the layout skips it meanwhile.
            if let w = wins[id], AX.bool(w.element, "AXFullScreen") == true {
                if nativeFullscreen.insert(id).inserted { log("~ window \(id) is in fullscreen; keeping its place") }
                missingSince[id] = nil
                ownerMissingSince[id] = nil
                continue
            }
            // A confirmed-dead element (the app answered, and this handle is definitively invalid) is removed
            // right away. Anything less certain — the app is merely slow to answer about this one window — gets
            // a generous, wall-clock grace period (not a pass count, so it is immune to any timing jitter),
            // comfortably covering a real sleep/wake cycle, before we give up and remove it anyway.
            let firstMissed = missingSince[id] ?? Date()
            missingSince[id] = firstMissed
            let w = wins[id]
            // Two independent "confirmed gone" signals, each trusted only once it is not just a single momentary
            // reading (observed, in a real sleep/wake cycle, to happen: `NSWorkspace.runningApplications`
            // transiently omitted a process that had never actually exited):
            //  - the owning process is missing from NSWorkspace.runningApplications, persistently, not just once;
            //  - the cached AX element reports itself definitely invalid (rare in practice — once a whole process
            //    has exited, calls through its old elements tend to just fail some other way — but trusted at once
            //    on the odd occasion it does happen, since it is unambiguous).
            let ownerMissingNow = w.map { !alivePids.contains($0.pid) } ?? true
            if ownerMissingNow { ownerMissingSince[id] = ownerMissingSince[id] ?? Date() } else { ownerMissingSince[id] = nil }
            let ownerConfirmedGone = ownerMissingSince[id].map { Date().timeIntervalSince($0) >= 0.9 } ?? false
            let elementConfirmedGone = w.map { !AX.exists($0.element) } ?? true
            let goneForSure = ownerConfirmedGone || elementConfirmedGone
            if !goneForSure, Date().timeIntervalSince(firstMissed) < 5 {
                log("? window \(id) not listed (ownerMissingNow=\(ownerMissingNow) elementConfirmedGone=\(elementConfirmedGone)); keeping it for now")
                continue
            }
            log("- window \(id) \"\(tree.find(id)?.title ?? "")\" gone (ownerConfirmedGone=\(ownerConfirmedGone) elementConfirmedGone=\(elementConfirmedGone) waited=\(Date().timeIntervalSince(firstMissed))s)")
            if removalSnapshot == nil {   // one picture of the tree, taken before this pass removes anything
                removalSnapshot = nextRecoveryBatch
                recoveryBatches[nextRecoveryBatch] = currentSnapshot()
                nextRecoveryBatch += 1
            }
            recovery[id] = (removalSnapshot!, now)
            if recovery.count > WindowManager.recoveryLimit { pruneRecovery() }
            missingSince[id] = nil
            ownerMissingSince[id] = nil
            tree.removeWindow(id)
            lastCloseAt = Date()
            wins[id] = nil; applied[id] = nil; retries[id] = nil; parked.remove(id); nativeFullscreen.remove(id)
            changed = true
        }
        // A window the tree dropped that has turned up again goes back where it was, rather than being tiled in
        // fresh on whatever workspace happens to be focused (none of the "gone" signals above is infallible).
        let stillUnknown = found.filter { tree.find($0.id) == nil }
        let justAppeared = Set(stillUnknown.map { $0.id })
        if !stillUnknown.isEmpty, !recovery.isEmpty {
            let n = recoverReturning(stillUnknown)
            if n > 0 {
                AppInfo.note("put \(n) returning window(s) back where they were")
                changed = true
            }
        }
        for f in found.sorted(by: { $0.id < $1.id }) where tree.find(f.id) == nil {
            wins[f.id] = Win(element: f.element, pid: f.pid)
            tree.addWindow(f.id, title: f.title, floating: f.floating, rect: f.floating ? f.frame : nil)
            applyRules(for: f)
            log("+ window \(f.id) \"\(f.title)\" (\(f.appName))\(f.floating ? " floating" : "")")
            changed = true
        }
        for f in found {
            guard let con = tree.find(f.id) else { continue }
            wins[f.id] = Win(element: f.element, pid: f.pid)
            if con.title != f.title { con.title = f.title; changed = true }
            // A floating window moved by the user keeps its new frame.
            // Not while it sits on a display showing a fullscreen Space (e.g. Zoom's own panels over its fullscreen meeting).
            // A float we never placed (just appeared, came back, left a fullscreen Space) is where its app put it: take
            // that as its frame instead of pushing one at it. Apps often create a popup and only then position it, and
            // moving it back made it flicker in the top-left corner. Not one on a hidden workspace (it may be at the
            // park point, which is nobody's choice of a frame), nor one that macOS is moving after a display change.
            if con.isFloating, applied[f.id] == nil, !parked.contains(f.id), let actual = f.frame, !onFullscreenOutput(actual),
               justAppeared.contains(f.id) || Date() > settleUntil,
               let ws = con.workspace, let out = ws.output, tree.currentWorkspace(of: out) === ws {
                if con.rect != actual { tree.floatingFrameChanged(f.id, actual) }
                applied[f.id] = actual
            }
            // Nor right after a display change or unlock, when it is macOS that moves windows about.
            if con.isFloating, Date() > settleUntil, !quiet, let actual = f.frame, let want = applied[f.id], !nearlyEqual(actual, want, 4), !parked.contains(f.id),
               !onFullscreenOutput(actual) {
                tree.floatingFrameChanged(f.id, actual)
                applied[f.id] = actual
            }
        }
        if reclaimFocus {
            reclaimFocus = false
            lastAppliedFocus = nil
            focusPushedAt = Date()
            changed = true
        } else if syncFocusFromOS() { changed = true }
        if !changed, !floatRaisePending, floatsCovered() { floatRaisePending = true }
        if changed || floatRaisePending { applyLayout() } else { verifyFrames() }
    }

    /// The frontmost app's focused window is in macOS's own fullscreen, i.e. its fullscreen Space is showing.
    func frontmostIsFullscreen() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(ax, 0.2)
        guard let w = AX.attr(ax, kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() else { return false }
        return AX.bool(w as! AXUIElement, "AXFullScreen") == true
    }

    func describeOutputs(_ o: [(name: String, rect: Rect)]) -> [String] {
        o.map { "\($0.name)@\($0.rect.x),\($0.rect.y),\($0.rect.w),\($0.rect.h)" }
    }

    /// Adopt focus changes made by the user (mouse click, Cmd-Tab), not ones we just requested.
    func syncFocusFromOS() -> Bool {
        // Right after we moved focus ourselves the OS may still report the old window; ignore that
        // sample entirely (do not record it), so a click made in that moment is still adopted later.
        guard Date().timeIntervalSince(focusPushedAt) > 0.5 else { return false }
        // While a float's app is deliberately in front, the OS focus is not the user's choice (unless they click).
        // The frontmost app is then the float's, so its focused window says nothing about a click: use the window under
        // the cursor instead (floats are on top).
        if let f = keyTap.forward, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           f.whenFrontmost.contains(front) {
            guard Date().timeIntervalSince(lastMouseActivity) <= 1 else { return false }
            let c = WindowManager.cursor()
            let hits = applied.filter { !parked.contains($0.key) && $0.value.contains(x: c.x, y: c.y) }.map { $0.key }
            guard let id = hits.first(where: { tree.find($0)?.isFloating == true }) ?? hits.first else { return false }
            lastAppliedFocus = id
            if tree.focusedWindowID == id { return false }
            tree.focusWindow(id)
            floatRaisePending = true
            return true
        }
        let os = osFocusedWindowID()
        defer { lastOSFocus = os }
        guard let os, os != lastOSFocus else { return false }
        guard tree.find(os) != nil else { return false }
        // Closing a window makes macOS hand the focus to some other window: the app's next one, or the next app's,
        // often parked on another workspace. That is not the user choosing it, so stay on the workspace in focus (as
        // i3 does, even when it is now empty) and put our own focus back instead.
        let closing = Date().timeIntervalSince(lastCloseAt) < 1.5
            || (tree.focusedWindowID.flatMap { wins[$0] }.map { !AX.exists($0.element) } ?? false)
        if closing, let osWs = tree.find(os)?.workspace, osWs !== tree.activeWorkspace {
            log("a window closed: not following the focus to \(os) on workspace \(osWs.name)")
            lastAppliedFocus = nil
            return true
        }
        lastAppliedFocus = os
        floatRaisePending = true
        if tree.focusedWindowID == os { return false }
        tree.focusWindow(os)
        return true
    }

    func osFocusedWindowID() -> WindowID? {
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != myPid else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.3)
        guard let w = AX.attr(axApp, kAXFocusedWindowAttribute) else { return nil }
        return AX.windowID(w as! AXUIElement)
    }

    func nearlyEqual(_ a: Rect, _ b: Rect, _ tol: Double) -> Bool {
        abs(a.x - b.x) <= tol && abs(a.y - b.y) <= tol && abs(a.w - b.w) <= tol && abs(a.h - b.h) <= tol
    }

    // MARK: - Rules (for_window / assign, subset)

    func applyRules(for f: Found) {
        for rule in config.forWindow + config.assign where Criteria(rule.criteria).matches(app: f.appName, title: f.title) {
            var cmd = rule.command
            if config.assign.contains(where: { $0.criteria == rule.criteria && $0.command == rule.command }) {
                cmd = "move container to workspace " + cmd.replacingOccurrences(of: "→", with: "").trimmingCharacters(in: .whitespaces)
            }
            _ = tree.run(cmd)
        }
        // A rule that floats a window leaves it where the app put it (a key-press toggle would instead
        // shrink it), so `for_window [class=".*"] floating enable` does not pile everything up.
        if !f.floating, let frame = f.frame, tree.find(f.id)?.isFloating == true {
            tree.floatingFrameChanged(f.id, frame)
        }
        if tree.focusedWindowID != f.id { reclaimFocus = true }
    }

    // MARK: - Applying the layout

    /// Where inactive windows go: the bottom-right corner of the right-most display, so only a
    /// 1px corner stays on screen (macOS refuses to place a window completely off every display).
    var parkPoint: (x: Double, y: Double) {
        guard let s = Displays.fullFrames().max(by: { $0.maxX < $1.maxX || ($0.maxX == $1.maxX && $0.maxY < $1.maxY) }) else { return (0, 0) }
        return (s.maxX - 1, s.maxY - 1)
    }

    /// Whether `r` (by its centre) is on a display that is showing a fullscreen Space.
    func onFullscreenOutput(_ r: Rect) -> Bool {
        guard !fullscreenOutputs.isEmpty, let out = tree.outputAt(x: r.midX, y: r.midY) else { return false }
        return fullscreenOutputs.contains(out.name)
    }

    @discardableResult
    public func applyLayout() -> LayoutResult {
        tree.setAside = nativeFullscreen   // in macOS fullscreen: off on a Space of its own, so no empty slot here
        let res = tree.computeLayout()
        let pp = parkPoint
        for id in res.hidden {
            guard let w = wins[id], !parked.contains(id), !nativeFullscreen.contains(id) else { continue }
            AX.setPosition(w.element, x: pp.x, y: pp.y)
            parked.insert(id)
            applied[id] = nil
            retries[id] = 0
        }
        for (id, r) in res.frames {
            guard let w = wins[id], !nativeFullscreen.contains(id), !onFullscreenOutput(r) else { continue }
            if parked.contains(id) || applied[id] != r {
                AX.setFrame(w.element, r)
                applied[id] = r
                retries[id] = 0
                parked.remove(id)
            }
        }
        overlay?.update(bars: res.bars.filter { !onFullscreenOutput($0.rect) }, tree: tree)
        pushFocus(res)
        if floatRaisePending { floatRaisePending = false; raiseFloating(res) }
        warpAfterWindowClosed(layout: res)
        updateBar()
        saveSnapshot()
        return res
    }

    func pushFocus(_ res: LayoutResult) {
        let target = res.focusedWindow
        defer { lastAppliedFocus = target }
        guard let id = target, id != lastAppliedFocus, let w = wins[id] else { return }
        // A display is showing a fullscreen Space: activating an app (say for Zoom's overlay appearing, which the tree
        // focuses as a new window) makes macOS switch the user out of it. Only an explicit command may do that.
        // A floating window the frontmost app just showed (a popup, a menu, a dialog) is already where the app wants it;
        // making it main/focused and raising it ourselves can make the app dismiss it.
        if tree.find(id)?.isFloating == true, w.pid == NSWorkspace.shared.frontmostApplication?.processIdentifier,
           Date().timeIntervalSince(lastCommandAt) > 1 {
            lastOSFocus = id
            return
        }
        if let o = tree.find(id)?.output, fullscreenOutputs.contains(o.name), !nativeFullscreen.contains(id),
           Date().timeIntervalSince(lastCommandAt) > 1 {
            log("not focusing \(id): its display is showing a fullscreen Space")
            return
        }
        floatRaisePending = true
        focusPushedAt = Date()
        let app = AXUIElementCreateApplication(w.pid)
        AX.set(app, kAXFrontmostAttribute, kCFBooleanTrue)
        AX.set(w.element, kAXMainAttribute, kCFBooleanTrue)
        AX.set(w.element, kAXFocusedAttribute, kCFBooleanTrue)
        AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
        lastOSFocus = id
    }

    /// Floating windows stay above the tiled layout even when a tiled window has focus
    /// (`res.floating` is back-to-front, so the most recently focused float ends up on top).
    /// Windows of another app only go above the frontmost app's by making their app frontmost, so
    /// when the focus is on a tiled window we cycle through the floats' apps and then give focus back
    /// without raising it (see `FrontOrder`).
    func raiseFloating(_ res: LayoutResult) {
        // Leaving the "float in front, tiled window focused" state: the front app was told it lost focus, and
        // the OS will not reactivate it by itself since it is already frontmost, so do that explicitly.
        // Never change the frontmost app while a mouse button is down: the app being clicked would lose the click.
        if NSEvent.pressedMouseButtons != 0 {
            floatRaisePending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.requestReconcile() }
            return
        }
        // The focus is on a display showing a fullscreen Space: leave every app's ordering alone. Fronting a float's
        // app (or re-activating one) from there makes macOS switch the user out of the fullscreen Space.
        // The same while the focused window is itself in macOS fullscreen: it is on a Space of its own (which may not be
        // reported as showing yet, mid-transition), and the floats are not on it.
        if let fid = res.focusedWindow,
           nativeFullscreen.contains(fid) || (tree.find(fid)?.output.map { fullscreenOutputs.contains($0.name) } ?? false)
            || (wins[fid].map { AX.bool($0.element, "AXFullScreen") == true } ?? false) {
            keyTap.forward = nil
            return
        }
        let wasForwarding = keyTap.forward != nil
        keyTap.forward = nil
        defer {
            if wasForwarding, keyTap.forward == nil, let id = res.focusedWindow, let w = wins[id] {
                FrontOrder.bringToFront(pid: w.pid, window: id)
                FrontOrder.reactivate(pid: w.pid, window: id)
            }
        }
        // Only floats on the focused window's display compete with it: a float on another display (Zoom on every
        // screen, say) cannot cover it, and fronting its app would take the keyboard for nothing.
        let focusOutput = res.focusedWindow.flatMap { tree.find($0)?.output }
        let floats = res.floating.filter {
            !res.hidden.contains($0) && !parked.contains($0) && !nativeFullscreen.contains($0)
                && (focusOutput == nil || tree.find($0)?.output === focusOutput)
                && !(res.frames[$0].map(onFullscreenOutput) ?? false)
        }
        guard !floats.isEmpty, res.fullscreen == nil else { return }
        // The focus is on a float: the floats are in front already unless a tiled window got over one. Raise only those,
        // and leave how the app stacks its own floats alone (raising Zoom's meeting window over its "More" popup closes
        // the popup).
        if let fid = res.focusedWindow, floats.contains(fid) {
            for id in coveredFloats(floats, res) {
                guard let w = wins[id] else { continue }
                log("raise covered float \(id)")
                AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
            }
            return
        }
        let focus = res.focusedWindow.flatMap { wins[$0] }
        log("raise floats \(floats) focus=\(String(describing: res.focusedWindow)) available=\(FrontOrder.available)")
        var crossApp = false
        var floatPIDs = Set<pid_t>()
        for id in floats {
            guard let w = wins[id] else { continue }
            AXUIElementPerformAction(w.element, kAXRaiseAction as CFString)
            if let focus, focus.pid != w.pid, res.focusedWindow.map({ !floats.contains($0) }) == true {
                log("  front float \(id) pid \(w.pid)")
                FrontOrder.bringToFront(pid: w.pid, window: id)
                floatPIDs.insert(w.pid)
                crossApp = true
            }
        }
        if crossApp, let focus, let fid = res.focusedWindow {
            log("  refocus \(fid) pid \(focus.pid) without raise")
            // The previous front app deactivates asynchronously; send the focus events after that has settled
            // (and again once more), or its window can lose key status right after we gave it.
            let from = floats.last!, pid = focus.pid
            for delay in [0.0, 0.12, 0.3] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.keyTap.forward?.target == pid, self.lastOSFocus == fid else { return }
                    FrontOrder.focusWithoutRaise(pid: pid, window: fid, from: from)
                    // Telling the tiled window it is key can order it above the floats again: raise them once more.
                    for id in floats { if let w = self.wins[id] { AXUIElementPerformAction(w.element, kAXRaiseAction as CFString) } }
                }
            }
            // The float's app is now frontmost, so it would get the typing: send keys to the focused window's app.
            keyTap.forward = (floatPIDs, focus.pid)
            focusPushedAt = Date()
            lastOSFocus = fid
        }
    }

    /// A float sits below a tiled window that overlaps it on the focused display, i.e. some app raised its own window
    /// after we last put the floats on top (a click's activation can land late). Checked on the regular poll against
    /// the window server's real stacking order; at most every half second so we never fight an app in a tight loop.
    func floatsCovered() -> Bool {
        guard NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(lastCoveredCheckRaise) > 0.5,
              Date().timeIntervalSince(focusPushedAt) > 0.5 else { return false }
        let res = tree.computeLayout()
        guard res.fullscreen == nil, let fid = res.focusedWindow, !nativeFullscreen.contains(fid),
              let focusOutput = tree.find(fid)?.output, !fullscreenOutputs.contains(focusOutput.name) else { return false }
        let floats = res.floating.filter {
            !res.hidden.contains($0) && !parked.contains($0) && tree.find($0)?.output === focusOutput
                && !(res.frames[$0].map(onFullscreenOutput) ?? false)
        }
        guard let f = coveredFloats(floats, res).first else { return false }
        log("float \(f) is covered by a tiled window; raising it again")
        lastCoveredCheckRaise = Date()
        return true
    }

    /// The floats among `floats` that sit below an overlapping tiled window, by the window server's stacking order.
    func coveredFloats(_ floats: [WindowID], _ res: LayoutResult) -> [WindowID] {
        guard !floats.isEmpty else { return [] }
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let order = info.compactMap { $0[kCGWindowNumber as String] as? Int }.map { WindowID($0) }   // front to back
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { a, _ in a })
        return floats.filter { f in
            guard let fr = res.frames[f], let fRank = rank[f] else { return false }
            return res.frames.contains { id, r in
                !res.floating.contains(id) && !res.hidden.contains(id) && (rank[id].map { $0 < fRank } ?? false)
                    && r.x < fr.maxX && fr.x < r.maxX && r.y < fr.maxY && fr.y < r.maxY
            }
        }
    }

    /// Snap windows back if something (or the user) moved them; give up after a few tries so
    /// apps with minimum sizes / cell-grid snapping (Terminal) do not fight us forever.
    func verifyFrames() {
        guard NSEvent.pressedMouseButtons == 0, Date().timeIntervalSince(lastMouseActivity) > 0.6 else { return }
        for (id, want) in applied {
            guard !parked.contains(id), !nativeFullscreen.contains(id), let w = wins[id], (retries[id] ?? 0) < 2,
                  let actual = AX.frame(w.element) else { continue }
            if let con = tree.find(id), con.isFloating { continue }
            let posOff = abs(actual.x - want.x) > 3 || abs(actual.y - want.y) > 3
            let sizeOff = abs(actual.w - want.w) > 40 || abs(actual.h - want.h) > 40
            if posOff || sizeOff {
                retries[id, default: 0] += 1
                AX.setFrame(w.element, want)
            }
        }
        reparkStrayHidden()
    }

    /// Hidden tiled windows that are in view all the same (the app did not answer when it was parked, or macOS pulled
    /// it back onto a display) would otherwise stay there until their workspace is visited. Floats are left to their
    /// apps, which may show them on purpose. Positions come from the window server: asking every hidden window's app
    /// would hold everything up whenever one is busy. Windows pass through the display while a fullscreen Space opens
    /// or closes, so one has to be in view on two checks in a row, with no fullscreen Space up.
    func reparkStrayHidden() {
        let now = Date()
        guard now.timeIntervalSince(lastHiddenCheck) > 2 else { return }
        lastHiddenCheck = now
        guard fullscreenOutputs.isEmpty, !parked.isEmpty else { hiddenInView = []; return }
        let screens = Displays.fullFrames(), pp = parkPoint
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var seen = Set<WindowID>()
        for d in info {
            guard let n = d[kCGWindowNumber as String] as? Int, let b = d[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b) else { continue }
            let id = WindowID(n)
            guard parked.contains(id), !nativeFullscreen.contains(id), tree.find(id)?.isFloating == false,
                  Rect(r.minX, r.minY, r.width, r.height).isInView(on: screens) else { continue }
            seen.insert(id)
        }
        for id in seen.intersection(hiddenInView) {
            guard let w = wins[id], (retries[id] ?? 0) < 3, AX.bool(w.element, "AXFullScreen") != true else { continue }
            retries[id, default: 0] += 1
            log("hidden window \(id) is in view; parking it again")
            AX.setPosition(w.element, x: pp.x, y: pp.y)
        }
        hiddenInView = seen
    }

    // MARK: - Recovering windows

    /// Pull every window that is entirely off all displays back onto the primary display.
    @discardableResult
    public func restoreOffscreenWindows(quiet: Bool) -> Int {
        // Only rescue windows this daemon could have parked (respects --only/--exclude), so a scoped
        // instance never disturbs windows parked by another one.
        WindowManager.restoreOffscreen(quiet: quiet, appFilter: { [self] in matches($0) })
    }

    @discardableResult
    public static func restoreOffscreen(quiet: Bool, appFilter: (NSRunningApplication) -> Bool = { _ in true }) -> Int {
        let screens = Displays.fullFrames()
        guard let main = Displays.outputs().first?.rect else { return 0 }
        var moved = 0
        var n = 0.0
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != getpid() && appFilter(app) {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(axApp, 0.5)
            guard let list = AX.attr(axApp, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for w in list {
                guard let f = AX.frame(w) else { continue }
                let visible = screens.contains { s in f.x < s.maxX - 20 && f.maxX > s.x + 20 && f.y < s.maxY - 20 && f.maxY > s.y + 20 }
                if visible { continue }
                let width = min(f.w, main.w * 0.8), height = min(f.h, main.h * 0.8)
                AX.setFrame(w, Rect(main.x + 40 + n * 24, main.y + 40 + n * 24, width, height))
                n += 1; moved += 1
                if !quiet { print("restored \(app.localizedName ?? "?"): \(AX.string(w, kAXTitleAttribute) ?? "")") }
            }
        }
        return moved
    }
}

private func axObserverCallback(_ observer: AXObserver, _ element: AXUIElement, _ notification: CFString, _ refcon: UnsafeMutableRawPointer?) {
    guard let refcon else { return }
    Unmanaged<WindowManager>.fromOpaque(refcon).takeUnretainedValue().requestReconcile()
}
