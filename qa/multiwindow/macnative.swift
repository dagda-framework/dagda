// Native macOS helper, copied from verify/v050-mac-desktop and extended for the
// v0.7.0 multiwindow QA (#180, PR #225): axwin, ax-close, quit, End/Home keys.
// Verification-only; never merged. Compile once: swiftc -O macnative.swift -o macnative
//
// Everything that touches the OS goes through real system APIs:
//   Text Input Sources (TIS) for the keyboard input source,
//   CGEvent posted at the HID event tap for keys and clicks (the same path a
//   hardware keyboard takes, so the active input method sees every key),
//   CGWindowList for on-screen window geometry (including IME panels), and
//   the Accessibility API as an external client for reading native panels.
//
// Commands (all print one JSON object or JSON lines on stdout):
//   env                         trust flags, current input source, frontmost app
//   tis-list                    every installed keyboard input source
//   tis-current                 current keyboard input source id
//   tis-enable <id>...          TISEnableInputSource for each id
//   tis-select <id>             TISSelectInputSource, then report the current id
//   front                       frontmost application pid/bundle
//   activate <pid>              NSRunningApplication.activate; if macOS refuses
//                               (cooperative activation), a real HID click on the
//                               pid's own title bar, after checking via CGWindowList
//                               that the topmost window at that point is the pid's
//   windows [pid]               on-screen windows (all owners, or one pid)
//   keys --pid P <spec>...      post keys; refuses unless pid P is frontmost
//                               spec: n, return, space, escape, tab, cmd+o,
//                               cmd+shift+g, text:<unicode string>, sleep:<ms>
//   click --pid P <x> <y>       left click at global point (refuses unless P front)
//   ax <pid> [depth]            Accessibility tree of the app's windows
//   ax-press <pid> <title>      AXPress the first button with that title
//   input-menu <title>          open the menu bar input menu (TextInputMenuAgent's
//                               extras item) via AX and press the item <title>
//   tis-japanese --pid P        select Kotoeri Romaji Japanese, trying each
//                               legitimate route in turn and recording each
//                               OSStatus and the resulting current source
import AppKit
import ApplicationServices
import Carbon
import Foundation

func emit(_ obj: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    fflush(stdout)
}

func fail(_ msg: String, _ code: Int32 = 2) -> Never {
    emit(["error": msg])
    exit(code)
}

// MARK: Text Input Sources

func tisString(_ s: TISInputSource, _ key: CFString) -> String? {
    guard let p = TISGetInputSourceProperty(s, key) else { return nil }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

func tisBool(_ s: TISInputSource, _ key: CFString) -> Bool {
    guard let p = TISGetInputSourceProperty(s, key) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
}

func allSources() -> [TISInputSource] {
    (TISCreateInputSourceList(nil, true).takeRetainedValue() as NSArray) as! [TISInputSource]
}

func describe(_ s: TISInputSource) -> [String: Any] {
    [
        "id": tisString(s, kTISPropertyInputSourceID) ?? "?",
        "name": tisString(s, kTISPropertyLocalizedName) ?? "?",
        "category": tisString(s, kTISPropertyInputSourceCategory) ?? "?",
        "type": tisString(s, kTISPropertyInputSourceType) ?? "?",
        "bundle": tisString(s, kTISPropertyBundleID) ?? "",
        "mode": tisString(s, kTISPropertyInputModeID) ?? "",
        "enabled": tisBool(s, kTISPropertyInputSourceIsEnabled),
        "selectable": tisBool(s, kTISPropertyInputSourceIsSelectCapable),
        "selected": tisBool(s, kTISPropertyInputSourceIsSelected),
    ]
}

func currentSource() -> [String: Any] {
    describe(TISCopyCurrentKeyboardInputSource().takeRetainedValue())
}

func source(_ id: String) -> TISInputSource? {
    allSources().first { tisString($0, kTISPropertyInputSourceID) == id }
}

// MARK: Apps and windows

func frontmost() -> [String: Any] {
    guard let app = NSWorkspace.shared.frontmostApplication else { return ["pid": -1] }
    return ["pid": Int(app.processIdentifier), "bundle": app.bundleIdentifier ?? "", "name": app.localizedName ?? ""]
}

func frontPid() -> Int32 {
    // NSWorkspace caches until the run loop spins; spin it briefly.
    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    return NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
}

func windows(_ pid: Int32?) -> [[String: Any]] {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    var out: [[String: Any]] = []
    for w in list {
        let owner = (w[kCGWindowOwnerPID as String] as? Int) ?? -1
        if let pid = pid, owner != Int(pid) { continue }
        let b = (w[kCGWindowBounds as String] as? [String: Any]) ?? [:]
        out.append([
            "id": (w[kCGWindowNumber as String] as? Int) ?? -1,
            "pid": owner,
            "owner": (w[kCGWindowOwnerName as String] as? String) ?? "",
            "name": (w[kCGWindowName as String] as? String) ?? "",
            "layer": (w[kCGWindowLayer as String] as? Int) ?? 0,
            "alpha": (w[kCGWindowAlpha as String] as? Double) ?? 1,
            "x": (b["X"] as? Double) ?? 0, "y": (b["Y"] as? Double) ?? 0,
            "w": (b["Width"] as? Double) ?? 0, "h": (b["Height"] as? Double) ?? 0,
        ])
    }
    return out
}

// MARK: Keyboard and mouse (HID event tap)

let keycodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
    "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53,
    "left": 123, "right": 124, "down": 125, "up": 126, "kana": 104, "eisu": 102,
    "end": 119, "home": 115,
]
let modKeys: [(String, CGKeyCode, CGEventFlags)] = [
    ("cmd", 55, .maskCommand), ("shift", 56, .maskShift), ("alt", 58, .maskAlternate), ("ctrl", 59, .maskControl),
]
// MACNATIVE_EVENT_SOURCE=hid uses a HID-system-state source; default nil, which is
// what a plain CGEventCreateKeyboardEvent(NULL, ...) gives.
let hid: CGEventSource? = ProcessInfo.processInfo.environment["MACNATIVE_EVENT_SOURCE"] == "hid"
    ? CGEventSource(stateID: .hidSystemState) : nil

func post(_ ev: CGEvent?) {
    guard let ev = ev else { fail("CGEvent creation returned NULL") }
    ev.post(tap: .cghidEventTap)
}

func requireFront(_ pid: Int32, _ what: String) {
    let f = frontPid()
    if f != pid { fail("refusing to post \(what): frontmost pid \(f) is not \(pid)", 3) }
}

func pressKey(_ spec: String) {
    var parts = spec.lowercased().split(separator: "+").map(String.init)
    let keyName = parts.removeLast()
    guard let code = keycodes[keyName] else { fail("unknown key \(spec)") }
    var held: CGEventFlags = []
    var down: [(CGKeyCode, CGEventFlags)] = []
    for (name, mcode, flag) in modKeys where parts.contains(name) {
        held.insert(flag)
        let e = CGEvent(keyboardEventSource: hid, virtualKey: mcode, keyDown: true)
        e?.type = .flagsChanged
        e?.flags = held
        post(e)
        down.append((mcode, flag))
        usleep(30_000)
    }
    let kd = CGEvent(keyboardEventSource: hid, virtualKey: code, keyDown: true)
    kd?.flags = held
    post(kd)
    usleep(30_000)
    let ku = CGEvent(keyboardEventSource: hid, virtualKey: code, keyDown: false)
    ku?.flags = held
    post(ku)
    usleep(30_000)
    for (mcode, flag) in down.reversed() {
        held.remove(flag)
        let e = CGEvent(keyboardEventSource: hid, virtualKey: mcode, keyDown: false)
        e?.type = .flagsChanged
        e?.flags = held
        post(e)
        usleep(30_000)
    }
}

func typeText(_ text: String) {
    // Unicode keyboard events: for plain Latin text into panels, never for IME input.
    for ch in text {
        let units = Array(String(ch).utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: hid, virtualKey: 0, keyDown: down)
            units.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress) }
            post(e)
            usleep(15_000)
        }
    }
}

func click(_ x: Double, _ y: Double) {
    let p = CGPoint(x: x, y: y)
    post(CGEvent(mouseEventSource: hid, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    usleep(80_000)
    post(CGEvent(mouseEventSource: hid, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left))
    usleep(60_000)
    post(CGEvent(mouseEventSource: hid, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left))
}

// MARK: Accessibility (external client)

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
}

func axNode(_ el: AXUIElement, _ depth: Int) -> [String: Any] {
    var n: [String: Any] = [:]
    for key in ["AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXIdentifier", "AXRoleDescription"] {
        if let s = axAttr(el, key) as? String, !s.isEmpty { n[key] = s }
    }
    if let v = axAttr(el, "AXValue") {
        if let s = v as? String { n["AXValue"] = String(s.prefix(300)) } else if let num = v as? NSNumber { n["AXValue"] = num }
    }
    if let pv = axAttr(el, "AXPosition"), CFGetTypeID(pv) == AXValueGetTypeID() {
        var pt = CGPoint.zero
        AXValueGetValue(pv as! AXValue, .cgPoint, &pt)
        n["pos"] = [pt.x, pt.y]
    }
    if let sv = axAttr(el, "AXSize"), CFGetTypeID(sv) == AXValueGetTypeID() {
        var sz = CGSize.zero
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        n["size"] = [sz.width, sz.height]
    }
    if depth > 0, let kids = axAttr(el, "AXChildren") as? [AXUIElement], !kids.isEmpty {
        n["children"] = kids.prefix(80).map { axNode($0, depth - 1) }
    }
    return n
}

func axFindButton(_ el: AXUIElement, _ title: String, _ depth: Int) -> AXUIElement? {
    if (axAttr(el, "AXRole") as? String) == "AXButton", (axAttr(el, "AXTitle") as? String) == title { return el }
    guard depth > 0, let kids = axAttr(el, "AXChildren") as? [AXUIElement] else { return nil }
    for k in kids { if let f = axFindButton(k, title, depth - 1) { return f } }
    return nil
}

// MARK: Japanese input selection

let romajiMode = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
let parents = ["com.apple.inputmethod.Kotoeri.RomajiTyping", "com.apple.inputmethod.Kotoeri.KanaTyping"]
let modes = [romajiMode, "com.apple.inputmethod.Kotoeri.KanaTyping.Japanese"]

func settle() -> String {
    RunLoop.current.run(until: Date().addingTimeInterval(0.6))
    return currentSource()["id"] as? String ?? "?"
}

func kotoeriState() -> [[String: Any]] {
    allSources().filter { (tisString($0, kTISPropertyInputSourceID) ?? "").contains("Kotoeri") }.map(describe)
}

func selectJapanese(pid: Int32) -> [String: Any] {
    var tries: [[String: Any]] = []
    func done() -> Bool { (currentSource()["id"] as? String) == romajiMode }
    func record(_ route: String, _ status: OSStatus?) {
        var t: [String: Any] = ["route": route, "current": settle(), "front_pid": Int(frontPid())]
        if let st = status { t["status"] = Int(st) }
        tries.append(t)
    }
    let before = kotoeriState()
    for id in parents + modes {
        if let s = source(id) { record("enable \(id)", TISEnableInputSource(s)) }
    }
    if let m = source(romajiMode) { record("select mode", TISSelectInputSource(m)) }
    if !done(), let p = source(parents[0]), let m = source(romajiMode) {
        record("select parent", TISSelectInputSource(p))
        if !done() { record("select mode after parent", TISSelectInputSource(m)) }
    }
    if !done() {
        // Register with the window server without taking focus, then retry.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        if let m = source(romajiMode) { record("select mode as NSApplication(.prohibited)", TISSelectInputSource(m)) }
    }
    if !done() && frontPid() == pid {
        pressKey("kana")  // JIS kana key, kVK_JIS_Kana, at the HID tap
        record("JIS kana key (keycode 104) at HID tap", nil)
    }
    if !done() && frontPid() == pid {
        pressKey("ctrl+space")
        record("ctrl+space at HID tap", nil)
    }
    return ["target": romajiMode, "selected": done(), "tries": tries, "kotoeri_before": before,
            "kotoeri_after": kotoeriState(), "current": currentSource(), "front": frontmost()]
}

// MARK: Main

var args = Array(CommandLine.arguments.dropFirst())
guard !args.isEmpty else { fail("usage: see header") }
let cmd = args.removeFirst()

func takePid() -> Int32 {
    guard args.count >= 2, args[0] == "--pid", let p = Int32(args[1]) else { fail("\(cmd) needs --pid P") }
    args.removeFirst(2)
    return p
}

switch cmd {
case "env":
    let pi = ProcessInfo.processInfo
    emit([
        "os": pi.operatingSystemVersionString,
        "ax_trusted": AXIsProcessTrusted(),
        "post_event_access": CGPreflightPostEventAccess(),
        "listen_event_access": CGPreflightListenEventAccess(),
        "screen_capture_access": CGPreflightScreenCaptureAccess(),
        "input_source": currentSource(),
        "frontmost": frontmost(),
        "screens": NSScreen.screens.map { ["frame": [$0.frame.origin.x, $0.frame.origin.y, $0.frame.width, $0.frame.height], "scale": $0.backingScaleFactor] },
    ])
case "tis-list":
    emit(["sources": allSources().map(describe).filter { ($0["category"] as? String) == (kTISCategoryKeyboardInputSource as String) }])
case "tis-current":
    emit(currentSource())
case "tis-enable":
    var res: [[String: Any]] = []
    for id in args {
        guard let s = source(id) else { res.append(["id": id, "status": "missing"]); continue }
        let st = TISEnableInputSource(s)
        res.append(["id": id, "status": Int(st), "enabled": tisBool(s, kTISPropertyInputSourceIsEnabled)])
    }
    emit(["enable": res])
case "tis-select":
    guard let id = args.first, let s = source(id) else { fail("tis-select: missing input source \(args.first ?? "")") }
    let st = TISSelectInputSource(s)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    emit(["requested": id, "status": Int(st), "current": currentSource()])
case "tis-japanese":
    let pid = takePid()
    let r = selectJapanese(pid: pid)
    emit(r)
    exit((r["selected"] as? Bool) == true ? 0 : 4)
case "input-menu":
    guard let title = args.first else { fail("input-menu <title>") }
    guard let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextInputMenuAgent").first
        ?? NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == "TextInputMenuAgent" }) else { fail("TextInputMenuAgent not running") }
    let app = AXUIElementCreateApplication(agent.processIdentifier)
    guard let extras = axAttr(app, "AXExtrasMenuBar"), CFGetTypeID(extras) == AXUIElementGetTypeID() else { fail("no AXExtrasMenuBar on TextInputMenuAgent") }
    let items = (axAttr(extras as! AXUIElement, "AXChildren") as? [AXUIElement]) ?? []
    guard let item = items.first else { fail("input menu extra not found") }
    let open = AXUIElementPerformAction(item, kAXPressAction as CFString)
    RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    func find(_ el: AXUIElement, _ depth: Int) -> AXUIElement? {
        if (axAttr(el, "AXRole") as? String) == "AXMenuItem", (axAttr(el, "AXTitle") as? String) == title { return el }
        guard depth > 0, let kids = axAttr(el, "AXChildren") as? [AXUIElement] else { return nil }
        for k in kids { if let f = find(k, depth - 1) { return f } }
        return nil
    }
    guard let target = find(item, 6) else {
        _ = AXUIElementPerformAction(item, "AXCancel" as CFString)
        fail("menu item \(title) not found (open status \(open.rawValue))")
    }
    let st = AXUIElementPerformAction(target, kAXPressAction as CFString)
    emit(["input_menu_open": Int(open.rawValue), "pressed": title, "status": Int(st.rawValue), "current": settle(), "front": frontmost()])
case "front":
    emit(frontmost())
case "activate":
    guard let p = Int32(args.first ?? ""), let app = NSRunningApplication(processIdentifier: p) else { fail("activate: no such pid") }
    let ok = app.activate(options: [.activateAllWindows])
    var waited = 0
    while frontPid() != p && waited < 20 { usleep(100_000); waited += 1 }
    var route = "NSRunningApplication.activate"
    if frontPid() != p {
        let all = windows(nil)
        if let w = all.first(where: { ($0["pid"] as! Int) == Int(p) && ($0["layer"] as! Int) == 0 && ($0["w"] as! Double) > 100 }) {
            let x = (w["x"] as! Double) + (w["w"] as! Double) / 2, y = (w["y"] as! Double) + 12
            let top = all.first { ($0["layer"] as! Int) == 0 && x >= ($0["x"] as! Double) && x < ($0["x"] as! Double) + ($0["w"] as! Double)
                && y >= ($0["y"] as! Double) && y < ($0["y"] as! Double) + ($0["h"] as! Double) }
            if let top = top, (top["pid"] as! Int) == Int(p) {
                click(x, y)
                route = "HID click on own title bar at (\(x), \(y))"
                waited = 0
                while frontPid() != p && waited < 30 { usleep(100_000); waited += 1 }
            } else {
                route = "activation refused; title bar covered by \(String(describing: top))"
            }
        }
    }
    emit(["activate": Int(p), "requested_ok": ok, "route": route, "front": frontmost()])
case "windows":
    emit(["windows": windows(args.first.flatMap { Int32($0) })])
case "keys":
    let pid = takePid()
    for spec in args {
        if spec.hasPrefix("sleep:") { usleep(UInt32(Int(spec.dropFirst(6)) ?? 0) * 1000); continue }
        requireFront(pid, spec)
        if spec.hasPrefix("text:") { typeText(String(spec.dropFirst(5))) } else { pressKey(spec) }
        usleep(60_000)
    }
    emit(["posted": args, "tap": "cghidEventTap", "source": hid == nil ? "nil" : "hidSystemState", "front": frontmost()])
case "click":
    let pid = takePid()
    guard args.count == 2, let x = Double(args[0]), let y = Double(args[1]) else { fail("click --pid P x y") }
    requireFront(pid, "click")
    click(x, y)
    emit(["clicked": [x, y], "tap": "cghidEventTap"])
case "drag":
    // Left-button drag at the HID tap (down, dragged steps, up), e.g. a title bar.
    let pid = takePid()
    guard args.count == 4, let x1 = Double(args[0]), let y1 = Double(args[1]), let x2 = Double(args[2]), let y2 = Double(args[3]) else { fail("drag --pid P x1 y1 x2 y2") }
    requireFront(pid, "drag")
    let a = CGPoint(x: x1, y: y1)
    post(CGEvent(mouseEventSource: hid, mouseType: .mouseMoved, mouseCursorPosition: a, mouseButton: .left))
    usleep(100_000)
    post(CGEvent(mouseEventSource: hid, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
    usleep(150_000)
    for i in 1...20 {
        let t = Double(i) / 20
        post(CGEvent(mouseEventSource: hid, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: x1 + (x2 - x1) * t, y: y1 + (y2 - y1) * t), mouseButton: .left))
        usleep(25_000)
    }
    usleep(150_000)
    post(CGEvent(mouseEventSource: hid, mouseType: .leftMouseUp, mouseCursorPosition: CGPoint(x: x2, y: y2), mouseButton: .left))
    emit(["dragged": [x1, y1, x2, y2], "tap": "cghidEventTap"])
case "ax":
    guard let p = Int32(args.first ?? "") else { fail("ax <pid> [depth]") }
    let depth = args.count > 1 ? Int(args[1]) ?? 10 : 10
    let app = AXUIElementCreateApplication(p)
    let wins = (axAttr(app, "AXWindows") as? [AXUIElement]) ?? []
    emit(["pid": Int(p), "trusted": AXIsProcessTrusted(), "windows": wins.map { axNode($0, depth) }])
case "axwin":
    // Every AX window of the app with geometry, main/focused state and its
    // close button, plus the app's AXFocusedWindow and the frontmost pid.
    guard let p = Int32(args.first ?? "") else { fail("axwin <pid>") }
    let app = AXUIElementCreateApplication(p)
    func rect(_ el: AXUIElement) -> [Double] {
        var pt = CGPoint.zero, sz = CGSize.zero
        if let pv = axAttr(el, "AXPosition"), CFGetTypeID(pv) == AXValueGetTypeID() { AXValueGetValue(pv as! AXValue, .cgPoint, &pt) }
        if let sv = axAttr(el, "AXSize"), CFGetTypeID(sv) == AXValueGetTypeID() { AXValueGetValue(sv as! AXValue, .cgSize, &sz) }
        return [pt.x, pt.y, sz.width, sz.height]
    }
    let wins = (axAttr(app, "AXWindows") as? [AXUIElement]) ?? []
    var out: [[String: Any]] = []
    for w in wins {
        var d: [String: Any] = ["title": (axAttr(w, "AXTitle") as? String) ?? "", "frame": rect(w),
                                "main": (axAttr(w, "AXMain") as? Bool) ?? false, "focused": (axAttr(w, "AXFocused") as? Bool) ?? false,
                                "minimized": (axAttr(w, "AXMinimized") as? Bool) ?? false, "subrole": (axAttr(w, "AXSubrole") as? String) ?? ""]
        if let cb = axAttr(w, "AXCloseButton"), CFGetTypeID(cb) == AXUIElementGetTypeID() { d["close"] = rect(cb as! AXUIElement) }
        out.append(d)
    }
    var focusedTitle: Any = NSNull()
    if let fw = axAttr(app, "AXFocusedWindow"), CFGetTypeID(fw) == AXUIElementGetTypeID() {
        focusedTitle = (axAttr(fw as! AXUIElement, "AXTitle") as? String) ?? ""
    }
    emit(["pid": Int(p), "trusted": AXIsProcessTrusted(), "windows": out, "focused_window": focusedTitle,
          "app_frontmost": (axAttr(app, "AXFrontmost") as? Bool) ?? false, "front": frontmost()])
case "ax-close":
    // AXPress on the window's own close button (the fallback when a HID click
    // on it did not close the window; the caller records which route ran).
    guard args.count == 2, let p = Int32(args[0]) else { fail("ax-close <pid> <title>") }
    let app = AXUIElementCreateApplication(p)
    for w in (axAttr(app, "AXWindows") as? [AXUIElement]) ?? [] where (axAttr(w, "AXTitle") as? String) == args[1] {
        guard let cb = axAttr(w, "AXCloseButton"), CFGetTypeID(cb) == AXUIElementGetTypeID() else { fail("ax-close: no close button") }
        emit(["closed": args[1], "status": Int(AXUIElementPerformAction(cb as! AXUIElement, kAXPressAction as CFString).rawValue)])
        exit(0)
    }
    fail("ax-close: no window titled \(args[1])")
case "quit":
    // The quit Apple Event (kAEQuitApplication), as Dock > Quit sends it.
    guard let p = Int32(args.first ?? ""), let app = NSRunningApplication(processIdentifier: p) else { fail("quit: no such pid") }
    emit(["quit": Int(p), "requested_ok": app.terminate()])
case "ax-press":
    guard args.count == 2, let p = Int32(args[0]) else { fail("ax-press <pid> <title>") }
    let app = AXUIElementCreateApplication(p)
    let wins = (axAttr(app, "AXWindows") as? [AXUIElement]) ?? []
    for w in wins {
        if let b = axFindButton(w, args[1], 14) {
            emit(["pressed": args[1], "status": Int(AXUIElementPerformAction(b, kAXPressAction as CFString).rawValue)])
            exit(0)
        }
    }
    fail("ax-press: no button titled \(args[1])")
default:
    fail("unknown command \(cmd)")
}
