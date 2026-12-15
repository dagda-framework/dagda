package update

import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// HTTPS downloads go through the platform's own download tool, run as a
// child process on the updater's worker thread (never the host thread):
//
//   macOS    /usr/bin/curl
//   Linux    curl from PATH, else wget
//   Windows  %SystemRoot%\System32\curl.exe (Windows 10 1803 and later),
//            else PowerShell's Invoke-WebRequest
//
// Why not an in-process client: the pinned Odin toolchain has TLS
// (core:crypto/tls) and sockets (core:net) but no HTTP client, and its own
// TLS example says it is not a production-quality HTTPS client. SDL3 has no
// networking. The platform tool brings the system trust store, proxies,
// redirects and HTTP/2 that a hand-written client would not. The download
// is not trusted because of TLS: the manifest's Ed25519 signature and each
// artifact's SHA-256 are what make it safe, so a proxy or a tampered tool
// output can make an update fail but cannot make it install.
//
// Apps that already have an HTTP client can pass their own Config.fetch.

Fetch_Result :: enum u8 {
	Ok,
	Failed,    // the tool failed (network, HTTP status >= 400, missing tool)
	Too_Large, // more bytes than max_bytes arrived
	Cancelled, // cancel() was called
}

// Fetch_Request is one download to a file. A Fetch_Proc runs on the
// updater's worker thread and must return promptly once cancel_requested
// returns true.
Fetch_Request :: struct {
	url:        string, // already checked by url_allowed
	out_path:   string, // the file to (over)write
	max_bytes:  i64,
	allow_http: bool,   // the URL may be http:// (loopback only, see url_allowed)
	updater:    ^Updater,
}

// Fetch_Proc downloads req.url to req.out_path. Report progress with
// fetch_progress(req, bytes) and poll fetch_cancelled(req). detail is a short
// static or temp-allocated reason on failure.
Fetch_Proc :: #type proc(data: rawptr, req: Fetch_Request) -> (result: Fetch_Result, detail: string)

// fetch_progress reports bytes received so far (from a Fetch_Proc).
fetch_progress :: proc(req: Fetch_Request, bytes: i64) {
	if req.updater != nil {
		worker_progress(req.updater, bytes)
	}
}

// fetch_cancelled reports whether cancel() asked the download to stop.
fetch_cancelled :: proc(req: Fetch_Request) -> bool {
	return req.updater != nil && sync.atomic_load(&req.updater.cancel_requested)
}

FETCH_POLL :: 100 * time.Millisecond
FETCH_CONNECT_TIMEOUT_S :: "30"
FETCH_STALL_TIMEOUT_S :: "60"

// platform_fetch is the default Fetch_Proc: the platform tool above.
platform_fetch :: proc(data: rawptr, req: Fetch_Request) -> (Fetch_Result, string) {
	tool, argv, env, ok := fetch_command(req, context.temp_allocator)
	if !ok {
		return .Failed, "no download tool found (curl, wget or PowerShell)"
	}
	_ = tool
	log_path := strings.concatenate({req.out_path, ".log"}, context.temp_allocator)
	defer os.remove(log_path)
	log_file, log_err := os.create(log_path)
	if log_err != nil {
		return .Failed, "cannot create the download log"
	}
	_ = os.remove(req.out_path)
	process, start_err := os.process_start({command = argv, env = env, stderr = log_file, stdout = log_file})
	os.close(log_file)
	if start_err != nil {
		return .Failed, "cannot start the download tool"
	}
	result := Fetch_Result.Ok
	for {
		state, wait_err := os.process_wait(process, FETCH_POLL)
		if wait_err == nil && state.exited {
			if state.exit_code != 0 {
				result = .Failed
			}
			break
		}
		if wait_err != nil && wait_err != os.General_Error.Timeout {
			result = .Failed
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
			break
		}
		size := file_size(req.out_path)
		fetch_progress(req, size)
		stop := Fetch_Result.Ok
		if fetch_cancelled(req) {
			stop = .Cancelled
		} else if req.max_bytes > 0 && size > req.max_bytes {
			stop = .Too_Large
		}
		if stop != .Ok {
			_ = os.process_kill(process)
			_, _ = os.process_wait(process)
			result = stop
			break
		}
	}
	size := file_size(req.out_path)
	if result == .Ok && req.max_bytes > 0 && size > req.max_bytes {
		result = .Too_Large
	}
	if result == .Ok {
		fetch_progress(req, size)
		return .Ok, ""
	}
	if result == .Failed {
		return .Failed, read_log_line(log_path)
	}
	return result, ""
}

@(private)
file_size :: proc(path: string) -> i64 {
	fi, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return 0
	}
	return fi.size
}

// read_log_line returns the tool's first stderr line (curl prints one),
// trimmed, for Status.detail.
@(private)
read_log_line :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 {
		return "the download failed"
	}
	text := strings.trim_space(string(data))
	if i := strings.index_byte(text, '\n'); i >= 0 {
		text = strings.trim_space(text[:i])
	}
	if len(text) > 200 {
		text = text[:200]
	}
	return text
}

// fetch_command builds the tool's argument vector (and, for PowerShell, the
// environment that carries the URL and path so nothing is parsed as code).
@(private)
fetch_command :: proc(req: Fetch_Request, allocator := context.allocator) -> (tool: string, argv: []string, env: []string, ok: bool) {
	max_bytes := req.max_bytes > 0 ? req.max_bytes : 1 << 40
	max_text := i64_text(max_bytes, allocator)
	proto := req.allow_http ? "=http,https" : "=https"
	when ODIN_OS == .Windows {
		root, _ := os.lookup_env("SystemRoot", allocator)
		if len(root) == 0 {
			root = "C:\\Windows"
		}
		curl := strings.concatenate({root, "\\System32\\curl.exe"}, allocator)
		if os.exists(curl) {
			return curl, curl_argv(curl, req, proto, max_text, allocator), nil, true
		}
		ps := strings.concatenate({root, "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"}, allocator)
		if !os.exists(ps) {
			return "", nil, nil, false
		}
		script := "$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'; " +
			"[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12; " +
			"Invoke-WebRequest -UseBasicParsing -MaximumRedirection 5 -Uri $env:DAGDA_UPDATE_FETCH_URL -OutFile $env:DAGDA_UPDATE_FETCH_OUT"
		argv = make([]string, 7, allocator)
		argv[0] = ps
		argv[1] = "-NoProfile"
		argv[2] = "-NonInteractive"
		argv[3] = "-ExecutionPolicy"
		argv[4] = "Bypass"
		argv[5] = "-Command"
		argv[6] = script
		env = environ_with(allocator, {
			strings.concatenate({"DAGDA_UPDATE_FETCH_URL=", req.url}, allocator),
			strings.concatenate({"DAGDA_UPDATE_FETCH_OUT=", req.out_path}, allocator),
		})
		return ps, argv, env, true
	} else {
		when ODIN_OS == .Darwin {
			curl := "/usr/bin/curl"
		} else {
			curl := find_in_path("curl", allocator)
		}
		if len(curl) > 0 && os.exists(curl) {
			return curl, curl_argv(curl, req, proto, max_text, allocator), nil, true
		}
		wget := find_in_path("wget", allocator)
		if len(wget) == 0 {
			return "", nil, nil, false
		}
		args := make([dynamic]string, 0, 10, allocator)
		append(&args, wget, "--quiet", "--max-redirect=5", "--timeout=" + FETCH_STALL_TIMEOUT_S, "--tries=1")
		if !req.allow_http {
			append(&args, "--https-only")
		}
		append(&args, "-O", req.out_path, "--", req.url)
		return wget, args[:], nil, true
	}
}

@(private)
curl_argv :: proc(curl: string, req: Fetch_Request, proto, max_text: string, allocator := context.allocator) -> []string {
	args := make([dynamic]string, 0, 24, allocator)
	// -q must come first: it stops curl reading ~/.curlrc.
	append(&args, curl, "-q", "--silent", "--show-error", "--fail", "--location",
		"--max-redirs", "5", "--proto", proto, "--proto-redir", proto,
		"--max-filesize", max_text, "--connect-timeout", FETCH_CONNECT_TIMEOUT_S,
		"--speed-limit", "1", "--speed-time", FETCH_STALL_TIMEOUT_S,
		"--output", req.out_path, "--url", req.url)
	return args[:]
}

@(private)
i64_text :: proc(v: i64, allocator := context.allocator) -> string {
	buf: [24]u8
	n := len(buf)
	x := v
	if x <= 0 {
		return strings.clone("0", allocator)
	}
	for x > 0 {
		n -= 1
		buf[n] = u8('0' + x % 10)
		x /= 10
	}
	return strings.clone(string(buf[n:]), allocator)
}

@(private)
find_in_path :: proc(name: string, allocator := context.allocator) -> string {
	path, _ := os.lookup_env("PATH", allocator)
	rest := path
	for dir in strings.split_iterator(&rest, ":") {
		if len(dir) == 0 {
			continue
		}
		cand := strings.concatenate({dir, "/", name}, allocator)
		if os.is_file(cand) {
			return cand
		}
	}
	return ""
}

// environ_with returns this process's environment plus extra KEY=VALUE
// entries (which replace any existing entries with the same key).
@(private)
environ_with :: proc(allocator := context.allocator, extra: []string) -> []string {
	base, _ := os.environ(allocator)
	out := make([dynamic]string, 0, len(base) + len(extra), allocator)
	outer: for e in base {
		for x in extra {
			k := x[:strings.index_byte(x, '=') + 1]
			if strings.has_prefix(e, k) {
				continue outer
			}
		}
		append(&out, e)
	}
	append(&out, ..extra)
	return out[:]
}
