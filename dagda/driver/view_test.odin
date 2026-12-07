#+test
#+build !windows
package driver

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "dagda:dagda"

// Issue #146: tree and capture through a View_Source, and the host-op
// registry they share with other host-answered requests.

@(private = "file")
VT_Fake :: struct {
	info:      View_Info,
	png:       []u8,
	fail:      bool,
	last_rect: Pixel_Rect,
	calls:     int,
}

@(private = "file")
vt_info :: proc(ctx: rawptr) -> (View_Info, bool) {
	f := (^VT_Fake)(ctx)
	return f.info, true
}

@(private = "file")
vt_capture :: proc(ctx: rawptr, rect: Pixel_Rect, allocator := context.allocator) -> ([]u8, bool) {
	f := (^VT_Fake)(ctx)
	f.calls += 1
	f.last_rect = rect
	if f.fail {
		return nil, false
	}
	out := make([]u8, len(f.png), allocator)
	copy(out, f.png)
	return out, true
}

// A 400x300 logical window rendered at 2x, with a fitted canvas at
// (50,25) 300x250, a zoom region, host chrome, a rotated label and a closed
// menu item.
@(private = "file")
vt_frame :: proc(elements: []dagda.Resolved_Element, rotations: []dagda.Element_Rotation) -> dagda.Frame {
	elements[0] = {info = {id = 1, role = "chrome"}, kind = .Button, bounds = {10, 10, 50, 20}, window_overlay = true}
	elements[1] = {info = {id = 2, role = "edge"}, kind = .Label, bounds = {30, 100, 40, 10}}
	elements[2] = {info = {id = 3, role = "frac"}, kind = .Label, bounds = {50.3, 100.2, 10, 10}}
	elements[3] = {info = {id = 4, role = "zoomed"}, kind = .Label, bounds = {90, 90, 30, 30}, zoomed = true}
	elements[4] = {info = {id = 5, role = "closed"}, kind = .Button, window_overlay = true}
	elements[5] = {info = {id = 6, role = "turned"}, kind = .Label, bounds = {200, 200, 40, 10}}
	elements[6] = {info = {id = 7, role = "outside"}, kind = .Label, bounds = {0, 0, 20, 20}}
	rotations[0] = {id = 6, angle_degrees = 90}
	return {
		elements = elements,
		has_canvas = true,
		transform = {scale = 1, offset = {50, 25}, canvas = {300, 250}, viewport = {400, 300}},
		has_zoom = true,
		zoom_clip_window = {100, 100, 50, 50},
		rotations = rotations,
	}
}

@(private = "file")
VT_INFO :: View_Info{window = {400, 300}, pixel_width = 800, pixel_height = 600, frame_serial = 7}

@(test)
test_view_element_clip_drawn_and_pixels :: proc(t: ^testing.T) {
	els: [7]dagda.Resolved_Element
	rots: [1]dagda.Element_Rotation
	frame := vt_frame(els[:], rots[:])

	// Host chrome: window clip, scaled 2x.
	v := element_view(frame, VT_INFO, els[0])
	testing.expect_value(t, v.clip, dagda.Rect{0, 0, 400, 300})
	testing.expect_value(t, v.drawn, dagda.Rect{10, 10, 50, 20})
	testing.expect_value(t, v.drawn_pixels, Pixel_Rect{20, 20, 100, 40})

	// Canvas element hanging off the fitted canvas's left edge.
	v = element_view(frame, VT_INFO, els[1])
	testing.expect_value(t, v.clip, dagda.Rect{50, 25, 300, 250})
	testing.expect_value(t, v.drawn, dagda.Rect{50, 100, 20, 10})
	testing.expect_value(t, v.drawn_pixels, Pixel_Rect{100, 200, 40, 20})

	// Fractional edges round outward to every touched pixel.
	v = element_view(frame, VT_INFO, els[2])
	testing.expect_value(t, v.drawn_pixels, Pixel_Rect{100, 200, 21, 21})

	// A zoomed element is clipped to the zoom region as well.
	v = element_view(frame, VT_INFO, els[3])
	testing.expect_value(t, v.clip, dagda.Rect{100, 100, 50, 50})
	testing.expect_value(t, v.drawn, dagda.Rect{100, 100, 20, 20})
	testing.expect_value(t, v.drawn_pixels, Pixel_Rect{200, 200, 40, 40})

	// A closed menu item and an element outside the canvas are not drawn.
	testing.expect(t, !element_view(frame, VT_INFO, els[4]).visible)
	testing.expect(t, !element_view(frame, VT_INFO, els[6]).visible)

	// A rotated element is drawn over its rotated box.
	v = element_view(frame, VT_INFO, els[5])
	testing.expect_value(t, v.drawn, dagda.Rect{215, 185, 10, 40})
	testing.expect_value(t, v.drawn_pixels, Pixel_Rect{430, 370, 20, 80})

	// The clip follows the host's pixel-centre rule: an odd canvas edge
	// at 1.5x keeps only pixels whose centres are inside.
	odd := frame
	odd.transform.offset = {50.5, 25}
	info := View_Info{window = {400, 300}, pixel_width = 600, pixel_height = 450}
	v = element_view(odd, info, els[1])
	testing.expect_value(t, v.drawn_pixels.x, 76) // ceil(50.5*1.5 - 0.5)
}

@(test)
test_view_tree_and_capture_replies :: proc(t: ^testing.T) {
	els: [7]dagda.Resolved_Element
	rots: [1]dagda.Element_Rotation
	frame := vt_frame(els[:], rots[:])
	png := [?]u8{0x89, 'P', 'N', 'G', 1, 2, 3}
	fake := VT_Fake{info = VT_INFO, png = png[:]}
	view := View_Source{ctx = &fake, info = vt_info, capture = vt_capture}

	// No source: both requests are unavailable, never Unknown_Operation.
	for line in ([?]string{`{"op":"tree"}`, `{"op":"capture"}`}) {
		r := dispatch_view(frame, {}, line)
		testing.expect_value(t, r, `{"ok":false,"error":"Capture_Unavailable"}`)
		delete(r)
	}

	tree := dispatch_view(frame, view, `{"op":"tree"}`)
	defer delete(tree)
	testing.expect(t, strings.has_prefix(tree, `{"ok":true,"frame_serial":7,"window":{"width":400,"height":300},"pixels":{"width":800,"height":600},"scale":{"x":2,"y":2},"elements":[`), tree)
	// Each element is its inspect object plus the view keys.
	testing.expect(t, strings.contains(tree, `"actions":[],"clip":{"x":50,"y":25,"width":300,"height":250},"drawn":{"x":50,"y":100,"width":20,"height":10},"drawn_pixels":{"x":100,"y":200,"width":40,"height":20}}`), tree)
	testing.expect(t, strings.contains(tree, `"role":"closed"`) && strings.contains(tree, `"drawn":null,"drawn_pixels":null}`), tree)
	parsed, err := json.parse_string(tree)
	testing.expect_value(t, err, json.Error.None)
	json.destroy_value(parsed)
	testing.expect_value(t, fake.calls, 0)

	// Whole window.
	full := dispatch_view(frame, view, `{"op":"capture"}`)
	defer delete(full)
	testing.expect_value(t, fake.last_rect, Pixel_Rect{0, 0, 800, 600})
	testing.expect(t, strings.contains(full, `"format":"png","encoding":"base64","rect":{"x":0,"y":0,"width":400,"height":300},"rect_pixels":{"x":0,"y":0,"width":800,"height":600},"width":800,"height":600,"data":"`), full)
	data_at := strings.index(full, `"data":"`) + len(`"data":"`)
	decoded, derr := base64.decode(full[data_at:len(full) - 2])
	testing.expect(t, derr == nil)
	testing.expect_value(t, string(decoded), string(png[:]))
	delete(decoded)

	// Cropped to one element's painted pixels.
	crop := dispatch_view(frame, view, `{"op":"capture","id":2}`)
	defer delete(crop)
	testing.expect_value(t, fake.last_rect, Pixel_Rect{100, 200, 40, 20})
	testing.expect(t, strings.contains(crop, `"id":2,"format":"png","encoding":"base64","rect":{"x":50,"y":100,"width":20,"height":10},"rect_pixels":{"x":100,"y":200,"width":40,"height":20},"width":40,"height":20`), crop)

	calls := fake.calls
	cases := [?]struct{line, reply: string}{
		{`{"op":"capture","id":99}`, `{"ok":false,"error":"Unknown_Object"}`},
		{`{"op":"capture","id":5}`, `{"ok":false,"error":"Not_Drawn"}`},
		{`{"op":"capture","id":"2"}`, `{"ok":false,"error":"Malformed_Request"}`},
		{`{"op":"capture","id":-1}`, `{"ok":false,"error":"Malformed_Request"}`},
		{`{"op":"capture"}{}`, `{"ok":false,"error":"Malformed_Request"}`},
	}
	for c in cases {
		r := dispatch_view(frame, view, c.line)
		testing.expect_value(t, r, c.reply)
		delete(r)
	}
	testing.expect_value(t, fake.calls, calls) // none of them painted

	fake.fail = true
	r := dispatch_view(frame, view, `{"op":"capture"}`)
	testing.expect_value(t, r, `{"ok":false,"error":"Capture_Failed"}`)
	delete(r)
}

// Balanced brackets and a string "op", but not JSON. Each must be refused
// before any registered handler or gate sees it.
@(private = "file")
MALFORMED_PUNCTUATION := [?]string{
	`{"op":"poke",}`,
	`{"op" "poke"}`,
	`{"op":"poke",,"x":1}`,
	`{"op":"poke":"x"}`,
	`{"op":"poke","x":[1,]}`,
	`{"op":"poke","x":{"a" 1}}`,
	`{,"op":"poke"}`,
	`{"op":"poke"]`,
}

@(private = "file")
vt_noop :: proc(ctx: rawptr, frame: dagda.Frame, req: Request) -> (string, bool) {
	(^int)(ctx)^ += 1
	return strings.clone(`{"ok":true,"host":true}`), true
}

@(test)
test_host_op_registry :: proc(t: ^testing.T) {
	srv: Server
	n: int
	testing.expect_value(t, server_register_op(&srv, {name = "", handle = vt_noop}), Host_Op_Error.Invalid)
	testing.expect_value(t, server_register_op(&srv, {name = "x"}), Host_Op_Error.Invalid)
	testing.expect_value(t, server_register_op(&srv, {name = "invoke", handle = vt_noop}), Host_Op_Error.Built_In)
	testing.expect_value(t, server_register_op(&srv, {name = "dialog", access = .Read, ctx = &n, handle = vt_noop}), Host_Op_Error.None)
	// A second feature cannot take over a registered name.
	testing.expect_value(t, server_register_op(&srv, {name = "dialog", access = .Mutate, handle = vt_noop}), Host_Op_Error.Duplicate)
	view: View_Source
	testing.expect_value(t, server_register_view(&srv, &view), Host_Op_Error.None)
	testing.expect_value(t, server_register_view(&srv, &view), Host_Op_Error.Duplicate)

	access, ok := op_access(&srv, "capture")
	testing.expect(t, ok && access == .Capture)
	access, ok = op_access(&srv, "tree")
	testing.expect(t, ok && access == .Read)
	access, ok = op_access(&srv, "commit")
	testing.expect(t, ok && access == .Mutate)
	_, ok = op_access(&srv, "nope")
	testing.expect(t, !ok)

	routed :: proc(srv: ^Server, line: string) -> string {
		req, parsed := parse_request(line)
		if !parsed {
			return "<malformed>"
		}
		defer request_destroy(&req)
		h, ok := find_host_op(srv, req.op)
		return ok ? h.name : ""
	}
	testing.expect_value(t, routed(&srv, `{"op":"capture","id":3}`), "capture")
	testing.expect_value(t, routed(&srv, `{ "id" : 3 , "op" : "tree" }`), "tree")
	testing.expect_value(t, routed(&srv, `{"op":"dialog"}`), "dialog")
	// JSON escapes are the same name, in the op and in the key.
	testing.expect_value(t, routed(&srv, `{"op":"capt\u0075re"}`), "capture")
	testing.expect_value(t, routed(&srv, `{"\u006fp":"tree"}`), "tree")
	// Ordinary requests that merely mention a registered name stay ordinary.
	testing.expect_value(t, routed(&srv, `{"op":"inspect","role":"capture"}`), "")
	testing.expect_value(t, routed(&srv, `{"x":{"op":"capture"},"op":"inspect"}`), "")
	testing.expect_value(t, routed(&srv, `{"op":"inspect"}`), "")
	// Not one object with one string op: rejected before any route.
	testing.expect_value(t, routed(&srv, `not json "capture"`), "<malformed>")
	testing.expect_value(t, routed(&srv, `{"op":"capture","op":"inspect"}`), "<malformed>")
	testing.expect_value(t, routed(&srv, `{"op":"inspect","\u006fp":"capture"}`), "<malformed>")
	testing.expect_value(t, routed(&srv, `{"op":"capture"}{"op":"tree"}`), "<malformed>")
	testing.expect_value(t, routed(&srv, `{"op":3}`), "<malformed>")
	testing.expect_value(t, routed(&srv, `{"id":3}`), "<malformed>")
	testing.expect_value(t, routed(&srv, `["op","capture"]`), "<malformed>")
	testing.expect_value(t, routed(&srv, ``), "<malformed>")
	// Complete JSON grammar, not only balanced tokens.
	for line in MALFORMED_PUNCTUATION {
		testing.expect_value(t, routed(&srv, line), "<malformed>")
	}

	known, scanned: bool
	access, known, scanned = request_access(&srv, `{"op":"capt\u0075re"}`)
	testing.expect(t, scanned && known && access == .Capture)
	access, known, scanned = request_access(&srv, `{"op":"invoke","id":2,"action":"activate"}`)
	testing.expect(t, scanned && known && access == .Mutate)
	_, known, scanned = request_access(&srv, `{"op":"nope"}`)
	testing.expect(t, scanned && !known)
	_, _, scanned = request_access(&srv, `{"op":"tree","op":"invoke"}`)
	testing.expect(t, !scanned)
	for line in MALFORMED_PUNCTUATION {
		_, _, scanned = request_access(&srv, line)
		testing.expect(t, !scanned, line)
	}
	testing.expect_value(t, n, 0) // no handler ran for any line above

	for i in srv.host_op_count ..< MAX_HOST_OPS {
		testing.expect_value(t, server_register_op(&srv, {name = fmt.tprintf("op%d", i), handle = vt_noop}), Host_Op_Error.None)
	}
	testing.expect_value(t, server_register_op(&srv, {name = "late", handle = vt_noop}), Host_Op_Error.Full)
}

// Through the socket: a registered op answers in request order between
// ordinary requests, and an applied host op rebuilds like an invoke.
@(test)
test_host_ops_through_server :: proc(t: ^testing.T) {
	State :: struct {
		counter:  Test_Counter,
		frame:    dagda.Frame,
		rebuilds: int,
		hits:     int,
	}
	s: State
	ok: bool
	s.frame, ok = dagda.resolve(test_counter_view(&s.counter), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&s.frame)
	rebuild :: proc(ctx: rawptr) -> bool {
		st := (^State)(ctx)
		st.rebuilds += 1
		return true
	}

	sock_dir := fmt.tprintf("/tmp/dagda-view-unit-%d", posix.getpid())
	_ = os.make_directory(sock_dir)
	defer _ = os.remove(sock_dir)
	sock_path := fmt.tprintf("%s/app.sock", sock_dir)
	srv: Server
	testing.expect(t, server_start(&srv, sock_path))
	defer server_stop(&srv)
	png := [?]u8{1, 2, 3}
	fake := VT_Fake{info = {window = {360, 180}, pixel_width = 360, pixel_height = 180, frame_serial = 1}, png = png[:]}
	view := View_Source{ctx = &fake, info = vt_info, capture = vt_capture}
	testing.expect_value(t, server_register_view(&srv, &view), Host_Op_Error.None)
	testing.expect_value(t, server_register_op(&srv, {name = "poke", access = .Mutate, ctx = &s.hits, handle = vt_noop}), Host_Op_Error.None)

	fd, conn_ok := connect_unix(sock_path)
	testing.expect(t, conn_ok)
	defer posix.close(fd)
	testing.expect(t, write_all(fd, "{\"op\":\"capture\",\"id\":2}\n{\"op\":\"inspect\",\"role\":\"counter.value\"}\n{\"op\":\"poke\"}\n{\"op\":\"tree\"}\n{\"op\":\"po\\u006be\"}\n{\"op\":\"poke\",\"op\":\"inspect\"}\n{\"op\":\"invoke\",\"op\":\"inspect\",\"id\":2,\"action\":\"activate\"}\n{\"op\":\"inspect\"\n{\"op\":\"poke\",}\n{\"op\" \"poke\"}\n{\"op\":\"poke\",\"x\":[1,]}\n"))
	for _ in 0 ..< 2 {
		_, failed := server_poll(&srv, &s.frame, test_counter_handle, &s.counter, &s, rebuild)
		testing.expect(t, !failed)
	}
	r := Line_Reader{fd = fd}
	expect_prefix := [?]string{
		`{"ok":true,"frame_serial":1,"window":{"width":360,"height":180},"pixels":{"width":360,"height":180},"scale":{"x":1,"y":1},"id":2,"format":"png","encoding":"base64","rect":{"x":16,"y":64,"width":328,"height":40},"rect_pixels":{"x":16,"y":64,"width":328,"height":40},"width":328,"height":40,"data":"AQID"}`,
		`{"ok":true,"elements":[{"id":1,"role":"counter.value"`,
		`{"ok":true,"host":true}`,
		`{"ok":true,"frame_serial":1,`,
		`{"ok":true,"host":true}`, // escaped spelling of "poke"
		`{"ok":false,"error":"Malformed_Request"}`, // two ops: neither runs
		`{"ok":false,"error":"Malformed_Request"}`,
		`{"ok":false,"error":"Malformed_Request"}`, // truncated ordinary request
		`{"ok":false,"error":"Malformed_Request"}`, // malformed punctuation: no handler
		`{"ok":false,"error":"Malformed_Request"}`,
		`{"ok":false,"error":"Malformed_Request"}`,
	}
	for want in expect_prefix {
		line, got := read_line(&r)
		testing.expect(t, got)
		testing.expect(t, strings.has_prefix(line, want), line)
		delete(line)
	}
	testing.expect_value(t, s.hits, 2)
	testing.expect_value(t, s.rebuilds, 2) // only the applied host ops rebuilt
	testing.expect_value(t, s.counter.count, 0) // the ambiguous invoke never ran
	testing.expect_value(t, fake.last_rect, Pixel_Rect{16, 64, 328, 40})
}

// The built-in dispatchers read the op through parse_request too, so a
// request every router sees the same way: escapes decode, a duplicate op is
// refused before any handler runs.
@(test)
test_dispatch_canonical_op :: proc(t: ^testing.T) {
	c: Test_Counter
	frame, ok := dagda.resolve(test_counter_view(&c), {width = 360, height = 180})
	testing.expect(t, ok)
	defer dagda.frame_destroy(&frame)
	r, applied := dispatch(frame, test_counter_handle, &c, `{"op":"invoke","id":2,"action":"activate"}`)
	testing.expect_value(t, r, `{"ok":true,"id":2,"action":"activate"}`)
	testing.expect(t, applied)
	delete(r)
	for line in ([?]string{
		`{"op":"invoke","op":"inspect","id":2,"action":"activate"}`,
		`{"op":"inspect","op":"invoke","id":2,"action":"activate"}`,
		`{"op":"invoke","op":"invoke","id":2,"action":"activate"}`,
	}) {
		r, applied = dispatch(frame, test_counter_handle, &c, line)
		testing.expect_value(t, r, `{"ok":false,"error":"Malformed_Request"}`)
		testing.expect(t, !applied)
		delete(r)
		r, applied = dispatch_edits(frame, test_counter_handle, &c, {}, line)
		testing.expect_value(t, r, `{"ok":false,"error":"Malformed_Request"}`)
		delete(r)
	}
	testing.expect_value(t, c.count, 1)
	// A nested "op" is data, not a second op.
	r, _ = dispatch(frame, nil, nil, `{"op":"inspect","role":"counter.value","x":{"op":"invoke"}}`)
	testing.expect(t, strings.has_prefix(r, `{"ok":true,"elements":[`), r)
	delete(r)
}
