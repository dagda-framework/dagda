#+build windows
package sdlhost

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "dagda:dagda"

// Windows UI Automation (UIA) server-side provider implementation.
//
// Threading & lifetime model:
// - All UIA reads (tree navigation, properties, bounding rects, Value/Toggle/Text
//   patterns) read from a mutex-protected owned snapshot (`Win_A11y_State.snap`),
//   never touching `Host`, `App`, or SDL directly.
// - All UIA mutations (Invoke, Toggle, SetFocus, SetValue, TextRange.Select)
//   enqueue a `Win_A11y_Command` under the mutex and wake the host event loop;
//   the host thread drains and dispatches them once per command.
// - `Win_A11y_State` is atomically reference-counted across `Host` and every
//   live COM provider object. Teardown unsubclasses the HWND, clears UIA's HWND
//   event map (`UiaReturnRawElementProvider(hwnd, 0, 0, nil)`), disconnects all
//   providers (`UiaDisconnectProvider`), marks `alive = false`, releases Host's
//   references, and balances `CoUninitialize`. Any lingering external COM call
//   after teardown safely returns `UIA_E_ELEMENTNOTAVAILABLE` with no UAF.

WIN_A11Y_SUBCLASS_ID :: win.UINT_PTR(0xDA6DA117)

Win_A11y_Role :: enum {
	Heading,
	Paragraph,
	Button,
	Text_Field,
	Label,
	Menu,
	Menu_Item,
	Link,
	Table,
	Column_Header,
	Row,
	Cell,
	Table_Header,
	Dialog,
	Combo_Box,
	List,
	List_Item,
	Status,
	Alert,
	Splitter,
	Navigation,
	Image,
}

Win_A11y_Flag :: enum {
	Enabled,
	Visible,
	Focusable,
	Focused,
	Editable,
	Multi_Line,
	Checked,
	Indeterminate,
	Disabled,
	Can_Activate,
	Is_Toggle,
	Is_Menu_Item,
	Selectable_Text,
	Is_Password, // masked password field (#347)
}

Win_A11y_Flags :: bit_set[Win_A11y_Flag]

// Win_A11y_Node_Input is the borrowed per-sync input built from the platform-
// neutral Resolved_A11y_Node model before cloning into the thread-safe snapshot.
Win_A11y_Node_Input :: struct {
	id:              dagda.Object_Id,
	role:            Win_A11y_Role,
	driver_role:     string,
	name:            string,
	value:           string,
	level:           int,
	screen_rect:     UIA_Rect,
	flags:           Win_A11y_Flags,
	sel_start_utf16: int,
	sel_end_utf16:   int,
	parent: Maybe(dagda.Object_Id),
	table: Accessibility_Table_Position,
}

// Win_A11y_Snapshot_Node is the owned, thread-safe snapshot of one accessible node.
Win_A11y_Snapshot_Node :: struct {
	id:              dagda.Object_Id,
	role:            Win_A11y_Role,
	driver_role:     string,
	name:            string,
	value:           string,
	value_utf16:     []u16,
	level:           int,
	screen_rect:     UIA_Rect,
	flags:           Win_A11y_Flags,
	sel_start_utf16: int,
	sel_end_utf16:   int,
	parent: Maybe(dagda.Object_Id),
	table: Accessibility_Table_Position,
	children: Win_Child_Range,
	next, previous: int,

}

Win_Child_Range :: struct {first, last: int} // one-based indices, zero means absent

Win_A11y_Command_Kind :: enum {
	Activate,
	Set_Focus,
	Set_Value,
	Select_Text_Range,
	Select_Row, Add_Row, Remove_Row,
}

Win_A11y_Command :: struct {
	kind:            Win_A11y_Command_Kind,
	id:              dagda.Object_Id,
	text:            string, // owned UTF-8 for .Set_Value
	sel_start_utf16: int,
	sel_end_utf16:   int,
}

Win_A11y_Wake_Proc :: #type proc(user_data: rawptr)

Win_A11y_State :: struct {
	ref_count:     i32,
	allocator:     runtime.Allocator,
	mu:            sync.Mutex,
	alive:         bool,
	hwnd:          win.HWND,
	subclassed:    bool,
	co_init_owned: bool,
	uia:           ^UIA_API,
	wake_proc:     Win_A11y_Wake_Proc,
	wake_data:     rawptr,

	// Cached COM providers owned by Win_A11y_State (each holds 1 COM ref while cached).
	root:          ^Win_A11y_Root_Provider,
	providers:     map[dagda.Object_Id]^Win_A11y_Node_Provider,

	// Current owned snapshot.
	window_title:  string,
	has_focus:     bool,
	focused_id:    dagda.Object_Id,
	nodes:         [dynamic]Win_A11y_Snapshot_Node,

	node_index: map[dagda.Object_Id]int,
	root_children: Win_Child_Range,

	// Pending commands queued from COM calls, drained on the host thread.
	commands:      [dynamic]Win_A11y_Command,
}

// --- COM Provider Structs ---

Win_A11y_Root_Provider :: struct {
	simple:        IRawElementProviderSimple,
	fragment:      IRawElementProviderFragment,
	fragment_root: IRawElementProviderFragmentRoot,
	ref_count:     i32,
	state:         ^Win_A11y_State,
}

Win_A11y_Node_Provider :: struct {
	simple:    IRawElementProviderSimple,
	fragment:  IRawElementProviderFragment,
	invoke:    IInvokeProvider,
	toggle:    IToggleProvider,
	value:     IValueProvider,
	text:      ITextProvider,
	ref_count: i32,
	state:     ^Win_A11y_State,
	node_id:   dagda.Object_Id,
	grid: Win_Table_Interface,
	grid_item: Win_Table_Interface,
	table: Win_Table_Interface,
	table_item: Win_Table_Interface,
	selection_item: Win_Table_Interface,
	selection: Win_Table_Interface,
}

Win_A11y_Text_Range_Provider :: struct {
	iface:       ITextRangeProvider,
	ref_count:   i32,
	state:       ^Win_A11y_State,
	node_id:     dagda.Object_Id,
	start_utf16: int,
	end_utf16:   int,
}

// --- State Reference Counting & Memory Helpers ---

@(private = "file")
win_a11y_snapshot_node_destroy :: proc(n: ^Win_A11y_Snapshot_Node, allocator: runtime.Allocator) {
	delete(n.driver_role, allocator)
	delete(n.name, allocator)
	delete(n.value, allocator)
	delete(n.value_utf16, allocator)
	n^ = {}
}

@(private = "file")
win_a11y_command_destroy :: proc(cmd: ^Win_A11y_Command, allocator: runtime.Allocator) {
	delete(cmd.text, allocator)
	cmd^ = {}
}

@(private = "package")
win_a11y_state_add_ref :: proc "contextless" (s: ^Win_A11y_State) {
	if s != nil {
		sync.atomic_add_explicit(&s.ref_count, 1, .Relaxed)
	}
}

@(private = "package")
win_a11y_state_release :: proc(s: ^Win_A11y_State) {
	if s == nil {
		return
	}
	if sync.atomic_sub_explicit(&s.ref_count, 1, .Acq_Rel) == 1 {
		alloc := s.allocator
		delete(s.window_title, alloc)
		for &n in s.nodes {
			win_a11y_snapshot_node_destroy(&n, alloc)
		}
		delete(s.nodes)
		delete(s.node_index)
		for &cmd in s.commands {
			win_a11y_command_destroy(&cmd, alloc)
		}
		delete(s.commands)
		delete(s.providers)
		free(s, alloc)
	}
}

@(private = "package")
win_a11y_state_create :: proc(
	hwnd: win.HWND,
	title: string,
	wake_proc: Win_A11y_Wake_Proc = nil,
	wake_data: rawptr = nil,
	load_uia := true,
	allocator := context.allocator,
) -> ^Win_A11y_State {
	uia: ^UIA_API = nil
	if load_uia {
		uia = uia_load_api()
	}

	s, s_err := new(Win_A11y_State, allocator)
	if s_err != nil || s == nil {
		return nil
	}
	s.ref_count = 1
	s.allocator = allocator
	s.alive = true
	s.hwnd = hwnd
	s.uia = uia
	s.wake_proc = wake_proc
	s.wake_data = wake_data

	providers, p_err := make(map[dagda.Object_Id]^Win_A11y_Node_Provider, 16, allocator)
	if p_err != nil {
		free(s, allocator)
		return nil
	}
	s.providers = providers

	nodes, n_err := make([dynamic]Win_A11y_Snapshot_Node, 0, 16, allocator)
	if n_err != nil {
		delete(s.providers)
		free(s, allocator)
		return nil
	}
	s.nodes = nodes

	commands, c_err := make([dynamic]Win_A11y_Command, 0, 8, allocator)
	if c_err != nil {
		delete(s.nodes)
		delete(s.providers)
		free(s, allocator)
		return nil
	}
	s.commands = commands

	if len(title) > 0 {
		cloned, t_err := strings.clone(title, allocator)
		if t_err != nil {
			delete(s.commands)
			delete(s.nodes)
			delete(s.providers)
			free(s, allocator)
			return nil
		}
		s.window_title = cloned
	}

	// Initialize COM on the host thread if not already initialized.
	// Only record co_init_owned when CoInitializeEx returns S_OK or S_FALSE.
	hr := win.CoInitializeEx(nil, .APARTMENTTHREADED)
	if hr == UIA_S_OK || hr == UIA_S_FALSE {
		s.co_init_owned = true
	}

	s.root = win_a11y_root_create(s)
	if s.root == nil {
		co_owned := s.co_init_owned
		s.co_init_owned = false
		win_a11y_state_release(s)
		if co_owned {
			win.CoUninitialize()
		}
		return nil
	}

	if hwnd != nil && uia != nil {
		win.SetWindowSubclass(hwnd, win_a11y_subclass_proc, WIN_A11Y_SUBCLASS_ID, win.DWORD_PTR(uintptr(s)))
		s.subclassed = true
	}

	return s
}

// win_a11y_state_teardown disconnects UIA providers, unsubclasses the HWND,
// marks state dead, releases Host's references, and balances CoUninitialize.
@(private = "package")
win_a11y_state_teardown :: proc(s: ^Win_A11y_State) {
	if s == nil {
		return
	}

	hwnd: win.HWND
	subclassed: bool
	uia: ^UIA_API
	co_init_owned: bool
	root: ^Win_A11y_Root_Provider
	removed_nodes: [dynamic]^Win_A11y_Node_Provider
	removed_nodes.allocator = s.allocator
	defer delete(removed_nodes)

	sync.mutex_lock(&s.mu)
	s.alive = false
	hwnd = s.hwnd
	s.hwnd = nil
	subclassed = s.subclassed
	s.subclassed = false
	uia = s.uia
	co_init_owned = s.co_init_owned
	s.co_init_owned = false
	s.wake_proc = nil
	s.wake_data = nil

	root = s.root
	s.root = nil

	for _, prov in s.providers {
		append(&removed_nodes, prov)
	}
	clear(&s.providers)

	for &cmd in s.commands {
		win_a11y_command_destroy(&cmd, s.allocator)
	}
	clear(&s.commands)
	sync.mutex_unlock(&s.mu)

	// Unsubclass HWND before disconnecting providers so no new WM_GETOBJECT arrives.
	if subclassed && hwnd != nil {
		_ = RemoveWindowSubclass(hwnd, win_a11y_subclass_proc, WIN_A11Y_SUBCLASS_ID)
	}

	// Clear UIA's internal HWND event map per Microsoft's WM_DESTROY guidance.
	if uia != nil && hwnd != nil {
		_ = uia.ReturnRawElementProvider(hwnd, 0, 0, nil)
	}

	// Disconnect and release all cached child providers.
	for prov in removed_nodes {
		if uia != nil {
			_ = uia.DisconnectProvider(&prov.simple)
		}
		_ = prov.simple.vtbl.Release(&prov.simple)
	}

	// Disconnect and release root provider.
	if root != nil {
		if uia != nil {
			_ = uia.DisconnectProvider(&root.simple)
		}
		_ = root.simple.vtbl.Release(&root.simple)
	}

	// Release Host's own reference to Win_A11y_State.
	win_a11y_state_release(s)

	if co_init_owned {
		win.CoUninitialize()
	}
}

// --- Snapshot Lookup Helpers (caller holds s.mu) ---

@(private = "package")
win_a11y_find_node_locked :: proc(s: ^Win_A11y_State, id: dagda.Object_Id) -> (idx: int, ok: bool) {
	idx, ok = s.node_index[id]
	return
}

@(private = "package")
win_a11y_get_or_create_provider_locked :: proc(s: ^Win_A11y_State, id: dagda.Object_Id) -> ^Win_A11y_Node_Provider {
	if prov, ok := s.providers[id]; ok {
		return prov
	}
	prov := win_a11y_node_create(s, id)
	if prov == nil {
		return nil
	}
	s.providers[id] = prov
	return prov
}

// --- Command Queue ---

@(private = "package")
win_a11y_enqueue_command :: proc(s: ^Win_A11y_State, cmd: Win_A11y_Command) -> bool {
	if s == nil {
		return false
	}
	wake_proc: Win_A11y_Wake_Proc
	wake_data: rawptr
	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		c := cmd
		win_a11y_command_destroy(&c, s.allocator)
		return false
	}
	_, err := append(&s.commands, cmd)
	if err != nil {
		sync.mutex_unlock(&s.mu)
		c := cmd
		win_a11y_command_destroy(&c, s.allocator)
		return false
	}
	wake_proc = s.wake_proc
	wake_data = s.wake_data
	sync.mutex_unlock(&s.mu)

	if wake_proc != nil {
		wake_proc(wake_data)
	}
	return true
}

// win_a11y_drain_commands moves all queued UIA commands into dst for host-thread dispatch.
// Caller owns the strings inside dst and must free them with win_a11y_commands_clear.
@(private = "package")
win_a11y_drain_commands :: proc(s: ^Win_A11y_State, dst: ^[dynamic]Win_A11y_Command) {
	if s == nil {
		return
	}
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	for cmd in s.commands {
		append(dst, cmd)
	}
	clear(&s.commands)
}

@(private = "package")
win_a11y_commands_clear :: proc(s: ^Win_A11y_State, cmds: ^[dynamic]Win_A11y_Command) {
	alloc := s != nil ? s.allocator : context.allocator
	for &cmd in cmds {
		win_a11y_command_destroy(&cmd, alloc)
	}
	clear(cmds)
}

// --- Snapshot Sync & UIA Event Raising ---

@(private = "file")
Win_A11y_Pending_Event :: struct {
	prov:      ^Win_A11y_Node_Provider, // AddRef'd; released after raising
	event_id:  i32,
	prop_id:   i32,
	old_var:   UIA_VARIANT,
	new_var:   UIA_VARIANT,
	is_prop:   bool,
}

@(private = "file")
win_a11y_toggle_state_from_flags :: proc(flags: Win_A11y_Flags) -> UIA_ToggleState {
	if .Indeterminate in flags {
		return .Indeterminate
	}
	if .Checked in flags {
		return .On
	}
	return .Off
}

@(private = "file")
win_a11y_node_is_enabled :: proc(flags: Win_A11y_Flags) -> bool {
	return (.Enabled in flags) && (.Disabled not_in flags)
}

@(private = "file")
win_a11y_node_supports_toggle :: proc(flags: Win_A11y_Flags) -> bool {
	return .Is_Toggle in flags
}

@(private = "file")
win_a11y_node_supports_invoke :: proc(flags: Win_A11y_Flags) -> bool {
	return (.Can_Activate in flags) && (.Is_Toggle not_in flags)
}

@(private = "file")
win_a11y_node_supports_value :: proc(role: Win_A11y_Role, flags: Win_A11y_Flags) -> bool {
	return (.Editable in flags) || role == .Text_Field || role == .Paragraph
}

@(private = "file")
win_a11y_node_supports_text :: proc(role: Win_A11y_Role, flags: Win_A11y_Flags) -> bool {
	return (.Editable in flags) || role == .Text_Field || role == .Paragraph
}

// win_a11y_update_snapshot replaces the snapshot under mutex, disconnects any
// removed providers, and raises UIA automation/property events OUTSIDE the mutex.
// On any allocation failure while building the new snapshot, the previous valid
// snapshot and platform nodes are retained untouched and false is returned.
@(private = "package")
win_a11y_update_snapshot :: proc(
	s: ^Win_A11y_State,
	window_title: string,
	inputs: []Win_A11y_Node_Input,
	has_focus: bool,
	focused_id: dagda.Object_Id,
) -> bool {
	if s == nil {
		return false
	}

	alloc := s.allocator
	removed_provs: [dynamic]^Win_A11y_Node_Provider
	removed_provs.allocator = alloc
	defer delete(removed_provs)

	events: [dynamic]Win_A11y_Pending_Event
	events.allocator = alloc
	defer delete(events)

	uia: ^UIA_API
	clients_listening := false

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return false
	}
	uia = s.uia
	sync.mutex_unlock(&s.mu)

	if uia != nil {
		clients_listening = uia.ClientsAreListening() != false
	}

	// Build new owned snapshot nodes outside the lock to minimize lock hold time.
	// Any allocation failure frees partial state and retains the previous snapshot.
	new_nodes, nn_err := make([dynamic]Win_A11y_Snapshot_Node, 0, len(inputs), alloc)
	if nn_err != nil {
		return false
	}
	cleanup_new_nodes :: proc(nodes: ^[dynamic]Win_A11y_Snapshot_Node, a: runtime.Allocator) {
		for &n in nodes {
			win_a11y_snapshot_node_destroy(&n, a)
		}
		delete(nodes^)
	}

	for inp in inputs {
		dr := ""
		if len(inp.driver_role) > 0 {
			c, err := strings.clone(inp.driver_role, alloc)
			if err != nil {
				cleanup_new_nodes(&new_nodes, alloc)
				return false
			}
			dr = c
		}
		nm := ""
		if len(inp.name) > 0 {
			c, err := strings.clone(inp.name, alloc)
			if err != nil {
				delete(dr, alloc)
				cleanup_new_nodes(&new_nodes, alloc)
				return false
			}
			nm = c
		}
		vl := ""
		if len(inp.value) > 0 {
			c, err := strings.clone(inp.value, alloc)
			if err != nil {
				delete(dr, alloc)
				delete(nm, alloc)
				cleanup_new_nodes(&new_nodes, alloc)
				return false
			}
			vl = c
		}
		u16v, u16_ok := a11y_utf8_to_utf16_checked(inp.value, alloc)
		if !u16_ok {
			delete(dr, alloc)
			delete(nm, alloc)
			delete(vl, alloc)
			cleanup_new_nodes(&new_nodes, alloc)
			return false
		}
		n := Win_A11y_Snapshot_Node{
			id              = inp.id,
			role            = inp.role,
			parent          = inp.parent,
			table           = inp.table,
			driver_role     = dr,
			name            = nm,
			value           = vl,
			value_utf16     = u16v,
			level           = inp.level,
			screen_rect     = inp.screen_rect,
			flags           = inp.flags,
			sel_start_utf16 = inp.sel_start_utf16,
			sel_end_utf16   = inp.sel_end_utf16,
		}
		if _, app_err := append(&new_nodes, n); app_err != nil {
			win_a11y_snapshot_node_destroy(&n, alloc)
			cleanup_new_nodes(&new_nodes, alloc)
			return false
		}
	}
	new_title := ""
	if len(window_title) > 0 {
		t, t_err := strings.clone(window_title, alloc)
		if t_err != nil {
			cleanup_new_nodes(&new_nodes, alloc)
			return false
		}
		new_title = t
	}

	index, index_err := make(map[dagda.Object_Id]int, len(new_nodes), alloc)
	if index_err != nil {
		delete(new_title, alloc)
		cleanup_new_nodes(&new_nodes, alloc)
		return false
	}
	for n, i in new_nodes { index[n.id] = i }
	root_children: Win_Child_Range
	for &n, i in new_nodes {
		children := &root_children
		if parent, has := n.parent.?; has {
			p, found := index[parent]
			if !found { continue }
			children = &new_nodes[p].children
		}
		n.previous = children.last
		if children.last != 0 { new_nodes[children.last-1].next = i+1 } else { children.first = i+1 }
		children.last = i+1
	}

	old_nodes: [dynamic]Win_A11y_Snapshot_Node
	old_title: string

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		delete(new_title, alloc)
		delete(index)
		cleanup_new_nodes(&new_nodes, alloc)
		return false
	}

	prev_has_focus := s.has_focus
	prev_focused_id := s.focused_id
	old_nodes = s.nodes
	old_title = s.window_title

	old_index := s.node_index
	defer delete(old_index)
	s.node_index, s.root_children = index, root_children
	s.nodes = new_nodes
	s.window_title = new_title
	s.has_focus = has_focus
	s.focused_id = focused_id

	// Identify providers for nodes that are no longer in the frame.
	if len(s.providers) > 0 {
		stale_ids: [dynamic]dagda.Object_Id
		stale_ids.allocator = alloc
		defer delete(stale_ids)
		for id in s.providers {
			if _, exists := win_a11y_find_node_locked(s, id); !exists {
				append(&stale_ids, id)
			}
		}
		for id in stale_ids {
			if prov, ok := s.providers[id]; ok {
				delete_key(&s.providers, id)
				append(&removed_provs, prov)
			}
		}
	}

	// Collect UIA events if any client is listening.
	if clients_listening {
		// Focus change event
		if has_focus && (!prev_has_focus || prev_focused_id != focused_id) {
			if _, ok := win_a11y_find_node_locked(s, focused_id); ok {
				if prov := win_a11y_get_or_create_provider_locked(s, focused_id); prov != nil {
					_ = prov.simple.vtbl.AddRef(&prov.simple)
					append(&events, Win_A11y_Pending_Event{
						prov     = prov,
						event_id = UIA_AutomationFocusChangedEventId,
					})
				}
			}
		}

		// Per-node diff for text/selection/value/toggle/enabled/name changes
		for &cur in s.nodes {
			prev_idx, found := old_index[cur.id]
			if !found {
				continue
			}
			prev := &old_nodes[prev_idx]
			prov: ^Win_A11y_Node_Provider = nil
			get_prov :: proc(s: ^Win_A11y_State, id: dagda.Object_Id, cached: ^^Win_A11y_Node_Provider) -> ^Win_A11y_Node_Provider {
				if cached^ == nil {
					cached^ = win_a11y_get_or_create_provider_locked(s, id)
				}
				if cached^ == nil {
					return nil
				}
				_ = cached^.simple.vtbl.AddRef(&cached^.simple)
				return cached^
			}

			if prev.value != cur.value {
				if win_a11y_node_supports_text(cur.role, cur.flags) {
					if p := get_prov(s, cur.id, &prov); p != nil {
						append(&events, Win_A11y_Pending_Event{
							prov     = p,
							event_id = UIA_Text_TextChangedEventId,
						})
					}
				}
				if win_a11y_node_supports_value(cur.role, cur.flags) {
					if p := get_prov(s, cur.id, &prov); p != nil {
						append(&events, Win_A11y_Pending_Event{
							prov    = p,
							prop_id = UIA_ValueValuePropertyId,
							old_var = uia_variant_bstr_utf16(prev.value_utf16),
							new_var = uia_variant_bstr_utf16(cur.value_utf16),
							is_prop = true,
						})
					}
				}
			}

			if win_a11y_node_supports_text(cur.role, cur.flags) &&
			   (prev.sel_start_utf16 != cur.sel_start_utf16 || prev.sel_end_utf16 != cur.sel_end_utf16) {
				if p := get_prov(s, cur.id, &prov); p != nil {
					append(&events, Win_A11y_Pending_Event{
						prov     = p,
						event_id = UIA_Text_TextSelectionChangedEventId,
					})
				}
			}

			if win_a11y_node_supports_toggle(cur.flags) {
				old_t := win_a11y_toggle_state_from_flags(prev.flags)
				new_t := win_a11y_toggle_state_from_flags(cur.flags)
				if old_t != new_t {
					if p := get_prov(s, cur.id, &prov); p != nil {
						append(&events, Win_A11y_Pending_Event{
							prov    = p,
							prop_id = UIA_ToggleToggleStatePropertyId,
							old_var = uia_variant_i4(i32(old_t)),
							new_var = uia_variant_i4(i32(new_t)),
							is_prop = true,
						})
					}
				}
			}

			old_en := win_a11y_node_is_enabled(prev.flags)
			new_en := win_a11y_node_is_enabled(cur.flags)
			if old_en != new_en {
				if p := get_prov(s, cur.id, &prov); p != nil {
					append(&events, Win_A11y_Pending_Event{
						prov    = p,
						prop_id = UIA_IsEnabledPropertyId,
						old_var = uia_variant_bool(old_en),
						new_var = uia_variant_bool(new_en),
						is_prop = true,
					})
				}
			}

			if prev.name != cur.name {
				if p := get_prov(s, cur.id, &prov); p != nil {
					append(&events, Win_A11y_Pending_Event{
						prov    = p,
						prop_id = UIA_NamePropertyId,
						old_var = uia_variant_bstr_utf8(prev.name),
						new_var = uia_variant_bstr_utf8(cur.name),
						is_prop = true,
					})
				}
			}
		}
	}

	sync.mutex_unlock(&s.mu)

	// Free old snapshot outside the lock.
	delete(old_title, alloc)
	for &n in old_nodes {
		win_a11y_snapshot_node_destroy(&n, alloc)
	}
	delete(old_nodes)

	// Disconnect and release stale providers outside the lock.
	for prov in removed_provs {
		if uia != nil {
			_ = uia.DisconnectProvider(&prov.simple)
		}
		_ = prov.simple.vtbl.Release(&prov.simple)
	}

	// Raise UIA events outside the lock so callbacks into our provider cannot deadlock.
	for &ev in events {
		if uia != nil {
			if ev.is_prop {
				_ = uia.RaiseAutomationPropertyChangedEvent(&ev.prov.simple, ev.prop_id, ev.old_var, ev.new_var)
			} else {
				_ = uia.RaiseAutomationEvent(&ev.prov.simple, ev.event_id)
			}
		}
		if ev.is_prop {
			uia_variant_clear(&ev.old_var)
			uia_variant_clear(&ev.new_var)
		}
		_ = ev.prov.simple.vtbl.Release(&ev.prov.simple)
	}
	return true
}

// --- WM_GETOBJECT Subclass Proc ---

@(private = "file")
win_a11y_subclass_proc :: proc "system" (
	hwnd: win.HWND,
	msg: win.UINT,
	wparam: win.WPARAM,
	lparam: win.LPARAM,
	uid_subclass: win.UINT_PTR,
	ref_data: win.DWORD_PTR,
) -> win.LRESULT {
	_ = uid_subclass
	if msg == win.WM_GETOBJECT && i32(lparam) == UIA_ROOT_OBJECT_ID {
		s := (^Win_A11y_State)(uintptr(ref_data))
		if s != nil {
			context = runtime.default_context()
			context.allocator = s.allocator
			sync.mutex_lock(&s.mu)
			root: ^Win_A11y_Root_Provider = nil
			uia := s.uia
			if s.alive && s.root != nil && uia != nil {
				root = s.root
				_ = root.simple.vtbl.AddRef(&root.simple)
			}
			sync.mutex_unlock(&s.mu)

			if root != nil {
				res := uia.ReturnRawElementProvider(hwnd, wparam, lparam, &root.simple)
				_ = root.simple.vtbl.Release(&root.simple)
				return res
			}
		}
	}
	return win.DefSubclassProc(hwnd, msg, wparam, lparam)
}

// ============================================================================
// Root Provider (Window)
// ============================================================================

@(private = "file")
win_a11y_root_create :: proc(s: ^Win_A11y_State) -> ^Win_A11y_Root_Provider {
	p, err := new(Win_A11y_Root_Provider, s.allocator)
	if err != nil || p == nil {
		return nil
	}
	p.simple.vtbl = &win_a11y_root_simple_vtbl
	p.fragment.vtbl = &win_a11y_root_fragment_vtbl
	p.fragment_root.vtbl = &win_a11y_root_fragment_root_vtbl
	p.ref_count = 1
	p.state = s
	win_a11y_state_add_ref(s)
	return p
}

@(private = "file")
root_qi_impl :: proc(p: ^Win_A11y_Root_Provider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	if ppv == nil {
		return UIA_E_POINTER
	}
	ppv^ = nil
	if riid == nil {
		return UIA_E_INVALIDARG
	}
	if uia_guid_equal(riid, &IID_IUnknown) || uia_guid_equal(riid, &IID_IRawElementProviderSimple) {
		ppv^ = &p.simple
	} else if uia_guid_equal(riid, &IID_IRawElementProviderFragment) {
		ppv^ = &p.fragment
	} else if uia_guid_equal(riid, &IID_IRawElementProviderFragmentRoot) {
		ppv^ = &p.fragment_root
	} else {
		return UIA_E_NOINTERFACE
	}
	_ = root_add_ref_impl(p)
	return UIA_S_OK
}

@(private = "file")
root_add_ref_impl :: proc "contextless" (p: ^Win_A11y_Root_Provider) -> win.ULONG {
	return win.ULONG(sync.atomic_add_explicit(&p.ref_count, 1, .Relaxed) + 1)
}

@(private = "file")
root_release_impl :: proc(p: ^Win_A11y_Root_Provider) -> win.ULONG {
	prev := sync.atomic_sub_explicit(&p.ref_count, 1, .Acq_Rel)
	rem := prev - 1
	if rem == 0 {
		s := p.state
		alloc := s.allocator
		free(p, alloc)
		win_a11y_state_release(s)
	}
	return win.ULONG(rem)
}

// Root IRawElementProviderSimple methods

@(private = "file")
root_simple_qi :: proc "system" (this: ^IRawElementProviderSimple, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Root_Provider, "simple")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_qi_impl(p, riid, ppv)
}

@(private = "file")
root_simple_add_ref :: proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "simple")
	return root_add_ref_impl(p)
}

@(private = "file")
root_simple_release :: proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "simple")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_release_impl(p)
}

@(private = "file")
root_get_provider_options :: proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^UIA_ProviderOptions) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = UIA_PROVIDER_OPTIONS_SERVER_SIDE | UIA_PROVIDER_OPTIONS_USE_COM_THREADING
	return UIA_S_OK
}

@(private = "file")
root_get_pattern_provider :: proc "system" (this: ^IRawElementProviderSimple, patternId: i32, pRetVal: ^^win.IUnknown) -> win.HRESULT {
	_ = this
	_ = patternId
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
root_get_property_value :: proc "system" (this: ^IRawElementProviderSimple, propertyId: i32, pRetVal: ^UIA_VARIANT) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = uia_variant_empty()
	p := container_of(this, Win_A11y_Root_Provider, "simple")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}

	switch propertyId {
	case UIA_ControlTypePropertyId:
		pRetVal^ = uia_variant_i4(UIA_WindowControlTypeId)
	case UIA_NamePropertyId:
		pRetVal^ = uia_variant_bstr_utf8(s.window_title)
	case UIA_IsControlElementPropertyId, UIA_IsContentElementPropertyId, UIA_IsEnabledPropertyId, UIA_IsKeyboardFocusablePropertyId:
		pRetVal^ = uia_variant_bool(true)
	case UIA_FrameworkIdPropertyId:
		pRetVal^ = uia_variant_bstr_utf8("Dagda")
	}
	return UIA_S_OK
}

@(private = "file")
root_get_host_raw_element_provider :: proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^^IRawElementProviderSimple) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Root_Provider, "simple")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	alive := s.alive
	hwnd := s.hwnd
	uia := s.uia
	sync.mutex_unlock(&s.mu)

	if !alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if hwnd == nil || uia == nil {
		return UIA_S_OK
	}
	return uia.HostProviderFromHwnd(hwnd, pRetVal)
}

@(private = "file")
win_a11y_root_simple_vtbl := IRawElementProviderSimple_VTable{
	QueryInterface             = root_simple_qi,
	AddRef                     = root_simple_add_ref,
	Release                    = root_simple_release,
	get_ProviderOptions        = root_get_provider_options,
	GetPatternProvider         = root_get_pattern_provider,
	GetPropertyValue           = root_get_property_value,
	get_HostRawElementProvider = root_get_host_raw_element_provider,
}

// Root IRawElementProviderFragment methods

@(private = "file")
root_frag_qi :: proc "system" (this: ^IRawElementProviderFragment, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_qi_impl(p, riid, ppv)
}

@(private = "file")
root_frag_add_ref :: proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	return root_add_ref_impl(p)
}

@(private = "file")
root_frag_release :: proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_release_impl(p)
}

@(private = "file")
root_frag_navigate :: proc "system" (this: ^IRawElementProviderFragment, direction: UIA_NavigateDirection, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if len(s.nodes) == 0 {
		return UIA_S_OK
	}

	target_idx := -1
	#partial switch direction {
	case .FirstChild:
		target_idx = s.root_children.first - 1
	case .LastChild:
		target_idx = s.root_children.last - 1
	}
	if target_idx >= 0 {
		prov := win_a11y_get_or_create_provider_locked(s, s.nodes[target_idx].id)
		if prov == nil {
			return UIA_E_OUTOFMEMORY
		}
		_ = node_add_ref_impl(prov)
		pRetVal^ = &prov.fragment
	}
	return UIA_S_OK
}

@(private = "file")
root_frag_get_runtime_id :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	// Root fragment hosted by an HWND returns nil; UIA supplies the HWND runtime ID.
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
root_frag_get_bounding_rectangle :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^UIA_Rect) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = {}
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	alive := s.alive
	hwnd := s.hwnd
	sync.mutex_unlock(&s.mu)
	if !alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if hwnd != nil {
		rc: win.RECT
		if win.GetWindowRect(hwnd, &rc) {
			pRetVal^ = {
				left   = f64(rc.left),
				top    = f64(rc.top),
				width  = f64(rc.right - rc.left),
				height = f64(rc.bottom - rc.top),
			}
		}
	}
	return UIA_S_OK
}

@(private = "file")
root_frag_get_embedded_roots :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
root_frag_set_focus :: proc "system" (this: ^IRawElementProviderFragment) -> win.HRESULT {
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	alive := s.alive
	hwnd := s.hwnd
	sync.mutex_unlock(&s.mu)
	if !alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if hwnd != nil {
		_ = win.SetFocus(hwnd)
	}
	return UIA_S_OK
}

@(private = "file")
root_frag_get_fragment_root :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^IRawElementProviderFragmentRoot) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	p := container_of(this, Win_A11y_Root_Provider, "fragment")
	_ = root_add_ref_impl(p)
	pRetVal^ = &p.fragment_root
	return UIA_S_OK
}

@(private = "file")
win_a11y_root_fragment_vtbl := IRawElementProviderFragment_VTable{
	QueryInterface           = root_frag_qi,
	AddRef                   = root_frag_add_ref,
	Release                  = root_frag_release,
	Navigate                 = root_frag_navigate,
	GetRuntimeId             = root_frag_get_runtime_id,
	get_BoundingRectangle    = root_frag_get_bounding_rectangle,
	GetEmbeddedFragmentRoots = root_frag_get_embedded_roots,
	SetFocus                 = root_frag_set_focus,
	get_FragmentRoot         = root_frag_get_fragment_root,
}

// Root IRawElementProviderFragmentRoot methods

@(private = "file")
root_fr_qi :: proc "system" (this: ^IRawElementProviderFragmentRoot, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Root_Provider, "fragment_root")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_qi_impl(p, riid, ppv)
}

@(private = "file")
root_fr_add_ref :: proc "system" (this: ^IRawElementProviderFragmentRoot) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "fragment_root")
	return root_add_ref_impl(p)
}

@(private = "file")
root_fr_release :: proc "system" (this: ^IRawElementProviderFragmentRoot) -> win.ULONG {
	p := container_of(this, Win_A11y_Root_Provider, "fragment_root")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return root_release_impl(p)
}

@(private = "file")
root_fr_element_from_point :: proc "system" (this: ^IRawElementProviderFragmentRoot, x: f64, y: f64, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Root_Provider, "fragment_root")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	for i := len(s.nodes) - 1; i >= 0; i -= 1 {
		r := s.nodes[i].screen_rect
		if r.width > 0 && r.height > 0 &&
		   x >= r.left && x < r.left + r.width &&
		   y >= r.top && y < r.top + r.height {
			prov := win_a11y_get_or_create_provider_locked(s, s.nodes[i].id)
			if prov == nil {
				return UIA_E_OUTOFMEMORY
			}
			_ = node_add_ref_impl(prov)
			pRetVal^ = &prov.fragment
			return UIA_S_OK
		}
	}
	_ = root_add_ref_impl(p)
	pRetVal^ = &p.fragment
	return UIA_S_OK
}

@(private = "file")
root_fr_get_focus :: proc "system" (this: ^IRawElementProviderFragmentRoot, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Root_Provider, "fragment_root")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if s.has_focus {
		if _, ok := win_a11y_find_node_locked(s, s.focused_id); ok {
			prov := win_a11y_get_or_create_provider_locked(s, s.focused_id)
			if prov == nil {
				return UIA_E_OUTOFMEMORY
			}
			_ = node_add_ref_impl(prov)
			pRetVal^ = &prov.fragment
		}
	}
	return UIA_S_OK
}

@(private = "file")
win_a11y_root_fragment_root_vtbl := IRawElementProviderFragmentRoot_VTable{
	QueryInterface           = root_fr_qi,
	AddRef                   = root_fr_add_ref,
	Release                  = root_fr_release,
	ElementProviderFromPoint = root_fr_element_from_point,
	GetFocus                 = root_fr_get_focus,
}

// ============================================================================
// Child Node Provider
// ============================================================================

@(private = "file")
win_a11y_node_create :: proc(s: ^Win_A11y_State, id: dagda.Object_Id) -> ^Win_A11y_Node_Provider {
	p, err := new(Win_A11y_Node_Provider, s.allocator)
	if err != nil || p == nil {
		return nil
	}
	p.simple.vtbl = &win_a11y_node_simple_vtbl
	p.fragment.vtbl = &win_a11y_node_fragment_vtbl
	p.invoke.vtbl = &win_a11y_node_invoke_vtbl
	p.toggle.vtbl = &win_a11y_node_toggle_vtbl
	p.value.vtbl = &win_a11y_node_value_vtbl
	p.text.vtbl = &win_a11y_node_text_vtbl
	p.grid = {&win_Grid_vtbl, p}
	p.grid_item = {&win_GridItem_vtbl, p}
	p.table = {&win_Table_vtbl, p}
	p.table_item = {&win_TableItem_vtbl, p}
	p.selection_item = {&win_SelectionItem_vtbl, p}
	p.selection = {&win_Selection_vtbl, p}
	p.ref_count = 1
	p.state = s
	p.node_id = id
	win_a11y_state_add_ref(s)
	return p
}

@(private = "package")
node_qi_impl :: proc(p: ^Win_A11y_Node_Provider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	if ppv == nil {
		return UIA_E_POINTER
	}
	ppv^ = nil
	if riid == nil {
		return UIA_E_INVALIDARG
	}
	if uia_guid_equal(riid, &IID_IUnknown) || uia_guid_equal(riid, &IID_IRawElementProviderSimple) {
		ppv^ = &p.simple
	} else if uia_guid_equal(riid, &IID_IRawElementProviderFragment) {
		ppv^ = &p.fragment
	} else if uia_guid_equal(riid, &IID_IInvokeProvider) {
		ppv^ = &p.invoke
	} else if uia_guid_equal(riid, &IID_IToggleProvider) {
		ppv^ = &p.toggle
	} else if uia_guid_equal(riid, &IID_IValueProvider) {
		ppv^ = &p.value
	} else if uia_guid_equal(riid, &IID_ITextProvider) {
		ppv^ = &p.text
	} else if uia_guid_equal(riid, &IID_IGridProvider) {
		ppv^ = &p.grid } else if uia_guid_equal(riid, &IID_IGridItemProvider) {
		ppv^ = &p.grid_item } else if uia_guid_equal(riid, &IID_ITableProvider) {
		ppv^ = &p.table } else if uia_guid_equal(riid, &IID_ITableItemProvider) {
		ppv^ = &p.table_item } else if uia_guid_equal(riid, &IID_ISelectionItemProvider) {
		ppv^ = &p.selection_item } else if uia_guid_equal(riid, &IID_ISelectionProvider) {
		ppv^ = &p.selection
	} else {
		return UIA_E_NOINTERFACE
	}
	_ = node_add_ref_impl(p)
	return UIA_S_OK
}

@(private = "package")
node_add_ref_impl :: proc "contextless" (p: ^Win_A11y_Node_Provider) -> win.ULONG {
	return win.ULONG(sync.atomic_add_explicit(&p.ref_count, 1, .Relaxed) + 1)
}

@(private = "package")
node_release_impl :: proc(p: ^Win_A11y_Node_Provider) -> win.ULONG {
	prev := sync.atomic_sub_explicit(&p.ref_count, 1, .Acq_Rel)
	rem := prev - 1
	if rem == 0 {
		s := p.state
		alloc := s.allocator
		free(p, alloc)
		win_a11y_state_release(s)
	}
	return win.ULONG(rem)
}

@(private = "package")
win_a11y_control_type :: proc(role: Win_A11y_Role, flags: Win_A11y_Flags) -> i32 {
	switch role {
	case .Table_Header: return 50034 // Header
	case .Table: return 50036 // Table
	case .Column_Header: return 50035 // HeaderItem
	case .Row: return 50029 // DataItem
	case .Cell: return 50029 // DataItem
	case .Heading:
		return UIA_TextControlTypeId
	case .Paragraph:
		return (.Editable in flags) ? UIA_EditControlTypeId : UIA_TextControlTypeId
	case .Button:
		return UIA_ButtonControlTypeId
	case .Text_Field:
		return UIA_EditControlTypeId
	case .Label:
		return UIA_TextControlTypeId
	case .Menu:
		return UIA_MenuControlTypeId
	case .Menu_Item:
		return UIA_MenuItemControlTypeId
	case .Link:
		return UIA_HyperlinkControlTypeId
	case .Dialog:
		return 50033 // Pane
	case .Combo_Box:
		return 50003 // ComboBox
	case .List:
		return 50008 // List
	case .List_Item:
		return 50007 // ListItem
	case .Status:
		return 50017 // StatusBar
	case .Alert:
		return 50033 // Pane
	case .Splitter:
		return 50027 // Thumb
	case .Navigation:
		return 50033 // Pane
	case .Image:
		return 50006 // Image
	}
	return UIA_TextControlTypeId
}

@(private = "file")
win_a11y_localized_control_type :: proc(role: Win_A11y_Role) -> string {
	switch role {
	case .Table_Header: return "header"
	case .Table: return "table"
	case .Column_Header: return "column header"
	case .Row: return "row"
	case .Cell: return "cell"
	case .Heading:    return "heading"
	case .Paragraph:  return "paragraph"
	case .Button:     return "button"
	case .Text_Field: return "edit"
	case .Label:      return "text"
	case .Menu:       return "menu"
	case .Menu_Item:  return "menu item"
	case .Link:       return "hyperlink"
	case .Dialog:     return "dialog"
	case .Combo_Box:  return "combo box"
	case .List:       return "list"
	case .List_Item:  return "list item"
	case .Status:     return "status"
	case .Alert:      return "alert"
	case .Splitter:   return "splitter"
	case .Navigation: return "navigation"
	case .Image:      return "image"
	}
	return "text"
}

@(private = "package")
win_a11y_aria_role :: proc(role: Win_A11y_Role, flags: Win_A11y_Flags) -> string {
	switch role {
	case .Table_Header: return "header"
	case .Table: return "table"
	case .Column_Header: return "columnheader"
	case .Row: return "row"
	case .Cell: return "cell"
	case .Heading:
		return "heading"
	case .Paragraph:
		return (.Editable in flags) ? "textbox" : "paragraph"
	case .Button:
		return "button"
	case .Text_Field:
		return "textbox"
	case .Label:
		return "text"
	case .Menu:
		return "menu"
	case .Menu_Item:
		return "menuitem"
	case .Link:
		return "link"
	case .Dialog:
		return "dialog"
	case .Combo_Box:
		return "combobox"
	case .List:
		return "listbox"
	case .List_Item:
		return "option"
	case .Status:
		return "status"
	case .Alert:
		return "alert"
	case .Splitter:
		return "separator"
	case .Navigation:
		return "navigation"
	case .Image:
		return "img"
	}
	return "text"
}

// Node IRawElementProviderSimple methods

@(private = "file")
node_simple_qi :: proc "system" (this: ^IRawElementProviderSimple, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "simple")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_simple_add_ref :: proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "simple")
	return node_add_ref_impl(p)
}

@(private = "file")
node_simple_release :: proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "simple")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_get_provider_options :: proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^UIA_ProviderOptions) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	// Virtual canvas elements own focus transitions so UIA Core does not
	// synthesize HWND focus changes independently of Dagda's SetFocus routing.
	pRetVal^ = UIA_PROVIDER_OPTIONS_SERVER_SIDE | UIA_PROVIDER_OPTIONS_PROVIDER_OWNS_SET_FOCUS | UIA_PROVIDER_OPTIONS_USE_COM_THREADING
	return UIA_S_OK
}

@(private = "file")
node_get_pattern_provider :: proc "system" (this: ^IRawElementProviderSimple, patternId: i32, pRetVal: ^^win.IUnknown) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "simple")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	n := &s.nodes[idx]

	switch patternId {
	case UIA_GridPatternId:
		if n.role == .Table {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.grid)
		}
	case UIA_GridItemPatternId:
		if n.role == .Cell {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.grid_item)
		}
	case UIA_TablePatternId:
		if n.role == .Table {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.table)
		}
	case UIA_TableItemPatternId:
		if n.role == .Cell {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.table_item)
		}
	case UIA_SelectionItemPatternId:
		if n.role == .Row {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.selection_item)
		}
	case UIA_SelectionPatternId:
		if n.role == .Table {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.selection)
		}
	case UIA_InvokePatternId:
		if win_a11y_node_supports_invoke(n.flags) {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.invoke)
		}
	case UIA_TogglePatternId:
		if win_a11y_node_supports_toggle(n.flags) || (.Is_Menu_Item in n.flags && .Checked in n.flags) {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.toggle)
		}
	case UIA_ValuePatternId:
		if win_a11y_node_supports_value(n.role, n.flags) {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.value)
		}
	case UIA_TextPatternId:
		if win_a11y_node_supports_text(n.role, n.flags) {
			_ = node_add_ref_impl(p)
			pRetVal^ = (^win.IUnknown)(&p.text)
		}
	}
	return UIA_S_OK
}

@(private = "file")
node_get_property_value :: proc "system" (this: ^IRawElementProviderSimple, propertyId: i32, pRetVal: ^UIA_VARIANT) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = uia_variant_empty()
	p := container_of(this, Win_A11y_Node_Provider, "simple")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	n := &s.nodes[idx]

	switch propertyId {
	case UIA_ControlTypePropertyId:
		pRetVal^ = uia_variant_i4(win_a11y_control_type(n.role, n.flags))
	case UIA_LocalizedControlTypePropertyId:
		pRetVal^ = uia_variant_bstr_utf8(win_a11y_localized_control_type(n.role))
	case UIA_NamePropertyId:
		pRetVal^ = uia_variant_bstr_utf8(n.name)
	case UIA_AutomationIdPropertyId:
		if len(n.driver_role) > 0 {
			pRetVal^ = uia_variant_bstr_utf8(n.driver_role)
		} else {
			buf: [32]u8
			pRetVal^ = uia_variant_bstr_utf8(fmt.bprintf(buf[:], "%d", u64(n.id)))
		}
	case UIA_IsEnabledPropertyId:
		pRetVal^ = uia_variant_bool(win_a11y_node_is_enabled(n.flags))
	case UIA_IsKeyboardFocusablePropertyId:
		pRetVal^ = uia_variant_bool(.Focusable in n.flags)
	case UIA_HasKeyboardFocusPropertyId:
		pRetVal^ = uia_variant_bool(.Focused in n.flags)
	case UIA_IsControlElementPropertyId, UIA_IsContentElementPropertyId:
		pRetVal^ = uia_variant_bool(true)
	case UIA_IsPasswordPropertyId:
		pRetVal^ = uia_variant_bool(.Is_Password in n.flags)
	case UIA_IsOffscreenPropertyId:
		pRetVal^ = uia_variant_bool(.Visible not_in n.flags)
	case UIA_FrameworkIdPropertyId:
		pRetVal^ = uia_variant_bstr_utf8("Dagda")
	case UIA_AriaRolePropertyId:
		pRetVal^ = uia_variant_bstr_utf8(win_a11y_aria_role(n.role, n.flags))
	case UIA_HeadingLevelPropertyId:
		if n.role == .Heading && n.level >= 1 && n.level <= 9 {
			pRetVal^ = uia_variant_i4(UIA_HeadingLevel1 + i32(n.level - 1))
		} else {
			pRetVal^ = uia_variant_i4(UIA_HeadingLevel_None)
		}
	case UIA_ValueValuePropertyId:
		if win_a11y_node_supports_value(n.role, n.flags) {
			pRetVal^ = uia_variant_bstr_utf16(n.value_utf16)
		}
	case UIA_ValueIsReadOnlyPropertyId:
		if win_a11y_node_supports_value(n.role, n.flags) {
			pRetVal^ = uia_variant_bool(.Editable not_in n.flags)
		}
	case UIA_ToggleToggleStatePropertyId:
		if win_a11y_node_supports_toggle(n.flags) || (.Is_Menu_Item in n.flags && .Checked in n.flags) {
			pRetVal^ = uia_variant_i4(i32(win_a11y_toggle_state_from_flags(n.flags)))
		}
	}
	return UIA_S_OK
}

@(private = "file")
node_get_host_raw_element_provider :: proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^^IRawElementProviderSimple) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_simple_vtbl := IRawElementProviderSimple_VTable{
	QueryInterface             = node_simple_qi,
	AddRef                     = node_simple_add_ref,
	Release                    = node_simple_release,
	get_ProviderOptions        = node_get_provider_options,
	GetPatternProvider         = node_get_pattern_provider,
	GetPropertyValue           = node_get_property_value,
	get_HostRawElementProvider = node_get_host_raw_element_provider,
}

// Node IRawElementProviderFragment methods

@(private = "file")
node_frag_qi :: proc "system" (this: ^IRawElementProviderFragment, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_frag_add_ref :: proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	return node_add_ref_impl(p)
}

@(private = "file")
node_frag_release :: proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_frag_navigate :: proc "system" (this: ^IRawElementProviderFragment, direction: UIA_NavigateDirection, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}

	parent := s.nodes[idx].parent
	target := -1
	#partial switch direction {
	case .Parent:
		if id, has := parent.?; has {
			target, ok = win_a11y_find_node_locked(s, id)
			if !ok { return UIA_S_OK }
		} else if s.root != nil {
			_ = root_add_ref_impl(s.root)
			pRetVal^ = &s.root.fragment
		}
	case .NextSibling: target = s.nodes[idx].next - 1
	case .PreviousSibling: target = s.nodes[idx].previous - 1
	case .FirstChild: target = s.nodes[idx].children.first - 1
	case .LastChild: target = s.nodes[idx].children.last - 1
	}
	if target >= 0 {
		prov := win_a11y_get_or_create_provider_locked(s, s.nodes[target].id)
		if prov == nil { return UIA_E_OUTOFMEMORY }
		_ = node_add_ref_impl(prov)
		pRetVal^ = &prov.fragment
	}
	return UIA_S_OK
}

@(private = "file")
node_frag_get_runtime_id :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	alive := s.alive
	sync.mutex_unlock(&s.mu)
	if !alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}

	sa := uia_make_runtime_id_safearray(u64(p.node_id))
	if sa == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = sa
	return UIA_S_OK
}

@(private = "file")
node_frag_get_bounding_rectangle :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^UIA_Rect) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = {}
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	pRetVal^ = s.nodes[idx].screen_rect
	return UIA_S_OK
}

@(private = "file")
node_frag_get_embedded_roots :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
node_frag_set_focus :: proc "system" (this: ^IRawElementProviderFragment) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	flags := s.nodes[idx].flags
	sync.mutex_unlock(&s.mu)

	if !win_a11y_node_is_enabled(flags) || (.Focusable not_in flags) {
		return UIA_E_ELEMENTNOTENABLED
	}
	if !win_a11y_enqueue_command(s, {kind = .Set_Focus, id = p.node_id}) {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	return UIA_S_OK
}

@(private = "file")
node_frag_get_fragment_root :: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^IRawElementProviderFragmentRoot) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "fragment")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive || s.root == nil {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	_ = root_add_ref_impl(s.root)
	pRetVal^ = &s.root.fragment_root
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_fragment_vtbl := IRawElementProviderFragment_VTable{
	QueryInterface           = node_frag_qi,
	AddRef                   = node_frag_add_ref,
	Release                  = node_frag_release,
	Navigate                 = node_frag_navigate,
	GetRuntimeId             = node_frag_get_runtime_id,
	get_BoundingRectangle    = node_frag_get_bounding_rectangle,
	GetEmbeddedFragmentRoots = node_frag_get_embedded_roots,
	SetFocus                 = node_frag_set_focus,
	get_FragmentRoot         = node_frag_get_fragment_root,
}

// Node IInvokeProvider methods

@(private = "file")
node_invoke_qi :: proc "system" (this: ^IInvokeProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "invoke")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_invoke_add_ref :: proc "system" (this: ^IInvokeProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "invoke")
	return node_add_ref_impl(p)
}

@(private = "file")
node_invoke_release :: proc "system" (this: ^IInvokeProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "invoke")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_invoke_invoke :: proc "system" (this: ^IInvokeProvider) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "invoke")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	flags := s.nodes[idx].flags
	sync.mutex_unlock(&s.mu)

	if !win_a11y_node_is_enabled(flags) || (.Can_Activate not_in flags) {
		return UIA_E_ELEMENTNOTENABLED
	}
	if !win_a11y_enqueue_command(s, {kind = .Activate, id = p.node_id}) {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_invoke_vtbl := IInvokeProvider_VTable{
	QueryInterface = node_invoke_qi,
	AddRef         = node_invoke_add_ref,
	Release        = node_invoke_release,
	Invoke         = node_invoke_invoke,
}

// Node IToggleProvider methods

@(private = "file")
node_toggle_qi :: proc "system" (this: ^IToggleProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "toggle")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_toggle_add_ref :: proc "system" (this: ^IToggleProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "toggle")
	return node_add_ref_impl(p)
}

@(private = "file")
node_toggle_release :: proc "system" (this: ^IToggleProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "toggle")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_toggle_toggle :: proc "system" (this: ^IToggleProvider) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "toggle")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	flags := s.nodes[idx].flags
	sync.mutex_unlock(&s.mu)

	if !win_a11y_node_is_enabled(flags) || (.Can_Activate not_in flags) {
		return UIA_E_ELEMENTNOTENABLED
	}
	if !win_a11y_enqueue_command(s, {kind = .Activate, id = p.node_id}) {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	return UIA_S_OK
}

@(private = "file")
node_toggle_get_state :: proc "system" (this: ^IToggleProvider, pRetVal: ^UIA_ToggleState) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = .Off
	p := container_of(this, Win_A11y_Node_Provider, "toggle")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	pRetVal^ = win_a11y_toggle_state_from_flags(s.nodes[idx].flags)
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_toggle_vtbl := IToggleProvider_VTable{
	QueryInterface  = node_toggle_qi,
	AddRef          = node_toggle_add_ref,
	Release         = node_toggle_release,
	Toggle          = node_toggle_toggle,
	get_ToggleState = node_toggle_get_state,
}

// Node IValueProvider methods

@(private = "file")
node_value_qi :: proc "system" (this: ^IValueProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "value")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_value_add_ref :: proc "system" (this: ^IValueProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "value")
	return node_add_ref_impl(p)
}

@(private = "file")
node_value_release :: proc "system" (this: ^IValueProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "value")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_value_set_value :: proc "system" (this: ^IValueProvider, val: win.LPCWSTR) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "value")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	flags := s.nodes[idx].flags
	sync.mutex_unlock(&s.mu)

	if !win_a11y_node_is_enabled(flags) || (.Editable not_in flags) {
		return UIA_E_ELEMENTNOTENABLED
	}

	utf8_text, utf8_ok := uia_lpcwstr_to_utf8_checked(val, s.allocator)
	if !utf8_ok {
		return UIA_E_OUTOFMEMORY
	}
	if !win_a11y_enqueue_command(s, {kind = .Set_Value, id = p.node_id, text = utf8_text}) {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	return UIA_S_OK
}

@(private = "file")
node_value_get_value :: proc "system" (this: ^IValueProvider, pRetVal: ^win.BSTR) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "value")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	bstr := uia_alloc_bstr_utf16(s.nodes[idx].value_utf16)
	if bstr == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = bstr
	return UIA_S_OK
}

@(private = "file")
node_value_get_is_read_only :: proc "system" (this: ^IValueProvider, pRetVal: ^win.BOOL) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = true
	p := container_of(this, Win_A11y_Node_Provider, "value")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	pRetVal^ = win.BOOL(.Editable not_in s.nodes[idx].flags)
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_value_vtbl := IValueProvider_VTable{
	QueryInterface = node_value_qi,
	AddRef         = node_value_add_ref,
	Release        = node_value_release,
	SetValue       = node_value_set_value,
	get_Value      = node_value_get_value,
	get_IsReadOnly = node_value_get_is_read_only,
}

// Node ITextProvider methods

@(private = "file")
node_text_qi :: proc "system" (this: ^ITextProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	p := container_of(this, Win_A11y_Node_Provider, "text")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_qi_impl(p, riid, ppv)
}

@(private = "file")
node_text_add_ref :: proc "system" (this: ^ITextProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "text")
	return node_add_ref_impl(p)
}

@(private = "file")
node_text_release :: proc "system" (this: ^ITextProvider) -> win.ULONG {
	p := container_of(this, Win_A11y_Node_Provider, "text")
	context = runtime.default_context()
	context.allocator = p.state.allocator
	return node_release_impl(p)
}

@(private = "file")
node_text_get_selection :: proc "system" (this: ^ITextProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "text")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	n := &s.nodes[idx]
	nlen := len(n.value_utf16)
	start := clamp(n.sel_start_utf16, 0, nlen)
	end := clamp(n.sel_end_utf16, start, nlen)
	sync.mutex_unlock(&s.mu)

	tr := win_a11y_text_range_create(s, p.node_id, start, end)
	if tr == nil {
		return UIA_E_OUTOFMEMORY
	}
	sa := uia_make_unknown_safearray_1((^win.IUnknown)(&tr.iface))
	// SafeArrayPutElement AddRef'd tr; release our creation ref.
	_ = text_range_release_impl(tr)
	if sa == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = sa
	return UIA_S_OK
}

@(private = "file")
node_text_get_visible_ranges :: proc "system" (this: ^ITextProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "text")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	nlen := len(s.nodes[idx].value_utf16)
	sync.mutex_unlock(&s.mu)

	tr := win_a11y_text_range_create(s, p.node_id, 0, nlen)
	if tr == nil {
		return UIA_E_OUTOFMEMORY
	}
	sa := uia_make_unknown_safearray_1((^win.IUnknown)(&tr.iface))
	_ = text_range_release_impl(tr)
	if sa == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = sa
	return UIA_S_OK
}

@(private = "file")
node_text_range_from_child :: proc "system" (this: ^ITextProvider, childElement: ^IRawElementProviderSimple, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	_ = this
	_ = childElement
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
node_text_range_from_point :: proc "system" (this: ^ITextProvider, point: UIA_Point, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	_ = point
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "text")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	_, ok := win_a11y_find_node_locked(s, p.node_id)
	sync.mutex_unlock(&s.mu)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}

	tr := win_a11y_text_range_create(s, p.node_id, 0, 0)
	if tr == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = &tr.iface
	return UIA_S_OK
}

@(private = "file")
node_text_get_document_range :: proc "system" (this: ^ITextProvider, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	p := container_of(this, Win_A11y_Node_Provider, "text")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	nlen := len(s.nodes[idx].value_utf16)
	sync.mutex_unlock(&s.mu)

	tr := win_a11y_text_range_create(s, p.node_id, 0, nlen)
	if tr == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = &tr.iface
	return UIA_S_OK
}

@(private = "file")
node_text_get_supported_selection :: proc "system" (this: ^ITextProvider, pRetVal: ^UIA_SupportedTextSelection) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = .None
	p := container_of(this, Win_A11y_Node_Provider, "text")
	s := p.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, p.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	pRetVal^ = (.Editable in s.nodes[idx].flags || .Selectable_Text in s.nodes[idx].flags) ? .Single : .None
	return UIA_S_OK
}

@(private = "file")
win_a11y_node_text_vtbl := ITextProvider_VTable{
	QueryInterface             = node_text_qi,
	AddRef                     = node_text_add_ref,
	Release                    = node_text_release,
	GetSelection               = node_text_get_selection,
	GetVisibleRanges           = node_text_get_visible_ranges,
	RangeFromChild             = node_text_range_from_child,
	RangeFromPoint             = node_text_range_from_point,
	get_DocumentRange          = node_text_get_document_range,
	get_SupportedTextSelection = node_text_get_supported_selection,
}

// ============================================================================
// Text Range Provider (ITextRangeProvider, UTF-16 code units)
// ============================================================================

@(private = "file")
win_a11y_text_range_create :: proc(s: ^Win_A11y_State, node_id: dagda.Object_Id, start_utf16, end_utf16: int) -> ^Win_A11y_Text_Range_Provider {
	tr, err := new(Win_A11y_Text_Range_Provider, s.allocator)
	if err != nil || tr == nil {
		return nil
	}
	tr.iface.vtbl = &win_a11y_text_range_vtbl
	tr.ref_count = 1
	tr.state = s
	tr.node_id = node_id
	tr.start_utf16 = start_utf16
	tr.end_utf16 = max(start_utf16, end_utf16)
	win_a11y_state_add_ref(s)
	return tr
}

@(private = "file")
text_range_add_ref_impl :: proc "contextless" (tr: ^Win_A11y_Text_Range_Provider) -> win.ULONG {
	return win.ULONG(sync.atomic_add_explicit(&tr.ref_count, 1, .Relaxed) + 1)
}

@(private = "file")
text_range_release_impl :: proc(tr: ^Win_A11y_Text_Range_Provider) -> win.ULONG {
	prev := sync.atomic_sub_explicit(&tr.ref_count, 1, .Acq_Rel)
	rem := prev - 1
	if rem == 0 {
		s := tr.state
		alloc := s.allocator
		free(tr, alloc)
		win_a11y_state_release(s)
	}
	return win.ULONG(rem)
}

@(private = "file")
tr_qi :: proc "system" (this: ^ITextRangeProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT {
	if ppv == nil {
		return UIA_E_POINTER
	}
	ppv^ = nil
	if riid == nil {
		return UIA_E_INVALIDARG
	}
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	if uia_guid_equal(riid, &IID_IUnknown) || uia_guid_equal(riid, &IID_ITextRangeProvider) {
		ppv^ = &tr.iface
		_ = text_range_add_ref_impl(tr)
		return UIA_S_OK
	}
	return UIA_E_NOINTERFACE
}

@(private = "file")
tr_add_ref :: proc "system" (this: ^ITextRangeProvider) -> win.ULONG {
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	return text_range_add_ref_impl(tr)
}

@(private = "file")
tr_release :: proc "system" (this: ^ITextRangeProvider) -> win.ULONG {
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	context = runtime.default_context()
	context.allocator = tr.state.allocator
	return text_range_release_impl(tr)
}

@(private = "file")
tr_clone :: proc "system" (this: ^ITextRangeProvider, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	context = runtime.default_context()
	context.allocator = tr.state.allocator

	clone := win_a11y_text_range_create(tr.state, tr.node_id, tr.start_utf16, tr.end_utf16)
	if clone == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = &clone.iface
	return UIA_S_OK
}

@(private = "file")
tr_compare :: proc "system" (this: ^ITextRangeProvider, range: ^ITextRangeProvider, pRetVal: ^win.BOOL) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = false
	if range == nil || range.vtbl != &win_a11y_text_range_vtbl {
		return UIA_S_OK
	}
	a := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	b := container_of(range, Win_A11y_Text_Range_Provider, "iface")
	pRetVal^ = win.BOOL(a.state == b.state && a.node_id == b.node_id && a.start_utf16 == b.start_utf16 && a.end_utf16 == b.end_utf16)
	return UIA_S_OK
}

@(private = "file")
tr_compare_endpoints :: proc "system" (
	this: ^ITextRangeProvider,
	endpoint: UIA_TextPatternRangeEndpoint,
	targetRange: ^ITextRangeProvider,
	targetEndpoint: UIA_TextPatternRangeEndpoint,
	pRetVal: ^c.int,
) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = 0
	if targetRange == nil || targetRange.vtbl != &win_a11y_text_range_vtbl {
		return UIA_E_INVALIDARG
	}
	a := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	b := container_of(targetRange, Win_A11y_Text_Range_Provider, "iface")
	if a.state != b.state || a.node_id != b.node_id {
		return UIA_E_INVALIDARG
	}
	pos_a := endpoint == .Start ? a.start_utf16 : a.end_utf16
	pos_b := targetEndpoint == .Start ? b.start_utf16 : b.end_utf16
	pRetVal^ = c.int(pos_a - pos_b)
	return UIA_S_OK
}

@(private = "file")
tr_expand_to_enclosing_unit :: proc "system" (this: ^ITextRangeProvider, unit: UIA_TextUnit) -> win.HRESULT {
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	units := s.nodes[idx].value_utf16
	n := len(units)
	pos := clamp(tr.start_utf16, 0, n)

	switch unit {
	case .Document, .Page, .Format:
		tr.start_utf16 = 0
		tr.end_utf16 = n
	case .Character:
		if pos >= n {
			tr.start_utf16 = n
			tr.end_utf16 = n
		} else {
			next_pos, _ := a11y_utf16_step_char(units, pos, 1)
			tr.start_utf16 = pos
			tr.end_utf16 = next_pos
		}
	case .Line, .Paragraph:
		ls := pos
		for ls > 0 && units[ls - 1] != '\n' {
			ls -= 1
		}
		le := pos
		for le < n && units[le] != '\n' {
			le += 1
		}
		tr.start_utf16 = ls
		tr.end_utf16 = le
	case .Word:
		is_space :: proc(u: u16) -> bool {
			return u == ' ' || u == '\t' || u == '\n' || u == '\r'
		}
		ws := pos
		for ws > 0 && !is_space(units[ws - 1]) {
			ws -= 1
		}
		we := pos
		for we < n && !is_space(units[we]) {
			we += 1
		}
		tr.start_utf16 = ws
		tr.end_utf16 = we
	}
	return UIA_S_OK
}

@(private = "file")
tr_find_attribute :: proc "system" (this: ^ITextRangeProvider, attributeId: i32, val: UIA_VARIANT, backward: win.BOOL, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	_ = this
	_ = attributeId
	_ = val
	_ = backward
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
tr_find_text :: proc "system" (this: ^ITextRangeProvider, text: win.BSTR, backward: win.BOOL, ignoreCase: win.BOOL, pRetVal: ^^ITextRangeProvider) -> win.HRESULT {
	_ = this
	_ = text
	_ = backward
	_ = ignoreCase
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	return UIA_S_OK
}

@(private = "file")
tr_get_attribute_value :: proc "system" (this: ^ITextRangeProvider, attributeId: i32, pRetVal: ^UIA_VARIANT) -> win.HRESULT {
	_ = this
	_ = attributeId
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = uia_variant_empty()
	return UIA_S_OK
}

@(private = "file")
tr_get_bounding_rectangles :: proc "system" (this: ^ITextRangeProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	rect := s.nodes[idx].screen_rect
	sync.mutex_unlock(&s.mu)

	sa := uia_make_rect_safearray(rect)
	if sa == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = sa
	return UIA_S_OK
}

@(private = "file")
tr_get_enclosing_element :: proc "system" (this: ^ITextRangeProvider, pRetVal: ^^IRawElementProviderSimple) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	if _, ok := win_a11y_find_node_locked(s, tr.node_id); !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	prov := win_a11y_get_or_create_provider_locked(s, tr.node_id)
	if prov == nil {
		return UIA_E_OUTOFMEMORY
	}
	_ = node_add_ref_impl(prov)
	pRetVal^ = &prov.simple
	return UIA_S_OK
}

@(private = "file")
tr_get_text :: proc "system" (this: ^ITextRangeProvider, maxLength: c.int, pRetVal: ^win.BSTR) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = nil
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	units := s.nodes[idx].value_utf16
	n := len(units)
	sc := clamp(tr.start_utf16, 0, n)
	ec := clamp(tr.end_utf16, sc, n)
	if maxLength >= 0 && ec - sc > int(maxLength) {
		ec = sc + int(maxLength)
	}
	bstr := uia_alloc_bstr_utf16(units[sc:ec])
	if bstr == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = bstr
	return UIA_S_OK
}

@(private = "file")
tr_step_offset :: proc(units: []u16, pos: int, unit: UIA_TextUnit, count: int) -> (new_pos: int, moved: int) {
	n := len(units)
	p := clamp(pos, 0, n)
	if count == 0 {
		return p, 0
	}
	switch unit {
	case .Character:
		return a11y_utf16_step_char(units, p, count)
	case .Document, .Page, .Format:
		if count > 0 {
			return n, p < n ? 1 : 0
		}
		return 0, p > 0 ? -1 : 0
	case .Line, .Paragraph, .Word:
		return a11y_utf16_step_char(units, p, count)
	}
	return p, 0
}

@(private = "file")
tr_move :: proc "system" (this: ^ITextRangeProvider, unit: UIA_TextUnit, count: c.int, pRetVal: ^c.int) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = 0
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	units := s.nodes[idx].value_utf16
	new_pos, moved := tr_step_offset(units, tr.start_utf16, unit, int(count))
	tr.start_utf16 = new_pos
	tr.end_utf16 = new_pos
	pRetVal^ = c.int(moved)
	return UIA_S_OK
}

@(private = "file")
tr_move_endpoint_by_unit :: proc "system" (
	this: ^ITextRangeProvider,
	endpoint: UIA_TextPatternRangeEndpoint,
	unit: UIA_TextUnit,
	count: c.int,
	pRetVal: ^c.int,
) -> win.HRESULT {
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	pRetVal^ = 0
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !s.alive {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	units := s.nodes[idx].value_utf16
	if endpoint == .Start {
		new_pos, moved := tr_step_offset(units, tr.start_utf16, unit, int(count))
		tr.start_utf16 = new_pos
		if tr.start_utf16 > tr.end_utf16 {
			tr.end_utf16 = tr.start_utf16
		}
		pRetVal^ = c.int(moved)
	} else {
		new_pos, moved := tr_step_offset(units, tr.end_utf16, unit, int(count))
		tr.end_utf16 = new_pos
		if tr.end_utf16 < tr.start_utf16 {
			tr.start_utf16 = tr.end_utf16
		}
		pRetVal^ = c.int(moved)
	}
	return UIA_S_OK
}

@(private = "file")
tr_move_endpoint_by_range :: proc "system" (
	this: ^ITextRangeProvider,
	endpoint: UIA_TextPatternRangeEndpoint,
	targetRange: ^ITextRangeProvider,
	targetEndpoint: UIA_TextPatternRangeEndpoint,
) -> win.HRESULT {
	if targetRange == nil || targetRange.vtbl != &win_a11y_text_range_vtbl {
		return UIA_E_INVALIDARG
	}
	a := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	b := container_of(targetRange, Win_A11y_Text_Range_Provider, "iface")
	if a.state != b.state || a.node_id != b.node_id {
		return UIA_E_INVALIDARG
	}
	target_pos := targetEndpoint == .Start ? b.start_utf16 : b.end_utf16
	if endpoint == .Start {
		a.start_utf16 = target_pos
		if a.start_utf16 > a.end_utf16 {
			a.end_utf16 = a.start_utf16
		}
	} else {
		a.end_utf16 = target_pos
		if a.end_utf16 < a.start_utf16 {
			a.start_utf16 = a.end_utf16
		}
	}
	return UIA_S_OK
}

@(private = "file")
tr_select :: proc "system" (this: ^ITextRangeProvider) -> win.HRESULT {
	tr := container_of(this, Win_A11y_Text_Range_Provider, "iface")
	s := tr.state
	context = runtime.default_context()
	context.allocator = s.allocator

	sync.mutex_lock(&s.mu)
	if !s.alive {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	idx, ok := win_a11y_find_node_locked(s, tr.node_id)
	if !ok {
		sync.mutex_unlock(&s.mu)
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	flags := s.nodes[idx].flags
	nlen := len(s.nodes[idx].value_utf16)
	sync.mutex_unlock(&s.mu)

	if !win_a11y_node_is_enabled(flags) || (.Editable not_in flags) {
		return UIA_E_ELEMENTNOTENABLED
	}
	sc := clamp(tr.start_utf16, 0, nlen)
	ec := clamp(tr.end_utf16, sc, nlen)
	if !win_a11y_enqueue_command(s, {
		kind            = .Select_Text_Range,
		id              = tr.node_id,
		sel_start_utf16 = sc,
		sel_end_utf16   = ec,
	}) {
		return UIA_E_ELEMENTNOTAVAILABLE
	}
	return UIA_S_OK
}

@(private = "file")
tr_add_to_selection :: proc "system" (this: ^ITextRangeProvider) -> win.HRESULT {
	_ = this
	return UIA_E_INVALIDOPERATION
}

@(private = "file")
tr_remove_from_selection :: proc "system" (this: ^ITextRangeProvider) -> win.HRESULT {
	_ = this
	return UIA_E_INVALIDOPERATION
}

@(private = "file")
tr_scroll_into_view :: proc "system" (this: ^ITextRangeProvider, alignToTop: win.BOOL) -> win.HRESULT {
	_ = this
	_ = alignToTop
	return UIA_S_OK
}

@(private = "file")
tr_get_children :: proc "system" (this: ^ITextRangeProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT {
	_ = this
	if pRetVal == nil {
		return UIA_E_POINTER
	}
	sa := uia_make_empty_safearray(UIA_VT_UNKNOWN)
	if sa == nil {
		return UIA_E_OUTOFMEMORY
	}
	pRetVal^ = sa
	return UIA_S_OK
}

@(private = "file")
win_a11y_text_range_vtbl := ITextRangeProvider_VTable{
	QueryInterface        = tr_qi,
	AddRef                = tr_add_ref,
	Release               = tr_release,
	Clone                 = tr_clone,
	Compare               = tr_compare,
	CompareEndpoints      = tr_compare_endpoints,
	ExpandToEnclosingUnit = tr_expand_to_enclosing_unit,
	FindAttribute         = tr_find_attribute,
	FindText              = tr_find_text,
	GetAttributeValue     = tr_get_attribute_value,
	GetBoundingRectangles = tr_get_bounding_rectangles,
	GetEnclosingElement   = tr_get_enclosing_element,
	GetText               = tr_get_text,
	Move                  = tr_move,
	MoveEndpointByUnit    = tr_move_endpoint_by_unit,
	MoveEndpointByRange   = tr_move_endpoint_by_range,
	Select                = tr_select,
	AddToSelection        = tr_add_to_selection,
	RemoveFromSelection   = tr_remove_from_selection,
	ScrollIntoView        = tr_scroll_into_view,
	GetChildren           = tr_get_children,
}
