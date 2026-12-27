#+build darwin
package sdlhost

// The macOS system menu bar (#352): AppKit glue for native_menu.odin.
//
// A window on the Cocoa video driver whose App.menu_bar is .Platform or
// .Native_And_Drawn shows App.menus in NSApp's main menu. The default,
// .Drawn, adds nothing. DAGDA_NATIVE_MENU=0 turns it off for every window;
// DAGDA_NATIVE_MENU=1 turns it on for .Drawn windows too (for testing). SDL creates
// that main menu with the application menu (About, Hide, Quit) and the
// Window menu; the host inserts its menus between the two, merges the
// standard Edit menu in, appends an app Window menu's items to SDL's Window
// menu, and adds Help last as NSApp.helpMenu, where AppKit puts the menu
// search field. Removing them (another window becomes key, the menus empty,
// the window closes) leaves SDL's menu as it was.
//
// One handler. A native item's action (a click, a menu search result, VoiceOver
// pressing it) queues its Object_Id; the host loop's next turn runs it through
// native_menu_apply, so it reaches App.handle exactly as a click on the drawn
// row does, with .Local origin.
//
// Shortcuts. Rows show their shortcut as a key equivalent. SDL hands every
// key-down to the host before NSApp looks for a key equivalent
// (SDL3Application sendEvent: and Cocoa_PumpEventsUntilDate), so the host's
// own shortcut route (App.menu_shortcuts, keymaps, the focused field, IME
// and popup precedence) already has the key, as on every other platform.
// AppKit then runs the item whose key equivalent matches; an item run for
// the current key-down does nothing, so one press acts once. SDL's
// application and Window menus keep their own key equivalents (Command+Q,
// Command+H, Command+M), as before.
//
// Threading. SDL runs Cocoa on the main thread, the host thread. Actions are
// called inside SDL's event pump; they only queue.
//
// DAGDA_NATIVE_MENU_TRACE=1 prints the installed main menu, read back from
// AppKit, and each chosen item to stderr ("native-menu: ...").

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "file")
NObj :: ^NS.Object

@(private = "file")
nsend :: intrinsics.objc_send

@(private = "file")
g_owner: ^Host // the window whose menus the system menu bar shows
@(private = "file")
g_context: runtime.Context
@(private = "file")
g_target: NObj // retained DagdaNativeMenuTarget, the items' target
@(private = "file")
g_help_menu: NObj // the NSMenu installed as NSApp.helpMenu, if any
@(private = "file")
g_trace: bool

@(private = "file")
NS_MOD_SHIFT :: NS.UInteger(1 << 17)
@(private = "file")
NS_MOD_CONTROL :: NS.UInteger(1 << 18)
@(private = "file")
NS_MOD_OPTION :: NS.UInteger(1 << 19)
@(private = "file")
NS_MOD_COMMAND :: NS.UInteger(1 << 20)

@(private = "file")
cls :: proc "contextless" (name: cstring) -> NObj {
	return (NObj)(objc.objc_lookUpClass(name))
}

@(private = "file")
nstr :: proc "contextless" (s: string) -> NObj {
	str := nsend(NObj, cls("NSString"), "alloc")
	str = nsend(NObj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4)) // NSUTF8StringEncoding
	return nsend(NObj, str, "autorelease")
}

@(private = "file")
ostr :: proc "contextless" (o: NObj) -> string {
	if o == nil {
		return ""
	}
	cs := nsend(cstring, o, "UTF8String")
	return cs == nil ? "" : string(cs)
}

@(private = "file")
ns_app :: proc "contextless" () -> NObj {
	return nsend(NObj, cls("NSApplication"), "sharedApplication")
}

// by_key_equivalent reports whether AppKit runs item because the current
// key-down matches its key equivalent (see Shortcuts in the header). Return
// in the Help menu's search results, or VoiceOver's keys, do not match.
@(private = "file")
by_key_equivalent :: proc "contextless" (item: NObj) -> bool {
	ev := nsend(NObj, ns_app(), "currentEvent")
	if ev == nil || nsend(NS.UInteger, ev, "type") != 10 { // NSEventTypeKeyDown
		return false
	}
	key := nsend(NObj, item, "keyEquivalent")
	if key == nil || nsend(NS.UInteger, key, "length") == 0 {
		return false
	}
	chars := nsend(NObj, ev, "charactersIgnoringModifiers")
	if chars == nil {
		return false
	}
	lower_chars := nsend(NObj, chars, "lowercaseString")
	lower_key := nsend(NObj, key, "lowercaseString")
	if !nsend(bool, lower_chars, "isEqualToString:", lower_key) {
		return false
	}
	mods := NS_MOD_COMMAND | NS_MOD_CONTROL | NS_MOD_OPTION
	return nsend(NS.UInteger, ev, "modifierFlags") & mods == nsend(NS.UInteger, item, "keyEquivalentModifierMask") & mods
}

@(private = "file")
item_chosen :: proc "c" (self: NObj, cmd: objc.SEL, sender: NObj) {
	context = g_context
	h := g_owner
	if h == nil || sender == nil {
		return
	}
	tag := nsend(NS.Integer, sender, "tag")
	id := dagda.Object_Id(transmute(u64)i64(tag))
	if by_key_equivalent(sender) {
		if g_trace {
			fmt.eprintf("native-menu: key equivalent left to the host id=%d\n", u64(id))
		}
		return
	}
	if g_trace {
		fmt.eprintf("native-menu: chosen id=%d\n", u64(id))
	}
	native_menu_queue(h, {id = id})
}

@(private = "file")
standard_chosen :: proc "c" (self: NObj, cmd: objc.SEL, sender: NObj) {
	context = g_context
	h := g_owner
	if h == nil || sender == nil {
		return
	}
	tag := int(nsend(NS.Integer, sender, "tag"))
	if tag <= int(Native_Menu_Standard.None) || tag > int(max(Native_Menu_Standard)) {
		return
	}
	std := Native_Menu_Standard(tag)
	if by_key_equivalent(sender) {
		if g_trace {
			fmt.eprintf("native-menu: key equivalent left to the host standard=%v\n", std)
		}
		return
	}
	if g_trace {
		fmt.eprintf("native-menu: chosen standard=%v\n", std)
	}
	native_menu_queue(h, {standard = std})
}

@(private = "file")
register_target :: proc() -> bool {
	if g_target != nil {
		return true
	}
	c := objc.objc_lookUpClass("DagdaNativeMenuTarget")
	if c == nil {
		c = objc.objc_allocateClassPair(objc.objc_lookUpClass("NSObject"), "DagdaNativeMenuTarget", 0)
		if c == nil {
			return false
		}
		ok := objc.class_addMethod(c, objc.sel_registerName("dagdaItemChosen:"), objc.IMP(rawptr(item_chosen)), "v@:@")
		ok &= objc.class_addMethod(c, objc.sel_registerName("dagdaStandardChosen:"), objc.IMP(rawptr(standard_chosen)), "v@:@")
		if !ok {
			objc.objc_disposeClassPair(c)
			return false
		}
		objc.objc_registerClassPair(c)
	}
	g_target = nsend(NObj, nsend(NObj, (NObj)(c), "alloc"), "init")
	return g_target != nil
}

@(private = "file")
new_menu :: proc(title: string) -> NObj {
	menu := nsend(NObj, nsend(NObj, cls("NSMenu"), "alloc"), "initWithTitle:", nstr(title))
	nsend(nil, menu, "setAutoenablesItems:", bool(false))
	return nsend(NObj, menu, "autorelease")
}

// new_item returns a +1 NSMenuItem (the caller adds it to a menu and
// releases it, or keeps the reference to remove it later).
@(private = "file")
new_item :: proc(m: ^Native_Menu_Model, n: Native_Menu_Node, with_key := true) -> NObj {
	if n.kind == .Separator {
		return nsend(NObj, nsend(NObj, cls("NSMenuItem"), "separatorItem"), "retain")
	}
	action: objc.SEL
	tag := 0
	switch n.kind {
	case .Item:
		action = objc.sel_registerName("dagdaItemChosen:")
		tag = int(transmute(i64)u64(n.id))
	case .Standard:
		action = objc.sel_registerName("dagdaStandardChosen:")
		tag = int(n.standard)
	case .Menu, .Submenu, .Separator:
	}
	title := native_menu_node_title(m, n)
	key := with_key ? native_menu_node_key(m, n) : ""
	item := nsend(NObj, cls("NSMenuItem"), "alloc")
	item = nsend(NObj, item, "initWithTitle:action:keyEquivalent:", nstr(title), action, nstr(key))
	if action != nil {
		nsend(nil, item, "setTarget:", g_target)
		nsend(nil, item, "setTag:", NS.Integer(tag))
	}
	if len(key) > 0 {
		mask := NS.UInteger(0)
		if .Shift in n.mods {mask |= NS_MOD_SHIFT}
		if .Ctrl in n.mods {mask |= NS_MOD_CONTROL}
		if .Option in n.mods {mask |= NS_MOD_OPTION}
		if .Cmd in n.mods {mask |= NS_MOD_COMMAND}
		nsend(nil, item, "setKeyEquivalentModifierMask:", mask)
	}
	nsend(nil, item, "setEnabled:", n.enabled)
	if n.checkable {
		nsend(nil, item, "setState:", NS.Integer(n.checked ? 1 : 0))
	}
	if n.kind == .Menu || n.kind == .Submenu {
		nsend(nil, item, "setSubmenu:", new_menu(title))
	}
	return item
}

@(private = "file")
uninstall :: proc(h: ^Host) {
	st := &h.native_menu
	for it in st.top_items {
		item := (NObj)(it)
		if menu := nsend(NObj, item, "menu"); menu != nil {
			nsend(nil, menu, "removeItem:", item)
		}
		nsend(nil, item, "release")
	}
	for it in st.window_items {
		item := (NObj)(it)
		if menu := nsend(NObj, item, "menu"); menu != nil {
			nsend(nil, menu, "removeItem:", item)
		}
		nsend(nil, item, "release")
	}
	clear(&st.top_items)
	clear(&st.window_items)
	if g_help_menu != nil {
		app := ns_app()
		if nsend(NObj, app, "helpMenu") == g_help_menu {
			nsend(nil, app, "setHelpMenu:", NObj(nil))
		}
		nsend(nil, g_help_menu, "release")
		g_help_menu = nil
	}
	st.installed = false
}

@(private = "file")
install :: proc(h: ^Host, m: ^Native_Menu_Model) {
	st := &h.native_menu
	app := ns_app()
	main_menu := nsend(NObj, app, "mainMenu")
	if main_menu == nil {
		main_menu = new_menu("Main Menu")
		nsend(nil, app, "setMainMenu:", main_menu)
	}
	window_menu := nsend(NObj, app, "windowsMenu")
	count := int(nsend(NS.Integer, main_menu, "numberOfItems"))
	insert_at := count
	for i in 0 ..< count {
		it := nsend(NObj, main_menu, "itemAtIndex:", NS.Integer(i))
		if window_menu != nil && nsend(NObj, it, "submenu") == window_menu {
			insert_at = i
			break
		}
	}
	if insert_at == 0 && count > 0 {
		insert_at = 1 // the application menu stays first
	}
	// The NSMenu each Menu and Submenu node fills.
	menus := make([]NObj, len(m.nodes), context.temp_allocator)
	help_item: NObj
	for n, i in m.nodes {
		if n.kind == .Menu {
			if n.role == .Window && window_menu != nil {
				menus[i] = window_menu
				if i + 1 < len(m.nodes) && m.nodes[i + 1].parent == i32(i) {
					sep := nsend(NObj, nsend(NObj, cls("NSMenuItem"), "separatorItem"), "retain")
					nsend(nil, window_menu, "addItem:", sep)
					append(&st.window_items, rawptr(sep))
				}
				continue
			}
			item := new_item(m, n)
			menus[i] = nsend(NObj, item, "submenu")
			append(&st.top_items, rawptr(item))
			if n.role == .Help {
				help_item = item
				continue
			}
			nsend(nil, main_menu, "insertItem:atIndex:", item, NS.Integer(insert_at))
			insert_at += 1
			continue
		}
		if n.parent < 0 || menus[n.parent] == nil {
			continue
		}
		parent := menus[n.parent]
		// SDL's Window menu keeps its own key equivalents, so an app item
		// there shows none (the host's shortcut route still has the key).
		item := new_item(m, n, parent != window_menu)
		if n.kind == .Submenu {
			menus[i] = nsend(NObj, item, "submenu")
		}
		nsend(nil, parent, "addItem:", item)
		if parent == window_menu {
			append(&st.window_items, rawptr(item))
		} else {
			nsend(nil, item, "release")
		}
	}
	if help_item != nil {
		nsend(nil, main_menu, "addItem:", help_item)
		g_help_menu = nsend(NObj, nsend(NObj, help_item, "submenu"), "retain")
		nsend(nil, app, "setHelpMenu:", g_help_menu)
	}
	st.installed = true
	if g_trace {
		trace_main_menu(main_menu)
	}
}

// trace_main_menu prints the main menu as AppKit holds it, one JSON line:
// [{"title":...,"enabled":...,"key":...,"mods":...,"state":...,"items":[...]}].
@(private = "file")
trace_main_menu :: proc(main_menu: NObj) {
	b := strings.builder_make(context.temp_allocator)
	write_menu :: proc(b: ^strings.Builder, menu: NObj, depth: int) {
		strings.write_byte(b, '[')
		n := int(nsend(NS.Integer, menu, "numberOfItems"))
		for i in 0 ..< n {
			it := nsend(NObj, menu, "itemAtIndex:", NS.Integer(i))
			if i > 0 {
				strings.write_byte(b, ',')
			}
			if nsend(bool, it, "isSeparatorItem") {
				strings.write_string(b, `{"separator":true}`)
				continue
			}
			strings.write_string(b, `{"title":`)
			strings.write_quoted_string(b, ostr(nsend(NObj, it, "title")))
			fmt.sbprintf(b, `,"enabled":%v,"key":`, nsend(bool, it, "isEnabled"))
			strings.write_quoted_string(b, ostr(nsend(NObj, it, "keyEquivalent")))
			fmt.sbprintf(b, `,"mods":%d,"state":%d,"tag":%d`, nsend(NS.UInteger, it, "keyEquivalentModifierMask") >> 17, nsend(NS.Integer, it, "state"), nsend(NS.Integer, it, "tag"))
			if sub := nsend(NObj, it, "submenu"); sub != nil && depth < MENU_MAX_DEPTH + 2 {
				strings.write_string(b, `,"items":`)
				write_menu(b, sub, depth + 1)
			}
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	write_menu(&b, main_menu, 0)
	help := nsend(NObj, ns_app(), "helpMenu")
	fmt.eprintf("native-menu: tree help=%q %s\n", help != nil ? ostr(nsend(NObj, help, "title")) : "", strings.to_string(b))
}

@(private = "package")
native_menu_init :: proc(h: ^Host, video_driver: string) {
	if h.window == nil || video_driver != "cocoa" || pthread_main_np() == 0 {
		return
	}
	switch os.get_env("DAGDA_NATIVE_MENU", context.temp_allocator) {
	case "0":
		return
	case "1":
		h.native_menu.forced = true
	}
	if native_menu_mode(h) == .Drawn {
		h.native_menu.forced = false
		return
	}
	if !register_target() {
		return
	}
	g_context = context
	g_trace = os.get_env("DAGDA_NATIVE_MENU_TRACE", context.temp_allocator) == "1"
	h.native_menu.eligible = true
}

@(private = "package")
native_menu_destroy :: proc(h: ^Host) {
	if g_owner == h {
		pool := nsend(NObj, nsend(NObj, cls("NSAutoreleasePool"), "alloc"), "init")
		uninstall(h)
		nsend(nil, pool, "drain")
		g_owner = nil
	}
	native_menu_state_destroy(&h.native_menu)
}

@(private = "package")
native_menu_sync :: proc(h: ^Host) {
	st := &h.native_menu
	if !st.eligible || h.closing || h.window == nil {
		return
	}
	if g_owner == nil {
		// native_menu_destroy clears g_owner before the host goes away; the
		// rawptr conversion tells the compiler that this escape is intended.
		g_owner = (^Host)(rawptr(h))
		st.synced_serial = 0
	}
	if g_owner != h || st.synced_serial == h.frame_serial {
		return
	}
	st.synced_serial = h.frame_serial
	if !native_menu_build(h, &st.scratch) {
		if g_trace {
			fmt.eprintln("native-menu: more than NATIVE_MENU_MAX_NODES rows; keeping the previous menus")
		}
		return
	}
	want := len(st.scratch.nodes) > 0
	if st.installed == want && native_menu_model_equal(&st.scratch, &st.shown) {
		return
	}
	pool := nsend(NObj, nsend(NObj, cls("NSAutoreleasePool"), "alloc"), "init")
	defer nsend(nil, pool, "drain")
	uninstall(h)
	if want {
		install(h, &st.scratch)
	} else if g_trace {
		fmt.eprintln("native-menu: no menus; the system menu bar shows SDL's own")
	}
	st.shown, st.scratch = st.scratch, st.shown
}

// native_menu_window_focused gives the system menu bar to a window that
// becomes key (run_multi): it shows that window's menus.
@(private = "package")
native_menu_window_focused :: proc(h: ^Host) {
	if !h.native_menu.eligible || g_owner == h || h.window == nil {
		return
	}
	if prev := g_owner; prev != nil {
		pool := nsend(NObj, nsend(NObj, cls("NSAutoreleasePool"), "alloc"), "init")
		uninstall(prev)
		nsend(nil, pool, "drain")
		native_menu_model_clear(&prev.native_menu.shown)
		prev.native_menu.synced_serial = 0
	}
	g_owner = (^Host)(rawptr(h))
	h.native_menu.synced_serial = 0
	native_menu_sync(h)
}

// send_chord pushes one key press (down and up) for the window, as
// push_sdl_key does for --control-stdin.
@(private = "file")
send_chord :: proc(h: ^Host, chord: Native_Menu_Chord) -> bool {
	key, mod, ok := native_menu_chord_event(chord)
	if !ok || h.window == nil {
		return false
	}
	down: sdl.Event
	down.type = .KEY_DOWN
	down.key.windowID = sdl.GetWindowID(h.window)
	down.key.key = key
	down.key.mod = mod
	down.key.down = true
	if !sdl.PushEvent(&down) {
		return false
	}
	up := down
	up.type = .KEY_UP
	up.key.down = false
	return sdl.PushEvent(&up)
}

@(private = "package")
native_menu_poll :: proc(h: ^Host) -> bool {
	return native_menu_apply(h, send_chord)
}
