#+test
#+build !js
package dagda

import "core:testing"

@(private = "file")
fs_frame :: proc(elements: []Resolved_Element, scopes: []Focus_Scope, tab: []Tab_Index = nil) -> Frame {
	return {elements = elements, focus_scopes = scopes, tab_order = tab}
}

// #179: the path is the element, then its scopes from the innermost out; every
// entry carries its id; an element whose ID names a scope is inside it.
@(test)
test_focus_path_innermost_first :: proc(t: ^testing.T) {
	els := [?]Resolved_Element{
		{info = {id = 1, role = "doc.title"}, actions = {.Activate}},
		{info = {id = 2, role = "tool.bold"}, actions = {.Activate}},
		{info = {id = 50, role = "dialog.panel"}, kind = .Rectangle},
	}
	toolbar_members := [?]Object_Id{2}
	window_members := [?]Object_Id{1, 20}
	dialog_members := [?]Object_Id{}
	scopes := [?]Focus_Scope{
		{id = 10, role = "window", kind = .Group, members = window_members[:]},
		{id = 20, role = "toolbar", kind = .Toolbar, members = toolbar_members[:]},
		{id = 50, role = "dialog", kind = .Modal, members = dialog_members[:]},
	}
	f := fs_frame(els[:], scopes[:])
	p, ok := focus_path_of(f, 2)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, 3)
	testing.expect_value(t, p.entries[0], Focus_Path_Entry{id = 2, role = "tool.bold"})
	testing.expect_value(t, p.entries[1], Focus_Path_Entry{id = 20, role = "toolbar", is_scope = true, kind = .Toolbar})
	testing.expect_value(t, p.entries[2], Focus_Path_Entry{id = 10, role = "window", is_scope = true, kind = .Group})
	p, ok = focus_path_of(f, 1)
	testing.expect(t, ok && p.count == 2 && p.entries[1].id == 10)
	p, ok = focus_path_of(f, 50)
	testing.expect(t, ok && p.count == 2 && p.entries[1].id == 50 && p.entries[1].kind == .Modal)
	_, ok = focus_path_of(f, 99)
	testing.expect(t, !ok)

	testing.expect(t, focus_scope_contains(f, 10, 2))
	testing.expect(t, focus_scope_contains(f, 20, 2))
	testing.expect(t, !focus_scope_contains(f, 20, 1))
	testing.expect_value(t, focus_outer_toolbar(f, 2), 1)
	testing.expect_value(t, focus_inner_toolbar(f, 1), -1)
	m, has := focus_active_modal(f)
	testing.expect(t, has && m == 50)
	s, found := focus_scope_of(f, 20)
	testing.expect(t, found && s.kind == .Toolbar)
}

// An element listed by two scopes belongs to the first.
@(test)
test_focus_first_owner_wins :: proc(t: ^testing.T) {
	els := [?]Resolved_Element{{info = {id = 1}}}
	a := [?]Object_Id{1}
	b := [?]Object_Id{1}
	scopes := [?]Focus_Scope{{id = 10, members = a[:]}, {id = 11, members = b[:]}}
	p, _ := focus_path_of(fs_frame(els[:], scopes[:]), 1)
	testing.expect(t, p.count == 2 && p.entries[1].id == 10)
}

// #179 review: depth and cycles are rejected when the table is validated,
// never truncated. 15 nested scopes are valid and the path is complete with
// the outermost (a modal) present; 16 are too deep; self and mutual
// containment are cycles.
@(test)
test_focus_scopes_validate_depth_and_cycles :: proc(t: ^testing.T) {
	build :: proc(n: int, scopes: []Focus_Scope, members: [][1]Object_Id) {
		// scope i (id 100+i) contains scope i+1; the last contains element 1.
		for i in 0 ..< n {
			members[i][0] = i + 1 < n ? Object_Id(100 + i + 1) : 1
			scopes[i] = {id = Object_Id(100 + i), kind = i == 0 ? .Modal : .Group, members = members[i][:]}
		}
	}
	scopes: [FOCUS_SCOPE_DEPTH_MAX + 1]Focus_Scope
	members: [FOCUS_SCOPE_DEPTH_MAX + 1][1]Object_Id
	build(FOCUS_SCOPE_DEPTH_MAX, scopes[:], members[:])
	testing.expect_value(t, focus_scopes_validate(scopes[:FOCUS_SCOPE_DEPTH_MAX]), Focus_Scope_Error.None)
	els := [?]Resolved_Element{{info = {id = 1}}}
	f := fs_frame(els[:], scopes[:FOCUS_SCOPE_DEPTH_MAX])
	p, ok := focus_path_of(f, 1)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, FOCUS_PATH_MAX)
	testing.expect_value(t, p.entries[p.count - 1].id, Object_Id(100)) // outermost modal kept
	testing.expect(t, focus_scope_contains(f, 100, 1))

	build(FOCUS_SCOPE_DEPTH_MAX + 1, scopes[:], members[:])
	testing.expect_value(t, focus_scopes_validate(scopes[:]), Focus_Scope_Error.Too_Deep)

	self := [?]Object_Id{10}
	cyc := [?]Focus_Scope{{id = 10, members = self[:]}}
	testing.expect_value(t, focus_scopes_validate(cyc[:]), Focus_Scope_Error.Cycle)
	ab := [?]Object_Id{11}
	ba := [?]Object_Id{10, 1}
	mutual := [?]Focus_Scope{{id = 10, members = ab[:]}, {id = 11, members = ba[:]}}
	testing.expect_value(t, focus_scopes_validate(mutual[:]), Focus_Scope_Error.Cycle)
	// A cycle not involving the first scope.
	c1 := [?]Object_Id{1}
	c2 := [?]Object_Id{13}
	c3 := [?]Object_Id{12}
	tail := [?]Focus_Scope{{id = 11, members = c1[:]}, {id = 12, members = c2[:]}, {id = 13, members = c3[:]}}
	testing.expect_value(t, focus_scopes_validate(tail[:]), Focus_Scope_Error.Cycle)
	// A second listing is ignored (first owner wins), so it cannot make a
	// cycle: 12 belongs to 11, and 13's listing of 12 does not count.
	d1 := [?]Object_Id{12}
	d3 := [?]Object_Id{12}
	owned := [?]Focus_Scope{{id = 11, members = d1[:]}, {id = 12, members = c2[:]}, {id = 13, members = d3[:]}}
	testing.expect_value(t, focus_scopes_validate(owned[:]), Focus_Scope_Error.None)
	testing.expect_value(t, focus_scopes_validate(nil), Focus_Scope_Error.None)
}

@(test)
test_tab_index_of :: proc(t: ^testing.T) {
	tab := [?]Tab_Index{{id = 3, index = 2}, {id = 4, index = -1}}
	f := fs_frame(nil, nil, tab[:])
	testing.expect_value(t, tab_index_of(f, 3), 2)
	testing.expect_value(t, tab_index_of(f, 4), -1)
	testing.expect_value(t, tab_index_of(f, 5), 0)
}
