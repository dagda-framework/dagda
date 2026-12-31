package sdlhost

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "dagda:dagda"
import "dagda:dagda/driver"
import "dagda:dagda/update"
import sdl "vendor:sdl3"

@(private="package")
FRAME_PROBE :: ODIN_OS == .Linux && #config(DAGDA_FRAME_PROBE, false)

when ODIN_TEST {
	@(private="package")
	test_present_count: u64
}

View_Proc :: #type proc(user_data: rawptr) -> dagda.View
Canvas_Proc :: #type proc(user_data: rawptr) -> dagda.Canvas

Text_Caret_Movement :: enum u8 {
	Visual,
	Logical,
}

// Action_Origin identifies whether the currently executing Action_Handler was
// triggered by local window input (pointer click, menu shortcut, or keyboard
// Enter/Space) or by an external driver invoke request. Outside a host-delivered
// Action_Handler call — including inside subsequent frame builders,
// pointer/text callbacks, or other threads — current_action_origin() returns .None.
Action_Origin :: enum {
	None,
	Local,
	Driver,
}

@(private="package", thread_local)
dispatch_action_origin: Action_Origin

// current_action_origin reports the origin of the host-delivered Action_Handler
// currently executing on this thread, or .None outside that callback (including
// during subsequent frame rebuilds).
current_action_origin :: proc() -> Action_Origin {
	return dispatch_action_origin
}

// current_viewport reports the logical size, in window points, of the host
// window whose App.view or App.canvas builder is executing on this thread:
// the exact viewport the frame being built is resolved against. It is set for
// every build, including the first frame and the rebuild after each resize or
// fullscreen change, so a builder can choose a width-dependent layout (for
// example a column count) and, for a canvas, declare canvas.size equal to it
// for a 1:1 map between canvas and window points. Outside a builder
// (handlers, other callbacks, other threads) it returns ok = false. The size
// can be zero while a window is minimized; a visible menu bar overlays the top
// menu_bar_height() points of it (32 unless App.chrome_font asks for larger
// text) rather than shrinking it.
current_viewport :: proc() -> (size: dagda.Size, ok: bool) {
	// host_rebuild_frame scopes dispatch_host and dispatch_in_builder around
	// the builder (saving and restoring both, so nested hosts unwind), and
	// h.viewport is not written while the builder runs.
	if !dispatch_in_builder || dispatch_host == nil {
		return {}, false
	}
	return dispatch_host.viewport, true
}

@(private="package")
Action_Dispatch :: struct {
	handler:   dagda.Action_Handler,
	user_data: rawptr,
	origin:    Action_Origin,
	// The host whose frame is being acted on. Mapped controls (#178),
	// dropdown and color choices need it; nil falls back to dispatch_host.
	host:      ^Host,
}

@(private="package")
action_dispatch_trampoline :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	d := (^Action_Dispatch)(user_data)
	if d == nil {
		return false
	}
	h := d.host != nil ? d.host : dispatch_host
	// A driver invoking a dropdown option chooses it through App.on_dropdown.
	if d.origin == .Driver && h != nil && action == .Activate {
		if handled, accepted := dropdown_driver_choose(h, id); handled {
			return accepted
		}
		if handled, accepted := color_picker_driver_choose(h, id); handled {
			return accepted
		}
		if handled, accepted := spell_driver_choose(h, id); handled {
			return accepted
		}
		if handled, accepted := label_sel_menu_driver_choose(h, id); handled {
			return accepted
		}
	}
	// An item of the shown popover is accepted through App.on_popover (#346).
	if h != nil && action == .Activate {
		if handled, rebuild := popover_invoke_item(h, id, d.origin); handled {
			return rebuild
		}
	}
	// A control mapped to a named action performs it (#178).
	if h != nil && action == .Activate {
		if handled, rebuild := action_control_activate(h, id, d.origin); handled {
			return rebuild
		}
	}
	return action_dispatch_handle(d, h, id, action)
}

// action_dispatch_handle calls the app's App.handle for id, with no
// action-control mapping.
@(private = "package")
action_dispatch_handle :: proc(d: ^Action_Dispatch, h: ^Host, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if d.handler == nil {
		return false
	}
	prev_host := dispatch_host
	if h != nil {
		dispatch_host = h
	}
	defer dispatch_host = prev_host
	prev := dispatch_action_origin
	dispatch_action_origin = d.origin
	defer dispatch_action_origin = prev
	scope := focus_restore_enter(true)
	rebuild := d.handler(d.user_data, id, action)
	if h != nil && h.text_cmd_needs_rebuild {
		h.text_cmd_needs_rebuild = false
		rebuild = true
	}
	if h != nil && h.tray.visibility_changed {
		h.tray.visibility_changed = false
		rebuild = true
	}
	focus_restore_leave(scope, rebuild)
	return rebuild
}

// Composition_Remap_Handler is the prototype host-thread
// handoff for an external replacement of the composing
// field's committed text. During a rebuild, after the builder
// has produced the new frame and before that field is painted
// or any queued final input is dispatched, the host calls it
// with the previous committed text (a snapshot clone valid
// only for this call), the new committed text (borrowed; do
// not retain either slice), and the session's directional
// committed byte anchor and caret. When the field supplies
// an opaque version (App.text_version_of), the
// callback also receives the source version captured with
// the snapshot and the destination version belonging to
// the new frame, and it is invoked when either the bytes
// or the version changed — different revisions can hold
// identical bytes, and text alone cannot identify a
// version. Unversioned fields pass versioned=false and
// keep the byte-change-only behavior. After a successful
// map, the snapshot text and version advance together, so
// a repeated rebuild at the destination version invokes
// nothing. The app returns one decision through its own
// document operation:
//
//   .Mapped    map anchor and caret directionally; both are
//              validated as grapheme boundaries in the new
//              text, and the live preedit is kept.
//   .Cancel_At cancel the composition and collapse the
//              selection to caret, a single grapheme
//              boundary in the new text chosen by the app
//              (for example the deletion site). The next
//              input then inserts there instead of
//              replacing whatever the stale endpoints would
//              have spanned in the new text.
//   .Cancel    cancel and collapse the selection to the
//              clamped selection start: the start of the
//              old selection (the smaller of anchor and
//              caret), clamped to a grapheme boundary in
//              the new text. This is the zero-value
//              decision, so returning {} safely cancels
//              this way. Every cancellation fallback — no
//              mapper, an invalid mapped or Cancel_At
//              endpoint, and a failed snapshot advance —
//              collapses the same way, never by clamping
//              the two old endpoints independently.
//
// An invalid decision is treated as .Cancel. On a
// successful map the live preedit and its rune-relative
// cursor are kept.
//
// SDL limitation: cancellation cannot recall text input
// that is already on its way. After either cancellation,
// the next bare text event inserts at the collapsed caret
// and may be either a trailing IME final for the cancelled
// composition or the person's fresh typing — SDL delivers
// both as identical text-input events, and the host does
// not distinguish them (no timing heuristic, no discarded
// event). Apps that cannot accept that ambiguity can hold
// an external replacement in their own model until the
// composition ends instead of cancelling into it.
Composition_Remap_Kind :: enum {
	Cancel,
	Mapped,
	Cancel_At,
}

Composition_Remap_Decision :: struct {
	kind:   Composition_Remap_Kind,
	anchor: int, // mapped anchor for .Mapped
	caret:  int, // mapped caret for .Mapped; collapsed caret for .Cancel_At
}

Composition_Remap_Handler :: #type proc(user_data: rawptr, field_id: dagda.Object_Id, old_text: string, new_text: string, anchor: int, caret: int, source_version: u64, destination_version: u64, versioned: bool) -> Composition_Remap_Decision

// Navigation keys available to an application after host input handling.
// Existing values keep their ordinals; new keys are appended.
Key :: enum { Left, Right, Escape, Space, PageUp, PageDown, Home, End, Up, Down, Delete, Enter }
Key_Mod :: enum { Shift, Ctrl, Alt, GUI }
Key_Mods :: bit_set[Key_Mod]

// Zoom_Source names the input gesture that triggered App.on_zoom.
Zoom_Source :: enum {
	Wheel, // Ctrl+wheel (or Cmd+wheel on macOS)
	Pinch, // SDL trackpad / touch pinch-update gesture
}

// Zoom_Event reports a user zoom gesture on the host thread.
Zoom_Event :: struct {
	source: Zoom_Source,
	scale:  f32,         // multiplicative scale factor (> 1 zooms in, < 1 zooms out)
	delta:  f32,         // signed wheel delta for .Wheel (positive zooms in); 0 for .Pinch
	point:  dagda.Point, // anchor point in logical window coordinates
}

Zoom_Handler :: #type proc(user_data: rawptr, ev: Zoom_Event) -> bool

// Wheel_Event reports an unconsumed mouse-wheel or trackpad scroll event over
// a canvas on the host thread (#283).
//
// - dx, dy: fractional deltas with SDL_MOUSEWHEEL_FLIPPED already normalised
//   (+dx scrolls right, +dy scrolls up). When Shift is held and native dx == 0
//   with dy != 0, Shift+wheel is mapped once to horizontal scrolling
//   (dx = -dy, dy = 0); native horizontal deltas (dx != 0) are preserved
//   untouched so Shift is never applied twice.
// - point: pointer position in canvas coordinates (using the active zoom
//   transform when Canvas_Zoom is active, or base canvas transform otherwise;
//   logical window coordinates for flow views).
// - window_point: pointer position in logical window coordinates.
// - modifiers: Key_Mods in effect for the event, read in event order from the
//   host's tracked modifiers (or scoped modifiers on injected driver events),
//   never SDL_GetModState().
Wheel_Event :: struct {
	dx:           f32,
	dy:           f32,
	point:        dagda.Point,
	window_point: dagda.Point,
	modifiers:    Key_Mods,
}

Wheel_Handler :: #type proc(user_data: rawptr, ev: Wheel_Event) -> bool

// An optional color for a Frame or Handle identified by its stable document ID.
Decoration_Color_Role :: enum { Default, Selection, Muted }
Decoration_Color :: struct {
	id: dagda.Object_Id,
	role: Decoration_Color_Role,
}

// App describes a native Dagda application hosted in an SDL3 window.
// Supply either view (flow layout) or canvas (fixed-aspect canvas layout).
App :: struct {
	title:      string,
	width:      i32,
	height:     i32,
	user_data:  rawptr,
	view:       View_Proc,
	canvas:     Canvas_Proc,
	handle:     dagda.Action_Handler,
	on_pointer:    Pointer_Handler,
	// Optional callback invoked on the host thread when the desktop's system
	// appearance (color scheme, accent, text scale, contrast, or reduced motion)
	// changes. The host rebuilds the frame once after calling it.
	on_appearance: Appearance_Change_Handler,
	// Optional advertised-edit source for the --socket endpoint.
	// When its handler is set, edits / preview / commit requests
	// dispatch through it; when omitted, the endpoint keeps its
	// existing inspect / invoke behavior only. The app owns its
	// revisions, mutation policy, and undo history.
	//
	// Slice-borrowing contract (also for editable_text_targets):
	// run takes App by value and copies the slice descriptors
	// (base address and length) supplied at startup, while
	// borrowing the backing arrays themselves — the caller
	// keeps each backing array valid until run returns, and
	// referenced strings must remain valid while used,
	// including the strings the declarations in edits.edits
	// reference. Refresh existing entries in the
	// host-thread view or canvas builder before returning the
	// matching elements; the host thread is the only writer of
	// the arrays. Reassigning or reslicing the caller's own copy
	// after startup does not update the host's descriptor, and
	// only slots within the supplied length are ever visible.
	// Object ID 0 is a valid ID in both lists. Workers publish
	// synchronized model state and request a rebuild; that
	// request is asynchronous, and after a successful rebuild
	// focus reconciliation plus later input and driver dispatch
	// see the refreshed entries. When a target's identity, edit
	// eligibility, and committed text stay the same across a
	// rebuild, its focused text session (caret, selection, and
	// any active preedit) is preserved.
	edits: driver.Edit_Source,
	// Optional primary+Z undo hook, called on the host thread. It
	// returns true when the app actually undid something.
	on_undo:               proc(user_data: rawptr) -> bool,
	text_edit:             Editable_Text_Config,
	// Optional list of editable element IDs when multiple distinct single-line
	// elements share text_edit; when empty, text_edit.target_id is used.
	// Borrowed as described on edits above: pass the slice once,
	// keep its backing array valid until run returns, and refresh
	// entries only from the host-thread builder. Discovery of an
	// element by role (inspect) is separate from discovery of
	// its advertised edits (the edits operation, which also
	// requires the app to recognize the ID in revision_of).
	editable_text_targets: []dagda.Object_Id,
	// Optional list of editable element IDs that opt into hard-line-break
	// multiline editing. Listing an ID here alone does not enable editing:
	// the ID must also be eligible through text_edit.enabled and either
	// editable_text_targets or the single-target fallback text_edit.target_id.
	// An empty slice keeps single-line behavior for all editable fields.
	// Borrowed under the same slice-borrowing contract as edits and
	// editable_text_targets: pass the slice once, keep its backing array valid
	// until run returns, and refresh entries only from the host-thread builder.
	// Object ID 0 is a valid ID.
	multiline_text_targets: []dagda.Object_Id,
	// Optional list of multiline editable element IDs that opt into Tab and
	// Shift+Tab editing instead of keyboard focus traversal. Listing an ID here
	// alone does not enable editing or multiline mode: the ID must also be an
	// eligible multiline target (text_edit.enabled, editable_text_targets or
	// text_edit.target_id, and multiline_text_targets). Single-line fields and
	// unlisted fields keep default Tab/Shift+Tab focus traversal. Active IME
	// composition retains precedence over Tab/Shift+Tab.
	// Borrowed under the same slice-borrowing contract as edits,
	// editable_text_targets, and multiline_text_targets: pass the slice once,
	// keep its backing array valid until run returns, and refresh entries only
	// from the host-thread builder. Object ID 0 is a valid ID.
	tab_text_targets: []dagda.Object_Id,
	// Optional pre-commit hook invoked on the host thread before on_commit for
	// user-driven text edits. Receives the edit's field ID, source (Typing,
	// IME_Commit, Return, Tab, Shift_Tab, Paste, Cut, Backspace, Delete),
	// replaced byte range, directional selection, inserted text, and proposed
	// replacement text/caret, and returns whether to accept, refuse, or replace
	// the edit with new text and a new caret or directional selection.
	on_text_before_commit: Text_Before_Commit_Handler,
	// Called on the host thread with the visual field ID (which may be zero).
	// true marks the first active preedit. Updates keep the same start. false
	// closes it on cancellation, focus loss, field removal, or shutdown.
	// On commit, the callback runs after on_commit returns and only if the
	// composition has ended. A rejected edit can keep composing and retry.
	on_composition: proc(user_data: rawptr, field_id: dagda.Object_Id, composing: bool),
	// Optional composition anchor mapper (prototype). Apps
	// without a mapper get the safe default: when a rebuild
	// replaces the composing field's committed text, the
	// composition is cancelled before the new field is
	// painted and the selection collapses to the clamped
	// selection start (the plain .Cancel caret), rather than
	// letting stale byte offsets be reinterpreted against
	// the new text. A host's own
	// accepted commit never reaches this handler: accepting
	// final input ends the composition first, so only a
	// still-composing rebuild can be an external replacement.
	on_composition_remap: Composition_Remap_Handler,
	// Optional opaque version source for editable fields,
	// used only with on_composition_remap. The host captures
	// the version belonging to the snapshotted text when a
	// composition starts, reads the version belonging to
	// each rebuilt frame, and invokes the mapper when either
	// changed. Returning ok=false for a field leaves it
	// unversioned (byte changes only); version zero is valid
	// when ok is true.
	text_version_of: Text_Version_Handler,
	// Optional out-storage for this window's rebuild handle.
	// The host fills it before on_ready and before the event
	// loop; copy the value to a worker if needed. It stops
	// waking anything once this window closes.
	rebuild_handle: ^Rebuild_Handle,
	// Optional callback invoked on the host thread once the
	// window is live and its rebuild handle is available.
	on_ready: proc(user_data: rawptr, handle: Rebuild_Handle),
	// Optional callback invoked on the host thread after each
	// successful presentation of a frame.
	on_present: proc(user_data: rawptr),
	// Optional top-level menu bar menus and per-element context menus.
	// Borrowed under the same slice-borrowing contract as edits and
	// editable_text_targets: pass the slices once, keep their backing arrays
	// (and each menu's items array and label/role strings) valid until run
	// returns, and refresh existing slots only from the host-thread builder.
	// During a host-thread rebuild, the app may update Context_Menu.target_id
	// and each Menu_Item's info.id, text, and enabled state in place inside
	// those backing arrays. Open context popups reconcile by stable target ID
	// (closing if the target row or its Context_Menu binding disappears), and
	// the highlighted command reconciles by stable item ID (following moves
	// and clearing if removed, replaced at the same index, or disabled).
	//
	// Menu bar titles receive host-generated synthetic Object_Ids scoped to
	// the current driver frame so they never collide with app element or item
	// IDs. Drivers should rediscover titles by role "menu.title" and text
	// after rebuilds, and use app-owned item IDs to invoke commands.
	// Menu items are discoverable via driver inspect whether their popup is
	// open or closed, are not Tab stops, and activate through App.handle with
	// .Local or .Driver origin.
	menus:          []Menu,
	context_menus:  []Context_Menu,
	// Optional: the element whose Context_Menu Shift+F10 and the Menu key
	// open when keyboard focus has no context menu of its own (#265), such
	// as the object a canvas editor has selected while focus is on the
	// canvas. The host calls it on the host thread, only for a non-repeat
	// Shift+F10 or Menu key-down with every popup closed, no IME composition
	// and no file dialog pending. focused_id and has_focus give the element
	// that has keyboard focus (the focused editable field, else the focused
	// control); current_focus_path() works here too.
	//
	// Return ok = false to opt out: the key then does what it did without
	// this callback. Return a target_id to open the Context_Menu bound to
	// it, positioned at the target's top-left corner, with its first enabled
	// item highlighted and the same keyboard navigation, submenus and
	// driver inspect as a right-click. Nothing opens, and the key is not
	// consumed, when the target has no Context_Menu, is not in the current
	// frame, or lies outside an active modal scope. Opening never moves
	// keyboard focus or touches the focused text session or the app's
	// selection; Escape closes the menu and leaves both as they were. If the
	// target or its binding disappears on a rebuild, the menu closes, as for
	// a right-click menu.
	//
	// A focused editable field or control with its own Context_Menu keeps
	// opening that menu, and a misspelled word under the caret keeps opening
	// the spelling menu; the callback is not asked then. Drivers reach the
	// same resolution by sending the keys through the input op
	// ({"op":"input","kind":"key","key":"shift+f10"} or "menu").
	context_menu_target: proc(user_data: rawptr, focused_id: dagda.Object_Id, has_focus: bool) -> (target_id: dagda.Object_Id, ok: bool),
	// Optional (#276): editable fields with their own Context_Menu that act
	// as document fields although they are not spell-checked (spell_check
	// targets always are). A secondary click on a document field without
	// text focus gives it text focus with the caret at the click before its
	// menu opens, and no secondary click opens a document field's menu
	// during an IME composition. Any other editable field with a
	// Context_Menu keeps the slide-row behaviour: its menu opens and focus,
	// caret and any composition stay where they were. A focused field always
	// moves its caret to the click unless the click is in the selection.
	context_menu_focus_targets: []dagda.Object_Id,
	// Optional borrowed table of checked states for menu bar and context
	// menu items (see dagda.Menu_Check). A checked item shows a check mark in
	// a leading column; driver inspect reports "checked":true|false for every
	// item with a bound entry. Items omitted from this table (or entries with
	// checked = nil) keep their existing appearance, inspect output, and
	// behavior, and a popup with no bound item keeps its existing layout.
	// Refresh entries in the host-thread builder; the mark follows on the
	// next rebuild.
	menu_checks:    []dagda.Menu_Check,
	// Optional borrowed table of submenus (see Submenu in submenu.odin). An
	// item whose ID has a bound entry opens that list beside its row instead
	// of running a command: on hover, a click, Right, or Enter. Left closes
	// the deepest submenu; Escape, or choosing a command at any depth, closes
	// the whole chain. Submenu items take shortcuts, checks, and enabled
	// state like any other item and may bind submenus of their own, up to
	// MENU_MAX_DEPTH levels. Driver inspect lists every reachable item, open
	// or not, with "submenu":true on items that open one and "menu_parent"
	// on items inside one; menus without submenus inspect exactly as before.
	// Open submenus follow their parent items by ID across rebuilds and close
	// when a parent disappears, is disabled, or loses its entry. Refresh
	// entries in the host-thread builder.
	submenus:       []Submenu,
	// Optional size and family of the text the host draws itself: the menu
	// bar, menus, context menus, submenus, tooltips, the command palette and
	// dropdown and spelling lists (#307, see Chrome_Font in chrome_font.odin).
	// Set size to your control text size so menus match your toolbar; the
	// host scales it by System_Appearance.text_scale. The zero value keeps
	// the original 15-point chrome exactly.
	chrome_font:    Chrome_Font,
	// Load the desktop's interface font (System_Appearance.ui_font_family,
	// #307) as the face for all text, menus included, that names no family,
	// and switch to the new one when the desktop changes it. Off by default:
	// the host loads the face it always has (fontconfig sans-serif on Linux,
	// GNOME's font-name on GNOME) and only reports the desktop font.
	follow_desktop_font: bool,
	// Where the interface font (text that names no family, host chrome
	// included) comes from. .Bundled (the default) is Inter, compiled into
	// the app, on live and headless runs alike; .System is the platform's
	// interface font on live runs (DEFAULT_FONT_PATHS headless), as before
	// v0.27. DAGDA_UI_FONT=system|bundled overrides it, follow_desktop_font
	// implies .System, and DAGDA_FONT wins over all of them. Document and
	// user-content fonts (font_families, Text_Style.font_family) and the
	// fallbacks for scripts and emoji are the same either way. A build with
	// -define:DAGDA_BUNDLED_FONT=false has no Inter and behaves as .System.
	ui_font: Ui_Font_Source,
	// Optional app-owned flag that hides the menu bar, for example while a
	// presentation takes the whole window. Borrowed like the slices above: the
	// pointed-to bool stays valid until run returns and is written only from
	// the host-thread builder (or another host-thread callback that requests a
	// rebuild). nil, or false, shows the bar whenever menus is non-empty.
	//
	// While hidden: the bar is not painted or hit-tested (the host never
	// reserves layout space for it, so the app decides whether its own layout
	// uses those 32 points); F10 and Alt+<letter> do not open menus and are
	// not consumed by the menu bar; a menu-bar popup that was open closes
	// on the rebuild that hides the bar, without moving keyboard focus or
	// ending the focused text session; and menu.title entries are absent from
	// driver inspect. Menu items stay discoverable with zero bounds and stay
	// invokable by drivers, App.menu_shortcuts keep working, and context menus
	// are unaffected.
	menus_hidden:   ^bool,
	// Optional opt-in standard keyboard shortcuts (Print, Save, Find, New,
	// Open, Save As, Bold, Italic, Underline) bound to
	// app-owned menu-bar item IDs in menus. Borrowed under the same
	// slice-borrowing and host-thread refresh rules as menus and context_menus:
	// pass the slice once, keep its backing array valid until run returns, and
	// refresh existing slots only from the host-thread builder. Object ID 0 is
	// valid; setting shortcut = .None leaves a slot unbound.
	//
	// Bindings are strictly scoped to this window and resolved against its
	// current App.menus: moving an item preserves its binding, removing an item
	// removes its shortcut, and replacing an item at the same index never
	// transfers the shortcut to another ID. If two different menu-bar items in
	// the current frame claim the same shortcut chord, neither item activates
	// on that chord and neither row displays the shortcut label.
	//
	// Shortcuts use the host's primary-modifier rule (Ctrl on Windows/Linux,
	// Command/GUI on macOS) with P, S, F, N, O, B, I, or U, or Shift+S for
	// Save As, on
	// initial non-repeat key-down. They ignore key-up, repeat, Alt and the
	// non-primary modifier, and Shift on any key but S; primary+S is only
	// Save and primary+Shift+S only Save As, so both can be bound. Open
	// popups and active IME compositions retain precedence; an ordinary focused
	// text field allows these shortcuts through while preserving focus,
	// selection, and caret. An enabled item dispatches through App.handle with
	// current_action_origin() == .Local and requests one rebuild when handle
	// returns true; a disabled item receives zero callbacks while still showing
	// its platform shortcut at the trailing edge of its open menu row (without
	// altering item.text or driver-visible identity).
	//
	// .Undo is display-only: it labels an item (and any tooltip whose command
	// is that item) with the built-in undo chord, Ctrl+Z or Command+Z, but the
	// chord never activates the item. Primary+Z keeps its existing route, the
	// focused text field first and then on_undo, so one press undoes once.
	menu_shortcuts: []Menu_Shortcut,
	// Named actions and keymaps (#178, docs/keymaps.md). actions declares the
	// app's commands; keys bound to them in keymap (JSON, borrowed; parsed
	// once, on the first rebuild) or in the user file at
	// user_keymap_path (reloaded when it changes) call on_action. A binding
	// with a "context" applies while an element or focus scope named in
	// key_contexts is on the focused path, innermost first. action_controls
	// makes a menu item or element perform an action: activating it calls
	// on_action instead of handle, and its menu row or tooltip shows the
	// action's active binding. on_keymap_status reports each load; a failed
	// load keeps the previous bindings. A binding never takes a key from an
	// open menu or popup, an IME composition, a focused text field's editing
	// keys, Tab, toolbar arrows, undo/redo/paste or a focused button; it wins
	// over on_key.
	actions:          []dagda.Named_Action,
	on_action:        Action_Handler,
	action_controls:  []Action_Control,
	key_contexts:     []Key_Context,
	keymap:           string,
	user_keymap_path: string,
	on_keymap_status: proc(user_data: rawptr, status: Keymap_Status),
	// The command palette and shortcut sheet (#246, docs/command-palette.md):
	// dagda.show_palette and dagda.show_keymap, bound by default to
	// Primary+Shift+P and Primary+/, open host-owned searchable lists of
	// these actions. Off by default.
	command_palette:  Command_Palette,
	// Called on the host thread for an unconsumed navigation or edit key-down
	// (Left, Right, Escape, Space, PageUp, PageDown, Home, End, Up, Down,
	// Delete), after pointer, menu, text/IME, traversal, history shortcuts and
	// button handling. In particular a focused button's Space-down (arming)
	// and a focused editable field's Space, Home, End, four arrows (single-line
	// or multiline) and Delete never reach this callback, nor its word and
	// text start/end chords (Ctrl+Left/Right/Home/End on Linux and Windows;
	// Option+Left/Right and Command+Home/End/Up/Down on macOS). A field inside
	// the open modal passes on unmodified Escape, and Enter in a single-line
	// field, as a focused button does (#519). Mods and repeat describe this
	// event. Return true to rebuild once for this event.
	on_key: proc(user_data: rawptr, key: Key, mods: Key_Mods, repeat: bool) -> bool,
	// Redo on the host thread outside a focused editable field. Primary+Shift+Z
	// on all hosts, also Ctrl+Y on Windows. Return true to request a rebuild.
	on_redo: proc(user_data: rawptr) -> bool,
	// A focused editable field routes redo here exclusively, including when
	// the hook is nil or declines. Active composition retains key precedence.
	on_text_redo: proc(user_data: rawptr, id: dagda.Object_Id) -> bool,
	// Optional close guard, called on the host thread when the person asks
	// to close the window: its close button, or a platform quit such as
	// Command+Q (SDL_EVENT_QUIT). Return true to close now. Return false to
	// keep the window open, for example to ask about unsaved changes; the
	// host then rebuilds once so the builder can show that prompt, and the
	// window stays live with focus, the text session and any composition
	// untouched. Finish a deferred close with request_close(handle), from
	// any thread; that closes without calling this hook again.
	//
	// With this hook set, the host holds SDL_QUIT_ON_LAST_WINDOW_CLOSE at "0"
	// for its run, so one click on the close button asks once instead of
	// arriving again as SDL_EVENT_QUIT. Whatever value the caller had (unset,
	// set in code, or from the environment) is the value after run returns,
	// at the same effective priority, including after a failed startup. The
	// guarantee is about the effective value, not its source: when a code
	// OVERRIDE and an environment value are equal, only the environment value
	// remains afterwards, which shows if that environment value changes. If
	// the host cannot save that value first, run fails to start (returns 1)
	// without changing it. A termination signal, the control
	// channel's quit line, and a failed rebuild still end the run without
	// asking. nil keeps today's behavior: every close request closes.
	on_close_request: proc(user_data: rawptr) -> bool,
	// Optional observer invoked on the host thread when the window's actual
	// borderless desktop fullscreen state changes (for example after
	// request_fullscreen completes or when the desktop compositor toggles
	// fullscreen externally). It is never invoked merely because
	// request_fullscreen was called, and it does not fire if SDL or the
	// compositor declines the transition. Return true to request one frame
	// rebuild for the observed state.
	on_fullscreen: proc(user_data: rawptr, fullscreen: bool) -> bool,
	// Optional target display when opening the window (#297). 0 keeps default
	// platform placement. Observe the actual display with current_window_display
	// or window_display.
	display: Display_Id,
	// Optional observer invoked on the host thread when displays are added,
	// removed, moved, or rescaled, or when this window moves to another display
	// (#297). Return true to request one frame rebuild.
	on_display_changed: proc(user_data: rawptr, ev: Display_Event) -> bool,
	// Borrowed for the run like editable_text_targets. Only decorations consult
	// this table. Omitted IDs use the host's default outline/handle color.
	decoration_colors: []Decoration_Color,
	// Canvas zones are borrowed for the run and may be refreshed in the builder.
	edge_zones: []Edge_Zone,
	// Passive motion is coalesced per host event batch. Leave reports no target.
	on_hover: proc(user_data: rawptr, ev: Hover_Event),
	// Choose a cursor for a hover or the start of a gesture. Auto uses Text
	// over editable interiors and Default elsewhere. Held for the gesture.
	// Return Hidden to hide the system cursor. request_rebuild rechecks this
	// callback under a stationary pointer without synthesizing motion.
	// Leaving fullscreen restores a hidden cursor. A windowed app can hide
	// it again after requesting a visible shape, or on the next fullscreen entry.
	pointer_shape: proc(user_data: rawptr, ev: Hover_Event) -> Pointer_Shape,
	// Optional window-wide colors for single-line and multiline fields.
	editing_colors: Editing_Colors,
	// Optional per-ID styles for read-only Label elements (box or text only,
	// text color, font size in logical points, horizontal and vertical
	// alignment); see dagda.Label_Style for the defaults each omitted field
	// keeps. Borrowed for the run like decoration_colors: keep the backing
	// array valid until run returns and refresh entries only from the
	// host-thread builder. IDs that are not read-only labels in the current
	// frame, including editable fields, are ignored. The resolved styles are
	// attached to each rebuilt frame (Frame.label_styles), and driver inspect
	// reports them as "style" on the elements that use them.
	label_styles: []dagda.Label_Style_Entry,
	// Optional opt-in per-ID declaration sites (#168); see
	// dagda.Source_Location. Borrowed for the run like label_styles: keep the
	// backing array valid until run returns and refresh entries only from the
	// host-thread builder (dagda.declare_element / declare_canvas_element
	// fill them on each rebuild). Attached to each rebuilt frame as
	// Frame.source_locations; driver inspect reports them as
	// "source":{"file","line","column"} on matching elements. Leave empty in
	// release builds: inspect then omits "source" entirely.
	source_locations: dagda.Source_Locations_Table,
	// Optional opt-in called on the host thread on a left mouse press in the
	// editable-text blur path (a non-editable target or empty space) while an
	// editable field is focused. Receives the hit result (canvas coordinates, or
	// logical window coordinates for flow layout, plus has_target and target_id).
	// Return true to suppress blurring the focused text field while still routing
	// the press and release normally (including local button activation),
	// preserving live caret, directional selection, and any active IME preedit
	// without blurring and restoring. Return false (or leave nil) for the default
	// blur behavior. Pressing another editable field follows existing field-switch
	// and IME rules; open menus and captured pointer gestures keep precedence.
	keep_text_focus_on_press: proc(user_data: rawptr, hit: Hover_Event) -> bool,
	// Optional opt-in (#259) called on the host thread on a left mouse press
	// with at least one modifier held (Key_Mods: Shift, Ctrl, Alt,
	// GUI) inside the interior of an editable canvas label, before the host's
	// default text handling. Return true to claim the press: the host then
	// blurs any focused field (cancelling an active IME composition, as any
	// blur does), places no caret, starts no text selection, and delivers the
	// gesture to App.on_pointer as an ordinary Interior Press, Move and
	// Release carrying the same modifiers. Return false (or leave nil) for the
	// default: Shift extends the field's selection and other modifiers place
	// the caret as a plain press does. Plain presses, edge-zone presses
	// (borders and handles, which already reach App.on_pointer), presses
	// outside editable labels, open menus and popups, modal traps and captured
	// gestures never consult it. Every Pointer_Event reports its press's
	// modifiers whether or not this is set.
	claim_modified_press: proc(user_data: rawptr, hit: Hover_Event, modifiers: Key_Mods) -> bool,
	// Left and Right in an editable field move the caret by one grapheme
	// cluster. .Visual (the default, as on macOS and Windows) moves it
	// visually left or right, crossing direction runs in bidirectional text;
	// .Logical moves it backward or forward in the text. Both are identical
	// in single-direction text. Styled (rich) fields always move logically.
	text_caret_movement: Text_Caret_Movement,
	// Borrowed drawing tables. Refresh their entries in the host-thread builder.
	graphics:   []Graphic,
	paths:      []Element_Path,
	gradients:  []dagda.Element_Gradient,
	text_paths: []Text_Path_Entry,
	images:     []Image_Source,
	// Optional borrowed table of persistent off/on/mixed states for existing
	// .Button elements (see dagda.Toggle_Button). Ordinary buttons omitted from
	// this table (or entries with state = nil) keep their existing appearance,
	// inspect output, and behavior. Refresh entries in the host-thread builder.
	toggle_buttons: []dagda.Toggle_Button,
	// Optional borrowed pointer to region-scoped canvas zoom and pan state
	// (scale, pan, region, and optional chrome_ids that stay unzoomed and
	// unclipped). Pass once, keep its backing storage valid until run returns,
	// and update only on the host thread (builder or callbacks). Leave nil or
	// scale <= 0 to disable zoom and keep the default whole-canvas fit.
	canvas_zoom: ^dagda.Canvas_Zoom,
	// Optional callback invoked on the host thread for Ctrl+wheel (or
	// Cmd+wheel on macOS) and SDL pinch-update gestures when no menu popup is
	// open. Return true to request a frame rebuild.
	on_zoom: Zoom_Handler,
	// Optional callback invoked on the host thread for unconsumed mouse-wheel
	// and trackpad scroll events over the canvas (#283). Precedence:
	// inspector/palette/menus/popups -> scroll containers -> on_zoom (Ctrl/Cmd)
	// -> focused editable text field under pointer -> on_wheel.
	// Return true to mark handled and request a frame rebuild; false leaves it
	// unhandled.
	on_wheel: Wheel_Handler,
	// Optional borrowed table of per-element clockwise rotation angles (in
	// degrees, about the element's centre) for Rectangle, Ellipse, Line,
	// Image, and Label elements. Same slice-borrowing and host-thread refresh
	// contract as label_styles, toggle_buttons, styled_texts, and tooltips
	// (Object_Id 0 is valid; first entry wins for duplicate IDs; non-finite
	// or 0 angles are omitted).
	//
	// Rotated text editing limitation: when a rotated editable field is
	// focused for live text editing, caret placement, selection highlights,
	// and IME candidate geometry operate in axis-aligned bounds. Apps should
	// temporarily un-rotate the focused field (set its angle to 0 while
	// focused, e.g. via App.on_text_selection) and restore its angle on blur.
	rotations: []dagda.Element_Rotation,
	// Optional borrowed table of tooltips for existing elements, typically
	// toolbar controls (see dagda.Tooltip and tooltip.odin). Shown on pointer
	// hover and on keyboard focus after a short delay; never takes focus or
	// intercepts input. A command ID shows that command's active
	// App.menu_shortcuts chord. Entries are readable through driver inspect and
	// dagda.accessible_name whether or not the tooltip is shown. Refresh
	// entries in the host-thread builder.
	tooltips: []dagda.Tooltip,
	// Optional borrowed table of focus scopes (#179, docs/focus-scopes.md):
	// Group, Toolbar (one Tab stop, arrow keys inside) and Modal (traps focus,
	// returns it to the opener on close) scopes over element IDs and child
	// scopes. A scope is live while it contains an element in the frame, so a
	// dialog's Modal scope is open exactly while its elements are. Same
	// borrowing and host-thread refresh contract as tooltips. A table with a
	// cycle or nesting deeper than dagda.FOCUS_SCOPE_DEPTH_MAX is rejected
	// for the frame (no scopes; see Frame.focus_scope_error).
	focus_scopes: []dagda.Focus_Scope,
	// Optional borrowed explicit tab order (dagda.Tab_Index): positive
	// indices first, ascending; then unlisted elements in declaration order;
	// negative indices leave Tab order.
	tab_order: []dagda.Tab_Index,
	// Optional observer of focus moves between elements and scopes (see
	// Focus_Change_Handler). Return true to rebuild the frame.
	on_focus_change: Focus_Change_Handler,
	// Optional observer of the focused editable field's selection (see
	// Text_Selection). Called on the host thread after the event, driver
	// command, or rebuild that changed it (for pipelined driver commands,
	// before the next one is dispatched), including caret-only and
	// selection-only changes that commit no text, and once with
	// active = false when the field loses text focus or leaves the frame.
	// Never called twice in a row with the same value. Return true to
	// rebuild the frame, for example to repaint a toolbar.
	on_text_selection: proc(user_data: rawptr, selection: Text_Selection) -> bool,
	// Optional borrowed table of inline character styles and per-paragraph
	// alignments for Label elements (editable or read-only; see
	// dagda.Styled_Text_Entry). Keep backing arrays for styled_texts, spans,
	// and paragraph_aligns valid until run returns and refresh them only from
	// the host-thread builder. Invalid or mid-grapheme spans are ignored.
	styled_texts: []dagda.Styled_Text_Entry,
	// Optional borrowed table of per-paragraph indents for Label elements
	// (editable or read-only; see dagda.Paragraph_Indent). Borrowed like
	// styled_texts: keep the backing array valid until run returns and
	// refresh it only from the host-thread builder. An element with only
	// indents (no styled_texts entry) still gets the styled layout.
	paragraph_indents: []dagda.Paragraph_Indent,
	// Optional borrowed table of per-paragraph tab stops for Label
	// elements (see dagda.Paragraph_Tabs). Borrowed like
	// paragraph_indents; an element with only tab stops still gets the
	// styled layout.
	paragraph_tab_stops: []dagda.Paragraph_Tabs,
	// Optional borrowed table of per-field insertion style overrides for
	// transient IME preedit at a collapsed caret (see Typing_Style_Entry).
	// Preserves dagda.Styled_Text_Entry's 3-field layout; ignored over a
	// non-empty selection. Refresh entries in the host-thread builder.
	typing_styles: []Typing_Style_Entry,
	// Optional borrowed list of Label element IDs whose text soft-wraps:
	// each paragraph breaks into visual lines no wider than the element's
	// text area, at UAX #14 line-break opportunities and never inside a
	// grapheme cluster or ligature, with bidirectional levels still resolved
	// over the whole paragraph. The text, its offsets and its paragraphs are
	// unchanged; painting, caret placement, selection, hit testing and
	// Up/Down movement use the visual lines. A listed element uses the styled
	// text layout even without spans. Elements not listed (the default) keep
	// one line per paragraph and scroll horizontally. Keep the backing array
	// valid until run returns.
	wrap_text_targets: []dagda.Object_Id,
	// Optional spell checking of editable fields (#158, docs/spelling.md):
	// the fields to check, the language, the bundled fallback word list and
	// the app's own words. Borrowed for the run like editable_text_targets.
	spell_check: Spell_Check,
	// Optional borrowed table of font families the app supplies by file
	// (see Font_Family, #219), for example fonts it bundles. A run's
	// dagda.Text_Style.font_family and a Text_Family_Entry name them; a
	// registered family wins over an installed one of the same name. Files
	// are opened the first time a run uses the family. Keep the backing array
	// and its strings valid until run returns.
	font_families: []Font_Family,
	// Optional borrowed table of default font families for Label elements
	// (editable or read-only; see Text_Family_Entry, #219). Runs without
	// their own font_family use it; a listed element uses the styled text
	// layout even without spans. Refresh entries in the host-thread builder.
	text_families: []Text_Family_Entry,
	// Borrowed for the run. Refresh entries in the host-thread canvas/view
	// builder. The first entry with a matching editable ID and at least one
	// color overrides the window-wide text/background for that field.
	field_editing_colors: []Field_Editing_Colors,
	// Optional callback invoked on the host thread when one or more files are
	// dropped onto the window. Paths are borrowed only for the callback.
	// Return true to request one frame rebuild.
	on_file_drop: proc(user_data: rawptr, ev: File_Drop_Event) -> bool,
	// Optional drag-over hover feedback (Enter, Move, Leave) while an external
	// drop gesture moves over the window. Return true to request one rebuild.
	on_drop_hover: proc(user_data: rawptr, ev: Drop_Hover_Event) -> bool,
	// Optional borrowed table of dropdowns (combo boxes) bound to existing
	// controls (see dagda.Dropdown and docs/dropdowns.md): a .List dropdown on
	// a .Button, or an .Editable dropdown on a single-line editable field.
	// Refresh entries, options and selections in the host-thread builder; the
	// open list follows its control and option IDs across rebuilds.
	dropdowns: []dagda.Dropdown,
	// Called on the host thread when the person chooses an option, submits or
	// reverts an .Editable dropdown's text, or a driver invokes an option's
	// .Activate. current_action_origin() reports .Local or .Driver during the
	// call. The host rebuilds after every local choice whatever the result.
	on_dropdown: proc(user_data: rawptr, choice: Dropdown_Choice) -> Dropdown_Result,
	// Optional borrowed table of visual placeholder text drawn inside empty
	// editable fields (see Text_Placeholder). Hidden from the first keystroke
	// or IME preedit, and never part of committed text, driver values, or undo.
	text_placeholders: []Text_Placeholder,
	// Optional borrowed table of colour pickers bound to existing .Button
	// controls (see dagda.Color_Picker and docs/color-picker.md). Refresh
	// entries, swatches and values in the host-thread builder.
	color_pickers: []dagda.Color_Picker,
	// Called on the host thread while a picker is open (.Preview, as the
	// person browses), when a colour is chosen (.Commit, also from a driver
	// invoking a swatch), and when the picker closes without one (.Cancel).
	// current_action_origin() reports .Local or .Driver. The host rebuilds
	// after every local event.
	on_color: proc(user_data: rawptr, ev: Color_Event) -> Color_Result,
	// Optional borrowed table of semantic accessibility overrides for elements
	// in the resolved frame (see Accessibility_Node in a11y.odin). Refresh
	// entries in the host-thread builder. Elements omitted from this table keep
	// their default semantic role, accessible name, and host-derived states.
	accessibility_nodes: []Accessibility_Node,
	// Optional borrowed table of scroll containers and virtualized list specs
	// (see dagda.Scroll_Container in dagda/scroll.odin). Refresh entries in
	// the host-thread builder. The host owns each container's scroll offset
	// across rebuilds, shifts child_ids from content coordinates into canvas
	// and window coordinates, clips painting and hit-testing, draws scrollbars,
	// and exposes driver scroll ops.
	scroll_containers: []dagda.Scroll_Container,
	// Optional opt-in driver authentication and per-operation authorization
	// policy (see driver.Policy). Leaving enabled=false preserves baseline
	// unauthenticated local driver access.
	driver_policy: driver.Policy,
	// Optional host-thread callback invoked when the number of authenticated
	// driver clients changes (connect/auth or disconnect). Returning true
	// rebuilds the frame so the UI can show whether an agent is connected.
	on_driver_clients: proc(user_data: rawptr, connected_clients: int) -> bool,
	// Optional: state the app keeps across `dagda dev` restarts
	// (dev_state.odin, docs/dev-loop.md). Called only when the app runs under
	// `dagda dev`; save at exit, restore before the first frame.
	on_save_dev_state:    Dev_State_Save,
	on_restore_dev_state: Dev_State_Restore,
	// Optional primary+V paste hook, called on the host thread when no focused
	// editable text field consumed the paste shortcut. Inside on_paste, call
	// has_clipboard_data / clipboard_data to read binary MIME payloads such as
	// "image/png" or "image/jpeg". Return true when the app handled the paste
	// and needs a frame rebuild.
	on_paste: proc(user_data: rawptr) -> bool,
	// Optional borrowed per-element transition specs (see dagda.Element_Transition)
	// and per-element opacities (see dagda.Element_Opacity). Elements omitted
	// from transitions change immediately; elements omitted from opacities draw
	// at full opacity (1.0). Refresh entries in the host-thread builder.
	transitions:    []dagda.Element_Transition,
	opacities:      []dagda.Element_Opacity,
	// Optional reduced-motion override for transitions (.Auto follows
	// Run_Options.reduced_motion, DAGDA_REDUCED_MOTION, and system appearance).
	reduced_motion: Reduced_Motion_Override,
	// Optional borrowed pointer to window colours (see dagda.Palette): the
	// background, canvas sheet and letterbox, read-only labels, buttons, the
	// focus ring and editable fields. nil, or nil fields, keep the built-in
	// dark colours. Rewrite it on the host thread and request a rebuild to
	// switch themes; the next frame paints with the new values.
	palette: ^dagda.Palette,
	// Optional opt-in (#308): host-drawn menus, dialogs, colour pickers
	// and toggles follow the desktop palette in
	// system_appearance().desktop_palette, under any colours App.palette
	// sets explicitly (those still win). false, the default, paints the
	// chrome exactly as before.
	follow_desktop_palette: bool,
	// Optional borrowed table of per-button looks (see dagda.Button_Style):
	// fill, hover and pressed fills, border, text colour, corner radius, font
	// size and text alignment. Same borrowing and host-thread refresh rules as
	// label_styles; entries with no explicit field are ignored, and the first
	// entry wins for a repeated ID.
	button_styles: []dagda.Button_Style_Entry,
	// Optional borrowed table of KeyTip hints (#245, keytips.odin) attaching
	// short letter/digit sequences (e.g. "B", "HB", "BF2") to app elements or
	// Named_Actions. Shown on Alt-tap (Linux/Windows) or Ctrl+F2 (macOS).
	// Refresh entries only from the host-thread builder.
	key_tips: []Key_Tip,
	// Optional borrowed table of explicit menu and menu-item mnemonic access
	// keys (#245, keytips.odin). Overrides or supplies a mnemonic without
	// changing Menu or Menu_Item's struct shape; inline `&` markers in labels
	// ("&File", "Save &As") also work without this table.
	menu_access_keys: []Menu_Access_Key,
	// Optional borrowed skin report (#314, skin_report.odin), filled by
	// controls.attach. dagda verify reads it from audit.json to run every
	// registered skin. nil, or one with no names, writes nothing.
	skin_report: ^Skin_Report,
	// Optional borrowed table of popovers (#346, see dagda.Popover and
	// docs/popovers.md): a panel of ordinary content elements anchored to a
	// field's caret, an element or a point. Refresh entries in the host-thread
	// builder; a popover is shown while it is listed and its anchor is in
	// view. on_popover hears the highlight, an accepted item and a dismissal
	// (Escape, an outside press, window deactivation, the anchor leaving view,
	// or a driver), on the host thread; it is required for popovers to show.
	popovers:   []dagda.Popover,
	on_popover: Popover_Handler,
	// Optional app-owned updater (#353, updates.odin, docs/updates.md). While
	// run is live, the updater's worker wakes this window, Config.on_change
	// runs on the host thread, an install-and-relaunch closes the window, and
	// the "update" and "update-action" driver ops answer. nil: no updates.
	updater: ^update.Updater,
	// Optional borrowed list of read-only .Label element IDs whose text can
	// be selected and copied with the mouse, keyboard, context menu, and
	// driver (#341). Selection can span adjacent selectable labels in reading
	// order and joins them with newlines on copy. Editable fields, non-labels,
	// and curved text paths are ignored. Omitting this (the default) leaves
	// labels non-selectable with zero per-frame overhead. Keep the backing
	// array valid until run returns and refresh only from the host-thread
	// builder. Object ID 0 is valid.
	selectable_text_targets: []dagda.Object_Id,
	// Optional borrowed system tray icon, menu and close-to-tray config (#349,
	// tray.odin). nil leaves tray support off with zero per-frame work.
	tray: ^Tray_Config,
	// Optional single-instance lock and argument forwarding (#350, url_scheme.odin).
	single_instance:    Single_Instance_Config,
	// Optional borrowed list of URL schemes this app handles (e.g. {"myapp"}).
	url_schemes:        []string,
	// Optional host-thread callbacks for open-URL events and second-instance launches (#350).
	on_open_url:        Open_URL_Handler,
	on_second_instance: Second_Instance_Handler,
	// Optional (#343, image_async.odin): called on the host thread when an
	// Image_Source with async = true finishes decoding, just before the
	// rebuild that paints it. ok is false when it could not be decoded;
	// width and height are the decoded (possibly downscaled) pixels.
	on_image: proc(user_data: rawptr, id: u64, width, height: int, ok: bool),
	// Optional cap (#343) on the bytes the decoded-image cache holds.
	// Zero means IMAGE_CACHE_DEFAULT_MAX_BYTES; negative means no cap.
	image_cache_max_bytes: i64,
	// Optional callback invoked on the host thread when the person (or a
	// driver test) activates a posted system notification (#348). The host
	// brings the window forward before calling it. Return true to request
	// one frame rebuild.
	on_notification: Notification_Handler,
	// Optional borrowed table of masked password fields (#347,
	// docs/masked-fields.md). While revealed is false, the host draws one
	// bullet per grapheme cluster; copy and cut are disabled, paste is allowed,
	// macOS enables secure input while focused, accessibility marks the field
	// secure, and driver inspect/tree, traces and dagda verify never expose
	// the plain text. Refresh entries only from the host-thread builder.
	masked_fields: []dagda.Masked_Field,
	// Optional borrowed table of per-field text styles for editable fields
	// (#355, docs/field-font-size.md). Unset fields keep the default 24-point
	// size. Refresh entries only from the host-thread builder.
	field_styles: []dagda.Field_Style,
	// Optional borrowed table of inline links and entities (@mentions,
	// #channels) on Label elements (#342, see dagda.Text_Link). Keep the
	// backing array and role strings valid until run returns and refresh only
	// from the host-thread builder.
	text_links: []dagda.Text_Link,
	// Optional borrowed table of inline image runs on Label elements (#342,
	// see dagda.Inline_Image). Keep the backing array valid until run returns
	// and refresh only from the host-thread builder.
	inline_images: []dagda.Inline_Image,
	// Optional cap (#344) on decoded pixels (width * height) per image, checked
	// from the image header before allocating pixel buffers across every format.
	// Zero means IMAGE_DEFAULT_MAX_PIXELS (64 megapixels); negative removes the
	// pixel cap (the 16384x16384 dimension limit still applies).
	image_max_pixels: i64,
	// Optional borrowed table of leading bundled icons for menu items (#442,
	// see Menu_Icon in menu.odin). Items with an icon != .None draw the vector
	// icon in the leading gutter tinted with the row's resolved text colour
	// (normal, highlighted, or disabled). A checked item draws its check mark.
	menu_icons: []Menu_Icon,
	// Where the menu bar appears (#352, docs/native-menus.md). The zero value,
	// .Drawn, draws the bar in the window on every platform, as before.
	// .Platform (opt-in) puts App.menus in the macOS system menu bar when the
	// window runs on the Cocoa video driver and draws no bar there; lay out
	// with menu_bar_is_native(). .Native_And_Drawn shows both.
	menu_bar: Menu_Bar_Mode,
	// Optional opt-out for dirty-region partial repaints (#363,
	// docs/dirty-regions.md). false (the default) caches the previous frame in
	// a render-target texture and repaints only tiles whose hashes changed.
	// Set true (or set DAGDA_FULL_REPAINT=1 in the environment) to always
	// repaint the entire window directly.
	disable_dirty_regions: bool,
	// Optional borrowed list of element IDs opted into hover target tracking
	// (#400, docs/hover.md). When non-empty, only listed IDs enter Hover_Change
	// (so non-target children such as labels or revealed toolbar buttons drawn
	// over a hovered row keep the row hovered without flicker or rebuilds).
	// When empty and on_hover_change is set, all non-decoration elements in the
	// active layer participate. Refresh entries only from the host-thread
	// builder; Object_Id 0 is valid.
	hover_targets: []dagda.Object_Id,
	// Optional host-thread observer invoked only when the hovered target stack
	// changes (pointer motion, pen hover, window leave, scroll under a still
	// pointer, rebuild removing/moving a target, overlay open/close, or driver
	// hover). Return true to request one frame rebuild. Leaving nil incurs zero
	// per-frame work and no extra rebuilds (#400).
	on_hover_change: Hover_Change_Handler,
	// Optional opt-out for smooth 1x text rendering (#396,
	// docs/glyph-atlas.md). false (the default) uses light vertical-only
	// hinting (FT_LOAD_TARGET_LIGHT), 4-phase horizontal subpixel positioning
	// at 1x, physical-pixel glyph rounding, and gamma-correct grayscale
	// coverage. Set true (or set DAGDA_LEGACY_TEXT=1 in the environment) to
	// restore v0.18.0 full-hinted, logical-x-floored sRGB text rendering.
	disable_smooth_text: bool,
	// Opt in to horizontal LCD coverage on a known display (#413).
	text_aa: Text_AA,
	// Optional host-thread hook invoked when copying a read-only label selection
	// (Primary+C or context menu Copy), allowing an app or view (such as the
	// Markdown view, #408) to place formatted text (e.g. Markdown source) on the
	// clipboard instead of the default plain text. Leaving nil incurs zero
	// per-frame work and preserves the default plain-text copy behavior.
	on_label_copy: Label_Copy_Handler,
	// Optional document-level read-only label selection source for virtualized
	// documents (such as mdview.View, #408). Keeps selections alive across
	// scrolling when anchor/focus rows scroll out of view, makes Select All
	// (Primary+A / context menu) cover the entire document, and copies all
	// selected blocks/cells including unmaterialized ones. Leaving empty incurs
	// zero per-frame work.
	label_selection_source: Label_Selection_Source,
	data_tables: []dagda.Data_Table_Info,
	// Optional host-thread predicate for catalogue negotiation and locale overrides.
	supports_locale: proc(user_data: rawptr, tag: string) -> bool,
	custom_drawings: []Custom_Drawing,
	// When true, the window is created without SDL_WINDOW_RESIZABLE (#427).
	fixed_size: bool,
	// Native window material (#439): Mica / Mica Alt / Acrylic on Windows 11,
	// NSVisualEffectView vibrancy on macOS, compositor & KDE blur on Linux.
	// Falls back to .None (opaque) when headless (--snap/--tree), on dummy/
	// offscreen drivers, on unsupported OS builds, or when
	// System_Appearance.reduce_transparency is true.
	window_material: dagda.Window_Material,
	// Opt-in transparent SDL window buffer (#439) even when window_material is
	// .None (also enabled automatically when window_material != .None or
	// material_regions has an active entry on a live desktop driver).
	transparent_window: bool,
	// Optional borrowed table of per-region native materials (#439, e.g. a
	// macOS sidebar NSVisualEffectView or Wayland/X11 KDE blur region). Keep
	// the backing array valid until run returns and refresh entries only from
	// the host-thread builder.
	material_regions: []dagda.Material_Region,
	// Optional host-thread observer of the shown KeyTip level (#325,
	// docs/keytips.md#telling-the-app-when-the-level-changes). Called once
	// per change, after the key, click, focus loss or driver command that
	// made it has been handled (and after the rebuild a tip with opens
	// makes): KeyTip mode starting, a tip opening a level, Escape or
	// Backspace stepping back, and every way KeyTip mode ends. Close what
	// the app drew for the level being left and return true to rebuild.
	// current_action_origin() is .Driver for changes made by hint-type.
	// nil leaves KeyTips exactly as before.
	on_key_tip_level: proc(user_data: rawptr, ev: Key_Tip_Level_Event) -> bool,
	// Optional opt-in (#305, docs/type-to-edit.md): text typed while no
	// editable field has text focus, outside a modal, menu, popup, KeyTips
	// or the command palette, and not from a shortcut, a focused button's
	// Space or a key a binding or on_key took. Setting it keeps native text
	// input on with nothing focused, so the first character and an input
	// method composition arrive. Called on the host thread; to claim the
	// text, move text focus to a field in the callback (request_text_focus,
	// request_text_selection, request_focus) and return true: after the
	// rebuild the host inserts it at that field's caret as typing, or
	// continues the composition there. Unclaimed text is dropped. The driver
	// reaches it with {"op":"input","kind":"text"} or "preedit".
	on_unfocused_text: Unfocused_Text_Handler,
	// Optional borrowed table of per-paragraph line spacing and space
	// before and after for Label elements (editable or read-only; see
	// dagda.Paragraph_Spacing, #323). Borrowed like paragraph_indents; an
	// element with only spacing (no styled_texts entry) still gets the
	// styled layout.
	paragraph_spacings: []dagda.Paragraph_Spacing,
}

Run_Options :: struct {
	socket_path:     string,
	control_stdin:   bool,
	width:           i32,
	height:          i32,
	auth_token_file: string,
	// --driver (#148): open the driver socket in the per-user registry
	// directory (<dir>/<pid>.sock; see driver.registry_dir) and register the
	// app there so the dagda CLI can find it. Exclusive with --socket.
	driver_auto:     bool,
	// Headless run (see docs/capture.md): settle the first frame, write a PNG
	// of it and/or its driver tree, and exit without an event loop.
	snap_path:       string,
	tree_path:       string,
	// Input script and its trace (see docs/scripts.md): play the steps,
	// then exit 0 when all passed, 1 at the first failure.
	script_path:     string,
	trace_path:      string,
	// Optional deterministic virtual clock advance (ms) for headless captures
	// (--virtual-time <ms>) and reduced-motion override (--reduced-motion).
	virtual_time_ms: f32,
	reduced_motion:  bool,
	// --final-frame DIR (#165, docs/verify.md): write frame.png, tree.json
	// and audit.json for the frame the run ends on. Alone it is a headless
	// run like --snap; with --script the files are written once the script
	// has finished, whether it passed or failed.
	final_frame_dir: string,
	// --driven-clock (#164): host time starts at 0 ms and advances only when
	// the driver issues clock-advance or clock-settle.
	driven_clock:    bool,
	// --window N (#296): the window --snap, --tree and --final-frame are
	// taken from. 0 means the first window; run's one window is 1.
	window_id:       u64,
	density:         Window_Density,
	// --timing (#185): print startup phase timings through the first present
	// to stderr (also enabled by DAGDA_TIMING=1).
	timing:          bool,
}

parse_move_window_args :: proc(s: string) -> (x: c.int, y: c.int, ok: bool) {
	sp := strings.index_byte(s, ' ')
	if sp <= 0 || sp + 1 >= len(s) {
		return 0, 0, false
	}
	mx, ok_x := strconv.parse_i64(s[:sp])
	my, ok_y := strconv.parse_i64(s[sp + 1:])
	if !ok_x || !ok_y {
		return 0, 0, false
	}
	min_v := i64(min(c.int))
	max_v := i64(max(c.int))
	if mx < min_v || mx > max_v || my < min_v || my > max_v {
		return 0, 0, false
	}
	return c.int(mx), c.int(my), true
}

@(private = "package")
signal_stopped: bool

@(private = "package")
signal_reset :: proc() {
	sync.atomic_store_explicit(&signal_stopped, false, .Release)
}

@(private = "package")
signal_mark_stopped :: proc "contextless" () {
	sync.atomic_store_explicit(&signal_stopped, true, .Release)
}

@(private = "package")
signal_is_stopped :: proc() -> bool {
	return sync.atomic_load_explicit(&signal_stopped, .Acquire)
}

@(private = "package")
Fullscreen_Ops :: struct {
	set:       proc(window: ^sdl.Window, fullscreen: bool) -> bool,
	is_active: proc(window: ^sdl.Window) -> bool,
}

Host :: struct {
	// Temp memory of this window's last two rebuilds (temp_storage.odin).
	temp_generations: Temp_Generations,
	// run_multi --trace (#296): this window's callbacks are traced; trace_app
	// is the app as given to open_window, which the traced callbacks call.
	traced:      bool,
	trace_app:   App,
	caret_blink: Caret_Blink,
	edit_trace:  Edit_Trace,
	hover: Hover_State,
	app:           App,
	window:        ^sdl.Window,
	ime_window:    ^sdl.Window, // nil under --control-stdin to isolate injected IME tests from native IME
	renderer:      ^sdl.Renderer,
	font:          Font,
	frame:         dagda.Frame,
	driver_frame:  dagda.Frame,
	driver_menu_checks:      [dynamic]dagda.Menu_Check, // backs driver_frame.menu_checks
	driver_menu_tree:        [dynamic]dagda.Menu_Tree_Entry, // backs driver_frame.menu_tree
	driver_menu_access_keys: [dynamic]dagda.Menu_Access_Entry, // backs driver_frame.menu_access_keys
	driver_menu_labels:      [dynamic]u8, // backs unescaped '&' menu labels in driver_frame
	menu_walk_levels:        [dynamic]u8, // one per bound submenu, for one Menu_Walk at a time
	submenu_index:           Submenu_Index, // O(1) lookup of active App.submenus entries (#266)
	viewport:                  dagda.Size,
	fullscreen:                bool,
	has_fullscreen_request:    bool,
	last_fullscreen_request:   bool,
	fullscreen_ops:            Fullscreen_Ops,
	has_hovered:   bool,
	hovered_id:    dagda.Object_Id,
	has_pressed:   bool,
	pressed_id:    dagda.Object_Id,
	pointer:       Pointer_State,
	drop:          Drop_State,
	file_dialog:   File_Dialog_State,
	appearance:    Appearance_State,
	title_bar_color: Title_Bar_Color_State, // App.palette's title bar colours on the window (#449)
	material:        Material_State,        // native window material & transparent backdrop (#439)
	focus:         Focus_State,
	text_edit:                 Text_Edit_State,
	text_edit_had_text:        bool,
	has_pending_text_cmd_edit: bool,
	pending_text_cmd_edit:     dagda.Text_Edit,
	text_cmd_needs_rebuild:    bool,
	menu:          Menu_State,
	keytips:       KeyTip_State,
	keymap:        Keymap_State,
	clock:         Host_Clock,
	logs:          ^Log_Buffer,
	perf:          Perf_State,
	lshift_held:   bool,
	rshift_held:   bool,
	// Ctrl, Alt and Gui keys the host has seen go down and not up (#259),
	// tracked like the Shift keys above so injected key events count.
	mods_held:     bit_set[Held_Modifier_Key; u8],
	unfocused_text: Unfocused_Text_State, // App.on_unfocused_text (#305)
	clipboard:               Clipboard,
	mem_clipboard:           Memory_Clipboard,
	queued_control_cstrs:    [dynamic]cstring,
	control_drop_event_type: u32,
	queued_control_drops:    [dynamic]^Queued_Control_Drop,
	transitions:             Transition_State,
	reduced_motion_override: Reduced_Motion_Override,
	system_reduced_motion:   bool,
	needs_redraw:         bool,
	paint_memo:           Paint_Memo,
	paint_index:          Paint_Index,
	present_pace:         Present_Pace,
	closing:              bool, // set by multi-window close before deferred teardown
	frame_serial:         u64, // rebuilds so far; tree and capture report it
	// Driver input (#148): input ops queued, and markers handled (see
	// driver_cli.odin). Equal once every queued input has been handled.
	driver_input_queued:  u64,
	driver_input_done:    u64,
	view_source:          driver.View_Source, // registered on the driver server
	rebuild:       Rebuild_Handle,
	reported_composition: Active_Composition,
	reported_selection:   Text_Selection, // last value passed to App.on_text_selection
	focus_scopes:         [dynamic]dagda.Focus_Scope, // backs frame.focus_scopes (live scopes)
	focus_scope_error_reported: dagda.Focus_Scope_Error,
	open_modals:          [dynamic]Open_Modal,         // innermost last
	toolbar_memory:       [dynamic]Toolbar_Memory,
	reported_focus_path:  dagda.Focus_Path,            // last path reported to App.on_focus_change
	// A restore_text_focus request for the next frame rebuild, accepted only
	// while focus_restore_scope is set (App.handle, App.on_key, the builder).
	has_focus_restore:   bool,
	focus_restore_id:    dagda.Object_Id,
	// A request_text_focus (#251), request_focus (#284),
	// request_text_selection / restore_text_snapshot (#290), or
	// blur_text_focus (#289) request for the next frame rebuild, under the
	// same callback-scope lifetime as has_focus_restore. At most one of
	// has_focus_restore, has_focus_request, or has_focus_blur is pending at
	// a time; the most recent successful request wins.
	has_focus_request:       bool,
	focus_request_id:        dagda.Object_Id,
	has_focus_blur:          bool,
	// The queued request is request_focus (#284): any focusable element or
	// scope, not only a field.
	focus_request_any:       bool,
	// The queued request also sets the field's selection (#290):
	// request_text_selection or restore_text_snapshot.
	focus_request_selection: bool,
	focus_request_snapshot:  Text_Focus_Snapshot,
	focus_restore_scope: bool,
	label_styles:         [dynamic]dagda.Label_Style_Entry, // backs frame.label_styles
	frame_el_index:       map[dagda.Object_Id]int,          // lazily built for large frames (> 32 elements)
	frame_el_index_valid: bool,
	graphics_index:       map[dagda.Object_Id]int,          // lazily built for large graphics tables (> 32)
	graphics_index_valid: bool,
	// Facts about the graphics and button style tables that let a frame skip
	// per-element work (paint_table_facts), found once per rebuild and again
	// when either table is replaced.
	table_facts:            Paint_Table_Facts,
	table_facts_valid:      bool,
	table_facts_graphics:   rawptr,
	table_facts_graphics_n: int,
	table_facts_buttons:    rawptr,
	table_facts_buttons_n:  int,
	label_style_index:    map[dagda.Object_Id]int,          // O(1) lookup into label_styles when > 32
	button_style_index:   map[dagda.Object_Id]int,          // O(1) lookup into button_styles when > 32
	toggle_buttons:       [dynamic]dagda.Toggle_Button,     // backs frame.toggle_buttons
	button_styles:        [dynamic]dagda.Button_Style_Entry, // backs frame.button_styles
	tooltips:             [dynamic]dagda.Tooltip_Entry,     // backs frame.tooltips
	tooltip:              Tooltip_State,
	popup:                Control_Popup,                    // open dropdown list
	dropdown_entries:     [dynamic]dagda.Dropdown_Entry,    // backs frame.dropdowns
	dropdown_options:     [dynamic]dagda.Dropdown_Option,   // validated options of dropdown_entries
	color_entries:        [dynamic]dagda.Color_Picker_Entry, // backs frame.color_pickers
	color_swatches:       [dynamic]dagda.Color_Swatch,       // validated swatches of color_entries
	color_popup:          Color_Popup_State,                 // open colour picker
	spell:                Spell_State,                       // spelling marks, provider and menu (spell.odin)
	cmd_palette:          Palette_State,                     // command palette and shortcut sheet (palette.odin)
	color_pending_cancel: Maybe(dagda.Object_Id),            // .Cancel owed after a rebuild closed a picker
	rotations:            [dynamic]dagda.Element_Rotation,  // backs frame.rotations
	gradients:            [dynamic]dagda.Element_Gradient,  // backs frame.gradients (#264)
	gradient_stops:       [dynamic]dagda.Gradient_Stop,     // backs resolved Gradient.stops (#264)
	gradient_cache:       Gradient_Cache,                   // cached RGBA32 gradient textures (#264)
	image_fill_cache:     Image_Fill_Cache,                 // cached RGBA32 tile/nine-slice textures (#311)
	text_paths:           [dynamic]dagda.Resolved_Text_Path, // backs frame.text_paths (#277)
	text_path_cache:      Text_Path_Cache,                  // cached RGBA32 curved-text buffers (#277)
	styled_texts:         [dynamic]dagda.Styled_Text_Entry, // backs frame.styled_texts
	styled_text_spans:    [dynamic]dagda.Text_Style_Span,
	styled_text_aligns:   [dynamic]dagda.Text_Paragraph_Align,
	paragraph_indents:    [dynamic]dagda.Paragraph_Indent, // backs frame.paragraph_indents
	paragraph_tabs:       [dynamic]dagda.Paragraph_Tabs,   // backs frame.paragraph_tabs
	paragraph_spacings:   [dynamic]dagda.Paragraph_Spacing, // backs frame.paragraph_spacings
	tab_stops:            [dynamic]dagda.Tab_Stop,         // backs the stops slices above
	text_families:        [dynamic]dagda.Text_Family_Entry, // frame.text_families
	image_cache: [dynamic]Cached_Image,
	image_async: Image_Async, // #343 decode workers and cache order
	// Bumped by host_sync_driver_frame: the frame or its overlay (menus,
	// popups) changed, so accessibility adapters rescan their node list.
	frame_gen:   u64,
	a11y:        A11y_State,
	scroll:      Scroll_State,
	inspector:   Inspector_State, // zero-sized without -define:DAGDA_INSPECTOR=true (#184)
	observed_display: Display_Id,
	display_sim:      ^Display_Sim_State,
	own_display_sim:  Display_Sim_State,
	shadows:          [dynamic]dagda.Element_Shadow, // backs frame.shadows (#310)
	// host_shadow_of's id index over frame.shadows: the first valid entry
	// of each id, built for shadow_gen and the slice it was built from.
	shadow_gen:         u64,
	shadow_index:       map[dagda.Object_Id]int,
	shadow_index_gen:   u64,
	shadow_index_data:  rawptr,
	shadow_index_len:   int,
	shadow_cache:     Shadow_Cache,                  // cached shadow rasters (#310)
	// Surface reports and the bevel/gradient texture cache (#312). The
	// frame borrows surface_reports; this array owns it.
	surface_reports: [dynamic]dagda.Surface_Report,
	// Text painted on a chrome surface in the last frame (#313), for the
	// final-frame audit. Empty unless the app sets a chrome surface.
	chrome_text_notes: [dynamic]Chrome_Text_Note,
	surface_cache:   Surface_Cache,
	// How many entries at the front of shadows are canvas shadows from
	// host_resolve_shadows; button surface shadows follow them (#312).
	canvas_shadow_count: int,
	popover:             Popover_State,        // the shown popover (popover.odin, #346)
	overlay_motion:      Overlay_Motion_State, // default overlay & control motion (#438)
	selectable_text_targets: [dynamic]dagda.Object_Id, // backs frame.selectable_text_targets (#341)
	label_sel:               Label_Selection_State,    // read-only label selection (#341)
	tray:                Tray_State,
	quit_requested:      bool,
	single_instance:     Single_Instance_State, // #350
	notifications: Notification_State,
	// Resolved masked password fields (#347, backs frame.masked_fields) and
	// macOS secure event input state.
	masked_fields: [dynamic]dagda.Masked_Field,
	secure_input:  Secure_Input_State,
	// Resolved per-field styles (#355, backs frame.field_styles).
	field_styles:  [dynamic]dagda.Field_Style,
	inline_text:   Inline_Text_State, // inline links, entities, and image runs (#342)
	native_menu:         Native_Menu_State, // the macOS system menu bar (#352, native_menu.odin)
	line_extents:        [dynamic]dagda.Line_Extent, // backs frame.line_extents (#335)
	damage:        Damage_State,      // dirty-region tile tracking and partial repaint (#363)
	backdrop_blur: Backdrop_Blur_State, // in-window backdrop blur pyramid & mask cache (#443)
	tasks:         Host_Tasks,        // shared background task pool (#160)
	lcd_request: Text_AA,
	lcd_display: sdl.DisplayID, // output for which an explicit stripe order was supplied
	custom_layers: [dynamic]Custom_Layer,
}

@(private="package")
host_report_composition :: proc(h: ^Host, current: Active_Composition) {
	if tracer_active != nil && tracer_active.h == h {
		trace_composition(tracer_active, current)
	}
	previous := h.reported_composition
	if !previous.active && current.active && h.app.text_version_of != nil &&
		h.text_edit.has_composition_snapshot && !h.text_edit.has_snapshot_version {
		// Capture the version belonging to the snapshotted
		// text at composition start, while the app model
		// still holds that text.
		if version, version_ok := h.app.text_version_of(h.app.user_data, current.field_id); version_ok {
			h.text_edit.snapshot_version = version
			h.text_edit.has_snapshot_version = true
		}
	}
	if previous.active && !current.active {
		// The snapshot's lifetime ends with the composition,
		// whether or not the app observes the transition.
		text_edit_snapshot_clear(&h.text_edit)
	}
	if previous == current || h.app.on_composition == nil {
		return
	}
	h.reported_composition = current
	if previous.active {
		h.app.on_composition(h.app.user_data, previous.field_id, false)
	}
	if current.active {
		h.app.on_composition(h.app.user_data, current.field_id, true)
	}
}

@(private="package")
host_apply_composition_remap :: proc(h: ^Host, field_id: dagda.Object_Id, old_text: string, new_text: string, source_version: u64, destination_version: u64, versioned: bool) {
	// Documented plain-Cancel caret: the old selection's
	// start, clamped to a grapheme boundary in the new text.
	selection_start, _ := dagda.selection_bounds(&h.text_edit.session)
	collapse_at := dagda.clamp_grapheme_boundary(new_text, selection_start)
	if h.app.on_composition_remap != nil {
		decision := h.app.on_composition_remap(
			h.app.user_data, field_id, old_text, new_text, h.text_edit.session.anchor, h.text_edit.session.caret,
			source_version, destination_version, versioned)
		boundary :: proc(text: string, offset: int) -> bool {
			return offset >= 0 && offset <= len(text) && dagda.clamp_grapheme_boundary(text, offset) == offset
		}
		switch decision.kind {
		case .Mapped:
			if boundary(new_text, decision.anchor) && boundary(new_text, decision.caret) {
				// Advance the session-owned snapshot before
				// moving the endpoints. If that allocation
				// fails, fall through to cancellation: a final
				// edit must never run against stale offsets.
				if text_edit_snapshot_set(&h.text_edit, new_text) {
					// Advance the version together with the
					// snapshot text, then move the endpoints.
					if versioned {
						h.text_edit.snapshot_version = destination_version
						h.text_edit.has_snapshot_version = true
					}
					// Keep the live preedit and its rune-relative
					// cursor; only the committed endpoints move.
					h.text_edit.session.anchor = decision.anchor
					h.text_edit.session.caret = decision.caret
					return
				}
			}
		case .Cancel_At:
			if boundary(new_text, decision.caret) {
				collapse_at = decision.caret
			}
		case .Cancel:
		}
	}
	// Cancellation: end the composition here and collapse
	// both endpoints to the single caret — the app-chosen
	// one for a valid .Cancel_At, otherwise the documented
	// plain-Cancel position above. Every fallback (no
	// mapper, invalid endpoints, failed snapshot advance,
	// and the zero-value decision) lands here, so the next
	// input inserts at one boundary and cannot replace a
	// span of the new text.
	_ = dagda.cancel_composition(&h.text_edit.session)
	text_edit_snapshot_clear(&h.text_edit)
	h.text_edit.session.anchor = collapse_at
	h.text_edit.session.caret = collapse_at
}

host_rebuild_frame :: proc(h: ^Host) -> bool {
	// Any rebuild reads the current scroll offsets, so it also does a rebuild
	// deferred wheel events left.
	h.scroll.rebuild_pending = false
	// Temp memory of this rebuild lives until the rebuild after next, so the
	// frame it builds can borrow it through paint-only frames.
	context.temp_allocator = temp_generation_begin(&h.temp_generations)
	image_async_drain(h) // #343: finished decodes, before the builder runs
	if h.window != nil {
		// Logical points: on Windows the window size is in pixels (#435).
		if w, height, ok := window_logical_size(h.window); ok {
			h.viewport = {width = w, height = height}
		}
	}
	if h.app.text_edit.enabled {
		_, h.text_edit.render_scale_y = host_render_scale(h)
	}
	// Keymaps (#178): App.keymap on the first rebuild, then the user file
	// whenever it changed (polled, so labels below are current).
	keymap_sync_app_layer(h)
	_ = keymap_poll_user(h, host_clock_now(h))
	// The mapper's old text is the session-owned snapshot
	// taken at composition start (and advanced after each
	// successful remap), so it stays valid even when the
	// builder below replaces and frees the app-owned storage
	// the previous frame borrowed. If a composition somehow
	// has no snapshot, try to establish one from the previous
	// frame now; if that allocation fails, cancel before the
	// builder runs rather than proceed on stale offsets.
	remap_field: dagda.Object_Id
	remap_pending := false
	if h.text_edit.focused && dagda.is_composing(&h.text_edit.session) {
		remap_field, remap_pending = h.text_edit.active_id, true
		if !h.text_edit.has_composition_snapshot {
			established := false
			if el, found := dagda.find(h.frame, remap_field); found {
				established = text_edit_snapshot_set(&h.text_edit, el.text)
			}
			if !established {
				_ = dagda.cancel_composition(&h.text_edit.session)
				remap_pending = false
			}
		}
	}

	h.text_edit_had_text = false
	if h.text_edit.focused {
		if el, found := dagda.find(h.frame, h.text_edit.active_id); found {
			h.text_edit_had_text = len(el.text) > 0
		}
	}
	// If an open popover was removed directly by the app before this rebuild,
	// capture its exit fade while h.frame still holds its tail elements (#438).
	if h.overlay_motion.enabled && h.popover.shown && !h.overlay_motion.popover.exiting && popover_tail_valid(h) {
		if pe := popover_entry(h); pe != nil {
			still_listed := false
			for p in h.app.popovers {
				if p.info.id == pe.info.id {
					still_listed = true
					break
				}
			}
			if !still_listed {
				overlay_fade_capture_exit(h, &h.overlay_motion.popover, pe.bounds, overlay_draw_popover_cb, 0)
			}
		}
	}
	// Release the previous frame before rebuilding the app view/canvas so no
	// frame outlives borrowed label/role storage.
	dagda.frame_destroy(&h.frame)
	frame: dagda.Frame
	ok: bool
	// The builder may queue a restore that this same rebuild applies; it
	// keeps a request queued by the callback that asked for this rebuild.
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	prev_builder := dispatch_in_builder
	dispatch_in_builder = true
	builder_scope := focus_restore_enter(false)
	// Keep the callback and resolver boundaries distinct for the opt-in probe.
	when FRAME_PROBE {
		probe_work.builds += 1
		if probe.active != .None { probe.builds += 1 }
	}
	h.scroll.build_gen += 1
	perf_begin_build(h)
	builder_start := sdl.GetTicksNS()
	resolver_start: u64
	if h.app.canvas != nil {
		canvas := h.app.canvas(h.app.user_data)
		resolver_start = sdl.GetTicksNS()
		if h.app.canvas_zoom != nil {
			frame, ok = dagda.resolve_canvas_zoom(canvas, h.viewport, h.app.canvas_zoom^)
		} else {
			frame, ok = dagda.resolve_canvas(canvas, h.viewport)
		}
	} else {
		view := h.app.view(h.app.user_data)
		resolver_start = sdl.GetTicksNS()
		frame, ok = dagda.resolve(view, h.viewport)
	}
	resolve_end := sdl.GetTicksNS()
	when FRAME_PROBE {
		if probe.active != .None {
			probe.builder_ns += resolver_start - builder_start
			probe.resolve_ns += resolve_end - resolver_start
			probe.resolved += len(frame.elements)
		}
	}
	dispatch_in_builder = prev_builder
	focus_restore_leave(builder_scope, true)
	if !ok {
		host_clear_pending_text_cmd_edit(h)
		h.has_focus_restore = false
		fmt.eprintln("dagda.resolve failed")
		return false
	}
	frame.data_tables = h.app.data_tables
	h.frame = frame
	h.frame_el_index_valid = false
	h.graphics_index_valid = false
	h.table_facts_valid = false
	when dagda.SOURCE_LOCATIONS_ENABLED {
		h.frame.source_locations = h.app.source_locations
	}
	if !host_resolve_masked_fields(h) {
		h.has_focus_restore = false
		return false
	}
	if !host_resolve_scroll_containers(h) {
		h.has_focus_restore = false
		return false
	}
	host_resolve_label_styles(h)
	host_resolve_button_styles(h)
	host_resolve_field_styles(h)
	if !host_resolve_toggle_buttons(h) {
		h.has_focus_restore = false
		return false
	}
	inline_resolve_ns: u64
	if len(h.app.text_links) > 0 || len(h.app.inline_images) > 0 {
		ir_start := sdl.GetTicksNS()
		if !host_resolve_inline_texts(h) {
			h.has_focus_restore = false
			return false
		}
		inline_resolve_ns = sdl.GetTicksNS() - ir_start
	} else if !host_resolve_inline_texts(h) {
		h.has_focus_restore = false
		return false
	}
	if !host_resolve_styled_texts(h) {
		h.has_focus_restore = false
		return false
	}
	if !host_resolve_selectable_texts(h) {
		h.has_focus_restore = false
		return false
	}
	menu_submenu_index_rebuild(h)
	if !host_resolve_dropdowns(h) {
		h.has_focus_restore = false
		return false
	}
	if !host_resolve_color_pickers(h) {
		h.has_focus_restore = false
		return false
	}
	transition_sync(h)
	overlay_motion_sync_buttons(h)
	prune_image_cache(h)
	// An external replacement of the composing field's text
	// is decided here, synchronously on the host thread,
	// before focus/session reconciliation, painting, or any
	// queued final input that follows this rebuild.
	if remap_pending && dagda.is_composing(&h.text_edit.session) {
		if el, found := dagda.find(h.frame, remap_field); found {
			// The destination version belongs to the frame
			// just resolved. Identical bytes at a different
			// version still count as a change; an
			// unversioned field keeps byte-only behavior.
			destination_version: u64
			destination_ok := false
			if h.app.text_version_of != nil {
				destination_version, destination_ok = h.app.text_version_of(h.app.user_data, remap_field)
			}
			versioned := h.text_edit.has_snapshot_version && destination_ok
			bytes_changed := el.text != h.text_edit.composition_snapshot
			version_changed := versioned && destination_version != h.text_edit.snapshot_version
			if bytes_changed || version_changed {
				host_apply_composition_remap(h, remap_field, h.text_edit.composition_snapshot, el.text,
					h.text_edit.snapshot_version, destination_version, versioned)
			}
		}
	}
	_ = focus_reconcile(&h.focus, h.frame)
	// A button disabled while the pointer holds it shows no press, and does
	// not show one again if it is enabled before the release (#243).
	if h.has_pressed {
		if el, found := dagda.find(h.frame, h.pressed_id); found && el.disabled {
			h.has_pressed = false
			h.pressed_id = 0
		}
	}
	if h.pointer.active && h.pointer.has_target {
		if el, found := dagda.find(h.frame, h.pointer.target_id); found && el.disabled {
			h.pointer.no_click = true
		}
	}
	text_edit_reconcile(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	if h.has_pending_text_cmd_edit {
		pending := h.pending_text_cmd_edit
		h.has_pending_text_cmd_edit = false
		h.pending_text_cmd_edit = {}
		text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending, h.app.editable_text_targets, h.app.multiline_text_targets)
	}
	if !host_resolve_spelling(h) {
		return false
	}
	app_restore := h.has_focus_restore
	host_apply_focus_restore(h)
	if !host_resolve_popovers(h) { // #346: after text focus, before scopes
		return false
	}
	if !host_resolve_focus_scopes(h) {
		return false
	}
	host_reconcile_modals(h, app_restore && h.text_edit.focused)
	// Explicit focus requests (#251) apply after scope resolution and
	// modal reconciliation of this same rebuild: a modal that opens here
	// already traps (the apply gate sees the resolved scopes), and a
	// modal that closes here cannot have its opener restoration
	// overwrite the app's explicit target.
	host_apply_focus_request(h)
	host_apply_focus_blur(h)
	label_sel_reconcile(h)
	host_sync_masked_input(h)
	host_sync_unfocused_text_input(h)
	menu_reconcile(h)
	keytips_reconcile(h)
	control_popup_reconcile(h)
	palette_reconcile(h)
	if !host_resolve_tooltips(h) {
		return false
	}
	if !host_resolve_rotations(h) {
		return false
	}
	if !host_resolve_gradients(h) {
		return false
	}
	if !host_resolve_shadows(h) {
		return false
	}
	if !host_resolve_line_extents(h) {
		return false
	}
	if !host_resolve_text_paths(h) {
		return false
	}
	if len(h.inline_text.text_links) > 0 || len(h.inline_text.inline_images) > 0 {
		ib_start := sdl.GetTicksNS()
		host_layout_inline_text_bounds(h)
		inline_resolve_ns += sdl.GetTicksNS() - ib_start
	}
	if len(h.app.custom_drawings) + len(h.custom_layers) > 0 && !custom_rebuild(h) { return false }
	h.frame_serial += 1
	perf_finish_build(h, resolver_start - builder_start, (resolve_end - resolver_start) + inline_resolve_ns)
	host_sync_driver_frame(h) // bumps frame_gen
	host_tray_sync(h)
	host_index_surface_reports(h)
	native_menu_sync(h)
	a11y_sync(h)
	host_report_composition(h, host_active_composition(h))
	h.needs_redraw = true
	// A picker this rebuild closed owes the app one .Cancel; deliver it now
	// and rebuild once more so the dropped preview shows. The second rebuild
	// cannot owe another (no picker is open).
	if color_picker_flush_cancel(h) {
		return host_rebuild_frame(h)
	}
	// Likewise a popover whose anchor left view owes one .Dismiss (#346).
	if popover_flush_hidden(h) {
		return host_rebuild_frame(h)
	}
	// A KeyTip level change made by this rebuild (a tip that opened a level,
	// or reconcile leaving KeyTip mode) reaches App.on_key_tip_level (#325).
	// The app's rebuild cannot owe another unless its builder changes the
	// level again, which only a reconcile leave does, and that happens once.
	if keytips_flush_level_events(h) {
		return host_rebuild_frame(h)
	}
	return true
}

// The driver calls this after each applied command and dispatches the next
// pipelined command against the frame it leaves. The selection observer and
// any rebuild it asks for therefore run here, so the next command sees the
// app state that matches the new focus. A refused restore_text_focus request
// was already dropped when its App.handle call returned false.
host_rebuild_cb :: proc(ctx: rawptr) -> bool {
	h := (^Host)(ctx)
	if h.tray.window_hidden {
		host_sync_driver_frame(h)
		host_tray_sync(h)
		return true
	}
	if h.hover.target.rebuilt_in_driver_op {
		h.hover.target.rebuilt_in_driver_op = false
		return host_sync_text_selection(h) && host_sync_hover_target(h)
	}
	return host_rebuild_frame(h) && host_sync_text_selection(h) && host_sync_hover_target(h)
}

// canvas_clip_rect returns the exact integer pixel clip rectangle whose pixel
// centers (x + 0.5, y + 0.5) lie inside the half-open fitted canvas range
// [fitted.x, fitted.x + fitted.w) x [fitted.y, fitted.y + fitted.h).
canvas_clip_rect :: proc(fitted: sdl.FRect) -> sdl.Rect {
	x0 := c.int(math.ceil(fitted.x - 0.5))
	y0 := c.int(math.ceil(fitted.y - 0.5))
	x1 := c.int(math.ceil(fitted.x + fitted.w - 0.5))
	y1 := c.int(math.ceil(fitted.y + fitted.h - 0.5))
	return sdl.Rect{
		x = x0,
		y = y0,
		w = max(x1 - x0, 0),
		h = max(y1 - y0, 0),
	}
}

// host_render_scale derives the logical-point-to-output-pixel scale for r from
// the current renderer output size and logical viewport dimensions.
host_render_scale :: proc(h: ^Host) -> (scale_x: f32, scale_y: f32) {
	if h == nil || h.renderer == nil || h.viewport.width <= 0 || h.viewport.height <= 0 {
		return 1, 1
	}
	out_w, out_h: c.int
	if !sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h) || out_w <= 0 || out_h <= 0 {
		return 1, 1
	}
	return f32(out_w) / h.viewport.width, f32(out_h) / h.viewport.height
}

scale_frect :: proc(rect: sdl.FRect, scale_x, scale_y: f32) -> sdl.FRect {
	return {
		x = rect.x * scale_x,
		y = rect.y * scale_y,
		w = rect.w * scale_x,
		h = rect.h * scale_y,
	}
}

// label_is_multiline reports whether a non-editable label's text carries a
// hard line break (LF, CR, or CRLF). Labels without one keep the original
// single-line, centred painting.
label_is_multiline :: proc(text: string) -> bool {
	for i in 0 ..< len(text) {
		if text[i] == '\n' || text[i] == '\r' {
			return true
		}
	}
	return false
}

// label_draw_multiline paints a non-editable label that contains hard line
// breaks. It uses the same top-aligned geometry as a multiline editable field
// (text_edit_multiline_layout: font size, line height, and padding), so a body
// shown read-only lines up with the same body being edited. Each line is
// left-aligned; CRLF and a lone CR count as one break; nothing wraps. Lines
// are clipped by text_box_push_interior_clip, the same interior clip an
// editable field uses, so overflowing text clips identically in both modes.
//
// It paints the text only (the caller paints any box) through the shared
// label_draw routine, which host_draw uses for every read-only label.
label_draw_multiline :: proc(h: ^Host, bounds: dagda.Rect, text: string, scale_x, scale_y: f32) {
	label_draw(h, bounds, text, {box = .None}, scale_x, scale_y)
}

// The built-in colours: what every Dagda app painted before App.palette.
// Field colours stay unset so fields keep deriving their accents from their
// text and background (see editing_field_palette).
LEGACY_PALETTE :: dagda.Palette{
	background     = dagda.Color{22, 25, 32, 255},
	letterbox      = dagda.Color{14, 16, 22, 255},
	sheet          = dagda.Color{26, 31, 42, 255},
	label_text     = dagda.Color{240, 244, 250, 255},
	label_fill     = dagda.Color{31, 36, 47, 255},
	label_border   = dagda.Color{56, 65, 84, 255},
	button_fill    = dagda.Color{52, 108, 194, 255},
	button_hover   = dagda.Color{64, 124, 214, 255},
	button_pressed = dagda.Color{46, 98, 178, 255},
	button_border  = dagda.Color{118, 176, 255, 255},
	button_text    = dagda.Color{248, 250, 255, 255},
	focus_ring     = dagda.Color{255, 206, 84, 255},
}

// host_base_palette is what the window paints with where App.palette says
// nothing. It is the one place a lower layer plugs in: the system
// appearance (#170) supplies its scheme's colours here, so the order is
// explicit App.palette, then the system appearance, then LEGACY_PALETTE.
@(private = "package")
host_base_palette :: proc(h: ^Host) -> dagda.Palette {
	base := LEGACY_PALETTE
	if h == nil {
		return base
	}
	// appearance_palette is LEGACY_PALETTE's colours when the scheme is dark
	// or unknown, so dark and headless captures stay byte-identical.
	ap := appearance_palette(h)
	col :: proc(c: sdl.Color) -> Maybe(dagda.Color) {
		return dagda.Color{c.r, c.g, c.b, c.a}
	}
	base.letterbox = col(ap.letterbox)
	base.sheet = col(ap.canvas_bg)
	base.background = col(ap.window_bg)
	base.label_fill = col(ap.label_bg)
	base.label_border = col(ap.label_border)
	base.label_text = col(ap.label_text)
	// Platform defaults for the button and focus-ring colours the app
	// left unspecified (#171); palette_over still lets an explicit
	// App.palette win. The .Other platform row restates LEGACY_PALETTE,
	// so other platforms' captures stay byte-identical.
	light := h.appearance.initialized && h.appearance.current.color_scheme == .Light
	pd := platform_defaults(host_platform_kind(), light)
	base.button_fill = pd.button_fill
	base.button_hover = pd.button_hover
	base.button_pressed = pd.button_pressed
	base.button_border = pd.button_border
	base.button_text = pd.button_text
	base.focus_ring = pd.focus_ring
	return base
}

// palette_over lays every colour top sets over base.
palette_over :: proc(top, base: dagda.Palette) -> dagda.Palette {
	out := base
	pick :: proc(dst: ^Maybe(dagda.Color), src: Maybe(dagda.Color)) {
		if src != nil {
			dst^ = src
		}
	}
	pick(&out.background, top.background)
	pick(&out.letterbox, top.letterbox)
	pick(&out.sheet, top.sheet)
	pick(&out.label_text, top.label_text)
	pick(&out.label_fill, top.label_fill)
	pick(&out.label_border, top.label_border)
	pick(&out.button_fill, top.button_fill)
	pick(&out.button_hover, top.button_hover)
	pick(&out.button_pressed, top.button_pressed)
	pick(&out.button_border, top.button_border)
	pick(&out.button_text, top.button_text)
	pick(&out.button_disabled_fill, top.button_disabled_fill)
	pick(&out.button_disabled_border, top.button_disabled_border)
	pick(&out.button_disabled_text, top.button_disabled_text)
	pick(&out.focus_ring, top.focus_ring)
	pick(&out.field_text, top.field_text)
	pick(&out.field_background, top.field_background)
	pick(&out.field_caret, top.field_caret)
	pick(&out.field_selection, top.field_selection)
	pick(&out.field_focus_border, top.field_focus_border)
	pick(&out.chrome_bar, top.chrome_bar)
	pick(&out.chrome_surface, top.chrome_surface)
	pick(&out.chrome_border, top.chrome_border)
	pick(&out.chrome_text, top.chrome_text)
	pick(&out.chrome_highlight, top.chrome_highlight)
	pick(&out.chrome_highlight_text, top.chrome_highlight_text)
	pick(&out.accent, top.accent)
	if top.popup_shadow != nil {
		out.popup_shadow = top.popup_shadow // #310
	}
	chrome_surfaces_over(&out, top) // #313
	return out
}

// host_palette is the palette every host paint path reads: App.palette's
// colours over host_base_palette. Read it at paint time, so a palette the
// app rewrites, or a system appearance change, shows on the next frame.
@(private = "package")
host_palette :: proc(h: ^Host) -> dagda.Palette {
	if h != nil && h.paint_memo.active && h.paint_memo.has_palette {
		return h.paint_memo.palette
	}
	p := host_palette_uncached(h)
	if h != nil && h.paint_memo.active {
		h.paint_memo.palette, h.paint_memo.has_palette = p, true
	}
	return p
}

// Paint_Memo holds what a draw pass looks up for every element and cannot
// change during the pass: the palette and chrome colours. paint_memo_begin
// starts one and paint_memo_end drops it (#506).
@(private = "package")
Paint_Memo :: struct {
	active:      bool,
	has_palette: bool,
	has_chrome:  bool,
	palette:     dagda.Palette,
	chrome:      Chrome,
}

@(private = "package")
paint_memo_begin :: proc(h: ^Host) -> (was_active: bool) {
	was_active = h.paint_memo.active
	if !was_active {
		h.paint_memo = {active = true}
	}
	return
}

@(private = "package")
paint_memo_end :: proc(h: ^Host, was_active: bool) {
	if !was_active {
		h.paint_memo = {}
	}
}

@(private = "file")
host_palette_uncached :: proc(h: ^Host) -> dagda.Palette {
	base := host_base_palette(h)
	if h == nil || h.app.palette == nil {
		return base
	}
	return palette_over(h.app.palette^, base)
}

host_draw :: proc(h: ^Host) {
	damage_draw_frame(h)
}

@(private = "package")
host_draw_element_at :: proc(
	h: ^Host,
	el: dagda.Resolved_Element,
	el_index: int,
	output_clip: sdl.Rect,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
	cull: ^Paint_Cull = nil,
) {
	r := h.renderer
	el_bounds := transition_bounds_of(h, el.info.id, el.bounds)
	if cull != nil && !(h.popover.has_tail && el_index >= h.popover.tail_start && el_index < h.popover.tail_end) &&
	   paint_cull_far_outside(cull, el, el_bounds, paint_cull_clip(cull, el, output_clip)) {
		return
	}
	if !prepare_element_paint(h, el, el_index, el_bounds, scale_x, scale_y,
		output_clip, canvas_clip_px, zoom_clip_px) { return }
	el_opacity := transition_opacity_of(h, el.info.id)
	if el_opacity <= 0 { return }
	el_text_scale := frame_text_scale(h.frame, el.zoomed)
	rect := sdl.FRect{
		x = el_bounds.x,
		y = el_bounds.y,
		w = el_bounds.width,
		h = el_bounds.height,
	}
	rect_px := scale_frect(rect, scale_x, scale_y)
	switch el.kind {
	case .Custom:
		custom_paint(h, el, rect_px, scale_x, scale_y, el_opacity)
	case .Rectangle, .Ellipse, .Line, .Image, .Path:
		graphic_draw(h, el, rect_px, scale_x, scale_y, el_opacity)
	case .Frame, .Handle:
		if el.kind == .Frame && graphic_paints_frame(h, el.info.id) {
			// An explicit Graphic stroke (dashed or solid) or backdrop blur
			// replaces the decoration outline for this frame (#240, #443).
			graphic_draw(h, el, rect_px, scale_x, scale_y, el_opacity)
			break
		}
		role: Decoration_Color_Role
		for tint in h.app.decoration_colors {
			if tint.id == el.info.id {
				role = tint.role
				break
			}
		}
		col: sdl.Color
		switch role {
		case .Default:   col = {200, 207, 219, 255}
		case .Selection: col = {118, 176, 255, 255}
		case .Muted:     col = {126, 136, 154, 255}
		}
		col = transition_scale_sdl_alpha(col, el_opacity)
		old_blend: sdl.BlendMode
		if el_opacity < 1 {
			sdl.GetRenderDrawBlendMode(r, &old_blend)
			sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		}
		sdl.SetRenderDrawColor(r, col.r, col.g, col.b, col.a)
		if el.kind == .Frame {
			stroke_rect_snapped(r, rect_px)
		} else {
			side := min(rect.w, rect.h)
			square := scale_frect({rect.x + (rect.w-side)/2, rect.y + (rect.h-side)/2, side, side}, scale_x, scale_y)
			fill_rect_snapped(r, square)
		}
		if el_opacity < 1 {
			sdl.SetRenderDrawBlendMode(r, old_blend)
		}
	case .Label:
		if _, is_text_path := dagda.text_path_of(h.frame, el.info.id); is_text_path {
			_ = draw_text_path(h, el, scale_x, scale_y, el_opacity)
			break
		}
		angle := dagda.rotation_of(h.frame, el.info.id)
		is_edit := text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, el.info.id)
		is_focused := is_edit && h.text_edit.focused && h.text_edit.active_id == el.info.id
		_, has_rich := dagda.styled_text_of(h.frame, el.info.id)
		if angle != 0 && !is_focused && draw_rotated_label(h, el, rect_px, angle, is_edit, scale_x, scale_y, el_opacity) {
			// Painted rotated into offscreen target texture.
		} else if el_opacity < 1 && (is_edit || has_rich) && draw_label_with_opacity(h, el, el_bounds, rect_px, is_edit, is_focused, scale_x, scale_y, el_opacity) {
			// Painted into offscreen target texture with uniform opacity.
		} else if is_edit {
			text_edit_draw(h, el.info.id, el_bounds, el.text, is_focused, scale_x, scale_y)
			if dd, is_dd := dagda.dropdown_of(h.frame, el.info.id); is_dd {
				dropdown_draw_editable_chevron(h, el, dd, scale_x, scale_y)
			}
		} else {
			label_draw(h, el_bounds, el.text, host_label_style_of(h, el.info.id), scale_x, scale_y, el.info.id, true, el_opacity)
		}

	case .Button:
		button_draw(h, el, rect, rect_px, el_text_scale, scale_x, scale_y, el_opacity)
	}

	// Visible focus ring around the keyboard-focused element.
	if focus_ring_visible(&h.focus, el.info.id) {
		ring_col := transition_scale_sdl_alpha(to_sdl_color(host_palette(h).focus_ring.? or_else dagda.Color{255, 206, 84, 255}), el_opacity)
		old_ring_blend: sdl.BlendMode
		if el_opacity < 1 {
			sdl.GetRenderDrawBlendMode(r, &old_ring_blend)
			sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
		}
		// The ring follows the element's own corners, circular or continuous
		// (#441), 3 points outside it; square elements get a square ring.
		ring_corner_style := dagda.Corner_Style.Circular
		ring_radius: f32 = 0
		switch el.kind {
		case .Button:
			if bs, ok := host_button_style_of(h, el.info.id); ok {
				if cr, has_cr := bs.corner_radius.?; has_cr && cr > 0 {
					ring_corner_style = bs.corner_style
					ring_radius = cr
				}
			}
		case .Label:
			if fs, ok := dagda.field_style_of(h.frame, el.info.id); ok {
				if cr, has_cr := dagda.field_style_corner_radius(fs); has_cr && cr > 0 {
					ring_corner_style = fs.corner_style
					ring_radius = cr
				}
			}
		case .Rectangle, .Image, .Frame:
			if g, ok := host_graphic_of(h, el.info.id); ok && g.corner_radius > 0 {
				ring_corner_style = g.corner_style
				ring_radius = g.corner_radius
			}
		case .Custom:
			if layer := custom_layer_of(h, el.info.id); layer != nil && layer.drawing.corner_radius > 0 {
				ring_corner_style = layer.drawing.corner_style
				ring_radius = layer.drawing.corner_radius
			}
		case .Ellipse, .Line, .Handle, .Path:
		}
		if ring_radius > 0 {
			ring_outer := scale_frect(sdl.FRect{x = rect.x - 3, y = rect.y - 3, w = rect.w + 6, h = rect.h + 6}, scale_x, scale_y)
			ring_clip := canvas_outer_rect(ring_outer)
			prev_rc: sdl.Rect
			had_rc := sdl.RenderClipEnabled(r)
			if had_rc {
				sdl.GetRenderClipRect(r, &prev_rc)
				ring_clip = intersect_sdl_rect(ring_clip, prev_rc)
			}
			if ring_clip.w > 0 && ring_clip.h > 0 {
				sdl.SetRenderClipRect(r, &ring_clip)
				ring_blend: sdl.BlendMode
				sdl.GetRenderDrawBlendMode(r, &ring_blend)
				sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
				cs := frame_canvas_scale(h.frame, el.zoomed)
				ring_g := Graphic{
					stroke        = {ring_col.r, ring_col.g, ring_col.b, ring_col.a},
					stroke_width  = 2,
					corner_radius = ring_radius * cs + 3,
					corner_style  = ring_corner_style,
				}
				draw_contour(r, ring_outer, ring_g, false, scale_x, scale_y, ring_clip)
				sdl.SetRenderDrawBlendMode(r, ring_blend)
				text_box_pop_clip(r, prev_rc, had_rc)
			}
		} else {
			sdl.SetRenderDrawColor(r, ring_col.r, ring_col.g, ring_col.b, ring_col.a)
			ring1 := scale_frect(sdl.FRect{x = rect.x - 3, y = rect.y - 3, w = rect.w + 6, h = rect.h + 6}, scale_x, scale_y)
			ring2 := scale_frect(sdl.FRect{x = rect.x - 2, y = rect.y - 2, w = rect.w + 4, h = rect.h + 4}, scale_x, scale_y)
			stroke_rect_snapped(r, ring1)
			stroke_rect_snapped(r, ring2)
		}
		if el_opacity < 1 {
			sdl.SetRenderDrawBlendMode(r, old_ring_blend)
		}
	}
}

host_draw_region :: proc(
	h: ^Host,
	region_clip: sdl.Rect,
	is_partial: bool,
	scale_x, scale_y: f32,
	canvas_clip_px, zoom_clip_px: sdl.Rect,
	only: []int = nil, // element indices to visit, in paint order; nil visits all
) {
	r := h.renderer
	win_trans := host_material_clears_window_background(h)
	force_opaque := !win_trans && (h.material.window_transparent || h.material.transparent)
	if h.frame.has_canvas {
		// Distinct dark letterbox background outside the fitted canvas.
		lb := host_palette(h).letterbox.? or_else dagda.Color{14, 16, 22, 255}
		if win_trans && (h.app.palette == nil || h.app.palette.letterbox == nil) {
			lb = {0, 0, 0, 0}
		} else if force_opaque {
			lb.a = 255
		}
		if is_partial {
			old_blend: sdl.BlendMode
			_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
			_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
			bg_f := sdl.FRect{f32(region_clip.x), f32(region_clip.y), f32(region_clip.w), f32(region_clip.h)}
			if !win_trans || lb.a == 0 || lb.a == 255 {
				sdl.SetRenderDrawColor(r, lb.r, lb.g, lb.b, lb.a)
				fill_rect_snapped(r, bg_f)
			} else {
				sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
				fill_rect_snapped(r, bg_f)
				_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
				sdl.SetRenderDrawColor(r, lb.r, lb.g, lb.b, lb.a)
				fill_rect_snapped(r, bg_f)
			}
			_ = sdl.SetRenderDrawBlendMode(r, old_blend)
		} else if !win_trans || lb.a == 0 || lb.a == 255 {
			sdl.SetRenderDrawColor(r, lb.r, lb.g, lb.b, lb.a)
			sdl.RenderClear(r)
		} else {
			old_blend: sdl.BlendMode
			_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
			sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
			sdl.RenderClear(r)
			_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
			sdl.SetRenderDrawColor(r, lb.r, lb.g, lb.b, lb.a)
			bg_f := sdl.FRect{f32(region_clip.x), f32(region_clip.y), f32(region_clip.w), f32(region_clip.h)}
			fill_rect_snapped(r, bg_f)
			_ = sdl.SetRenderDrawBlendMode(r, old_blend)
		}

		host_set_clip(h, canvas_clip_px)
		eff_canvas := intersect_sdl_rect(canvas_clip_px, region_clip)
		if eff_canvas.w > 0 && eff_canvas.h > 0 {
			sheet := sdl.FRect{
				x = f32(eff_canvas.x),
				y = f32(eff_canvas.y),
				w = f32(eff_canvas.w),
				h = f32(eff_canvas.h),
			}
			sc := host_palette(h).sheet.? or_else dagda.Color{26, 31, 42, 255}
			if win_trans && (h.app.palette == nil || h.app.palette.sheet == nil) {
				sc = {0, 0, 0, 0}
			} else if force_opaque {
				sc.a = 255
			}
			if is_partial || (win_trans && sc.a < 255) {
				old_blend: sdl.BlendMode
				_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
				_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
				if !win_trans || sc.a == 0 || sc.a == 255 {
					sdl.SetRenderDrawColor(r, sc.r, sc.g, sc.b, sc.a)
					fill_rect_snapped(r, sheet)
				} else {
					sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
					fill_rect_snapped(r, sheet)
					_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
					sdl.SetRenderDrawColor(r, sc.r, sc.g, sc.b, sc.a)
					fill_rect_snapped(r, sheet)
				}
				_ = sdl.SetRenderDrawBlendMode(r, old_blend)
			} else {
				sdl.SetRenderDrawColor(r, sc.r, sc.g, sc.b, sc.a)
				fill_rect_snapped(r, sheet)
			}
		}
		host_material_clear_regions(h, region_clip, scale_x, scale_y, canvas_clip_px)
	} else {
		bg := host_palette(h).background.? or_else dagda.Color{22, 25, 32, 255}
		if win_trans && (h.app.palette == nil || h.app.palette.background == nil) {
			bg = {0, 0, 0, 0}
		} else if force_opaque {
			bg.a = 255
		}
		if is_partial {
			old_blend: sdl.BlendMode
			_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
			_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_NONE)
			bg_f := sdl.FRect{f32(region_clip.x), f32(region_clip.y), f32(region_clip.w), f32(region_clip.h)}
			if !win_trans || bg.a == 0 || bg.a == 255 {
				sdl.SetRenderDrawColor(r, bg.r, bg.g, bg.b, bg.a)
				fill_rect_snapped(r, bg_f)
			} else {
				sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
				fill_rect_snapped(r, bg_f)
				_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
				sdl.SetRenderDrawColor(r, bg.r, bg.g, bg.b, bg.a)
				fill_rect_snapped(r, bg_f)
			}
			_ = sdl.SetRenderDrawBlendMode(r, old_blend)
		} else if !win_trans || bg.a == 0 || bg.a == 255 {
			sdl.SetRenderDrawColor(r, bg.r, bg.g, bg.b, bg.a)
			sdl.RenderClear(r)
		} else {
			old_blend: sdl.BlendMode
			_ = sdl.GetRenderDrawBlendMode(r, &old_blend)
			sdl.SetRenderDrawColor(r, 0, 0, 0, 0)
			sdl.RenderClear(r)
			_ = sdl.SetRenderDrawBlendMode(r, sdl.BLENDMODE_BLEND)
			sdl.SetRenderDrawColor(r, bg.r, bg.g, bg.b, bg.a)
			bg_f := sdl.FRect{f32(region_clip.x), f32(region_clip.y), f32(region_clip.w), f32(region_clip.h)}
			fill_rect_snapped(r, bg_f)
			_ = sdl.SetRenderDrawBlendMode(r, old_blend)
		}
		host_material_clear_regions(h, region_clip, scale_x, scale_y, canvas_clip_px)
	}

	when FRAME_PROBE { if probe.active != .None { probe.element_start = sdl.GetTicksNS() } }
	output_clip := region_clip
	pop_entering := h.overlay_motion.popover.active && !h.overlay_motion.popover.exiting && h.overlay_motion.popover.alpha < 0.999
	exit_cursor := 0
	exit_len := len(h.transitions.exiting_order)
	cull := paint_cull_begin(h, scale_x, scale_y)
	only := only
	if only == nil && !pop_entering {
		// A full repaint visits only what can reach the region (#506).
		if visits, ok := paint_index_visits(h, &cull, output_clip); ok {
			// A copy: drawing an element can draw a region again (a backdrop),
			// which reuses the index's list.
			only = make([]int, len(visits), context.temp_allocator)
			copy(only, visits)
		}
	}
	visit_n := only != nil ? len(only) : len(h.frame.elements)
	// Each container's bars paint right after its last element, so later
	// elements (a modal scrim, a dialog) cover them (#517).
	bar_cursor := 0
	for visit in 0 ..< visit_n {
		el_index := only != nil ? only[visit] : visit
		el := h.frame.elements[el_index]
		scroll_draw_bars_upto(h, &bar_cursor, el_index, scale_x, scale_y, canvas_clip_px)
		// Merge-walk exiting elements in snap_z_order so they paint behind
		// live elements declared after them (and always behind an open popover
		// tail) (#438).
		if exit_cursor < exit_len {
			if h.popover.has_tail && el_index == h.popover.tail_start {
				for exit_cursor < exit_len {
					transition_draw_exiting_one(h, h.transitions.exiting_order[exit_cursor], output_clip, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
					exit_cursor += 1
				}
			} else if !(h.popover.has_tail && el_index >= h.popover.tail_start && el_index < h.popover.tail_end) {
				for exit_cursor < exit_len {
					eid := h.transitions.exiting_order[exit_cursor]
					tr, ok := h.transitions.tracks[eid]
					if ok && tr.snap_z_order > el_index {
						break
					}
					transition_draw_exiting_one(h, eid, output_clip, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
					exit_cursor += 1
				}
			}
		}
		if pop_entering && h.popover.has_tail && el_index >= h.popover.tail_start && el_index < h.popover.tail_end {
			if el_index == h.popover.tail_start {
				if pe := popover_entry(h); pe != nil {
					_ = overlay_fade_draw_entering(h, &h.overlay_motion.popover, pe.bounds, scale_x, scale_y, overlay_draw_popover_cb, 0)
				}
			}
			continue
		}
		when FRAME_PROBE {
			if probe.active != .None {
				probe.visited += 1
				if el.info.id == 1 { probe.id1_start = sdl.GetTicksNS() }
			}
		}
		host_draw_element_at(h, el, el_index, output_clip, scale_x, scale_y, canvas_clip_px, zoom_clip_px, &cull)
		when FRAME_PROBE { if probe.active != .None && el.info.id == 1 { probe.id1_ns += sdl.GetTicksNS()-probe.id1_start } }
	}
	for exit_cursor < exit_len {
		transition_draw_exiting_one(h, h.transitions.exiting_order[exit_cursor], output_clip, scale_x, scale_y, canvas_clip_px, zoom_clip_px)
		exit_cursor += 1
	}
	overlay_fade_draw_exiting(h, &h.overlay_motion.popover)
	if h.frame.has_canvas && (h.frame.has_zoom || len(h.frame.scroll_containers) > 0 || h.popover.has_tail) {
		host_set_clip(h, canvas_clip_px)
	} else if !h.frame.has_canvas && (len(h.frame.scroll_containers) > 0 || h.popover.has_tail) {
		host_reset_clip(h)
	}
	scroll_draw_bars_upto(h, &bar_cursor, max(int), scale_x, scale_y, canvas_clip_px)
	when FRAME_PROBE { if probe.active != .None { probe.element_ns += sdl.GetTicksNS()-probe.element_start } }

	menu_draw_context_outline(h, scale_x, scale_y)
	if h.frame.has_canvas {
		host_reset_clip(h)
	}
	menu_draw(h, scale_x, scale_y)
	keytips_draw(h, scale_x, scale_y)
	control_popup_draw(h, scale_x, scale_y)
	tooltip_draw(h, scale_x, scale_y)
	palette_draw(h, scale_x, scale_y)
	inspector_draw(h, scale_x, scale_y)
}

host_present :: proc(h: ^Host) -> bool {
	ok := host_render(h)
	if ok && h.app.on_present != nil {
		h.app.on_present(h.app.user_data)
	}
	return ok
}

host_save_screenshot :: proc(h: ^Host, path: string) -> bool {
	surface := sdl.RenderReadPixels(h.renderer, nil)
	if surface == nil {
		fmt.eprintf("SDL_RenderReadPixels failed: %s\n", sdl.GetError())
		return false
	}
	defer sdl.DestroySurface(surface)
	cpath := strings.clone_to_cstring(path)
	defer delete(cpath)
	if !sdl.SavePNG(surface, cpath) {
		fmt.eprintf("SDL_SavePNG(%q) failed: %s\n", path, sdl.GetError())
		return false
	}
	return true
}

host_render :: proc(h: ^Host, screenshot_path := "") -> bool {
	ok, draw_ns := host_render_draw(h, screenshot_path)
	return host_render_submit(h, draw_ns, ok)
}

// host_render_draw draws the frame into the backbuffer and syncs the window
// state the frame implies (title bar, materials, IME area) without
// presenting it; host_render_submit presents it. present_pace_present runs
// them apart to hold back a present while serving events.
@(private = "package")
host_render_draw :: proc(h: ^Host, screenshot_path := "") -> (ok: bool, draw_ns: u64) {
	draw_start := sdl.GetTicksNS()
	when FRAME_PROBE { if probe.active != .None { probe.draw_start = draw_start } }
	title_bar_color_sync(h)
	material_sync(h)
	host_draw(h)
	text_edit_update_ime_area(&h.text_edit, h.window, &h.font, h.frame, h.app.text_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
	edit_trace_frame(h)
	ok = true
	if len(screenshot_path) > 0 {
		ok = host_save_screenshot(h, screenshot_path)
	}
	h.needs_redraw = false
	draw_ns = sdl.GetTicksNS() - draw_start
	return
}

@(private = "package")
// draw_ns is how long drawing took. A frame present_pace_present held back
// is presented later, so the time from the draw to the present includes the
// wait for the refresh interval; perf reports only the drawing.
host_render_submit :: proc(h: ^Host, draw_ns: u64, drawn_ok: bool) -> bool {
	ok := drawn_ok
	present_start := sdl.GetTicksNS()
	when FRAME_PROBE {
		if probe.active != .None {
			probe.painted += 1
			probe.cpu_start = probe_cpu_ns()
			probe.submit_start = present_start
		}
	}
	ok = sdl.RenderPresent(h.renderer) && ok
	present_end := sdl.GetTicksNS()
	if h.present_pace.enabled {
		h.present_pace.last_ns = present_end
	}
	perf_finish_present(h, draw_ns, present_end - present_start)
	when ODIN_TEST {
		sync.atomic_add(&test_present_count, 1)
	}
	when FRAME_PROBE {
		probe_work.frames += 1
		if probe.active != .None { probe_finish(h, ok) }
	}
	h.present_pace.pending = false
	return ok
}

push_sdl_button_clicks :: proc(window: ^sdl.Window, x, y: f32, down: bool, button: u8, clicks: u8, which: sdl.MouseID = 0) -> bool {
	win_id := sdl.GetWindowID(window)
	ev: sdl.Event
	ev.type = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP
	ev.button.windowID = win_id
	ev.button.which = which
	ev.button.button = button
	ev.button.down = down
	ev.button.clicks = clicks
	// Window coordinates, as SDL delivers real input (#435).
	ev.button.x, ev.button.y = window_point_from_logical(window, x, y)
	return sdl.PushEvent(&ev)
}

push_sdl_button_kind :: proc(window: ^sdl.Window, x, y: f32, down: bool, button: u8) -> bool {
	return push_sdl_button_clicks(window, x, y, down, button, 1)
}

push_sdl_button :: proc(window: ^sdl.Window, x, y: f32, down: bool) -> bool {
	return push_sdl_button_kind(window, x, y, down, sdl.BUTTON_LEFT)
}

// push_sdl_click injects a real mouse button down + up pair into SDL3's event
// queue so automated tests exercise the exact SDL pointer input path.
push_sdl_click :: proc(window: ^sdl.Window, x, y: f32) -> bool {
	if !push_sdl_button(window, x, y, true) {
		return false
	}
	return push_sdl_button(window, x, y, false)
}

// push_sdl_double_click injects a native two-click sequence (clicks=1 down/up
// followed by clicks=2 down/up) into SDL3's event queue.
push_sdl_double_click :: proc(window: ^sdl.Window, x, y: f32) -> bool {
	if !push_sdl_button_clicks(window, x, y, true, sdl.BUTTON_LEFT, 1) {
		return false
	}
	if !push_sdl_button_clicks(window, x, y, false, sdl.BUTTON_LEFT, 1) {
		return false
	}
	if !push_sdl_button_clicks(window, x, y, true, sdl.BUTTON_LEFT, 2) {
		return false
	}
	return push_sdl_button_clicks(window, x, y, false, sdl.BUTTON_LEFT, 2)
}

// push_sdl_triple_click injects a native three-click sequence (clicks=1, 2, 3
// down/up) into SDL3's event queue.
push_sdl_triple_click :: proc(window: ^sdl.Window, x, y: f32) -> bool {
	for c in u8(1) ..= 3 {
		if !push_sdl_button_clicks(window, x, y, true, sdl.BUTTON_LEFT, c) {
			return false
		}
		if !push_sdl_button_clicks(window, x, y, false, sdl.BUTTON_LEFT, c) {
			return false
		}
	}
	return true
}

push_sdl_right_click :: proc(window: ^sdl.Window, x, y: f32) -> bool {
	if !push_sdl_button_kind(window, x, y, true, sdl.BUTTON_RIGHT) {
		return false
	}
	return push_sdl_button_kind(window, x, y, false, sdl.BUTTON_RIGHT)
}

@(private = "package")
modifier_keycode :: proc(m: Key_Mod) -> (sdl.Keycode, sdl.Keymod) {
	switch m {
	case .Shift: return sdl.K_LSHIFT, sdl.KMOD_LSHIFT
	case .Ctrl:  return sdl.K_LCTRL, sdl.KMOD_LCTRL
	case .Alt:   return sdl.K_LALT, sdl.KMOD_LALT
	case .GUI:   return sdl.K_LGUI, sdl.KMOD_LGUI
	}
	return 0, {}
}

// push_sdl_modifier_key injects one real left modifier key event; mod is the
// whole modifier state after it, as SDL reports on its own key events.
@(private = "package")
push_sdl_modifier_key :: proc(window: ^sdl.Window, m: Key_Mod, down: bool, mod: sdl.Keymod) -> bool {
	key, _ := modifier_keycode(m)
	ev: sdl.Event
	ev.type = down ? .KEY_DOWN : .KEY_UP
	ev.key.windowID = sdl.GetWindowID(window)
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = down
	return sdl.PushEvent(&ev)
}

// push_sdl_modifiers injects key-down (down=true, in Shift, Ctrl, Alt, Gui
// order) or key-up (reverse order) events for every modifier in mods.
@(private = "package")
push_sdl_modifiers :: proc(window: ^sdl.Window, mods: Key_Mods, down: bool) -> bool {
	held: sdl.Keymod
	if !down {
		for m in mods { _, km := modifier_keycode(m); held += km }
	}
	order := [4]Key_Mod{.Shift, .Ctrl, .Alt, .GUI}
	for i in 0 ..< len(order) {
		m := down ? order[i] : order[len(order) - 1 - i]
		if m not_in mods { continue }
		_, km := modifier_keycode(m)
		if down { held += km } else { held -= km }
		if !push_sdl_modifier_key(window, m, down, held) {
			return false
		}
	}
	return true
}

// parse_pointer_modifiers reads "shift", "ctrl+shift", "cmd+alt" and so on
// (#259). "primary" is Cmd on macOS and Ctrl elsewhere; "cmd", "gui",
// "super" and "meta" all name Gui; "option" names Alt.
parse_pointer_modifiers :: proc(names: string) -> (mods: Key_Mods, ok: bool) {
	if len(names) == 0 || names[0] == '+' || names[len(names) - 1] == '+' || strings.contains(names, "++") {
		return {}, false
	}
	rest := names
	for tok in strings.split_iterator(&rest, "+") {
		m: Key_Mod
		switch tok {
		case "shift":                         m = .Shift
		case "ctrl", "control":               m = .Ctrl
		case "alt", "option":                 m = .Alt
		case "cmd", "gui", "super", "meta":   m = .GUI
		case "primary":                       m = ODIN_OS == .Darwin ? .GUI : .Ctrl
		case:                                 return {}, false
		}
		if m in mods {
			return {}, false
		}
		mods += {m}
	}
	return mods, true
}

// Injected clicks with modifiers (#259) carry them on their own mouse
// events, in the mouse instance ID: SCOPED_MODS_MOUSE_ID plus the Key_Mods
// bits. They hold for that gesture only and never touch the modifier keys
// the host tracks, so a driver's Ctrl+click cannot release (or press) a key
// someone at the keyboard or control-stdin "hold" is holding, and a click
// that fails part way leaves no modifier behind. SDL assigns real mice small
// instance IDs and reserves the top two values for touch and pen.
@(private = "package")
SCOPED_MODS_MOUSE_ID :: sdl.MouseID(0x4D4F_4400)
@(private = "package")
SCOPED_MODS_EXACT_WHEEL_BIT :: sdl.MouseID(0x80)

@(private = "package")
scoped_mods_mouse_id :: proc(mods: Key_Mods) -> sdl.MouseID {
	return SCOPED_MODS_MOUSE_ID | sdl.MouseID(transmute(u8)mods)
}

@(private = "package")
is_exact_wheel_event :: proc(which: sdl.MouseID) -> bool {
	return (which & ~sdl.MouseID(0xFF)) == SCOPED_MODS_MOUSE_ID && (which & SCOPED_MODS_EXACT_WHEEL_BIT) != 0
}

// scoped_pointer_modifiers reads the modifiers an injected click carries.
@(private = "package")
scoped_pointer_modifiers :: proc(which: sdl.MouseID) -> Key_Mods {
	if which & ~sdl.MouseID(0xFF) != SCOPED_MODS_MOUSE_ID {
		return {}
	}
	return transmute(Key_Mods)u8(which & 0x0F)
}

// push_sdl_wheel injects a MOUSE_WHEEL event at logical window coordinates
// (x, y) with fractional deltas (dx, dy), optional scoped modifiers
// (SCOPED_MODS_MOUSE_ID), and optional flipped direction (#283).
push_sdl_wheel :: proc(window: ^sdl.Window, x, y, dx, dy: f32, mods: Key_Mods = {}, flipped := false) -> bool {
	if window == nil {
		return false
	}
	ev: sdl.Event
	ev.type = .MOUSE_WHEEL
	ev.wheel.windowID = sdl.GetWindowID(window)
	ev.wheel.which = SCOPED_MODS_MOUSE_ID | SCOPED_MODS_EXACT_WHEEL_BIT | sdl.MouseID(transmute(u8)mods)
	ev.wheel.x = dx
	ev.wheel.y = dy
	ev.wheel.mouse_x, ev.wheel.mouse_y = window_point_from_logical(window, x, y)
	ev.wheel.direction = flipped ? .FLIPPED : .NORMAL
	return sdl.PushEvent(&ev)
}

// push_sdl_modified_click injects a left click (or a native two-click
// double-click) whose press carries mods for its gesture only (see
// SCOPED_MODS_MOUSE_ID). With no mods it is an ordinary click.
push_sdl_modified_click :: proc(window: ^sdl.Window, x, y: f32, mods: Key_Mods, double := false) -> bool {
	which := mods == {} ? sdl.MouseID(0) : scoped_mods_mouse_id(mods)
	for clicks in u8(1) ..= (double ? 2 : 1) {
		if !push_sdl_button_clicks(window, x, y, true, sdl.BUTTON_LEFT, clicks, which) {
			return false
		}
		if !push_sdl_button_clicks(window, x, y, false, sdl.BUTTON_LEFT, clicks, which) {
			return false
		}
	}
	return true
}

// parse_control_modified_click splits "MODS+click X Y" or
// "MODS+double-click X Y" into its verb, modifiers and coordinate text.
@(private = "package")
parse_control_modified_click :: proc(line: string) -> (verb: string, mods: Key_Mods, rest: string, ok: bool) {
	sp := strings.index_byte(line, ' ')
	if sp < 0 {
		return
	}
	head := line[:sp]
	for v in ([2]string{"click", "double-click"}) {
		suffix := fmt.tprintf("+%s", v)
		if strings.has_suffix(head, suffix) && len(head) > len(suffix) {
			m, mods_ok := parse_pointer_modifiers(head[:len(head) - len(suffix)])
			if !mods_ok {
				return
			}
			return v, m, line[sp + 1:], true
		}
	}
	return
}

push_sdl_hover :: proc(window: ^sdl.Window, x, y: f32) -> bool {
	win_id := sdl.GetWindowID(window)
	motion: sdl.Event
	motion.type = .MOUSE_MOTION
	motion.motion.windowID = win_id
	motion.motion.x, motion.motion.y = window_point_from_logical(window, x, y)
	return sdl.PushEvent(&motion)
}

parse_menu_shortcut_control_key :: proc(name: string) -> (key: sdl.Keycode, mod: sdl.Keymod, repeat_key: bool, ok: bool) {
	if len(name) < 3 {
		return 0, {}, false, false
	}
	parts_count := 0
	has_chord_mod := false
	seen_key := false
	start := 0
	for i := 0; i <= len(name); i += 1 {
		if i < len(name) && name[i] != '+' {
			continue
		}
		tok := name[start:i]
		start = i + 1
		if len(tok) == 0 {
			return 0, {}, false, false
		}
		parts_count += 1
		if seen_key {
			if tok == "repeat" && !repeat_key && i == len(name) {
				repeat_key = true
				continue
			}
			return 0, {}, false, false
		}
		switch tok {
		case "ctrl":
			mod |= sdl.KMOD_LCTRL
			has_chord_mod = true
		case "cmd", "super":
			mod |= sdl.KMOD_LGUI
			has_chord_mod = true
		case "primary":
			when ODIN_OS == .Darwin {
				mod |= sdl.KMOD_LGUI
			} else {
				mod |= sdl.KMOD_LCTRL
			}
			has_chord_mod = true
		case "shift":
			mod |= sdl.KMOD_LSHIFT
		case "alt":
			mod |= sdl.KMOD_LALT
		case "p":
			key = sdl.K_P
			seen_key = true
		case "s":
			key = sdl.K_S
			seen_key = true
		case "f":
			key = sdl.K_F
			seen_key = true
		case "n":
			key = sdl.K_N
			seen_key = true
		case "o":
			key = sdl.K_O
			seen_key = true
		case "b":
			key = sdl.K_B
			seen_key = true
		case "i":
			key = sdl.K_I
			seen_key = true
		case "u":
			key = sdl.K_U
			seen_key = true
		case:
			return 0, {}, false, false
		}
	}
	if !seen_key || !has_chord_mod || parts_count < 2 {
		return 0, {}, false, false
	}
	return key, mod, repeat_key, true
}

// parse_editing_control_key parses an editing chord name not in
// push_sdl_key's table: modifiers joined by '+' (ctrl, shift, alt, cmd or
// super, primary = Ctrl or Command on macOS, word or paragraph = Ctrl or
// Option on macOS) before one of left, right, up, down, home, end, backspace
// or delete, and an optional trailing +repeat. Examples: ctrl+shift+left,
// word+backspace, primary+end, paragraph+shift+down.
@(private = "package")
parse_editing_control_key :: proc(name: string) -> (key: sdl.Keycode, mod: sdl.Keymod, repeat_key: bool, ok: bool) {
	seen_key := false
	start := 0
	for i := 0; i <= len(name); i += 1 {
		if i < len(name) && name[i] != '+' {
			continue
		}
		tok := name[start:i]
		start = i + 1
		if len(tok) == 0 {
			return 0, {}, false, false
		}
		if seen_key {
			if tok == "repeat" && !repeat_key && i == len(name) {
				repeat_key = true
				continue
			}
			return 0, {}, false, false
		}
		switch tok {
		case "ctrl":           mod |= sdl.KMOD_LCTRL
		case "shift":          mod |= sdl.KMOD_LSHIFT
		case "alt", "option":  mod |= sdl.KMOD_LALT
		case "cmd", "super":   mod |= sdl.KMOD_LGUI
		case "primary":
			when ODIN_OS == .Darwin {
				mod |= sdl.KMOD_LGUI
			} else {
				mod |= sdl.KMOD_LCTRL
			}
		case "word", "paragraph":
			when ODIN_OS == .Darwin {
				mod |= sdl.KMOD_LALT
			} else {
				mod |= sdl.KMOD_LCTRL
			}
		case "left":      key, seen_key = sdl.K_LEFT, true
		case "right":     key, seen_key = sdl.K_RIGHT, true
		case "up":        key, seen_key = sdl.K_UP, true
		case "down":      key, seen_key = sdl.K_DOWN, true
		case "home":      key, seen_key = sdl.K_HOME, true
		case "end":       key, seen_key = sdl.K_END, true
		case "backspace": key, seen_key = sdl.K_BACKSPACE, true
		case "delete":    key, seen_key = sdl.K_DELETE, true
		case:
			return 0, {}, false, false
		}
	}
	return key, mod, repeat_key, seen_key
}

push_sdl_key :: proc(window: ^sdl.Window, name: string) -> bool {
	win_id := sdl.GetWindowID(window)
	key: sdl.Keycode
	mod: sdl.Keymod
	repeat_key := false
	switch name {
	case "tab":
		key = sdl.K_TAB
	case "shift+tab":
		key = sdl.K_TAB
		mod = sdl.KMOD_LSHIFT
	case "enter":
		key = sdl.K_RETURN
	case "kp_enter":
		key = sdl.K_KP_ENTER
	case "space":
		key = sdl.K_SPACE
	case "escape":
		key = sdl.K_ESCAPE
	case "left":
		key = sdl.K_LEFT
	case "right":
		key = sdl.K_RIGHT
	case "up":
		key = sdl.K_UP
	case "up+repeat":
		key = sdl.K_UP
		repeat_key = true
	case "down":
		key = sdl.K_DOWN
	case "down+repeat":
		key = sdl.K_DOWN
		repeat_key = true
	case "shift+left":
		key = sdl.K_LEFT
		mod = sdl.KMOD_LSHIFT
	case "shift+right":
		key = sdl.K_RIGHT
		mod = sdl.KMOD_LSHIFT
	case "shift+up":
		key = sdl.K_UP
		mod = sdl.KMOD_LSHIFT
	case "shift+down":
		key = sdl.K_DOWN
		mod = sdl.KMOD_LSHIFT
	case "ctrl+up":
		key = sdl.K_UP
		mod = sdl.KMOD_LCTRL
	case "alt+down":
		key = sdl.K_DOWN
		mod = sdl.KMOD_LALT
	case "alt+up":
		key = sdl.K_UP
		mod = sdl.KMOD_LALT
	case "f4":
		key = sdl.K_F4
	case "pageup":
		key = sdl.K_PAGEUP
	case "pagedown":
		key = sdl.K_PAGEDOWN
	case "home":
		key = sdl.K_HOME
	case "end":
		key = sdl.K_END
	case "shift+home":
		key = sdl.K_HOME
		mod = sdl.KMOD_LSHIFT
	case "shift+end":
		key = sdl.K_END
		mod = sdl.KMOD_LSHIFT
	case "backspace":
		key = sdl.K_BACKSPACE
	case "delete":
		key = sdl.K_DELETE
	case "delete+repeat":
		key = sdl.K_DELETE
		repeat_key = true
	case "ctrl+delete":
		key = sdl.K_DELETE
		mod = sdl.KMOD_LCTRL
	case "ctrl+a":
		key = sdl.K_A
		mod = sdl.KMOD_LCTRL
	case "ctrl+c":
		key = sdl.K_C
		mod = sdl.KMOD_LCTRL
	case "ctrl+x":
		key = sdl.K_X
		mod = sdl.KMOD_LCTRL
	case "ctrl+x+repeat":
		key = sdl.K_X
		mod = sdl.KMOD_LCTRL
		repeat_key = true
	case "ctrl+v":
		key = sdl.K_V
		mod = sdl.KMOD_LCTRL
	case "ctrl+y":
		key = sdl.K_Y
		mod = sdl.KMOD_LCTRL
	case "ctrl+z":
		key = sdl.K_Z
		mod = sdl.KMOD_LCTRL
	case "cmd+a":
		key = sdl.K_A
		mod = sdl.KMOD_LGUI
	case "cmd+c":
		key = sdl.K_C
		mod = sdl.KMOD_LGUI
	case "cmd+x":
		key = sdl.K_X
		mod = sdl.KMOD_LGUI
	case "cmd+v":
		key = sdl.K_V
		mod = sdl.KMOD_LGUI
	case "cmd+z":
		key = sdl.K_Z
		mod = sdl.KMOD_LGUI
	case "cmd+shift+z":
		key = sdl.K_Z
		mod = sdl.KMOD_LGUI | sdl.KMOD_LSHIFT
	case "cmd+z+repeat":
		key = sdl.K_Z
		mod = sdl.KMOD_LGUI
		repeat_key = true
	case "ctrl+shift+z":
		key = sdl.K_Z
		mod = sdl.KMOD_LCTRL | sdl.KMOD_LSHIFT
	case "ctrl+super+z":
		key = sdl.K_Z
		mod = sdl.KMOD_LCTRL | sdl.KMOD_LGUI
	case "ctrl+z+repeat":
		key = sdl.K_Z
		mod = sdl.KMOD_LCTRL
		repeat_key = true
	case "f10":
		key = sdl.K_F10
	case "shift+f10":
		key = sdl.K_F10
		mod = sdl.KMOD_LSHIFT
	case "menu":
		key = sdl.K_APPLICATION
	case "alt", "lalt":
		key = sdl.K_LALT
		mod = sdl.KMOD_LALT
	case "ralt":
		key = sdl.K_RALT
		mod = sdl.KMOD_RALT
	case:
		if strings.has_prefix(name, "alt+") && len(name) == 5 {
			ch := ascii_lower(name[4])
			if ch >= 'a' && ch <= 'z' {
				key = sdl.Keycode(u32(sdl.K_A) + u32(ch - 'a'))
				mod = sdl.KMOD_LALT
			} else {
				return false
			}
		} else if sc_key, sc_mod, sc_repeat, sc_ok := parse_menu_shortcut_control_key(name); sc_ok {
			key = sc_key
			mod = sc_mod
			repeat_key = sc_repeat
		} else if ed_key, ed_mod, ed_repeat, ed_ok := parse_editing_control_key(name); ed_ok {
			key = ed_key
			mod = ed_mod
			repeat_key = ed_repeat
		} else if km_key, km_mod, km_repeat, km_ok := parse_keymap_control_key(name); km_ok {
			// Any keystroke a keymap can name (#178): "ctrl+k", "f6",
			// "primary+shift+s", "alt+up+repeat".
			key = km_key
			mod = km_mod
			repeat_key = km_repeat
		} else {
			return false
		}
	}

	down: sdl.Event
	down.type = .KEY_DOWN
	down.key.windowID = win_id
	down.key.key = key
	down.key.mod = mod
	down.key.down = true
	down.key.repeat = repeat_key
	if !sdl.PushEvent(&down) {
		return false
	}

	up: sdl.Event
	up.type = .KEY_UP
	up.key.windowID = win_id
	up.key.key = key
	up.key.mod = (key == sdl.K_LALT || key == sdl.K_RALT) ? {} : mod
	up.key.down = false
	return sdl.PushEvent(&up)
}

decode_control_escapes :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\\' && i + 1 < len(s) {
			switch s[i + 1] {
			case 'n':
				strings.write_byte(&b, '\n')
				i += 1
				continue
			case 'r':
				strings.write_byte(&b, '\r')
				i += 1
				continue
			case '\\':
				strings.write_byte(&b, '\\')
				i += 1
				continue
			}
		}
		strings.write_byte(&b, s[i])
	}
	return strings.to_string(b)
}

poll_control_stdin :: proc(
	h: ^Host,
	in_buf: ^[dynamic]u8,
	running: ^bool,
	exit_code: ^int,
) {
	tmp: [1024]u8
	n := platform_read_stdin_nonblocking(tmp[:])
	if n <= 0 {
		return
	}
	append(in_buf, ..tmp[:n])
	poll_control_stdin_lines(h, in_buf, running, exit_code)
}

@(private = "package")
poll_control_stdin_lines :: proc(
	h: ^Host,
	in_buf: ^[dynamic]u8,
	running: ^bool,
	exit_code: ^int,
) {
	for {
		nl := -1
		for j in 0 ..< len(in_buf^) {
			if in_buf^[j] == '\n' {
				nl = j
				break
			}
		}
		if nl < 0 {
			break
		}
		line_end := nl
		if line_end > 0 && in_buf^[line_end - 1] == '\r' {
			line_end -= 1
		}
		line := strings.clone(string(in_buf^[:line_end]))
		defer delete(line)

		remaining := len(in_buf^) - (nl + 1)
		if remaining > 0 {
			copy(in_buf^[:remaining], in_buf^[nl + 1:])
		}
		resize(in_buf, remaining)

		when FRAME_PROBE { if probe_control(h, line) { continue } }
		if strings.has_prefix(line, "click ") {
			rest := line[len("click "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_click(h.window, x, y) {
					fmt.printf("CONTROL_OK click %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid click")
					_ = os.flush(os.stdout)
				}
			}
		} else if strings.has_prefix(line, "double-click ") {
			rest := line[len("double-click "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_double_click(h.window, x, y) {
					fmt.printf("CONTROL_OK double-click %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid double-click")
					_ = os.flush(os.stdout)
				}
			}
		} else if strings.has_prefix(line, "triple-click ") {
			rest := line[len("triple-click "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_triple_click(h.window, x, y) {
					fmt.printf("CONTROL_OK triple-click %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid triple-click")
					_ = os.flush(os.stdout)
				}
			}
		} else if strings.has_prefix(line, "right-click ") {
			rest := line[len("right-click "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_right_click(h.window, x, y) {
					fmt.printf("CONTROL_OK right-click %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid right-click")
					_ = os.flush(os.stdout)
				}
			}
		} else if verb, mods, rest, is_mod_click := parse_control_modified_click(line); is_mod_click {
			// shift+click, ctrl+click, cmd+click, ctrl+shift+click,
			// ctrl+double-click ... X Y (#259): a real click whose own mouse
			// events carry the modifiers for that gesture only
			// (SCOPED_MODS_MOUSE_ID). No key events: keys held with
			// "hold" stay held.
			sp := strings.index_byte(rest, ' ')
			x, ok_x := strconv.parse_f32(sp >= 0 ? rest[:sp] : "")
			y, ok_y := strconv.parse_f32(sp >= 0 ? rest[sp + 1:] : "")
			if sp >= 0 && ok_x && ok_y && push_sdl_modified_click(h.window, x, y, mods, verb == "double-click") {
				fmt.printf("CONTROL_OK %s %.2f %.2f\n", line[:len(line) - len(rest) - 1], x, y)
				_ = os.flush(os.stdout)
			} else {
				fmt.printf("CONTROL_ERR invalid %s\n", line[:len(line) - len(rest) - 1])
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "hold ") || strings.has_prefix(line, "release ") {
			// hold MODS / release MODS (#259): real modifier key-downs or
			// key-ups, for modified drags built from down, move and up.
			is_hold := strings.has_prefix(line, "hold ")
			names := strings.trim_space(line[is_hold ? len("hold ") : len("release "):])
			mods, ok_mods := parse_pointer_modifiers(names)
			if ok_mods && push_sdl_modifiers(h.window, mods, is_hold) {
				fmt.printf("CONTROL_OK %s %s\n", is_hold ? "hold" : "release", names)
				_ = os.flush(os.stdout)
			} else {
				fmt.printf("CONTROL_ERR invalid %s\n", is_hold ? "hold" : "release")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "hover ") || strings.has_prefix(line, "move ") {
			is_move := strings.has_prefix(line, "move ")
			rest := is_move ? line[len("move "):] : line[len("hover "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_hover(h.window, x, y) {
					fmt.printf("CONTROL_OK %s %.2f %.2f\n", is_move ? "move" : "hover", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid move")
					_ = os.flush(os.stdout)
				}
			}
		} else if line == "leave" {
			if push_sdl_mouse_leave(h.window) {
				fmt.println("CONTROL_OK leave")
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR leave failed")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "down ") {
			rest := line[len("down "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_button(h.window, x, y, true) {
					fmt.printf("CONTROL_OK down %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid down")
					_ = os.flush(os.stdout)
				}
			}
		} else if strings.has_prefix(line, "up ") {
			rest := line[len("up "):]
			sp := strings.index_byte(rest, ' ')
			if sp >= 0 {
				x, ok_x := strconv.parse_f32(rest[:sp])
				y, ok_y := strconv.parse_f32(rest[sp + 1:])
				if ok_x && ok_y && push_sdl_button(h.window, x, y, false) {
					fmt.printf("CONTROL_OK up %.2f %.2f\n", x, y)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR invalid up")
					_ = os.flush(os.stdout)
				}
			}
		} else if strings.has_prefix(line, "preedit ") {
			text := line[len("preedit "):]
			if push_sdl_preedit(h, text) {
				fmt.printf("CONTROL_OK preedit %s\n", text)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR preedit failed")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "clipboard-file ") {
			rest := strings.trim_space(line[len("clipboard-file "):])
			sp := strings.index_byte(rest, ' ')
			if sp <= 0 {
				fmt.println("CONTROL_ERR invalid clipboard-file")
				_ = os.flush(os.stdout)
			} else {
				mime := rest[:sp]
				path := strings.trim_left_space(rest[sp + 1:])
				if len(path) == 0 {
					fmt.println("CONTROL_ERR invalid clipboard-file")
					_ = os.flush(os.stdout)
				} else if data, read_err := os.read_entire_file(path, context.allocator); read_err != nil {
					fmt.println("CONTROL_ERR clipboard-file read failed")
					_ = os.flush(os.stdout)
				} else {
					defer delete(data)
					if clipboard_set_data(h.clipboard, mime, data) {
						fmt.printf("CONTROL_OK clipboard-file %s %d\n", mime, len(data))
						_ = os.flush(os.stdout)
					} else {
						fmt.println("CONTROL_ERR clipboard-file failed")
						_ = os.flush(os.stdout)
					}
				}
			}
		} else if strings.has_prefix(line, "clipboard ") {
			decoded := decode_control_escapes(line[len("clipboard "):])
			defer delete(decoded)
			if clipboard_set(h.clipboard, decoded) {
				fmt.println("CONTROL_OK clipboard")
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR clipboard failed")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "advance ") {
			dt_ms, ok_dt := strconv.parse_f32(strings.trim_space(line[len("advance "):]))
			if ok_dt && !math.is_nan(dt_ms) && !math.is_inf(dt_ms) && dt_ms >= 0 {
				if h.clock.driven {
					_, _, _, _, adv_failed := host_clock_advance(h, u64(dt_ms))
					if adv_failed {
						exit_code^ = 1
						running^ = false
					}
				} else {
					_ = transition_advance(h, dt_ms)
					_ = host_render(h)
				}
				fmt.printf("CONTROL_OK advance %.2f\n", dt_ms)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid advance")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "reduced-motion ") {
			mode := strings.trim_space(line[len("reduced-motion "):])
			ok_mode := true
			switch mode {
			case "on":   h.reduced_motion_override = .On
			case "off":  h.reduced_motion_override = .Off
			case "auto": h.reduced_motion_override = .Auto
			case:        ok_mode = false
			}
			if ok_mode {
				if host_reduced_motion(h) {
					_ = transition_advance(h, 0)
					image_anim_apply_reduced_motion(h)
					_ = host_render(h)
				}
				fmt.printf("CONTROL_OK reduced-motion %s\n", mode)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid reduced-motion")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "drop ") {
			x, y, path, ok_drop := parse_control_drop(line[len("drop "):])
			if ok_drop && push_sdl_file_drop(h, x, y, path) {
				fmt.printf("CONTROL_OK drop %.2f %.2f\n", x, y)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid drop")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "text ") {
			text := line[len("text "):]
			if push_sdl_text_input(h, text) {
				fmt.printf("CONTROL_OK text %s\n", text)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR text failed")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "key ") {
			name := line[len("key "):]
			if push_sdl_key(h.window, name) {
				fmt.printf("CONTROL_OK key %s\n", name)
				_ = os.flush(os.stdout)
			} else {
				fmt.printf("CONTROL_ERR invalid key %s\n", name)
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "resize ") {
			w, ht, ok_size := parse_size_arg(line[len("resize "):])
			if ok_size {
				set_window_logical_size(h.window, w, ht)
				_ = sdl.SyncWindow(h.window)
				if !host_rebuild_frame(h) {
					fmt.println("CONTROL_ERR resize rebuild failed")
					_ = os.flush(os.stdout)
					exit_code^ = 1
					running^ = false
					break
				}
				_ = host_render(h)
				fmt.printf("CONTROL_OK resize %dx%d\n", w, ht)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid resize")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "appearance ") {
			changed, ok_ap := appearance_apply_control_line(h, line[len("appearance "):])
			if !ok_ap {
				fmt.println("CONTROL_ERR invalid appearance")
				_ = os.flush(os.stdout)
			} else {
				if changed {
					if !host_rebuild_frame(h) {
						fmt.println("CONTROL_ERR appearance rebuild failed")
						_ = os.flush(os.stdout)
						exit_code^ = 1
						running^ = false
						break
					}
					h.needs_redraw = true
				}
				fmt.println("CONTROL_OK appearance")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "screenshot ") {
			path := line[len("screenshot "):]
			if !host_render(h, path) {
				fmt.printf("CONTROL_ERR screenshot failed: %s\n", path)
				_ = os.flush(os.stdout)
				exit_code^ = 1
				running^ = false
				break
			}
			fmt.printf("CONTROL_OK screenshot=%s\n", path)
			_ = os.flush(os.stdout)
		} else if strings.has_prefix(line, "wheel ") {
			rest := strings.trim_space(line[len("wheel "):])
			fields := strings.fields(rest)
			defer delete(fields)
			dy: f32
			dx: f32
			ok_dy := false
			if len(fields) >= 1 {
				dy, ok_dy = strconv.parse_f32(fields[0])
			}
			px := h.viewport.width * 0.5
			py := h.viewport.height * 0.5
			ok_xy := true
			if len(fields) >= 3 {
				x, ok_x := strconv.parse_f32(fields[1])
				y, ok_y := strconv.parse_f32(fields[2])
				if ok_x && ok_y {
					px, py = x, y
				} else {
					ok_xy = false
				}
			}
			if len(fields) >= 4 {
				vdx, ok_dx := strconv.parse_f32(fields[3])
				if ok_dx { dx = vdx } else { ok_xy = false }
			}
			if ok_dy && ok_xy {
				ev: sdl.Event
				ev.type = .MOUSE_WHEEL
				ev.wheel.windowID = sdl.GetWindowID(h.window)
				ev.wheel.x = dx
				ev.wheel.y = dy
				ev.wheel.mouse_x, ev.wheel.mouse_y = window_point_from_logical(h.window, px, py)
				ev.wheel.direction = .NORMAL
				_ = sdl.PushEvent(&ev)
				fmt.printf("CONTROL_OK wheel %.2f\n", dy)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid wheel")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "zoom-wheel ") {
			rest := strings.trim_space(line[len("zoom-wheel "):])
			fields := strings.fields(rest)
			defer delete(fields)
			dy: f32
			ok_dy := false
			if len(fields) >= 1 {
				dy, ok_dy = strconv.parse_f32(fields[0])
			}
			px := h.viewport.width * 0.5
			py := h.viewport.height * 0.5
			ok_xy := true
			if len(fields) >= 3 {
				x, ok_x := strconv.parse_f32(fields[1])
				y, ok_y := strconv.parse_f32(fields[2])
				if ok_x && ok_y {
					px, py = x, y
				} else {
					ok_xy = false
				}
			}
			if ok_dy && ok_xy {
				ev: sdl.Event
				ev.type = .MOUSE_WHEEL
				ev.wheel.windowID = sdl.GetWindowID(h.window)
				ev.wheel.y = dy
				ev.wheel.mouse_x = px
				ev.wheel.mouse_y = py
				if !host_dispatch_zoom_event(h, &ev, sdl.KMOD_LCTRL) {
					fmt.println("CONTROL_ERR zoom-wheel rebuild failed")
					_ = os.flush(os.stdout)
					exit_code^ = 1
					running^ = false
					break
				}
				fmt.printf("CONTROL_OK zoom-wheel %.2f\n", dy)
				_ = os.flush(os.stdout)
			} else {
				fmt.println("CONTROL_ERR invalid zoom-wheel")
				_ = os.flush(os.stdout)
			}
		} else if strings.has_prefix(line, "pinch ") {
			scale, ok_s := strconv.parse_f32(strings.trim_space(line[len("pinch "):]))
			if ok_s && scale > 0 {
				ev: sdl.Event
				ev.type = .PINCH_UPDATE
				ev.pinch.windowID = sdl.GetWindowID(h.window)
				ev.pinch.scale = scale
				if sdl.PushEvent(&ev) {
					fmt.printf("CONTROL_OK pinch %.3f\n", scale)
					_ = os.flush(os.stdout)
				} else {
					fmt.println("CONTROL_ERR push pinch failed")
					_ = os.flush(os.stdout)
				}
			} else {
				fmt.println("CONTROL_ERR invalid pinch")
				_ = os.flush(os.stdout)
			}
		} else if line == "ime-area" {
			area: sdl.Rect
			cursor: c.int
			if sdl.GetTextInputArea(h.window, &area, &cursor) {
				fmt.printf("CONTROL_OK ime-area x=%d y=%d w=%d h=%d cursor=%d\n", area.x, area.y, area.w, area.h, cursor)
			} else {
				fmt.println("CONTROL_ERR ime-area failed")
			}
			_ = os.flush(os.stdout)
		} else if line == "title-bar-color" {
			// What App.palette's title bar colours ask for, and what the
			// window has now (read live, #449): "-" not asked, "x" refused,
			// "?" accepted but not readable.
			r := title_bar_color_platform_report(h)
			want := h.title_bar_color.last
			hex :: proc(ok: bool, c: dagda.Color) -> string {
				return ok ? fmt.tprintf("%02X%02X%02X", c.r, c.g, c.b) : "-"
			}
			fmt.printf(
				"CONTROL_OK title-bar-color want=%s want_text=%s want_border=%s want_dark=%d platform=%s applied=%d caption=%s text=%s border=%s dark=%s\n",
				hex(want.has_caption, want.caption),
				hex(want.has_text, want.text),
				hex(want.has_border, want.border),
				want.dark ? 1 : 0,
				r.platform,
				h.title_bar_color.ever_set ? 1 : 0,
				title_bar_readback_string(r.caption),
				title_bar_readback_string(r.text),
				title_bar_readback_string(r.border),
				title_bar_dark_string(r.dark, r.dark_on),
			)
			_ = os.flush(os.stdout)
		} else if line == "window-info" {
			drv := sdl.GetCurrentVideoDriver()
			drv_str := drv != nil ? string(drv) : "unknown"
			pos_x, pos_y: c.int
			win_w, win_h: c.int
			out_w, out_h: c.int
			pos_ok := sdl.GetWindowPosition(h.window, &pos_x, &pos_y)
			win_ok := sdl.GetWindowSize(h.window, &win_w, &win_h)
			out_ok := sdl.GetCurrentRenderOutputSize(h.renderer, &out_w, &out_h)
			if !win_ok || !out_ok {
				fmt.println("CONTROL_ERR window-info failed")
				_ = os.flush(os.stdout)
			} else {
				density := sdl.GetWindowPixelDensity(h.window)
				display_scale := sdl.GetWindowDisplayScale(h.window)
				flags := sdl.GetWindowFlags(h.window)
				focused := (.INPUT_FOCUS in flags) ? 1 : 0
				fullscreen := (.FULLSCREEN in flags) ? 1 : 0
				shape := h.hover.shape == .Auto ? Pointer_Shape.Default : h.hover.shape
				// The display's usable area and the frame, to check a new
				// window fits (#446). Zero when SDL cannot tell.
				usable: sdl.Rect
				_ = sdl.GetDisplayUsableBounds(sdl.GetDisplayForWindow(h.window), &usable)
				b_top, b_left, b_bottom, b_right: c.int
				_ = sdl.GetWindowBordersSize(h.window, &b_top, &b_left, &b_bottom, &b_right)
				trans := material_transparent_of(h) ? 1 : 0
				reduce := (h.appearance.initialized && h.appearance.current.reduce_transparency) ? 1 : 0
				req_mat := dagda.window_material_name(material_requested_of(h))
				act_mat := dagda.window_material_name(material_active_of(h))
				if pos_ok {
					fmt.printf(
						"CONTROL_OK window-info driver=%s pos=%d,%d win=%dx%d output=%dx%d density=%.4f display_scale=%.4f focused=%d fullscreen=%d cursor=%v content_scale=%.4f usable=%d,%d,%dx%d borders=%d,%d,%d,%d transparent=%d reduce_transparency=%d material_requested=%s material_active=%s\n",
						drv_str,
						pos_x,
						pos_y,
						win_w,
						win_h,
						out_w,
						out_h,
						density,
						display_scale,
						focused,
						fullscreen,
						shape,
						window_content_scale(h.window),
						usable.x, usable.y, usable.w, usable.h,
						b_top, b_left, b_bottom, b_right,
						trans, reduce, req_mat, act_mat,
					)
				} else {
					fmt.printf(
						"CONTROL_OK window-info driver=%s pos=unavailable win=%dx%d output=%dx%d density=%.4f display_scale=%.4f focused=%d fullscreen=%d cursor=%v content_scale=%.4f usable=%d,%d,%dx%d borders=%d,%d,%d,%d transparent=%d reduce_transparency=%d material_requested=%s material_active=%s\n",
						drv_str,
						win_w,
						win_h,
						out_w,
						out_h,
						density,
						display_scale,
						focused,
						fullscreen,
						shape,
						window_content_scale(h.window),
						usable.x, usable.y, usable.w, usable.h,
						b_top, b_left, b_bottom, b_right,
						trans, reduce, req_mat, act_mat,
					)
				}
				_ = os.flush(os.stdout)
			}
		} else if line == "raise" {
			if sdl.RaiseWindow(h.window) && sdl.SyncWindow(h.window) {
				fmt.println("CONTROL_OK raise")
			} else {
				fmt.println("CONTROL_ERR raise failed")
			}
			_ = os.flush(os.stdout)
		} else if strings.has_prefix(line, "move-window ") {
			mx, my, ok_move := parse_move_window_args(line[len("move-window "):])
			if !ok_move {
				fmt.println("CONTROL_ERR invalid move-window")
			} else if !sdl.SetWindowPosition(h.window, mx, my) || !sdl.SyncWindow(h.window) {
				fmt.println("CONTROL_ERR move-window failed")
			} else {
				fmt.printf("CONTROL_OK move-window %d %d\n", mx, my)
			}
			_ = os.flush(os.stdout)
		} else if strings.has_prefix(line, "measure ") {
			rest := line[len("measure "):]
			sp := strings.index_byte(rest, ' ')
			if sp > 0 {
				px, ok_px := strconv.parse_f32(rest[:sp])
				text := rest[sp + 1:]
				if ok_px && px > 0 {
					width := font_measure_width(&h.font, text, px)
					fmt.printf("CONTROL_OK measure %.4f\n", width)
				} else {
					fmt.println("CONTROL_ERR invalid measure")
				}
			} else {
				fmt.println("CONTROL_ERR invalid measure")
			}
			_ = os.flush(os.stdout)
		} else if line == "quit" {
			fmt.println("CONTROL_OK quit")
			_ = os.flush(os.stdout)
			running^ = false
			break
		} else if line == "close" {
			// Acts as the person pressing the window's close button:
			// queued as WINDOW_CLOSE_REQUESTED, so App.on_close_request
			// decides. Unlike quit, it may leave the window open.
			ev: sdl.Event
			ev.type = .WINDOW_CLOSE_REQUESTED
			ev.window.windowID = h.window != nil ? sdl.GetWindowID(h.window) : 0
			if sdl.PushEvent(&ev) {
				fmt.println("CONTROL_OK close")
			} else {
				fmt.println("CONTROL_ERR close failed")
			}
			_ = os.flush(os.stdout)
		}
	}
}

host_clear_pressed_on_cancel :: proc(h: ^Host) {
	if h.has_pressed {
		h.has_pressed = false
		h.pressed_id = 0
	}
	text_edit_drag_end(&h.text_edit)
	label_sel_drag_end(&h.label_sel)
	inline_link_cancel_press(h)
	h.needs_redraw = true
}

host_handle_pointer_cancel_event :: proc(h: ^Host, ev: ^sdl.Event) -> (res: Pointer_Result) {
	res = pointer_handle_event(&h.pointer, h.frame, ev, h.app.on_pointer, h.app.user_data)
	if res.cancelled {
		h.hover.refresh_cursor = true
		host_clear_pressed_on_cancel(h)
	}
	return res
}

// The platform's primary shortcut modifier: Command (GUI) on
// macOS, Control elsewhere. One rule serves every editable-field
// shortcut and the app-level undo hook, always evaluated from
// the modifier carried by the dispatched key event.
primary_modifier :: proc() -> sdl.Keymod {
	when ODIN_OS == .Darwin {
		return sdl.KMOD_GUI
	} else {
		return sdl.KMOD_CTRL
	}
}

non_primary_modifier :: proc() -> sdl.Keymod {
	when ODIN_OS == .Darwin {
		return sdl.KMOD_CTRL
	} else {
		return sdl.KMOD_GUI
	}
}

// has_primary_modifier reports the platform primary modifier with
// neither Alt nor the other platform's modifier also held.
has_primary_modifier :: proc(mod: sdl.Keymod) -> bool {
	return (mod & primary_modifier()) != {} &&
		(mod & (sdl.KMOD_ALT | non_primary_modifier())) == {}
}

is_initial_paste :: proc(ev: ^sdl.Event) -> bool {
	return ev.type == .KEY_DOWN &&
		!ev.key.repeat &&
		ev.key.key == sdl.K_V &&
		has_primary_modifier(ev.key.mod) &&
		(ev.key.mod & sdl.KMOD_SHIFT) == {}
}

is_initial_ctrl_z :: proc(ev: ^sdl.Event) -> bool {
	return ev.type == .KEY_DOWN &&
		!ev.key.repeat &&
		ev.key.key == sdl.K_Z &&
		has_primary_modifier(ev.key.mod) &&
		(ev.key.mod & sdl.KMOD_SHIFT) == {}
}

@(private="package")
is_initial_redo :: proc(ev: ^sdl.Event) -> bool {
	if ev.type != .KEY_DOWN || ev.key.repeat || !has_primary_modifier(ev.key.mod) {
		return false
	}
	shift := (ev.key.mod & sdl.KMOD_SHIFT) != {}
	when ODIN_OS == .Windows {
		if ev.key.key == sdl.K_Y { return !shift }
	}
	return ev.key.key == sdl.K_Z && shift
}

// host_shift_down reports Shift modifier state at the current point in the
// dispatched event stream rather than SDL_GetModState(), which can already
// reflect later queued key events before an earlier click is drained.
host_shift_down :: proc(h: ^Host) -> bool {
	return h.lshift_held || h.rshift_held
}

@(private = "package")
Held_Modifier_Key :: enum u8 { LCtrl, RCtrl, LAlt, RAlt, LGui, RGui }

@(private = "package")
held_modifier_key :: proc(key: sdl.Keycode) -> (Held_Modifier_Key, bool) {
	switch key {
	case sdl.K_LCTRL: return .LCtrl, true
	case sdl.K_RCTRL: return .RCtrl, true
	case sdl.K_LALT:  return .LAlt, true
	case sdl.K_RALT:  return .RAlt, true
	case sdl.K_LGUI:  return .LGui, true
	case sdl.K_RGUI:  return .RGui, true
	}
	return {}, false
}

// host_pointer_modifiers reports the modifiers held for a pointer press
// (#259) at the press's place in the dispatched event stream, like
// host_shift_down: only key events dispatched before the press count, never
// SDL_GetModState(), which may already include later queued keys. Keys held
// when the window gains focus are seeded by host_seed_held_modifiers.
//
// An injected modified click adds the modifiers it carries for its own
// gesture (scoped, see SCOPED_MODS_MOUSE_ID).
host_pointer_modifiers :: proc(h: ^Host, which: sdl.MouseID = 0) -> (mods: Key_Mods) {
	mods = scoped_pointer_modifiers(which)
	if host_shift_down(h) { mods += {.Shift} }
	if h.mods_held & {.LCtrl, .RCtrl} != {} { mods += {.Ctrl} }
	if h.mods_held & {.LAlt, .RAlt} != {} { mods += {.Alt} }
	if h.mods_held & {.LGui, .RGui} != {} { mods += {.GUI} }
	return mods
}

// host_seed_held_modifiers takes SDL's keyboard state when the window gains
// focus (#259): a modifier pressed in another window sends no key-down here,
// and focus loss cleared the tracked state.
@(private = "package")
host_seed_held_modifiers :: proc(h: ^Host, mods: sdl.Keymod) {
	h.lshift_held = .LSHIFT in mods
	h.rshift_held = .RSHIFT in mods
	h.mods_held = {}
	if .LCTRL in mods { h.mods_held += {.LCtrl} }
	if .RCTRL in mods { h.mods_held += {.RCtrl} }
	if .LALT in mods { h.mods_held += {.LAlt} }
	if .RALT in mods { h.mods_held += {.RAlt} }
	if .LGUI in mods { h.mods_held += {.LGui} }
	if .RGUI in mods { h.mods_held += {.RGui} }
}

// Key dispatch checks pointer cancellation, menus and menu shortcuts, then
// focused text (including composition and field undo/redo). Tab traversal
// (focus scopes and tab order, focus_scope.odin), toolbar arrows, app
// undo/redo, button activation, and App.on_key follow in that order.
host_dispatch_key_event :: proc(h: ^Host, ev: ^sdl.Event) -> (needs_rebuild: bool, has_pending_edit: bool, pending_edit: dagda.Text_Edit) {
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	defer host_report_composition(h, host_active_composition(h))
	// Whether this key-down reached the end untaken, so the text it types
	// may start an edit through App.on_unfocused_text (#305).
	key_free := false
	defer host_unfocused_text_note_key(h, ev, key_free)
	#partial switch ev.type {
	case .KEY_DOWN:
		if ev.key.key == sdl.K_LSHIFT {
			h.lshift_held = true
		} else if ev.key.key == sdl.K_RSHIFT {
			h.rshift_held = true
		} else if k, ok := held_modifier_key(ev.key.key); ok {
			h.mods_held += {k}
		} else if h.focus.ring_hidden {
			h.focus.ring_hidden = false // keyboard use shows the ring again
			h.needs_redraw = true
		}
	case .KEY_UP:
		if ev.key.key == sdl.K_LSHIFT {
			h.lshift_held = false
		} else if ev.key.key == sdl.K_RSHIFT {
			h.rshift_held = false
		} else if k, ok := held_modifier_key(ev.key.key); ok {
			h.mods_held -= {k}
		}
	case .WINDOW_FOCUS_LOST:
		h.hover.refresh_cursor = true
		h.lshift_held = false
		h.rshift_held = false
		h.mods_held = {}
	}

	// An open command palette or shortcut sheet (#246) is modal: it takes
	// every key until it closes.
	if consumed, rebuild := palette_route_event(h, ev); consumed {
		needs_rebuild = rebuild
		return
	}

	pres := host_handle_pointer_cancel_event(h, ev)
	if pres.changed {
		needs_rebuild = true
	}
	if pres.consumed {
		return
	}

	// A shown popover (#346) takes Up, Down, Enter, Tab and Escape when it
	// has something to do with them; menus and host popups over it go first.
	if consumed, rebuild := popover_handle_key_event(h, ev); consumed || rebuild {
		needs_rebuild = needs_rebuild || rebuild
		if consumed {
			return
		}
	}

	// An open dropdown list sees keys before the (closed) menus; otherwise
	// menus and their shortcuts come first.
	popup_first := control_popup_is_open(h)
	if popup_first {
		if ev.type == .KEY_DOWN && ev.key.key != sdl.K_LALT && ev.key.key != sdl.K_RALT {
			keytips_note_non_alt_activity(h)
		}
		consumed, rebuild := control_popup_handle_key_event(h, ev)
		if rebuild {
			needs_rebuild = true
		}
		if consumed {
			return
		}
	}
	if !popup_first {
		kt_consumed, kt_rebuild := keytips_handle_key_event(h, ev)
		if kt_rebuild {
			needs_rebuild = true
		}
		if kt_consumed {
			return
		}
	}
	// Shift+F10 or the Menu key in an editable field with its own context
	// menu opens it below the caret, after any spelling rows (#276); on a
	// misspelled word of another field it opens the spelling menu.
	if !popup_first && !menu_is_open(&h.menu) {
		if consumed, rebuild := field_menu_handle_key_event(h, ev); consumed {
			if rebuild {
				needs_rebuild = true
			}
			return
		}
		if consumed, rebuild := label_sel_menu_handle_key_event(h, ev); consumed {
			if rebuild {
				needs_rebuild = true
			}
			return
		}
	}
	if !popup_first && !menu_is_open(&h.menu) {
		if consumed, rebuild := spell_handle_key_event(h, ev); consumed {
			if rebuild {
				needs_rebuild = true
			}
			return
		}
	}
	// Menus never open over an open list, even from keys its field keeps.
	menu_consumed, menu_rebuild: bool
	if !popup_first {
		menu_consumed, menu_rebuild = menu_handle_key_event(h, ev)
	}
	if menu_rebuild {
		needs_rebuild = true
	}
	if menu_consumed {
		return
	}
	if !popup_first {
		consumed, rebuild := control_popup_handle_key_event(h, ev)
		if rebuild {
			needs_rebuild = true
		}
		if consumed {
			return
		}
	}

	// Scoped Tab / Ctrl+Enter (#251) and field-scoped Escape / Enter /
	// Shift+Enter (#289): after host Escape/popup/menu consumers, an app
	// binding active in this focus context claims the chord before
	// focused-text handling and focus traversal; unclaimed chords fall
	// through to both, unchanged.
	if consumed, rebuild := keymap_handle_scoped(h, ev); consumed || rebuild {
		if rebuild {
			needs_rebuild = true
		}
		return
	}

	if ev.type == .KEY_DOWN && ev.key.key == sdl.K_ESCAPE && h.text_edit.focused && !dagda.is_composing(&h.text_edit.session) {
		if el, ok := dagda.find(h.frame, h.text_edit.active_id); ok && el.focus == .Composite_Part {
			if result, _ := host_focus_apply(h, el.focus_owner); result == .Ok { return }
		}
	}

	// Escape, and Return in a single-line field, inside the active modal
	// (#519): the field has no use for them, so they skip text editing and
	// reach the late keymap and App.on_key, as from a focused button there;
	// controls.key turns them into the dialog's cancel and default events.
	// A composition, a text drag and scoped bindings (a combobox's Escape)
	// were handled above and keep them.
	modal_field_key := host_modal_field_key(h, ev)
	if !modal_field_key {
		h.text_edit.logical_arrows = h.app.text_caret_movement == .Logical
		tres := text_edit_handle_event(
			&h.text_edit,
			h.ime_window,
			&h.font,
			h.frame,
			h.app.text_edit,
			h.app.user_data,
			ev,
			h.app.editable_text_targets,
			h.clipboard,
			h.app.multiline_text_targets,
			h.app.on_text_redo,
			h.app.tab_text_targets,
			h.app.on_text_before_commit,
		)
		if tres.needs_redraw {
			h.needs_redraw = true
		}
		if tres.needs_rebuild {
			needs_rebuild = true
		}
		if tres.has_pending_edit {
			has_pending_edit = true
			pending_edit = tres.pending_edit
			spell_note_typed(h)
		}
		if tres.consumed {
			return
		}
	}
	if consumed, redraw := label_sel_handle_key_event(h, ev); consumed {
		if redraw {
			h.needs_redraw = true
		}
		return
	}

	if ev.type == .KEY_DOWN && ev.key.key == sdl.K_TAB && (ev.key.mod & (sdl.KMOD_CTRL | sdl.KMOD_ALT | sdl.KMOD_GUI)) == {} {
		shift := (ev.key.mod & sdl.KMOD_SHIFT) != {}
		if host_step_keyboard_focus(h, shift) {
			if h.text_edit.focused {
				_ = label_sel_clear(&h.label_sel)
			}
			h.needs_redraw = true
		}
		return
	}
	// A focused button in a Toolbar scope: arrows, Home and End move inside it.
	if consumed, changed := host_toolbar_arrow(h, ev); consumed {
		if changed {
			h.needs_redraw = true
		}
		return
	}

	history_handler: proc(user_data: rawptr) -> bool
	if is_initial_ctrl_z(ev) {
		history_handler = h.app.on_undo
	} else if is_initial_redo(ev) {
		history_handler = h.app.on_redo
	}
	if history_handler != nil {
		if history_handler(h.app.user_data) {
			needs_rebuild = true
		}
		return
	}
	if is_initial_paste(ev) && h.app.on_paste != nil {
		if h.app.on_paste(h.app.user_data) {
			needs_rebuild = true
		}
		return
	}

	local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
	local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
	applied, redraw := focus_handle_event(&h.focus, h.frame, ev, local_handler, &local_action)
	if h.focus.has_focus && h.text_edit.focused {
		_ = text_edit_blur(&h.text_edit, h.ime_window)
		h.needs_redraw = true
	}
	if redraw {
		h.needs_redraw = true
	}
	if applied {
		needs_rebuild = true
		return
	}
	// A focused button arms on Space-down and activates on Space-up, and
	// owns Return/keypad Enter (including repeats and declined activations);
	// a focused editable field owns Space, Return/keypad Enter, all four
	// arrows, and Delete: none of these may also reach the app as an
	// application key. (Plain arrows, Home, End, Delete, and Return/keypad
	// Enter in a focused field were already consumed by the text stage above,
	// and menus, open control popups, and IME composition consumed their keys
	// earlier.)
	if ev.type == .KEY_DOWN {
		if ev.key.key == sdl.K_SPACE && (h.focus.has_space_pending || h.text_edit.focused) {
			return
		}
		if (ev.key.key == sdl.K_RETURN || ev.key.key == sdl.K_KP_ENTER) && (h.focus.has_focus || h.text_edit.focused) && !modal_field_key {
			el, ok := dagda.find(h.frame, h.focus.focused_id)
			if h.text_edit.focused || !ok || el.focus != .Composite { return }
		}
		if h.text_edit.focused {
			switch ev.key.key {
			case sdl.K_LEFT, sdl.K_RIGHT, sdl.K_UP, sdl.K_DOWN, sdl.K_DELETE:
				return
			}
		}
	}
	// Key bindings (#178) for keys every earlier stage left alone.
	if consumed, rebuild := keymap_handle_late(h, ev); consumed || rebuild {
		if rebuild {
			needs_rebuild = true
		}
		return
	}
	key_free = ev.type == .KEY_DOWN
	if ev.type == .KEY_DOWN && (h.app.on_key != nil || len(h.frame.scroll_containers) > 0) {
		key: Key
		switch ev.key.key {
		case sdl.K_LEFT:                   key = .Left
		case sdl.K_RIGHT:                  key = .Right
		case sdl.K_ESCAPE:                 key = .Escape
		case sdl.K_SPACE:                  key = .Space
		case sdl.K_PAGEUP:                 key = .PageUp
		case sdl.K_PAGEDOWN:               key = .PageDown
		case sdl.K_HOME:                   key = .Home
		case sdl.K_END:                    key = .End
		case sdl.K_UP:                     key = .Up
		case sdl.K_DOWN:                   key = .Down
		case sdl.K_DELETE:                 key = .Delete
		case sdl.K_RETURN, sdl.K_KP_ENTER: key = .Enter
		case: return
		}
		mods: Key_Mods
		if ev.key.mod & sdl.KMOD_SHIFT != {} { mods += {.Shift} }
		if ev.key.mod & sdl.KMOD_CTRL  != {} { mods += {.Ctrl} }
		if ev.key.mod & sdl.KMOD_ALT   != {} { mods += {.Alt} }
		if ev.key.mod & sdl.KMOD_GUI   != {} { mods += {.GUI} }
		handled_by_app := false
		if h.app.on_key != nil {
			prev_focused := dispatch_focused_button
			dispatch_focused_button = host_focused_button(h)
			key_scope := focus_restore_enter(true)
			if h.app.on_key(h.app.user_data, key, mods, ev.key.repeat) {
				needs_rebuild = true
				handled_by_app = true
			}
			if h.text_cmd_needs_rebuild {
				h.text_cmd_needs_rebuild = false
				needs_rebuild = true
			}
			dispatch_focused_button = prev_focused
			focus_restore_leave(key_scope, needs_rebuild)
		}
		if handled_by_app {
			key_free = false
		} else if scroll_handle_key(h, key, mods) {
			needs_rebuild = true
			key_free = false
		}
	}
	return
}

// host_dispatch_zoom_event routes Ctrl+wheel (or Cmd+wheel on macOS) and SDL
// pinch-update gestures to App.on_zoom when no menu popup or control popup
// (dropdown list, colour picker) is open: the open popup is anchored to its
// control and owns the pointer. Returns false only if a requested frame
// rebuild failed.
host_dispatch_zoom_event :: proc(h: ^Host, ev: ^sdl.Event, mod_override: Maybe(sdl.Keymod) = nil) -> bool {
	_, ok := host_dispatch_zoom_event_ex(h, ev, mod_override)
	return ok
}

@(private = "package")
host_dispatch_zoom_event_ex :: proc(h: ^Host, ev: ^sdl.Event, mod_override: Maybe(sdl.Keymod) = nil) -> (consumed: bool, ok: bool) {
	if h.app.on_zoom == nil || menu_is_open(&h.menu) || control_popup_is_open(h) {
		return false, true
	}
	ze: Zoom_Event
	#partial switch ev.type {
	case .MOUSE_WHEEL:
		ctrl_or_primary := false
		if mo, has_mo := mod_override.?; has_mo {
			ctrl_or_primary = (mo & sdl.KMOD_CTRL) != {}
			when ODIN_OS == .Darwin {
				ctrl_or_primary = ctrl_or_primary || ((mo & sdl.KMOD_GUI) != {})
			}
		} else {
			mods := host_pointer_modifiers(h, ev.wheel.which)
			ctrl_or_primary = .Ctrl in mods
			when ODIN_OS == .Darwin {
				ctrl_or_primary = ctrl_or_primary || (.GUI in mods)
			}
		}
		if !ctrl_or_primary {
			return false, true
		}
		dy := ev.wheel.y
		if ev.wheel.direction == .FLIPPED {
			dy = -dy
		}
		if dy == 0 || math.is_nan(dy) || math.is_inf(dy) {
			return true, true
		}
		ze = {
			source = .Wheel,
			scale  = clamp(math.pow(f32(1.1), dy), f32(0.1), f32(10.0)),
			delta  = dy,
			point  = {x = ev.wheel.mouse_x, y = ev.wheel.mouse_y},
		}
	case .PINCH_UPDATE:
		s := ev.pinch.scale
		if !(s > 0) || math.is_nan(s) || math.is_inf(s) {
			return false, true
		}
		pt := h.hover.has_point ? h.hover.point : dagda.Point{x = h.viewport.width * 0.5, y = h.viewport.height * 0.5}
		ze = {
			source = .Pinch,
			scale  = s,
			delta  = 0,
			point  = pt,
		}
	case:
		return false, true
	}
	scope := focus_restore_enter(true)
	changed := h.app.on_zoom(h.app.user_data, ze)
	focus_restore_leave(scope, changed)
	if changed {
		return true, host_rebuild_frame(h)
	}
	return true, true
}

// host_dispatch_wheel_event delivers unconsumed mouse-wheel and trackpad
// scroll events to App.on_wheel with normalised fractional deltas, Shift
// horizontal conversion applied once (preserving native horizontal deltas),
// canvas pointer coordinates (honoring Canvas_Zoom), and event-order
// modifiers (#283). Returns false only if a requested frame rebuild failed.
@(private = "package")
host_dispatch_wheel_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if h.app.on_wheel == nil || ev.type != .MOUSE_WHEEL {
		return true
	}
	if menu_is_open(&h.menu) || control_popup_is_open(h) {
		return true
	}
	win_p := dagda.Point{x = ev.wheel.mouse_x, y = ev.wheel.mouse_y}
	// Precedence: a focused editable text field under the pointer owns wheel
	// events over itself so the canvas does not pan out from under it.
	if h.text_edit.focused {
		if fel, found := dagda.find(h.frame, h.text_edit.active_id); found && dagda.contains(fel.bounds, win_p) {
			return true
		}
	}
	dx := ev.wheel.x
	dy := ev.wheel.y
	if math.is_nan(dx) || math.is_inf(dx) || math.is_nan(dy) || math.is_inf(dy) {
		return true
	}
	if ev.wheel.direction == .FLIPPED {
		dx = -dx
		dy = -dy
	}
	mods := host_pointer_modifiers(h, ev.wheel.which)
	// Reserve the primary zoom gesture (Ctrl+wheel, or Cmd+wheel on macOS)
	// even for pan-only apps with on_zoom == nil so it never falls through
	// to App.on_wheel (#283).
	zoom_mod := .Ctrl in mods
	when ODIN_OS == .Darwin {
		zoom_mod = zoom_mod || (.GUI in mods)
	}
	if zoom_mod {
		return true
	}
	// Map Shift+vertical wheel to horizontal once; preserve native horizontal
	// deltas (e.g. trackpad two-finger horizontal or macOS Shift-swapped wheel).
	if (.Shift in mods) && dx == 0 && dy != 0 {
		dx = -dy
		dy = 0
	}
	if dx == 0 && dy == 0 {
		return true
	}
	canvas_p := win_p
	if h.frame.has_canvas {
		id, hit := dagda.hit_test(h.frame, win_p)
		use_zoom := false
		if h.frame.has_zoom {
			if hit {
				if el, ok := dagda.find(h.frame, id); ok {
					use_zoom = el.zoomed
				}
			} else if dagda.contains(h.frame.zoom_clip_window, win_p) {
				use_zoom = true
			}
		}
		active_t := use_zoom ? h.frame.zoom_transform : h.frame.transform
		cp, in_canvas := dagda.window_point_to_canvas(active_t, win_p)
		if !in_canvas {
			return true
		}
		canvas_p = cp
	}
	we := Wheel_Event{
		dx           = dx,
		dy           = dy,
		point        = canvas_p,
		window_point = win_p,
		modifiers    = mods,
	}
	scope := focus_restore_enter(true)
	changed := h.app.on_wheel(h.app.user_data, we)
	focus_restore_leave(scope, changed)
	if changed {
		return host_rebuild_frame(h)
	}
	return true
}

// host_dispatch_mouse_event routes MOUSE_MOTION, MOUSE_BUTTON_DOWN, and
// MOUSE_BUTTON_UP across editable text drag selection, canvas pointer gestures,
// hover tracking, and ordinary element activation. Returns false if a frame
// rebuild failed so the host exits through its normal failure path.
// host_dispatch_text_event routes TEXT_EDITING and TEXT_INPUT events.
// When a menu popup is open without an active composition, ordinary typing is
// suppressed so it does not reach the underlying text field. When a popup opens
// over an active IME composition, arriving IME updates, final commits, or
// cancellations still route through the originating field exactly once.
host_dispatch_text_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	keytips_note_non_alt_activity(h)
	// An open palette (#246) types into its own search field.
	if consumed, _ := palette_route_event(h, ev); consumed {
		return true
	}
	if (menu_is_open(&h.menu) || h.keytips.active) && !menu_is_composing(h) {
		return true
	}
	if allowed, rebuild := control_popup_text_event(h, ev); !allowed {
		return !rebuild || host_rebuild_frame(h)
	}
	// With no field focused, an app that opted in (#305) hears the text and
	// may focus a field to take it.
	if !h.text_edit.focused && h.app.on_unfocused_text != nil {
		return host_dispatch_unfocused_text(h, ev)
	}
	h.text_edit.logical_arrows = h.app.text_caret_movement == .Logical
	tres := text_edit_handle_event(
		&h.text_edit,
		h.ime_window,
		&h.font,
		h.frame,
		h.app.text_edit,
		h.app.user_data,
		ev,
		h.app.editable_text_targets,
		h.clipboard,
		h.app.multiline_text_targets,
		nil,
		h.app.tab_text_targets,
		h.app.on_text_before_commit,
	)
	host_report_composition(h, host_active_composition(h))
	if tres.needs_redraw {
		h.needs_redraw = true
	}
	if tres.needs_rebuild {
		if !host_rebuild_frame(h) {
			if tres.has_pending_edit {
				dagda.edit_destroy(&h.text_edit.session, &tres.pending_edit)
			}
			return false
		} else if tres.has_pending_edit {
			text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &tres.pending_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
			spell_note_typed(h)
		}
	}
	return true
}

// Cocoa and Windows unmark text before sending the accepted candidate. Handle the
// immediately queued, same-window final while the original session is live.
// A clear alone cancels immediately. Never wait for more input or look past
// another event (including a key, a focus change, or a rebuild).
@(private="package")
host_dispatch_queued_text_event :: proc(h: ^Host, ev: ^sdl.Event, video_driver: string, next: ^sdl.Event) -> (ok: bool, has_next: bool) {
	if ev.type == .TEXT_EDITING && len(ev.edit.text) == 0 &&
	   (video_driver == "cocoa" || video_driver == "windows") && host_active_composition(h).active {
		if sdl.PeepEvents(next, 1, .GETEVENT, .FIRST, .LAST) == 1 {
			if next.type != .TEXT_INPUT || next.text.windowID != ev.edit.windowID || len(next.text.text) == 0 {
				return host_dispatch_text_event(h, ev), true
			}
			if !host_dispatch_text_event(h, next) {
				return false, false
			}
			// Acceptance already ended the old session. If the application
			// refused the candidate, the native unmark still ends it.
			if !host_active_composition(h).active {
				return true, false
			}
		}
	}
	return host_dispatch_text_event(h, ev), false
}

host_dispatch_mouse_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	prev_host := dispatch_host
	dispatch_host = h
	defer dispatch_host = prev_host
	defer host_report_composition(h, host_active_composition(h))
	#partial switch ev.type {
	case .MOUSE_MOTION:
		if ev.motion.which == sdl.TOUCH_MOUSEID {
			hover_note_touch(h)
		} else {
			h.hover.point = {ev.motion.x, ev.motion.y}
			h.hover.has_point, h.hover.outside = true, false
			h.hover.pending = ev.motion.state == {} && !h.pointer.active && !h.text_edit.dragging && !h.label_sel.dragging
			h.hover.refresh_cursor = true
			h.hover.target.dirty = true
		}
	case .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		h.hover.point = {ev.button.x, ev.button.y}
		h.hover.pending = false
		if ev.button.which == sdl.TOUCH_MOUSEID {
			hover_note_touch(h)
			if ev.type == .MOUSE_BUTTON_DOWN {
				keytips_note_non_alt_activity(h)
				_ = keytips_leave(h)
			}
		} else {
			h.hover.has_point = true
			if ev.type == .MOUSE_BUTTON_DOWN {
				h.hover.outside = false
				keytips_note_non_alt_activity(h)
				_ = keytips_leave(h)
			}
			h.hover.refresh_cursor = true
			h.hover.target.dirty = true
		}
	}
	// An open palette (#246) takes the pointer; the release of a press it took
	// is swallowed after it closes.
	if consumed, rebuild := palette_route_event(h, ev); consumed {
		return !rebuild || host_rebuild_frame(h)
	}
	if palette_swallow_release(h, ev) {
		return true
	}
	// A shown popover (#346): a press outside dismisses it, one on an item
	// accepts it, hovering an item highlights it.
	if h.popover.shown || h.popover.swallow_up {
		if consumed, rebuild := popover_handle_mouse_event(h, ev); consumed || rebuild {
			if rebuild && !host_rebuild_frame(h) {
				return false
			}
			if consumed {
				return true
			}
		}
	}
	// A press on a disabled button (#243) is swallowed whole before anything
	// else sees it: no blur, no preedit change, no App.on_pointer gesture, no
	// pressed look, no activation. Open menus and popups still take the press
	// first (a press outside one closes it), and a captured gesture keeps it.
	if ev.type == .MOUSE_BUTTON_DOWN && ev.button.button == sdl.BUTTON_LEFT &&
	   !menu_is_open(&h.menu) && !control_popup_is_open(h) &&
	   !h.pointer.active && !h.text_edit.dragging && !h.label_sel.dragging {
		if _, disabled := host_disabled_at(h, {ev.button.x, ev.button.y}); disabled {
			return true
		}
	}
	// Text selections and captured edges own their moves and release even
	// when a popup appears during the gesture.
	captured := h.text_edit.dragging || h.label_sel.dragging || (h.pointer.active && h.pointer.region != .Interior)
	menu_consumed, menu_rebuild: bool
	if !captured || (ev.type != .MOUSE_MOTION && ev.type != .MOUSE_BUTTON_UP) {
		// An open dropdown list owns the pointer; a closed one only takes
		// presses that menus did not.
		popup_first := control_popup_is_open(h)
		if popup_first {
			menu_consumed, menu_rebuild = control_popup_handle_mouse_event(h, ev)
		}
		// A secondary press in an editable field with its own context menu
		// opens that menu at the press, after any spelling rows (#276); on
		// a misspelled word of another field it opens the spelling menu; on
		// a selectable read-only label it opens the copy context menu (#341).
		if !popup_first && h.menu.kind != .Menu_Bar && ev.type == .MOUSE_BUTTON_DOWN && ev.button.button == sdl.BUTTON_RIGHT {
			menu_consumed, menu_rebuild = field_menu_handle_press(h, ev)
			if !menu_consumed && !menu_is_open(&h.menu) {
				menu_consumed, menu_rebuild = spell_handle_mouse_event(h, ev)
			}
			if !menu_consumed && !menu_is_open(&h.menu) {
				menu_consumed, menu_rebuild = label_sel_menu_handle_press(h, ev)
			}
		}
		if !menu_consumed {
			menu_consumed, menu_rebuild = menu_handle_mouse_event(h, ev)
		}
		if !menu_consumed && !popup_first {
			menu_consumed, menu_rebuild = control_popup_handle_mouse_event(h, ev)
		}
	}
	if menu_rebuild {
		if !host_rebuild_frame(h) {
			return false
		}
	}
	if menu_consumed { return true }
	if !captured {
		scroll_consumed, scroll_rebuild := scroll_handle_mouse(h, ev)
		if scroll_rebuild {
			// A scroll bar drag moves the frame when it can (#506).
			if !host_scroll_refresh(h) {
				return false
			}
		}
		if scroll_consumed { return true }
	}
	#partial switch ev.type {
	case .WINDOW_MOUSE_ENTER:
		if h.window != nil && sdl.GetMouseFocus() == h.window {
			mouse_state_logical(h.window, &h.hover.point.x, &h.hover.point.y)
			h.hover.has_point, h.hover.outside = true, false
			h.hover.refresh_cursor = true
			h.hover.target.dirty = true
		}
	case .WINDOW_MOUSE_LEAVE:
		hover_note_leave(h)
	case .MOUSE_MOTION:
		inline_link_note_motion(h, {ev.motion.x, ev.motion.y})
		link_click_pending := h.inline_text.press.active && !h.inline_text.press.dragged
		if h.text_edit.dragging && !link_click_pending {
			if text_edit_drag_move(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, ev.motion.x, h.app.editable_text_targets, ev.motion.y, h.app.multiline_text_targets) {
				h.needs_redraw = true
			}
		}
		if h.label_sel.dragging && !link_click_pending {
			if label_sel_drag_move(h, ev.motion.x, ev.motion.y) {
				h.needs_redraw = true
			}
		}
		pres := pointer_handle_event(&h.pointer, h.frame, ev, h.app.on_pointer, h.app.user_data)
		if pres.changed {
			if !host_rebuild_frame(h) {
				return false
			}
		}
		if ev.motion.which != sdl.TOUCH_MOUSEID && !pres.consumed && !h.text_edit.dragging && !h.label_sel.dragging {
			if inline_link_update_hover(h, {ev.motion.x, ev.motion.y}, false) {
				h.needs_redraw = true
			}
			id, hit := dagda.hit_test(h.frame, {x = ev.motion.x, y = ev.motion.y})
			if hit != h.has_hovered || (hit && id != h.hovered_id) {
				h.has_hovered = hit
				h.hovered_id = hit ? id : 0
				h.needs_redraw = true
			}
		}

	case .MOUSE_BUTTON_DOWN:
		if !h.focus.ring_hidden {
			h.focus.ring_hidden = true // pointer use hides the ring
			h.needs_redraw = true
		}
		if ev.button.button == sdl.BUTTON_LEFT {
			hover, zoned := hover_target(h, h.hover.point)
			id, hit, region := hover.target_id, hover.has_target, hover.region
			if hover_over_menu(h, h.hover.point) {
				hover_set_cursor(h, .Default)
			} else {
				hover_set_cursor(h, hover_shape(h, hover))
			}
			// An open modal makes presses outside it inert, including on empty
			// canvas (#179).
			if host_press_blocked(h, hit, id, hover_over_menu(h, h.hover.point)) {
				h.needs_redraw = true
				return true
			}
			press_mods := host_pointer_modifiers(h, ev.button.which)
			if h.app.text_edit.enabled {
				editable := hit && text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id)
				// A canvas may claim a modified press inside an editable
				// label before text handling sees it (#259): the field (or
				// any other) leaves editing and App.on_pointer gets the press.
				claimed := false
				if editable && region == .Interior && press_mods != {} && h.frame.has_canvas && h.app.claim_modified_press != nil {
					claimed = h.app.claim_modified_press(h.app.user_data, hover, press_mods)
				}
				if claimed {
					if text_edit_blur(&h.text_edit, h.ime_window) {
						h.needs_redraw = true
					}
				} else if editable && region == .Interior {
					_ = label_sel_clear(&h.label_sel)
					_ = focus_clear(&h.focus)
					clicks := ev.button.clicks > 0 ? ev.button.clicks : 1
					_ = inline_link_arm_press(h, {ev.button.x, ev.button.y}, clicks, .Shift in press_mods)
					started, changed := text_edit_press_id(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, id, ev.button.x, h.app.editable_text_targets, .Shift in press_mods, ev.button.y, h.app.multiline_text_targets, clicks)
					if changed {
						h.needs_redraw = true
					}
					if !started || zoned {
						return true
					}
				} else if !editable && h.text_edit.focused {
					keep := h.app.keep_text_focus_on_press != nil && h.app.keep_text_focus_on_press(h.app.user_data, hover)
					// In an open modal, a press on a passive element (its
					// panel, a label) keeps the field and its preedit: focus
					// has nowhere else to go inside the trap (#179).
					if !keep && !dagda.text_selectable(h.frame, id) && host_press_keeps_modal_text(h, hit, id) {
						keep = true
					}
					if !keep && text_edit_blur(&h.text_edit, h.ime_window) {
						h.needs_redraw = true
					}
				}
			}
			// Read-only selectable label selection (#341) and inline link press (#342):
			// in a selectable label, arming both lets a drag select text while
			// a click without drag activates the link on release.
			if hit && region == .Interior && dagda.text_selectable(h.frame, id) {
				_ = focus_clear(&h.focus)
				clicks := ev.button.clicks > 0 ? ev.button.clicks : 1
				_ = inline_link_arm_press(h, {ev.button.x, ev.button.y}, clicks, .Shift in press_mods)
				if label_sel_press(h, id, ev.button.x, ev.button.y, clicks, .Shift in press_mods) {
					h.needs_redraw = true
					return true
				}
			} else if label_sel_clear(&h.label_sel) {
				h.needs_redraw = true
			}
			if hit && region == .Interior && !text_edit_is_target(h.app.text_edit, h.app.editable_text_targets, id) {
				clicks := ev.button.clicks > 0 ? ev.button.clicks : 1
				if inline_link_arm_press(h, {ev.button.x, ev.button.y}, clicks, .Shift in press_mods) {
					_ = focus_clear(&h.focus)
					h.needs_redraw = true
					return true
				}
			}
			// A focusable element in a focus scope takes keyboard focus on
			// press, unless an editable field kept text focus (#179).
			if hit && !h.text_edit.focused && host_press_takes_focus(h, id) {
				if host_set_keyboard_focus(h, id) {
					h.needs_redraw = true
				}
			}
			h.has_pressed = hit
			h.pressed_id = hit ? id : 0
			pres := pointer_handle_event(&h.pointer, h.frame, ev, h.app.on_pointer, h.app.user_data, region, press_mods)
			if pres.changed {
				if !host_rebuild_frame(h) {
					return false
				}
			}
			if !pres.suppress_click {
				local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
				local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
				if dagda.click(h.frame, {x = ev.button.x, y = ev.button.y}, local_handler, &local_action) == .Applied {
					if !host_rebuild_frame(h) {
						return false
					}
				} else {
					h.needs_redraw = true
				}
			} else if !pres.changed {
				h.needs_redraw = true
			}
		} else if ev.button.button == sdl.BUTTON_RIGHT && h.pointer.active {
			pres := host_handle_pointer_cancel_event(h, ev)
			if pres.changed {
				if !host_rebuild_frame(h) {
					return false
				}
			}
		}

	case .MOUSE_BUTTON_UP:
		if ev.button.button == sdl.BUTTON_LEFT {
			edge_capture := h.pointer.active && h.pointer.region != .Interior
			inline_link_note_motion(h, {ev.button.x, ev.button.y})
			link_click_pending := h.inline_text.press.active && !h.inline_text.press.dragged
			if h.text_edit.dragging {
				if !link_click_pending && text_edit_drag_move(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, ev.button.x, h.app.editable_text_targets, ev.button.y, h.app.multiline_text_targets) {
					h.needs_redraw = true
				}
				text_edit_drag_end(&h.text_edit)
			}
			if h.label_sel.dragging {
				if !link_click_pending && label_sel_drag_move(h, ev.button.x, ev.button.y) {
					h.needs_redraw = true
				}
				label_sel_drag_end(&h.label_sel)
			}
			link_activated, link_redraw := inline_link_release(h, {ev.button.x, ev.button.y})
			if link_redraw {
				h.needs_redraw = true
			}
			if link_activated {
				if !host_rebuild_frame(h) {
					return false
				}
			}
			press_mods := h.pointer.modifiers
			pres := pointer_handle_event(&h.pointer, h.frame, ev, h.app.on_pointer, h.app.user_data)
			if h.has_pressed {
				h.has_pressed = false
				h.pressed_id = 0
				h.needs_redraw = true
			}
			if pres.changed {
				if !host_rebuild_frame(h) {
					return false
				}
			}
			if !edge_capture && pres.consumed && !pres.suppress_click && pres.has_click_id {
				local_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Local, host = h}
				local_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
				previous_click := activation_click
				activation_click = {press_mods, max(ev.button.clicks, 1)}
				applied := pointer_try_activate(
					h.frame,
					{x = ev.button.x, y = ev.button.y},
					pres.click_target_id,
					local_handler,
					&local_action,
				)
				activation_click = previous_click
				if applied {
					if !host_rebuild_frame(h) {
						return false
					}
				}
			}
		}
	}
	return true
}

// Quit_Hint_Override remembers the caller's SDL_QUIT_ON_LAST_WINDOW_CLOSE
// while a run with App.on_close_request holds it at "0".
@(private="package")
// Hint_Guard changes one SDL hint for a run and gives the caller's value
// back afterwards, at the caller's priority (see hint_guard_set).
Hint_Guard :: struct {
	name:      cstring,
	active:    bool,              // the run wrote the hint and must restore it
	had_prev:  bool,              // the caller had a value (set in code or in the environment)
	prev:      cstring,           // that value, NUL-terminated, owned through allocator
	priority:  sdl.HintPriority,  // lowest priority that could replace it
	allocator: runtime.Allocator,
}

Quit_Hint_Override :: Hint_Guard

// hint_guard_set writes value to the hint name for a run, or, with
// fill_only, writes it only when the hint is unset and otherwise rewrites the
// caller's own value in place. Either way it first takes an owned copy of
// the caller's value and returns ok=false, with SDL unchanged, when it
// cannot; run then reports a failed startup.
//
// SDL exposes no priority getter, so the guard probes priorities from lowest
// to highest. The first one SDL accepts is the lowest that can replace the
// caller's value: the caller's own priority for a value set in code, or
// OVERRIDE for one from the environment (SDL reads SDL_VIDEO_DRIVER and the
// legacy SDL_VIDEODRIVER alike). hint_guard_restore writes the value back at
// that priority, so a caller's OVERRIDE still wins over a conflicting
// environment value and a lower-priority write is still refused. The value is
// saved even when the run does not change it, because run ends with
// SDL_Quit, which clears hints set in code. The saved copy is the
// NUL-terminated string the restore hands to SDL, so teardown never
// allocates.
//
// Limit: the guard restores the effective value, not which source supplied
// it. When an environment value and a code value at OVERRIDE are equal, the
// restore sees the environment fallback already matching and leaves it at
// that; the code value is not written back, which shows only if the
// environment value later changes or is removed.
@(private="package")
hint_guard_set :: proc(name: cstring, value: cstring, fill_only := false, allocator := context.allocator) -> (o: Hint_Guard, ok: bool) {
	o.name = name
	o.allocator = allocator
	if cur := sdl.GetHint(name); cur != nil {
		v := string(cur)
		prev, err := strings.clone_to_cstring(v, allocator)
		if err != nil || prev == nil || string(prev) != v {
			if prev != nil {
				delete(prev, allocator)
			}
			return {}, false
		}
		o.prev = prev
		o.had_prev = true
	}
	target := value
	if fill_only && o.had_prev {
		target = o.prev
	}
	for priority in sdl.HintPriority {
		if sdl.SetHintWithPriority(name, target, priority) {
			o.priority = priority
			o.active = true
			return o, true
		}
	}
	if o.prev != nil {
		delete(o.prev, allocator)
	}
	return {}, false
}

// hint_guard_restore puts the caller's value back after the run (deferred
// so it runs after SDL_Quit and after a failed SDL_Init). ResetHint drops the
// run's value and falls back to the environment or SDL's default; when that
// differs from what the caller had, the value is written again at the
// priority hint_guard_set found.
@(private="package")
hint_guard_restore :: proc(o: ^Hint_Guard) {
	if !o.active {
		return
	}
	_ = sdl.ResetHint(o.name)
	if o.had_prev {
		after := sdl.GetHint(o.name)
		if after == nil || string(after) != string(o.prev) {
			_ = sdl.SetHintWithPriority(o.name, o.prev, o.priority)
		}
	}
	if o.prev != nil {
		delete(o.prev, o.allocator)
	}
	o^ = {}
}

// quit_hint_override holds SDL_QUIT_ON_LAST_WINDOW_CLOSE at "0" for a run.
@(private="package")
quit_hint_override :: proc(allocator := context.allocator) -> (o: Quit_Hint_Override, ok: bool) {
	return hint_guard_set(sdl.HINT_QUIT_ON_LAST_WINDOW_CLOSE, "0", false, allocator)
}

@(private="package")
quit_hint_restore :: proc(o: ^Quit_Hint_Override) {
	hint_guard_restore(o)
}

// host_close_allowed asks App.on_close_request, when set, whether a
// person's close request (close button or platform quit) may end the run.
host_close_allowed :: proc(h: ^Host) -> bool {
	if h.app.on_close_request == nil {
		return true
	}
	return h.app.on_close_request(h.app.user_data)
}

@(private = "package")
host_window_is_fullscreen :: proc(h: ^Host) -> bool {
	if h.fullscreen_ops.is_active != nil {
		return h.fullscreen_ops.is_active(h.window)
	}
	if h.window == nil {
		return h.fullscreen
	}
	return .FULLSCREEN in sdl.GetWindowFlags(h.window)
}

@(private = "package")
host_window_size_changed :: proc(h: ^Host) -> bool {
	if h.window == nil {
		return false
	}
	w, height, ok := window_logical_size(h.window)
	if !ok {
		return false
	}
	return w != h.viewport.width || height != h.viewport.height
}

// host_sync_fullscreen_state updates h.fullscreen when the window's observed
// fullscreen state changes and notifies App.on_fullscreen once per actual
// transition.
@(private = "package")
host_sync_fullscreen_state :: proc(h: ^Host, actual: bool) -> (changed: bool, needs_rebuild: bool) {
	if actual == h.fullscreen {
		return false, false
	}
	h.fullscreen = actual
	h.hover.await_visible_request = !actual
	if !actual && h.hover.shape == .Hidden {
		hover_set_cursor(h, .Default)
	}
	h.hover.refresh_cursor = true
	if h.app.on_fullscreen != nil {
		needs_rebuild = h.app.on_fullscreen(h.app.user_data, actual)
	}
	return true, needs_rebuild
}

// host_apply_fullscreen_request issues one borderless desktop fullscreen
// request to SDL when the target differs from the window's observed state OR
// when the app reverses its last accepted request. An SDL observation has
// no request ID and can belong to an earlier transition. Keep the last
// requested target across observations so an old event cannot mask a reversal.
// Ordinary frame rebuilds never call this procedure.
@(private = "package")
host_apply_fullscreen_request :: proc(h: ^Host, target: bool, target_display: Display_Id = 0) -> (needs_rebuild: bool) {
	if h.display_sim != nil && h.display_sim.active {
		if h.display_sim.refuse_fullscreen {
			return false
		}
		if target {
			if target_display != 0 {
				info, found := display_sim_find(h.display_sim, target_display)
				if !found {
					return false
				}
				if !h.display_sim.refuse_placement && h.observed_display != target_display {
					h.observed_display = target_display
					win_id := active_dispatch_window_id != 0 ? active_dispatch_window_id : Window_Id(1)
					ev := Display_Event{
						kind      = .Window_Moved,
						display   = target_display,
						info      = info,
						has_info  = true,
						window_id = win_id,
						simulated = true,
					}
					if active_window_session != nil {
						multi_notify_display_event(active_window_session, ev)
					} else if host_notify_display_event(h, ev) {
						needs_rebuild = true
					}
				}
			}
			h.has_fullscreen_request = true
			h.last_fullscreen_request = true
			changed, cb_rb := host_sync_fullscreen_state(h, true)
			return needs_rebuild || changed || cb_rb
		}
		h.has_fullscreen_request = true
		h.last_fullscreen_request = false
		changed, cb_rb := host_sync_fullscreen_state(h, false)
		return needs_rebuild || changed || cb_rb
	}

	_, pre_rebuild := host_sync_fullscreen_state(h, host_window_is_fullscreen(h))
	needs_rebuild = pre_rebuild
	cur_display := h.window != nil ? Display_Id(sdl.GetDisplayForWindow(h.window)) : h.observed_display
	display_change := target && target_display != 0 && target_display != cur_display
	reversing := h.has_fullscreen_request && h.last_fullscreen_request != target
	if h.fullscreen == target && !reversing && !display_change {
		return needs_rebuild
	}
	if target && target_display != 0 && h.window != nil && h.fullscreen_ops.set == nil {
		// Verify target display exists before attempting placement.
		tmp_rect: sdl.Rect
		if !sdl.GetDisplayBounds(sdl.DisplayID(target_display), &tmp_rect) {
			return needs_rebuild
		}
		// Borderless desktop fullscreen (SDL3 defaults fullscreen mode to desktop
		// without changing the real display resolution).
		if h.fullscreen && cur_display != target_display {
			_ = sdl.SetWindowFullscreen(h.window, false)
		}
		pos := sdl.WINDOWPOS_CENTERED_DISPLAY(c.int(target_display))
		_ = sdl.SetWindowPosition(h.window, pos, pos)
	}
	ok := false
	if h.fullscreen_ops.set != nil {
		ok = h.fullscreen_ops.set(h.window, target)
	} else if h.window != nil {
		ok = sdl.SetWindowFullscreen(h.window, target)
	}
	if ok {
		h.has_fullscreen_request = true
		h.last_fullscreen_request = target
		_, post_rebuild := host_sync_fullscreen_state(h, host_window_is_fullscreen(h))
		if h.window != nil {
			after_disp := Display_Id(sdl.GetDisplayForWindow(h.window))
			if after_disp != 0 && after_disp != h.observed_display {
				h.observed_display = after_disp
				primary_id := Display_Id(sdl.GetPrimaryDisplay())
				info, has_info := display_query_live_one(after_disp, primary_id)
				defer if has_info { delete(info.name) }
				win_id := active_dispatch_window_id != 0 ? active_dispatch_window_id : Window_Id(1)
				ev := Display_Event{
					kind      = .Window_Moved,
					display   = after_disp,
					info      = info,
					has_info  = has_info,
					window_id = win_id,
				}
				if active_window_session != nil {
					multi_notify_display_event(active_window_session, ev)
				} else if host_notify_display_event(h, ev) {
					needs_rebuild = true
				}
			}
		}
		if post_rebuild || host_window_size_changed(h) {
			needs_rebuild = true
		}
	}
	return needs_rebuild
}

@(private = "package")
host_handle_window_event :: proc(h: ^Host, ev: ^sdl.Event) -> bool {
	if h.window != nil && ev.window.windowID != 0 && ev.window.windowID != sdl.GetWindowID(h.window) {
		return true
	}
	#partial switch ev.type {
	case .WINDOW_ENTER_FULLSCREEN:
		changed, cb_rebuild := host_sync_fullscreen_state(h, true)
		if changed || cb_rebuild || host_window_size_changed(h) {
			return host_rebuild_frame(h)
		}
	case .WINDOW_LEAVE_FULLSCREEN:
		changed, cb_rebuild := host_sync_fullscreen_state(h, false)
		if changed || cb_rebuild || host_window_size_changed(h) {
			return host_rebuild_frame(h)
		}
	case .WINDOW_DISPLAY_CHANGED:
		lcd_window_refresh(h)
		if h.display_sim != nil && h.display_sim.active {
			return true
		}
		new_disp := Display_Id(ev.window.data1)
		if new_disp == 0 && h.window != nil {
			new_disp = Display_Id(sdl.GetDisplayForWindow(h.window))
		}
		if new_disp != 0 && new_disp != h.observed_display {
			h.observed_display = new_disp
			primary_id := Display_Id(sdl.GetPrimaryDisplay())
			info, has_info := display_query_live_one(new_disp, primary_id)
			defer if has_info { delete(info.name) }
			win_id := active_dispatch_window_id != 0 ? active_dispatch_window_id : Window_Id(1)
			de := Display_Event{
				kind      = .Window_Moved,
				display   = new_disp,
				info      = info,
				has_info  = has_info,
				window_id = win_id,
			}
			cb_rb := false
			if active_window_session != nil {
				multi_notify_display_event(active_window_session, de)
			} else {
				cb_rb = host_notify_display_event(h, de)
			}
			if cb_rb || host_window_size_changed(h) {
				return host_rebuild_frame(h)
			}
		}
	case .WINDOW_DISPLAY_SCALE_CHANGED:
		lcd_window_refresh(h)
		if h.display_sim != nil && h.display_sim.active {
			return true
		}
		disp := h.window != nil ? Display_Id(sdl.GetDisplayForWindow(h.window)) : h.observed_display
		if disp != 0 {
			h.observed_display = disp
			primary_id := Display_Id(sdl.GetPrimaryDisplay())
			info, has_info := display_query_live_one(disp, primary_id)
			defer if has_info { delete(info.name) }
			win_id := active_dispatch_window_id != 0 ? active_dispatch_window_id : Window_Id(1)
			de := Display_Event{
				kind      = .Rescaled,
				display   = disp,
				info      = info,
				has_info  = has_info,
				window_id = win_id,
			}
			if active_window_session != nil {
				multi_notify_display_event(active_window_session, de)
			} else {
				_ = host_notify_display_event(h, de)
			}
		}
		return host_rebuild_frame(h)
	case .WINDOW_EXPOSED, .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED:
		if ev.type == .WINDOW_PIXEL_SIZE_CHANGED { lcd_window_refresh(h) }
		_, _ = host_sync_fullscreen_state(h, host_window_is_fullscreen(h))
		return host_rebuild_frame(h)
	}
	return true
}

// host_init_window_resources initializes per-window host state after
// SDL_CreateWindowAndRenderer succeeds. Shared by single-window run and
// multi-window open_window so new per-Host subsystems apply to every window.
@(private = "package")
host_init_window_resources :: proc(h: ^Host, control_stdin: bool, reduced_motion := false, driven_clock := false, video_driver := "") {
	host_clock_init(h, driven_clock, video_driver)
	h.ime_window = control_stdin ? nil : h.window
	if control_stdin {
		h.clipboard = memory_clipboard_interface(&h.mem_clipboard)
	}
	if reduced_motion {
		h.reduced_motion_override = .On
	}
	if h.app.text_edit.enabled {
		h.caret_blink = caret_blink_init_at(h.window, host_clock_now(h))
	}
	h.tooltip = tooltip_init()
	native_menu_init(h, video_driver)
	damage_init(&h.damage, h.app.disable_dirty_regions)
	// The title bar colours are first applied by appearance_init, once the
	// system scheme is known (#449).
}

// host_destroy_window_resources releases all per-window host resources in
// teardown order (glyph textures before renderer, renderer before window).
// Shared by single-window run and multi-window teardown so new per-Host
// allocations (#179, #161, #170, #178) cannot drift between modes.
@(private = "package")
host_destroy_window_resources :: proc(h: ^Host) {
	host_tasks_destroy(h)
	native_menu_destroy(h)
	title_bar_color_platform_destroy(h)
	material_destroy(h)
	host_report_composition(h, {})
	host_destroy_notifications(h)
	secure_input_release(&h.secure_input)
	delete(h.field_styles)
	delete(h.masked_fields)
	scroll_destroy(&h.scroll)
	delete(h.styled_text_aligns)
	delete(h.paragraph_indents)
	delete(h.paragraph_tabs)
	delete(h.paragraph_spacings)
	delete(h.tab_stops)
	delete(h.text_families)
	delete(h.styled_text_spans)
	delete(h.styled_texts)
	delete(h.rotations)
	delete(h.gradients)
	delete(h.gradient_stops)
	delete(h.shadows)
	delete(h.shadow_index)
	paint_index_destroy(&h.paint_index)
	delete(h.line_extents)
	delete(h.surface_reports)
	delete(h.chrome_text_notes)
	delete(h.text_paths)
	delete(h.color_swatches)
	delete(h.color_entries)
	delete(h.dropdown_options)
	delete(h.dropdown_entries)
	delete(h.tooltips)
	delete(h.focus_scopes)
	delete(h.open_modals)
	delete(h.toolbar_memory)
	delete(h.toggle_buttons)
	delete(h.button_styles)
	delete(h.label_styles)
	delete(h.frame_el_index)
	delete(h.graphics_index)
	delete(h.label_style_index)
	delete(h.button_style_index)
	delete(h.selectable_text_targets)
	label_sel_destroy(&h.label_sel)
	inline_text_destroy(&h.inline_text)
	dagda.frame_destroy(&h.frame)
	keymap_state_destroy(&h.keymap)
	host_clock_destroy(&h.clock)
	perf_destroy(&h.perf)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	delete(h.driver_menu_labels)
	delete(h.driver_menu_access_keys)
	delete(h.driver_menu_tree)
	delete(h.driver_menu_checks)
	dagda.frame_destroy(&h.driver_frame)
	spell_destroy(h)
	palette_destroy(h)
	text_edit_destroy(&h.text_edit)
	host_clear_pending_text_cmd_edit(h)
	file_dialog_destroy(&h.file_dialog)
	drop_destroy(&h.drop)
	// Release cached glyph textures before DestroyRenderer frees the renderer.
	font_destroy_textures(&h.font)
	destroy_image_cache(h)
	gradient_cache_destroy(&h.gradient_cache)
	shadow_cache_destroy(&h.shadow_cache)
	for layer in h.custom_layers { delete(layer.image.pixels) }
	delete(h.custom_layers)
	image_fill_cache_destroy(&h.image_fill_cache)
	surface_cache_destroy(&h.surface_cache)
	text_path_cache_destroy(&h.text_path_cache)
	damage_destroy(&h.damage)
	backdrop_blur_destroy(&h.backdrop_blur)
	overlay_motion_destroy(&h.overlay_motion)
	if h.renderer != nil {
		sdl.DestroyRenderer(h.renderer)
		h.renderer = nil
	}
	hover_destroy(&h.hover)
	tray_destroy(&h.tray)
	if h.window != nil {
		sdl.DestroyWindow(h.window)
		h.window = nil
	}
	host_clear_control_cstrs(h)
	display_sim_destroy(&h.own_display_sim)
	h.display_sim = nil
	delete(h.queued_control_cstrs)
	host_clear_control_drops(h)
	delete(h.queued_control_drops)
	transition_state_destroy(&h.transitions)
	memory_clipboard_destroy(&h.mem_clipboard)
	// Last: the frame and every resolved table that borrowed from the
	// rebuild generations are gone.
	temp_generations_destroy(&h.temp_generations)
}

// host_enable_vsync paces an interactive window to the display refresh (#455),
// so a high-rate scroll or motion stream presents once per refresh instead of
// drawing frames nobody sees. Scripted and --control-stdin runs stay unpaced.
@(private = "package")
host_enable_vsync :: proc(h: ^Host, control_stdin, scripted: bool) {
	if h.renderer == nil || control_stdin || scripted {
		return
	}
	driver := sdl.GetCurrentVideoDriver()
	if driver == nil || string(driver) == "dummy" {
		return
	}
	h.present_pace.enabled = sdl.SetRenderVSync(h.renderer, 1)
}

// wheel_events_merge reports whether next continues the same scroll as ev:
// same window, device and direction flag, finite deltas, and no axis that
// reverses. A reversal must not merge, because an offset clamped at an edge
// between the two events would end somewhere else.
@(private = "package")
wheel_events_merge :: proc(ev, next: sdl.MouseWheelEvent) -> bool {
	finite :: proc(v: f32) -> bool { return !math.is_nan(v) && !math.is_inf(v) }
	ev_discrete := ev.integer_x != 0 || ev.integer_y != 0
	next_discrete := next.integer_x != 0 || next.integer_y != 0
	return next.windowID == ev.windowID &&
	       next.which == ev.which &&
	       next.direction == ev.direction &&
	       ev_discrete == next_discrete &&
	       finite(ev.x) && finite(ev.y) && finite(next.x) && finite(next.y) &&
	       ev.x * next.x >= 0 && ev.y * next.y >= 0
}

// host_coalesce_queued_wheel_event adds the queued MOUSE_WHEEL events that
// continue ev's scroll (wheel_events_merge) into ev, so high-rate trackpads
// and mice trigger a single rebuild and repaint per batch (#455). The event
// that ends the run, if any, is returned in next_ev.
@(private = "package")
host_coalesce_queued_wheel_event :: proc(ev: ^sdl.Event, next_ev: ^sdl.Event) -> (has_next: bool) {
	if ev == nil || ev.type != .MOUSE_WHEEL || next_ev == nil {
		return false
	}
	peek: sdl.Event
	for sdl.PollEvent(&peek) {
		if peek.type != .MOUSE_WHEEL || !wheel_events_merge(ev.wheel, peek.wheel) {
			next_ev^ = peek
			return true
		}
		ev.wheel.x += peek.wheel.x
		ev.wheel.y += peek.wheel.y
		ev.wheel.integer_x += peek.wheel.integer_x
		ev.wheel.integer_y += peek.wheel.integer_y
		ev.wheel.mouse_x = peek.wheel.mouse_x
		ev.wheel.mouse_y = peek.wheel.mouse_y
		ev.wheel.timestamp = peek.wheel.timestamp
	}
	return false
}

// host_dispatch_window_event_body handles one per-window SDL event (everything
// except app-level QUIT and WINDOW_CLOSE_REQUESTED, which depend on single- vs
// multi-window close policy). Shared by run and run_multi.
@(private = "package")
host_dispatch_window_event_body :: proc(
	h: ^Host,
	ev: ^sdl.Event,
	video_driver: string,
	next_ev: ^sdl.Event,
) -> (ok: bool, has_next: bool) {
	ok, has_next = host_dispatch_window_event_inner(h, ev, video_driver, next_ev)
	// KeyTip level changes (#325) this event made without a rebuild (Escape
	// stepping back, a click or focus loss leaving) reach the app here.
	if ok && keytips_flush_level_events(h) && !h.closing {
		if h.tray.window_hidden {
			host_sync_driver_frame(h)
		} else if !host_rebuild_frame(h) {
			return false, false
		}
	}
	return
}

@(private = "file")
host_dispatch_window_event_inner :: proc(
	h: ^Host,
	ev: ^sdl.Event,
	video_driver: string,
	next_ev: ^sdl.Event,
) -> (ok: bool, has_next: bool) {
	// The development inspector (#184) takes input while it is open; compiled
	// out (a constant false) without -define:DAGDA_INSPECTOR=true.
	if inspector_handle_event(h, ev) {
		return true, false
	}
	if h.app.text_edit.enabled && caret_blink_event(&h.caret_blink, ev, h.text_edit.dragging, host_clock_now(h)) && h.text_edit.focused {
		h.needs_redraw = true
	}
	if tooltip_observe_event(h, ev) {
		// Escape dismissed a shown tooltip; nothing else sees it.
		h.needs_redraw = true
		return true, false
	}
	if ev.type != .MOUSE_WHEEL && !scroll_flush_deferred_rebuild(h) {
		return false, false
	}
	if h.control_drop_event_type != 0 && u32(ev.type) == h.control_drop_event_type {
		return host_dispatch_control_drop_event(h, ev), false
	}
	#partial switch ev.type {
	case .RENDER_TARGETS_RESET:
		damage_invalidate_all(&h.damage)
		backdrop_blur_reset_targets(&h.backdrop_blur)
		h.needs_redraw = true
		return true, false
	case .RENDER_DEVICE_RESET, .RENDER_DEVICE_LOST:
		damage_reset_target(&h.damage)
		backdrop_blur_reset_targets(&h.backdrop_blur)
		h.needs_redraw = true
		return true, false
	case .WINDOW_EXPOSED, .WINDOW_RESIZED, .WINDOW_PIXEL_SIZE_CHANGED, .WINDOW_ENTER_FULLSCREEN, .WINDOW_LEAVE_FULLSCREEN, .WINDOW_DISPLAY_CHANGED, .WINDOW_DISPLAY_SCALE_CHANGED:
		return host_handle_window_event(h, ev), false
	case .DISPLAY_ORIENTATION:
		lcd_window_refresh(h)
		return true, false
	case .DISPLAY_ADDED, .DISPLAY_REMOVED, .DISPLAY_MOVED, .DISPLAY_CONTENT_SCALE_CHANGED, .DISPLAY_DESKTOP_MODE_CHANGED, .DISPLAY_CURRENT_MODE_CHANGED:
		lcd_window_refresh(h)
		return host_handle_display_event(h, ev), false
	case .WINDOW_MOUSE_ENTER, .WINDOW_MOUSE_LEAVE, .MOUSE_MOTION, .MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP:
		return host_dispatch_mouse_event(h, ev), false
	case .PEN_MOTION:
		hover_note_pen_motion(h, {ev.pmotion.x, ev.pmotion.y})
		return true, false
	case .PEN_PROXIMITY_OUT:
		hover_note_leave(h)
		return true, false
	case .FINGER_DOWN, .FINGER_MOTION, .FINGER_UP, .FINGER_CANCELED:
		hover_note_touch(h)
		return true, false
	case .MOUSE_WHEEL:
		has_next := host_coalesce_queued_wheel_event(ev, next_ev)
		if h.popup.kind == .Dropdown {
			return host_dispatch_mouse_event(h, ev), has_next
		}
		if menu_is_open(&h.menu) || control_popup_is_open(h) {
			return true, has_next
		}
		scroll_consumed, scroll_ok := scroll_handle_wheel(h, ev, defer_rebuild = !PERF_TEST_SLOWDOWN)
		if !scroll_ok {
			return false, false
		}
		if scroll_consumed {
			if h.label_sel.dragging && label_sel_drag_move(h, ev.wheel.mouse_x, ev.wheel.mouse_y) {
				h.needs_redraw = true
			}
			return true, has_next
		}
		// The app's zoom and wheel handlers read the frame.
		if !scroll_flush_deferred_rebuild(h) {
			return false, false
		}
		zoom_consumed, zoom_ok := host_dispatch_zoom_event_ex(h, ev)
		if !zoom_ok {
			return false, false
		}
		if zoom_consumed {
			return true, has_next
		}
		return host_dispatch_wheel_event(h, ev), has_next
	case .PINCH_UPDATE:
		return host_dispatch_zoom_event(h, ev), false
	case .DROP_BEGIN, .DROP_POSITION, .DROP_FILE, .DROP_TEXT, .DROP_COMPLETE:
		return host_dispatch_drop_event(h, ev), false
	case .TEXT_EDITING, .TEXT_INPUT:
		return host_dispatch_queued_text_event(h, ev, video_driver, next_ev)
	case .SYSTEM_THEME_CHANGED, .LOCALE_CHANGED:
		if ev.type == .LOCALE_CHANGED { read_system_locale(h) }
		if appearance_refresh(h) && !h.closing {
			if !host_rebuild_frame(h) {
				return false, false
			}
			if !h.closing {
				h.needs_redraw = true
			}
		}
		return true, false
	case .WINDOW_FOCUS_GAINED:
		host_seed_held_modifiers(h, sdl.GetModState())
		host_notifications_on_focus_gained(h)
		host_sync_masked_input(h)
		native_menu_window_focused(h)
		// Observed by a11y_sync on the host loop to track real window focus.
		// Also refresh system appearance in case accessibility/motion settings
		// changed while unfocused.
		if appearance_refresh(h) && !h.closing {
			if !host_rebuild_frame(h) {
				return false, false
			}
			if !h.closing {
				h.needs_redraw = true
			}
		}
		return true, false
	case .KEY_DOWN, .KEY_UP, .WINDOW_FOCUS_LOST:
		needs_rebuild, has_pending_edit, pending_edit := host_dispatch_key_event(h, ev)
		if needs_rebuild {
			if !host_rebuild_frame(h) {
				if has_pending_edit {
					dagda.edit_destroy(&h.text_edit.session, &pending_edit)
				}
				return false, false
			} else if has_pending_edit {
				text_edit_apply_committed(&h.text_edit, h.ime_window, &h.font, h.frame, h.app.text_edit, &pending_edit, h.app.editable_text_targets, h.app.multiline_text_targets)
			}
		}
		return true, false
	}
	return true, false
}

run :: proc(app: App, opts: Run_Options = {}) -> int {
	startup_timing := startup_timing_begin(opts.timing)
	when !DRIVER_ENABLED {
		if !driver_check_run_options(opts) {
			return 2
		}
	}
	when FRAME_PROBE {
		probe_work = {}
		probe = {armed=.Startup}
		probe_begin(.Startup, 0)
	}
	signal_reset()
	signals_installed := platform_install_signals()
	defer platform_uninstall_signals(signals_installed)
	// run's one window is window 1, as {"op":"windows"} reports it.
	if opts.window_id > 1 {
		fmt.eprintf("--window %d: this app has one window, 1\n", opts.window_id)
		return 1
	}

	script: Script_Run
	if len(opts.script_path) > 0 {
		if !script_load(&script, opts.script_path) {
			script_destroy(&script)
			return 2
		}
	}
	defer script_destroy(&script)
	// A trace (or a script, whose calls steps read the callback records) puts
	// the tracer in front of the app's callbacks for the whole run. This defer
	// is registered before any host teardown, so it runs after it: callbacks
	// made while the host shuts down are still traced, and nothing traced can
	// run once tracer_active is cleared.
	tracer: Tracer
	tracing := len(opts.trace_path) > 0 || len(opts.script_path) > 0
	if len(opts.trace_path) > 0 && !tracer_open(&tracer, opts.trace_path) {
		return 2
	}
	h: Host
	// Platform hooks keep this host (macOS accessibility and native menus
	// in globals) until its destroy procs clear them, before run returns.
	// The rawptr conversion tells the compiler that this escape is intended.
	run_host := (^Host)(rawptr(&h))
	h.app = app
	// A script cannot answer a native panel, so in a --script run file
	// dialogs start in automated mode (#520); dialog-mode can turn it off.
	h.file_dialog.automated_mode = len(opts.script_path) > 0
	edit_trace_init(&h.edit_trace)
	defer edit_trace_destroy(&h.edit_trace)
	prev_tracer := tracer_active
	if tracing {
		tracer.h = &h
		h.app = tracer_wrap_app(&tracer, app)
		tracer_active = &tracer
		script.tracer = &tracer
		tracer.collect_calls = len(opts.script_path) > 0
	}
	defer if tracing {
		tracer_active = prev_tracer
		tracer_close(&tracer)
	}
	h.menu.highlighted = -1
	prev_callback_host := callback_host
	callback_host = &h
	defer callback_host = prev_callback_host
	headless := run_is_headless(opts)
	if si_exit, si_code := single_instance_try_enter(&h.single_instance, app.single_instance, headless); si_exit {
		return si_code
	}
	defer single_instance_stop(&h.single_instance)
	darwin_url_install(app.on_open_url != nil && !headless)
	defer darwin_url_uninstall()

	when ODIN_OS == .Windows {
		if app.text_edit.enabled {
			// Dagda renders the preedit. Windows owns the candidate list.
			sdl.SetHintWithPriority(sdl.HINT_IME_IMPLEMENTED_UI, "composition", .DEFAULT)
		}
	}
	// The close button must reach on_close_request once, as
	// WINDOW_CLOSE_REQUESTED, not again as a QUIT that SDL adds for the
	// last window. The caller's own value is put back on every exit path,
	// including a failed startup.
	quit_hint: Quit_Hint_Override
	if app.on_close_request != nil || tray_close_to_tray(app.tray) || tray_start_hidden(app.tray) {
		ok: bool
		quit_hint, ok = quit_hint_override()
		if !ok {
			fmt.eprintf("could not hold SDL_QUIT_ON_LAST_WINDOW_CLOSE for on_close_request: %s\n", sdl.GetError())
			return 1
		}
	}
	defer quit_hint_restore(&quit_hint)
	// A headless run picks dummy video and the software renderer unless
	// the caller chose; both guards give the caller's hints back on every
	// exit, and a guard that cannot snapshot fails the startup.
	video_hint, render_hint: Hint_Guard
	defer hint_guard_restore(&render_hint)
	defer hint_guard_restore(&video_hint)
	if headless {
		ok: bool
		video_hint, ok = hint_guard_set(sdl.HINT_VIDEO_DRIVER, HEADLESS_VIDEO_DRIVER, true)
		if ok {
			render_hint, ok = hint_guard_set(sdl.HINT_RENDER_DRIVER, HEADLESS_RENDER_DRIVER, true)
		}
		if !ok {
			fmt.eprintf("could not hold the SDL video and render hints for a headless run: %s\n", sdl.GetError())
			return 1
		}
	}
	if !sdl.Init({.VIDEO}) {
		fmt.eprintf("SDL_Init failed: %s\n", sdl.GetError())
		return 1
	}
	defer sdl.Quit()
	host_wake_init()
	startup_timing_phase(&startup_timing, &startup_timing.sdl_init_ms)

	deterministic := headless || appearance_is_headless_driver(string(sdl.GetCurrentVideoDriver()))
	if !font_init_ex(&h.font, appearance_use_system_fonts(deterministic), h.app.follow_desktop_font, lazy = true, ui_font = h.app.ui_font) {
		return 1
	}
	if h.app.disable_smooth_text { h.font.legacy_text = true }
	defer font_destroy(&h.font)
	startup_timing_phase(&startup_timing, &startup_timing.font_init_ms)
	if tracing {
		tracer_watch(&tracer)
	}
	defer if tracing {
		tracer_unwatch(&tracer)
	}

	title_cstr := strings.clone_to_cstring(len(app.title) > 0 ? app.title : "Dagda")
	defer delete(title_cstr)
	w := opts.width > 0 ? c.int(opts.width) : (app.width > 0 ? c.int(app.width) : 360)
	ht := opts.height > 0 ? c.int(opts.height) : (app.height > 0 ? c.int(app.height) : 180)
	window_flags: sdl.WindowFlags
	if !app.fixed_size { window_flags += {.RESIZABLE} }
	if host_high_density(headless, opts.density) { window_flags += {.HIGH_PIXEL_DENSITY} }
	if material_wants_transparent_window(app, deterministic) { window_flags += {.TRANSPARENT} }
	created_hidden := tray_start_hidden(app.tray) && !headless
	if created_hidden { window_flags += {.HIDDEN} }
	// With title bar colours, show the window only after they are on it,
	// so it never shows the system colour first (#449).
	colour_hidden := !created_hidden && title_bar_color_wants_hidden_start(app.palette, headless)
	if colour_hidden { window_flags += {.HIDDEN} }
	h.display_sim = &h.own_display_sim
	if !host_create_window_and_renderer(title_cstr, w, ht, window_flags, app.display, h.display_sim, &h.window, &h.renderer, &h.observed_display) {
		fmt.eprintf("SDL_CreateWindowAndRenderer failed: %s\n", sdl.GetError())
		return 1
	}
	lcd_window_init(&h, deterministic)
	control_stdin_on := false
	when DRIVER_ENABLED {
		control_stdin_on = opts.control_stdin
	}
	host_init_window_resources(&h, control_stdin_on, opts.reduced_motion, opts.driven_clock, string(sdl.GetCurrentVideoDriver()))
	defer host_destroy_window_resources(&h)
	startup_timing_phase(&startup_timing, &startup_timing.window_init_ms)

	diagnostics_active := len(opts.script_path) > 0
	when DRIVER_ENABLED {
		diagnostics_active ||= len(opts.socket_path) > 0 || opts.driver_auto
	}
	h.perf.enabled = diagnostics_active
	log_buf: Log_Buffer
	log_buffer_init(&log_buf, diagnostics_active)
	defer log_buffer_destroy(&log_buf)
	h.logs = &log_buf
	logger_data: Host_Logger_Data
	prev_logger := context.logger
	context.logger = diagnostics_active ? host_logger_wrap(&logger_data, &log_buf, prev_logger) : prev_logger
	defer context.logger = prev_logger
	// Under `dagda dev`: restore the window and the app's state before the
	// first frame; save them at exit while the window still exists.
	dev := dev_session_begin(h.window, app, headless)
	defer dev_session_end(&dev, h.window, app, &h)
	// Seed restored scroll offsets before the first resolution computes
	// geometry from them.
	dev_session_seed_scroll(&dev, &h)
	startup_timing_phase(&startup_timing, &startup_timing.dev_restore_ms)

	appearance_init(&h, deterministic)
	if colour_hidden && h.window != nil {
		_ = sdl.ShowWindow(h.window)
	}
	host_tray_init(&h, string(sdl.GetCurrentVideoDriver()), headless)
	if tray_should_start_hidden(h.app.tray, &h.tray, headless) {
		h.tray.window_hidden = true
	} else if created_hidden && h.window != nil {
		// Tray could not be created on a desktop video driver (e.g. GNOME
		// without a tray extension): show the window anyway so the app is
		// never unreachable. tray_native_active() remains false.
		_ = sdl.ShowWindow(h.window)
	}
	startup_timing_phase(&startup_timing, &startup_timing.appearance_ms)
	if !host_rebuild_frame(&h) {
		return 1
	}
	// Reconcile ID-backed material_regions once frame 1 exists so region-only
	// opaque windows (window_material == .None) report live regions_active
	// before first present.
	if !deterministic && h.material.window_transparent && len(h.app.material_regions) > 0 {
		prev_active := h.material.active
		prev_regions := h.material.regions_active
		material_sync(&h)
		if h.material.active != prev_active || h.material.regions_active != prev_regions {
			if !host_rebuild_frame(&h) {
				return 1
			}
		}
	}
	// Restore focus/caret/scroll from the previous dev run on this first
	// frame (the app's state already restored its content in
	// dev_session_begin), before anything is presented.
	dev_session_apply_ui(&dev, &h)
	startup_timing_phase(&startup_timing, &startup_timing.first_build_ms)

	srv: driver.Server
	// Wakes the loop when a driver socket needs it, so the loop need not
	// poll the sockets every 16 ms.
	driver_waker: driver.Waker
	driver_waker_tried: bool // started for the driver or the a11y bus
	// Registered on every run, like the view ops, so a script's driver steps
	// can see and answer dialogs (#191) as a socket client can. run_multi
	// registers the same list (host_register_window_ops + app-scope ops).
	if DRIVER_ENABLED || len(opts.script_path) > 0 {
		if host_register_run_ops(&srv, &h) != .None {
			return 1
		}
	}
	script.srv = &srv
	if tracing {
		srv.observer = tracer_observer(&tracer)
		b := trace_begin(&tracer, "start")
		strings.write_string(b, `,"script":`)
		if len(opts.script_path) > 0 { trace_quote(b, opts.script_path) } else { strings.write_string(b, "null") }
		fmt.sbprintf(b, `,"socket":%v,"control_stdin":%v,"video_driver":`, DRIVER_ENABLED && len(opts.socket_path) > 0, control_stdin_on)
		trace_quote(b, string(sdl.GetCurrentVideoDriver()))
		fmt.sbprintf(b, `,"revisions":%v`, app.edits.revision_of != nil)
		trace_end(&tracer)
	}
	when DRIVER_ENABLED {
		socket_path := opts.socket_path
		if opts.driver_auto {
			auto_path, has_auto := driver.registry_socket_path(os.get_pid(), context.temp_allocator)
			if !has_auto {
				fmt.eprintln("dagda: --driver: no private runtime directory for the driver socket (set DAGDA_RUNTIME_DIR)")
				return 1
			}
			socket_path = auto_path
		}
		if len(socket_path) > 0 {
			policy := app.driver_policy
			if len(opts.auth_token_file) > 0 {
				policy.enabled = true
				policy.token_file = opts.auth_token_file
			}
			if app.on_driver_clients != nil && policy.on_clients_changed == nil {
				policy.on_clients_changed = app.on_driver_clients
				policy.on_clients_changed_data = app.user_data
			}
			if policy.enabled {
				if !driver.server_start_with_policy(&srv, socket_path, policy) {
					return 1
				}
			} else {
				if !driver.server_start(&srv, socket_path) {
					return 1
				}
			}
		}
		defer driver.server_stop(&srv)
		if srv.active {
			driver_waker_tried = true
			_ = driver.waker_start(&driver_waker, host_wake)
		}
		// Declared after server_stop, so it runs first, while the sockets are open.
		defer driver.waker_stop(&driver_waker)
		registered_socket := ""
		if len(socket_path) > 0 {
			registered_socket = host_register_app(&h, socket_path, srv.policy.enabled)
		}
		defer if len(registered_socket) > 0 {
			driver.registry_unregister(os.get_pid(), registered_socket)
			delete(registered_socket)
		}
	}

	a11y_init(&h)
	defer a11y_destroy(&h)

	// Publish readiness only once every fallible startup step
	// has succeeded; a failed start leaves no live handle.
	rebuild_handle, registered := rebuild_register()
	if !registered {
		fmt.eprintln("could not register rebuild event")
		return 1
	}
	h.rebuild = rebuild_handle
	if app.rebuild_handle != nil {
		app.rebuild_handle^ = h.rebuild
	}
	if app.on_open_url != nil && !headless {
		darwin_url_set_wake(h.rebuild.event_type)
	}
	dev_session_watch(&dev, h.rebuild)
	if !host_deliver_launch_urls(&h) {
		rebuild_mark_closing(h.rebuild)
		rebuild_unregister(h.rebuild)
		return 1
	}
	host_updates_attach(&h)
	defer host_updates_detach(&h)
	startup_timing_phase(&startup_timing, &startup_timing.services_ms)
	if !headless { host_enable_vsync(&h, control_stdin_on, len(opts.script_path) > 0) }
	if !headless && !h.tray.window_hidden {
		_ = host_present(&h)
		startup_timing_phase(&startup_timing, &startup_timing.first_present_ms)
		startup_timing_emit(&startup_timing, &h, false)
	}
	if app.on_ready != nil {
		h.tray.visibility_changed = false
		app.on_ready(app.user_data, h.rebuild)
		if h.tray.visibility_changed {
			h.tray.visibility_changed = false
			if h.tray.window_hidden {
				host_sync_driver_frame(&h)
				host_tray_sync(&h)
			} else if !headless {
				if !host_rebuild_frame(&h) {
					rebuild_mark_closing(h.rebuild)
					rebuild_unregister(h.rebuild)
					return 1
				}
				_ = host_present(&h)
			}
		}
	}
	if headless {
		code := host_headless(&h, opts)
		startup_timing_phase(&startup_timing, &startup_timing.first_present_ms)
		startup_timing_emit(&startup_timing, &h, true)
		rebuild_mark_closing(h.rebuild)
		rebuild_unregister(h.rebuild)
		return code
	}

	when DRIVER_ENABLED {
		control_buf: [dynamic]u8
		defer delete(control_buf)
	}

	running := !h.quit_requested
	h.scroll.physics_enabled = len(opts.script_path) == 0 && !control_stdin_on
	scroll_init_env_overrides(&h.scroll)
	h.overlay_motion.enabled = overlay_motion_should_enable(opts.script_path, control_stdin_on, h.clock.driven, false)
	exit_code := 0
	wait_ms: c.int = (a11y_needs_fast_poll(&h) || h.single_instance.active) ? 16 : HOST_IDLE_WAIT_MS
	// DAGDA_IDLE_WAIT_MS lengthens the idle wait, so a test can show that
	// something wakes the loop itself instead of waiting for a poll (#487).
	if idle, ok := strconv.parse_int(os.get_env("DAGDA_IDLE_WAIT_MS", context.temp_allocator)); ok && idle > int(wait_ms) {
		wait_ms = c.int(min(idle, 60_000))
	}
	when DRIVER_ENABLED {
		if control_stdin_on || (srv.active && !driver_waker.active) {
			wait_ms = 16
		}
	}
	if len(opts.script_path) > 0 {
		wait_ms = 1 // a script step per pass
	}
	video_driver := string(sdl.GetCurrentVideoDriver())
	last_anim_tick := sdl.GetTicks()

	// Temp memory outside a rebuild lives for one pass of the loop.
	pass: Temp_Pass
	loop_temp := context.temp_allocator
	context.temp_allocator = temp_pass_allocator(&pass)
	for running && !signal_is_stopped() {
		defer temp_pass_end(&pass)
		ev: sdl.Event
		now := host_clock_now(&h)
		was_animating := !control_stdin_on && !h.clock.driven && (transition_has_active(&h.transitions) || overlay_motion_has_active(&h.overlay_motion) || scroll_has_active_frame_animation(&h))
		was_scroll_hold := !control_stdin_on && !h.clock.driven && !was_animating && scroll_has_active_motion(&h)
		eff_wait_ms := wait_ms
		if h.notifications.active && eff_wait_ms > HOST_NOTIFY_WAIT_MS {
			eff_wait_ms = HOST_NOTIFY_WAIT_MS
		}
		if !control_stdin_on && !h.clock.driven {
			if (transition_has_active(&h.transitions) || overlay_motion_has_active(&h.overlay_motion)) && eff_wait_ms > 16 {
				eff_wait_ms = 16
			}
			eff_wait_ms = scroll_wait_ms(&h, eff_wait_ms)
		}
		eff_wait_ms = present_pace_wait_ms(&h, eff_wait_ms)
		poll_wait_ms := h.clock.driven ? eff_wait_ms : appearance_wait_ms(&h, now, video_driver, image_anim_wait_ms(&h, now, host_clock_wait_ms(&h, now, keymap_wait_ms(&h, now, tooltip_wait_ms(&h.tooltip, now, caret_wait_ms(&h.caret_blink, now, eff_wait_ms, h.text_edit.focused))))))
		when DRIVER_ENABLED {
			// The waker also watches the a11y bus, so an idle loop with a
			// screen reader's bus connected sleeps instead of polling it.
			wait_extra: [1]driver.Socket_Poll_Request
			extra := wait_extra[:0]
			if fd, ok := a11y_wait_fd(&h); ok {
				wait_extra[0] = {fd = driver.Socket_Handle(fd), want_read = true}
				extra = wait_extra[:]
			}
			if srv.active || len(extra) > 0 {
				if !driver_waker_tried {
					driver_waker_tried = true
					_ = driver.waker_start(&driver_waker, host_wake)
				}
				if !driver.waker_arm(&driver_waker, &srv, extra) {
					poll_wait_ms = min(poll_wait_ms, 16) // nothing wakes the loop for these sockets
				}
			}
		} else {
			if _, ok := a11y_wait_fd(&h); ok {
				poll_wait_ms = min(poll_wait_ms, 16)
			}
		}
		if sdl.WaitEventTimeout(&ev, poll_wait_ms) {
			for {
				event_to_logical(&ev)
				when FRAME_PROBE { probe_input(&ev) }
				if host_consume_input_marker(&h, &ev) {
					if !running || !sdl.PollEvent(&ev) {
						break
					}
					continue
				}
				if a11y_is_wake_event(&h, &ev) || host_is_wake_event(&ev) {
					// a11y_poll below runs the queued actions.
					if !running || !sdl.PollEvent(&ev) {
						break
					}
					continue
				}
				if h.tray.wake_event_type != 0 && u32(ev.type) == h.tray.wake_event_type {
					host_tray_drain_clicks(run_host, &running, &exit_code)
					if !running || !sdl.PollEvent(&ev) {
						break
					}
					continue
				}
				if u32(ev.type) == h.rebuild.event_type && ev.user.data1 == rawptr(uintptr(h.rebuild.id)) {
					wake := rebuild_consume_wake(h.rebuild)
					if wake.close {
						// request_close: the app already decided.
						running = false
						break
					}
					tasks_rebuilt := wake.tasks ? host_tasks_pump(&h) : false
					need_rebuild := wake.rebuild || tasks_rebuilt
					if wake.rebuild {
						host_updates_pump(&h)
					}
					if wake.fullscreen_requested {
						if host_apply_fullscreen_request(&h, wake.fullscreen_target, wake.fullscreen_display) {
							need_rebuild = true
						}
					}
					if need_rebuild {
						if h.tray.window_hidden {
							host_sync_driver_frame(&h)
							host_tray_sync(&h)
						} else if !host_rebuild_frame(&h) {
							exit_code = 1
							running = false
						} else {
							_ = host_present(&h)
						}
					}
					if running && !host_sync_text_selection(&h) {
						exit_code = 1
						running = false
					}
					if !running || !sdl.PollEvent(&ev) {
						break
					}
					continue
				}
				if tracing {
					trace_input(&tracer, &ev)
				}
				if ev.type == .QUIT || ev.type == .WINDOW_CLOSE_REQUESTED {
					host_handle_close_event(&h, ev.type, &running, &exit_code)
				} else {
					next: sdl.Event
					ev_ok, has_next := host_dispatch_window_event_body(run_host, &ev, video_driver, &next)
					if !ev_ok {
						exit_code = 1
						running = false
					} else if has_next {
						ev = next
						continue
					}
				}
				// A restore_text_focus whose callback did not rebuild is dropped.
				h.has_focus_restore = false
				// After the drop above, so an observer's rebuild cannot apply it.
				if running && !host_sync_text_selection(&h) {
					exit_code = 1
					running = false
				}
				if tracing {
					trace_input_done(&tracer)
				}
				if !running || !sdl.PollEvent(&ev) {
					break
				}
			}
			host_clear_control_cstrs(&h)
		}

		if running && !scroll_flush_deferred_rebuild(&h) {
			exit_code = 1
			running = false
		}
		if running {
			hover_flush(&h)
			if !host_sync_hover_target(&h) {
				exit_code = 1
				running = false
			}
		}
		if running && scroll_ensure_focused_visible(&h) {
			if !host_rebuild_frame(&h) {
				exit_code = 1
				running = false
			} else {
				h.needs_redraw = true
			}
		}
		if running && host_poll_file_dialog(&h) {
			if !host_rebuild_frame(&h) {
				exit_code = 1
				running = false
			} else {
				h.needs_redraw = true
			}
		}
		if running && host_poll_url_and_instance(&h) {
			if h.tray.window_hidden {
				host_sync_driver_frame(&h)
				host_tray_sync(&h)
			} else if !host_rebuild_frame(&h) {
				exit_code = 1
				running = false
			} else {
				h.needs_redraw = true
			}
		}
		if running && host_poll_notifications(&h) {
			if !host_rebuild_frame(&h) {
				exit_code = 1
				running = false
			} else {
				h.needs_redraw = true
			}
		}
		// App timers (#164), system appearance changes, key sequence timeouts
		// and user keymap reloads (#178): evaluated on the same host clock.
		preferences_changed, keymap_changed: bool
		if running {
			now := host_clock_now(&h)
			_, timer_failed := host_clock_fire_timers(&h, now)
			if timer_failed {
				exit_code = 1
				running = false
			}
			if running {
				preferences_changed = appearance_poll_periodic(&h, now, video_driver)
				keymap_changed = keymap_tick(&h, now)
			}
		}
		if running && (preferences_changed || keymap_changed) {
			if !host_rebuild_frame(&h) {
				exit_code = 1
				running = false
			} else {
				h.needs_redraw = true
			}
		}

		when DRIVER_ENABLED {
			if running && srv.active {
				prev_host := dispatch_host
				dispatch_host = &h
				prev_driver_rebuild := driver_will_rebuild_on_applied
				driver_will_rebuild_on_applied = true
				driver_action := Action_Dispatch{handler = h.app.handle, user_data = h.app.user_data, origin = .Driver, host = &h}
				driver_handler: dagda.Action_Handler = h.app.handle != nil || h.app.on_dropdown != nil || h.app.on_color != nil || h.app.on_action != nil ? action_dispatch_trampoline : nil
				applied, rebuild_failed: bool
				if h.app.edits.handler != nil {
					applied, rebuild_failed = driver.server_poll_edits(&srv, host_driver_frame(&h), driver_handler, &driver_action, h.app.edits, &h, host_rebuild_cb)
				} else {
					applied, rebuild_failed = driver.server_poll(&srv, host_driver_frame(&h), driver_handler, &driver_action, &h, host_rebuild_cb)
				}
				driver_will_rebuild_on_applied = prev_driver_rebuild
				dispatch_host = prev_host
				// A command that left KeyTip mode without a rebuild (#325).
				if !rebuild_failed && keytips_flush_level_events(&h) && !h.tray.window_hidden && !host_rebuild_frame(&h) {
					rebuild_failed = true
				}
				h.has_focus_restore = false
				if !rebuild_failed && !host_sync_text_selection(&h) {
					rebuild_failed = true
				}
				if rebuild_failed {
					exit_code = 1
					running = false
				} else if applied {
					h.needs_redraw = true
				}
			}
			if h.quit_requested {
				running = false
			}
		}
		if running && h.tray.active {
			host_tray_drain_clicks(run_host, &running, &exit_code)
		}
		if running && h.quit_requested {
			running = false
		}
		if running && !control_stdin_on && !h.clock.driven {
			anim_now := sdl.GetTicks()
			started_anim := !was_animating && (transition_has_active(&h.transitions) || overlay_motion_has_active(&h.overlay_motion) || scroll_has_active_frame_animation(&h))
			if (!was_animating && !was_scroll_hold) || started_anim {
				// Any transition, wheel ease, or trackpad/hover animation that
				// started during an idle or static-overlay-hold WaitEventTimeout
				// begins at t=0 rather than inheriting the sleep duration (#440).
				last_anim_tick = anim_now
			} else if anim_now > last_anim_tick {
				anim_dt := f32(anim_now - last_anim_tick)
				_ = transition_advance(&h, anim_dt)
				_, scroll_ok := scroll_tick(&h, anim_dt)
				if !scroll_ok {
					exit_code = 1
					running = false
				}
				last_anim_tick = anim_now
			}
		}
		when DRIVER_ENABLED {
			if running && control_stdin_on {
				trace_inject_source = .Control_Stdin
				poll_control_stdin(&h, &control_buf, &running, &exit_code)
				trace_inject_source = .Device
			}
		}
		if running && len(opts.script_path) > 0 {
			if done, code := script_tick(&script, &h); done {
				exit_code = code
				running = false
				status := Final_Script_Status{path = script.path, steps = len(script.steps), passed = code == 0 && !script.failed}
				// script.current is the step being played; a failed one did not complete.
				status.completed = status.passed ? len(script.steps) : max(script.current - 1, 0)
				if len(opts.final_frame_dir) > 0 && !host_write_final_frame(&h, opts.final_frame_dir, &status) {
					exit_code = 1
				}
			}
			// A script's trace is its evidence: stop at the first lost record.
			if running && trace_failed(&tracer) {
				fmt.eprintf("script %s: stopped at step %d: the trace could not be written\n", opts.script_path, script.current)
				exit_code = 1
				running = false
			}
		}
		if running && !host_sync_text_selection(&h) {
			exit_code = 1
			running = false
		}
		if running && !host_sync_hover_target(&h) {
			exit_code = 1
			running = false
		}
		if running && h.a11y.active {
			a11y_sync(&h)
			a11y_poll(run_host)
			if h.a11y.rebuild_failed {
				exit_code = 1
				running = false
			}
		}
		if running && len(h.native_menu.pending) > 0 && !native_menu_poll(run_host) {
			exit_code = 1
			running = false
		}

		if h.text_edit.focused && caret_blink_tick(&h.caret_blink, host_clock_now(&h)) {
			when FRAME_PROBE { probe_begin(.Blink, probe.blink_due) }
			h.needs_redraw = true
		}
		if running && image_anim_tick(&h, host_clock_now(&h)) { h.needs_redraw = true }
		if running && tooltip_update(&h, host_clock_now(&h)) { h.needs_redraw = true }
		if running && (h.needs_redraw || h.present_pace.pending) && !h.tray.window_hidden {
			present_pace_present(&h)
		}
		when FRAME_PROBE { probe_checkpoint() }
	}
	context.temp_allocator = loop_temp
	temp_pass_destroy(&pass)

	if tracing {
		b := trace_begin(&tracer, "exit")
		fmt.sbprintf(b, `,"exit_code":%d,"signal":%v`, exit_code, signal_is_stopped())
		trace_end(&tracer)
		// Close now, so a failed write or close decides the exit code.
		// Records after "exit" (host teardown) are not written.
		tracer_finish(&tracer)
		if trace_failed(&tracer) && exit_code == 0 {
			exit_code = 1
		}
	}
	rebuild_mark_closing(h.rebuild)
	rebuild_unregister(h.rebuild)
	return exit_code
}
