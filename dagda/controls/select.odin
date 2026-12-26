package controls

import "core:slice"
import "core:strings"
import "dagda:dagda"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

// Select and Combobox (#437):
//
// - Select: skin-driven trigger button opening a floating, virtualized option
//   list (Scroll_Container + Virtual_List_Spec) with Up/Down/Home/End/PageUp/
//   PageDown/Enter/Escape keyboard navigation, Check icon selection indicator,
//   and Combo_Box / List / List_Item accessibility roles.
// - Combobox: editable filter input using dagda.fuzzy_score and a virtualized
//   option list so 1,000+ options stay fast and flat.

Select_Option :: struct {
	id:       dagda.Object_Id, // stable option identity (never a loop index)
	text:     string,
	disabled: bool,
}

Select_Event_Kind :: enum u8 {
	None,
	Opened,
	Closed,
	Highlighted,
	Selected,
}

Select_Event :: struct {
	kind:    Select_Event_Kind,
	control: dagda.Object_Id,
	option:  dagda.Object_Id,
	index:   int, // index into the caller's options slice (-1 when none)
}

SELECT_DEFAULT_MAX_VISIBLE :: 6

// --- Select -----------------------------------------------------------------

Select_State :: struct {
	open:                  bool,
	selected:              dagda.Object_Id,
	has_selected:          bool,
	highlighted:           int, // index into options (-1 when none)
	max_visible:           int, // default SELECT_DEFAULT_MAX_VISIBLE
	scroll_to_highlighted: bool,

	// Updated on every build from select_trigger / select_popup.
	trigger_id:            dagda.Object_Id,
	popup_id:              dagda.Object_Id,
	list_id:               dagda.Object_Id,
	scroll_id:             dagda.Object_Id,
	trigger_scope:         Scope_Ref,
	trigger_rect:          dagda.Rect,
	popup_rect:            dagda.Rect,
	list_rect:             dagda.Rect,
	row_height:            f32,
	option_count:          int,

	// Reusable per-frame tables for O(1) virtual lookup and scroll membership.
	option_ids:            [dynamic]dagda.Object_Id,
	option_disabled:       [dynamic]bool,
	id_to_index:           map[dagda.Object_Id]int,
	scroll_children:       [dynamic]dagda.Object_Id,
}

select_destroy :: proc(s: ^Select_State) {
	delete(s.option_ids)
	delete(s.option_disabled)
	delete(s.id_to_index)
	delete(s.scroll_children)
	s^ = {}
}

select_set_selected :: proc(s: ^Select_State, id: dagda.Object_Id) {
	s.selected = id
	s.has_selected = true
}

select_clear_selected :: proc(s: ^Select_State) {
	s.selected = 0
	s.has_selected = false
}

@(private = "file")
select_row_id_cb :: proc(data: rawptr, index: int) -> (dagda.Object_Id, bool) {
	s := (^Select_State)(data)
	if s == nil || index < 0 || index >= len(s.option_ids) {
		return 0, false
	}
	return s.option_ids[index], true
}

@(private = "file")
select_row_index_cb :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	s := (^Select_State)(data)
	if s == nil {
		return 0, false
	}
	idx, ok := s.id_to_index[id]
	return idx, ok
}

@(private = "file")
select_sync_options :: proc(s: ^Select_State, options: []Select_Option) {
	s.option_count = len(options)
	resize(&s.option_ids, len(options))
	resize(&s.option_disabled, len(options))
	clear(&s.id_to_index)
	for opt, i in options {
		s.option_ids[i] = opt.id
		s.option_disabled[i] = opt.disabled
		s.id_to_index[opt.id] = i
	}
}

@(private = "file")
select_first_enabled :: proc(disabled: []bool) -> int {
	for d, i in disabled {
		if !d {
			return i
		}
	}
	return -1
}

@(private = "file")
select_step_enabled :: proc(disabled: []bool, from, delta: int) -> int {
	n := len(disabled)
	if n == 0 {
		return -1
	}
	if delta == 0 {
		if from >= 0 && from < n && !disabled[from] {
			return from
		}
		return select_first_enabled(disabled)
	}
	dir := delta > 0 ? 1 : -1
	steps := abs(delta)
	cur := clamp(from, -1, n)
	last_valid := (from >= 0 && from < n && !disabled[from]) ? from : -1
	for _ in 0 ..< steps {
		nxt := cur + dir
		for nxt >= 0 && nxt < n && disabled[nxt] {
			nxt += dir
		}
		if nxt < 0 || nxt >= n {
			break
		}
		cur = nxt
		last_valid = cur
	}
	return last_valid
}

@(private = "file")
select_edge_enabled :: proc(disabled: []bool, from_end: bool) -> int {
	n := len(disabled)
	if n == 0 {
		return -1
	}
	if !from_end {
		for i in 0 ..< n {
			if !disabled[i] {
				return i
			}
		}
		return -1
	}
	for i := n - 1; i >= 0; i -= 1 {
		if !disabled[i] {
			return i
		}
	}
	return -1
}

@(private = "file")
rect_contains :: proc(r: dagda.Rect, p: dagda.Point) -> bool {
	return p.x >= r.x && p.x <= r.x + r.width && p.y >= r.y && p.y <= r.y + r.height
}

@(private = "file")
copy_utf8_clamped :: proc(dst: []u8, src: string) -> int {
	n := min(len(dst), len(src))
	if n < len(src) {
		for n > 0 && (src[n] & 0xC0) == 0x80 {
			n -= 1
		}
	}
	return copy(dst[:n], src[:n])
}

@(private = "file")
popup_target_scope :: proc(ui: ^Ui, trigger_scope: Scope_Ref) -> Scope_Ref {
	if enclosing, ok := innermost_open(ui); ok {
		return enclosing
	}
	if scope_valid(ui, trigger_scope) {
		return trigger_scope
	}
	return {}
}

// select_trigger builds the Select trigger button in place. Pair with
// select_popup near the end of the canvas build so the floating option list
// paints over page content (and under dialogs and toasts).
select_trigger :: proc(
	ui: ^Ui,
	s: ^Select_State,
	info: dagda.Object_Info,
	rect: dagda.Rect,
	options: []Select_Option,
	placeholder := "Select...",
	disabled := false,
) {
	t := ui.tokens
	if disabled {
		// A disabled select shows its value and cannot be opened.
		s.open = false
	}
	s.trigger_id = info.id
	s.popup_id = part_id(info.id, 2)
	s.list_id = part_id(info.id, 3)
	s.scroll_id = part_id(info.id, 4)
	s.trigger_rect = rect
	s.trigger_scope, _ = innermost_open(ui)
	s.row_height = px(t, t.row_h)
	select_sync_options(s, options)

	display := placeholder
	is_placeholder := true
	if s.has_selected {
		if idx, ok := s.id_to_index[s.selected]; ok && idx >= 0 && idx < len(options) {
			display = options[idx].text
			is_placeholder = false
		}
	}

	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 2, 1) {
		return
	}
	add_element(ui, info, .Button, rect, display)
	disable_last(ui, disabled)
	st := button_style(t, .Standard)
	st.align = .Left
	st.inset = px(t, 10)
	if is_placeholder {
		st.text = t.text_muted
	}
	if s.open {
		st.border = t.accent
	}
	add_button_style(ui, info.id, st)
	add_a11y(ui, {id = info.id, role = .Combo_Box, name = display})
	if !disabled {
		scope_add(ui, {}, info.id)
	}

	// Trailing chevron indicator painted on the right side of the trigger.
	// Kept inside the right gutter so the trigger button receives clicks
	// across its face while showing expand/collapse state.
	isz := px(t, 14)
	icon_rect := dagda.Rect{rect.x + rect.width - isz - px(t, 10), rect.y + (rect.height - isz) / 2, isz, isz}
	ic: icons.Icon = s.open ? .Chevron_Up : .Chevron_Down
	icon(ui, part_id(info.id, 1), icon_rect, ic, s.open ? .Accent : .Muted, role = "select.chevron", disabled = disabled)
}

// select_popup builds the floating virtualized option list when s.open is
// true. Call near the end of the canvas build (before dialogs and toasts) so
// the popup sits cleanly above underlying page controls.
select_popup :: proc(ui: ^Ui, s: ^Select_State, info: dagda.Object_Info, options: []Select_Option) {
	if !s.open {
		s.popup_rect = {}
		s.list_rect = {}
		return
	}
	t := ui.tokens
	s.trigger_id = info.id
	s.popup_id = part_id(info.id, 2)
	s.list_id = part_id(info.id, 3)
	s.scroll_id = part_id(info.id, 4)
	s.row_height = px(t, t.row_h)
	select_sync_options(s, options)

	max_vis := s.max_visible > 0 ? s.max_visible : SELECT_DEFAULT_MAX_VISIBLE
	pad := px(t, 4)
	vis_count := min(max(len(options), 1), max_vis)
	popup_w := max(s.trigger_rect.width, px(t, 160))
	popup_h := f32(vis_count) * s.row_height + 2 * pad
	popup, _ := dagda.popover_place(
		{0, 0, ui.size.width, ui.size.height},
		s.trigger_rect,
		{popup_w, popup_h},
		.Below,
		px(t, 4),
	)
	s.popup_rect = popup
	list_rect := dagda.Rect{popup.x + pad, popup.y + pad, max(popup.width - 2 * pad, 0), max(popup.height - 2 * pad, 0)}
	s.list_rect = list_rect

	m := control_begin(ui)
	defer control_end(ui, m)

	popup_scope := popup_target_scope(ui, s.trigger_scope)

	add_shape(
		ui,
		s.popup_id,
		"select.popup",
		.Rectangle,
		popup,
		t.surface_raised,
		t.border,
		1,
		px(t, t.radius),
		role_surface(t, t.surfaces.surface_raised),
		scale_shadow(t, t.shadow_popover),
	)
	add_a11y(ui, {id = s.popup_id, role = .List, name = "Options", parent = info.id})
	scope_add(ui, popup_scope, s.popup_id)

	if len(options) == 0 {
		empty_id := part_id(info.id, 5)
		label(ui, {id = empty_id, role = "select.empty"}, list_rect, "No options", .Muted, .Center)
		scope_add(ui, popup_scope, empty_id)
		return
	}

	if s.scroll_to_highlighted {
		s.scroll_to_highlighted = false
		if s.highlighted >= 0 && s.highlighted < len(options) {
			total_h := f32(len(options)) * s.row_height
			cur_off, _ := sdlhost.scroll_offset_of(s.scroll_id)
			want := dagda.scroll_offset_for_rect(
				cur_off,
				{0, f32(s.highlighted) * s.row_height, max(list_rect.width, 1), s.row_height},
				{list_rect.width, list_rect.height},
				{list_rect.width, total_h},
			)
			_ = sdlhost.scroll_prepare_offset(s.scroll_id, want)
		}
	}

	vis := sdlhost.scroll_visible_rows(s.scroll_id, list_rect.height, len(options), s.row_height, overscan = 1)
	clear(&s.scroll_children)
	has_scrollbar := vis.total_height > list_rect.height + 0.5
	row_w := max(list_rect.width - (has_scrollbar ? px(t, 12) : 0), 0)
	check_sz := px(t, 14)
	base_inset := px(t, 8)
	text_inset := base_inset + check_sz + px(t, 6)

	for i in vis.first ..< vis.first + vis.count {
		opt := options[i]
		r := dagda.Rect{0, f32(i) * s.row_height, row_w, s.row_height}
		add_element(ui, {id = opt.id, role = "select.option"}, .Button, r, opt.text, focus = .Child)
		if opt.disabled && ui.n_elements > 0 {
			ui.elements[ui.n_elements - 1].disabled = true
		}
		is_sel := s.has_selected && opt.id == s.selected
		is_hi := i == s.highlighted
		st := button_style(t, .Quiet, is_hi)
		st.align = .Left
		st.weight = nil // menu options read as body text
		st.corner_radius = px(t, 4)
		if is_sel {
			st.inset = base_inset
			st.icon_image_id = icons.image_id(.Check)
			st.icon_size = check_sz
			st.icon_tint = is_hi ? t.selection_text : t.accent
			st.icon_hover_tint = is_hi ? t.selection_text : t.accent
		} else {
			st.inset = text_inset
		}
		if opt.disabled {
			st.text = t.text_muted
		}
		add_button_style(ui, opt.id, st)
		add_a11y(ui, {id = opt.id, role = .List_Item, name = opt.text, parent = s.popup_id})
		scope_add(ui, popup_scope, opt.id)
		append(&s.scroll_children, opt.id)
	}

	sc := dagda.Scroll_Container{
		id           = s.scroll_id,
		role         = "select.scroll",
		viewport     = list_rect,
		content_size = {list_rect.width, vis.total_height},
		virtual_list = {
			row_count       = len(options),
			row_height      = s.row_height,
			row_id_of       = select_row_id_cb,
			row_index_of    = select_row_index_cb,
			row_lookup_data = s,
		},
	}
	add_scroll_container(ui, sc, s.scroll_children[:])
}

// select is a convenience wrapper that emits both select_trigger and
// select_popup in sequence (for simple layouts where nothing drawn later
// overlaps the popup).
select :: proc(
	ui: ^Ui,
	s: ^Select_State,
	info: dagda.Object_Info,
	rect: dagda.Rect,
	options: []Select_Option,
	placeholder := "Select...",
	disabled := false,
) {
	select_trigger(ui, s, info, rect, options, placeholder, disabled)
	select_popup(ui, s, info, options)
}

@(private = "file")
select_open_and_focus :: proc(s: ^Select_State) {
	s.open = true
	idx := -1
	if s.has_selected {
		if found_idx, ok := s.id_to_index[s.selected]; ok && found_idx >= 0 && found_idx < len(s.option_disabled) && !s.option_disabled[found_idx] {
			idx = found_idx
		}
	}
	if idx < 0 {
		idx = select_first_enabled(s.option_disabled[:])
	}
	s.highlighted = idx
	s.scroll_to_highlighted = true
	if idx >= 0 && idx < len(s.option_ids) {
		_ = sdlhost.scroll_into_view(s.scroll_id, {0, f32(idx) * s.row_height, max(s.list_rect.width, 1), max(s.row_height, 1)})
	}
	_ = sdlhost.request_focus(s.trigger_id)
}

// select_activate translates App.handle's .Activate for the trigger button or
// any option row of s.
select_activate :: proc(s: ^Select_State, id: dagda.Object_Id) -> (ev: Select_Event, ok: bool) {
	if id == s.trigger_id {
		if s.open {
			// Local keyboard Enter/Space on the focused trigger while the list
			// is open commits the highlighted option; a pointer click or
			// driver invoke on the trigger toggles the popup closed.
			_, clicks := sdlhost.current_activation_click()
			if sdlhost.current_action_origin() == .Local && clicks == 0 &&
			   s.highlighted >= 0 && s.highlighted < len(s.option_ids) && !s.option_disabled[s.highlighted] {
				opt_id := s.option_ids[s.highlighted]
				s.selected = opt_id
				s.has_selected = true
				s.open = false
				_ = sdlhost.request_focus(s.trigger_id)
				return {kind = .Selected, control = s.trigger_id, option = opt_id, index = s.highlighted}, true
			}
			s.open = false
			_ = sdlhost.request_focus(s.trigger_id)
			return {kind = .Closed, control = s.trigger_id, index = -1}, true
		}
		select_open_and_focus(s)
		return {kind = .Opened, control = s.trigger_id, index = s.highlighted}, true
	}
	if idx, found := s.id_to_index[id]; found && idx >= 0 && idx < len(s.option_disabled) {
		if s.option_disabled[idx] {
			return {}, false
		}
		s.selected = id
		s.has_selected = true
		s.highlighted = idx
		s.open = false
		_ = sdlhost.request_focus(s.trigger_id)
		return {kind = .Selected, control = s.trigger_id, option = id, index = idx}, true
	}
	return {}, false
}

// select_key handles keyboard navigation for a Select from App.on_key:
// Down/Up on the focused trigger opens the list; Up/Down/Home/End/PageUp/
// PageDown move the highlight and focus through enabled options; Escape closes
// the list and returns focus to the trigger.
select_key :: proc(s: ^Select_State, k: sdlhost.Key, mods: sdlhost.Key_Mods, focused: sdlhost.Focused_Button) -> (ev: Select_Event, ok: bool) {
	_ = mods
	if s.open {
		if k == .Escape {
			s.open = false
			_ = sdlhost.request_focus(s.trigger_id)
			return {kind = .Closed, control = s.trigger_id, index = -1}, true
		}
		page := max(s.max_visible > 0 ? s.max_visible : SELECT_DEFAULT_MAX_VISIBLE, 1)
		next := s.highlighted
		#partial switch k {
		case .Down:     next = select_step_enabled(s.option_disabled[:], s.highlighted, 1)
		case .Up:       next = select_step_enabled(s.option_disabled[:], s.highlighted, -1)
		case .PageDown: next = select_step_enabled(s.option_disabled[:], s.highlighted, page)
		case .PageUp:   next = select_step_enabled(s.option_disabled[:], s.highlighted, -page)
		case .Home:     next = select_edge_enabled(s.option_disabled[:], false)
		case .End:      next = select_edge_enabled(s.option_disabled[:], true)
		case .Enter:
			if s.highlighted >= 0 && s.highlighted < len(s.option_ids) && !s.option_disabled[s.highlighted] {
				opt_id := s.option_ids[s.highlighted]
				s.selected = opt_id
				s.has_selected = true
				s.open = false
				_ = sdlhost.request_focus(s.trigger_id)
				return {kind = .Selected, control = s.trigger_id, option = opt_id, index = s.highlighted}, true
			}
			return {}, false
		case:
			return {}, false
		}
		if next < 0 || next >= len(s.option_ids) {
			return {}, false
		}
		s.highlighted = next
		s.scroll_to_highlighted = true
		opt_id := s.option_ids[next]
		_ = sdlhost.scroll_into_view(s.scroll_id, {0, f32(next) * s.row_height, max(s.list_rect.width, 1), max(s.row_height, 1)})
		return {kind = .Highlighted, control = s.trigger_id, option = opt_id, index = next}, true
	}

	if focused.focused && focused.id == s.trigger_id && (k == .Down || k == .Up) {
		select_open_and_focus(s)
		return {kind = .Opened, control = s.trigger_id, index = s.highlighted}, true
	}
	return {}, false
}

// select_pointer closes an open Select popup when a press lands outside both
// its trigger and its popup panel.
select_pointer :: proc(s: ^Select_State, ev: sdlhost.Pointer_Event) -> (ev_out: Select_Event, ok: bool) {
	if !s.open || ev.phase != .Press {
		return {}, false
	}
	if rect_contains(s.trigger_rect, ev.point) || rect_contains(s.popup_rect, ev.point) {
		return {}, false
	}
	s.open = false
	return {kind = .Closed, control = s.trigger_id, index = -1}, true
}

// --- Combobox (editable fuzzy filter + virtualized option list) -------------

COMBOBOX_QUERY_MAX :: 256

// COMBOBOX_KEYMAP binds Up/Down/PageUp/PageDown/Enter/Escape while a combobox
// filter field has text focus (context "combobox").
COMBOBOX_KEYMAP :: `{"bindings":[
	{"keys":"down","action":"combobox.down","context":"combobox"},
	{"keys":"up","action":"combobox.up","context":"combobox"},
	{"keys":"pagedown","action":"combobox.page_down","context":"combobox"},
	{"keys":"pageup","action":"combobox.page_up","context":"combobox"},
	{"keys":"enter","action":"combobox.accept","context":"combobox"},
	{"keys":"escape","action":"combobox.close","context":"combobox"}
]}`

// combobox_actions returns the Named_Action declarations matching
// COMBOBOX_KEYMAP. Pass a slice of the returned array in App.actions.
combobox_actions :: proc() -> [6]dagda.Named_Action {
	return {
		{name = "combobox.down", label = "Combobox next option"},
		{name = "combobox.up", label = "Combobox previous option"},
		{name = "combobox.page_down", label = "Combobox page down"},
		{name = "combobox.page_up", label = "Combobox page up"},
		{name = "combobox.accept", label = "Combobox accept highlighted option"},
		{name = "combobox.close", label = "Combobox close popup"},
	}
}

Combobox_Match :: struct {
	option_index: int,
	id:           dagda.Object_Id,
	score:        int,
	disabled:     bool,
}

Combobox_State :: struct {
	open:                   bool,
	selected:               dagda.Object_Id,
	has_selected:           bool,
	highlighted:            int, // index into filtered (-1 when none)
	max_visible:            int, // default 7
	query_buf:              [COMBOBOX_QUERY_MAX]u8,
	query_len:              int,
	filter_active:          bool, // true when filtering options by query; false when browsing all options
	query_is_picked_label:  bool, // true when query_buf holds the picked option's label rather than a user-typed filter
	scroll_to_highlighted:  bool,
	suppress_open_on_focus: bool,
	filter_dirty:           bool,
	options_generation:     u64, // bump when options slice contents change
	last_options_len:       int,
	last_options_gen:       u64,

	input_id:               dagda.Object_Id,
	toggle_id:              dagda.Object_Id,
	popup_id:               dagda.Object_Id,
	scroll_id:              dagda.Object_Id,
	trigger_scope:          Scope_Ref,
	trigger_rect:           dagda.Rect,
	popup_rect:             dagda.Rect,
	list_rect:              dagda.Rect,
	row_height:             f32,

	filtered:               [dynamic]Combobox_Match,
	id_to_filtered:         map[dagda.Object_Id]int,
	scroll_children:        [dynamic]dagda.Object_Id,
}

combobox_destroy :: proc(cb: ^Combobox_State) {
	delete(cb.filtered)
	delete(cb.id_to_filtered)
	delete(cb.scroll_children)
	cb^ = {}
}

combobox_query :: proc(cb: ^Combobox_State) -> string {
	return string(cb.query_buf[:cb.query_len])
}

combobox_set_selected :: proc(cb: ^Combobox_State, opt: Select_Option) {
	cb.selected = opt.id
	cb.has_selected = true
	cb.query_len = copy_utf8_clamped(cb.query_buf[:], opt.text)
	cb.filter_active = false
	cb.query_is_picked_label = true
	cb.filter_dirty = true
}

@(private = "file")
combobox_row_id_cb :: proc(data: rawptr, index: int) -> (dagda.Object_Id, bool) {
	cb := (^Combobox_State)(data)
	if cb == nil || index < 0 || index >= len(cb.filtered) {
		return 0, false
	}
	return cb.filtered[index].id, true
}

@(private = "file")
combobox_row_index_cb :: proc(data: rawptr, id: dagda.Object_Id) -> (int, bool) {
	cb := (^Combobox_State)(data)
	if cb == nil {
		return 0, false
	}
	idx, ok := cb.id_to_filtered[id]
	return idx, ok
}

// combobox_refilter recomputes cb.filtered against options using
// dagda.fuzzy_score when cb.filter_active is true (sorting matches by
// descending score while preserving original order on ties), or lists all
// options when browsing unfiltered (cb.filter_active == false).
combobox_refilter :: proc(cb: ^Combobox_State, options: []Select_Option) {
	q := cb.filter_active ? strings.trim_space(combobox_query(cb)) : ""
	clear(&cb.filtered)
	clear(&cb.id_to_filtered)
	if len(q) == 0 {
		reserve(&cb.filtered, len(options))
		for opt, i in options {
			append(&cb.filtered, Combobox_Match{
				option_index = i,
				id           = opt.id,
				score        = 0,
				disabled     = opt.disabled,
			})
		}
	} else {
		for opt, i in options {
			if score, ok := dagda.fuzzy_score(q, opt.text); ok {
				append(&cb.filtered, Combobox_Match{
					option_index = i,
					id           = opt.id,
					score        = score,
					disabled     = opt.disabled,
				})
			}
		}
		slice.sort_by(cb.filtered[:], proc(a, b: Combobox_Match) -> bool {
			if a.score != b.score {
				return a.score > b.score
			}
			return a.option_index < b.option_index
		})
	}
	for m, i in cb.filtered {
		cb.id_to_filtered[m.id] = i
	}
	cb.filter_dirty = false
	cb.last_options_len = len(options)
	cb.last_options_gen = cb.options_generation
	if cb.highlighted < 0 || cb.highlighted >= len(cb.filtered) || cb.filtered[cb.highlighted].disabled {
		cb.highlighted = combobox_first_enabled(cb)
	}
}

@(private = "file")
combobox_ensure_filtered :: proc(cb: ^Combobox_State, options: []Select_Option) {
	if cb.filter_dirty || (len(cb.filtered) == 0 && len(options) > 0 && (!cb.filter_active || cb.query_len == 0)) ||
	   cb.last_options_len != len(options) || cb.last_options_gen != cb.options_generation {
		combobox_refilter(cb, options)
	}
}

@(private = "file")
combobox_open_popup :: proc(cb: ^Combobox_State, options: []Select_Option, highlight_last := false) {
	cb.open = true
	cb.suppress_open_on_focus = false
	// Keep filtering if the field holds a user-typed query; drop the filter
	// only when the field is empty or displays the picked option's label.
	cb.filter_active = !cb.query_is_picked_label && len(strings.trim_space(combobox_query(cb))) > 0
	cb.filter_dirty = true
	combobox_ensure_filtered(cb, options)
	if highlight_last {
		cb.highlighted = combobox_edge_enabled(cb, true)
	} else if cb.has_selected {
		if idx, ok := cb.id_to_filtered[cb.selected]; ok && idx >= 0 && idx < len(cb.filtered) && !cb.filtered[idx].disabled {
			cb.highlighted = idx
		} else {
			cb.highlighted = combobox_first_enabled(cb)
		}
	} else {
		cb.highlighted = combobox_first_enabled(cb)
	}
	cb.scroll_to_highlighted = true
}

@(private = "file")
combobox_first_enabled :: proc(cb: ^Combobox_State) -> int {
	for m, i in cb.filtered {
		if !m.disabled {
			return i
		}
	}
	return -1
}

@(private = "file")
combobox_step_enabled :: proc(cb: ^Combobox_State, from, delta: int) -> int {
	n := len(cb.filtered)
	if n == 0 {
		return -1
	}
	dir := delta >= 0 ? 1 : -1
	steps := max(abs(delta), 1)
	cur := clamp(from, -1, n)
	last_valid := (from >= 0 && from < n && !cb.filtered[from].disabled) ? from : -1
	for _ in 0 ..< steps {
		nxt := cur + dir
		for nxt >= 0 && nxt < n && cb.filtered[nxt].disabled {
			nxt += dir
		}
		if nxt < 0 || nxt >= n {
			break
		}
		cur = nxt
		last_valid = cur
	}
	return last_valid
}

@(private = "file")
combobox_edge_enabled :: proc(cb: ^Combobox_State, from_end: bool) -> int {
	n := len(cb.filtered)
	if n == 0 {
		return -1
	}
	if !from_end {
		return combobox_first_enabled(cb)
	}
	for i := n - 1; i >= 0; i -= 1 {
		if !cb.filtered[i].disabled {
			return i
		}
	}
	return -1
}

// combobox_trigger builds the editable filter field and trailing toggle button.
// Pair with combobox_popup near the end of the canvas build so the virtualized
// option popup sits cleanly above underlying page controls.
combobox_trigger :: proc(
	ui: ^Ui,
	cb: ^Combobox_State,
	info: dagda.Object_Info,
	rect: dagda.Rect,
	options: []Select_Option,
	placeholder := "Filter options...",
) {
	t := ui.tokens
	cb.input_id = info.id
	cb.toggle_id = part_id(info.id, 1)
	cb.popup_id = part_id(info.id, 2)
	cb.scroll_id = part_id(info.id, 4)
	cb.trigger_rect = rect
	cb.trigger_scope, _ = innermost_open(ui)
	cb.row_height = px(t, t.row_h)
	combobox_ensure_filtered(cb, options)

	m := control_begin(ui)
	defer control_end(ui, m)
	if !room(ui, 4, 2) || ui.n_edit_targets >= len(ui.edit_targets) {
		full(ui)
		return
	}

	// Outer skin-styled field container.
	border_col := cb.open ? t.accent : t.border
	add_shape(
		ui,
		part_id(info.id, 3),
		"combobox.box",
		.Rectangle,
		rect,
		t.surface_sunken,
		border_col,
		1,
		px(t, t.radius),
		role_surface(t, t.surfaces.surface_sunken),
	)

	toggle_w := min(px(t, 28), rect.width * 0.3)
	field_rect := dagda.Rect{rect.x + 2, rect.y + 2, max(rect.width - toggle_w - 4, 0), max(rect.height - 4, 0)}

	add_element(ui, info, .Label, field_rect, keep_text(ui, combobox_query(cb)))
	ui.edit_targets[ui.n_edit_targets] = info.id
	ui.n_edit_targets += 1
	add_field_style(ui, {
		id            = info.id,
		font_size     = px(t, t.font_body),
		corner_radius = px(t, max(t.radius - 2, 0)),
		box           = dagda.Field_Box.None,
		corner_style  = t.corner_style,
	})
	if ui.n_field_colors < len(ui.field_colors) {
		ui.field_colors[ui.n_field_colors] = {id = info.id, text = sdl_color(t.text), background = sdl_color({})}
		ui.n_field_colors += 1
	} else {
		full(ui)
	}
	if len(placeholder) > 0 {
		if ui.n_placeholders < len(ui.placeholders) {
			ui.placeholders[ui.n_placeholders] = {id = info.id, text = placeholder, color = sdl_color(t.text_muted)}
			ui.n_placeholders += 1
		} else {
			full(ui)
		}
	}
	scope_add(ui, {}, info.id)
	add_a11y(ui, {id = info.id, role = .Combo_Box, name = len(placeholder) > 0 ? placeholder : info.role})

	// Trailing chevron button to toggle the option popup.
	toggle_rect := dagda.Rect{rect.x + rect.width - toggle_w - 2, rect.y + 2, toggle_w, max(rect.height - 4, 0)}
	ic: icons.Icon = cb.open ? .Chevron_Up : .Chevron_Down
	icon_button(
		ui,
		{id = cb.toggle_id, role = "combobox.toggle"},
		toggle_rect,
		ic,
		variant = .Quiet,
		tone = cb.open ? .Accent : .Muted,
		icon_size = 14,
		accessible_name = cb.open ? "Close options" : "Open options",
	)
}

// combobox_popup builds the floating virtualized option list for cb when open.
// Only rows intersecting the scroll viewport (plus 1 overscan row) are built,
// keeping 1,000+ option lists flat and fast.
combobox_popup :: proc(ui: ^Ui, cb: ^Combobox_State, info: dagda.Object_Info, options: []Select_Option) {
	if !cb.open {
		cb.popup_rect = {}
		cb.list_rect = {}
		return
	}
	t := ui.tokens
	cb.input_id = info.id
	cb.toggle_id = part_id(info.id, 1)
	cb.popup_id = part_id(info.id, 2)
	cb.scroll_id = part_id(info.id, 4)
	cb.row_height = px(t, t.row_h)
	combobox_ensure_filtered(cb, options)

	max_vis := cb.max_visible > 0 ? cb.max_visible : 7
	pad := px(t, 4)
	vis_count := min(max(len(cb.filtered), 1), max_vis)
	popup_w := max(cb.trigger_rect.width, px(t, 200))
	popup_h := f32(vis_count) * cb.row_height + 2 * pad
	popup, _ := dagda.popover_place(
		{0, 0, ui.size.width, ui.size.height},
		cb.trigger_rect,
		{popup_w, popup_h},
		.Below,
		px(t, 4),
	)
	cb.popup_rect = popup
	list_rect := dagda.Rect{popup.x + pad, popup.y + pad, max(popup.width - 2 * pad, 0), max(popup.height - 2 * pad, 0)}
	cb.list_rect = list_rect

	m := control_begin(ui)
	defer control_end(ui, m)

	popup_scope := popup_target_scope(ui, cb.trigger_scope)

	add_shape(
		ui,
		cb.popup_id,
		"combobox.popup",
		.Rectangle,
		popup,
		t.surface_raised,
		t.border,
		1,
		px(t, t.radius),
		role_surface(t, t.surfaces.surface_raised),
		scale_shadow(t, t.shadow_popover),
	)
	add_a11y(ui, {id = cb.popup_id, role = .List, name = "Combobox options", parent = info.id})
	scope_add(ui, popup_scope, cb.popup_id)

	if len(cb.filtered) == 0 {
		empty_id := part_id(info.id, 5)
		label(ui, {id = empty_id, role = "combobox.empty"}, list_rect, "No matching options", .Muted, .Center)
		scope_add(ui, popup_scope, empty_id)
		return
	}

	if cb.scroll_to_highlighted {
		cb.scroll_to_highlighted = false
		if cb.highlighted >= 0 && cb.highlighted < len(cb.filtered) {
			total_h := f32(len(cb.filtered)) * cb.row_height
			cur_off, _ := sdlhost.scroll_offset_of(cb.scroll_id)
			want := dagda.scroll_offset_for_rect(
				cur_off,
				{0, f32(cb.highlighted) * cb.row_height, max(list_rect.width, 1), cb.row_height},
				{list_rect.width, list_rect.height},
				{list_rect.width, total_h},
			)
			_ = sdlhost.scroll_prepare_offset(cb.scroll_id, want)
		}
	}

	vis := sdlhost.scroll_visible_rows(cb.scroll_id, list_rect.height, len(cb.filtered), cb.row_height, overscan = 1)
	clear(&cb.scroll_children)
	has_scrollbar := vis.total_height > list_rect.height + 0.5
	row_w := max(list_rect.width - (has_scrollbar ? px(t, 12) : 0), 0)
	check_sz := px(t, 14)
	base_inset := px(t, 8)
	text_inset := base_inset + check_sz + px(t, 6)

	for i in vis.first ..< vis.first + vis.count {
		match := cb.filtered[i]
		opt := options[match.option_index]
		r := dagda.Rect{0, f32(i) * cb.row_height, row_w, cb.row_height}
		add_element(ui, {id = opt.id, role = "combobox.option"}, .Button, r, opt.text, focus = .Child)
		if opt.disabled && ui.n_elements > 0 {
			ui.elements[ui.n_elements - 1].disabled = true
		}
		is_sel := cb.has_selected && opt.id == cb.selected
		is_hi := i == cb.highlighted
		st := button_style(t, .Quiet, is_hi)
		st.align = .Left
		st.weight = nil // menu options read as body text
		st.corner_radius = px(t, 4)
		if is_sel {
			st.inset = base_inset
			st.icon_image_id = icons.image_id(.Check)
			st.icon_size = check_sz
			st.icon_tint = is_hi ? t.selection_text : t.accent
			st.icon_hover_tint = is_hi ? t.selection_text : t.accent
		} else {
			st.inset = text_inset
		}
		if opt.disabled {
			st.text = t.text_muted
		}
		add_button_style(ui, opt.id, st)
		add_a11y(ui, {id = opt.id, role = .List_Item, name = opt.text, parent = cb.popup_id})
		scope_add(ui, popup_scope, opt.id)
		append(&cb.scroll_children, opt.id)
	}

	sc := dagda.Scroll_Container{
		id           = cb.scroll_id,
		role         = "combobox.scroll",
		viewport     = list_rect,
		content_size = {list_rect.width, vis.total_height},
		virtual_list = {
			row_count       = len(cb.filtered),
			row_height      = cb.row_height,
			row_id_of       = combobox_row_id_cb,
			row_index_of    = combobox_row_index_cb,
			row_lookup_data = cb,
		},
	}
	add_scroll_container(ui, sc, cb.scroll_children[:])
}

// combobox is a convenience wrapper emitting both combobox_trigger and
// combobox_popup.
combobox :: proc(
	ui: ^Ui,
	cb: ^Combobox_State,
	info: dagda.Object_Info,
	rect: dagda.Rect,
	options: []Select_Option,
	placeholder := "Filter options...",
) {
	combobox_trigger(ui, cb, info, rect, options, placeholder)
	combobox_popup(ui, cb, info, options)
}

// combobox_set_query updates the filter text from App.text_edit.on_commit,
// re-runs dagda.fuzzy_score against options, opens the popup, resets scroll
// to the top, and highlights the best match.
combobox_set_query :: proc(cb: ^Combobox_State, text: string, options: []Select_Option) -> bool {
	if len(text) > COMBOBOX_QUERY_MAX {
		return false
	}
	tmp: [COMBOBOX_QUERY_MAX]u8
	n := copy(tmp[:], text)
	copy(cb.query_buf[:], tmp[:n])
	cb.query_len = n
	cb.query_is_picked_label = false
	cb.filter_active = len(strings.trim_space(combobox_query(cb))) > 0
	cb.open = true
	cb.suppress_open_on_focus = false
	combobox_refilter(cb, options)
	cb.highlighted = combobox_first_enabled(cb)
	cb.scroll_to_highlighted = true
	_ = sdlhost.scroll_set_offset(cb.scroll_id, {0, 0})
	return true
}

// combobox_text_selection opens the popup when the combobox filter field gains
// focus (unless suppressed by a recent Escape or selection) and clears
// suppression on blur.
combobox_text_selection :: proc(cb: ^Combobox_State, sel: sdlhost.Text_Selection, options: []Select_Option) -> bool {
	if sel.active && sel.id == cb.input_id {
		if !cb.open && !cb.suppress_open_on_focus {
			combobox_open_popup(cb, options, highlight_last = false)
			return true
		}
		return false
	}
	cb.suppress_open_on_focus = false
	return false
}

@(private = "file")
combobox_pick_filtered :: proc(cb: ^Combobox_State, filtered_idx: int, options: []Select_Option) -> (Select_Event, bool) {
	if filtered_idx < 0 || filtered_idx >= len(cb.filtered) {
		return {}, false
	}
	match := cb.filtered[filtered_idx]
	if match.disabled || match.option_index < 0 || match.option_index >= len(options) {
		return {}, false
	}
	opt := options[match.option_index]
	cb.selected = opt.id
	cb.has_selected = true
	cb.highlighted = filtered_idx
	cb.query_len = copy_utf8_clamped(cb.query_buf[:], opt.text)
	cb.open = false
	cb.suppress_open_on_focus = true
	cb.filter_active = false
	cb.query_is_picked_label = true
	cb.filter_dirty = true
	_ = sdlhost.request_text_focus(cb.input_id)
	return {kind = .Selected, control = cb.input_id, option = opt.id, index = match.option_index}, true
}

// combobox_activate handles App.handle .Activate on the toggle button or any
// visible option row.
combobox_activate :: proc(cb: ^Combobox_State, id: dagda.Object_Id, options: []Select_Option) -> (ev: Select_Event, ok: bool) {
	if id == cb.toggle_id {
		if cb.open {
			cb.open = false
			cb.suppress_open_on_focus = true
			return {kind = .Closed, control = cb.input_id, index = -1}, true
		}
		combobox_open_popup(cb, options, highlight_last = false)
		_ = sdlhost.request_text_focus(cb.input_id)
		return {kind = .Opened, control = cb.input_id, index = cb.highlighted}, true
	}
	if fidx, found := cb.id_to_filtered[id]; found {
		return combobox_pick_filtered(cb, fidx, options)
	}
	// Fallback for direct programmatic calls before id_to_filtered is synced.
	for opt, i in options {
		if opt.id == id && !opt.disabled {
			cb.selected = opt.id
			cb.has_selected = true
			cb.query_len = copy_utf8_clamped(cb.query_buf[:], opt.text)
			cb.open = false
			cb.suppress_open_on_focus = true
			cb.filter_active = false
			cb.query_is_picked_label = true
			cb.filter_dirty = true
			return {kind = .Selected, control = cb.input_id, option = opt.id, index = i}, true
		}
	}
	return {}, false
}

// combobox_action handles the COMBOBOX_KEYMAP actions ("combobox.down",
// "combobox.up", "combobox.page_down", "combobox.page_up", "combobox.accept",
// "combobox.close") from App.on_action while the filter field has text focus.
// When the popup is closed, "combobox.accept" and "combobox.close" return
// ok = false so the caller can forward them to controls.dialog_action().
combobox_action :: proc(cb: ^Combobox_State, inv: sdlhost.Action_Invocation, options: []Select_Option) -> (ev: Select_Event, ok: bool) {
	page := max(cb.max_visible > 0 ? cb.max_visible : 7, 1)
	switch inv.name {
	case "combobox.down":
		if !cb.open {
			combobox_open_popup(cb, options, highlight_last = false)
			return {kind = .Opened, control = cb.input_id, index = cb.highlighted}, true
		}
		next := combobox_step_enabled(cb, cb.highlighted, 1)
		if next >= 0 {
			cb.highlighted = next
			cb.scroll_to_highlighted = true
			_ = sdlhost.scroll_into_view(cb.scroll_id, {0, f32(next) * cb.row_height, max(cb.list_rect.width, 1), max(cb.row_height, 1)})
			return {kind = .Highlighted, control = cb.input_id, option = cb.filtered[next].id, index = cb.filtered[next].option_index}, true
		}
	case "combobox.up":
		if !cb.open {
			combobox_open_popup(cb, options, highlight_last = true)
			return {kind = .Opened, control = cb.input_id, index = cb.highlighted}, true
		}
		next := combobox_step_enabled(cb, cb.highlighted, -1)
		if next >= 0 {
			cb.highlighted = next
			cb.scroll_to_highlighted = true
			_ = sdlhost.scroll_into_view(cb.scroll_id, {0, f32(next) * cb.row_height, max(cb.list_rect.width, 1), max(cb.row_height, 1)})
			return {kind = .Highlighted, control = cb.input_id, option = cb.filtered[next].id, index = cb.filtered[next].option_index}, true
		}
	case "combobox.page_down":
		if !cb.open {
			return {}, false
		}
		next := combobox_step_enabled(cb, cb.highlighted, page)
		if next >= 0 {
			cb.highlighted = next
			cb.scroll_to_highlighted = true
			_ = sdlhost.scroll_into_view(cb.scroll_id, {0, f32(next) * cb.row_height, max(cb.list_rect.width, 1), max(cb.row_height, 1)})
			return {kind = .Highlighted, control = cb.input_id, option = cb.filtered[next].id, index = cb.filtered[next].option_index}, true
		}
	case "combobox.page_up":
		if !cb.open {
			return {}, false
		}
		next := combobox_step_enabled(cb, cb.highlighted, -page)
		if next >= 0 {
			cb.highlighted = next
			cb.scroll_to_highlighted = true
			_ = sdlhost.scroll_into_view(cb.scroll_id, {0, f32(next) * cb.row_height, max(cb.list_rect.width, 1), max(cb.row_height, 1)})
			return {kind = .Highlighted, control = cb.input_id, option = cb.filtered[next].id, index = cb.filtered[next].option_index}, true
		}
	case "combobox.accept":
		if !cb.open {
			return {}, false
		}
		return combobox_pick_filtered(cb, cb.highlighted, options)
	case "combobox.close":
		if !cb.open {
			return {}, false
		}
		cb.open = false
		cb.suppress_open_on_focus = true
		return {kind = .Closed, control = cb.input_id, index = -1}, true
	}
	return {}, false
}

// combobox_key handles unconsumed navigation keys from App.on_key when focus
// is on the combobox toggle button or one of its option rows.
combobox_key :: proc(cb: ^Combobox_State, k: sdlhost.Key, mods: sdlhost.Key_Mods, focused: sdlhost.Focused_Button, options: []Select_Option) -> (ev: Select_Event, ok: bool) {
	_ = mods
	if !cb.open {
		if focused.focused && focused.id == cb.toggle_id && (k == .Down || k == .Up) {
			combobox_open_popup(cb, options, highlight_last = k == .Up)
			_ = sdlhost.request_text_focus(cb.input_id)
			return {kind = .Opened, control = cb.input_id, index = cb.highlighted}, true
		}
		return {}, false
	}
	if k == .Escape {
		cb.open = false
		cb.suppress_open_on_focus = true
		return {kind = .Closed, control = cb.input_id, index = -1}, true
	}
	page := max(cb.max_visible > 0 ? cb.max_visible : 7, 1)
	next := cb.highlighted
	#partial switch k {
	case .Down:     next = combobox_step_enabled(cb, cb.highlighted, 1)
	case .Up:       next = combobox_step_enabled(cb, cb.highlighted, -1)
	case .PageDown: next = combobox_step_enabled(cb, cb.highlighted, page)
	case .PageUp:   next = combobox_step_enabled(cb, cb.highlighted, -page)
	case .Home:     next = combobox_edge_enabled(cb, false)
	case .End:      next = combobox_edge_enabled(cb, true)
	case .Enter:    return combobox_pick_filtered(cb, cb.highlighted, options)
	case:           return {}, false
	}
	if next < 0 || next >= len(cb.filtered) {
		return {}, false
	}
	cb.highlighted = next
	cb.scroll_to_highlighted = true
	_ = sdlhost.scroll_into_view(cb.scroll_id, {0, f32(next) * cb.row_height, max(cb.list_rect.width, 1), max(cb.row_height, 1)})
	return {kind = .Highlighted, control = cb.input_id, option = cb.filtered[next].id, index = cb.filtered[next].option_index}, true
}

// combobox_pointer closes an open Combobox popup when a press lands outside
// both its trigger field and its popup panel.
combobox_pointer :: proc(cb: ^Combobox_State, ev: sdlhost.Pointer_Event) -> (ev_out: Select_Event, ok: bool) {
	if !cb.open || ev.phase != .Press {
		return {}, false
	}
	if rect_contains(cb.trigger_rect, ev.point) || rect_contains(cb.popup_rect, ev.point) {
		return {}, false
	}
	cb.open = false
	cb.suppress_open_on_focus = false
	return {kind = .Closed, control = cb.input_id, index = -1}, true
}
