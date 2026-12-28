#+test
package sdlhost

import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:strings"
import "core:sync"
import "core:testing"
import "dagda:dagda"
import "dagda:dagda/driver"
import sdl "vendor:sdl3"

// Issue #134: submenus, three levels deep, with checks, shortcuts, enabled
// state, focus and IME, driver inspect, and rebuild reconciliation.

@(private = "file") SM_FIELD :: dagda.Object_Id(1)
@(private = "file") SM_NEW :: dagda.Object_Id(100)
@(private = "file") SM_LAYOUT :: dagda.Object_Id(200)
@(private = "file") SM_ARRANGE :: dagda.Object_Id(201)
@(private = "file") SM_TRANSITIONS :: dagda.Object_Id(202) // disabled parent
@(private = "file") SM_DELETE :: dagda.Object_Id(203)
@(private = "file") SM_TITLE :: dagda.Object_Id(300)
@(private = "file") SM_CONTENT :: dagda.Object_Id(301)
@(private = "file") SM_SECTION :: dagda.Object_Id(302)
@(private = "file") SM_FRONT :: dagda.Object_Id(400)
@(private = "file") SM_BACK :: dagda.Object_Id(401)
@(private = "file") SM_ALIGN :: dagda.Object_Id(402)
@(private = "file") SM_LEFT :: dagda.Object_Id(500)
@(private = "file") SM_CENTER :: dagda.Object_Id(501)
@(private = "file") SM_FADE :: dagda.Object_Id(600)

@(private = "file")
SM_App :: struct {
	text:        string,
	elements:    [1]dagda.Canvas_Element,
	editable:    [1]dagda.Object_Id,
	file:        [1]Menu_Item,
	slide:       [4]Menu_Item,
	layout:      [3]Menu_Item,
	arrange:     [3]Menu_Item,
	align:       [2]Menu_Item,
	transitions: [1]Menu_Item,
	menus:       [2]Menu,
	submenus:    [4]Submenu,
	checks:      [3]dagda.Menu_Check,
	shortcuts:   [2]Menu_Shortcut,
	activations: [dynamic]dagda.Object_Id,
}

@(private = "file")
sm_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^SM_App)(user_data)
	a.elements[0] = {info = {id = SM_FIELD, role = "doc"}, kind = .Label, text = a.text, bounds = {x = 20, y = 200, width = 400, height = 50}}
	return {size = {width = 640, height = 400}, elements = a.elements[:]}
}

@(private = "file")
sm_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	append(&(^SM_App)(user_data).activations, id)
	return true
}

@(private = "file")
sm_commit :: proc(user_data: rawptr, id: dagda.Object_Id, text: string) -> bool {
	return true
}

@(private = "file")
sm_setup :: proc(t: ^testing.T, h: ^Host, a: ^SM_App, renderer: ^sdl.Renderer = nil, viewport := dagda.Size{640, 400}) -> (ok: bool) {
	a.text = "abcd"
	a.editable = {SM_FIELD}
	// Positional declarations, as written before submenus existed.
	a.file = {{{id = SM_NEW, role = "file.new"}, "New", true}}
	a.slide = {
		{{id = SM_LAYOUT, role = "slide.layout"}, "Layout", true},
		{{id = SM_ARRANGE, role = "slide.arrange"}, "Arrange", true},
		{{id = SM_TRANSITIONS, role = "slide.transitions"}, "Transitions", false},
		{{id = SM_DELETE, role = "slide.delete"}, "Delete Slide", true},
	}
	a.layout = {
		{{id = SM_TITLE, role = "layout.title"}, "Title Slide", true},
		{{id = SM_CONTENT, role = "layout.content"}, "Title and Content", true},
		{{id = SM_SECTION, role = "layout.section"}, "Section Header", true},
	}
	a.arrange = {
		{{id = SM_FRONT, role = "arrange.front"}, "Bring to Front", true},
		{{id = SM_BACK, role = "arrange.back"}, "Send to Back", false},
		{{id = SM_ALIGN, role = "arrange.align"}, "Align", true},
	}
	a.align = {
		{{id = SM_LEFT, role = "align.left"}, "Left", true},
		{{id = SM_CENTER, role = "align.center"}, "Center", true},
	}
	a.transitions = {{{id = SM_FADE, role = "transitions.fade"}, "Fade", true}}
	a.menus = {{"File", a.file[:]}, {"Slide", a.slide[:]}}
	a.submenus = {
		{SM_LAYOUT, a.layout[:]},
		{SM_ARRANGE, a.arrange[:]},
		{SM_ALIGN, a.align[:]},
		{SM_TRANSITIONS, a.transitions[:]},
	}
	a.checks = {{id = SM_TITLE, checked = true}, {id = SM_CONTENT, checked = false}, {id = SM_SECTION, checked = false}}
	a.shortcuts = {{item_id = SM_CENTER, shortcut = .Bold}, {item_id = SM_LAYOUT, shortcut = .Italic}}
	h.app = App{
		title                 = "Submenus",
		width                 = i32(viewport.width),
		height                = i32(viewport.height),
		user_data             = a,
		canvas                = sm_canvas,
		handle                = sm_handle,
		text_edit             = {enabled = true, on_commit = sm_commit},
		editable_text_targets = a.editable[:],
		menus                 = a.menus[:],
		submenus              = a.submenus[:],
		menu_checks           = a.checks[:],
		menu_shortcuts        = a.shortcuts[:],
	}
	h.viewport = viewport
	h.renderer = renderer
	h.menu.highlighted = -1
	if !testing.expect(t, font_init(&h.font)) {
		h^ = {}
		return false
	}
	if !testing.expect(t, host_rebuild_frame(h)) {
		h^ = {}
		return false
	}
	return true
}

@(private = "file")
sm_destroy :: proc(h: ^Host, a: ^SM_App) {
	font_destroy_textures(&h.font)
	font_destroy(&h.font)
	text_edit_destroy(&h.text_edit)
	dagda.frame_destroy(&h.driver_frame)
	delete(h.driver_menu_checks)
	delete(h.driver_menu_tree)
	delete(h.menu_walk_levels)
	menu_submenu_index_destroy(&h.submenu_index)
	dagda.frame_destroy(&h.frame)
	delete(a.activations)
}

@(private = "file")
sm_key :: proc(t: ^testing.T, h: ^Host, key: sdl.Keycode, mod: sdl.Keymod = {}) {
	ev: sdl.Event
	ev.type = .KEY_DOWN
	ev.key.key = key
	ev.key.mod = mod
	ev.key.down = true
	needs_rebuild, has_pending, pending := host_dispatch_key_event(h, &ev)
	if has_pending {
		dagda.edit_destroy(&h.text_edit.session, &pending)
	}
	if needs_rebuild {
		testing.expect(t, host_rebuild_frame(h))
	}
}

@(private = "file")
sm_mouse :: proc(t: ^testing.T, h: ^Host, type: sdl.EventType, p: dagda.Point) {
	ev: sdl.Event
	ev.type = type
	if type == .MOUSE_MOTION {
		ev.motion.x, ev.motion.y = p.x, p.y
	} else {
		ev.button.x, ev.button.y = p.x, p.y
		ev.button.button = sdl.BUTTON_LEFT
		ev.button.down = type == .MOUSE_BUTTON_DOWN
	}
	_, needs_rebuild := menu_handle_mouse_event(h, &ev)
	if needs_rebuild {
		testing.expect(t, host_rebuild_frame(h))
	}
}

// sm_row_center is the middle of an open item's row, from the driver frame.
@(private = "file")
sm_row_center :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id) -> dagda.Point {
	el, found := dagda.find(host_driver_frame(h)^, id)
	testing.expectf(t, found && el.bounds.width > 0, "item %v is not open", id)
	return {el.bounds.x + el.bounds.width * 0.5, el.bounds.y + el.bounds.height * 0.5}
}

@(private = "file")
sm_inspect :: proc(t: ^testing.T, h: ^Host, id: dagda.Object_Id) -> string {
	reply, _ := driver.dispatch(host_driver_frame(h)^, nil, nil, `{"op":"inspect"}`)
	defer delete(reply)
	needle := fmt.tprintf(`{{"id":%d,`, u64(id))
	start := strings.index(reply, needle)
	if !testing.expectf(t, start >= 0, "id %v not in inspect", id) {
		return ""
	}
	end := strings.index(reply[start:], `]}`) // through "actions":[...]
	return strings.clone(reply[start:start + end + 2], context.temp_allocator)
}

@(private = "file")
sm_open :: proc(h: ^Host, id: dagda.Object_Id) -> bool {
	el, found := dagda.find(host_driver_frame(h)^, id)
	return found && el.bounds.width > 0
}

@(test)
test_submenu_keyboard_chain_three_levels :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	// Slide opens on Layout; Right opens Layout on its first item.
	menu_open_bar(&h, 1, true)
	testing.expect_value(t, h.menu.highlighted_id, SM_LAYOUT)
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 1)
	testing.expect_value(t, h.menu.sub[0].highlighted_id, SM_TITLE)
	testing.expect(t, sm_open(&h, SM_SECTION))
	// Down moves inside the submenu; Enter runs the command and closes all.
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RETURN)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.depth, 0)
	testing.expect_value(t, len(a.activations), 1)
	testing.expect_value(t, a.activations[0], SM_CONTENT)
	testing.expect(t, !sm_open(&h, SM_CONTENT), "closed items have zero bounds")

	// Three levels: Slide > Arrange > Align > Center. The disabled Send to
	// Back and the disabled Transitions parent are skipped.
	menu_open_bar(&h, 1, true)
	sm_key(t, &h, sdl.K_DOWN) // Arrange
	sm_key(t, &h, sdl.K_DOWN) // skips Transitions: Delete Slide
	testing.expect_value(t, h.menu.highlighted_id, SM_DELETE)
	sm_key(t, &h, sdl.K_UP) // Arrange
	sm_key(t, &h, sdl.K_RETURN) // Enter opens a submenu like Right
	testing.expect_value(t, h.menu.depth, 1)
	testing.expect_value(t, h.menu.sub[0].highlighted_id, SM_FRONT)
	sm_key(t, &h, sdl.K_DOWN) // skips Send to Back: Align
	testing.expect_value(t, h.menu.sub[0].highlighted_id, SM_ALIGN)
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 2)
	testing.expect_value(t, h.menu.sub[1].highlighted_id, SM_LEFT)
	testing.expect(t, sm_open(&h, SM_CENTER) && sm_open(&h, SM_FRONT) && sm_open(&h, SM_DELETE))
	// Left closes only the deepest level and keeps Align highlighted.
	sm_key(t, &h, sdl.K_LEFT)
	testing.expect_value(t, h.menu.depth, 1)
	testing.expect_value(t, h.menu.sub[0].highlighted_id, SM_ALIGN)
	testing.expect(t, !sm_open(&h, SM_CENTER))
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN)
	// Escape closes the whole chain.
	sm_key(t, &h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.depth, 0)
	testing.expect_value(t, len(a.activations), 1)

	// Right on a command inside a submenu moves to the next top-level menu.
	menu_open_bar(&h, 1, true)
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect(t, h.menu.kind == .Menu_Bar && h.menu.menu_index == 0 && h.menu.depth == 0)
	_ = menu_close(&h)

	// A disabled parent never opens.
	menu_open_bar(&h, 1, true)
	h.menu.highlighted = 2
	h.menu.highlighted_id = SM_TRANSITIONS
	testing.expect(t, !menu_open_submenu(&h, 0, 2, true))
	testing.expect_value(t, h.menu.depth, 0)
	_ = menu_close(&h)
}

@(test)
test_submenu_pointer_hover_click_and_activation :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	menu_open_bar(&h, 1, false)
	// Hovering a parent opens its submenu at once, without a highlight in it.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ARRANGE))
	testing.expect_value(t, h.menu.depth, 1)
	testing.expect(t, !h.menu.sub[0].has_highlighted)
	testing.expect_value(t, menu_key_level(&h), 0)
	// Into the submenu and onto Align: a second level.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_FRONT))
	testing.expect_value(t, h.menu.sub[0].highlighted_id, SM_FRONT)
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ALIGN))
	testing.expect_value(t, h.menu.depth, 2)
	// Over a disabled row the chain stays open.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_BACK))
	testing.expect_value(t, h.menu.depth, 2)
	// Clicking a parent row opens (keeps) its submenu and runs nothing.
	center := sm_row_center(t, &h, SM_ALIGN)
	sm_mouse(t, &h, .MOUSE_BUTTON_DOWN, center)
	sm_mouse(t, &h, .MOUSE_BUTTON_UP, center)
	testing.expect_value(t, h.menu.depth, 2)
	testing.expect_value(t, len(a.activations), 0)
	// Hovering a command at the top level closes the chain below it.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_DELETE))
	testing.expect_value(t, h.menu.depth, 0)
	testing.expect_value(t, h.menu.highlighted_id, SM_DELETE)
	// Back in, three levels down, click Center: one local activation, all closed.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ARRANGE))
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ALIGN))
	p := sm_row_center(t, &h, SM_CENTER)
	sm_mouse(t, &h, .MOUSE_MOTION, p)
	testing.expect_value(t, h.menu.sub[1].highlighted_id, SM_CENTER)
	sm_mouse(t, &h, .MOUSE_BUTTON_DOWN, p)
	sm_mouse(t, &h, .MOUSE_BUTTON_UP, p)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, len(a.activations), 1)
	if len(a.activations) == 1 {
		testing.expect_value(t, a.activations[0], SM_CENTER)
	}
	// Hovering the disabled Transitions parent opens nothing.
	menu_open_bar(&h, 1, false)
	trans, _ := dagda.find(host_driver_frame(&h)^, SM_TRANSITIONS)
	sm_mouse(t, &h, .MOUSE_MOTION, {trans.bounds.x + 20, trans.bounds.y + 10})
	testing.expect_value(t, h.menu.depth, 0)
	testing.expect(t, !sm_open(&h, SM_FADE))
	// A click outside every popup closes the chain.
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_LAYOUT))
	testing.expect_value(t, h.menu.depth, 1)
	sm_mouse(t, &h, .MOUSE_BUTTON_DOWN, {600, 380})
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.depth, 0)
}

@(test)
test_submenu_inspect_shape_and_driver_invoke :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	// Top-level command: the old shape, no nesting keys.
	testing.expect_value(t, sm_inspect(t, &h, SM_NEW), `{"id":100,"role":"file.new","kind":"button","text":"New","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"actions":["activate"]}`)
	// A parent: "submenu":true and no action, even when a shortcut names it.
	testing.expect_value(t, sm_inspect(t, &h, SM_LAYOUT), `{"id":200,"role":"slide.layout","kind":"button","text":"Layout","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"submenu":true,"actions":[]}`)
	// Nested, checked, three levels deep, and a disabled parent's child.
	testing.expect_value(t, sm_inspect(t, &h, SM_TITLE), `{"id":300,"role":"layout.title","kind":"button","text":"Title Slide","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"checked":true,"menu_parent":200,"actions":["activate"]}`)
	align := sm_inspect(t, &h, SM_ALIGN)
	testing.expect(t, strings.contains(align, `"submenu":true,"menu_parent":201`), align)
	testing.expect(t, strings.contains(sm_inspect(t, &h, SM_CENTER), `"menu_parent":402`))
	testing.expect(t, strings.contains(sm_inspect(t, &h, SM_TRANSITIONS), `"kind":"label"`))
	testing.expect(t, strings.contains(sm_inspect(t, &h, SM_FADE), `"menu_parent":202`))

	// Each item once, nested items right after their parent.
	df := host_driver_frame(&h)
	order: [dynamic]dagda.Object_Id
	defer delete(order)
	for el in df.elements {
		if el.info.id >= 100 && el.info.id < 1000 {
			append(&order, el.info.id)
		}
	}
	want := []dagda.Object_Id{SM_NEW, SM_LAYOUT, SM_TITLE, SM_CONTENT, SM_SECTION, SM_ARRANGE, SM_FRONT, SM_BACK, SM_ALIGN, SM_LEFT, SM_CENTER, SM_TRANSITIONS, SM_FADE, SM_DELETE}
	testing.expect_value(t, len(order), len(want))
	for id, i in want {
		if i < len(order) {
			testing.expect_value(t, order[i], id)
		}
	}

	// A driver activates a nested command directly, open or not, and cannot
	// activate a parent.
	invoke_parent, _ := driver.dispatch(df^, sm_handle, &a, `{"op":"invoke","id":200,"action":"activate"}`)
	defer delete(invoke_parent)
	testing.expect(t, strings.contains(invoke_parent, `"ok":false`), invoke_parent)
	invoke_center, _ := driver.dispatch(df^, sm_handle, &a, `{"op":"invoke","id":501,"action":"activate"}`)
	defer delete(invoke_center)
	testing.expect(t, strings.contains(invoke_center, `"ok":true`), invoke_center)
	testing.expect_value(t, len(a.activations), 1)

	// Open levels carry bounds; the submenu sits right of its parent row.
	menu_open_bar(&h, 1, true)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	arrange, _ := dagda.find(host_driver_frame(&h)^, SM_ARRANGE)
	front, _ := dagda.find(host_driver_frame(&h)^, SM_FRONT)
	left, _ := dagda.find(host_driver_frame(&h)^, SM_LEFT)
	testing.expect(t, front.bounds.x > arrange.bounds.x + arrange.bounds.width - 10, "level 1 opens right of its parent")
	testing.expect_value(t, front.bounds.y, arrange.bounds.y)
	testing.expect(t, left.bounds.x > front.bounds.x, "level 2 opens right of level 1")
	testing.expect(t, !sm_open(&h, SM_TITLE), "a closed sibling submenu stays closed")
}

@(test)
test_submenu_rebuild_reconciles_by_id :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	menu_open_bar(&h, 1, true)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN) // Center
	testing.expect_value(t, h.menu.depth, 2)

	// Reordering the parents and the rows keeps the chain and highlights by ID.
	a.slide[0], a.slide[1] = a.slide[1], a.slide[0]
	a.align[0], a.align[1] = a.align[1], a.align[0]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.depth, 2)
	testing.expect_value(t, h.menu.highlighted, 0)
	testing.expect_value(t, h.menu.sub[1].highlighted_id, SM_CENTER)
	testing.expect_value(t, h.menu.sub[1].highlighted, 0)
	testing.expect(t, sm_open(&h, SM_CENTER))
	sm_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, a.activations[len(a.activations) - 1], SM_CENTER)

	// Disabling a parent closes the levels from it down.
	menu_open_bar(&h, 1, true) // Arrange is now first
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 2)
	a.arrange[2].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.depth, 1)
	testing.expect(t, !h.menu.sub[0].has_highlighted)
	testing.expect(t, !sm_open(&h, SM_LEFT))
	a.arrange[2].enabled = true

	// Unbinding a submenu entry closes it, and its item becomes a command.
	a.submenus[1].items = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.depth, 0)
	testing.expect(t, strings.contains(sm_inspect(t, &h, SM_ARRANGE), `"actions":["activate"]`))
	testing.expect(t, !strings.contains(sm_inspect(t, &h, SM_ARRANGE), `"submenu"`))
	_, front_listed := dagda.find(host_driver_frame(&h)^, SM_FRONT)
	testing.expect(t, !front_listed, "items of an unreachable submenu are not listed")
	a.submenus[1].items = a.arrange[:]

	// Removing the parent's row closes the chain; hiding the bar closes all.
	testing.expect(t, host_rebuild_frame(&h))
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect_value(t, h.menu.depth, 1)
	h.app.menus[1].items = a.slide[1:]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, h.menu.depth, 0)
	h.app.menus[1].items = a.slide[:]
	testing.expect(t, host_rebuild_frame(&h))
	sm_key(t, &h, sdl.K_UP)
	sm_key(t, &h, sdl.K_UP)
	sm_key(t, &h, sdl.K_UP)
	sm_key(t, &h, sdl.K_RIGHT)
	hidden := true
	h.app.menus_hidden = &hidden
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect_value(t, h.menu.depth, 0)
}

@(test)
test_submenu_cycles_sharing_and_depth_limit :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	// Align's submenu holds Arrange, whose submenu holds Align: a cycle.
	cyc := [1]Menu_Item{{{id = SM_ARRANGE, role = "slide.arrange"}, "Arrange", true}}
	a.submenus[2].items = cyc[:]
	testing.expect(t, host_rebuild_frame(&h))
	count := 0
	for el in host_driver_frame(&h).elements {
		if el.info.id == SM_ARRANGE { count += 1 }
	}
	testing.expect_value(t, count, 1)
	menu_open_bar(&h, 1, true)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RIGHT) // Align: opens [Arrange]
	testing.expect_value(t, h.menu.depth, 2)
	testing.expect_value(t, h.menu.sub[1].highlighted_id, SM_ARRANGE)
	// Arrange already opened a level above, so it does not open again here.
	testing.expect(t, !menu_item_opens(&h, 2, SM_ARRANGE))
	testing.expect(t, !menu_open_submenu(&h, 2, 0, true))
	testing.expect_value(t, h.menu.depth, 2)
	// So Right treats it as a command: on to the next top-level menu.
	sm_key(t, &h, sdl.K_RIGHT)
	testing.expect(t, h.menu.menu_index == 0 && h.menu.depth == 0)
	_ = menu_close(&h)

	// A chain deeper than MENU_MAX_DEPTH: the item at the last level is an
	// ordinary command.
	DEEP :: MENU_MAX_DEPTH + 2
	deep_items: [DEEP][1]Menu_Item
	deep_subs: [DEEP]Submenu
	for i in 0 ..< DEEP {
		deep_items[i] = {{{id = dagda.Object_Id(1000 + i), role = "deep"}, "Deeper", true}}
		parent := i == 0 ? SM_NEW : dagda.Object_Id(1000 + i - 1)
		deep_subs[i] = {parent, deep_items[i][:]}
	}
	h.app.submenus = deep_subs[:]
	testing.expect(t, host_rebuild_frame(&h))
	menu_open_bar(&h, 0, true)
	for _ in 0 ..< MENU_MAX_DEPTH {
		sm_key(t, &h, sdl.K_RIGHT)
	}
	testing.expect_value(t, h.menu.depth, MENU_MAX_DEPTH)
	last := dagda.Object_Id(1000 + MENU_MAX_DEPTH - 1)
	testing.expect_value(t, h.menu.sub[MENU_MAX_DEPTH - 1].highlighted_id, last)
	testing.expect(t, !menu_item_opens(&h, MENU_MAX_DEPTH, last), "no level past the limit")
	testing.expect(t, sm_open(&h, last))
	// Its submenu cannot open there, and a submenu row is never a command:
	// inert locally, no action for a driver.
	testing.expect(t, strings.contains(sm_inspect(t, &h, last), `"submenu":true,"menu_parent":1006,"actions":[]`), sm_inspect(t, &h, last))
	_, beyond := dagda.find(host_driver_frame(&h)^, last + 1)
	testing.expect(t, !beyond, "items past the depth limit are not reachable")
	before := len(a.activations)
	sm_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, len(a.activations), before)
	testing.expect_value(t, h.menu.depth, MENU_MAX_DEPTH)
	_ = menu_close(&h)
}

// sm_listed returns whether id is in the driver frame and whether a driver
// can activate it.
@(private = "file")
sm_listed :: proc(h: ^Host, id: dagda.Object_Id) -> (listed: bool, activatable: bool) {
	el, found := dagda.find(host_driver_frame(h)^, id)
	return found, found && .Activate in el.actions
}

// Review of 48a9028: the walker stopped expanding after 256 submenus while a
// person could still open the 257th. 300 independent one-level parents in
// one menu: every parent and leaf is exported, no parent is a command, and
// the last opens and activates locally.
@(test)
test_submenu_wide_discovery_matches_local :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	WIDE :: 300
	roots := make([]Menu_Item, WIDE)
	defer delete(roots)
	leaves := make([]Menu_Item, WIDE)
	defer delete(leaves)
	bindings := make([]Submenu, WIDE)
	defer delete(bindings)
	for i in 0 ..< WIDE {
		roots[i] = {{id = dagda.Object_Id(10_000 + i), role = "wide.parent"}, "Parent", true}
		leaves[i] = {{id = dagda.Object_Id(20_000 + i), role = "wide.leaf"}, "Leaf", true}
		bindings[i] = {roots[i].info.id, leaves[i:i + 1]}
	}
	menus := [1]Menu{{"Wide", roots}}
	h.app.menus = menus[:]
	h.app.submenus = bindings
	h.app.menu_shortcuts = nil
	testing.expect(t, host_rebuild_frame(&h))

	// The walker itself, as in the review's reproduction.
	w: Menu_Walk
	opened, leaf_seen := 0, 0
	for v in menu_walk_next(&h, &w) {
		if v.opens { opened += 1 }
		if v.has_parent { leaf_seen += 1 }
	}
	testing.expect(t, !w.failed)
	testing.expect_value(t, opened, WIDE)
	testing.expect_value(t, leaf_seen, WIDE)

	for i in 0 ..< WIDE {
		parent, leaf := roots[i].info.id, leaves[i].info.id
		testing.expect(t, menu_item_opens(&h, 0, parent))
		p_listed, p_act := sm_listed(&h, parent)
		l_listed, l_act := sm_listed(&h, leaf)
		if !p_listed || p_act || !l_listed || !l_act {
			testing.expectf(t, false, "parent %v listed=%v activatable=%v, leaf listed=%v activatable=%v", parent, p_listed, p_act, l_listed, l_act)
			break
		}
	}
	last := dagda.Object_Id(10_000 + WIDE - 1)
	testing.expect_value(t, sm_inspect(t, &h, last), `{"id":10299,"role":"wide.parent","kind":"button","text":"Parent","bounds":{"x":0,"y":0,"width":0,"height":0},"visible_canvas_bounds":null,"canvas_bounds":{"x":0,"y":0,"width":0,"height":0},"submenu":true,"actions":[]}`)
	testing.expect(t, strings.contains(sm_inspect(t, &h, 20_299), `"menu_parent":10299,"actions":["activate"]`))
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), 2 * WIDE)

	// Locally: open the 300th parent and choose its leaf.
	menu_open_bar(&h, 0, true)
	testing.expect(t, menu_open_submenu(&h, 0, WIDE - 1, true))
	testing.expect_value(t, h.menu.sub[0].highlighted_id, dagda.Object_Id(20_299))
	sm_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, a.activations[len(a.activations) - 1], dagda.Object_Id(20_299))
	// A driver cannot activate the parent.
	reply, _ := driver.dispatch(host_driver_frame(&h)^, sm_handle, &a, `{"op":"invoke","id":10299,"action":"activate"}`)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"ok":false`), reply)
}

// A submenu first met deep in one menu and again at the top of another
// expands at its shallowest level, so everything a person can open below the
// shallow one is exported, and nothing they cannot.
@(test)
test_submenu_expands_at_minimum_level :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	// File: New > D1 > ... > D6 > X (X at level 7).
	// Slide: X > Y1 > ... > Y8 > Z (X at level 0; Y8 at level 8 cannot open).
	X :: dagda.Object_Id(3000)
	D :: 3100
	Y :: 3200
	Z :: dagda.Object_Id(3300)
	d_items: [6][1]Menu_Item
	y_items: [8][1]Menu_Item
	x_item := [1]Menu_Item{{{id = X, role = "x"}, "X", true}}
	z_item := [1]Menu_Item{{{id = Z, role = "z"}, "Z", true}}
	subs: [6 + 1 + 8 + 1]Submenu
	nsub := 0
	for i in 0 ..< 6 {
		d_items[i] = {{{id = dagda.Object_Id(D + i + 1), role = "d"}, "D", true}}
		subs[nsub] = {i == 0 ? SM_NEW : dagda.Object_Id(D + i), d_items[i][:]}
		nsub += 1
	}
	subs[nsub] = {dagda.Object_Id(D + 6), x_item[:]}
	nsub += 1
	for i in 0 ..< 8 {
		y_items[i] = {{{id = dagda.Object_Id(Y + i + 1), role = "y"}, "Y", true}}
		subs[nsub] = {i == 0 ? X : dagda.Object_Id(Y + i), y_items[i][:]}
		nsub += 1
	}
	subs[nsub] = {dagda.Object_Id(Y + 8), z_item[:]}
	slide := [1]Menu_Item{{{id = X, role = "x"}, "X", true}}
	menus := [2]Menu{{"File", a.file[:]}, {"Slide", slide[:]}}
	h.app.menus = menus[:]
	h.app.submenus = subs[:]
	h.app.menu_shortcuts = nil
	testing.expect(t, host_rebuild_frame(&h))

	// Every Y is exported, Y8 as an inert submenu row; Z is not reachable.
	for i in 1 ..= 8 {
		listed, _ := sm_listed(&h, dagda.Object_Id(Y + i))
		testing.expectf(t, listed, "Y%d is reachable from Slide > X and must be listed", i)
	}
	_, y8_act := sm_listed(&h, dagda.Object_Id(Y + 8))
	testing.expect(t, !y8_act)
	z_listed, _ := sm_listed(&h, Z)
	testing.expect(t, !z_listed)
	// X is listed once, under its first parent in declaration order.
	testing.expect(t, strings.contains(sm_inspect(t, &h, X), `"submenu":true,"menu_parent":3106,"actions":[]`), sm_inspect(t, &h, X))

	// Locally from Slide, Right eight times reaches Y8, which does not open.
	menu_open_bar(&h, 1, true)
	for _ in 0 ..< MENU_MAX_DEPTH {
		sm_key(t, &h, sdl.K_RIGHT)
	}
	testing.expect_value(t, h.menu.depth, MENU_MAX_DEPTH)
	testing.expect_value(t, h.menu.sub[MENU_MAX_DEPTH - 1].highlighted_id, dagda.Object_Id(Y + 8))
	testing.expect(t, sm_open(&h, dagda.Object_Id(Y + 8)))
	_ = menu_close(&h)
	// From File, X at level 7 still opens one level: Y1 at level 8.
	menu_open_bar(&h, 0, true)
	for _ in 0 ..< MENU_MAX_DEPTH {
		sm_key(t, &h, sdl.K_RIGHT)
	}
	testing.expect_value(t, h.menu.depth, MENU_MAX_DEPTH)
	testing.expect_value(t, h.menu.sub[MENU_MAX_DEPTH - 1].highlighted_id, dagda.Object_Id(Y + 1))
	_ = menu_close(&h)
}

@(test)
test_submenu_shortcuts_focus_and_ime :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)
	primary := primary_modifier()

	// A nested command takes its shortcut while the menu is closed; a parent
	// named by a shortcut never activates.
	when ODIN_OS == .Darwin {
		testing.expect_value(t, menu_item_shortcut_label(&h, SM_CENTER), "Cmd+B")
	} else {
		testing.expect_value(t, menu_item_shortcut_label(&h, SM_CENTER), "Ctrl+B")
	}
	testing.expect_value(t, menu_item_shortcut_label(&h, SM_LAYOUT), "")
	sm_key(t, &h, sdl.K_B, primary)
	sm_key(t, &h, sdl.K_I, primary)
	testing.expect_value(t, len(a.activations), 1)
	testing.expect_value(t, a.activations[0], SM_CENTER)
	// Disabling it suppresses the shortcut like any item.
	a.align[1].enabled = false
	testing.expect(t, host_rebuild_frame(&h))
	sm_key(t, &h, sdl.K_B, primary)
	testing.expect_value(t, len(a.activations), 1)
	a.align[1].enabled = true
	testing.expect(t, host_rebuild_frame(&h))

	// A focused field keeps its caret and focus through a nested activation.
	testing.expect(t, text_edit_focus_id(&h.text_edit, nil, &h.font, h.frame, h.app.text_edit, SM_FIELD, h.app.editable_text_targets))
	h.text_edit.session.anchor, h.text_edit.session.caret = 1, 3
	sm_key(t, &h, sdl.K_F10)
	sm_key(t, &h, sdl.K_RIGHT) // Slide
	sm_key(t, &h, sdl.K_RIGHT) // Layout
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_DOWN)
	sm_key(t, &h, sdl.K_RETURN)
	testing.expect_value(t, a.activations[len(a.activations) - 1], SM_SECTION)
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SM_FIELD)
	testing.expect_value(t, h.text_edit.session.anchor, 1)
	testing.expect_value(t, h.text_edit.session.caret, 3)

	// While composing, F10 and the nested shortcut leave the IME alone; a
	// pointer-opened chain closed by Escape leaves the composition intact.
	pre: sdl.Event
	pre.type = .TEXT_EDITING
	pre.edit.text = "か"
	pre.edit.start = 1
	testing.expect(t, host_dispatch_text_event(&h, &pre))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	before := len(a.activations)
	sm_key(t, &h, sdl.K_F10)
	testing.expect(t, !menu_is_open(&h.menu))
	sm_key(t, &h, sdl.K_B, primary)
	testing.expect_value(t, len(a.activations), before)
	menu_open_bar(&h, 1, false)
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ARRANGE))
	sm_mouse(t, &h, .MOUSE_MOTION, sm_row_center(t, &h, SM_ALIGN))
	testing.expect_value(t, h.menu.depth, 2)
	sm_key(t, &h, sdl.K_ESCAPE)
	testing.expect(t, !menu_is_open(&h.menu))
	testing.expect(t, dagda.is_composing(&h.text_edit.session))
	testing.expect(t, h.text_edit.focused && h.text_edit.active_id == SM_FIELD)
	testing.expect_value(t, len(a.activations), before)
}

@(private = "file")
sm_refusing_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free || mode == .Free_All {
		return nil, nil
	}
	return nil, .Out_Of_Memory
}

@(test)
test_submenu_tree_publishes_whole_or_nothing :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	delete(h.driver_menu_tree)
	h.driver_menu_tree = make([dynamic]dagda.Menu_Tree_Entry, 0, 0, mem.Allocator{procedure = sm_refusing_allocator})
	host_sync_driver_frame(&h)
	df := host_driver_frame(&h)
	testing.expect(t, len(df.elements) == 0 && len(df.menu_tree) == 0 && len(df.menu_checks) == 0)
	delete(h.driver_menu_tree)
	h.driver_menu_tree = nil
	testing.expect(t, host_rebuild_frame(&h))
	// Layout, Arrange, Transitions; Align (parent and nested, one entry);
	// Title, Content, Section, Front, Back, Left, Center, Fade.
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), 12)
	testing.expect_value(t, len(host_driver_frame(&h).menu_checks), 3)

	// If the walk's per-binding levels cannot be sized, no driver frame is
	// published (so no parent is exported as a command) and a nested
	// command's shortcut matches nothing.
	for alloc in ([?]mem.Allocator{{procedure = sm_refusing_allocator}, mem.nil_allocator()}) {
		delete(h.menu_walk_levels)
		h.menu_walk_levels = make([dynamic]u8, 0, 0, alloc)
		host_sync_driver_frame(&h)
		df = host_driver_frame(&h)
		testing.expect(t, len(df.elements) == 0 && len(df.menu_tree) == 0 && len(df.menu_checks) == 0)
		_, matched := menu_resolve_shortcut(&h, .Bold)
		testing.expect(t, !matched)
		before := len(a.activations)
		sm_key(t, &h, sdl.K_B, primary_modifier())
		testing.expect_value(t, len(a.activations), before)
	}
	delete(h.menu_walk_levels)
	h.menu_walk_levels = nil
	testing.expect(t, host_rebuild_frame(&h))
	_, matched := menu_resolve_shortcut(&h, .Bold)
	testing.expect(t, matched)

	// Without submenus the table is empty and the frame keeps the old shape.
	h.app.submenus = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), 0)
	_, nested := dagda.find(host_driver_frame(&h)^, SM_TITLE)
	testing.expect(t, !nested)
}

@(private = "file")
sm_count_color :: proc(surface: ^sdl.Surface, r: dagda.Rect, color: sdl.Color, scale: f32) -> int {
	n := 0
	for y in i32(r.y * scale) ..< i32((r.y + r.height) * scale) {
		for x in i32(r.x * scale) ..< i32((r.x + r.width) * scale) {
			cr, cg, cb, ca: u8
			_ = sdl.ReadSurfacePixel(surface, x, y, &cr, &cg, &cb, &ca)
			if cr == color.r && cg == color.g && cb == color.b {
				n += 1
			}
		}
	}
	return n
}

@(test)
test_submenu_pixels_two_scales_and_edge_flip :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	for scale in ([?]i32{1, 2}) {
		surface := sdl.CreateSurface(640 * scale, 400 * scale, .RGBA8888)
		if !testing.expect(t, surface != nil) { return }
		defer sdl.DestroySurface(surface)
		renderer := sdl.CreateSoftwareRenderer(surface)
		if !testing.expect(t, renderer != nil) { return }
		defer sdl.DestroyRenderer(renderer)
		a: SM_App
		h: Host
		ok := sm_setup(t, &h, &a, renderer)
		if !ok { return }
		defer sm_destroy(&h, &a)
		f := f32(scale)

		menu_open_bar(&h, 1, true) // Layout highlighted
		sm_key(t, &h, sdl.K_RIGHT) // Layout > Title Slide
		host_draw(&h)
		testing.expect(t, sdl.FlushRenderer(renderer))
		layout, _ := dagda.find(host_driver_frame(&h)^, SM_LAYOUT)
		arrange, _ := dagda.find(host_driver_frame(&h)^, SM_ARRANGE)
		del, _ := dagda.find(host_driver_frame(&h)^, SM_DELETE)
		title, _ := dagda.find(host_driver_frame(&h)^, SM_TITLE)
		content, _ := dagda.find(host_driver_frame(&h)^, SM_CONTENT)
		arrow_col :: proc(row: dagda.Rect) -> dagda.Rect {
			return {row.x + row.width - MENU_ITEM_PAD_X - MENU_SUBMENU_ARROW_W - 1, row.y, MENU_SUBMENU_ARROW_W + 3, row.height}
		}
		// Arrows on parent rows (on the highlight too), none on commands.
		testing.expect(t, sm_count_color(surface, arrow_col(layout.bounds), MENU_ITEM_ENABLED_TEXT, f) >= int(8 * f))
		testing.expect(t, sm_count_color(surface, arrow_col(arrange.bounds), MENU_ITEM_ENABLED_TEXT, f) >= int(8 * f))
		testing.expect_value(t, sm_count_color(surface, arrow_col(del.bounds), MENU_ITEM_ENABLED_TEXT, f), 0)
		// The submenu paints its highlight and its check mark.
		mid := dagda.Rect{title.bounds.x + title.bounds.width - 30, title.bounds.y + 4, 10, 10}
		testing.expect_value(t, sm_count_color(surface, mid, MENU_ITEM_HIGHLIGHT_BG, f), int(100 * f * f))
		check_col := dagda.Rect{title.bounds.x + MENU_CHECK_X - 1, title.bounds.y, MENU_CHECK_W + 2, title.bounds.height}
		testing.expect(t, sm_count_color(surface, check_col, MENU_ITEM_ENABLED_TEXT, f) >= int(8 * f))
		check_col.y = content.bounds.y
		testing.expect_value(t, sm_count_color(surface, check_col, MENU_ITEM_ENABLED_TEXT, f), 0)
		_ = menu_close(&h)
	}

	// Near the right edge a submenu opens on the left of its parent.
	{
		a: SM_App
		h: Host
		ok := sm_setup(t, &h, &a, nil, {360, 300})
		if !ok { return }
		defer sm_destroy(&h, &a)
		menu_open_bar(&h, 1, true)
		sm_key(t, &h, sdl.K_RIGHT)
		parent := menu_level_rect(&h, 0)
		sub := menu_level_rect(&h, 1)
		testing.expect(t, sub.x + sub.width <= 360, "inside the window")
		testing.expect(t, sub.x < parent.x + parent.width - MENU_SUBMENU_OVERLAP, "flipped or clamped left")
	}
}

@(test)
test_submenu_index_sparse_dynamic_duplicates_and_zero_id :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	// Dense baseline from sm_setup (4 bound submenus: Layout, Arrange, Align, Transitions).
	testing.expect(t, h.submenu_index.ready)
	testing.expect_value(t, len(h.submenu_index.bound), 4)
	testing.expect_value(t, len(h.menu_walk_levels), 4)
	base_elems := len(host_driver_frame(&h).elements)
	base_tree := len(host_driver_frame(&h).menu_tree)

	// Move the exact same 4 bindings into a 1011-slot sparse backing array
	// (1007 unbound zero-initialized slots). Index and walk levels stay O(bound)
	// and the published driver frame matches the dense baseline.
	sparse := make([]Submenu, 1011)
	defer delete(sparse)
	sparse[0] = a.submenus[0]
	sparse[40] = a.submenus[1]
	sparse[160] = a.submenus[2]
	sparse[1010] = a.submenus[3]
	h.app.submenus = sparse
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.submenu_index.ready)
	testing.expect_value(t, len(h.submenu_index.bound), 4)
	testing.expect_value(t, len(h.menu_walk_levels), 4)
	testing.expect_value(t, len(host_driver_frame(&h).elements), base_elems)
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), base_tree)

	// Duplicate item_id: first bound entry wins; clearing the first in place
	// promotes the second on the next rebuild.
	alt_items := [1]Menu_Item{
		{info = {id = 550, role = "menu.alt"}, text = "Alt Layout", enabled = true},
	}
	sparse[500] = {item_id = SM_LAYOUT, items = alt_items[:]}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.submenu_index.bound), 4)
	if items, found := menu_submenu_items(&h, SM_LAYOUT); testing.expect(t, found) {
		testing.expect_value(t, items[0].info.id, SM_TITLE)
	}
	_, has_alt_before := dagda.find(host_driver_frame(&h)^, 550)
	testing.expect(t, !has_alt_before)

	// Clear slot 0 in place: slot 500 becomes the active binding for SM_LAYOUT.
	sparse[0].items = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.submenu_index.bound), 4)
	if items, found := menu_submenu_items(&h, SM_LAYOUT); testing.expect(t, found) {
		testing.expect_value(t, items[0].info.id, dagda.Object_Id(550))
	}
	_, has_alt_after := dagda.find(host_driver_frame(&h)^, 550)
	testing.expect(t, has_alt_after)
	_, has_title_after := dagda.find(host_driver_frame(&h)^, SM_TITLE)
	testing.expect(t, !has_title_after)

	// Object_Id 0 is valid when len(items) > 0, even surrounded by empty {} slots.
	zero_items := [1]Menu_Item{
		{info = {id = 560, role = "menu.zero_child"}, text = "Zero Child", enabled = true},
	}
	sparse[777] = {item_id = 0, items = zero_items[:]}
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect_value(t, len(h.submenu_index.bound), 5)
	if items, found := menu_submenu_items(&h, 0); testing.expect(t, found) {
		testing.expect_value(t, items[0].info.id, dagda.Object_Id(560))
	}
	// menu_id_used_host sees active bound items in sparse slots without scanning empty ones.
	testing.expect(t, menu_id_used_host(&h, host_driver_frame(&h).elements, 560))
	testing.expect(t, !menu_id_used_host(&h, host_driver_frame(&h).elements, 999_999))

	// Clear every active slot in place: index drops to 0 bound entries and
	// driver frame publishes an empty menu_tree.
	sparse[40].items = nil
	sparse[160].items = nil
	sparse[500].items = nil
	sparse[777].items = nil
	sparse[1010].items = nil
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.submenu_index.ready)
	testing.expect_value(t, len(h.submenu_index.bound), 0)
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), 0)
	_, zero_found := menu_submenu_items(&h, 0)
	testing.expect(t, !zero_found)
}

@(test)
test_submenu_index_oom_fallback_and_cleanup :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	want_elems := len(host_driver_frame(&h).elements)
	want_tree := len(host_driver_frame(&h).menu_tree)

	// If rebuilding h.submenu_index cannot allocate, it leaves ready = false
	// and falls back to direct scanning with identical published output and no leaks.
	for alloc in ([?]mem.Allocator{{procedure = sm_refusing_allocator}, mem.nil_allocator()}) {
		menu_submenu_index_destroy(&h.submenu_index)
		h.submenu_index.bound = make([dynamic]Submenu_Bound_Slot, 0, 0, alloc)
		h.submenu_index.by_id = make(map[dagda.Object_Id]int, 0, alloc)
		h.submenu_index.child_ids = make(map[dagda.Object_Id]struct{}, 0, alloc)
		testing.expect(t, host_rebuild_frame(&h))
		testing.expect(t, !h.submenu_index.ready)
		testing.expect_value(t, len(host_driver_frame(&h).elements), want_elems)
		testing.expect_value(t, len(host_driver_frame(&h).menu_tree), want_tree)
		if items, found := menu_submenu_items(&h, SM_LAYOUT); testing.expect(t, found) {
			testing.expect_value(t, items[0].info.id, SM_TITLE)
		}
	}

	// Destroying resets allocators and is idempotent; next rebuild restores indexed fast path.
	menu_submenu_index_destroy(&h.submenu_index)
	menu_submenu_index_destroy(&h.submenu_index)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.submenu_index.ready)
	testing.expect_value(t, len(h.submenu_index.bound), 4)
	testing.expect_value(t, len(host_driver_frame(&h).elements), want_elems)
	testing.expect_value(t, len(host_driver_frame(&h).menu_tree), want_tree)
}

@(test)
test_submenu_index_shadowed_high_id_and_reordering :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)

	first_title_id :: proc(df: ^dagda.Frame) -> (dagda.Object_Id, bool) {
		for el in df.elements {
			if el.info.role == "menu.title" {
				return el.info.id, true
			}
		}
		return 0, false
	}

	HIGH_ID :: dagda.Object_Id(max(u64) - 1)
	NEXT_ID :: dagda.Object_Id(max(u64) - 2)
	dormant_items := [1]Menu_Item{
		{info = {id = HIGH_ID, role = "menu.dormant_high"}, text = "Dormant High", enabled = true},
	}

	sparse := make([]Submenu, 64)
	defer delete(sparse)

	// Order A: winning binding first, duplicate with HIGH_ID shadowed second.
	sparse[0] = a.submenus[0]
	sparse[30] = {item_id = SM_LAYOUT, items = dormant_items[:]}
	h.app.submenus = sparse

	// Capture baseline via OOM fallback (direct menu_id_used path).
	menu_submenu_index_destroy(&h.submenu_index)
	h.submenu_index.child_ids = make(map[dagda.Object_Id]struct{}, 0, mem.Allocator{procedure = sm_refusing_allocator})
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.submenu_index.ready)
	base_id_a, base_ok_a := first_title_id(host_driver_frame(&h))
	testing.expect(t, base_ok_a)
	testing.expect_value(t, base_id_a, NEXT_ID)

	// Indexed fast path in Order A must reserve HIGH_ID and match baseline.
	menu_submenu_index_destroy(&h.submenu_index)
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.submenu_index.ready)
	testing.expect(t, menu_id_used(host_driver_frame(&h).elements, h.app.menus, h.app.context_menus, h.app.submenus, HIGH_ID))
	testing.expect(t, menu_id_used_host(&h, host_driver_frame(&h).elements, HIGH_ID))
	idx_id_a, idx_ok_a := first_title_id(host_driver_frame(&h))
	testing.expect(t, idx_ok_a)
	testing.expect_value(t, idx_id_a, base_id_a)
	testing.expect(t, idx_id_a != HIGH_ID)

	// Order B: swap duplicates (HIGH_ID winning first, original shadowed second).
	// Synthetic title ID must remain identical and match baseline.
	sparse[0], sparse[30] = sparse[30], sparse[0]
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, h.submenu_index.ready)
	idx_id_b, idx_ok_b := first_title_id(host_driver_frame(&h))
	testing.expect(t, idx_ok_b)
	testing.expect_value(t, idx_id_b, idx_id_a)

	// OOM fallback in Order B also matches identically.
	menu_submenu_index_destroy(&h.submenu_index)
	h.submenu_index.child_ids = make(map[dagda.Object_Id]struct{}, 0, mem.nil_allocator())
	testing.expect(t, host_rebuild_frame(&h))
	testing.expect(t, !h.submenu_index.ready)
	base_id_b, base_ok_b := first_title_id(host_driver_frame(&h))
	testing.expect(t, base_ok_b)
	testing.expect_value(t, base_id_b, idx_id_b)
}

// Every Frame table must be classified for the menu driver frame: shared with
// h.frame (so inspect/tree report it in apps with menus), rebuilt by
// host_sync_driver_frame, or not read by the driver. A new Frame table that is
// in none of the lists fails here, so it cannot silently go missing from
// inspect in apps with menus (as field_styles did, #355).
@(test)
test_driver_frame_shares_every_frame_table :: proc(t: ^testing.T) {
	sync.mutex_guard(&sdl_test_mu)
	SHARED :: [?]string{
		"label_styles", "toggle_buttons", "styled_texts", "paragraph_indents", "paragraph_tabs",
		"tooltips", "dropdowns", "color_pickers", "rotations", "gradients", "shadows",
		"text_paths", "surface_reports", "spelling", "popovers", "selectable_text_targets",
		"masked_fields", "field_styles", "text_links", "inline_images", "line_extents", "data_tables",
		"paragraph_spacings",
	}
	REBUILT :: [?]string{"elements", "menu_checks", "menu_tree", "menu_access_keys", "source_locations"}
	NOT_READ_BY_DRIVER :: [?]string{
		"focus_scopes", "tab_order", "wrap_text_targets", "text_families", "scroll_containers", "button_styles",
	}
	a: SM_App
	h: Host
	ok := sm_setup(t, &h, &a)
	if !ok { return }
	defer sm_destroy(&h, &a)
	testing.expect(t, host_rebuild_frame(&h))
	df := host_driver_frame(&h)
	testing.expect(t, df == &h.driver_frame, "an app with menus inspects through the driver frame")
	// Give each shared table a distinct zero-length marker, so a table that is
	// not copied shows up even when the test app leaves it empty. Length 0:
	// nothing reads through the marker. Restored before teardown.
	markers: [len(SHARED)]u8
	saved: [len(SHARED)]mem.Raw_Slice
	for n, i in SHARED {
		f := reflect.struct_field_by_name(dagda.Frame, n)
		raw := (^mem.Raw_Slice)(uintptr(&h.frame) + f.offset)
		saved[i] = raw^
		raw^ = {data = &markers[i], len = 0}
	}
	host_sync_driver_frame(&h)
	defer for n, i in SHARED {
		f := reflect.struct_field_by_name(dagda.Frame, n)
		(^mem.Raw_Slice)(uintptr(&h.frame) + f.offset)^ = saved[i]
	}
	for f in reflect.struct_fields_zipped(dagda.Frame) {
		if !reflect.is_slice(f.type) { continue }
		listed := false
		for n in SHARED { if n == f.name { listed = true } }
		for n in REBUILT { if n == f.name { listed = true } }
		for n in NOT_READ_BY_DRIVER { if n == f.name { listed = true } }
		testing.expectf(t, listed, "Frame.%s is not classified for the driver frame: share it in host_sync_driver_frame or list it here", f.name)
		for n in SHARED {
			if n != f.name { continue }
			app_raw := (^mem.Raw_Slice)(uintptr(&h.frame) + f.offset)^
			drv_raw := (^mem.Raw_Slice)(uintptr(df) + f.offset)^
			testing.expectf(t, app_raw.data == drv_raw.data && app_raw.len == drv_raw.len, "driver frame does not share Frame.%s", f.name)
		}
	}
}
