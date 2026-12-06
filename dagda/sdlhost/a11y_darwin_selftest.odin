#+build darwin
package sdlhost

// In-process AppKit accessibility probe for the examples/accessibility
// fixture, compiled only with -define:DAGDA_A11Y_APPKIT_SELFTEST=true.
//
// It is independent of the adapter's model and element map: it starts at
// NSApp and uses only AppKit's NSAccessibility protocol, the API AppKit's
// accessibility server calls to answer an external client (getters such as
// accessibilityRole and accessibilityChildren; settability and actions as
// respondsToSelector: + isAccessibilitySelectorAllowed:; writes through the
// allowed setters; accessibilityPerformPress; accessibilityHitTest:). It
// covers the case where the process running the tests may not read other
// processes (no TCC grant); the external AXUIElement client stays the
// primary check.
//
// The walk mirrors what AppKit's accessibility server publishes to a client:
// children are flattened with NSAccessibilityUnignoredChildren, so SDL's
// ignored content view is skipped exactly as the external AXUIElement tree
// shows it (elements directly under AXWindow).
//
// Refused writes. The legacy accessibilitySetValue:forAttribute: raises
// NSAccessibilityException for a refused write (the AX server turns it into
// the client's AX error; the external phase checks that code). Odin cannot
// catch it, so in-process the probe checks the refusal the server consults
// (respondsToSelector:, isAccessibilitySelectorAllowed:) and calls the
// protocol setters directly, which must leave the node unchanged.
//
// One stage runs per host loop turn, from a11y_poll, so writes queued by a
// stage are applied by the host before the next stage reads them. Results go
// to stderr as "a11y-appkit: ok|FAIL <check> <detail>" and end with
// "a11y-appkit: PASS checks=N" or a FAIL line.

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"

DAGDA_A11Y_APPKIT_SELFTEST :: #config(DAGDA_A11Y_APPKIT_SELFTEST, false)

when DAGDA_A11Y_APPKIT_SELFTEST {

@(private = "file")
SObj :: ^NS.Object

foreign import selftest_appkit "system:AppKit.framework"
@(private = "file", default_calling_convention = "c")
foreign selftest_appkit {
	NSAccessibilityUnignoredChildren :: proc(children: SObj) -> SObj ---
}

@(private = "file")
ssend :: intrinsics.objc_send

@(private = "file")
Selftest :: struct {
	stage:  int,
	turns:  int,
	checks: int,
	done:   bool,
}

@(private = "file")
g_selftest: Selftest

@(private = "file")
cls :: proc(name: cstring) -> SObj {
	return (SObj)(objc.objc_lookUpClass(name))
}

@(private = "file")
nsapp :: proc() -> SObj {
	return ssend(SObj, cls("NSApplication"), "sharedApplication")
}

@(private = "file")
nsstr :: proc(s: string) -> SObj {
	o := ssend(SObj, cls("NSString"), "alloc")
	o = ssend(SObj, o, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4))
	return ssend(SObj, o, "autorelease")
}

// The NSAccessibility protocol getter behind each attribute the probe reads.
// AppKit's accessibility server answers a client through these for an
// NSAccessibilityElement; the legacy accessibilityAttributeValue: on such an
// element reads NSAccessibilityElement's stored properties instead, which is
// why an earlier probe saw <nil> for every attribute of nodes the external
// client read correctly. Only AXMenuItemMarkChar, which has no protocol
// property, goes through accessibilityAttributeValue:.
@(private = "file")
attr :: proc(o: SObj, name: string) -> SObj {
	if o == nil {return nil}
	responds :: proc(o: SObj, sel: cstring) -> bool {
		return ssend(bool, o, "respondsToSelector:", objc.sel_registerName(sel))
	}
	get :: proc(o: SObj, $sel: cstring) -> SObj {
		return responds(o, sel) ? ssend(SObj, o, sel) : nil
	}
	boolean :: proc(o: SObj, $sel: cstring) -> SObj {
		if !responds(o, sel) {return nil}
		return ssend(SObj, cls("NSNumber"), "numberWithBool:", ssend(bool, o, sel))
	}
	switch name {
	case "AXRole":              return get(o, "accessibilityRole")
	case "AXSubrole":           return get(o, "accessibilitySubrole")
	case "AXRoleDescription":   return get(o, "accessibilityRoleDescription")
	case "AXIdentifier":        return get(o, "accessibilityIdentifier")
	case "AXTitle":             return get(o, "accessibilityTitle")
	case "AXDescription":       return get(o, "accessibilityLabel")
	case "AXValue":             return get(o, "accessibilityValue")
	case "AXChildren":          return get(o, "accessibilityChildren")
	case "AXWindows":           return get(o, "accessibilityWindows")
	case "AXFocusedUIElement":  return get(o, "accessibilityFocusedUIElement")
	case "AXSelectedText":      return get(o, "accessibilitySelectedText")
	case "AXEnabled":           return boolean(o, "isAccessibilityEnabled")
	case "AXFocused":           return boolean(o, "isAccessibilityFocused")
	case "AXSelectedTextRange":
		if !responds(o, "accessibilitySelectedTextRange") {return nil}
		return ssend(SObj, cls("NSValue"), "valueWithRange:", ssend(NS.Range, o, "accessibilitySelectedTextRange"))
	case "AXFrame":
		if !responds(o, "accessibilityFrame") {return nil}
		return ssend(SObj, cls("NSValue"), "valueWithRect:", ssend(NS.Rect, o, "accessibilityFrame"))
	}
	return ssend(SObj, o, "accessibilityAttributeValue:", nsstr(name))
}

// allowed is the server's test for a protocol selector: the object implements
// it and allows it.
@(private = "file")
allowed :: proc(o: SObj, selector: cstring) -> bool {
	sel := objc.sel_registerName(selector)
	return o != nil && ssend(bool, o, "respondsToSelector:", sel) && ssend(bool, o, "isAccessibilitySelectorAllowed:", sel)
}

// refused: the object neither implements nor allows the selector, so neither
// check can let a write through.
@(private = "file")
refused :: proc(o: SObj, selector: cstring) -> bool {
	sel := objc.sel_registerName(selector)
	return o != nil && !ssend(bool, o, "respondsToSelector:", sel) && !ssend(bool, o, "isAccessibilitySelectorAllowed:", sel)
}

@(private = "file")
setter_of :: proc(name: string) -> cstring {
	switch name {
	case "AXValue":             return "setAccessibilityValue:"
	case "AXFocused":           return "setAccessibilityFocused:"
	case "AXSelectedTextRange": return "setAccessibilitySelectedTextRange:"
	case "AXSelectedText":      return "setAccessibilitySelectedText:"
	}
	return "setAccessibilityUnknownAttribute:"
}

@(private = "file")
settable :: proc(o: SObj, name: string) -> bool {return allowed(o, setter_of(name))}

@(private = "file")
has_action :: proc(o: SObj, name: string) -> bool {
	return name == "AXPress" && allowed(o, "accessibilityPerformPress")
}

// set_attr writes as the server does: through the protocol setter, only when
// it is allowed.
@(private = "file")
set_attr :: proc(o: SObj, name: string, value: SObj) {
	if !settable(o, name) {return}
	switch name {
	case "AXFocused":           ssend(nil, o, "setAccessibilityFocused:", ssend(bool, value, "boolValue"))
	case "AXSelectedTextRange": ssend(nil, o, "setAccessibilitySelectedTextRange:", ssend(NS.Range, value, "rangeValue"))
	case "AXValue":             ssend(nil, o, "setAccessibilityValue:", value)
	case "AXSelectedText":      ssend(nil, o, "setAccessibilitySelectedText:", value)
	}
}

@(private = "file")
press :: proc(o: SObj) {
	if has_action(o, "AXPress") {ssend(bool, o, "accessibilityPerformPress")}
}

@(private = "file")
is_class :: proc(o: SObj, name: cstring) -> bool {
	return o != nil && ssend(bool, o, "isKindOfClass:", cls(name))
}

@(private = "file")
text_of :: proc(o: SObj) -> string {
	if !is_class(o, "NSString") {return "<nil>"}
	cs := ssend(cstring, o, "UTF8String")
	return cs == nil ? "<nil>" : strings.clone(string(cs), context.temp_allocator)
}

@(private = "file")
int_of :: proc(o: SObj) -> int {
	if !is_class(o, "NSNumber") {return -1}
	return int(ssend(c.longlong, o, "longLongValue"))
}

@(private = "file")
attr_text :: proc(o: SObj, name: string) -> string {return text_of(attr(o, name))}

@(private = "file")
unignored :: proc(arr: SObj) -> []SObj {
	if !is_class(arr, "NSArray") {return nil}
	arr := NSAccessibilityUnignoredChildren(arr)
	if !is_class(arr, "NSArray") {return nil}
	n := int(ssend(NS.UInteger, arr, "count"))
	out := make([]SObj, n, context.temp_allocator)
	for i in 0 ..< n {
		out[i] = ssend(SObj, arr, "objectAtIndex:", NS.UInteger(i))
	}
	return out
}

@(private = "file")
children :: proc(o: SObj) -> []SObj {return unignored(attr(o, "AXChildren"))}

// app_window is the fixture's window among NSApp's AXWindows.
@(private = "file")
app_window :: proc() -> SObj {
	wins := unignored(attr(nsapp(), "AXWindows"))
	for w in wins {
		if attr_text(w, "AXTitle") == "Dagda Accessibility" {return w}
	}
	return len(wins) > 0 ? wins[0] : nil
}

@(private = "file")
dump :: proc(o: SObj, depth := 0) {
	if o == nil || depth > 6 {return}
	fmt.eprintf("a11y-appkit: tree %*s%s id=%s title=%s desc=%s\n", depth * 2, "", attr_text(o, "AXRole"), attr_text(o, "AXIdentifier"), attr_text(o, "AXTitle"), attr_text(o, "AXDescription"))
	for c in children(o) {dump(c, depth + 1)}
}

// find walks AppKit's tree from the window, by attribute value.
@(private = "file")
find :: proc(root: SObj, attribute: string, want: string, depth := 0) -> SObj {
	if root == nil || depth > 6 {return nil}
	if attr_text(root, attribute) == want {return root}
	for child in children(root) {
		if hit := find(child, attribute, want, depth + 1); hit != nil {return hit}
	}
	return nil
}

@(private = "file")
by_id :: proc(ident: string) -> SObj {return find(app_window(), "AXIdentifier", ident)}

@(private = "file")
check :: proc(ok: bool, name: string, args: ..any) -> bool {
	g_selftest.checks += 1
	detail := fmt.tprint(..args)
	if ok {
		fmt.eprintf("a11y-appkit: ok %s %s\n", name, detail)
	} else {
		fmt.eprintf("a11y-appkit: FAIL %s %s\n", name, detail)
		g_selftest.done = true
	}
	return ok
}

// code_points spells a string as U+XXXX, so an encoding fault is visible in
// the log instead of printing as mojibake.
@(private = "file")
code_points :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in s {
		if i > 0 {strings.write_byte(&b, ' ')}
		fmt.sbprintf(&b, "U+%04X", r)
	}
	return strings.to_string(b)
}

@(private = "file")
same :: proc(a, b: SObj) -> bool {
	return a != nil && b != nil && ssend(bool, a, "isEqual:", b)
}

appkit_selftest_step :: proc(h: ^Host) {
	st := &g_selftest
	if st.done {return}
	st.turns += 1
	if st.turns % 4 != 0 {return} // let queued actions apply between stages
	pool := ssend(SObj, ssend(SObj, cls("NSAutoreleasePool"), "alloc"), "init")
	defer ssend(nil, pool, "drain")

	yes := ssend(SObj, cls("NSNumber"), "numberWithBool:", bool(true))
	switch st.stage {
	case 0:
		heading, body, title := by_id("canvas.heading"), by_id("canvas.body"), by_id("canvas.title")
		submit, bold := by_id("canvas.submit"), by_id("toolbar.bold")
		if heading == nil || body == nil || title == nil || submit == nil || bold == nil {
			if st.turns < 4 * 20 {return} // the window may not be published yet
			fmt.eprintf("a11y-appkit: tree windows=%d\n", len(unignored(attr(nsapp(), "AXWindows"))))
			dump(app_window())
			check(false, "tree", "all five canvas elements under the fixture's AXWindow")
			return
		}
		check(true, "tree", "all five canvas elements under the fixture's AXWindow, after", st.turns, "turns")
		check(attr_text(heading, "AXRole") == "AXHeading" && int_of(attr(heading, "AXValue")) == 1 && attr_text(heading, "AXDescription") == "Accessibility Demo", "heading", attr_text(heading, "AXRole"), attr_text(heading, "AXDescription"))
		check(attr_text(body, "AXRole") == "AXTextArea" && attr_text(body, "AXValue") == "Hello café" && attr_text(body, "AXDescription") == "Document body", "body", attr_text(body, "AXRole"), attr_text(body, "AXValue"))
		check(attr_text(title, "AXRole") == "AXTextField" && attr_text(title, "AXValue") == "Draft", "title-field", attr_text(title, "AXRole"))
		check(attr_text(submit, "AXRole") == "AXButton" && has_action(submit, "AXPress"), "submit", attr_text(submit, "AXDescription"))
		check(attr_text(bold, "AXRole") == "AXCheckBox" && attr_text(bold, "AXSubrole") == "AXToggle" && int_of(attr(bold, "AXValue")) == 0, "bold-toggle", int_of(attr(bold, "AXValue")))
		check(find(app_window(), "AXTitle", "File") != nil && find(app_window(), "AXTitle", "View") != nil, "menu-bar-items", "File and View")
		// The contract: read-only nodes refuse every write.
		check(!settable(heading, "AXValue") && !settable(heading, "AXFocused") && !settable(heading, "AXSelectedTextRange") && !settable(heading, "AXSelectedText") && !has_action(heading, "AXPress"), "heading-read-only")
		check(refused(heading, "setAccessibilityValue:") && refused(heading, "setAccessibilityFocused:") && refused(heading, "setAccessibilitySelectedTextRange:") && refused(heading, "setAccessibilitySelectedText:") && refused(heading, "accessibilityPerformPress"), "heading-selectors-refused")
		check(settable(body, "AXValue") && settable(body, "AXSelectedTextRange") && settable(body, "AXFocused"), "body-writable")
		check(settable(submit, "AXFocused") && !settable(submit, "AXValue") && !settable(submit, "AXSelectedText"), "button-contract")
		// Direct protocol setter calls bypass the selector checks; the
		// setters recheck the contract and must change nothing.
		ssend(nil, heading, "setAccessibilityValue:", nsstr("hijack"))
		ssend(nil, heading, "setAccessibilityFocused:", bool(true))
		ssend(nil, heading, "setAccessibilitySelectedTextRange:", NS.Range{0, 1})
	case 1:
		heading := by_id("canvas.heading")
		focused := attr(nsapp(), "AXFocusedUIElement")
		check(int_of(attr(heading, "AXValue")) == 1 && attr_text(heading, "AXDescription") == "Accessibility Demo" && !same(focused, heading), "heading-writes-refused", "value", int_of(attr(heading, "AXValue")))
		set_attr(by_id("canvas.body"), "AXFocused", yes)
	case 2:
		focused := attr(nsapp(), "AXFocusedUIElement")
		check(attr_text(focused, "AXIdentifier") == "canvas.body", "focus", attr_text(focused, "AXIdentifier"))
		set_attr(by_id("canvas.body"), "AXSelectedTextRange", ssend(SObj, cls("NSValue"), "valueWithRange:", NS.Range{6, 4}))
	case 3:
		body := by_id("canvas.body")
		r := ssend(NS.Range, attr(body, "AXSelectedTextRange"), "rangeValue")
		check(attr_text(body, "AXSelectedText") == "café" && r.location == 6 && r.length == 4, "selection-utf16", attr_text(body, "AXSelectedText"), r)
		set_attr(body, "AXValue", nsstr("Hello café!"))
	case 4:
		check(attr_text(by_id("canvas.body"), "AXValue") == "Hello café!", "value-commit", attr_text(by_id("canvas.body"), "AXValue"))
		press(by_id("canvas.submit"))
		press(by_id("toolbar.bold"))
	case 5:
		check(int_of(attr(by_id("toolbar.bold"), "AXValue")) == 1, "toggle-press", int_of(attr(by_id("toolbar.bold"), "AXValue")))
		submit := by_id("canvas.submit")
		frame := ssend(NS.Rect, attr(submit, "AXFrame"), "rectValue")
		centre := NS.Point{frame.origin.x + frame.size.width / 2, frame.origin.y + frame.size.height / 2}
		hit := ssend(SObj, nsapp(), "accessibilityHitTest:", centre)
		check(same(hit, submit), "hit-test", attr_text(hit, "AXIdentifier"))
		press(find(app_window(), "AXTitle", "File"))
	case 6:
		file := find(app_window(), "AXTitle", "File")
		menu := find(file, "AXRole", "AXMenu")
		new_item, save := find(menu, "AXTitle", "New"), find(menu, "AXTitle", "Save")
		if !check(menu != nil && new_item != nil && save != nil, "menu-open", "AXMenuBarItem File > AXMenu > New, Save") {return}
		focused := attr(nsapp(), "AXFocusedUIElement")
		check(attr_text(new_item, "AXRole") == "AXMenuItem" && has_action(new_item, "AXPress") && same(focused, new_item), "menu-item-enabled-highlighted", attr_text(focused, "AXTitle"))
		enabled := attr(save, "AXEnabled")
		check(is_class(enabled, "NSNumber") && !ssend(bool, enabled, "boolValue") && !has_action(save, "AXPress"), "menu-item-disabled", "no AXPress offered")
		// (The external phase proves AppKit refuses AXPress on it.)
	case 7:
		file := find(app_window(), "AXTitle", "File")
		check(find(file, "AXRole", "AXMenu") != nil, "menu-stays-open")
		press(find(find(file, "AXRole", "AXMenu"), "AXTitle", "New"))
	case 8:
		check(find(find(app_window(), "AXTitle", "File"), "AXRole", "AXMenu") == nil, "menu-item-press-closes")
		press(find(app_window(), "AXTitle", "View"))
	case 9:
		wrap := find(find(find(app_window(), "AXTitle", "View"), "AXRole", "AXMenu"), "AXTitle", "Word Wrap")
		mark := attr_text(wrap, "AXMenuItemMarkChar")
		check(mark == "\u2713", "menu-item-checked", code_points(mark))
		press(wrap)
	case 10:
		fmt.eprintf("a11y-appkit: PASS checks=%d\n", st.checks)
		st.done = true
	}
	st.stage += 1
}

} // when DAGDA_A11Y_APPKIT_SELFTEST
