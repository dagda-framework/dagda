#+build darwin
package sdlhost

// macOS NSAccessibility adapter.
//
// Projects the platform-neutral Resolved_A11y_Node snapshot (a11y.odin) onto
// AppKit accessibility elements inside SDL's Cocoa window:
//
//   AXApplication
//     AXWindow (SDL's NSWindow)
//       SDL content view (ignored, so its children are promoted to the window)
//         one DagdaAccessibilityElement per exposed Object_Id
//
// Threading. SDL runs the Cocoa event loop on the main thread, which is the
// host thread, so AppKit calls these methods on the host thread while SDL
// pumps events. Getters read the snapshot built by a11y_sync. Requests that
// change state (press, focus, value, selection) are queued and applied by
// a11y_poll on the next loop turn, outside the event pump, through the same
// focus, dagda.invoke and on_commit paths as pointer and keyboard input.
//
// SDL views. The adapter adds guarded accessibilityChildren,
// accessibilityHitTest: and accessibilityFocusedUIElement methods to the
// classes of SDL's content view, window and IME responder. Each method acts
// only for the objects of the running host and otherwise calls the
// implementation the class had before. a11y_destroy turns them back into
// pass-throughs and releases every element. The classes and methods
// themselves stay registered for the life of the process.
//
// Text offsets. AppKit text ranges count UTF-16 code units. Dagda offsets
// are UTF-8 bytes on grapheme boundaries. Conversions clamp to the text and
// round inward to grapheme boundaries before reaching dagda.Text_Session.
//
// Opt out with DAGDA_ACCESSIBILITY=0. Other SDL video drivers (dummy,
// offscreen) leave the adapter inactive. DAGDA_ACCESSIBILITY_TRACE=1 prints
// one stderr line at start and one at teardown.

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import objc "core:sys/darwin/ObjectiveC"
import NS "core:sys/darwin/Foundation"
import sdl "vendor:sdl3"
import "dagda:dagda"

foreign import appkit "system:AppKit.framework"
foreign import libsystem "system:System"

@(default_calling_convention = "c")
foreign appkit {
	NSAccessibilityPostNotification :: proc(element: Obj, notification: Obj) ---
	NSAccessibilityPostNotificationWithUserInfo :: proc(element: Obj, notification: Obj, user_info: Obj) ---
	NSAccessibilityRoleDescription :: proc(role: Obj, subrole: Obj) -> Obj ---
}

@(default_calling_convention = "c")
foreign libsystem {
	pthread_main_np :: proc() -> c.int ---
}

@(private = "file")
Obj :: ^NS.Object

@(private = "file")
send :: intrinsics.objc_send

// A11y_State is the macOS adapter state embedded in Host.
A11y_State :: struct {
	active:         bool,
	rebuild_failed: bool,
	window:         Obj, // SDL's NSWindow, owned by SDL
	view:           Obj, // its content view, owned by SDL
	generation:     u64, // stamps this run's elements; stale elements answer nothing
	nodes:          [dynamic]Resolved_A11y_Node, // strings borrowed from h.frame
	elements:       map[dagda.Object_Id]Obj, // retained DagdaAccessibilityElement per id
	children:       Obj, // retained NSArray of elements in frame order
	prev_values:    map[dagda.Object_Id]string, // cloned, for change notifications
	prev_names:     map[dagda.Object_Id]string, // cloned
	has_prev_focus: bool,
	prev_focus:     dagda.Object_Id,
	prev_selection: A11y_Mac_Selection,
	synced:         bool,
	trace:          bool,
	actions:        [dynamic]A11y_Mac_Action,
	allocator:      runtime.Allocator,
}

@(private = "file")
A11y_Mac_Selection :: struct {
	active: bool,
	id:     dagda.Object_Id,
	anchor: int,
	caret:  int,
}

@(private = "file")
A11y_Mac_Action_Kind :: enum {
	Press,
	Focus,
	Set_Value,
	Set_Selection, // [start16, start16 + len16)
	Replace_Selection,
}

@(private = "file")
A11y_Mac_Action :: struct {
	kind:    A11y_Mac_Action_Kind,
	id:      dagda.Object_Id,
	text:    string, // owned by A11y_State.allocator
	start16: int,
	len16:   int,
}

// The single running host whose window the adapter serves. sdlhost runs one
// window per process; a later run starts a new generation.
@(private = "file")
g_host: ^Host
@(private = "file")
g_context: runtime.Context
@(private = "file")
g_generation: u64

// Classes registered and SDL classes patched, once per process.
@(private = "file")
g_element_class: objc.Class
@(private = "file")
g_ivar_id_offset: int
@(private = "file")
g_ivar_gen_offset: int

@(private = "file")
Patched_Class :: struct {
	cls:      objc.Class,
	children: rawptr, // original IMPs
	hit:      rawptr,
	focus:    rawptr,
}
@(private = "file")
g_patched: [8]Patched_Class
@(private = "file")
g_patched_count: int

// ---------------------------------------------------------------------------
// Small Objective-C helpers

@(private = "file")
lookup_class :: proc "contextless" (name: cstring) -> Obj {
	return (Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
autoreleased :: proc "contextless" (o: Obj) -> Obj {
	if o == nil {return nil}
	return send(Obj, o, "autorelease")
}

// ns_string returns an autoreleased NSString with the UTF-8 bytes of s.
@(private = "file")
ns_string :: proc "contextless" (s: string) -> Obj {
	str := send(Obj, lookup_class("NSString"), "alloc")
	str = send(Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4)) // NSUTF8StringEncoding
	return autoreleased(str)
}

@(private = "file")
ns_number :: proc "contextless" (v: int) -> Obj {
	return send(Obj, lookup_class("NSNumber"), "numberWithLongLong:", c.longlong(v))
}

@(private = "file")
ns_array :: proc "contextless" (objs: []Obj) -> Obj {
	return send(Obj, lookup_class("NSArray"), "arrayWithObjects:count:", raw_data(objs), NS.UInteger(len(objs)))
}

@(private = "file")
ns_dictionary :: proc "contextless" (values: []Obj, keys: []Obj) -> Obj {
	return send(Obj, lookup_class("NSDictionary"), "dictionaryWithObjects:forKeys:count:", raw_data(values), raw_data(keys), NS.UInteger(len(values)))
}

@(private = "file")
is_kind_of :: proc "contextless" (o: Obj, class_name: cstring) -> bool {
	cls := lookup_class(class_name)
	return o != nil && cls != nil && send(bool, o, "isKindOfClass:", cls)
}

// odin_string_from returns a clone of an NSString or NSAttributedString, or
// false for anything else.
@(private = "file")
odin_string_from :: proc(value: Obj, allocator: runtime.Allocator) -> (string, bool) {
	str := value
	if is_kind_of(value, "NSAttributedString") {
		str = send(Obj, value, "string")
	}
	if !is_kind_of(str, "NSString") {
		return "", false
	}
	cs := send(cstring, str, "UTF8String")
	if cs == nil {
		return "", false
	}
	out, err := strings.clone(string(cs), allocator)
	return out, err == nil
}

@(private = "file")
pool_push :: proc "contextless" () -> Obj {
	return send(Obj, send(Obj, lookup_class("NSAutoreleasePool"), "alloc"), "init")
}

@(private = "file")
pool_pop :: proc "contextless" (pool: Obj) {
	send(nil, pool, "drain")
}

@(private = "file")
post :: proc "contextless" (element: Obj, $name: cstring) {
	if element != nil {
		NSAccessibilityPostNotification(element, (Obj)(NS.AT(name)))
	}
}

// ---------------------------------------------------------------------------
// UTF-16 <-> UTF-8 offsets (AppKit counts UTF-16 code units)

a11y_utf16_len :: proc "contextless" (s: string) -> int {
	n := 0
	for r in s {
		n += r >= 0x10000 ? 2 : 1
	}
	return n
}

// a11y_byte_to_utf16 converts a UTF-8 byte offset to UTF-16 code units. An
// offset inside a multi-byte sequence counts from the sequence's start.
a11y_byte_to_utf16 :: proc "contextless" (s: string, byte_offset: int) -> int {
	target := clamp(byte_offset, 0, len(s))
	n, pos := 0, 0
	for pos < target {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 || pos + size > target {
			break
		}
		n += r >= 0x10000 ? 2 : 1
		pos += size
	}
	return n
}

// a11y_utf16_to_byte converts UTF-16 code units to a UTF-8 byte offset,
// clamping to the text. An offset between the halves of a surrogate pair maps
// to the start of that character.
a11y_utf16_to_byte :: proc "contextless" (s: string, utf16_offset: int) -> int {
	if utf16_offset <= 0 {
		return 0
	}
	n, pos := 0, 0
	for pos < len(s) {
		r, size := utf8.decode_rune_in_string(s[pos:])
		if size <= 0 {
			break
		}
		units := r >= 0x10000 ? 2 : 1
		if n + units > utf16_offset {
			break
		}
		n += units
		pos += size
	}
	return pos
}

// a11y_utf16_range_to_bytes converts an AppKit range to grapheme-aligned
// UTF-8 bytes: the start rounds down and the end rounds up to a boundary.
a11y_utf16_range_to_bytes :: proc(s: string, location: int, length: int) -> (start: int, end: int) {
	start = dagda.clamp_grapheme_boundary(s, a11y_utf16_to_byte(s, location))
	if length <= 0 {
		return start, start // a caret stays collapsed
	}
	raw_end := a11y_utf16_to_byte(s, location + length)
	end = dagda.clamp_grapheme_boundary(s, raw_end)
	if end < raw_end {
		// Round up: walk to the next boundary after end.
		for end < len(s) {
			_, size := utf8.decode_rune_in_string(s[end:])
			if size <= 0 {break}
			next := end + size
			if dagda.clamp_grapheme_boundary(s, next) == next {
				end = next
				break
			}
			end = next
		}
	}
	return start, max(start, end)
}

// ---------------------------------------------------------------------------
// Snapshot lookups

@(private = "file")
node_of :: proc "contextless" (st: ^A11y_State, id: dagda.Object_Id) -> ^Resolved_A11y_Node {
	for &n in st.nodes {
		if n.id == id {
			return &n
		}
	}
	return nil
}

@(private = "file")
is_text_role :: proc "contextless" (n: ^Resolved_A11y_Node) -> bool {
	return .Editable in n.states
}

@(private = "file")
is_exposed :: proc(el: dagda.Resolved_Element) -> bool {
	return !dagda.is_decoration(el.kind) && !el.window_overlay
}

// live_node returns the snapshot node behind an element object, or nil if the
// element belongs to a previous run, the adapter is inactive, or the call is
// not on the host thread.
@(private = "file")
live_node :: proc "contextless" (self: Obj) -> (^Host, ^Resolved_A11y_Node) {
	h := g_host
	if h == nil || !h.a11y.active || pthread_main_np() == 0 {
		return nil, nil
	}
	base := uintptr(rawptr(self))
	gen := (^u64)(base + uintptr(g_ivar_gen_offset))^
	if gen != h.a11y.generation {
		return nil, nil
	}
	id := dagda.Object_Id((^u64)(base + uintptr(g_ivar_id_offset))^)
	return h, node_of(&h.a11y, id)
}

@(private = "file")
selection_of :: proc "contextless" (h: ^Host, id: dagda.Object_Id) -> (anchor: int, caret: int, ok: bool) {
	if !h.text_edit.focused || h.text_edit.active_id != id {
		return 0, 0, false
	}
	return h.text_edit.session.anchor, h.text_edit.session.caret, true
}

// ---------------------------------------------------------------------------
// Geometry

@(private = "file")
window_rect_to_screen :: proc "contextless" (st: ^A11y_State, r: dagda.Rect) -> NS.Rect {
	if st.view == nil || st.window == nil {
		return {}
	}
	view_bounds := send(NS.Rect, st.view, "bounds")
	y := f64(r.y)
	if !send(bool, st.view, "isFlipped") {
		y = f64(view_bounds.size.height) - f64(r.y) - f64(r.height)
	}
	in_view := NS.Rect{{NS.Float(r.x), NS.Float(y)}, {NS.Float(r.width), NS.Float(r.height)}}
	in_window := send(NS.Rect, st.view, "convertRect:toView:", in_view, Obj(nil))
	return send(NS.Rect, st.window, "convertRectToScreen:", in_window)
}

@(private = "file")
screen_point_to_window :: proc "contextless" (st: ^A11y_State, p: NS.Point) -> (x: f32, y: f32) {
	in_window := send(NS.Point, st.window, "convertPointFromScreen:", p)
	in_view := send(NS.Point, st.view, "convertPoint:fromView:", in_window, Obj(nil))
	view_bounds := send(NS.Rect, st.view, "bounds")
	vy := f64(in_view.y)
	if !send(bool, st.view, "isFlipped") {
		vy = f64(view_bounds.size.height) - vy
	}
	return f32(in_view.x), f32(vy)
}

// ---------------------------------------------------------------------------
// Role mapping

@(private = "file")
role_string :: proc "contextless" (n: ^Resolved_A11y_Node) -> Obj {
	if n.is_toggle {
		return (Obj)(NS.AT("AXCheckBox"))
	}
	if n.is_menu_item {
		return (Obj)(NS.AT("AXMenuItem"))
	}
	switch n.role {
	case .Heading:
		return (Obj)(NS.AT("AXHeading"))
	case .Button:
		return (Obj)(NS.AT("AXButton"))
	case .Menu:
		return (Obj)(NS.AT("AXMenu"))
	case .Menu_Item:
		return (Obj)(NS.AT("AXMenuItem"))
	case .Text_Field:
		if .Editable in n.states {
			return .Multi_Line in n.states ? (Obj)(NS.AT("AXTextArea")) : (Obj)(NS.AT("AXTextField"))
		}
		return (Obj)(NS.AT("AXStaticText"))
	case .Paragraph:
		if .Editable in n.states {
			return .Single_Line in n.states ? (Obj)(NS.AT("AXTextField")) : (Obj)(NS.AT("AXTextArea"))
		}
		return (Obj)(NS.AT("AXStaticText"))
	case .Label, .Auto:
		if .Editable in n.states {
			return .Multi_Line in n.states ? (Obj)(NS.AT("AXTextArea")) : (Obj)(NS.AT("AXTextField"))
		}
		return (Obj)(NS.AT("AXStaticText"))
	}
	return (Obj)(NS.AT("AXStaticText"))
}

@(private = "file")
subrole_string :: proc "contextless" (n: ^Resolved_A11y_Node) -> Obj {
	if n.is_toggle {
		return (Obj)(NS.AT("AXToggle"))
	}
	return nil
}

// ---------------------------------------------------------------------------
// DagdaAccessibilityElement methods. Every method starts with live_node and
// answers nothing useful for a stale element.

@(private = "file")
el_role :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return (Obj)(NS.AT("AXUnknown"))}
	return role_string(n)
}

@(private = "file")
el_subrole :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	return subrole_string(n)
}

@(private = "file")
el_role_description :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	if n.role == .Heading && !n.is_toggle {
		return (Obj)(NS.AT("heading"))
	}
	if n.is_toggle {
		return (Obj)(NS.AT("toggle button"))
	}
	return NSAccessibilityRoleDescription(role_string(n), subrole_string(n))
}

@(private = "file")
el_label :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	// Static text speaks its value; giving it a label too would read it twice.
	if len(n.name) == 0 || (role_string(n) == (Obj)(NS.AT("AXStaticText")) && n.name == n.value) {
		return nil
	}
	return ns_string(n.name)
}

@(private = "file")
el_identifier :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	// The app's driver role keeps app semantics (e.g. "canvas.title")
	// beside the platform role; fall back to the stable object ID.
	if len(n.driver_role) > 0 {
		return ns_string(n.driver_role)
	}
	context = g_context
	buf: [32]u8
	return ns_string(strings.concatenate({"dagda.", u64_to_string(buf[:], u64(n.id))}, context.temp_allocator))
}

@(private = "file")
u64_to_string :: proc "contextless" (buf: []u8, v: u64) -> string {
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 || i == 0 {break}
	}
	return string(buf[i:])
}

@(private = "file")
el_value :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	if n.is_toggle {
		return ns_number(.Indeterminate in n.states ? 2 : (.Checked in n.states ? 1 : 0))
	}
	if n.role == .Heading && .Editable not_in n.states {
		return ns_number(max(n.level, 0))
	}
	if n.is_menu_item || n.role == .Button {
		return nil
	}
	if .Editable in n.states || len(n.value) > 0 {
		return ns_string(n.value)
	}
	return ns_string(n.name)
}

@(private = "file")
queue_action :: proc(h: ^Host, action: A11y_Mac_Action) -> bool {
	_, err := append(&h.a11y.actions, action)
	if err != nil {
		if len(action.text) > 0 {delete(action.text, h.a11y.allocator)}
		return false
	}
	return true
}

@(private = "file")
el_set_value :: proc "c" (self: Obj, _: objc.SEL, value: Obj) {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return}
	context = g_context
	text, ok := odin_string_from(value, h.a11y.allocator)
	if !ok {return}
	queue_action(h, {kind = .Set_Value, id = n.id, text = text})
}

@(private = "file")
el_parent :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil {return nil}
	return h.a11y.window
}

@(private = "file")
el_window :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil {return nil}
	return h.a11y.window
}

@(private = "file")
el_frame :: proc "c" (self: Obj, _: objc.SEL) -> NS.Rect {
	h, n := live_node(self)
	if n == nil {return {}}
	return window_rect_to_screen(&h.a11y, n.bounds)
}

@(private = "file")
el_is_element :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	_, n := live_node(self)
	return n != nil
}

@(private = "file")
el_is_enabled :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	_, n := live_node(self)
	return n != nil && .Disabled not_in n.states
}

@(private = "file")
el_is_focused :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	_, n := live_node(self)
	return n != nil && .Focused in n.states
}

@(private = "file")
el_set_focused :: proc "c" (self: Obj, _: objc.SEL, focused: bool) {
	h, n := live_node(self)
	if n == nil || !focused || .Focusable not_in n.states {return}
	context = g_context
	queue_action(h, {kind = .Focus, id = n.id})
}

@(private = "file")
el_perform_press :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	h, n := live_node(self)
	if n == nil || !n.can_activate || .Disabled in n.states {return false}
	context = g_context
	return queue_action(h, {kind = .Press, id = n.id})
}

@(private = "file")
el_children :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	return nil
}

// Text: AppKit text attributes, in UTF-16 code units.

@(private = "file")
el_number_of_characters :: proc "c" (self: Obj, _: objc.SEL) -> NS.Integer {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return 0}
	return NS.Integer(a11y_utf16_len(n.value))
}

@(private = "file")
el_selected_range :: proc "c" (self: Obj, _: objc.SEL) -> NS.Range {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return {}}
	anchor, caret, ok := selection_of(h, n.id)
	if !ok {return {}}
	lo, hi := min(anchor, caret), max(anchor, caret)
	a := a11y_byte_to_utf16(n.value, lo)
	b := a11y_byte_to_utf16(n.value, hi)
	return {NS.UInteger(a), NS.UInteger(b - a)}
}

@(private = "file")
el_set_selected_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return}
	context = g_context
	queue_action(h, {kind = .Set_Selection, id = n.id, start16 = int(r.location), len16 = int(r.length)})
}

@(private = "file")
el_selected_text :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return nil}
	anchor, caret, ok := selection_of(h, n.id)
	if !ok {return ns_string("")}
	lo, hi := min(anchor, caret), max(anchor, caret)
	lo, hi = clamp(lo, 0, len(n.value)), clamp(hi, 0, len(n.value))
	return ns_string(n.value[lo:hi])
}

@(private = "file")
el_set_selected_text :: proc "c" (self: Obj, _: objc.SEL, value: Obj) {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return}
	context = g_context
	text, ok := odin_string_from(value, h.a11y.allocator)
	if !ok {return}
	queue_action(h, {kind = .Replace_Selection, id = n.id, text = text})
}

@(private = "file")
line_of_byte :: proc "contextless" (s: string, b: int) -> int {
	line := 0
	for i in 0 ..< clamp(b, 0, len(s)) {
		if s[i] == '\n' {line += 1}
	}
	return line
}

@(private = "file")
el_insertion_line :: proc "c" (self: Obj, _: objc.SEL) -> NS.Integer {
	h, n := live_node(self)
	if n == nil || !is_text_role(n) {return 0}
	_, caret, ok := selection_of(h, n.id)
	if !ok {return 0}
	return NS.Integer(line_of_byte(n.value, caret))
}

@(private = "file")
el_visible_range :: proc "c" (self: Obj, _: objc.SEL) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return {}}
	return {0, NS.UInteger(a11y_utf16_len(n.value))}
}

@(private = "file")
range_text :: proc "contextless" (n: ^Resolved_A11y_Node, r: NS.Range) -> (string, bool) {
	total := a11y_utf16_len(n.value)
	if int(r.location) > total || int(r.location + r.length) > total {
		return "", false
	}
	a := a11y_utf16_to_byte(n.value, int(r.location))
	b := a11y_utf16_to_byte(n.value, int(r.location + r.length))
	return n.value[a:max(a, b)], true
}

@(private = "file")
el_string_for_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) -> Obj {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return nil}
	s, ok := range_text(n, r)
	if !ok {return nil}
	return ns_string(s)
}

@(private = "file")
el_attributed_string_for_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) -> Obj {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return nil}
	s, ok := range_text(n, r)
	if !ok {return nil}
	attr := send(Obj, lookup_class("NSAttributedString"), "alloc")
	attr = send(Obj, attr, "initWithString:", ns_string(s))
	return autoreleased(attr)
}

@(private = "file")
el_line_for_index :: proc "c" (self: Obj, _: objc.SEL, index: NS.Integer) -> NS.Integer {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return 0}
	return NS.Integer(line_of_byte(n.value, a11y_utf16_to_byte(n.value, int(index))))
}

@(private = "file")
el_range_for_line :: proc "c" (self: Obj, _: objc.SEL, line: NS.Integer) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) || line < 0 {return {}}
	s := n.value
	start, current := 0, 0
	for current < int(line) {
		idx := strings.index_byte(s[start:], '\n')
		if idx < 0 {return {}}
		start += idx + 1
		current += 1
	}
	end := len(s)
	if idx := strings.index_byte(s[start:], '\n'); idx >= 0 {
		end = start + idx + 1 // include the line break, as NSTextView does
	}
	a := a11y_byte_to_utf16(s, start)
	b := a11y_byte_to_utf16(s, end)
	return {NS.UInteger(a), NS.UInteger(b - a)}
}

@(private = "file")
el_range_for_index :: proc "c" (self: Obj, _: objc.SEL, index: NS.Integer) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text_role(n) {return {}}
	context = g_context
	s := n.value
	b := dagda.clamp_grapheme_boundary(s, a11y_utf16_to_byte(s, int(index)))
	if b >= len(s) {
		return {NS.UInteger(a11y_utf16_len(s)), 0}
	}
	e := b
	for e < len(s) {
		_, size := utf8.decode_rune_in_string(s[e:])
		if size <= 0 {break}
		e += size
		if dagda.clamp_grapheme_boundary(s, e) == e {break}
	}
	a := a11y_byte_to_utf16(s, b)
	return {NS.UInteger(a), NS.UInteger(a11y_byte_to_utf16(s, e) - a)}
}

// el_frame_for_range reports the caret rectangle when the range starts at the
// caret of the focused field, and the field's bounds otherwise.
@(private = "file")
el_frame_for_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) -> NS.Rect {
	h, n := live_node(self)
	if n == nil {return {}}
	context = g_context
	if _, caret, ok := selection_of(h, n.id); ok && is_text_role(n) {
		if a11y_utf16_to_byte(n.value, int(r.location)) == caret && r.length == 0 {
			cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, n.bounds, n.value, .Multi_Line in n.states)
			return window_rect_to_screen(&h.a11y, {x = cx, y = cy, width = 1, height = max(px, 1)})
		}
	}
	return window_rect_to_screen(&h.a11y, n.bounds)
}

// isAccessibilitySelectorAllowed: keeps the attribute and action lists
// honest: text attributes only on editable text, AXPress only when the
// element can be activated, a settable value only on editable text.
@(private = "file")
el_selector_allowed :: proc "c" (self: Obj, _: objc.SEL, sel: objc.SEL) -> bool {
	_, n := live_node(self)
	if n == nil {return false}
	name := string(objc.sel_getName(sel))
	switch name {
	case "accessibilityPerformPress":
		return n.can_activate && .Disabled not_in n.states
	case "setAccessibilityFocused:":
		return .Focusable in n.states
	case "setAccessibilityValue:",
	     "accessibilityNumberOfCharacters",
	     "accessibilitySelectedTextRange",
	     "setAccessibilitySelectedTextRange:",
	     "accessibilitySelectedText",
	     "setAccessibilitySelectedText:",
	     "accessibilityInsertionPointLineNumber",
	     "accessibilityVisibleCharacterRange",
	     "accessibilityStringForRange:",
	     "accessibilityAttributedStringForRange:",
	     "accessibilityLineForIndex:",
	     "accessibilityRangeForLine:",
	     "accessibilityRangeForIndex:",
	     "accessibilityFrameForRange:":
		return is_text_role(n)
	}
	return true
}

@(private = "file")
register_element_class :: proc() -> bool {
	if g_element_class != nil {
		return true
	}
	super := objc.objc_lookUpClass("NSAccessibilityElement")
	if super == nil {
		return false
	}
	cls := objc.objc_lookUpClass("DagdaAccessibilityElement")
	if cls == nil {
		cls = objc.objc_allocateClassPair(super, "DagdaAccessibilityElement", 0)
		if cls == nil {
			return false
		}
		ok := objc.class_addIvar(cls, "dagdaObjectId", 8, 3, "Q")
		ok &= objc.class_addIvar(cls, "dagdaGeneration", 8, 3, "Q")
		if !ok {
			objc.objc_disposeClassPair(cls)
			return false
		}
		RECT :: "{CGRect={CGPoint=dd}{CGSize=dd}}"
		RANGE :: "{_NSRange=QQ}"
		Method :: struct {
			sel:   cstring,
			imp:   rawptr,
			types: cstring,
		}
		methods := [?]Method{
			{"accessibilityRole", rawptr(el_role), "@@:"},
			{"accessibilitySubrole", rawptr(el_subrole), "@@:"},
			{"accessibilityRoleDescription", rawptr(el_role_description), "@@:"},
			{"accessibilityLabel", rawptr(el_label), "@@:"},
			{"accessibilityIdentifier", rawptr(el_identifier), "@@:"},
			{"accessibilityValue", rawptr(el_value), "@@:"},
			{"setAccessibilityValue:", rawptr(el_set_value), "v@:@"},
			{"accessibilityParent", rawptr(el_parent), "@@:"},
			{"accessibilityWindow", rawptr(el_window), "@@:"},
			{"accessibilityTopLevelUIElement", rawptr(el_window), "@@:"},
			{"accessibilityChildren", rawptr(el_children), "@@:"},
			{"accessibilityFrame", rawptr(el_frame), RECT + "@:"},
			{"isAccessibilityElement", rawptr(el_is_element), "B@:"},
			{"isAccessibilityEnabled", rawptr(el_is_enabled), "B@:"},
			{"isAccessibilityFocused", rawptr(el_is_focused), "B@:"},
			{"setAccessibilityFocused:", rawptr(el_set_focused), "v@:B"},
			{"accessibilityPerformPress", rawptr(el_perform_press), "B@:"},
			{"accessibilityNumberOfCharacters", rawptr(el_number_of_characters), "q@:"},
			{"accessibilitySelectedTextRange", rawptr(el_selected_range), RANGE + "@:"},
			{"setAccessibilitySelectedTextRange:", rawptr(el_set_selected_range), "v@:" + RANGE},
			{"accessibilitySelectedText", rawptr(el_selected_text), "@@:"},
			{"setAccessibilitySelectedText:", rawptr(el_set_selected_text), "v@:@"},
			{"accessibilityInsertionPointLineNumber", rawptr(el_insertion_line), "q@:"},
			{"accessibilityVisibleCharacterRange", rawptr(el_visible_range), RANGE + "@:"},
			{"accessibilityStringForRange:", rawptr(el_string_for_range), "@@:" + RANGE},
			{"accessibilityAttributedStringForRange:", rawptr(el_attributed_string_for_range), "@@:" + RANGE},
			{"accessibilityLineForIndex:", rawptr(el_line_for_index), "q@:q"},
			{"accessibilityRangeForLine:", rawptr(el_range_for_line), RANGE + "@:q"},
			{"accessibilityRangeForIndex:", rawptr(el_range_for_index), RANGE + "@:q"},
			{"accessibilityFrameForRange:", rawptr(el_frame_for_range), RECT + "@:" + RANGE},
			{"isAccessibilitySelectorAllowed:", rawptr(el_selector_allowed), "B@::"},
		}
		for m in methods {
			if !objc.class_addMethod(cls, objc.sel_registerName(m.sel), objc.IMP(m.imp), m.types) {
				objc.objc_disposeClassPair(cls)
				return false
			}
		}
		objc.objc_registerClassPair(cls)
	}
	id_ivar := objc.class_getInstanceVariable(cls, "dagdaObjectId")
	gen_ivar := objc.class_getInstanceVariable(cls, "dagdaGeneration")
	if id_ivar == nil || gen_ivar == nil {
		return false
	}
	g_ivar_id_offset = int(objc.ivar_getOffset(id_ivar))
	g_ivar_gen_offset = int(objc.ivar_getOffset(gen_ivar))
	g_element_class = cls
	return true
}

@(private = "file")
element_create :: proc(st: ^A11y_State, id: dagda.Object_Id) -> Obj {
	o := send(Obj, (Obj)(g_element_class), "alloc")
	o = send(Obj, o, "init")
	if o == nil {
		return nil
	}
	base := uintptr(rawptr(o))
	(^u64)(base + uintptr(g_ivar_id_offset))^ = u64(id)
	(^u64)(base + uintptr(g_ivar_gen_offset))^ = st.generation
	return o
}

// ---------------------------------------------------------------------------
// Guarded methods on SDL's classes

@(private = "file")
Children_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL) -> Obj
@(private = "file")
Hit_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL, p: NS.Point) -> Obj
@(private = "file")
Focus_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL) -> Obj

@(private = "file")
patched_entry :: proc "contextless" (self: Obj) -> ^Patched_Class {
	cls := objc.object_getClass((objc.id)(self))
	for cls != nil {
		for i in 0 ..< g_patched_count {
			if g_patched[i].cls == cls {
				return &g_patched[i]
			}
		}
		cls = objc.class_getSuperclass(cls)
	}
	return nil
}

@(private = "file")
host_for_view :: proc "contextless" (self: Obj) -> ^Host {
	h := g_host
	if h == nil || !h.a11y.active || pthread_main_np() == 0 || self != h.a11y.view {
		return nil
	}
	return h
}

@(private = "file")
view_children :: proc "c" (self: Obj, cmd: objc.SEL) -> Obj {
	if h := host_for_view(self); h != nil && h.a11y.children != nil {
		return h.a11y.children
	}
	entry := patched_entry(self)
	if entry == nil || entry.children == nil {return nil}
	return (Children_Proc)(entry.children)(self, cmd)
}

@(private = "file")
view_hit_test :: proc "c" (self: Obj, cmd: objc.SEL, p: NS.Point) -> Obj {
	if h := host_for_view(self); h != nil {
		x, y := screen_point_to_window(&h.a11y, p)
		// Topmost wins: later elements paint over earlier ones.
		#reverse for n in h.a11y.nodes {
			b := n.bounds
			if x >= b.x && y >= b.y && x < b.x + b.width && y < b.y + b.height {
				if el, ok := h.a11y.elements[n.id]; ok {
					return el
				}
			}
		}
	}
	entry := patched_entry(self)
	if entry == nil || entry.hit == nil {return nil}
	return (Hit_Proc)(entry.hit)(self, cmd, p)
}

@(private = "file")
focused_element :: proc "contextless" (h: ^Host) -> Obj {
	for &n in h.a11y.nodes {
		if .Focused in n.states {
			if el, ok := h.a11y.elements[n.id]; ok {
				return el
			}
		}
	}
	return nil
}

// any_focus serves accessibilityFocusedUIElement for SDL's window, content
// view and IME responder: the focused Dagda element if there is one.
@(private = "file")
any_focus :: proc "c" (self: Obj, cmd: objc.SEL) -> Obj {
	h := g_host
	if h != nil && h.a11y.active && pthread_main_np() != 0 && (self == h.a11y.view || self == h.a11y.window || view_in_host(h, self)) {
		if el := focused_element(h); el != nil {
			return el
		}
	}
	entry := patched_entry(self)
	if entry == nil || entry.focus == nil {return nil}
	return (Focus_Proc)(entry.focus)(self, cmd)
}

@(private = "file")
view_in_host :: proc "contextless" (h: ^Host, o: Obj) -> bool {
	return h.a11y.view != nil && is_kind_of(o, "NSView") && send(bool, o, "isDescendantOf:", h.a11y.view)
}

// patch_class adds or replaces the guarded methods on cls, keeping the
// implementations it had (its own or inherited) for every other object.
@(private = "file")
patch_class :: proc(cls: objc.Class, children: bool, hit: bool, focus: bool) -> bool {
	for i in 0 ..< g_patched_count {
		if g_patched[i].cls == cls {
			return true
		}
	}
	if g_patched_count == len(g_patched) {
		return false
	}
	entry := Patched_Class{cls = cls}
	RECT_PT :: "@@:{CGPoint=dd}"
	install :: proc(cls: objc.Class, name: cstring, imp: rawptr, types: cstring) -> rawptr {
		sel := objc.sel_registerName(name)
		original := rawptr(objc.class_getMethodImplementation(cls, sel))
		if !objc.class_addMethod(cls, sel, objc.IMP(imp), types) {
			original = rawptr(objc.class_replaceMethod(cls, sel, objc.IMP(imp), types))
		}
		return original
	}
	if children {entry.children = install(cls, "accessibilityChildren", rawptr(view_children), "@@:")}
	if hit {entry.hit = install(cls, "accessibilityHitTest:", rawptr(view_hit_test), RECT_PT)}
	if focus {entry.focus = install(cls, "accessibilityFocusedUIElement", rawptr(any_focus), "@@:")}
	g_patched[g_patched_count] = entry
	g_patched_count += 1
	return true
}

// patch_first_responder covers SDL's IME responder view, which becomes first
// responder while text input is active, so AppKit asks it for the focus.
@(private = "file")
patch_first_responder :: proc(h: ^Host) {
	fr := send(Obj, h.a11y.window, "firstResponder")
	if fr == nil || fr == h.a11y.window || fr == h.a11y.view || !view_in_host(h, fr) {
		return
	}
	if patched_entry(fr) == nil {
		_ = patch_class(objc.object_getClass((objc.id)(fr)), false, false, true)
	}
}

// ---------------------------------------------------------------------------
// Host hooks

@(private = "package")
a11y_init :: proc(h: ^Host) {
	if h.a11y.active || h.window == nil {
		return
	}
	if v := os.get_env("DAGDA_ACCESSIBILITY", context.temp_allocator); v == "0" {
		return
	}
	if string(sdl.GetCurrentVideoDriver()) != "cocoa" {
		return
	}
	if pthread_main_np() == 0 || g_host != nil {
		return
	}
	props := sdl.GetWindowProperties(h.window)
	window := (Obj)(sdl.GetPointerProperty(props, sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
	if window == nil {
		return
	}
	pool := pool_push()
	defer pool_pop(pool)
	view := send(Obj, window, "contentView")
	if view == nil || !register_element_class() {
		return
	}
	if !patch_class(objc.object_getClass((objc.id)(view)), true, true, true) ||
	   !patch_class(objc.object_getClass((objc.id)(window)), false, false, true) {
		return
	}
	g_generation += 1
	g_context = context
	h.a11y.allocator = context.allocator
	h.a11y.window = window
	h.a11y.view = view
	h.a11y.generation = g_generation
	h.a11y.active = true
	h.a11y.trace = os.get_env("DAGDA_ACCESSIBILITY_TRACE", context.temp_allocator) == "1"
	g_host = h
	a11y_sync(h)
	if h.a11y.trace {
		fmt.eprintf(
			"a11y-macos: active generation=%d window=%s view=%s elements=%d\n",
			h.a11y.generation,
			objc.object_getClassName((objc.id)(window)),
			objc.object_getClassName((objc.id)(view)),
			len(h.a11y.elements),
		)
	}
}

@(private = "package")
a11y_destroy :: proc(h: ^Host) {
	st := &h.a11y
	if !st.active {
		return
	}
	pool := pool_push()
	defer pool_pop(pool)
	// Tell clients every element is gone, then retire them: stale elements
	// answer nothing even if a client still holds them.
	for _, el in st.elements {
		post(el, "AXUIElementDestroyed")
	}
	st.active = false
	g_host = nil
	released := 0
	for _, el in st.elements {
		(^u64)(uintptr(rawptr(el)) + uintptr(g_ivar_gen_offset))^ = 0
		send(nil, el, "release")
		released += 1
	}
	delete(st.elements)
	if st.trace {
		fmt.eprintf("a11y-macos: teardown generation=%d released=%d pending_actions=%d\n", st.generation, released, len(st.actions))
	}
	if st.children != nil {
		send(nil, st.children, "release")
	}
	for _, v in st.prev_values {delete(v, st.allocator)}
	delete(st.prev_values)
	for _, v in st.prev_names {delete(v, st.allocator)}
	delete(st.prev_names)
	for a in st.actions {
		if len(a.text) > 0 {delete(a.text, st.allocator)}
	}
	delete(st.actions)
	delete(st.nodes)
	st^ = {}
}

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	st := &h.a11y
	if !st.active {
		return
	}
	pool := pool_push()
	defer pool_pop(pool)
	patch_first_responder(h)
	if len(st.actions) == 0 {
		return
	}
	// Apply in arrival order. Handlers may rebuild and resync, which never
	// queues more actions (only AppKit calls do), so the slice is stable.
	actions := st.actions
	st.actions = {}
	defer {
		for a in actions {
			if len(a.text) > 0 {delete(a.text, st.allocator)}
		}
		delete(actions)
	}
	for a in actions {
		if st.rebuild_failed || !st.active {
			break
		}
		switch a.kind {
		case .Press:
			_ = mac_activate(h, a.id)
		case .Focus:
			_ = mac_focus(h, a.id)
		case .Set_Value:
			el, found := dagda.find(h.frame, a.id)
			if found {
				_ = mac_replace(h, a.id, 0, len(el.text), a.text)
			}
		case .Replace_Selection:
			if mac_focus(h, a.id) {
				lo, hi := dagda.selection_bounds(&h.text_edit.session)
				_ = mac_replace(h, a.id, lo, hi, a.text)
			}
		case .Set_Selection:
			_ = mac_select(h, a.id, a.start16, a.len16)
		}
	}
	if st.active && !st.rebuild_failed {
		if !host_sync_text_selection(h) {
			st.rebuild_failed = true
		}
		a11y_sync(h)
	}
}

@(private = "package")
a11y_sync :: proc(h: ^Host) {
	st := &h.a11y
	if !st.active {
		return
	}
	pool := pool_push()
	defer pool_pop(pool)
	context.allocator = st.allocator

	clear(&st.nodes)
	for el in h.frame.elements {
		if is_exposed(el) {
			append(&st.nodes, a11y_resolve_element(h, el))
		}
	}

	// Reconcile element objects by stable ID.
	changed_set := false
	seen := make(map[dagda.Object_Id]bool, len(st.nodes), context.temp_allocator)
	for n in st.nodes {
		seen[n.id] = true
		if _, ok := st.elements[n.id]; !ok {
			if el := element_create(st, n.id); el != nil {
				st.elements[n.id] = el
				changed_set = true
				if st.synced {post(el, "AXCreated")}
			}
		}
	}
	removed := make([dynamic]dagda.Object_Id, context.temp_allocator)
	for id in st.elements {
		if !seen[id] {append(&removed, id)}
	}
	for id in removed {
		el := st.elements[id]
		post(el, "AXUIElementDestroyed")
		(^u64)(uintptr(rawptr(el)) + uintptr(g_ivar_gen_offset))^ = 0
		send(nil, el, "release")
		delete_key(&st.elements, id)
		if v, ok := st.prev_values[id]; ok {delete(v); delete_key(&st.prev_values, id)}
		if v, ok := st.prev_names[id]; ok {delete(v); delete_key(&st.prev_names, id)}
		changed_set = true
	}
	if changed_set || st.children == nil {
		objs := make([dynamic]Obj, 0, len(st.nodes), context.temp_allocator)
		for n in st.nodes {
			if el, ok := st.elements[n.id]; ok {append(&objs, el)}
		}
		if st.children != nil {send(nil, st.children, "release")}
		st.children = send(Obj, ns_array(objs[:]), "retain")
		if st.synced {post(st.window, "AXLayoutChanged")}
	}

	// Change notifications: name and value per element, then focus, then
	// selection of the focused field.
	value_changed_focused := false
	for &n in st.nodes {
		el := st.elements[n.id]
		if el == nil {continue}
		if prev, ok := st.prev_names[n.id]; !ok || prev != n.name {
			if ok {delete(prev)}
			st.prev_names[n.id] = strings.clone(n.name)
			if ok && st.synced {post(el, "AXTitleChanged")}
		}
		if prev, ok := st.prev_values[n.id]; !ok || prev != n.value {
			if ok && st.synced {
				post_value_changed(el, &n, prev)
				if .Focused in n.states {value_changed_focused = true}
			}
			if ok {delete(prev)}
			st.prev_values[n.id] = strings.clone(n.value)
		}
	}

	has_focus := false
	focus_id: dagda.Object_Id
	for n in st.nodes {
		if .Focused in n.states {
			has_focus, focus_id = true, n.id
			break
		}
	}
	if has_focus && (!st.has_prev_focus || st.prev_focus != focus_id) {
		post(st.elements[focus_id], "AXFocusedUIElementChanged")
	}
	st.has_prev_focus, st.prev_focus = has_focus, focus_id

	sel: A11y_Mac_Selection
	if h.text_edit.focused {
		sel = {true, h.text_edit.active_id, h.text_edit.session.anchor, h.text_edit.session.caret}
	}
	if sel.active && sel != st.prev_selection && st.synced && !value_changed_focused {
		post(st.elements[sel.id], "AXSelectedTextChanged")
	}
	st.prev_selection = sel
	st.synced = true
}

// post_value_changed posts AXValueChanged. For an edited text field it adds
// the AXTextStateChangeType / AXTextChangeValues user info that WebKit and
// Chromium send, which VoiceOver uses for typing echo.
@(private = "file")
post_value_changed :: proc(el: Obj, n: ^Resolved_A11y_Node, prev: string) {
	if !is_text_role(n) {
		post(el, "AXValueChanged")
		return
	}
	AX_TEXT_EDIT_TYPE_DELETE :: 1
	AX_TEXT_EDIT_TYPE_INSERT :: 2
	AX_TEXT_EDIT_TYPE_TYPING :: 3
	AX_TEXT_STATE_CHANGE_TYPE_EDIT :: 1
	diff := a11y_text_diff(prev, n.value)
	edit_keys := [2]Obj{(Obj)(NS.AT("AXTextEditType")), (Obj)(NS.AT("AXTextChangeValue"))}
	changes: [2]Obj
	count := 0
	if diff.has_delete {
		vals := [2]Obj{ns_number(AX_TEXT_EDIT_TYPE_DELETE), ns_string(diff.del_text)}
		changes[count] = ns_dictionary(vals[:], edit_keys[:])
		count += 1
	}
	if diff.has_insert {
		kind := diff.has_delete ? AX_TEXT_EDIT_TYPE_INSERT : AX_TEXT_EDIT_TYPE_TYPING
		vals := [2]Obj{ns_number(kind), ns_string(diff.ins_text)}
		changes[count] = ns_dictionary(vals[:], edit_keys[:])
		count += 1
	}
	if count == 0 {
		post(el, "AXValueChanged")
		return
	}
	info_keys := [2]Obj{(Obj)(NS.AT("AXTextStateChangeType")), (Obj)(NS.AT("AXTextChangeValues"))}
	info_vals := [2]Obj{ns_number(AX_TEXT_STATE_CHANGE_TYPE_EDIT), ns_array(changes[:count])}
	NSAccessibilityPostNotificationWithUserInfo(el, (Obj)(NS.AT("AXValueChanged")), ns_dictionary(info_vals[:], info_keys[:]))
}

// ---------------------------------------------------------------------------
// Actions, applied on the host thread from a11y_poll.
// TODO(shared contract): move focus/activate/replace into a11y.odin so every
// adapter uses one implementation (the Linux prototype has the same three).

@(private = "file")
mac_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || !is_exposed(el) {
		return false
	}
	if text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
		_ = focus_clear(&h.focus)
		if !h.text_edit.focused || h.text_edit.active_id != id {
			if !text_edit_focus_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, h.app.editable_text_targets, h.app.multiline_text_targets) {
				return false
			}
		}
		h.needs_redraw = true
		return true
	}
	if is_focusable(el) {
		_ = text_edit_blur(&h.text_edit, h.ime_window)
		_ = focus_cancel_pending_space(&h.focus)
		h.focus.has_focus = true
		h.focus.focused_id = id
		h.needs_redraw = true
		return true
	}
	return false
}

@(private = "file")
mac_activate :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || !is_exposed(el) || .Activate not_in el.actions {
		return false
	}
	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local}
	local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil ? action_dispatch_trampoline : nil
	if dagda.invoke(h.frame, id, .Activate, local_handler, &local_action) != .Applied {
		return false
	}
	if !host_rebuild_frame(h) {
		h.a11y.rebuild_failed = true
		return false
	}
	h.needs_redraw = true
	return true
}

// mac_replace replaces committed bytes [start, end) of id through the app's
// on_commit, as typed input does, then rebuilds.
@(private = "file")
mac_replace :: proc(h: ^Host, id: dagda.Object_Id, start: int, end: int, inserted: string) -> bool {
	if h.app.text_edit.on_commit == nil || !mac_focus(h, id) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found {
		return false
	}
	if !text_edit_is_multiline(h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets, id) && strings.contains_any(inserted, "\r\n") {
		return false
	}
	lo := dagda.clamp_grapheme_boundary(el.text, min(start, end))
	hi := dagda.clamp_grapheme_boundary(el.text, max(start, end))
	edit := dagda.replace_range(&h.text_edit.session, el.text, lo, hi, inserted)
	if edit.err != .None {
		dagda.edit_destroy(&h.text_edit.session, &edit)
		return false
	}
	if !edit.changed {
		dagda.set_caret(&h.text_edit.session, el.text, edit.caret, false)
		dagda.edit_destroy(&h.text_edit.session, &edit)
		h.needs_redraw = true
		return true
	}
	if !h.app.text_edit.on_commit(h.app.user_data, id, edit.text) {
		dagda.edit_destroy(&h.text_edit.session, &edit)
		return false
	}
	if !host_rebuild_frame(h) {
		dagda.edit_destroy(&h.text_edit.session, &edit)
		h.a11y.rebuild_failed = true
		return false
	}
	text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return true
}

@(private = "file")
mac_select :: proc(h: ^Host, id: dagda.Object_Id, start16: int, len16: int) -> bool {
	if !mac_focus(h, id) {
		return false
	}
	el, found := dagda.find(h.frame, id)
	if !found || dagda.is_composing(&h.text_edit.session) {
		return false
	}
	lo, hi := a11y_utf16_range_to_bytes(el.text, start16, len16)
	dagda.set_caret(&h.text_edit.session, el.text, lo, false)
	dagda.set_caret(&h.text_edit.session, el.text, hi, true)
	h.text_edit.has_preferred_x = false
	text_edit_update_ime_area(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	h.needs_redraw = true
	return true
}
