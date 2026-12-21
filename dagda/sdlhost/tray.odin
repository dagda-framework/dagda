package sdlhost

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// System tray icon, tray menu, and close-to-tray support (#349).
//
// An app opts in by passing a borrowed ^Tray_Config in App.tray (for run) or
// Multi_App.tray (for run_multi) with enabled = true. The tray menu uses the
// same Menu_Item, dagda.Menu_Check and Submenu types as App.menus, so one
// handle proc serves the native tray menu, the drawn menu bar, and driver
// invoke.
//
// Close-to-tray is opt-in (Tray_Config.close_to_tray = true). Apps that do not
// enable it keep existing last-window-quit behavior unchanged.
//
// Under headless or dummy video drivers where SDL_CreateTray returns nil, the
// driver model (inspect, invoke, and the "tray" op) remains fully operational
// while tray.native is nil and "native":false is reported by {"op":"tray"}.

// TRAY_SEPARATOR is a Menu_Item sentinel (empty text, empty role, disabled)
// that inserts a native separator in the tray menu. It is omitted from driver
// inspect and reported as {"separator":true} by the "tray" driver op.
TRAY_SEPARATOR :: Menu_Item{}

// TRAY_DEFAULT_BADGE_COLOR is the default circular unread badge dot color
// composited onto Tray_Config.icon when unread is true and unread_icon is empty.
TRAY_DEFAULT_BADGE_COLOR :: dagda.Color{235, 64, 52, 255}

// Tray_Config configures an optional system tray / menu bar icon and menu.
//
// Borrowed like App.menus and App.palette: keep the struct and every slice,
// string and byte slice it references valid until run / run_multi returns, and
// mutate fields only on the host thread (builders or callbacks such as handle).
Tray_Config :: struct {
	// Opt-in switch. Leaving enabled = false (or App.tray = nil) creates no
	// tray and adds zero per-frame work.
	enabled: bool,
	// Optional icon image (RGBA, PNG, or JPEG; see Image_Source). Publish a
	// new Image_Source.id when replacing icon pixels so the host refreshes the
	// SDL surface.
	icon: Image_Source,
	// Optional alternate icon shown while unread is true. When unread is true
	// and len(unread_icon.bytes) == 0, the host composites a circular unread
	// badge onto icon (or onto a 16x16 transparent surface when icon is empty).
	unread_icon: Image_Source,
	// Unread indicator state: shows unread_icon if set, else composites a badge
	// dot over icon.
	unread: bool,
	// Optional color for the composited unread badge dot when unread is true
	// and unread_icon is not set. nil uses TRAY_DEFAULT_BADGE_COLOR.
	unread_badge_color: Maybe(dagda.Color),
	// Tooltip displayed when hovering the tray icon (UTF-8; platform-dependent).
	tooltip: string,
	// Top-level tray menu items, built from the same Menu_Item type as App.menus.
	// Choosing an enabled item dispatches .Activate through App.handle (in run)
	// or Multi_App.on_shared_action / active window handle (in run_multi), with
	// current_action_origin() == .Local for native clicks and .Driver for driver
	// invoke. Use TRAY_SEPARATOR for a separator row.
	items: []Menu_Item,
	// Optional checked states for tray menu items (checked/unchecked checkboxes
	// in the native menu and "checked":true|false in driver inspect). In run,
	// App.menu_checks is consulted as a fallback (and Multi_App.shared_menu_checks
	// in run_multi), so items shared with App.menus need only one check table.
	menu_checks: []dagda.Menu_Check,
	// Optional submenus bound to tray item IDs (same Submenu type as App.submenus).
	// In run, App.submenus is consulted as a fallback (and Multi_App.shared_submenus
	// in run_multi).
	submenus: []Submenu,
	// Opt-in close-to-tray behavior. When false (the default), closing the last
	// window quits the app exactly as before. When true:
	// - In run: WINDOW_CLOSE_REQUESTED (after App.on_close_request, if set)
	//   hides the window instead of quitting; reopen it with show_window().
	//   Platform quit (SDL_EVENT_QUIT / Cmd+Q), quit_app(), request_close(),
	//   control-stdin "quit", and termination signals still quit cleanly.
	// - In run_multi: closing the last window keeps run_multi alive so a tray
	//   command can call open_window(); quit with quit_app() or request_quit().
	close_to_tray: bool,
	// Opt-in start-hidden behavior (#432). When enabled = true and
	// start_hidden = true:
	// - In run: the SDL window is created with SDL_WINDOW_HIDDEN and never
	//   mapped or presented until show_window() is called. A driver can still
	//   inspect the tray menu and observe "window_visible":false / "windows":[],
	//   just as after close-to-tray.
	// - If SDL cannot create a native tray on a desktop video driver (for
	//   example GNOME without a tray extension), run shows the window anyway so
	//   the app is never unreachable; tray_native_active() remains false so the
	//   app can adapt its UI. Under headless drivers (dummy, offscreen), the
	//   window stays hidden so driver tests can exercise the hidden-start flow.
	// - In run_multi: multi_tray_init runs before Multi_App.on_start, so
	//   on_start can skip open_window() while tray_native_active() is true (or
	//   under headless drivers) and open a window as a fallback otherwise.
	start_hidden: bool,
	// Optional host-thread callback invoked in run when the window hides to
	// tray (visible = false) or reopens from tray (visible = true).
	on_window_visibility: proc(user_data: rawptr, visible: bool),
}

@(private = "package")
Tray_Icon_Source_Kind :: enum u8 {
	None,
	Icon,
	Badge,
	Unread_Icon,
}

@(private = "package")
Tray_Entry_Kind :: enum u8 {
	Separator,
	Button,
	Checkbox,
	Submenu,
}

@(private = "package")
Tray_Icon_Key :: struct {
	has_icon:    bool,
	icon_id:     u64,
	icon_ptr:    rawptr,
	icon_len:    int,
	icon_w:      int,
	icon_h:      int,
	unread:      bool,
	use_alt:     bool,
	badge_color: Maybe(dagda.Color),
}

@(private = "package")
Tray_Native_Entry :: struct {
	id:    dagda.Object_Id,
	entry: ^sdl.TrayEntry,
}

@(private = "package")
Tray_Synced_Item :: struct {
	kind:       Tray_Entry_Kind,
	id:         dagda.Object_Id,
	role:       string,
	text:       string, // owned clone of display text
	enabled:    bool,
	checked:    bool,
	depth:      int,
	parent_id:  dagda.Object_Id,
	has_parent: bool,
	entry:      ^sdl.TrayEntry,
}

@(private = "package")
Tray_State :: struct {
	active:             bool,
	headless:           bool,
	native:             ^sdl.Tray,
	native_menu:        ^sdl.TrayMenu,
	root_entries:       [dynamic]^sdl.TrayEntry,
	native_entries:     [dynamic]Tray_Native_Entry,
	synced_items:       [dynamic]Tray_Synced_Item,
	synced_icon_key:    Tray_Icon_Key,
	has_synced_icon:    bool,
	icon_source:        Tray_Icon_Source_Kind,
	icon_width:         int,
	icon_height:        int,
	synced_tooltip:     string,
	has_synced_tooltip: bool,
	video_driver:       string,
	window_hidden:      bool,
	visibility_changed: bool,
	wake_event_type:    u32,
	mu:                 sync.Mutex,
	pending_clicks:     [64]dagda.Object_Id,
	pending_count:      int,
	// Used by run_multi when zero windows are open so inspect and invoke still
	// reach tray menu items.
	driver_frame:       dagda.Frame,
	driver_menu_checks: [dynamic]dagda.Menu_Check,
	driver_menu_tree:   [dynamic]dagda.Menu_Tree_Entry,
	driver_labels:      [dynamic]u8,
	driver_action:      Action_Dispatch,
}

// --- Public Host-Thread Helpers ---

@(private = "file")
tray_current_host :: proc() -> ^Host {
	if dispatch_host != nil {
		return dispatch_host
	}
	return callback_host
}

// tray_is_separator reports whether item is the TRAY_SEPARATOR sentinel.
tray_is_separator :: proc(item: Menu_Item) -> bool {
	return len(item.text) == 0 && len(item.info.role) == 0 && !item.enabled
}

// show_window reopens and raises the window after it was closed to tray in run.
// In run_multi, it focuses and raises an existing open window if any (returns
// false when zero windows are open; call open_window to create one).
// Call only on the host thread.
show_window :: proc() -> bool {
	if sess := active_window_session; sess != nil {
		if wid, has := active_window(sess); has {
			return focus_window(sess, wid)
		}
		for w in sess.windows {
			if !w.closing {
				return focus_window(sess, w.id)
			}
		}
		return false
	}
	h := tray_current_host()
	if h == nil {
		return false
	}
	host_show_window_from_tray(h)
	return true
}

// hide_window hides the single window to the tray in run (or closes the active
// window in run_multi). Call only on the host thread.
hide_window :: proc() -> bool {
	if sess := active_window_session; sess != nil {
		if wid, has := active_window(sess); has {
			return close_window(sess, wid, force = true)
		}
		return false
	}
	h := tray_current_host()
	if h == nil {
		return false
	}
	host_hide_window_to_tray(h)
	return true
}

// window_visible reports whether the app currently has a visible open window
// (not hidden to tray in run, or window_count > 0 in run_multi).
// Call only on the host thread.
window_visible :: proc() -> bool {
	if sess := active_window_session; sess != nil {
		return window_count(sess) > 0
	}
	h := tray_current_host()
	if h == nil {
		return false
	}
	return !h.tray.window_hidden
}

// quit_app requests a clean exit (code 0) for the running run or run_multi
// loop, bypassing close-to-tray. Call only on the host thread (for example
// from a tray "Quit" menu item handler).
quit_app :: proc() {
	if sess := active_window_session; sess != nil {
		request_quit(sess)
		return
	}
	if h := tray_current_host(); h != nil {
		h.quit_requested = true
	}
}

// tray_native_active reports whether SDL created a real native OS tray icon
// for the current run or run_multi session (false under headless/dummy drivers).
tray_native_active :: proc() -> bool {
	if sess := active_window_session; sess != nil {
		return sess.tray.native != nil
	}
	if h := tray_current_host(); h != nil {
		return h.tray.native != nil
	}
	return false
}

// --- Configuration Queries (O(1) when unused) ---

@(private = "package")
tray_enabled :: proc(cfg: ^Tray_Config) -> bool {
	return cfg != nil && cfg.enabled
}

@(private = "package")
tray_close_to_tray :: proc(cfg: ^Tray_Config) -> bool {
	return cfg != nil && cfg.enabled && cfg.close_to_tray
}

@(private = "package")
tray_start_hidden :: proc(cfg: ^Tray_Config) -> bool {
	return cfg != nil && cfg.enabled && cfg.start_hidden
}

// tray_should_start_hidden reports whether run should keep the newly created
// window hidden at startup. On desktop video drivers where SDL could not create
// a native tray (for example GNOME without a tray extension), it returns false
// so run falls back to showing the window. Under headless drivers (dummy,
// offscreen), it returns true so driver e2e tests can exercise start_hidden.
@(private = "package")
tray_should_start_hidden :: proc(cfg: ^Tray_Config, st: ^Tray_State, headless: bool) -> bool {
	if !tray_start_hidden(cfg) || headless || st == nil || !st.active {
		return false
	}
	if !appearance_is_headless_driver(st.video_driver) && st.native == nil {
		return false
	}
	return true
}

@(private = "package")
tray_has_items :: proc(cfg: ^Tray_Config) -> bool {
	return cfg != nil && cfg.enabled && len(cfg.items) > 0
}

// --- Icon Decoding and Unread Badge Compositing ---

@(private = "package")
tray_icon_key_for :: proc(cfg: ^Tray_Config) -> Tray_Icon_Key {
	if cfg == nil || !cfg.enabled {
		return {}
	}
	use_alt := cfg.unread && len(cfg.unread_icon.bytes) > 0
	src := use_alt ? cfg.unread_icon : cfg.icon
	has_icon := len(src.bytes) > 0
	return Tray_Icon_Key{
		has_icon    = has_icon,
		icon_id     = src.id,
		icon_ptr    = has_icon ? raw_data(src.bytes) : nil,
		icon_len    = len(src.bytes),
		icon_w      = src.width,
		icon_h      = src.height,
		unread      = cfg.unread,
		use_alt     = use_alt,
		badge_color = cfg.unread_badge_color,
	}
}

// tray_apply_badge_dot composites an anti-aliased circular unread badge dot
// with a subtle dark contrast outline into the top-right corner of an RGBA8
// pixel buffer (4*w*h bytes).
@(private = "package")
tray_apply_badge_dot :: proc(pixels: []u8, w, h: int, badge_color: dagda.Color) {
	if w <= 0 || h <= 0 || len(pixels) < 4 * w * h {
		return
	}
	min_dim := f32(min(w, h))
	radius := clamp(min_dim * 0.22, 2.5, min_dim * 0.34)
	margin := max(min_dim * 0.05, 0.5)
	cx := f32(w) - radius - margin
	cy := radius + margin
	ring_r := radius + max(min_dim * 0.04, 0.75)

	x0 := max(int(math.floor(cx - ring_r - 1.5)), 0)
	x1 := min(int(math.ceil(cx + ring_r + 1.5)), w)
	y0 := max(int(math.floor(cy - ring_r - 1.5)), 0)
	y1 := min(int(math.ceil(cy + ring_r + 1.5)), h)

	br := f32(badge_color.r) / 255.0
	bg := f32(badge_color.g) / 255.0
	bb := f32(badge_color.b) / 255.0
	ba := f32(badge_color.a) / 255.0

	// Subtle dark contrast outline so the unread dot reads cleanly on both
	// light and dark menu bars / system trays.
	ring_col := [4]f32{0.08, 0.09, 0.12, 0.85}

	blend_over :: proc(dst: []u8, idx: int, sr, sg, sb, sa: f32) {
		if sa <= 0 {
			return
		}
		dr := f32(dst[idx + 0]) / 255.0
		dg := f32(dst[idx + 1]) / 255.0
		db := f32(dst[idx + 2]) / 255.0
		da := f32(dst[idx + 3]) / 255.0
		out_a := sa + da * (1.0 - sa)
		if out_a <= 0 {
			dst[idx + 0], dst[idx + 1], dst[idx + 2], dst[idx + 3] = 0, 0, 0, 0
			return
		}
		out_r := (sr * sa + dr * da * (1.0 - sa)) / out_a
		out_g := (sg * sa + dg * da * (1.0 - sa)) / out_a
		out_b := (sb * sa + db * da * (1.0 - sa)) / out_a
		dst[idx + 0] = u8(clamp(math.round(out_r * 255.0), 0, 255))
		dst[idx + 1] = u8(clamp(math.round(out_g * 255.0), 0, 255))
		dst[idx + 2] = u8(clamp(math.round(out_b * 255.0), 0, 255))
		dst[idx + 3] = u8(clamp(math.round(out_a * 255.0), 0, 255))
	}

	for py in y0 ..< y1 {
		dy := (f32(py) + 0.5) - cy
		for px in x0 ..< x1 {
			dx := (f32(px) + 0.5) - cx
			dist := math.sqrt(dx * dx + dy * dy)
			if dist > ring_r + 1.0 {
				continue
			}
			idx := (py * w + px) * 4
			// Outer contrast ring coverage.
			ring_cov := clamp(ring_r + 0.5 - dist, 0.0, 1.0)
			if ring_cov > 0 {
				blend_over(pixels, idx, ring_col[0], ring_col[1], ring_col[2], ring_col[3] * ring_cov)
			}
			// Inner badge dot coverage.
			dot_cov := clamp(radius + 0.5 - dist, 0.0, 1.0)
			if dot_cov > 0 {
				blend_over(pixels, idx, br, bg, bb, ba * dot_cov)
			}
		}
	}
}

// tray_build_icon_pixels builds an owned RGBA8 buffer for cfg's current icon
// and unread state. Caller frees pixels with delete(pixels).
@(private = "package")
tray_build_icon_pixels :: proc(cfg: ^Tray_Config) -> (pixels: []u8, width, height: int, kind: Tray_Icon_Source_Kind) {
	if cfg == nil || !cfg.enabled {
		return nil, 0, 0, .None
	}
	if cfg.unread && len(cfg.unread_icon.bytes) > 0 {
		px, w, h, ok := image_source_pixels(cfg.unread_icon)
		if ok {
			return px, w, h, .Unread_Icon
		}
	}
	if len(cfg.icon.bytes) > 0 {
		px, w, h, ok := image_source_pixels(cfg.icon)
		if ok {
			if cfg.unread {
				col := cfg.unread_badge_color.? or_else TRAY_DEFAULT_BADGE_COLOR
				tray_apply_badge_dot(px, w, h, col)
				return px, w, h, .Badge
			}
			return px, w, h, .Icon
		}
	}
	if cfg.unread {
		// No base icon supplied: synthesize a 16x16 badge-only indicator.
		w, h := 16, 16
		buf, err := make([]u8, 4 * w * h)
		if err != nil {
			return nil, 0, 0, .None
		}
		col := cfg.unread_badge_color.? or_else TRAY_DEFAULT_BADGE_COLOR
		tray_apply_badge_dot(buf, w, h, col)
		return buf, w, h, .Badge
	}
	return nil, 0, 0, .None
}

@(private = "file")
tray_create_surface_from_rgba :: proc(pixels: []u8, w, h: int) -> ^sdl.Surface {
	if len(pixels) == 0 || w <= 0 || h <= 0 || len(pixels) < 4 * w * h {
		return nil
	}
	return sdl.CreateSurfaceFrom(c.int(w), c.int(h), .RGBA32, raw_data(pixels), c.int(w * 4))
}

// --- Tray Menu Lookup & Traversal ---

@(private = "package")
tray_item_checked :: proc(cfg: ^Tray_Config, fallback_checks: []dagda.Menu_Check, item_id: dagda.Object_Id) -> (checked: bool, ok: bool) {
	if cfg != nil && len(cfg.menu_checks) > 0 {
		if v, found := dagda.menu_check_lookup(cfg.menu_checks, item_id); found {
			return v, true
		}
	}
	if len(fallback_checks) > 0 {
		return dagda.menu_check_lookup(fallback_checks, item_id)
	}
	return false, false
}

@(private = "package")
tray_submenu_items :: proc(cfg: ^Tray_Config, fallback_submenus: []Submenu, item_id: dagda.Object_Id) -> (items: []Menu_Item, ok: bool) {
	if cfg != nil {
		for entry in cfg.submenus {
			if entry.item_id == item_id && len(entry.items) > 0 {
				return entry.items, true
			}
		}
	}
	for entry in fallback_submenus {
		if entry.item_id == item_id && len(entry.items) > 0 {
			return entry.items, true
		}
	}
	return nil, false
}

@(private = "file")
tray_item_is_submenu :: proc(cfg: ^Tray_Config, fallback_submenus: []Submenu, item_id: dagda.Object_Id) -> bool {
	_, ok := tray_submenu_items(cfg, fallback_submenus, item_id)
	return ok
}

@(private = "package")
Tray_Flat_Item :: struct {
	item:       Menu_Item,
	kind:       Tray_Entry_Kind,
	checked:    bool,
	depth:      int,
	parent_id:  dagda.Object_Id,
	has_parent: bool,
}

@(private = "file")
tray_chain_contains :: proc(ancestors: []dagda.Object_Id, id: dagda.Object_Id) -> bool {
	for a in ancestors {
		if a == id {
			return true
		}
	}
	return false
}

@(private = "file")
tray_collect_recursive :: proc(
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
	items: []Menu_Item,
	depth: int,
	parent_id: dagda.Object_Id,
	has_parent: bool,
	ancestors: ^[MENU_MAX_DEPTH]dagda.Object_Id,
	out: ^[dynamic]Tray_Flat_Item,
) {
	for item in items {
		if tray_is_separator(item) {
			append(out, Tray_Flat_Item{
				item       = item,
				kind       = .Separator,
				depth      = depth,
				parent_id  = parent_id,
				has_parent = has_parent,
			})
			continue
		}
		sub_items, has_sub := tray_submenu_items(cfg, fallback_submenus, item.info.id)
		opens_sub := has_sub && depth < MENU_MAX_DEPTH && !tray_chain_contains(ancestors[:depth], item.info.id)
		if opens_sub {
			append(out, Tray_Flat_Item{
				item       = item,
				kind       = .Submenu,
				depth      = depth,
				parent_id  = parent_id,
				has_parent = has_parent,
			})
			ancestors[depth] = item.info.id
			tray_collect_recursive(cfg, fallback_checks, fallback_submenus, sub_items, depth + 1, item.info.id, true, ancestors, out)
			continue
		}
		if has_sub {
			// Inert submenu row (at max depth or inside its own ancestor chain):
			// never expose as a clickable command.
			append(out, Tray_Flat_Item{
				item       = item,
				kind       = .Submenu,
				depth      = depth,
				parent_id  = parent_id,
				has_parent = has_parent,
			})
			continue
		}
		if checked, is_check := tray_item_checked(cfg, fallback_checks, item.info.id); is_check {
			append(out, Tray_Flat_Item{
				item       = item,
				kind       = .Checkbox,
				checked    = checked,
				depth      = depth,
				parent_id  = parent_id,
				has_parent = has_parent,
			})
		} else {
			append(out, Tray_Flat_Item{
				item       = item,
				kind       = .Button,
				depth      = depth,
				parent_id  = parent_id,
				has_parent = has_parent,
			})
		}
	}
}

@(private = "package")
tray_collect_flat :: proc(
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
	allocator := context.temp_allocator,
) -> [dynamic]Tray_Flat_Item {
	out := make([dynamic]Tray_Flat_Item, 0, cfg != nil ? len(cfg.items) : 0, allocator)
	if cfg == nil || !cfg.enabled || len(cfg.items) == 0 {
		return out
	}
	ancestors: [MENU_MAX_DEPTH]dagda.Object_Id
	tray_collect_recursive(cfg, fallback_checks, fallback_submenus, cfg.items, 0, 0, false, &ancestors, &out)
	return out
}

// tray_id_used reports whether id is used by any non-separator item in cfg's
// tray menu tree (used to prevent synthetic ID collisions in menu.odin).
@(private = "package")
tray_id_used :: proc(cfg: ^Tray_Config, fallback_submenus: []Submenu, id: dagda.Object_Id) -> bool {
	if cfg == nil || !cfg.enabled || len(cfg.items) == 0 {
		return false
	}
	flat := tray_collect_flat(cfg, nil, fallback_submenus, context.temp_allocator)
	for f in flat {
		if f.kind != .Separator && f.item.info.id == id {
			return true
		}
	}
	return false
}

// tray_item_enabled_command reports whether item_id is currently an enabled,
// clickable (non-separator, non-submenu) command in cfg's tray menu.
@(private = "package")
tray_item_enabled_command :: proc(cfg: ^Tray_Config, fallback_submenus: []Submenu, item_id: dagda.Object_Id) -> bool {
	if cfg == nil || !cfg.enabled || len(cfg.items) == 0 {
		return false
	}
	flat := tray_collect_flat(cfg, nil, fallback_submenus, context.temp_allocator)
	for f in flat {
		if (f.kind == .Button || f.kind == .Checkbox) && f.item.info.id == item_id && f.item.enabled {
			return true
		}
	}
	return false
}

// --- Native SDL3 Tray Callback & Sync ---

@(private = "file")
tray_native_callback :: proc "c" (userdata: rawptr, entry: ^sdl.TrayEntry) {
	st := (^Tray_State)(userdata)
	if st == nil || entry == nil {
		return
	}
	sync.mutex_lock(&st.mu)
	found := false
	clicked_id: dagda.Object_Id
	for ne in st.native_entries {
		if ne.entry == entry {
			clicked_id = ne.id
			found = true
			break
		}
	}
	if found && st.pending_count < len(st.pending_clicks) {
		st.pending_clicks[st.pending_count] = clicked_id
		st.pending_count += 1
	}
	ev_type := st.wake_event_type
	sync.mutex_unlock(&st.mu)
	if found && ev_type != 0 {
		ev: sdl.Event
		ev.type = sdl.EventType(ev_type)
		ev.user.data1 = rawptr(st)
		_ = sdl.PushEvent(&ev)
	}
}

@(private = "file")
tray_clear_synced_items :: proc(st: ^Tray_State) {
	for item in st.synced_items {
		delete(item.text)
	}
	clear(&st.synced_items)
}

@(private = "file")
tray_clear_native_entries :: proc(st: ^Tray_State) {
	for e in st.root_entries {
		if e != nil {
			sdl.RemoveTrayEntry(e)
		}
	}
	clear(&st.root_entries)
	sync.mutex_lock(&st.mu)
	clear(&st.native_entries)
	sync.mutex_unlock(&st.mu)
}

@(private = "package")
tray_init :: proc(
	st: ^Tray_State,
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
	video_driver: string,
	headless: bool,
) {
	if st == nil {
		return
	}
	if len(st.video_driver) == 0 && len(video_driver) > 0 {
		st.video_driver = strings.clone(video_driver)
	}
	st.headless = headless
	if !tray_enabled(cfg) {
		return
	}
	if st.wake_event_type == 0 {
		st.wake_event_type = u32(sdl.RegisterEvents(1))
	}
	st.active = true

	// Build initial icon pixels and metadata.
	key := tray_icon_key_for(cfg)
	pixels, w, h, src_kind := tray_build_icon_pixels(cfg)
	defer delete(pixels)
	st.synced_icon_key = key
	st.has_synced_icon = true
	st.icon_source = src_kind
	st.icon_width = w
	st.icon_height = h

	delete(st.synced_tooltip)
	st.synced_tooltip = strings.clone(cfg.tooltip)
	st.has_synced_tooltip = true

	// Create the real OS tray unless running headlessly (--snap/--tree or a
	// headless video driver such as dummy/offscreen: on macOS SDL_CreateTray
	// touches AppKit NSStatusBar even under dummy). On desktop video drivers
	// where SDL_CreateTray still returns nil (e.g. Linux without a tray
	// daemon), the driver model stays active with native = nil.
	if !headless && !appearance_is_headless_driver(st.video_driver) {
		surf := tray_create_surface_from_rgba(pixels, w, h)
		defer if surf != nil { sdl.DestroySurface(surf) }
		tip_cstr: cstring = nil
		if len(cfg.tooltip) > 0 {
			tip_cstr = strings.clone_to_cstring(cfg.tooltip)
		}
		defer if tip_cstr != nil { delete(tip_cstr) }
		st.native = sdl.CreateTray(surf, tip_cstr)
		if st.native != nil {
			st.native_menu = sdl.CreateTrayMenu(st.native)
		}
	}

	tray_sync_menu(st, cfg, fallback_checks, fallback_submenus)
}

@(private = "package")
tray_destroy :: proc(st: ^Tray_State) {
	if st == nil {
		return
	}
	sync.mutex_lock(&st.mu)
	clear(&st.native_entries)
	st.pending_count = 0
	sync.mutex_unlock(&st.mu)
	if st.native != nil {
		sdl.DestroyTray(st.native)
		st.native = nil
		st.native_menu = nil
	}
	clear(&st.root_entries)
	delete(st.root_entries)
	delete(st.native_entries)
	tray_clear_synced_items(st)
	delete(st.synced_items)
	delete(st.synced_tooltip)
	delete(st.video_driver)
	dagda.frame_destroy(&st.driver_frame)
	delete(st.driver_menu_checks)
	delete(st.driver_menu_tree)
	delete(st.driver_labels)
	st^ = {}
}

@(private = "file")
tray_populate_native_recursive :: proc(
	st: ^Tray_State,
	menu: ^sdl.TrayMenu,
	flat: []Tray_Flat_Item,
	start_idx: int,
	depth: int,
) -> int {
	i := start_idx
	for i < len(flat) && flat[i].depth == depth {
		f := flat[i]
		i += 1
		if f.kind == .Separator {
			entry := sdl.InsertTrayEntryAt(menu, -1, nil, {})
			if depth == 0 && entry != nil {
				append(&st.root_entries, entry)
			}
			append(&st.synced_items, Tray_Synced_Item{
				kind       = .Separator,
				depth      = depth,
				parent_id  = f.parent_id,
				has_parent = f.has_parent,
				entry      = entry,
			})
			continue
		}

		disp := menu_display_text_temp(f.item.text)
		label_cstr := strings.clone_to_cstring(disp)
		flags: sdl.TrayEntryFlags
		switch f.kind {
		case .Separator:
		case .Button:
			flags = sdl.TRAYENTRY_BUTTON
		case .Checkbox:
			flags = sdl.TRAYENTRY_CHECKBOX
			if f.checked {
				flags += sdl.TRAYENTRY_CHECKED
			}
		case .Submenu:
			flags = sdl.TRAYENTRY_SUBMENU
		}
		if !f.item.enabled {
			flags += sdl.TRAYENTRY_DISABLED
		}
		entry := menu != nil ? sdl.InsertTrayEntryAt(menu, -1, label_cstr, flags) : nil
		delete(label_cstr)

		if depth == 0 && entry != nil {
			append(&st.root_entries, entry)
		}
		if entry != nil && (f.kind == .Button || f.kind == .Checkbox) {
			sdl.SetTrayEntryCallback(entry, tray_native_callback, st)
			sync.mutex_lock(&st.mu)
			append(&st.native_entries, Tray_Native_Entry{id = f.item.info.id, entry = entry})
			sync.mutex_unlock(&st.mu)
		}
		append(&st.synced_items, Tray_Synced_Item{
			kind       = f.kind,
			id         = f.item.info.id,
			role       = f.item.info.role,
			text       = strings.clone(disp),
			enabled    = f.item.enabled,
			checked    = f.checked,
			depth      = depth,
			parent_id  = f.parent_id,
			has_parent = f.has_parent,
			entry      = entry,
		})

		if f.kind == .Submenu && i < len(flat) && flat[i].depth > depth {
			sub_menu := entry != nil ? sdl.CreateTraySubmenu(entry) : nil
			i = tray_populate_native_recursive(st, sub_menu, flat, i, depth + 1)
		}
	}
	return i
}

@(private = "file")
tray_sync_menu :: proc(
	st: ^Tray_State,
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
) {
	flat := tray_collect_flat(cfg, fallback_checks, fallback_submenus, context.temp_allocator)
	// Fast path: check whether structure and values are identical.
	same_structure := len(flat) == len(st.synced_items)
	if same_structure {
		for f, i in flat {
			s := st.synced_items[i]
			if f.kind != s.kind || f.depth != s.depth || f.has_parent != s.has_parent || f.parent_id != s.parent_id {
				same_structure = false
				break
			}
			if f.kind != .Separator && f.item.info.id != s.id {
				same_structure = false
				break
			}
		}
	}
	if same_structure {
		for f, i in flat {
			s := &st.synced_items[i]
			if f.kind == .Separator {
				continue
			}
			s.role = f.item.info.role
			disp := menu_display_text_temp(f.item.text)
			if disp != s.text {
				delete(s.text)
				s.text = strings.clone(disp)
				if s.entry != nil {
					cstr := strings.clone_to_cstring(disp)
					sdl.SetTrayEntryLabel(s.entry, cstr)
					delete(cstr)
				}
			}
			if f.item.enabled != s.enabled {
				s.enabled = f.item.enabled
				if s.entry != nil {
					sdl.SetTrayEntryEnabled(s.entry, f.item.enabled)
				}
			}
			if f.kind == .Checkbox {
				// Always reconcile native checkbox state (OS click may have
				// flipped it locally before App.handle ran).
				if f.checked != s.checked || (s.entry != nil && sdl.GetTrayEntryChecked(s.entry) != f.checked) {
					s.checked = f.checked
					if s.entry != nil {
						sdl.SetTrayEntryChecked(s.entry, f.checked)
					}
				}
			}
		}
		return
	}

	// Structural change: rebuild native entries and synced snapshot cleanly.
	tray_clear_native_entries(st)
	tray_clear_synced_items(st)
	if len(flat) > 0 {
		_ = tray_populate_native_recursive(st, st.native_menu, flat[:], 0, 0)
	}
}

@(private = "package")
tray_sync :: proc(
	st: ^Tray_State,
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
) {
	if st == nil {
		return
	}
	if !tray_enabled(cfg) {
		if st.active {
			vdrv := strings.clone(st.video_driver)
			headless := st.headless
			tray_destroy(st)
			st.video_driver = vdrv
			st.headless = headless
		}
		return
	}
	if !st.active {
		tray_init(st, cfg, fallback_checks, fallback_submenus, st.video_driver, st.headless)
		return
	}

	// 1. Sync icon / unread state only when key changed.
	key := tray_icon_key_for(cfg)
	if !st.has_synced_icon || key != st.synced_icon_key {
		pixels, w, h, src_kind := tray_build_icon_pixels(cfg)
		defer delete(pixels)
		st.synced_icon_key = key
		st.has_synced_icon = true
		st.icon_source = src_kind
		st.icon_width = w
		st.icon_height = h
		if st.native != nil {
			surf := tray_create_surface_from_rgba(pixels, w, h)
			defer if surf != nil { sdl.DestroySurface(surf) }
			sdl.SetTrayIcon(st.native, surf)
		}
	}

	// 2. Sync tooltip only when changed.
	if !st.has_synced_tooltip || cfg.tooltip != st.synced_tooltip {
		delete(st.synced_tooltip)
		st.synced_tooltip = strings.clone(cfg.tooltip)
		st.has_synced_tooltip = true
		if st.native != nil {
			tip_cstr: cstring = nil
			if len(cfg.tooltip) > 0 {
				tip_cstr = strings.clone_to_cstring(cfg.tooltip)
			}
			defer if tip_cstr != nil { delete(tip_cstr) }
			sdl.SetTrayTooltip(st.native, tip_cstr)
		}
	}

	// 3. Sync menu entries.
	tray_sync_menu(st, cfg, fallback_checks, fallback_submenus)
}

@(private = "package")
tray_take_pending_clicks :: proc(st: ^Tray_State, dst: []dagda.Object_Id) -> int {
	if st == nil || !st.active {
		return 0
	}
	sync.mutex_lock(&st.mu)
	n := min(st.pending_count, len(dst))
	if n > 0 {
		copy(dst[:n], st.pending_clicks[:n])
		rem := st.pending_count - n
		if rem > 0 {
			copy(st.pending_clicks[:rem], st.pending_clicks[n:st.pending_count])
		}
		st.pending_count = rem
	}
	sync.mutex_unlock(&st.mu)
	return n
}

// --- Driver Frame Helpers ---

@(private = "file")
tray_copy_display_label :: proc(buf: ^[dynamic]u8, raw: string) -> string {
	if !menu_has_ampersand(raw) {
		return raw
	}
	disp := menu_display_text_temp(raw)
	start := len(buf^)
	append(buf, ..transmute([]u8)disp)
	return string(buf^[start:])
}

// tray_sync_standalone_driver_frame builds a driver Frame containing only the
// tray menu items (for run_multi with zero open windows, or run when hidden to
// tray).
@(private = "package")
tray_sync_standalone_driver_frame :: proc(
	frame: ^dagda.Frame,
	checks_buf: ^[dynamic]dagda.Menu_Check,
	tree_buf: ^[dynamic]dagda.Menu_Tree_Entry,
	labels_buf: ^[dynamic]u8,
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
) {
	dagda.frame_destroy(frame)
	clear(checks_buf)
	clear(tree_buf)
	clear(labels_buf)
	if !tray_enabled(cfg) || len(cfg.items) == 0 {
		return
	}
	flat := tray_collect_flat(cfg, fallback_checks, fallback_submenus, context.temp_allocator)
	count := 0
	amp_bytes := 0
	for f in flat {
		if f.kind == .Separator {
			continue
		}
		count += 1
		if menu_has_ampersand(f.item.text) {
			amp_bytes += len(f.item.text)
		}
	}
	if count == 0 {
		return
	}
	elems, err := make([]dagda.Resolved_Element, count)
	if err != nil || len(elems) != count {
		delete(elems)
		return
	}
	if amp_bytes > 0 {
		if rerr := reserve(labels_buf, amp_bytes); rerr != nil {
			delete(elems)
			return
		}
	}
	n := 0
	outer: for f in flat {
		if f.kind == .Separator {
			continue
		}
		for existing in elems[:n] {
			if existing.info.id == f.item.info.id {
				continue outer
			}
		}
		is_sub := f.kind == .Submenu
		elems[n] = dagda.Resolved_Element{
			info           = f.item.info,
			kind           = f.item.enabled ? .Button : .Label,
			text           = tray_copy_display_label(labels_buf, f.item.text),
			actions        = f.item.enabled && !is_sub ? {.Activate} : {},
			window_overlay = true,
		}
		n += 1
		if f.kind == .Checkbox {
			append(checks_buf, dagda.Menu_Check{id = f.item.info.id, checked = f.checked})
		}
		if is_sub || f.has_parent {
			append(tree_buf, dagda.Menu_Tree_Entry{
				id         = f.item.info.id,
				parent     = f.parent_id,
				has_parent = f.has_parent,
				submenu    = is_sub,
			})
		}
	}
	frame^ = dagda.Frame{
		elements    = elems[:n],
		allocator   = context.allocator,
		menu_checks = checks_buf^[:],
		menu_tree   = tree_buf^[:],
	}
}

// --- Single-Window Host Helpers ---

@(private = "package")
host_tray_init :: proc(h: ^Host, video_driver: string, headless: bool) {
	if h == nil {
		return
	}
	tray_init(&h.tray, h.app.tray, h.app.menu_checks, h.app.submenus, video_driver, headless)
}

@(private = "package")
host_tray_sync :: proc(h: ^Host) {
	if active_window_session != nil {
		multi_tray_sync(active_window_session)
		return
	}
	if h == nil || (h.app.tray == nil && !h.tray.active) {
		return
	}
	tray_sync(&h.tray, h.app.tray, h.app.menu_checks, h.app.submenus)
}

@(private = "package")
host_hide_window_to_tray :: proc(h: ^Host) {
	if h == nil || h.tray.window_hidden {
		return
	}
	_ = menu_close(h)
	_ = control_popup_close(h)
	_ = palette_close(h)
	_ = text_edit_blur(&h.text_edit, h.ime_window)
	host_report_composition(h, host_active_composition(h))
	h.pointer = {}
	h.has_pressed = false
	h.has_hovered = false
	h.tray.window_hidden = true
	h.tray.visibility_changed = true
	if h.window != nil {
		_ = sdl.HideWindow(h.window)
	}
	if h.app.tray != nil && h.app.tray.on_window_visibility != nil {
		h.app.tray.on_window_visibility(h.app.user_data, false)
	}
	host_sync_driver_frame(h)
	host_tray_sync(h)
}

@(private = "package")
host_show_window_from_tray :: proc(h: ^Host) {
	if h == nil {
		return
	}
	was_hidden := h.tray.window_hidden
	h.tray.window_hidden = false
	if h.window != nil {
		_ = sdl.ShowWindow(h.window)
		_ = sdl.RaiseWindow(h.window)
	}
	if was_hidden {
		h.tray.visibility_changed = true
		if h.app.tray != nil && h.app.tray.on_window_visibility != nil {
			h.app.tray.on_window_visibility(h.app.user_data, true)
		}
		h.needs_redraw = true
	}
}

// host_handle_close_event handles SDL_EVENT_QUIT and SDL_EVENT_WINDOW_CLOSE_REQUESTED
// for single-window run, implementing opt-in close-to-tray while keeping
// existing close/quit semantics unchanged when close_to_tray is false.
@(private = "package")
host_handle_close_event :: proc(h: ^Host, ev_type: sdl.EventType, running: ^bool, exit_code: ^int) {
	if ev_type == .WINDOW_CLOSE_REQUESTED && tray_close_to_tray(h.app.tray) {
		if h.tray.window_hidden {
			return
		}
		if host_close_allowed(h) {
			host_hide_window_to_tray(h)
		} else if !host_rebuild_frame(h) {
			exit_code^ = 1
			running^ = false
		} else {
			_ = host_present(h)
		}
		return
	}
	// SDL_EVENT_QUIT (Cmd+Q / platform quit) or ordinary close without close-to-tray.
	if h.tray.window_hidden {
		running^ = false
		return
	}
	if host_close_allowed(h) {
		running^ = false
	} else if !host_rebuild_frame(h) {
		exit_code^ = 1
		running^ = false
	} else {
		_ = host_present(h)
	}
}

@(private = "package")
host_tray_drain_clicks :: proc(h: ^Host, running: ^bool, exit_code: ^int) {
	if h == nil || !h.tray.active {
		return
	}
	buf: [64]dagda.Object_Id
	n := tray_take_pending_clicks(&h.tray, buf[:])
	for i in 0 ..< n {
		if !running^ {
			break
		}
		item_id := buf[i]
		if !tray_item_enabled_command(h.app.tray, h.app.submenus, item_id) {
			host_tray_sync(h)
			continue
		}
		h.tray.visibility_changed = false
		d := Action_Dispatch{
			handler   = h.app.handle,
			user_data = h.app.user_data,
			origin    = .Local,
			host      = h,
		}
		rebuild := action_dispatch_trampoline(&d, item_id, .Activate)
		vis_changed := h.tray.visibility_changed
		h.tray.visibility_changed = false
		if h.quit_requested {
			running^ = false
			break
		}
		if h.tray.window_hidden {
			host_sync_driver_frame(h)
			host_tray_sync(h)
		} else if rebuild || vis_changed {
			if !host_rebuild_frame(h) {
				exit_code^ = 1
				running^ = false
				break
			}
			_ = host_present(h)
		} else {
			host_tray_sync(h)
		}
	}
}

// --- Multi-Window Session Tray Helpers ---

@(private = "package")
multi_tray_init :: proc(session: ^Window_Session) {
	if session == nil {
		return
	}
	tray_init(&session.tray, session.app.tray, session.app.shared_menu_checks, session.app.shared_submenus, session.video_driver, session.headless)
	if session.tray.active {
		tray_sync_standalone_driver_frame(
			&session.tray.driver_frame,
			&session.tray.driver_menu_checks,
			&session.tray.driver_menu_tree,
			&session.tray.driver_labels,
			session.app.tray,
			session.app.shared_menu_checks,
			session.app.shared_submenus,
		)
	}
}

@(private = "package")
multi_tray_sync :: proc(session: ^Window_Session) {
	if session == nil || (session.app.tray == nil && !session.tray.active) {
		return
	}
	tray_sync(&session.tray, session.app.tray, session.app.shared_menu_checks, session.app.shared_submenus)
	if session.tray.active {
		tray_sync_standalone_driver_frame(
			&session.tray.driver_frame,
			&session.tray.driver_menu_checks,
			&session.tray.driver_menu_tree,
			&session.tray.driver_labels,
			session.app.tray,
			session.app.shared_menu_checks,
			session.app.shared_submenus,
		)
	}
}

@(private = "file")
multi_tray_dispatch_action :: proc(session: ^Window_Session, id: dagda.Object_Id, origin: Action_Origin) -> bool {
	if session == nil {
		return false
	}
	if session.app.on_shared_action != nil {
		d := Action_Dispatch{
			handler   = session.app.on_shared_action,
			user_data = session.app.user_data,
			origin    = origin,
			host      = nil,
		}
		return action_dispatch_handle(&d, nil, id, .Activate)
	}
	if act, has := multi_active_slot(session); has && act.host.app.handle != nil {
		d := Action_Dispatch{
			handler   = act.host.app.handle,
			user_data = act.host.app.user_data,
			origin    = origin,
			host      = &act.host,
		}
		return action_dispatch_trampoline(&d, id, .Activate)
	}
	return false
}

@(private = "package")
multi_tray_drain_clicks :: proc(session: ^Window_Session) {
	if session == nil || !session.tray.active || !session.running {
		return
	}
	buf: [64]dagda.Object_Id
	n := tray_take_pending_clicks(&session.tray, buf[:])
	if n == 0 {
		return
	}
	multi_dispatch_enter(session)
	defer multi_dispatch_leave(session)
	for i in 0 ..< n {
		if !session.running {
			break
		}
		item_id := buf[i]
		if !tray_item_enabled_command(session.app.tray, session.app.shared_submenus, item_id) {
			multi_tray_sync(session)
			continue
		}
		rebuild := multi_tray_dispatch_action(session, item_id, .Local)
		if !session.running {
			break
		}
		if rebuild {
			for slot in session.windows {
				if slot.closing {
					continue
				}
				if !host_rebuild_frame(&slot.host) {
					session.exit_code = 1
					session.running = false
					break
				}
				slot.host.needs_redraw = true
			}
		}
		multi_tray_sync(session)
	}
}

@(private = "package")
multi_window_driver_trampoline :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action_dispatch_trampoline(user_data, id, action) {
		return true
	}
	d := (^Action_Dispatch)(user_data)
	sess := active_window_session
	if d != nil && sess != nil && action == .Activate && sess.app.on_shared_action != nil && tray_item_enabled_command(sess.app.tray, sess.app.shared_submenus, id) {
		shared := Action_Dispatch{
			handler   = sess.app.on_shared_action,
			user_data = sess.app.user_data,
			origin    = d.origin,
			host      = nil,
		}
		return action_dispatch_handle(&shared, nil, id, .Activate)
	}
	return false
}

@(private = "file")
multi_tray_driver_trampoline :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	session := (^Window_Session)(user_data)
	return multi_tray_dispatch_action(session, id, .Driver)
}

@(private = "file")
multi_tray_rebuild_cb :: proc(ctx: rawptr) -> bool {
	session := (^Window_Session)(ctx)
	if session == nil {
		return true
	}
	multi_tray_sync(session)
	for slot in session.windows {
		if slot.closing {
			continue
		}
		if !host_rebuild_frame(&slot.host) {
			return false
		}
		slot.host.needs_redraw = true
	}
	return true
}

// multi_tray_resolve_target provides a tray-only Window_Target when run_multi
// has zero open windows but an active tray, so inspect and invoke reach tray
// menu items even when all windows are closed to tray.
@(private = "package")
multi_tray_resolve_target :: proc(session: ^Window_Session) -> (driver.Window_Target, bool) {
	if session == nil || !session.tray.active {
		return {}, false
	}
	multi_tray_sync(session)
	session.routed_slot = nil
	dispatch_host = nil
	callback_host = nil
	active_dispatch_window_id = 0
	return driver.Window_Target{
		frame         = session.tray.driver_frame,
		handler       = multi_tray_driver_trampoline,
		user_data     = session,
		rebuild_ctx   = session,
		rebuild_frame = multi_tray_rebuild_cb,
	}, true
}

// --- Driver "tray" Op ---

@(private = "file")
tray_icon_source_name :: proc(kind: Tray_Icon_Source_Kind) -> string {
	switch kind {
	case .None:        return "none"
	case .Icon:        return "icon"
	case .Badge:       return "badge"
	case .Unread_Icon: return "unread_icon"
	}
	return "none"
}

@(private = "package")
format_tray_reply :: proc(
	st: ^Tray_State,
	cfg: ^Tray_Config,
	fallback_checks: []dagda.Menu_Check,
	fallback_submenus: []Submenu,
	window_vis: bool,
) -> string {
	b: strings.Builder
	strings.builder_init(&b)
	enabled := tray_enabled(cfg)
	native := st != nil && st.native != nil
	vdrv := st != nil ? st.video_driver : ""
	c2t := tray_close_to_tray(cfg)
	sh := tray_start_hidden(cfg)
	tooltip := enabled ? cfg.tooltip : ""
	unread := enabled && cfg.unread

	strings.write_string(&b, `{"ok":true,"enabled":`)
	strings.write_string(&b, enabled ? "true" : "false")
	strings.write_string(&b, `,"native":`)
	strings.write_string(&b, native ? "true" : "false")
	strings.write_string(&b, `,"video_driver":`)
	driver.write_json_string(&b, vdrv)
	strings.write_string(&b, `,"close_to_tray":`)
	strings.write_string(&b, c2t ? "true" : "false")
	strings.write_string(&b, `,"start_hidden":`)
	strings.write_string(&b, sh ? "true" : "false")
	strings.write_string(&b, `,"window_visible":`)
	strings.write_string(&b, window_vis ? "true" : "false")
	strings.write_string(&b, `,"tooltip":`)
	driver.write_json_string(&b, tooltip)
	strings.write_string(&b, `,"unread":`)
	strings.write_string(&b, unread ? "true" : "false")

	icon_src := st != nil && enabled ? st.icon_source : .None
	icon_w := st != nil && enabled ? st.icon_width : 0
	icon_h := st != nil && enabled ? st.icon_height : 0
	icon_present := icon_src != .None && icon_w > 0 && icon_h > 0
	strings.write_string(&b, `,"icon":{"present":`)
	strings.write_string(&b, icon_present ? "true" : "false")
	fmt.sbprintf(&b, `,"width":%d,"height":%d,"source":`, icon_w, icon_h)
	driver.write_json_string(&b, tray_icon_source_name(icon_src))
	strings.write_string(&b, `},"items":[`)

	if enabled && len(cfg.items) > 0 {
		flat := tray_collect_flat(cfg, fallback_checks, fallback_submenus, context.temp_allocator)
		for f, i in flat {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			if f.kind == .Separator {
				strings.write_string(&b, `{"separator":true}`)
				continue
			}
			disp := menu_display_text_temp(f.item.text)
			fmt.sbprintf(&b, `{{"id":%d,"role":`, u64(f.item.info.id))
			driver.write_json_string(&b, f.item.info.role)
			strings.write_string(&b, `,"text":`)
			driver.write_json_string(&b, disp)
			strings.write_string(&b, f.item.enabled ? `,"enabled":true,"kind":` : `,"enabled":false,"kind":`)
			switch f.kind {
			case .Separator:
				driver.write_json_string(&b, "separator")
			case .Button:
				driver.write_json_string(&b, "button")
			case .Checkbox:
				driver.write_json_string(&b, "checkbox")
				strings.write_string(&b, f.checked ? `,"checked":true` : `,"checked":false`)
			case .Submenu:
				driver.write_json_string(&b, "submenu")
				strings.write_string(&b, `,"submenu":true`)
			}
			if f.has_parent {
				fmt.sbprintf(&b, `,"menu_parent":%d`, u64(f.parent_id))
			}
			if f.item.enabled && (f.kind == .Button || f.kind == .Checkbox) {
				strings.write_string(&b, `,"actions":["activate"]`)
			} else {
				strings.write_string(&b, `,"actions":[]`)
			}
			strings.write_byte(&b, '}')
		}
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}

@(private = "package")
host_register_tray_op :: proc(srv: ^driver.Server, h: ^Host) -> driver.Host_Op_Error {
	return driver.server_register_op(srv, {
		name   = "tray",
		access = .Read,
		ctx    = h,
		handle = proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
			_ = frame
			_ = req
			host := (^Host)(ctx)
			if host == nil {
				return driver.reply_error("Host_Unavailable"), false
			}
			host_tray_sync(host)
			return format_tray_reply(&host.tray, host.app.tray, host.app.menu_checks, host.app.submenus, !host.tray.window_hidden), false
		},
	})
}

@(private = "package")
multi_register_tray_op :: proc(session: ^Window_Session) -> driver.Host_Op_Error {
	return driver.server_register_op(&session.srv, {
		name   = "tray",
		access = .Read,
		ctx    = session,
		handle = proc(ctx: rawptr, frame: dagda.Frame, req: driver.Request) -> (string, bool) {
			_ = frame
			_ = req
			s := (^Window_Session)(ctx)
			if s == nil {
				return driver.reply_error("Host_Unavailable"), false
			}
			multi_tray_sync(s)
			return format_tray_reply(&s.tray, s.app.tray, s.app.shared_menu_checks, s.app.shared_submenus, window_count(s) > 0), false
		},
	})
}
