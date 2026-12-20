package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// Open a link, open a file and show a file in the file manager (#433).
//
//   open-external [host flags] [--url URL] [--file PATH]
//
// Without --file the example writes a small text file whose name has spaces,
// an accent, ';' and quotes into a folder under the system temp folder.
// The status line shows what the system reported. The three buttons call
// sdlhost.open_url, sdlhost.open_path and sdlhost.reveal_in_file_manager; the
// result arrives on a worker thread and is published under State.mu before a
// rebuild is requested.

DEFAULT_URL :: "https://github.com/dagda-framework/dagda"

when ODIN_OS == .Windows {
	// Windows file names cannot contain '"'.
	SAMPLE_NAME :: "Café ; it's a sample.txt"
} else {
	SAMPLE_NAME :: "Café ; it's a \"sample\".txt"
}

ID_LINK   :: dagda.Object_Id(1)
ID_FILE   :: dagda.Object_Id(2)
ID_REVEAL :: dagda.Object_Id(3)
ID_STATUS :: dagda.Object_Id(4)
ID_URL    :: dagda.Object_Id(5)
ID_NAME   :: dagda.Object_Id(6)

Request :: enum {
	None,
	Link,
	File,
	Reveal,
}

Outcome :: enum {
	None,
	Waiting,
	Opened,
	Failed,
	Refused,
}

State :: struct {
	url:      string,
	file:     string,
	rebuild:  sdlhost.Rebuild_Handle,
	mu:       sync.Mutex,
	request:  Request, // guarded by mu
	outcome:  Outcome, // guarded by mu
	elements: [6]dagda.Canvas_Element,
	status:   [128]u8,
	url_text: [512]u8,
	name:     [512]u8,
}

REQUEST_WORD := [Request]string{.None = "", .Link = "link", .File = "file", .Reveal = "folder"}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^State)(user_data)
	request := Request.None
	outcome := Outcome.None
	{
		sync.mutex_guard(&s.mu)
		request, outcome = s.request, s.outcome
	}
	status: string
	switch outcome {
	case .None:    status = fmt.bprint(s.status[:], "Ready")
	case .Waiting: status = fmt.bprintf(s.status[:], "Opening %s…", REQUEST_WORD[request])
	case .Opened:  status = fmt.bprintf(s.status[:], "Opened %s", REQUEST_WORD[request])
	case .Failed:  status = fmt.bprintf(s.status[:], "The system could not open the %s", REQUEST_WORD[request])
	case .Refused: status = fmt.bprintf(s.status[:], "Refused %s", REQUEST_WORD[request])
	}
	url_text := fmt.bprintf(s.url_text[:], "Link: %s", s.url)
	name := fmt.bprintf(s.name[:], "File: %s", filepath.base(s.file))

	s.elements = {
		{info = {id = ID_LINK, role = "open.link"}, kind = .Button, text = "Open link"},
		{info = {id = ID_FILE, role = "open.file"}, kind = .Button, text = "Open file"},
		{info = {id = ID_REVEAL, role = "open.reveal"}, kind = .Button, text = "Show in folder"},
		{info = {id = ID_STATUS, role = "open.status"}, kind = .Label, text = status},
		{info = {id = ID_URL, role = "open.url"}, kind = .Label, text = url_text},
		{info = {id = ID_NAME, role = "open.name"}, kind = .Label, text = name},
	}
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{640, 280}
	canvas := dagda.Canvas{size = size, elements = s.elements[:]}
	buttons := [?]dagda.Layout_Node{
		dagda.layout_element(0),
		dagda.layout_element(1),
		dagda.layout_element(2),
	}
	rows := [?]dagda.Layout_Node{
		dagda.layout_row(buttons[:], gap = 8),
		dagda.layout_element(3, width = dagda.layout_percent(100)),
		dagda.layout_element(4, width = dagda.layout_percent(100)),
		dagda.layout_element(5, width = dagda.layout_percent(100)),
	}
	root := dagda.layout_column(rows[:], gap = 10, padding = dagda.layout_padding_all(16), align = .Start, justify = .Start)
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

// open_done runs on the request's worker thread: publish under the lock,
// then wake the host.
open_done :: proc(user_data: rawptr, ok: bool) {
	s := (^State)(user_data)
	{
		sync.mutex_guard(&s.mu)
		s.outcome = .Opened if ok else .Failed
	}
	sdlhost.request_rebuild(s.rebuild)
}

app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	s := (^State)(user_data)
	if action != .Activate {
		return false
	}
	request: Request
	switch id {
	case ID_LINK:   request = .Link
	case ID_FILE:   request = .File
	case ID_REVEAL: request = .Reveal
	case:           return false
	}
	{
		sync.mutex_guard(&s.mu)
		s.request = request
		s.outcome = .Waiting
	}
	accepted: bool
	switch request {
	case .None:
	case .Link:   accepted = sdlhost.open_url(s.url, nil, open_done, s)
	case .File:   accepted = sdlhost.open_path(s.file, open_done, s)
	case .Reveal: accepted = sdlhost.reveal_in_file_manager(s.file, open_done, s)
	}
	if !accepted {
		sync.mutex_guard(&s.mu)
		s.outcome = .Refused
	}
	return true
}

// write_sample creates the sample file under the temp folder and returns its
// absolute path.
write_sample :: proc() -> (string, bool) {
	tmp, err := os.temp_directory(context.allocator)
	if err != nil {
		return "", false
	}
	dir, _ := filepath.join({tmp, "dagda open-external"}, context.allocator)
	if !os.exists(dir) && os.make_directory(dir) != nil {
		return "", false
	}
	path, _ := filepath.join({dir, SAMPLE_NAME}, context.allocator)
	if os.write_entire_file(path, transmute([]u8)string("Opened by the Dagda open-external example.\n")) != nil {
		return "", false
	}
	return path, true
}

main :: proc() {
	opts, app_argv, ok := sdlhost.parse_cli_args_split(os.args[1:])
	if !ok {
		fmt.eprintln("usage: open-external [host-flags...] [--url URL] [--file PATH]")
		os.exit(2)
	}
	state := State{url = DEFAULT_URL}
	for i := 0; i < len(app_argv); i += 1 {
		arg := app_argv[i]
		if (arg == "--url" || arg == "--file") && i + 1 < len(app_argv) {
			i += 1
			if arg == "--url" {
				state.url = app_argv[i]
			} else {
				state.file = app_argv[i]
			}
			continue
		}
		fmt.eprintf("open-external: unexpected argument %q\n", arg)
		os.exit(2)
	}
	if state.file == "" {
		path, wrote := write_sample()
		if !wrote {
			fmt.eprintln("open-external: could not write the sample file")
			os.exit(1)
		}
		state.file = path
	}
	app := sdlhost.App{
		title          = "Dagda — Open External",
		width          = 640,
		height         = 280,
		user_data      = &state,
		canvas         = app_canvas,
		handle         = app_handle,
		rebuild_handle = &state.rebuild,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
