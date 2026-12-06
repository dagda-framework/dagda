package dagda

// Focus scopes, explicit tab order and the focused path (#179).
//
// An app groups elements into focus scopes: a Group (each focusable member
// is a Tab stop), a Toolbar (one Tab stop, arrow keys move inside it) or a
// Modal (Tab stays inside it while it is declared, and focus returns to the
// opener when it closes). Scopes nest: a scope lists its members, element IDs
// and child scope IDs. Tab_Index gives an explicit tab order.
//
// The focused path is the focused element followed by the scopes that contain
// it, innermost first. Key routing (#178) walks it from the inside out. The
// procs here are pure: they read a frame and allocate nothing.

// Focus_Scope_Kind says how Tab and the arrow keys treat a scope.
Focus_Scope_Kind :: enum {
	Group,
	Toolbar,
	Modal,
}

// Focus_Axis says which arrow keys move focus inside a Toolbar.
Focus_Axis :: enum {
	Horizontal, // Left and Right
	Vertical,   // Up and Down
	Both,
}

// Focus_Scope declares one scope. id is the scope's own identity; it may
// equal an element's ID (a dialog's panel), and then that element is inside
// the scope. members lists element IDs and child scope IDs; listing an ID that
// names a declared scope makes it a child scope. An element or scope belongs
// to the first scope that lists it. members and role are borrowed.
Focus_Scope :: struct {
	id:          Object_Id,
	role:        string,
	kind:        Focus_Scope_Kind,
	members:     []Object_Id,
	initial:     Object_Id, // first focus on entering a Modal or Toolbar, when has_initial
	has_initial: bool,
	axis:        Focus_Axis, // Toolbar only
}

// Tab_Index gives an element an explicit tab order. index > 0 comes first,
// ascending, ties in declaration order; 0 (unlisted elements) follows in
// declaration order; index < 0 takes the element out of Tab order (it can
// still take focus from a click, toolbar arrows, a modal's initial focus or a
// restore).
Tab_Index :: struct {
	id:    Object_Id,
	index: int,
}

// The most scopes one element can be nested in. A deeper declared table is
// rejected when the frame is built (Focus_Scope_Error.Too_Deep), so a path
// always fits in Focus_Path with its element.
FOCUS_SCOPE_DEPTH_MAX :: 15
FOCUS_PATH_MAX :: FOCUS_SCOPE_DEPTH_MAX + 1

Focus_Scope_Error :: enum {
	None,
	Cycle,    // a scope contains itself through its members
	Too_Deep, // a chain of more than FOCUS_SCOPE_DEPTH_MAX nested scopes
}

// Focus_Path_Entry is one step of a focused path: the element itself
// (is_scope false) or a scope containing it. Every entry has its id.
Focus_Path_Entry :: struct {
	id:       Object_Id,
	role:     string,
	is_scope: bool,
	kind:     Focus_Scope_Kind, // when is_scope
}

// Focus_Path is innermost first: entries[0] is the element, entries[1] its
// innermost scope, entries[count-1] the outermost. The window is implicit.
// A value type with no allocation: copy it freely.
Focus_Path :: struct {
	entries: [FOCUS_PATH_MAX]Focus_Path_Entry,
	count:   int,
}

// focus_scopes_validate checks a declared scope table: no scope may contain
// itself and no chain may nest more than FOCUS_SCOPE_DEPTH_MAX scopes. The
// host runs it on every rebuild and resolves no scopes for an invalid table.
focus_scopes_validate :: proc(scopes: []Focus_Scope) -> Focus_Scope_Error {
	for _, i in scopes {
		// Walk the owner chain from scope i. More steps than scopes means a
		// cycle somewhere on it.
		depth := 1
		cur := i
		for steps := 0; ; steps += 1 {
			parent := scope_owner(scopes, scopes[cur].id)
			if parent < 0 {
				break
			}
			// A scope listing itself, or an ancestor listing scope i.
			if parent == cur || parent == i || steps > len(scopes) {
				return .Cycle
			}
			depth += 1
			cur = parent
		}
		if depth > FOCUS_SCOPE_DEPTH_MAX {
			return .Too_Deep
		}
	}
	return .None
}

// scope_owner is the index of the first scope listing id as a member, or -1.
@(private = "file")
scope_owner :: proc(scopes: []Focus_Scope, id: Object_Id) -> int {
	for s, i in scopes {
		for m in s.members {
			if m == id {
				return i
			}
		}
	}
	return -1
}

@(private = "file")
scope_index :: proc(scopes: []Focus_Scope, id: Object_Id) -> int {
	for s, i in scopes {
		if s.id == id {
			return i
		}
	}
	return -1
}

// focus_scope_of returns the declared scope scope_id in frame.
focus_scope_of :: proc(frame: Frame, scope_id: Object_Id) -> (scope: Focus_Scope, ok: bool) {
	if i := scope_index(frame.focus_scopes, scope_id); i >= 0 {
		return frame.focus_scopes[i], true
	}
	return {}, false
}

// focus_innermost_scope is the index in frame.focus_scopes of the innermost
// scope containing element id, or -1. An element whose ID names a scope is
// inside that scope.
focus_innermost_scope :: proc(frame: Frame, id: Object_Id) -> int {
	if i := scope_index(frame.focus_scopes, id); i >= 0 {
		return i
	}
	return scope_owner(frame.focus_scopes, id)
}

// focus_parent_scope is the index of the scope containing scope index i, or -1.
focus_parent_scope :: proc(frame: Frame, i: int) -> int {
	if i < 0 || i >= len(frame.focus_scopes) {
		return -1
	}
	return scope_owner(frame.focus_scopes, frame.focus_scopes[i].id)
}

// focus_path_of is the path element id would have if focused. ok is false
// when id is not an element of frame. The host only resolves validated scope
// tables, so the path is complete; the walk is bounded regardless.
focus_path_of :: proc(frame: Frame, id: Object_Id) -> (path: Focus_Path, ok: bool) {
	el, found := find(frame, id)
	if !found {
		return {}, false
	}
	path.entries[0] = {id = id, role = el.info.role}
	path.count = 1
	si := focus_innermost_scope(frame, id)
	for si >= 0 && path.count < FOCUS_PATH_MAX {
		s := frame.focus_scopes[si]
		path.entries[path.count] = {id = s.id, role = s.role, is_scope = true, kind = s.kind}
		path.count += 1
		si = focus_parent_scope(frame, si)
	}
	return path, true
}

// focus_scope_contains reports whether element id is inside scope scope_id
// at any depth. It walks the whole owner chain, independent of Focus_Path.
focus_scope_contains :: proc(frame: Frame, scope_id: Object_Id, id: Object_Id) -> bool {
	si := focus_innermost_scope(frame, id)
	for steps := 0; si >= 0 && steps <= len(frame.focus_scopes); steps += 1 {
		if frame.focus_scopes[si].id == scope_id {
			return true
		}
		si = focus_parent_scope(frame, si)
	}
	return false
}

// focus_active_modal is the open modal that traps focus: the last declared
// Modal scope. ok is false when none is declared.
focus_active_modal :: proc(frame: Frame) -> (scope_id: Object_Id, ok: bool) {
	#reverse for s in frame.focus_scopes {
		if s.kind == .Modal {
			return s.id, true
		}
	}
	return 0, false
}

// A Modal scope is a boundary for toolbars: a toolbar outside a modal never
// collapses or steers the modal's elements, while toolbars inside the modal
// work as usual. The toolbar procs below walk outward from an element and
// stop at the first Modal scope.

// focus_outer_toolbar is the outermost Toolbar scope containing element id
// without crossing a Modal boundary (the one that is a single Tab stop), or -1.
focus_outer_toolbar :: proc(frame: Frame, id: Object_Id) -> int {
	found := -1
	si := focus_innermost_scope(frame, id)
	for steps := 0; si >= 0 && steps <= len(frame.focus_scopes); steps += 1 {
		switch frame.focus_scopes[si].kind {
		case .Modal:   return found
		case .Toolbar: found = si
		case .Group:
		}
		si = focus_parent_scope(frame, si)
	}
	return found
}

// focus_inner_toolbar is the innermost Toolbar scope containing element id
// without crossing a Modal boundary, whose arrow keys apply, or -1.
focus_inner_toolbar :: proc(frame: Frame, id: Object_Id) -> int {
	si := focus_innermost_scope(frame, id)
	for steps := 0; si >= 0 && steps <= len(frame.focus_scopes); steps += 1 {
		switch frame.focus_scopes[si].kind {
		case .Modal:   return -1
		case .Toolbar: return si
		case .Group:
		}
		si = focus_parent_scope(frame, si)
	}
	return -1
}

// focus_toolbar_member reports whether element id belongs to toolbar scope
// index ti for toolbar purposes: inside it without crossing a Modal boundary.
focus_toolbar_member :: proc(frame: Frame, ti: int, id: Object_Id) -> bool {
	if ti < 0 || ti >= len(frame.focus_scopes) {
		return false
	}
	si := focus_innermost_scope(frame, id)
	for steps := 0; si >= 0 && steps <= len(frame.focus_scopes); steps += 1 {
		if si == ti {
			return true
		}
		if frame.focus_scopes[si].kind == .Modal {
			return false
		}
		si = focus_parent_scope(frame, si)
	}
	return false
}

// tab_index_of is id's explicit tab index in frame, or 0.
tab_index_of :: proc(frame: Frame, id: Object_Id) -> int {
	for t in frame.tab_order {
		if t.id == id {
			return t.index
		}
	}
	return 0
}
