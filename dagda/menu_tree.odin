package dagda

// Menu_Tree_Entry records how a menu item sits in nested menus (submenus):
// submenu is set when the item opens a submenu instead of running a command,
// and has_parent when the item is inside the submenu that parent opens. A
// host fills Frame.menu_tree only for items with one of the two, so menus
// without submenus resolve exactly as before.
Menu_Tree_Entry :: struct {
	id:         Object_Id,
	parent:     Object_Id, // valid when has_parent
	has_parent: bool,
	submenu:    bool,
}

// menu_tree_of returns the nesting entry for a menu item, or ok=false for a
// top-level item that opens no submenu and for any other element.
menu_tree_of :: proc(frame: Frame, id: Object_Id) -> (entry: Menu_Tree_Entry, ok: bool) {
	return menu_tree_lookup(frame.menu_tree, id)
}

menu_tree_lookup :: proc(table: []Menu_Tree_Entry, id: Object_Id) -> (entry: Menu_Tree_Entry, ok: bool) {
	for e in table {
		if e.id == id {
			return e, true
		}
	}
	return {}, false
}

// Menu_Access_Entry records a resolved mnemonic access key for a menu bar
// title or menu item (issue #245). A host fills Frame.menu_access_keys only
// for entries with an explicit access key (from `&` in the label or
// App.menu_access_keys), so menus without mnemonics resolve unchanged.
Menu_Access_Entry :: struct {
	id:         Object_Id,
	access_key: u8, // lowercase ASCII letter or digit (0 = none)
}

menu_access_key_of :: proc(frame: Frame, id: Object_Id) -> (key: u8, ok: bool) {
	return menu_access_key_lookup(frame.menu_access_keys, id)
}

menu_access_key_lookup :: proc(table: []Menu_Access_Entry, id: Object_Id) -> (key: u8, ok: bool) {
	for e in table {
		if e.id == id && e.access_key != 0 {
			return e.access_key, true
		}
	}
	return 0, false
}
