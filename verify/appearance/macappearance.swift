// macOS appearance helper for #170 acceptance (verification only).
//   get                      -> JSON: AppleInterfaceStyle default, NSApp effective appearance
//   set-osascript dark|light -> System Events "appearance preferences" (the Settings path)
//   set-defaults dark|light  -> defaults AppleInterfaceStyle + AppleInterfaceThemeChangedNotification
//   font                     -> JSON: system UI font name, family and file URL (Core Text)
import AppKit
import CoreText
import Foundation

func emit(_ obj: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

func state() -> [String: Any] {
    let style = UserDefaults(suiteName: UserDefaults.globalDomain)?.string(forKey: "AppleInterfaceStyle")
        ?? (CFPreferencesCopyAppValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication) as? String)
    _ = NSApplication.shared
    let eff = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])?.rawValue ?? "?"
    let rmPref = CFPreferencesCopyAppValue("reduceMotion" as CFString, "com.apple.universalaccess" as CFString)
    let rmWorkspace = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    return ["AppleInterfaceStyle": style ?? "(unset)", "effective": eff,
            "reduce_motion_pref": rmPref.map { "\($0)" } ?? "(unset)",
            "reduced_motion": rmWorkspace,
            "scheme": eff == NSAppearance.Name.darkAqua.rawValue ? "dark" : "light"]
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else { print("usage: get|set-osascript|set-defaults|font"); exit(2) }
switch cmd {
case "get":
    emit(state())
case "set-osascript":
    let dark = args.count > 1 && args[1] == "dark"
    let src = "tell application \"System Events\" to tell appearance preferences to set dark mode to \(dark)"
    var err: NSDictionary?
    let ok = NSAppleScript(source: src)?.executeAndReturnError(&err) != nil
    emit(["route": "osascript", "requested": dark ? "dark" : "light", "ok": ok,
          "error": err.map { "\($0)" } ?? ""])
    exit(ok ? 0 : 1)
case "set-defaults":
    let dark = args.count > 1 && args[1] == "dark"
    CFPreferencesSetAppValue("AppleInterfaceStyle" as CFString, dark ? ("Dark" as CFString) : nil,
                             kCFPreferencesAnyApplication)
    let synced = CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
    DistributedNotificationCenter.default().postNotificationName(
        NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil, userInfo: nil,
        deliverImmediately: true)
    emit(["route": "defaults+notification", "requested": dark ? "dark" : "light", "synced": synced])
case "font":
    let f = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    let ct = f as CTFont
    let url = CTFontCopyAttribute(ct, kCTFontURLAttribute) as? URL
    let traits = CTFontGetSymbolicTraits(ct)
    emit(["source": "NSFont.systemFont + Core Text",
          "postscript": CTFontCopyPostScriptName(ct) as String,
          "family": CTFontCopyFamilyName(ct) as String,
          "full_name": CTFontCopyFullName(ct) as String,
          "style": (CTFontCopyName(ct, kCTFontStyleNameKey) as String?) ?? "",
          "bold": traits.contains(.traitBold), "size": f.pointSize,
          "file": url?.path ?? ""])
case "window":
    // window <pid>: the on-screen bounds (points) of that process's largest layer-0 window
    let pid = Int32(args[1])!
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
    var best: [String: CGFloat]? = nil
    for w in info where (w[kCGWindowOwnerPID as String] as? Int32) == pid && (w[kCGWindowLayer as String] as? Int) == 0 {
        let b = w[kCGWindowBounds as String] as! [String: CGFloat]
        if best == nil || b["Width"]! * b["Height"]! > best!["Width"]! * best!["Height"]! { best = b }
    }
    let scale = NSScreen.main?.backingScaleFactor ?? 1
    if let b = best { emit(["x": b["X"]!, "y": b["Y"]!, "w": b["Width"]!, "h": b["Height"]!, "scale": scale, "title_bar": 28]) }
    else { emit(["none": true]) }
default:
    print("unknown \(cmd)"); exit(2)
}
