package sdlhost

import "core:math"
import "dagda:dagda"
import sdl "vendor:sdl3"

// Submenus (issue #134). App.submenus binds a list of items to an existing
// menu item ID; that item then opens the list instead of running a command.
// Submenu items may bind their own submenus, up to MENU_MAX_DEPTH levels
// below a menu bar or context popup. Menu_Item keeps its shape, so existing
// declarations, positional literals included, are unchanged.
Submenu :: struct {
	item_id: dagda.Object_Id,
	// The submenu's items, borrowed like Menu.items. nil or empty leaves the
	// slot unbound, so a fixed-size backing array can clear an entry in place
	// (Object_Id 0 is valid). The first bound entry wins for a repeated ID.
	items:   []Menu_Item,
}

// MENU_MAX_DEPTH is the number of submenu levels that can open below a top
// popup. An item at the deepest level, or whose submenu would reopen one of
// its own ancestors, is an ordinary item.
MENU_MAX_DEPTH :: 8

MENU_SUBMENU_ARROW_COL :: f32(24) // trailing column reserved for the arrow
MENU_SUBMENU_ARROW_W :: f32(5)
MENU_SUBMENU_ARROW_H :: f32(9)
MENU_SUBMENU_OVERLAP :: f32(4)

// Menu_Level is one open submenu below the top popup: the item that opened
// it (its stable ID) and its own highlighted row.
Menu_Level :: struct {
	parent_id:       dagda.Object_Id,
	highlighted:     int,
	has_highlighted: bool,
	highlighted_id:  dagda.Object_Id,
}

// Submenu_Bound_Slot is one active (non-empty) entry from App.submenus,
// deduplicated so the first bound entry wins for any repeated item_id.
// Object_Id 0 is valid and is indexed whenever len(items) > 0.
@(private = "package")
Submenu_Bound_Slot :: struct {
	item_id: dagda.Object_Id,
	index:   int,
	items:   []Menu_Item,
}

// Submenu_Index caches active submenu bindings and all nonempty submenu child
// IDs once per frame so lookups, Menu_Walk, and menu_id_used_host scale with
// actually populated submenus rather than len(App.submenus) capacity (#266).
@(private = "package")
Submenu_Index :: struct {
	ready:     bool,
	bound:     [dynamic]Submenu_Bound_Slot,
	by_id:     map[dagda.Object_Id]int,
	child_ids: map[dagda.Object_Id]struct{},
}

@(private = "package")
menu_submenu_index_destroy :: proc(idx: ^Submenu_Index) {
	delete(idx.bound)
	delete(idx.by_id)
	delete(idx.child_ids)
	idx^ = {}
}

// menu_submenu_index_rebuild refreshes h.submenu_index from h.app.submenus in
// one linear pass, skipping unbound (empty) slots, recording every nonempty
// entry's child IDs (including shadowed duplicates) for O(1) membership checks,
// and keeping only the first bound entry per item_id. Reuses backing storage
// across frames; on allocation failure leaves ready = false so callers fall
// back to direct scanning cleanly.
@(private = "package")
menu_submenu_index_rebuild :: proc(h: ^Host) {
	idx := &h.submenu_index
	clear(&idx.bound)
	clear(&idx.by_id)
	clear(&idx.child_ids)
	idx.ready = false
	for entry, i in h.app.submenus {
		if len(entry.items) == 0 {
			continue
		}
		for item in entry.items {
			if _, cerr := map_insert(&idx.child_ids, item.info.id, struct{}{}); cerr != nil {
				clear(&idx.bound)
				clear(&idx.by_id)
				clear(&idx.child_ids)
				return
			}
		}
		if entry.item_id in idx.by_id {
			continue
		}
		slot_idx := len(idx.bound)
		if _, aerr := append(&idx.bound, Submenu_Bound_Slot{
			item_id = entry.item_id,
			index   = i,
			items   = entry.items,
		}); aerr != nil {
			clear(&idx.bound)
			clear(&idx.by_id)
			clear(&idx.child_ids)
			return
		}
		if _, merr := map_insert(&idx.by_id, entry.item_id, slot_idx); merr != nil {
			clear(&idx.bound)
			clear(&idx.by_id)
			clear(&idx.child_ids)
			return
		}
	}
	idx.ready = true
}

@(private = "package")
menu_submenu_bound_slot :: proc(h: ^Host, item_id: dagda.Object_Id) -> (slot_idx: int, slot: Submenu_Bound_Slot, ok: bool) {
	if !h.submenu_index.ready {
		return -1, {}, false
	}
	if len(h.submenu_index.bound) == 0 {
		return -1, {}, false
	}
	si, found := h.submenu_index.by_id[item_id]
	if !found || si < 0 || si >= len(h.submenu_index.bound) {
		return -1, {}, false
	}
	return si, h.submenu_index.bound[si], true
}

// menu_submenu_items returns the items bound to item_id in App.submenus.
menu_submenu_items :: proc(h: ^Host, item_id: dagda.Object_Id) -> (items: []Menu_Item, ok: bool) {
	_, items, ok = menu_submenu_binding(h, item_id)
	return
}

// menu_submenu_binding returns the index and items of the binding for
// item_id: the first entry with that ID and at least one item.
menu_submenu_binding :: proc(h: ^Host, item_id: dagda.Object_Id) -> (index: int, items: []Menu_Item, ok: bool) {
	if h.submenu_index.ready {
		if _, slot, found := menu_submenu_bound_slot(h, item_id); found {
			return slot.index, slot.items, true
		}
		return -1, nil, false
	}
	for entry, i in h.app.submenus {
		if entry.item_id == item_id && len(entry.items) > 0 {
			return i, entry.items, true
		}
	}
	return -1, nil, false
}

// menu_item_is_submenu reports whether item_id has a bound submenu. Such a
// row is never a command, wherever it appears: where it cannot open (inside
// its own chain, or at MENU_MAX_DEPTH) it is inert.
menu_item_is_submenu :: proc(h: ^Host, item_id: dagda.Object_Id) -> bool {
	_, _, ok := menu_submenu_binding(h, item_id)
	return ok
}

// menu_items_have_submenu reports whether any of items opens a submenu, which
// is when its popup reserves the arrow column.
menu_items_have_submenu :: proc(h: ^Host, items: []Menu_Item) -> bool {
	if len(h.app.submenus) == 0 {
		return false
	}
	for item in items {
		if _, ok := menu_submenu_items(h, item.info.id); ok {
			return true
		}
	}
	return false
}

// menu_chain_has reports whether id opened one of the first n open levels.
menu_chain_has :: proc(h: ^Host, n: int, id: dagda.Object_Id) -> bool {
	for k in 0 ..< min(n, MENU_MAX_DEPTH) {
		if h.menu.sub[k].parent_id == id {
			return true
		}
	}
	return false
}

// menu_item_opens reports whether the item at level opens a submenu there:
// it has bound items, the level below exists, and it is not already one of
// the items that opened the levels above it.
menu_item_opens :: proc(h: ^Host, level: int, item_id: dagda.Object_Id) -> bool {
	if level >= MENU_MAX_DEPTH || menu_chain_has(h, level, item_id) {
		return false
	}
	_, ok := menu_submenu_items(h, item_id)
	return ok
}

// menu_level_items returns the items of an open level (0 is the top popup).
menu_level_items :: proc(h: ^Host, level: int) -> []Menu_Item {
	if level == 0 {
		return menu_active_items(h)
	}
	if level < 0 || level > h.menu.depth {
		return nil
	}
	items, _ := menu_submenu_items(h, h.menu.sub[level - 1].parent_id)
	return items
}

menu_level_highlight :: proc(h: ^Host, level: int) -> (index: int, has: bool, id: dagda.Object_Id) {
	if level == 0 {
		return h.menu.highlighted, h.menu.has_highlighted, h.menu.highlighted_id
	}
	l := h.menu.sub[level - 1]
	return l.highlighted, l.has_highlighted, l.highlighted_id
}

menu_level_set_highlight :: proc(h: ^Host, level: int, items: []Menu_Item, index: int) {
	if level == 0 {
		menu_set_highlight(h, items, index)
		return
	}
	l := &h.menu.sub[level - 1]
	if index >= 0 && index < len(items) && items[index].enabled {
		l.highlighted, l.has_highlighted, l.highlighted_id = index, true, items[index].info.id
	} else {
		l.highlighted, l.has_highlighted, l.highlighted_id = -1, false, 0
	}
}

// menu_truncate closes every open level deeper than depth.
menu_truncate :: proc(h: ^Host, depth: int) {
	d := clamp(depth, 0, MENU_MAX_DEPTH)
	if d >= h.menu.depth {
		return
	}
	if h.overlay_motion.enabled {
		for lvl in d + 1 ..= h.menu.depth {
			if lvl < len(h.overlay_motion.menus) {
				overlay_fade_capture_exit(h, &h.overlay_motion.menus[lvl], menu_level_rect(h, lvl), overlay_draw_menu_level_cb, lvl)
			}
		}
	}
	h.menu.depth = d
	h.needs_redraw = true
	host_sync_driver_frame(h)
}

// menu_open_submenu highlights the item at index in level and opens its
// submenu as level+1 (closing anything deeper), optionally highlighting the
// submenu's first enabled item. It returns false, changing nothing, when that
// item is disabled or opens no submenu there.
menu_open_submenu :: proc(h: ^Host, level: int, index: int, highlight_first: bool) -> bool {
	items := menu_level_items(h, level)
	if index < 0 || index >= len(items) || !items[index].enabled || !menu_item_opens(h, level, items[index].info.id) {
		return false
	}
	sub, _ := menu_submenu_items(h, items[index].info.id)
	menu_level_set_highlight(h, level, items, index)
	h.menu.depth = level + 1
	h.menu.sub[level] = {parent_id = items[index].info.id}
	menu_level_set_highlight(h, level + 1, sub, highlight_first ? menu_first_enabled(sub) : -1)
	if level + 1 < len(h.overlay_motion.menus) {
		overlay_fade_open(h, &h.overlay_motion.menus[level + 1])
	}
	h.needs_redraw = true
	host_sync_driver_frame(h)
	return true
}

// menu_key_level is the level the arrow keys and Enter act on: the deepest
// open level, unless the pointer opened it without highlighting anything,
// in which case the level that holds its parent.
menu_key_level :: proc(h: ^Host) -> int {
	d := h.menu.depth
	if d > 0 && !h.menu.sub[d - 1].has_highlighted {
		return d - 1
	}
	return d
}

// menu_reconcile_levels keeps each open level only while its parent is still
// the highlighted, enabled item of the level above and still opens it, and
// follows each level's highlighted item by ID. Called after the top popup
// reconciled, on every rebuild.
menu_reconcile_levels :: proc(h: ^Host) {
	if h.menu.kind == .None {
		h.menu.depth = 0
		return
	}
	for level in 1 ..= h.menu.depth {
		_, has, id := menu_level_highlight(h, level - 1)
		parent := h.menu.sub[level - 1].parent_id
		if !has || id != parent || !menu_item_opens(h, level - 1, parent) {
			h.menu.depth = level - 1
			return
		}
		items := menu_level_items(h, level)
		l := &h.menu.sub[level - 1]
		if !l.has_highlighted {
			menu_level_set_highlight(h, level, nil, -1)
			continue
		}
		found := -1
		for item, i in items {
			if item.info.id == l.highlighted_id {
				found = item.enabled ? i : -1
				break
			}
		}
		menu_level_set_highlight(h, level, items, found)
	}
}

// menu_items_width is the popup width for a list of items: the widest label
// plus the check, shortcut, and arrow columns the list uses.
menu_items_width :: proc(h: ^Host, items: []Menu_Item) -> f32 {
	m := menu_metrics(h)
	w := m.popup_min_w
	gutter := menu_items_leading_gutter(h, items) ? m.check_gutter : 0
	arrow := menu_items_have_submenu(h, items) ? m.arrow_col : 0
	for item in items {
		disp := menu_display_text_temp(item.text)
		tw := font_measure_width_face(&h.font, disp, m.font_px, m.face)
		row_w := math.ceil(tw) + m.item_pad_x * 2 + gutter + arrow
		if shortcut := menu_item_shortcut_label(h, item.info.id); len(shortcut) > 0 {
			sw := font_measure_width_face(&h.font, shortcut, m.font_px, m.face)
			row_w += m.shortcut_gap + math.ceil(sw)
		}
		w = max(w, row_w)
	}
	return w
}

// menu_level_rect is an open level's popup rectangle in logical window
// coordinates. A submenu opens beside its parent row, on the right when it
// fits and otherwise on the left, kept inside the window.
menu_level_rect :: proc(h: ^Host, level: int) -> dagda.Rect {
	if level == 0 {
		return menu_popup_rect(h)
	}
	items := menu_level_items(h, level)
	if level < 0 || level > h.menu.depth || len(items) == 0 {
		return {}
	}
	parent_rect := menu_level_rect(h, level - 1)
	parent_items := menu_level_items(h, level - 1)
	row := -1
	for item, i in parent_items {
		if item.info.id == h.menu.sub[level - 1].parent_id {
			row = i
			break
		}
	}
	if parent_rect.width <= 0 || row < 0 {
		return {}
	}
	vp_w := h.viewport.width > 0 ? h.viewport.width : 960
	vp_h := h.viewport.height > 0 ? h.viewport.height : 540
	m := menu_metrics(h)
	w := min(menu_items_width(h, items), vp_w)
	ht := min(f32(len(items)) * m.item_h + m.popup_pad_y * 2, vp_h)
	x := parent_rect.x + parent_rect.width - m.overlap
	if x + w > vp_w {
		x = parent_rect.x - w + m.overlap
	}
	x = clamp(x, 0, max(vp_w - w, 0))
	y := parent_rect.y + f32(row) * m.item_h
	if level == 1 {
		y += menu_top_sep_before(h, row)
	}
	y = clamp(y, 0, max(vp_h - ht, 0))
	return {x = x, y = y, width = w, height = ht}
}

menu_level_item_rect :: proc(h: ^Host, level: int, popup: dagda.Rect, index: int) -> dagda.Rect {
	items := menu_level_items(h, level)
	if index < 0 || index >= len(items) || popup.width <= 0 || popup.height <= 0 {
		return {}
	}
	m := menu_metrics(h)
	return {
		x      = popup.x + 2,
		y      = popup.y + m.popup_pad_y + f32(index) * m.item_h + (level == 0 ? menu_top_sep_before(h, index) : 0),
		width  = max(popup.width - 4, 0),
		height = m.item_h,
	}
}

// menu_hit_levels finds the open level (deepest first, since submenus paint
// over their parents) and row under p.
menu_hit_levels :: proc(h: ^Host, p: dagda.Point) -> (level: int, in_popup: bool, index: int) {
	if !menu_is_open(&h.menu) {
		return -1, false, -1
	}
	for l := h.menu.depth; l >= 0; l -= 1 {
		popup := menu_level_rect(h, l)
		if !dagda.contains(popup, p) {
			continue
		}
		for i in 0 ..< len(menu_level_items(h, l)) {
			if dagda.contains(menu_level_item_rect(h, l, popup, i), p) {
				return l, true, i
			}
		}
		return l, true, -1
	}
	return -1, false, -1
}

// Menu_Walk visits every menu bar and context menu item, then the items of
// each submenu right after the item that opens it, in declaration order. It
// reaches exactly the items some open chain can show, however many submenus
// there are:
//
// Locally an item at level L opens its submenu when L < MENU_MAX_DEPTH and it
// is not one of the items that opened the levels above. So an item is shown
// at level L exactly when a path of distinct IDs of length L leads to it from
// a top popup; a shortest such path never repeats an ID. The walk first finds
// each binding's minimum level (level by level, like a breadth-first search)
// and then, depth first, expands each binding once, at an occurrence on that
// level, which reaches every item along shortest paths and nothing else.
// Cycles and shared submenus stay finite. An item reached again through a
// shared submenu is visited again without expanding; callers that list items
// skip repeated IDs.
//
// The per-binding levels live in Host.menu_walk_levels, sized from
// App.submenus when the walk starts; one walk runs at a time per host. If
// they cannot be sized, the walk visits nothing and sets failed, and callers
// must not publish or act on a partial result.
Menu_Walk :: struct {
	stack:      [MENU_MAX_DEPTH + 1]Menu_Walk_Frame,
	n:          int,
	root:       int,
	// When positive, only the first root_limit roots are walked (menu bar
	// menus come before context menus).
	root_limit: int,
	started:    bool,
	failed:     bool,
	levels:     []u8, // per binding: minimum level, or a MENU_WALK_* marker
}

@(private = "file") MENU_WALK_UNREACHED :: u8(0xFF)
@(private = "file") MENU_WALK_EXPANDED :: u8(0xFE)

Menu_Walk_Frame :: struct {
	items:  []Menu_Item,
	i:      int,
	parent: dagda.Object_Id,
}

Menu_Walk_Item :: struct {
	item:       Menu_Item,
	parent:     dagda.Object_Id,
	has_parent: bool,
	opens:      bool, // this visit expanded the item's submenu
}

// menu_walk_roots returns how many roots (menu bar menus, then context
// menus) a walk covers.
@(private = "file")
menu_walk_roots :: proc(h: ^Host, w: ^Menu_Walk) -> int {
	n := len(h.app.menus) + len(h.app.context_menus)
	return w.root_limit > 0 ? min(n, w.root_limit) : n
}

@(private = "file")
menu_walk_root_items :: proc(h: ^Host, root: int) -> []Menu_Item {
	nm := len(h.app.menus)
	return root < nm ? h.app.menus[root].items : h.app.context_menus[root - nm].items
}

// menu_walk_start sizes the per-binding levels and fills in each binding's
// minimum level, or reports failure. When h.submenu_index is ready, only
// actually bound submenus are sized and visited (independent of unused
// App.submenus capacity).
@(private = "file")
menu_walk_start :: proc(h: ^Host, w: ^Menu_Walk) -> bool {
	indexed := h.submenu_index.ready
	nb := indexed ? len(h.submenu_index.bound) : len(h.app.submenus)
	clear(&h.menu_walk_levels)
	if nb == 0 {
		w.levels = nil
		return true
	}
	if err := resize(&h.menu_walk_levels, nb); err != nil || len(h.menu_walk_levels) != nb {
		clear(&h.menu_walk_levels)
		return false
	}
	w.levels = h.menu_walk_levels[:]
	for &l in w.levels {
		l = MENU_WALK_UNREACHED
	}
	if indexed {
		for r in 0 ..< menu_walk_roots(h, w) {
			for item in menu_walk_root_items(h, r) {
				if b, _, ok := menu_submenu_bound_slot(h, item.info.id); ok {
					w.levels[b] = 0
				}
			}
		}
		for level in 0 ..< MENU_MAX_DEPTH - 1 {
			advanced := false
			for b in 0 ..< nb {
				if w.levels[b] != u8(level) {
					continue
				}
				for item in h.submenu_index.bound[b].items {
					if c, _, ok := menu_submenu_bound_slot(h, item.info.id); ok && w.levels[c] == MENU_WALK_UNREACHED {
						w.levels[c] = u8(level + 1)
						advanced = true
					}
				}
			}
			if !advanced {
				break
			}
		}
		return true
	}
	for r in 0 ..< menu_walk_roots(h, w) {
		for item in menu_walk_root_items(h, r) {
			if b, _, ok := menu_submenu_binding(h, item.info.id); ok {
				w.levels[b] = 0
			}
		}
	}
	// A binding at level L shows its items at level L + 1, where they can
	// open only while L + 1 < MENU_MAX_DEPTH.
	for level in 0 ..< MENU_MAX_DEPTH - 1 {
		advanced := false
		for b in 0 ..< nb {
			if w.levels[b] != u8(level) {
				continue
			}
			for item in h.app.submenus[b].items {
				if c, _, ok := menu_submenu_binding(h, item.info.id); ok && w.levels[c] == MENU_WALK_UNREACHED {
					w.levels[c] = u8(level + 1)
					advanced = true
				}
			}
		}
		if !advanced {
			break
		}
	}
	return true
}

menu_walk_next :: proc(h: ^Host, w: ^Menu_Walk) -> (out: Menu_Walk_Item, ok: bool) {
	if !w.started {
		w.started = true
		if !menu_walk_start(h, w) {
			w.failed = true
		}
	}
	if w.failed {
		return {}, false
	}
	for {
		if w.n == 0 {
			if w.root >= menu_walk_roots(h, w) {
				return {}, false
			}
			items := menu_walk_root_items(h, w.root)
			w.root += 1
			w.stack[0] = {items = items}
			w.n = 1
			continue
		}
		top := &w.stack[w.n - 1]
		if top.i >= len(top.items) {
			w.n -= 1
			continue
		}
		out.item = top.items[top.i]
		top.i += 1
		out.has_parent = w.n > 1
		out.parent = top.parent
		level := w.n - 1
		if level < MENU_MAX_DEPTH && len(w.levels) > 0 {
			if h.submenu_index.ready {
				if b, slot, has := menu_submenu_bound_slot(h, out.item.info.id); has && w.levels[b] == u8(level) {
					w.levels[b] = MENU_WALK_EXPANDED
					w.stack[w.n] = {items = slot.items, parent = out.item.info.id}
					w.n += 1
					out.opens = true
				}
			} else {
				if b, sub, has := menu_submenu_binding(h, out.item.info.id); has && w.levels[b] == u8(level) {
					w.levels[b] = MENU_WALK_EXPANDED
					w.stack[w.n] = {items = sub, parent = out.item.info.id}
					w.n += 1
					out.opens = true
				}
			}
		}
		return out, true
	}
}

// menu_draw_submenu_arrow paints a right-pointing chevron at the trailing
// edge of a row that opens a submenu.
menu_draw_submenu_arrow :: proc(h: ^Host, row: dagda.Rect, color: sdl.Color, scale_x, scale_y: f32, pad_x := MENU_ITEM_PAD_X, arrow_w := MENU_SUBMENU_ARROW_W, arrow_h := MENU_SUBMENU_ARROW_H) {
	if h == nil || h.renderer == nil {
		return
	}
	r := h.renderer
	x0 := row.x + row.width - pad_x - arrow_w
	cy := row.y + row.height * 0.5
	pts := [3][2]f32{
		{x0, cy - arrow_h * 0.5},
		{x0 + arrow_w, cy},
		{x0, cy + arrow_h * 0.5},
	}
	set_edit_color(r, color)
	thick := max(int(math.round(2 * scale_x)), 2)
	for k in 0 ..< thick {
		for seg in 0 ..< 2 {
			a, b := pts[seg], pts[seg + 1]
			_ = host_render_line(h, a[0] * scale_x + f32(k), a[1] * scale_y, b[0] * scale_x + f32(k), b[1] * scale_y)
		}
	}
}
