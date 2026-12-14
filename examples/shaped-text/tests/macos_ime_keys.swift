// Native macOS helper for native_ime_probe.py (#183): selects an installed
// Japanese input mode through Text Input Sources, reports the real
// TISInputSourceID, finds the fixture's window, and posts HID-level CGEvent
// mouse and key events, so the OS input method (not SDL injection) composes.
//
//   swift macos_ime_keys.swift current
//   swift macos_ime_keys.swift select-japanese
//   swift macos_ime_keys.swift select <input-source-id>
//   swift macos_ime_keys.swift window <pid>          -> WINDOW x y w h
//   swift macos_ime_keys.swift activate <pid>
//   swift macos_ime_keys.swift click <x> <y>         (global points)
//   swift macos_ime_keys.swift keys n i h o n g o return
//   swift macos_ime_keys.swift trust                 -> TRUST post=<b> ax=<b>
//   swift macos_ime_keys.swift others <pid>          -> OTHER num layer owner x y w h
//   swift macos_ime_keys.swift diffbox <a.png> <b.png> <min_y> -> DIFFBOX x y w h pixels=N scale=S (points)
import AppKit
import ApplicationServices
import Carbon
import ImageIO

func sourceID(_ s: TISInputSource) -> String {
    guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return "?" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

func boolProp(_ s: TISInputSource, _ key: CFString) -> Bool {
    guard let p = TISGetInputSourceProperty(s, key) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
}

func current() -> String { sourceID(TISCopyCurrentKeyboardInputSource().takeRetainedValue()) }

func allSources() -> [TISInputSource] {
    (TISCreateInputSourceList(nil, true).takeRetainedValue() as NSArray) as! [TISInputSource]
}

func strProp(_ s: TISInputSource, _ key: CFString) -> String {
    guard let p = TISGetInputSourceProperty(s, key) else { return "" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

// Selecting an input mode (e.g. ...RomajiTyping.Japanese) needs its parent
// input method enabled first: TISEnableInputSource on the mode itself can
// fail with paramErr (-50). Enable and select the parent, then the mode;
// every status is printed so a failure is diagnosable.
func select(_ id: String) -> Int32 {
    let all = allSources()
    guard let src = all.first(where: { sourceID($0) == id }) else {
        print("TIS missing id=\(id)"); return 2
    }
    let bundle = strProp(src, kTISPropertyBundleID)
    let type = strProp(src, kTISPropertyInputSourceType)
    print("TIS target id=\(id) type=\(type) bundle=\(bundle) enabled=\(boolProp(src, kTISPropertyInputSourceIsEnabled)) selectable=\(boolProp(src, kTISPropertyInputSourceIsSelectCapable))")
    if type == (kTISTypeKeyboardInputMode as String) {
        for parent in all where strProp(parent, kTISPropertyBundleID) == bundle && sourceID(parent) != id &&
            strProp(parent, kTISPropertyInputSourceType) != (kTISTypeKeyboardInputMode as String) {
            if !boolProp(parent, kTISPropertyInputSourceIsEnabled) {
                print("TIS enable parent=\(sourceID(parent)) status=\(TISEnableInputSource(parent))")
            }
            if boolProp(parent, kTISPropertyInputSourceIsSelectCapable) {
                print("TIS select parent=\(sourceID(parent)) status=\(TISSelectInputSource(parent))")
            }
        }
    }
    if !boolProp(src, kTISPropertyInputSourceIsEnabled) {
        print("TIS enable id=\(id) status=\(TISEnableInputSource(src))")
    }
    var st = TISSelectInputSource(src)
    Thread.sleep(forTimeInterval: 0.5)
    if current() != id {
        // Re-read the list: enabling can create the selectable instance.
        if let fresh = allSources().first(where: { sourceID($0) == id }) {
            st = TISSelectInputSource(fresh)
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
    let now = current()
    print("TIS select id=\(id) status=\(st) current=\(now)")
    return now == id ? 0 : 3
}

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
    "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38,
    "k": 40, "n": 45, "m": 46, "return": 36, "space": 49, "escape": 53, "delete": 51,
    "left": 123, "right": 124, "kana": 104, "eisu": 102,
]

let args = CommandLine.arguments.dropFirst()
guard let cmd = args.first else { print("usage: see header"); exit(2) }
let rest = Array(args.dropFirst())
switch cmd {
case "trust":
    print("TRUST post=\(CGPreflightPostEventAccess()) ax=\(AXIsProcessTrusted())")
case "current":
    print("TIS current=\(current())")
case "list":
    for s in allSources() where boolProp(s, kTISPropertyInputSourceIsSelectCapable) {
        print("TIS source id=\(sourceID(s)) enabled=\(boolProp(s, kTISPropertyInputSourceIsEnabled))")
    }
case "select":
    exit(select(rest[0]))
case "select-japanese":
    // The Romaji-typing Hiragana mode of the built-in Japanese input method.
    let ids = ["com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese",
               "com.apple.inputmethod.Kotoeri.Japanese"]
    for id in ids where allSources().contains(where: { sourceID($0) == id }) {
        exit(select(id))
    }
    print("TIS missing japanese (looked for \(ids))")
    exit(2)
case "window":
    let pid = Int32(rest[0])!
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    for w in info where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = w[kCGWindowBounds as String] as! [String: CGFloat]
        print("WINDOW \(b["X"]!) \(b["Y"]!) \(b["Width"]!) \(b["Height"]!)")
        exit(0)
    }
    print("WINDOW none"); exit(2)
case "others":
    // On-screen windows not owned by <pid>: input-method panels appear here.
    let pid = Int32(rest[0])!
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    for w in info where (w[kCGWindowOwnerPID as String] as? Int32) != pid {
        let b = w[kCGWindowBounds as String] as! [String: CGFloat]
        let owner = (w[kCGWindowOwnerName as String] as? String ?? "?").replacingOccurrences(of: " ", with: "_")
        let num = w[kCGWindowNumber as String] as? Int ?? 0
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        print("OTHER \(num) \(layer) \(owner) \(b["X"]!) \(b["Y"]!) \(b["Width"]!) \(b["Height"]!)")
    }
case "diffbox":
    // diffbox <before.png> <after.png> <min_y_points>: the bounding box, in
    // screen points, of pixels that changed below min_y. Input-method panels
    // are not in CGWindowList on hosted macOS 15, so a before/after
    // screenshot diff is the device-geometry measurement.
    func load(_ path: String) -> (CGImage, [UInt8])? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let ctx = CGContext(data: &buf, width: img.width, height: img.height, bitsPerComponent: 8,
                            bytesPerRow: img.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return (img, buf)
    }
    guard let (a, pa) = load(rest[0]), let (b, pb) = load(rest[1]), a.width == b.width, a.height == b.height else {
        print("DIFFBOX error"); exit(1)
    }
    let scale = Double(a.width) / Double(CGDisplayBounds(CGMainDisplayID()).width)
    let minRow = Int(Double(rest[2])! * scale)
    var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1, n = 0
    for y in max(minRow, 0) ..< a.height {
        for x in 0 ..< a.width {
            let i = (y * a.width + x) * 4
            let d = max(abs(Int(pa[i]) - Int(pb[i])), abs(Int(pa[i + 1]) - Int(pb[i + 1])), abs(Int(pa[i + 2]) - Int(pb[i + 2])))
            if d > 24 {
                n += 1
                x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x); y1 = max(y1, y)
            }
        }
    }
    if n == 0 { print("DIFFBOX none scale=\(scale)"); exit(0) }
    print("DIFFBOX \(Double(x0) / scale) \(Double(y0) / scale) \(Double(x1 - x0 + 1) / scale) \(Double(y1 - y0 + 1) / scale) pixels=\(n) scale=\(scale)")
case "activate":
    let pid = Int32(rest[0])!
    var ok = NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows]) ?? false
    var via = "activate"
    // Another app in front (on a self-hosted runner, the Terminal running the
    // runner) may refuse a background activation; System Events can still
    // raise the fixture when this process may control it.
    if !ok || NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"System Events\" to set frontmost of (first process whose unix id is \(pid)) to true"]
        try? p.run()
        p.waitUntilExit()
        via = "system-events"
        for _ in 0..<20 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        ok = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
    print("ACTIVATE \(ok) via=\(via)")
case "click":
    let p = CGPoint(x: Double(rest[0])!, y: Double(rest[1])!)
    for t in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: t, mouseCursorPosition: p, mouseButton: .left)!.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.08)
    }
    print("CLICK \(p.x) \(p.y)")
case "keys":
    for name in rest {
        guard let code = keyCodes[name] else { print("KEY unknown \(name)"); exit(2) }
        for down in [true, false] {
            CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.06)
        }
        Thread.sleep(forTimeInterval: 0.15)
    }
    print("KEYS \(rest.joined(separator: " "))")
default:
    print("unknown command \(cmd)"); exit(2)
}
