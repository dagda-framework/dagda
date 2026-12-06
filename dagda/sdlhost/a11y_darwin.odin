#+build darwin
package sdlhost

// macOS NSAccessibility adapter.
//
// Projects the shared A11y_Model (a11y_model.odin) onto AppKit inside SDL's
// Cocoa window:
//
//   AXApplication
//     AXWindow (SDL's NSWindow)
//       SDL content view (ignored, so its children are promoted to the window)
//         one DagdaAccessibilityElement per model node: canvas elements,
//         menu-bar titles (AXMenuBarItem) and, while a menu is open,
//         AXMenu > AXMenuItem from the resolved driver overlay
//
// Threading. SDL runs the Cocoa event loop on the main thread, which is the
// host thread, so AppKit calls these methods on the host thread while SDL
// pumps events. Getters read the model. Requests that change state (press,
// focus, value, selection) are queued and applied by a11y_poll on the next
// loop turn, outside the event pump, through the same focus, dagda.invoke,
// menu and on_commit paths as pointer and keyboard input.
//
// Cost. a11y_sync asks the model what changed. With nothing changed it
// returns without touching AppKit or allocating. Element objects and child
// arrays are rebuilt only on a structure change.
//
// Contract. A node accepts only what its role allows: respondsToSelector:,
// isAccessibilitySelectorAllowed: and accessibilityIsAttributeSettable:
// report the same rules, and every setter checks them again. NSAccessibility
// Element itself implements every setter, so without this AppKit reports any
// attribute settable on any element.
//
// SDL views. The adapter adds guarded accessibilityChildren,
// accessibilityHitTest: and accessibilityFocusedUIElement methods to the
// classes of SDL's content view, window and IME responder. Each acts only for
// the objects of the running host and otherwise calls the implementation the
// class had before. a11y_destroy turns them into pass-throughs and releases
// every element; the classes and methods stay registered for the process.
//
// Text offsets. AppKit text ranges count UTF-16 code units. Dagda offsets
// are UTF-8 bytes on grapheme boundaries. Conversions clamp to the text and
// round to grapheme boundaries before reaching dagda.Text_Session.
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
	NSAccessibilityException: Obj // NSString constants
	NSAccessibilityErrorCodeExceptionInfo: Obj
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
	trace:          bool,
	trace_calls:    bool, // DAGDA_ACCESSIBILITY_TRACE=2: also log write entry points
	window:         Obj, // SDL's NSWindow, owned by SDL
	view:           Obj, // its content view, owned by SDL
	generation:     u64, // stamps this run's elements; stale elements answer nothing
	model:          A11y_Model,
	elements:       map[A11y_Key]Obj, // retained DagdaAccessibilityElement per node
	root_children:  Obj, // retained NSArray: nodes without a parent
	child_arrays:   map[A11y_Key]Obj, // retained NSArray per parent with children
	prev_values:    map[A11y_Key]string, // cloned, for change notifications
	prev_names:     map[A11y_Key]string, // cloned
	prev_numbers:   map[A11y_Key]int,    // numeric AXValue (toggle state, heading level) last reported
	synced:         bool,
	actions:        [dynamic]A11y_Mac_Action,
	// Reused scratch, so structure changes allocate only on growth.
	scratch_keys:   [dynamic]A11y_Key,
	scratch_objs:   [dynamic]Obj,
	allocator:      runtime.Allocator,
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
	key:     A11y_Key,
	text:    string, // owned by A11y_State.allocator
	start16: int,
	len16:   int,
}

// The running host whose window the adapter serves. sdlhost runs one window
// per process; a later run starts a new generation.
@(private = "file")
g_host: ^Host
@(private = "file")
g_context: runtime.Context
@(private = "file")
g_generation: u64

@(private = "file")
g_element_class: objc.Class
@(private = "file")
g_ivar_id_offset: int
@(private = "file")
g_ivar_kind_offset: int
@(private = "file")
g_ivar_gen_offset: int
// NSAccessibilityElement's implementations, for selectors the element class overrides.
@(private = "file")
g_super_responds: rawptr
@(private = "file")
g_super_attribute_value: rawptr
@(private = "file")
g_super_attribute_names: rawptr

@(private = "file")
Patched_Class :: struct {
	cls:      objc.Class,
	children: rawptr, // previous IMPs
	hit:      rawptr,
	focus:    rawptr,
}
@(private = "file")
g_patched: [8]Patched_Class
@(private = "file")
g_patched_count: int

// ---------------------------------------------------------------------------
// Objective-C helpers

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

@(private = "file")
ns_equal :: proc "contextless" (a: Obj, b: Obj) -> bool {
	return a != nil && b != nil && send(bool, a, "isEqualToString:", b)
}

// odin_string_from returns a clone of an NSString or NSAttributedString.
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
// UTF-16 <-> UTF-8 offsets (AppKit and UI Automation count UTF-16 units)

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
// Element identity

@(private = "file")
element_key :: proc "contextless" (self: Obj) -> (A11y_Key, u64) {
	base := uintptr(rawptr(self))
	id := dagda.Object_Id((^u64)(base + uintptr(g_ivar_id_offset))^)
	kind := A11y_Node_Kind((^u8)(base + uintptr(g_ivar_kind_offset))^)
	gen := (^u64)(base + uintptr(g_ivar_gen_offset))^
	return {id, kind}, gen
}

@(private = "file")
retire_element :: proc "contextless" (el: Obj) {
	(^u64)(uintptr(rawptr(el)) + uintptr(g_ivar_gen_offset))^ = 0
}

// live_node returns the model node behind an element object, or nil if the
// element belongs to a previous run or was retired, the adapter is
// inactive, or the call is not on the host thread.
@(private = "file")
live_node :: proc "contextless" (self: Obj) -> (^Host, ^A11y_Model_Node) {
	h := g_host
	if h == nil || !h.a11y.active || pthread_main_np() == 0 {
		return nil, nil
	}
	key, gen := element_key(self)
	if gen != h.a11y.generation {
		return nil, nil
	}
	return h, a11y_model_find(&h.a11y.model, key)
}

@(private = "file")
is_text :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.key.kind == .Element && .Editable in n.states
}

@(private = "file")
enabled :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return .Disabled not_in n.states
}

@(private = "file")
can_press :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.can_activate && enabled(n)
}

@(private = "file")
can_focus :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.key.kind == .Element && .Focusable in n.states && enabled(n)
}

@(private = "file")
can_edit :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return is_text(n) && enabled(n)
}

@(private = "file")
selection_of :: proc "contextless" (h: ^Host, id: dagda.Object_Id) -> (anchor: int, caret: int, ok: bool) {
	if !h.text_edit.focused || h.text_edit.active_id != id {
		return 0, 0, false
	}
	return h.text_edit.session.anchor, h.text_edit.session.caret, true
}

// ---------------------------------------------------------------------------
// The node contract: what each node accepts

@(private = "file")
TEXT_SELECTORS :: [?]string{
	"accessibilityNumberOfCharacters",
	"accessibilitySelectedTextRange",
	"accessibilitySelectedText",
	"accessibilityInsertionPointLineNumber",
	"accessibilityVisibleCharacterRange",
	"accessibilityStringForRange:",
	"accessibilityAttributedStringForRange:",
	"accessibilityLineForIndex:",
	"accessibilityRangeForLine:",
	"accessibilityRangeForIndex:",
	"accessibilityFrameForRange:",
}

// contract_allows answers for the selectors the contract governs. governed
// is false for every other selector, which keeps its default.
@(private = "file")
contract_allows :: proc "contextless" (n: ^A11y_Model_Node, name: string) -> (allowed: bool, governed: bool) {
	switch name {
	case "accessibilityPerformPress":
		return can_press(n), true
	case "setAccessibilityFocused:":
		return can_focus(n), true
	case "setAccessibilityValue:", "setAccessibilitySelectedTextRange:", "setAccessibilitySelectedText:":
		return can_edit(n), true
	}
	for s in TEXT_SELECTORS {
		if s == name {
			return is_text(n), true
		}
	}
	// NSAccessibilityElement implements every other property setter
	// (setAccessibilityLabel:, setAccessibilityRole:, ...): none are offered.
	if has_prefix(name, "setAccessibility") {
		return false, true
	}
	return false, false
}

@(private = "file")
has_prefix :: proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private = "file")
attribute_settable :: proc "contextless" (n: ^A11y_Model_Node, attribute: string) -> bool {
	switch attribute {
	case "AXValue", "AXSelectedTextRange", "AXSelectedText":
		return can_edit(n)
	case "AXFocused":
		return can_focus(n)
	}
	return false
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
Mac_Role :: enum {
	Static_Text,
	Heading,
	Text_Field,
	Text_Area,
	Button,
	Toggle,
	Menu_Bar_Item,
	Menu,
	Menu_Item,
}

@(private = "file")
mac_role :: proc "contextless" (n: ^A11y_Model_Node) -> Mac_Role {
	switch n.key.kind {
	case .Menu_Bar_Item:
		return .Menu_Bar_Item
	case .Menu:
		return .Menu
	case .Menu_Item:
		return .Menu_Item
	case .Element:
	}
	if n.is_toggle {
		return .Toggle
	}
	if .Editable in n.states {
		return .Multi_Line in n.states ? .Text_Area : .Text_Field
	}
	#partial switch n.role {
	case .Heading:
		return .Heading
	case .Button:
		return .Button
	case .Menu_Item:
		return .Menu_Item
	}
	return .Static_Text
}

@(private = "file")
role_string :: proc "contextless" (r: Mac_Role) -> Obj {
	switch r {
	case .Static_Text:   return (Obj)(NS.AT("AXStaticText"))
	case .Heading:       return (Obj)(NS.AT("AXHeading"))
	case .Text_Field:    return (Obj)(NS.AT("AXTextField"))
	case .Text_Area:     return (Obj)(NS.AT("AXTextArea"))
	case .Button:        return (Obj)(NS.AT("AXButton"))
	case .Toggle:        return (Obj)(NS.AT("AXCheckBox"))
	case .Menu_Bar_Item: return (Obj)(NS.AT("AXMenuBarItem"))
	case .Menu:          return (Obj)(NS.AT("AXMenu"))
	case .Menu_Item:     return (Obj)(NS.AT("AXMenuItem"))
	}
	return (Obj)(NS.AT("AXUnknown"))
}

// ---------------------------------------------------------------------------
// DagdaAccessibilityElement methods. Each starts with live_node and answers
// nothing useful for a stale element.

@(private = "file")
el_role :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return (Obj)(NS.AT("AXUnknown"))}
	return role_string(mac_role(n))
}

@(private = "file")
el_subrole :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil || mac_role(n) != .Toggle {return nil}
	return (Obj)(NS.AT("AXToggle"))
}

@(private = "file")
el_role_description :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	#partial switch r := mac_role(n); r {
	case .Heading:
		return (Obj)(NS.AT("heading"))
	case .Toggle:
		return (Obj)(NS.AT("toggle button"))
	case:
		return NSAccessibilityRoleDescription(role_string(r), nil)
	}
}

@(private = "file")
el_label :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil || len(n.name) == 0 {return nil}
	// Static text speaks its value; a matching label would read it twice.
	if mac_role(n) == .Static_Text && n.name == n.value {return nil}
	return ns_string(n.name)
}

@(private = "file")
el_title :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	// Menu bar items and menu items carry their text as AXTitle, as AppKit's do.
	#partial switch mac_role(n) {
	case .Menu_Bar_Item, .Menu_Item, .Menu:
		return ns_string(n.name)
	}
	return nil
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
el_identifier :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	// The app's driver role keeps app semantics (e.g. "canvas.title") beside
	// the platform role; an open menu level and unnamed elements fall back
	// to the stable object ID.
	if n.key.kind != .Menu && len(n.driver_role) > 0 && n.driver_role != "menu.title" {
		return ns_string(n.driver_role)
	}
	context = g_context
	buf: [32]u8
	prefix := "dagda."
	#partial switch n.key.kind {
	case .Menu:          prefix = "dagda.menu."
	case .Menu_Bar_Item: prefix = "dagda.menubar."
	}
	return ns_string(strings.concatenate({prefix, u64_to_string(buf[:], u64(n.id))}, context.temp_allocator))
}

@(private = "file")
el_value :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	_, n := live_node(self)
	if n == nil {return nil}
	#partial switch mac_role(n) {
	case .Toggle, .Heading:
		return ns_number(numeric_value(n))
	case .Text_Field, .Text_Area:
		return ns_string(n.value)
	case .Static_Text:
		return ns_string(len(n.value) > 0 ? n.value : n.name)
	}
	return nil
}

// numeric_value is the number el_value reports for a node, or -1 when its
// AXValue is not a number. A change posts AXValueChanged: a toggle's state
// lives in its states, not in its text value, so the text comparison alone
// never notices a press.
@(private = "file")
numeric_value :: proc "contextless" (n: ^A11y_Model_Node) -> int {
	#partial switch mac_role(n) {
	case .Toggle:
		return .Indeterminate in n.states ? 2 : (.Checked in n.states ? 1 : 0)
	case .Heading:
		return max(n.level, 0)
	}
	return -1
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

// Writes. A node the contract does not let a client write never offers the
// setter (see contract_allows), and a direct call is a no-op, as for AppKit's
// stock read-only controls. An editable field validates the request now and
// raises an AX error for one it would reject, because the client depends on
// knowing the write did not happen: kAXErrorIllegalArgument for a value
// that is not a string or a line break in a single-line field, a range
// outside the text, and so on. The accepted write is applied by a11y_poll.

// text_for_field returns the string a client wrote into an editable field,
// or raises kAXErrorIllegalArgument (freeing nothing: no allocation happens
// before the raise).
@(private = "file")
text_for_field :: proc "c" (h: ^Host, n: ^A11y_Model_Node, value: Obj) -> (string, bool) {
	str := value
	if is_kind_of(value, "NSAttributedString") {str = send(Obj, value, "string")}
	if !is_kind_of(str, "NSString") {
		raise_ax_error(AX_ERROR_ILLEGAL_ARGUMENT, "dagda: a text field takes a string")
		return "", false
	}
	if .Multi_Line not_in n.states {
		breaks := send(Obj, lookup_class("NSCharacterSet"), "newlineCharacterSet")
		found := send(NS.Range, str, "rangeOfCharacterFromSet:", breaks)
		if found.location != NS.UInteger(NS.NotFound) {
			raise_ax_error(AX_ERROR_ILLEGAL_ARGUMENT, "dagda: a single-line field takes no line break")
			return "", false
		}
	}
	context = g_context
	return odin_string_from(str, h.a11y.allocator)
}

@(private = "file")
el_set_value :: proc "c" (self: Obj, _: objc.SEL, value: Obj) {
	h, n := live_node(self)
	trace_call("setAccessibilityValue:", n)
	if n == nil || !can_edit(n) {return}
	text, ok := text_for_field(h, n, value)
	if !ok {return}
	context = g_context
	queue_action(h, {kind = .Set_Value, key = n.key, text = text})
}

// trace_call records a write request when DAGDA_ACCESSIBILITY_TRACE=2, so
// the acceptance can show which entry point AppKit's server used.
@(private = "file")
trace_call :: proc "contextless" (what: string, n: ^A11y_Model_Node, detail := "") {
	h := g_host
	if h == nil || !h.a11y.trace_calls {return}
	context = g_context
	if n == nil {
		fmt.eprintf("a11y-macos: call %s node=<stale> %s\n", what, detail)
	} else {
		fmt.eprintf("a11y-macos: call %s node=%v:%d role=%s %s\n", what, n.key.kind, u64(n.id), n.driver_role, detail)
	}
}

@(private = "file")
el_parent :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil {return nil}
	if n.has_parent {
		if p, ok := h.a11y.elements[n.parent]; ok {return p}
	}
	return h.a11y.window
}

@(private = "file")
el_window :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil {return nil}
	return h.a11y.window
}

@(private = "file")
el_children :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil {return nil}
	if arr, ok := h.a11y.child_arrays[n.key]; ok {return arr}
	return nil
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
	return n != nil && enabled(n)
}

@(private = "file")
el_is_focused :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	_, n := live_node(self)
	return n != nil && .Focused in n.states
}

@(private = "file")
el_set_focused :: proc "c" (self: Obj, _: objc.SEL, focused: bool) {
	h, n := live_node(self)
	trace_call("setAccessibilityFocused:", n)
	if n == nil || !focused || !can_focus(n) {return}
	context = g_context
	queue_action(h, {kind = .Focus, key = n.key})
}

@(private = "file")
el_perform_press :: proc "c" (self: Obj, _: objc.SEL) -> bool {
	h, n := live_node(self)
	if n == nil || !can_press(n) {return false}
	context = g_context
	return queue_action(h, {kind = .Press, key = n.key})
}

// Text attributes, in UTF-16 code units.

@(private = "file")
el_number_of_characters :: proc "c" (self: Obj, _: objc.SEL) -> NS.Integer {
	_, n := live_node(self)
	if n == nil || !is_text(n) {return 0}
	return NS.Integer(a11y_utf16_len(n.value))
}

@(private = "file")
el_selected_range :: proc "c" (self: Obj, _: objc.SEL) -> NS.Range {
	h, n := live_node(self)
	if n == nil || !is_text(n) {return {}}
	anchor, caret, ok := selection_of(h, n.id)
	if !ok {return {}}
	a := a11y_byte_to_utf16(n.value, min(anchor, caret))
	b := a11y_byte_to_utf16(n.value, max(anchor, caret))
	return {NS.UInteger(a), NS.UInteger(b - a)}
}

@(private = "file")
el_set_selected_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) {
	h, n := live_node(self)
	trace_call("setAccessibilitySelectedTextRange:", n)
	if n == nil || !can_edit(n) {return}
	total := NS.UInteger(a11y_utf16_len(n.value))
	if r.location > total || r.length > total - r.location {
		raise_ax_error(AX_ERROR_ILLEGAL_ARGUMENT, "dagda: range is outside the text")
		return
	}
	context = g_context
	queue_action(h, {kind = .Set_Selection, key = n.key, start16 = int(r.location), len16 = int(r.length)})
}

@(private = "file")
el_selected_text :: proc "c" (self: Obj, _: objc.SEL) -> Obj {
	h, n := live_node(self)
	if n == nil || !is_text(n) {return nil}
	anchor, caret, ok := selection_of(h, n.id)
	if !ok {return ns_string("")}
	lo := clamp(min(anchor, caret), 0, len(n.value))
	hi := clamp(max(anchor, caret), 0, len(n.value))
	return ns_string(n.value[lo:hi])
}

@(private = "file")
el_set_selected_text :: proc "c" (self: Obj, _: objc.SEL, value: Obj) {
	h, n := live_node(self)
	trace_call("setAccessibilitySelectedText:", n)
	if n == nil || !can_edit(n) {return}
	text, ok := text_for_field(h, n, value)
	if !ok {return}
	context = g_context
	queue_action(h, {kind = .Replace_Selection, key = n.key, text = text})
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
	if n == nil || !is_text(n) {return 0}
	_, caret, ok := selection_of(h, n.id)
	if !ok {return 0}
	return NS.Integer(line_of_byte(n.value, caret))
}

@(private = "file")
el_visible_range :: proc "c" (self: Obj, _: objc.SEL) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text(n) {return {}}
	return {0, NS.UInteger(a11y_utf16_len(n.value))}
}

@(private = "file")
range_text :: proc "contextless" (n: ^A11y_Model_Node, r: NS.Range) -> (string, bool) {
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
	if n == nil || !is_text(n) {return nil}
	s, ok := range_text(n, r)
	if !ok {return nil}
	return ns_string(s)
}

@(private = "file")
el_attributed_string_for_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) -> Obj {
	_, n := live_node(self)
	if n == nil || !is_text(n) {return nil}
	s, ok := range_text(n, r)
	if !ok {return nil}
	attr := send(Obj, lookup_class("NSAttributedString"), "alloc")
	attr = send(Obj, attr, "initWithString:", ns_string(s))
	return autoreleased(attr)
}

@(private = "file")
el_line_for_index :: proc "c" (self: Obj, _: objc.SEL, index: NS.Integer) -> NS.Integer {
	_, n := live_node(self)
	if n == nil || !is_text(n) {return 0}
	return NS.Integer(line_of_byte(n.value, a11y_utf16_to_byte(n.value, int(index))))
}

@(private = "file")
el_range_for_line :: proc "c" (self: Obj, _: objc.SEL, line: NS.Integer) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text(n) || line < 0 {return {}}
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
	return {NS.UInteger(a), NS.UInteger(a11y_byte_to_utf16(s, end) - a)}
}

@(private = "file")
el_range_for_index :: proc "c" (self: Obj, _: objc.SEL, index: NS.Integer) -> NS.Range {
	_, n := live_node(self)
	if n == nil || !is_text(n) {return {}}
	context = g_context
	s := n.value
	b := dagda.clamp_grapheme_boundary(s, a11y_utf16_to_byte(s, int(index)))
	if b >= len(s) {
		return {NS.UInteger(a11y_utf16_len(s)), 0}
	}
	_, e := a11y_utf16_range_to_bytes(s, a11y_byte_to_utf16(s, b), 1)
	a := a11y_byte_to_utf16(s, b)
	return {NS.UInteger(a), NS.UInteger(a11y_byte_to_utf16(s, e) - a)}
}

// el_frame_for_range reports the caret rectangle for a collapsed range at the
// caret of the focused field, and the field's bounds otherwise.
@(private = "file")
el_frame_for_range :: proc "c" (self: Obj, _: objc.SEL, r: NS.Range) -> NS.Rect {
	h, n := live_node(self)
	if n == nil {return {}}
	context = g_context
	if _, caret, ok := selection_of(h, n.id); ok && is_text(n) && r.length == 0 {
		if a11y_utf16_to_byte(n.value, int(r.location)) == caret {
			cx, cy, px := text_edit_caret_pos(&h.text_edit, &h.font, h.frame, n.bounds, n.value, .Multi_Line in n.states)
			return window_rect_to_screen(&h.a11y, {x = cx, y = cy, width = 1, height = max(px, 1)})
		}
	}
	return window_rect_to_screen(&h.a11y, n.bounds)
}

@(private = "file")
el_selector_allowed :: proc "c" (self: Obj, _: objc.SEL, sel: objc.SEL) -> bool {
	_, n := live_node(self)
	if n == nil {return false}
	allowed, governed := contract_allows(n, string(objc.sel_getName(sel)))
	return !governed || allowed
}

// respondsToSelector: is what AppKit's attribute bridge consults to decide
// settability and the action list, so it follows the contract too.
@(private = "file")
Responds_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL, sel: objc.SEL) -> bool
@(private = "file")
el_responds :: proc "c" (self: Obj, cmd: objc.SEL, sel: objc.SEL) -> bool {
	if _, n := live_node(self); n != nil {
		if allowed, governed := contract_allows(n, string(objc.sel_getName(sel))); governed {
			return allowed
		}
	} else if has_prefix(string(objc.sel_getName(sel)), "setAccessibility") || objc.sel_getName(sel) == "accessibilityPerformPress" {
		return false // a stale element accepts nothing
	}
	return (Responds_Proc)(g_super_responds)(self, cmd, sel)
}

@(private = "file")
el_attribute_settable :: proc "c" (self: Obj, _: objc.SEL, attribute: Obj) -> bool {
	_, n := live_node(self)
	if n == nil || !is_kind_of(attribute, "NSString") {return false}
	cs := send(cstring, attribute, "UTF8String")
	trace_call("accessibilityIsAttributeSettable:", n, string(cs))
	return cs != nil && attribute_settable(n, string(cs))
}

// The legacy setter is the entry point AppKit's accessibility server uses for
// AXUIElementSetAttributeValue. Its return type is void, so returning quietly
// reports kAXErrorSuccess to the client. A write the contract refuses raises
// NSAccessibilityException with NSAccessibilityErrorCodeExceptionInfo, which
// the server catches and returns as that AX error, as AppKit's own controls
// do. Odin emits unwind tables on darwin, so the exception unwinds through
// this frame, which holds nothing to clean up.
@(private = "file")
Set_Value_For_Attribute_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL, value: Obj, attribute: Obj)
@(private = "file")
g_super_set_value_for_attribute: rawptr

@(private = "file")
AX_ERROR_ILLEGAL_ARGUMENT :: -25201
@(private = "file")
AX_ERROR_INVALID_UI_ELEMENT :: -25202
@(private = "file")
AX_ERROR_ATTRIBUTE_UNSUPPORTED :: -25205

@(private = "file")
raise_ax_error :: proc "contextless" (code: int, reason: string) {
	keys := [1]Obj{NSAccessibilityErrorCodeExceptionInfo}
	vals := [1]Obj{ns_number(code)}
	exc := send(Obj, lookup_class("NSException"), "exceptionWithName:reason:userInfo:", NSAccessibilityException, ns_string(reason), ns_dictionary(vals[:], keys[:]))
	send(nil, exc, "raise")
}

@(private = "file")
el_set_value_for_attribute :: proc "c" (self: Obj, cmd: objc.SEL, value: Obj, attribute: Obj) {
	_, n := live_node(self)
	if g_host != nil && g_host.a11y.trace_calls {
		name: cstring
		if is_kind_of(attribute, "NSString") {name = send(cstring, attribute, "UTF8String")}
		trace_call("accessibilitySetValue:forAttribute:", n, string(name))
	}
	if n == nil {
		raise_ax_error(AX_ERROR_INVALID_UI_ELEMENT, "dagda: element is gone")
		return
	}
	cs: cstring
	if is_kind_of(attribute, "NSString") {cs = send(cstring, attribute, "UTF8String")}
	if cs == nil || !attribute_settable(n, string(cs)) {
		// A value the node reports but does not accept is an illegal
		// argument; an attribute it does not have is unsupported.
		readable := cs != nil && (string(cs) == "AXValue" || string(cs) == "AXFocused" || (is_text(n) && (string(cs) == "AXSelectedTextRange" || string(cs) == "AXSelectedText")))
		raise_ax_error(readable ? AX_ERROR_ILLEGAL_ARGUMENT : AX_ERROR_ATTRIBUTE_UNSUPPORTED, "dagda: attribute is not settable on this node")
		return
	}
	(Set_Value_For_Attribute_Proc)(g_super_set_value_for_attribute)(self, cmd, value, attribute)
}

// AXMenuItemMarkChar has no NSAccessibility protocol property; checked menu
// items add it through the legacy attribute methods.
@(private = "file")
Attribute_Value_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL, attribute: Obj) -> Obj
@(private = "file")
Attribute_Names_Proc :: #type proc "c" (self: Obj, cmd: objc.SEL) -> Obj

MENU_CHECK_MARK :: "\u2713" // ✓, as AppKit's own checked menu items report it

@(private = "file")
has_mark :: proc "contextless" (n: ^A11y_Model_Node) -> bool {
	return n.key.kind == .Menu_Item && .Checked in n.states
}

@(private = "file")
el_attribute_value :: proc "c" (self: Obj, cmd: objc.SEL, attribute: Obj) -> Obj {
	if _, n := live_node(self); n != nil && ns_equal(attribute, (Obj)(NS.AT("AXMenuItemMarkChar"))) {
		// NS.AT builds a constant string without UTF-8 decoding, so a
		// non-ASCII literal would reach clients as mojibake.
		return has_mark(n) ? ns_string(MENU_CHECK_MARK) : nil
	}
	return (Attribute_Value_Proc)(g_super_attribute_value)(self, cmd, attribute)
}

@(private = "file")
el_attribute_names :: proc "c" (self: Obj, cmd: objc.SEL) -> Obj {
	names := (Attribute_Names_Proc)(g_super_attribute_names)(self, cmd)
	if _, n := live_node(self); n != nil && n.key.kind == .Menu_Item && names != nil {
		return send(Obj, names, "arrayByAddingObject:", (Obj)(NS.AT("AXMenuItemMarkChar")))
	}
	return names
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
	g_super_responds = rawptr(objc.class_getMethodImplementation(super, objc.sel_registerName("respondsToSelector:")))
	g_super_attribute_value = rawptr(objc.class_getMethodImplementation(super, objc.sel_registerName("accessibilityAttributeValue:")))
	g_super_attribute_names = rawptr(objc.class_getMethodImplementation(super, objc.sel_registerName("accessibilityAttributeNames")))
	g_super_set_value_for_attribute = rawptr(objc.class_getMethodImplementation(super, objc.sel_registerName("accessibilitySetValue:forAttribute:")))
	cls := objc.objc_lookUpClass("DagdaAccessibilityElement")
	if cls == nil {
		cls = objc.objc_allocateClassPair(super, "DagdaAccessibilityElement", 0)
		if cls == nil {
			return false
		}
		ok := objc.class_addIvar(cls, "dagdaObjectId", 8, 3, "Q")
		ok &= objc.class_addIvar(cls, "dagdaGeneration", 8, 3, "Q")
		ok &= objc.class_addIvar(cls, "dagdaNodeKind", 1, 0, "C")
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
			{"accessibilityTitle", rawptr(el_title), "@@:"},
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
			{"respondsToSelector:", rawptr(el_responds), "B@::"},
			{"accessibilityIsAttributeSettable:", rawptr(el_attribute_settable), "B@:@"},
			{"accessibilitySetValue:forAttribute:", rawptr(el_set_value_for_attribute), "v@:@@"},
			{"accessibilityAttributeValue:", rawptr(el_attribute_value), "@@:@"},
			{"accessibilityAttributeNames", rawptr(el_attribute_names), "@@:"},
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
	kind_ivar := objc.class_getInstanceVariable(cls, "dagdaNodeKind")
	if id_ivar == nil || gen_ivar == nil || kind_ivar == nil {
		return false
	}
	g_ivar_id_offset = int(objc.ivar_getOffset(id_ivar))
	g_ivar_gen_offset = int(objc.ivar_getOffset(gen_ivar))
	g_ivar_kind_offset = int(objc.ivar_getOffset(kind_ivar))
	g_element_class = cls
	return true
}

@(private = "file")
element_create :: proc(st: ^A11y_State, key: A11y_Key) -> Obj {
	o := send(Obj, send(Obj, (Obj)(g_element_class), "alloc"), "init")
	if o == nil {
		return nil
	}
	base := uintptr(rawptr(o))
	(^u64)(base + uintptr(g_ivar_id_offset))^ = u64(key.id)
	(^u8)(base + uintptr(g_ivar_kind_offset))^ = u8(key.kind)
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
active_host :: proc "contextless" () -> ^Host {
	h := g_host
	if h == nil || !h.a11y.active || pthread_main_np() == 0 {
		return nil
	}
	return h
}

@(private = "file")
view_in_host :: proc "contextless" (h: ^Host, o: Obj) -> bool {
	if o == h.a11y.view {return true}
	return h.a11y.view != nil && is_kind_of(o, "NSView") && send(bool, o, "isDescendantOf:", h.a11y.view)
}

@(private = "file")
view_children :: proc "c" (self: Obj, cmd: objc.SEL) -> Obj {
	if h := active_host(); h != nil && self == h.a11y.view && h.a11y.root_children != nil {
		return h.a11y.root_children
	}
	entry := patched_entry(self)
	if entry == nil || entry.children == nil {return nil}
	return (Children_Proc)(entry.children)(self, cmd)
}

// view_hit_test serves SDL's content view and IME responder (which SDL places
// over the focused field): the topmost node under the point.
@(private = "file")
view_hit_test :: proc "c" (self: Obj, cmd: objc.SEL, p: NS.Point) -> Obj {
	if h := active_host(); h != nil && view_in_host(h, self) {
		x, y := screen_point_to_window(&h.a11y, p)
		// Later nodes paint over earlier ones; menus come last.
		#reverse for n in h.a11y.model.nodes {
			b := n.bounds
			if b.width > 0 && b.height > 0 && x >= b.x && y >= b.y && x < b.x + b.width && y < b.y + b.height {
				if n.key.kind == .Menu {continue} // prefer the item under the point
				if el, ok := h.a11y.elements[n.key]; ok {
					return el
				}
			}
		}
	}
	entry := patched_entry(self)
	if entry == nil || entry.hit == nil {return nil}
	return (Hit_Proc)(entry.hit)(self, cmd, p)
}

// any_focus serves accessibilityFocusedUIElement for SDL's window, content
// view and IME responder: the focused node if there is one.
@(private = "file")
any_focus :: proc "c" (self: Obj, cmd: objc.SEL) -> Obj {
	if h := active_host(); h != nil && (self == h.a11y.window || view_in_host(h, self)) && h.a11y.model.has_focus {
		if el, ok := h.a11y.elements[h.a11y.model.focus]; ok {
			return el
		}
	}
	entry := patched_entry(self)
	if entry == nil || entry.focus == nil {return nil}
	return (Focus_Proc)(entry.focus)(self, cmd)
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
	install :: proc(cls: objc.Class, name: cstring, imp: rawptr, types: cstring) -> rawptr {
		sel := objc.sel_registerName(name)
		original := rawptr(objc.class_getMethodImplementation(cls, sel))
		if !objc.class_addMethod(cls, sel, objc.IMP(imp), types) {
			original = rawptr(objc.class_replaceMethod(cls, sel, objc.IMP(imp), types))
		}
		return original
	}
	entry := Patched_Class{cls = cls}
	if children {entry.children = install(cls, "accessibilityChildren", rawptr(view_children), "@@:")}
	if hit {entry.hit = install(cls, "accessibilityHitTest:", rawptr(view_hit_test), "@@:{CGPoint=dd}")}
	if focus {entry.focus = install(cls, "accessibilityFocusedUIElement", rawptr(any_focus), "@@:")}
	g_patched[g_patched_count] = entry
	g_patched_count += 1
	return true
}

// patch_first_responder covers SDL's IME responder view, which becomes first
// responder while text input is active, so AppKit asks it for focus and it
// sits over the focused field for hit tests.
@(private = "file")
patch_first_responder :: proc(h: ^Host) {
	fr := send(Obj, h.a11y.window, "firstResponder")
	if fr == nil || fr == h.a11y.window || fr == h.a11y.view || !view_in_host(h, fr) {
		return
	}
	if patched_entry(fr) == nil {
		_ = patch_class(objc.object_getClass((objc.id)(fr)), false, true, true)
	}
}

// ---------------------------------------------------------------------------
// Host hooks

@(private = "package")
a11y_init :: proc(h: ^Host) {
	if h.a11y.active || h.window == nil {
		return
	}
	if os.get_env("DAGDA_ACCESSIBILITY", context.temp_allocator) == "0" {
		return
	}
	if string(sdl.GetCurrentVideoDriver()) != "cocoa" || pthread_main_np() == 0 || g_host != nil {
		return
	}
	window := (Obj)(sdl.GetPointerProperty(sdl.GetWindowProperties(h.window), sdl.PROP_WINDOW_COCOA_WINDOW_POINTER, nil))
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
	st := &h.a11y
	st.allocator = context.allocator
	st.window = window
	st.view = view
	st.generation = g_generation
	trace_level := os.get_env("DAGDA_ACCESSIBILITY_TRACE", context.temp_allocator)
	st.trace = trace_level == "1" || trace_level == "2"
	st.trace_calls = trace_level == "2"
	st.active = true
	g_host = h
	a11y_sync(h)
	if st.trace {
		fmt.eprintf(
			"a11y-macos: active generation=%d window=%s view=%s nodes=%d\n",
			st.generation,
			objc.object_getClassName((objc.id)(window)),
			objc.object_getClassName((objc.id)(view)),
			len(st.model.nodes),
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
	// Tell clients every element is gone, then retire them: a client still
	// holding one gets no answers.
	for _, el in st.elements {
		post(el, "AXUIElementDestroyed")
	}
	st.active = false
	g_host = nil
	released := 0
	for _, el in st.elements {
		retire_element(el)
		send(nil, el, "release")
		released += 1
	}
	if st.root_children != nil {send(nil, st.root_children, "release")}
	for _, arr in st.child_arrays {send(nil, arr, "release")}
	if st.trace {
		fmt.eprintf("a11y-macos: teardown generation=%d released=%d pending_actions=%d\n", st.generation, released, len(st.actions))
	}
	context.allocator = st.allocator
	delete(st.elements)
	delete(st.child_arrays)
	for _, v in st.prev_values {delete(v)}
	delete(st.prev_values)
	for _, v in st.prev_names {delete(v)}
	delete(st.prev_names)
	delete(st.prev_numbers)
	for a in st.actions {
		if len(a.text) > 0 {delete(a.text)}
	}
	delete(st.actions)
	delete(st.scratch_keys)
	delete(st.scratch_objs)
	a11y_model_destroy(&st.model)
	st^ = {}
}

@(private = "package")
a11y_poll :: proc(h: ^Host) {
	st := &h.a11y
	when DAGDA_A11Y_APPKIT_SELFTEST {
		if st.active {appkit_selftest_step(h)}
	}
	if !st.active || len(st.actions) == 0 {
		return
	}
	pool := pool_push()
	defer pool_pop(pool)
	// Apply in arrival order. Handlers may rebuild and resync, which never
	// queues more actions (only AppKit calls do).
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
		n := a11y_model_find(&st.model, a.key)
		if n == nil {
			continue // the node went away before the host got to it
		}
		switch a.kind {
		case .Press:
			if !can_press(n) {continue}
			switch a.key.kind {
			case .Element:
				_ = mac_activate(h, a.key.id)
			case .Menu_Bar_Item:
				_ = a11y_open_menu_bar(h, n.menu_index)
			case .Menu_Item:
				_ = a11y_activate_menu_item(h, a.key.id)
			case .Menu:
			}
		case .Focus:
			if can_focus(n) {_ = mac_focus(h, a.key.id)}
		case .Set_Value:
			if el, found := dagda.find(h.frame, a.key.id); found && can_edit(n) {
				_ = mac_replace(h, a.key.id, 0, len(el.text), a.text)
			}
		case .Replace_Selection:
			if can_edit(n) && mac_focus(h, a.key.id) {
				lo, hi := dagda.selection_bounds(&h.text_edit.session)
				_ = mac_replace(h, a.key.id, lo, hi, a.text)
			}
		case .Set_Selection:
			if can_edit(n) {_ = mac_select(h, a.key.id, a.start16, a.len16)}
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
	context.allocator = st.allocator
	changes := a11y_model_update(h, &st.model)
	if changes == {} {
		return // steady state: no AppKit calls, no allocation
	}
	pool := pool_push()
	defer pool_pop(pool)
	m := &st.model

	value_changed_focused := false
	if .Structure in changes {
		value_changed_focused = reconcile(st)
	}
	if .Structure in changes || .Focus in changes {
		patch_first_responder(h)
	}
	// Focus notifications only while the window is active; reactivation
	// re-announces the current focus.
	if m.has_focus && m.window_active && (.Focus in changes || .Window_Active in changes) && st.synced {
		post(st.elements[m.focus], "AXFocusedUIElementChanged")
	}
	if .Selection in changes && m.selection.active && st.synced && !value_changed_focused {
		post(st.elements[{m.selection.id, .Element}], "AXSelectedTextChanged")
	}
	st.synced = true
}

// reconcile brings element objects, child arrays and name/value
// notifications in line with a rebuilt model. It returns whether the focused
// field's value changed.
@(private = "file")
reconcile :: proc(st: ^A11y_State) -> (value_changed_focused: bool) {
	m := &st.model
	changed_set := false
	for n in m.nodes {
		if _, ok := st.elements[n.key]; ok {continue}
		if el := element_create(st, n.key); el != nil {
			st.elements[n.key] = el
			changed_set = true
			if st.synced {
				if n.key.kind == .Menu {post(el, "AXMenuOpened")} else {post(el, "AXCreated")}
			}
		}
	}
	clear(&st.scratch_keys)
	for key in st.elements {
		if a11y_model_find(m, key) == nil {append(&st.scratch_keys, key)}
	}
	for key in st.scratch_keys {
		el := st.elements[key]
		if key.kind == .Menu {post(el, "AXMenuClosed")} else {post(el, "AXUIElementDestroyed")}
		retire_element(el)
		send(nil, el, "release")
		delete_key(&st.elements, key)
		if v, ok := st.prev_values[key]; ok {delete(v); delete_key(&st.prev_values, key)}
		if v, ok := st.prev_names[key]; ok {delete(v); delete_key(&st.prev_names, key)}
		delete_key(&st.prev_numbers, key)
		changed_set = true
	}
	if changed_set || st.root_children == nil {
		rebuild_children(st)
		if st.synced {post(st.window, "AXLayoutChanged")}
	}

	for &n in m.nodes {
		el := st.elements[n.key]
		if el == nil {continue}
		if prev, ok := st.prev_names[n.key]; !ok || prev != n.name {
			if ok {delete(prev)}
			st.prev_names[n.key] = strings.clone(n.name)
			if ok && st.synced {post(el, "AXTitleChanged")}
		}
		if num := numeric_value(&n); num >= 0 {
			if prev, ok := st.prev_numbers[n.key]; !ok || prev != num {
				st.prev_numbers[n.key] = num
				if ok && st.synced {post(el, "AXValueChanged")}
			}
		}
		if prev, ok := st.prev_values[n.key]; !ok || prev != n.value {
			if ok && st.synced && numeric_value(&n) < 0 { // a numeric AXValue is reported above
				post_value_changed(el, &n, prev)
				if .Focused in n.states {value_changed_focused = true}
			}
			if ok {delete(prev)}
			st.prev_values[n.key] = strings.clone(n.value)
		}
	}
	return
}

@(private = "file")
rebuild_children :: proc(st: ^A11y_State) {
	m := &st.model
	if st.root_children != nil {send(nil, st.root_children, "release")}
	for _, arr in st.child_arrays {send(nil, arr, "release")}
	clear(&st.child_arrays)
	collect :: proc(st: ^A11y_State, has_parent: bool, parent: A11y_Key) -> Obj {
		clear(&st.scratch_objs)
		for n in st.model.nodes {
			if n.has_parent != has_parent || (has_parent && n.parent != parent) {continue}
			if el, ok := st.elements[n.key]; ok {append(&st.scratch_objs, el)}
		}
		if has_parent && len(st.scratch_objs) == 0 {return nil}
		return send(Obj, ns_array(st.scratch_objs[:]), "retain")
	}
	st.root_children = collect(st, false, {})
	for n in m.nodes {
		if !n.has_parent {continue}
		if _, done := st.child_arrays[n.parent]; done {continue}
		if arr := collect(st, true, n.parent); arr != nil {
			st.child_arrays[n.parent] = arr
		}
	}
}

// post_value_changed posts AXValueChanged. For an edited text field it adds
// the AXTextStateChangeType / AXTextChangeValues user info that WebKit and
// Chromium send, which VoiceOver uses for typing echo.
@(private = "file")
post_value_changed :: proc(el: Obj, n: ^A11y_Model_Node, prev: string) {
	if !is_text(n) {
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
// TODO(shared contract): move focus/activate/replace/select into a11y.odin so
// every adapter uses one implementation (the Linux prototype has the same).

@(private = "file")
mac_focus :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(h.frame, id)
	if !found || !a11y_is_exposed_element(el) {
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
	if !found || !a11y_is_exposed_element(el) || .Activate not_in el.actions {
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
