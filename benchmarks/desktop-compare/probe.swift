// Measure a macOS app bundle from outside, the same way for every framework.
//
//   probe launch APP.app [TIMEOUT_S] [WINDOWS] [KEY=VALUE ...]
//                                      open the bundle with BENCH_WINDOWS=WINDOWS (default 1)
//                                      and each KEY=VALUE in its environment, wait for that
//                                      many on-screen windows
//   probe tree PID                     memory and CPU of PID and every process it is responsible for
//   probe stop PID                     SIGTERM the tree, then SIGKILL what is left after 5 s
//
// Each command prints one JSON object on stdout.

import CoreGraphics
import Darwin
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func printJSON(_ value: Any) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}

func allPids() -> [pid_t] {
    let count = proc_listallpids(nil, 0)
    var pids = [pid_t](repeating: 0, count: Int(count) * 2)
    let n = pids.withUnsafeMutableBufferPointer {
        proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
    }
    return Array(pids.prefix(Int(max(n, 0)))).filter { $0 > 0 }
}

func path(of pid: pid_t) -> String? {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let n = proc_pidpath(pid, &buf, UInt32(buf.count))
    return n > 0 ? String(cString: buf) : nil
}

func name(of pid: pid_t) -> String {
    var buf = [CChar](repeating: 0, count: 256)
    proc_name(pid, &buf, UInt32(buf.count))
    return String(cString: buf)
}

func parent(of pid: pid_t) -> pid_t {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : 0
}

// WebKit content and GPU processes are XPC services, children of launchd, so
// a parent-process walk misses them. macOS records which app is responsible
// for them; that is what Activity Monitor groups by.
typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
let responsibleFn: ResponsibleFn? = {
    guard let sym = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(sym, to: ResponsibleFn.self)
}()

func tree(of root: pid_t) -> [pid_t] {
    let pids = allPids()
    var parents: [pid_t: pid_t] = [:]
    for p in pids { parents[p] = parent(of: p) }
    return pids.filter { p in
        if p == root { return true }
        if let fn = responsibleFn, fn(p) == root { return true }
        var cur = p
        for _ in 0..<64 {
            guard let up = parents[cur], up > 1 else { return false }
            if up == root { return true }
            cur = up
        }
        return false
    }.sorted()
}

let timebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()

func usage(of pid: pid_t) -> [String: Any]? {
    var info = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    if ok != 0 { return nil }
    // ri_user_time and ri_system_time are in mach absolute time units.
    let ticks = Double(info.ri_user_time + info.ri_system_time)
    let cpuNs = ticks * Double(timebase.numer) / Double(timebase.denom)
    return [
        "pid": Int(pid),
        "name": name(of: pid),
        "footprint_B": Int(info.ri_phys_footprint),
        "rss_B": Int(info.ri_resident_size),
        "cpu_s": cpuNs / 1e9,
    ]
}

func onScreenWindows(owner: pid_t) -> Int {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return 0 }
    return list.filter { w in
        guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == owner,
              (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? [String: Double] else { return false }
        return (b["Width"] ?? 0) > 1 && (b["Height"] ?? 0) > 1
    }.count
}

func executable(ofBundle bundle: String) -> String {
    let plist = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/Info.plist")
    guard let data = try? Data(contentsOf: plist),
          let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
          let exe = dict["CFBundleExecutable"] as? String else { fail("no CFBundleExecutable in \(plist.path)") }
    // realpath, not resolvingSymlinksInPath: Foundation drops /private from
    // /tmp and /var paths, and proc_pidpath keeps it.
    let joined = URL(fileURLWithPath: bundle).appendingPathComponent("Contents/MacOS/\(exe)").path
    guard let real = realpath(joined, nil) else { fail("no executable at \(joined)") }
    defer { free(real) }
    return String(cString: real)
}

func launch(_ bundle: String, timeout: Double, windows: Int, env: [String]) {
    let exe = executable(ofBundle: bundle)
    let before = Set(allPids().filter { path(of: $0) == exe })
    if !before.isEmpty { fail("\(exe) is already running: \(before.sorted())") }

    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-n", "--env", "BENCH_WINDOWS=\(windows)"] + env.flatMap { ["--env", $0] } + [bundle]
    let start = DispatchTime.now().uptimeNanoseconds
    func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9 }
    do { try open.run() } catch { fail("open: \(error)") }

    var pid: pid_t = 0
    var processSeen = 0.0
    while elapsed() < timeout {
        if pid == 0, let p = allPids().first(where: { path(of: $0) == exe }) {
            pid = p
            processSeen = elapsed()
        }
        if pid != 0 && onScreenWindows(owner: pid) >= windows {
            printJSON(["pid": Int(pid), "process_s": processSeen, "window_s": elapsed(), "windows": windows])
            return
        }
        usleep(1000)
    }
    if pid != 0 { stop(pid) }
    fail("fewer than \(windows) on-screen windows from \(exe) within \(timeout) s (pid \(pid))")
}

func report(_ root: pid_t) {
    let procs = tree(of: root).compactMap(usage(of:))
    if procs.isEmpty { fail("pid \(root) is not running") }
    printJSON([
        "pid": Int(root),
        "responsible_lookup": responsibleFn != nil,
        "processes": procs,
        "footprint_B": procs.reduce(0) { $0 + ($1["footprint_B"] as! Int) },
        "rss_B": procs.reduce(0) { $0 + ($1["rss_B"] as! Int) },
        "cpu_s": procs.reduce(0.0) { $0 + ($1["cpu_s"] as! Double) },
    ])
}

func stop(_ root: pid_t) {
    let pids = tree(of: root)
    kill(root, SIGTERM)
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline && pids.contains(where: { kill($0, 0) == 0 }) { usleep(20_000) }
    let left = pids.filter { kill($0, 0) == 0 }
    for p in left { kill(p, SIGKILL) }
    printJSON(["pid": Int(root), "stopped": pids.count, "killed": left.map(Int.init)])
}

let args = CommandLine.arguments
guard args.count >= 3 else { fail("usage: probe launch APP.app [TIMEOUT_S] [WINDOWS] [KEY=VALUE ...] | tree PID | stop PID") }
switch args[1] {
case "launch":
    let env = Array(args.dropFirst(5))
    if let bad = env.first(where: { !$0.contains("=") }) { fail("expected KEY=VALUE, got \(bad)") }
    launch(args[2], timeout: args.count > 3 ? Double(args[3]) ?? 30 : 30,
           windows: max(args.count > 4 ? Int(args[4]) ?? 1 : 1, 1), env: env)
case "tree": report(pid_t(args[2]) ?? 0)
case "stop": stop(pid_t(args[2]) ?? 0)
default: fail("unknown command \(args[1])")
}
