// Desktop Snapshot — save and restore which apps are open, on which desktop (Space),
// at what position and size.
//
//   DesktopSnapshot save [name]      save the current layout
//   DesktopSnapshot restore [name]   bring a saved layout back
//   DesktopSnapshot list             print saved layout names
//
// With no arguments (e.g. clicked in Finder or the Dock), a small window offers
// Restore / Save Current Layout.

import Cocoa
import ApplicationServices

// MARK: - Private window-server calls (long-standing, used by most window managers)

@_silgen_name("CGSMainConnectionID") func CGSMainConnectionID() -> Int32
@_silgen_name("CGSGetActiveSpace") func CGSGetActiveSpace(_ cid: Int32) -> Int
@_silgen_name("CGSCopyManagedDisplaySpaces") func CGSCopyManagedDisplaySpaces(_ cid: Int32) -> CFArray
@_silgen_name("CGSCopySpacesForWindows") func CGSCopySpacesForWindows(_ cid: Int32, _ mask: Int32, _ wids: CFArray) -> CFArray
@_silgen_name("_AXUIElementGetWindow") func _AXUIElementGetWindow(_ el: AXUIElement, _ wid: inout CGWindowID) -> AXError

let cid = CGSMainConnectionID()
let ownBundleID = Bundle.main.bundleIdentifier ?? "local.desktopsnapshot"

// MARK: - Snapshot file format

struct SavedWindow: Codable {
    var desktop: Int          // 1-based desktop number
    var x, y, w, h: Double
    var title: String?
}

struct SavedApp: Codable {
    var bundleID: String
    var name: String
    var path: String
    var windows: [SavedWindow]
}

struct Snapshot: Codable {
    var created: Date
    var desktopCount: Int
    var activeDesktop: Int
    var apps: [SavedApp]
}

let storeDir: URL = {
    let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Desktop Snapshot", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}()
let lastNameFile = storeDir.appendingPathComponent(".last")

func snapshotURL(_ name: String) -> URL {
    let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    return storeDir.appendingPathComponent(safe + ".json")
}
func savedNames() -> [String] {
    let files = (try? FileManager.default.contentsOfDirectory(at: storeDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    return files.filter { $0.pathExtension == "json" }
        .sorted { (a, b) in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        .map { $0.deletingPathExtension().lastPathComponent }
}
var lastName: String? {
    get { (try? String(contentsOf: lastNameFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) }
    set { try? (newValue ?? "").write(to: lastNameFile, atomically: true, encoding: .utf8) }
}

// MARK: - Helpers

/// Sleep while letting the run loop process events (keeps NSWorkspace's app list fresh).
func wait(_ seconds: Double) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func windowID(_ el: AXUIElement) -> CGWindowID {
    var id: CGWindowID = 0
    _ = _AXUIElementGetWindow(el, &id)
    return id
}

func spacesOf(_ wid: CGWindowID) -> [Int] {
    (CGSCopySpacesForWindows(cid, 7, [wid] as CFArray) as? [Int]) ?? []
}

/// Spaces on the display that holds the menu bar. `all` includes full-screen app spaces
/// (needed to step through them with Ctrl+arrow); `desktops` is only regular desktops.
func displaySpaces() -> (all: [Int], desktops: [Int]) {
    let displays = (CGSCopyManagedDisplaySpaces(cid) as? [[String: Any]]) ?? []
    let active = CGSGetActiveSpace(cid)
    // Prefer the display whose spaces contain the active space; fall back to the first.
    var chosen: [[String: Any]] = []
    for d in displays {
        let spaces = d["Spaces"] as? [[String: Any]] ?? []
        if chosen.isEmpty { chosen = spaces }
        if spaces.contains(where: { ($0["ManagedSpaceID"] as? Int) == active }) { chosen = spaces; break }
    }
    let all = chosen.compactMap { $0["ManagedSpaceID"] as? Int }
    let desktops = chosen.filter { ($0["type"] as? Int ?? 0) == 0 }.compactMap { $0["ManagedSpaceID"] as? Int }
    return (all, desktops)
}

let eventSource = CGEventSource(stateID: .hidSystemState)

/// True while the Esc key is physically held down — lets you cancel a restore midway.
func escHeld() -> Bool { CGEventSource.keyState(.combinedSessionState, key: 53) }

func pressCtrlArrow(right: Bool) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: eventSource, virtualKey: right ? 124 : 123, keyDown: down)!
        e.flags = [.maskControl, .maskSecondaryFn]
        e.post(tap: .cghidEventTap)
    }
}

/// Switch to the given space by stepping with Ctrl+← / Ctrl+→ (on by default in macOS).
@discardableResult
func goToSpace(_ target: Int) -> Bool {
    for _ in 0..<40 {
        let cur = CGSGetActiveSpace(cid)
        if cur == target { wait(0.35); return true }
        let all = displaySpaces().all
        guard let ci = all.firstIndex(of: cur), let ti = all.firstIndex(of: target) else {
            wait(0.25); continue  // mid-animation or Mission Control open
        }
        pressCtrlArrow(right: ti > ci)
        let start = Date()
        while CGSGetActiveSpace(cid) == cur && Date().timeIntervalSince(start) < 2.0 { wait(0.05) }
    }
    return CGSGetActiveSpace(cid) == target
}

func isRegularApp(_ pid: pid_t) -> NSRunningApplication? {
    guard let app = NSRunningApplication(processIdentifier: pid),
          app.activationPolicy == .regular,
          app.bundleIdentifier != ownBundleID else { return nil }
    return app
}

/// Normal, visible-sized, layer-0 windows belonging to regular apps, on any desktop.
struct CGWin { let id: CGWindowID; let pid: pid_t; let frame: CGRect; let spaces: [Int] }
func candidateWindows(onscreenOnly: Bool = false) -> [CGWin] {
    let opts: CGWindowListOption = onscreenOnly ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
    let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
    var out: [CGWin] = []
    for w in list {
        guard (w[kCGWindowLayer as String] as? Int) == 0,
              let pid = w[kCGWindowOwnerPID as String] as? pid_t, isRegularApp(pid) != nil,
              (w[kCGWindowAlpha as String] as? Double ?? 1) > 0.01,
              let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let id = w[kCGWindowNumber as String] as? Int else { continue }
        let frame = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard frame.width >= 100, frame.height >= 100 else { continue }
        out.append(CGWin(id: CGWindowID(id), pid: pid, frame: frame, spaces: spacesOf(CGWindowID(id))))
    }
    return out
}

/// Standard, non-minimized AX windows of an app that are on the current desktop.
func axWindowsHere(_ pid: pid_t) -> [AXUIElement] {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2)
    let active = CGSGetActiveSpace(cid)
    let wins = axAttr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    return wins.filter { w in
        let sub = axAttr(w, kAXSubroleAttribute) as? String
        let minimized = axAttr(w, kAXMinimizedAttribute) as? Bool ?? false
        let id = windowID(w)
        let onHere = id == 0 || spacesOf(id).contains(active)
        return sub == kAXStandardWindowSubrole as String && !minimized && onHere
    }
}

func setFrame(_ w: AXUIElement, _ r: CGRect) {
    var p = r.origin, s = r.size
    let pv = AXValueCreate(.cgPoint, &p)!, sv = AXValueCreate(.cgSize, &s)!
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)  // again, in case size clamped it
}

// MARK: - Dialogs

func activateSelf() { NSApp.activate(ignoringOtherApps: true) }

var quiet = false
func alert(_ title: String, _ text: String) {
    if quiet { print("[\(title)]\n\(text)"); return }
    activateSelf()
    let a = NSAlert(); a.messageText = title; a.informativeText = text
    a.runModal()
}

func askName(title: String, message: String, button: String, editable: Bool) -> String? {
    activateSelf()
    let names = savedNames()
    let a = NSAlert()
    a.messageText = title
    a.informativeText = message
    a.addButton(withTitle: button)
    a.addButton(withTitle: "Cancel")
    let box: NSView
    if editable {
        let c = NSComboBox(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        c.addItems(withObjectValues: names)
        c.stringValue = lastName ?? names.first ?? "My Setup"
        box = c
    } else {
        let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        p.addItems(withTitles: names)
        if let l = lastName, names.contains(l) { p.selectItem(withTitle: l) }
        box = p
    }
    a.accessoryView = box
    a.window.initialFirstResponder = box
    guard a.runModal() == .alertFirstButtonReturn else { return nil }
    let v = editable ? (box as! NSComboBox).stringValue : ((box as! NSPopUpButton).titleOfSelectedItem ?? "")
    let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

func ensureAccessibility() -> Bool {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    if AXIsProcessTrustedWithOptions(opts) { return true }
    alert("Allow Desktop Snapshot to arrange windows",
          "macOS needs your OK first.\n\nOpen System Settings → Privacy & Security → Accessibility, turn on “Desktop Snapshot”, then open Desktop Snapshot again.")
    return false
}

// MARK: - Save

func save(name: String) {
    let (_, desktops) = displaySpaces()
    let startSpace = CGSGetActiveSpace(cid)
    let candidates = candidateWindows().filter { !$0.spaces.isEmpty && $0.spaces.contains(where: desktops.contains) }

    // Visit each desktop that seems to have windows and keep only the ones actually showing
    // there (apps keep hidden helper windows around that would otherwise be saved).
    var desktopOrder = desktops.filter { d in candidates.contains { $0.spaces.contains(d) } }
    if let i = desktopOrder.firstIndex(of: startSpace) { desktopOrder.swapAt(0, i) }  // current one first, no switching

    var kept: [CGWindowID: (desktop: Int, title: String?)] = [:]
    for space in desktopOrder {
        guard goToSpace(space) else { continue }
        let visible = Set(candidateWindows(onscreenOnly: true).map { $0.id })
        var titles: [CGWindowID: String] = [:]
        for pid in Set(candidates.map { $0.pid }) {
            for w in axWindowsHere(pid) { titles[windowID(w)] = axAttr(w, kAXTitleAttribute) as? String }
        }
        for c in candidates where c.spaces.contains(space) && visible.contains(c.id) && kept[c.id] == nil {
            kept[c.id] = (desktops.firstIndex(of: space)! + 1, titles[c.id])
        }
    }
    goToSpace(startSpace)

    // Group by app, keeping front-to-back order.
    var apps: [String: SavedApp] = [:]
    var order: [String] = []
    for c in candidates {
        guard let k = kept[c.id], let app = isRegularApp(c.pid), let bid = app.bundleIdentifier else { continue }
        if apps[bid] == nil {
            apps[bid] = SavedApp(bundleID: bid, name: app.localizedName ?? bid, path: app.bundleURL?.path ?? "", windows: [])
            order.append(bid)
        }
        apps[bid]!.windows.append(SavedWindow(desktop: k.desktop, x: c.frame.minX, y: c.frame.minY,
                                              w: c.frame.width, h: c.frame.height, title: k.title))
    }
    let snap = Snapshot(created: Date(), desktopCount: desktops.count,
                        activeDesktop: (desktops.firstIndex(of: startSpace) ?? 0) + 1,
                        apps: order.map { apps[$0]! })
    do {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(snap).write(to: snapshotURL(name))
        lastName = name
    } catch {
        alert("Couldn’t save", error.localizedDescription); return
    }

    let usedDesktops = Set(snap.apps.flatMap { $0.windows.map { $0.desktop } }).sorted()
    var lines: [String] = []
    for d in usedDesktops {
        let names = snap.apps.filter { $0.windows.contains { $0.desktop == d } }.map { $0.name }
        lines.append("Desktop \(d): " + names.joined(separator: ", "))
    }
    let count = snap.apps.reduce(0) { $0 + $1.windows.count }
    alert("Saved “\(name)”", "\(count) windows from \(snap.apps.count) apps across \(snap.desktopCount) desktops.\n\n" + lines.joined(separator: "\n"))
}

// MARK: - Restore

func restore(name: String) {
    let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
    guard let data = try? Data(contentsOf: snapshotURL(name)), let snap = try? dec.decode(Snapshot.self, from: data) else {
        alert("No saved layout called “\(name)”", "Save a layout first."); return
    }
    lastName = name
    let desktops = displaySpaces().desktops
    var notes: [String] = []
    if desktops.count < snap.desktopCount {
        notes.append("This layout used \(snap.desktopCount) desktops but only \(desktops.count) exist now, so windows from the extra desktops went on Desktop \(desktops.count). Add desktops in Mission Control (Ctrl+↑, then +) and restore again to fix.")
    }
    func spaceFor(_ desktop: Int) -> Int { desktops[min(desktop, desktops.count) - 1] }

    // Each app opens on its "home" desktop: the one holding most of its windows (ties → frontmost).
    func home(_ a: SavedApp) -> Int {
        let counts = Dictionary(grouping: a.windows, by: { min($0.desktop, desktops.count) }).mapValues { $0.count }
        let best = counts.values.max() ?? 0
        return a.windows.map { min($0.desktop, desktops.count) }.first { counts[$0] == best } ?? 1
    }

    // Apps that are running but have no window anywhere can be reopened safely
    // (asking an app that has windows elsewhere would make macOS jump to that desktop).
    // Counts windows on ANY space (desktops and full-screen spaces alike), so an app that is
    // already showing somewhere is never re-opened.
    let existing = candidateWindows().filter { !$0.spaces.isEmpty }
    func hasWindows(_ app: NSRunningApplication) -> Bool { existing.contains { $0.pid == app.processIdentifier } }

    let used = Set(snap.apps.flatMap { $0.windows.map { min($0.desktop, desktops.count) } }).sorted()
    var placed = 0, missed: [String] = []

    for d in used {
        if escHeld() { alert("Restore cancelled", "You held Esc, so Desktop Snapshot stopped."); return }
        guard goToSpace(spaceFor(d)) else { notes.append("Couldn’t switch to Desktop \(d)."); continue }

        // 1. Open apps that belong on this desktop.
        for a in snap.apps where home(a) == d {
            if escHeld() { alert("Restore cancelled", "You held Esc, so Desktop Snapshot stopped."); return }
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).first
            if let r = running, hasWindows(r) { continue }
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: a.bundleID) ?? URL(fileURLWithPath: a.path)
            guard FileManager.default.fileExists(atPath: url.path) else { missed.append("\(a.name) (not installed)"); continue }
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
            // Wait for its first window before moving on, so it doesn't land on the next desktop.
            let start = Date()
            while Date().timeIntervalSince(start) < 15 {
                wait(0.25)
                if let app = NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).first,
                   !axWindowsHere(app.processIdentifier).isEmpty { wait(0.6); break }
            }
            if CGSGetActiveSpace(cid) != spaceFor(d) { goToSpace(spaceFor(d)) }
        }

        // 2. Put every window that belongs here in its spot (twice: some apps resize themselves right after opening).
        for pass in 0..<2 {
            if pass == 1 { wait(0.8) }
            for a in snap.apps {
                let want = a.windows.filter { min($0.desktop, desktops.count) == d }
                guard !want.isEmpty, let app = NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).first else { continue }
                var have = axWindowsHere(app.processIdentifier)
                var pairs: [(SavedWindow, AXUIElement)] = []
                var rest: [SavedWindow] = []
                for s in want {  // same title first
                    if let t = s.title, !t.isEmpty, let i = have.firstIndex(where: { (axAttr($0, kAXTitleAttribute) as? String) == t }) {
                        pairs.append((s, have.remove(at: i)))
                    } else { rest.append(s) }
                }
                for s in rest { if !have.isEmpty { pairs.append((s, have.removeFirst())) } else if pass == 1 { missed.append("\(a.name) window on Desktop \(d)") } }
                for (s, w) in pairs { setFrame(w, CGRect(x: s.x, y: s.y, width: s.w, height: s.h)) }
                if pass == 1 { placed += pairs.count }
            }
        }
    }

    goToSpace(spaceFor(max(1, min(snap.activeDesktop, desktops.count))))

    if !missed.isEmpty {
        notes.append("Couldn’t place: " + missed.joined(separator: "; ") + ".\nmacOS opens an app’s windows on one desktop, so if an app had windows on several desktops, only its main desktop gets them.")
    }
    if !notes.isEmpty { alert("Restored “\(name)” (\(placed) windows)", notes.joined(separator: "\n\n")) }
}

// MARK: - Main window (shown when the app is clicked)

/// One dialog: pick a saved layout and Restore it (default — just press Return),
/// or save what's on screen now.
func showMenu() {
    activateSelf()
    let names = savedNames()
    let a = NSAlert()
    a.messageText = "Desktop Snapshot"
    if names.isEmpty {
        a.informativeText = "No layouts saved yet. Set up your desktops and apps the way you like, then save them here."
        a.addButton(withTitle: "Save Current Layout…")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        startSave()
        return
    }
    a.informativeText = "Bring back a saved layout, or save what’s on screen now.\nHold Esc during a restore to stop it."
    let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
    pop.addItems(withTitles: names)
    if let l = lastName, names.contains(l) { pop.selectItem(withTitle: l) }
    a.accessoryView = pop
    a.addButton(withTitle: "Restore")                 // Return
    a.addButton(withTitle: "Save Current Layout…")
    a.addButton(withTitle: "Cancel")                  // Esc
    switch a.runModal() {
    case .alertFirstButtonReturn:
        guard ensureAccessibility(), let n = pop.titleOfSelectedItem else { return }
        restore(name: n)
    case .alertSecondButtonReturn:
        startSave()
    default:
        return
    }
}

func startSave() {
    guard ensureAccessibility(),
          let n = askName(title: "Save this desktop layout",
                          message: "Give it a name (pick an existing one to replace it).",
                          button: "Save", editable: true) else { return }
    save(name: n)
}

// MARK: - Entry point

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        var args = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn") && !$0.hasPrefix("-NS") }
        if args.isEmpty { showMenu(); NSApp.terminate(nil); return }
        let cmd = args.removeFirst().lowercased()
        if let i = args.firstIndex(of: "--quiet") { quiet = true; args.remove(at: i) }
        var name: String? = args.isEmpty ? nil : args.joined(separator: " ")

        switch cmd {
        case "list":
            print(savedNames().joined(separator: "\n"))
        case "save":
            guard ensureAccessibility() else { break }
            if name == nil {
                name = askName(title: "Save this desktop layout",
                               message: "Give it a name (pick an existing one to replace it).",
                               button: "Save", editable: true)
            }
            if let n = name { save(name: n) }
        case "restore":
            guard ensureAccessibility() else { break }
            let names = savedNames()
            if names.isEmpty { alert("Nothing saved yet", "Save a layout first."); break }
            if name == nil { name = (lastName.flatMap { names.contains($0) ? $0 : nil }) ?? names[0] }
            if let n = name { restore(name: n) }
        default:
            print("usage: DesktopSnapshot save|restore|list [name]")
        }
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
