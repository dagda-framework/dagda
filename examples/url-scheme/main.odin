package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

// URL scheme handling and single-instance example (#350).
//
// Registers the "dagda-demo" URL scheme in package.json and enables per-user
// single-instance locking under "dev.dagda.UrlScheme". Launching a second
// instance forwards its arguments to the running window and exits 0; the
// running window comes forward and displays the last URL received.

APP_ID :: "dev.dagda.UrlScheme"
SCHEME :: "dagda-demo"

Url_Demo :: struct {
	schemes:           [1]string,
	last_url_buf:      [512]u8,
	last_url_len:      int,
	url_count:         int,
	second_instances:  int,
	count_buf:         [64]u8,
	activations_buf:   [64]u8,
	elements:          [5]dagda.Canvas_Element,
}

url_demo_set_last :: proc(d: ^Url_Demo, url: string) {
	n := min(len(url), len(d.last_url_buf))
	copy(d.last_url_buf[:n], url[:n])
	d.last_url_len = n
}

url_demo_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	d := (^Url_Demo)(user_data)
	vp, ok := sdlhost.current_viewport()
	size := ok ? vp : dagda.Size{480, 300}

	last_text := d.last_url_len > 0 ? string(d.last_url_buf[:d.last_url_len]) : "(none)"
	count_text := fmt.bprintf(d.count_buf[:], "URLs received: %d", d.url_count)
	act_text := fmt.bprintf(d.activations_buf[:], "Second-instance launches: %d", d.second_instances)

	d.elements[0] = {info = {id = 1, role = "url.scheme"}, kind = .Label, text = "Scheme: dagda-demo://", bounds = {}}
	d.elements[1] = {info = {id = 2, role = "url.last"}, kind = .Label, text = last_text, bounds = {}}
	d.elements[2] = {info = {id = 3, role = "url.count"}, kind = .Label, text = count_text, bounds = {}}
	d.elements[3] = {info = {id = 4, role = "url.activations"}, kind = .Label, text = act_text, bounds = {}}
	d.elements[4] = {info = {id = 5, role = "url.clear"}, kind = .Button, text = "Clear", bounds = {}}

	canvas := dagda.Canvas{size = size, elements = d.elements[:]}
	items := [?]dagda.Layout_Node{
		dagda.layout_element(0, width = dagda.layout_percent(100), max_width = 448),
		dagda.layout_element(1, width = dagda.layout_percent(100), max_width = 448),
		dagda.layout_element(2, width = dagda.layout_percent(100), max_width = 448),
		dagda.layout_element(3, width = dagda.layout_percent(100), max_width = 448),
		dagda.layout_element(4, width = dagda.layout_fixed(120)),
	}
	root := dagda.layout_column(items[:], gap = 8, padding = dagda.layout_padding_all(16), align = .Start, justify = .Center)
	_ = sdlhost.layout_canvas(&canvas, root)
	return canvas
}

url_demo_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	d := (^Url_Demo)(user_data)
	if id == 5 && action == .Activate {
		d.last_url_len = 0
		d.url_count = 0
		d.second_instances = 0
		return true
	}
	return false
}

url_demo_open_url :: proc(user_data: rawptr, url: string) -> bool {
	d := (^Url_Demo)(user_data)
	url_demo_set_last(d, url)
	d.url_count += 1
	return true
}

url_demo_second_instance :: proc(user_data: rawptr, args: []string) -> bool {
	_ = args
	d := (^Url_Demo)(user_data)
	d.second_instances += 1
	return true
}

main :: proc() {
	opts, remaining, ok := sdlhost.parse_cli_args_split(os.args[1:], context.allocator)
	if !ok {
		fmt.eprintln("usage: url-scheme [host flags] [dagda-demo://...]")
		os.exit(2)
	}
	defer delete(remaining)

	demo: Url_Demo
	demo.schemes = {SCHEME}

	app := sdlhost.App{
		title              = "Dagda — URL Scheme Demo",
		width              = 480,
		height             = 300,
		user_data          = &demo,
		canvas             = url_demo_canvas,
		handle             = url_demo_handle,
		single_instance    = {
			app_id          = APP_ID,
			launch_args     = remaining,
			has_launch_args = true,
		},
		url_schemes        = demo.schemes[:],
		on_open_url        = url_demo_open_url,
		on_second_instance = url_demo_second_instance,
	}
	if code := sdlhost.run(app, opts); code != 0 {
		os.exit(code)
	}
}
