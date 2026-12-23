// Component kit showcase (#437): Dialog (modal & non-modal), Select,
// Combobox (fuzzy-filtered virtualized 1,200-item list), Toast (stacking,
// auto-dismiss on host clock, hover pause), Split view (draggable min/max
// divider), and Sidebar (collapsible sections + selectable rows) in Light
// and Dark themes.
package main

import "core:fmt"
import "core:os"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/icons"
import "dagda:dagda/sdlhost"

WINDOW_W :: 980
WINDOW_H :: 640

// Top toolbar IDs.
ID_TOOLBAR        :: dagda.Object_Id(10)
ID_THEME_LIGHT    :: dagda.Object_Id(11)
ID_THEME_DARK     :: dagda.Object_Id(12)
ID_BTN_MODAL      :: dagda.Object_Id(13)
ID_BTN_NONMODAL   :: dagda.Object_Id(14)
ID_BTN_TOAST_INFO :: dagda.Object_Id(15)
ID_BTN_TOAST_WARN :: dagda.Object_Id(16)

// Split view & Sidebar IDs.
ID_SPLIT          :: dagda.Object_Id(100)
ID_SIDEBAR        :: dagda.Object_Id(110)
ID_SEC_COMPONENTS :: dagda.Object_Id(111)
ID_SEC_WORKSPACE  :: dagda.Object_Id(112)
ID_ROW_OVERVIEW   :: dagda.Object_Id(120)
ID_ROW_DIALOGS    :: dagda.Object_Id(121)
ID_ROW_PICKERS    :: dagda.Object_Id(122)
ID_ROW_TOASTS     :: dagda.Object_Id(123)
ID_ROW_THEMES     :: dagda.Object_Id(124)
ID_ROW_A11Y       :: dagda.Object_Id(125)

// Main workspace IDs.
ID_CONTENT_PANEL  :: dagda.Object_Id(200)
ID_HEADING        :: dagda.Object_Id(201)
ID_SUBTITLE       :: dagda.Object_Id(202)
ID_STATUS         :: dagda.Object_Id(203)
ID_SELECT_LABEL   :: dagda.Object_Id(210)
ID_SELECT         :: dagda.Object_Id(211)
ID_COMBO_LABEL    :: dagda.Object_Id(220)
ID_COMBO          :: dagda.Object_Id(221)
ID_CARD_DIALOGS   :: dagda.Object_Id(230)
ID_CARD_DLG_HDR   :: dagda.Object_Id(231)
ID_OPEN_MODAL     :: dagda.Object_Id(232)
ID_OPEN_NONMODAL  :: dagda.Object_Id(233)
ID_CARD_TOASTS    :: dagda.Object_Id(240)
ID_CARD_TST_HDR   :: dagda.Object_Id(241)
ID_PUSH_SUCCESS   :: dagda.Object_Id(242)
ID_PUSH_DANGER    :: dagda.Object_Id(243)
ID_SPLIT_METRIC   :: dagda.Object_Id(250)

// Dialog IDs.
ID_MODAL_DLG      :: dagda.Object_Id(300)
ID_MODAL_BODY     :: dagda.Object_Id(301)
ID_MODAL_CHECK    :: dagda.Object_Id(302)
ID_MODAL_CONFIRM  :: dagda.Object_Id(303)
ID_MODAL_CANCEL   :: dagda.Object_Id(304)
ID_MODAL_SEL_LBL  :: dagda.Object_Id(305)
ID_MODAL_SEL      :: dagda.Object_Id(306)

ID_NONMODAL_DLG   :: dagda.Object_Id(320)
ID_NONMODAL_BODY  :: dagda.Object_Id(321)
ID_NONMODAL_APPLY :: dagda.Object_Id(322)
ID_NONMODAL_CLOSE :: dagda.Object_Id(323)

// Toast stack ID base.
ID_TOAST_BASE     :: dagda.Object_Id(5000)
ID_TOAST_UNDO     :: dagda.Object_Id(5900)

// Option ID bases (stable IDs, never loop indices).
SELECT_OPT_BASE   :: dagda.Object_Id(10_000)
MODAL_OPT_BASE    :: dagda.Object_Id(15_000)
COMBO_OPT_BASE    :: dagda.Object_Id(20_000)
COMBO_OPT_COUNT   :: 1200

MODAL_SELECT_LABELS := [?]string{
	"Immediate",
	"Canary 10%",
	"Blue-Green",
}

SELECT_LABELS := [?]string{
	"Production (US-East)",
	"Staging (EU-West)",
	"Canary (AP-South)",
	"Local Sandbox",
	"Archive (Read-Only)",
	"Preview Cluster",
	"Disaster Recovery",
	"Edge PoP — Tokyo",
}

COMBO_ADJECTIVES := [?]string{
	"Alpine", "Amber", "Arctic", "Basalt", "Cedar", "Cobalt", "Coral", "Delta",
	"Ember", "Fjord", "Granite", "Harbor", "Indigo", "Jasper", "Kestrel", "Linden",
	"Marble", "Nordic", "Obsidian", "Pine", "Quartz", "Redwood", "Summit", "Tundra",
}

COMBO_NOUNS := [?]string{
	"Archive", "Bridge", "Compass", "Daemon", "Engine", "Forge", "Gateway", "Horizon",
	"Index", "Kernel", "Ledger", "Matrix", "Nexus", "Oracle", "Portal", "Relay",
	"Sentinel", "Terminal", "Vault", "Worker",
}

Kit_App :: struct {
	ui:              controls.Ui,
	scheme:          controls.Scheme,
	split:           controls.Split_View_State,
	sec_components:  bool,
	sec_workspace:   bool,
	active_row:      dagda.Object_Id,
	sel:             controls.Select_State,
	sel_options:     [len(SELECT_LABELS)]controls.Select_Option,
	combo:           controls.Combobox_State,
	combo_options:   []controls.Select_Option,
	combo_labels:    []string,
	modal_dlg:         controls.Dialog_State,
	modal_checked:     bool,
	modal_sel:         controls.Select_State,
	modal_sel_options: [len(MODAL_SELECT_LABELS)]controls.Select_Option,
	nonmodal_dlg:      controls.Dialog_State,
	toasts:          controls.Toast_Stack,
	key_contexts:    [1]sdlhost.Key_Context,
	status_buf:      [192]u8,
	status:          string,
	metric_buf:      [96]u8,
}

set_status :: proc(s: ^Kit_App, format: string, args: ..any) {
	s.status = fmt.bprintf(s.status_buf[:], format, ..args)
}

row_title :: proc(id: dagda.Object_Id) -> string {
	switch id {
	case ID_ROW_OVERVIEW: return "Overview"
	case ID_ROW_DIALOGS:  return "Dialogs"
	case ID_ROW_PICKERS:  return "Select & Combobox"
	case ID_ROW_TOASTS:   return "Toast Notifications"
	case ID_ROW_THEMES:   return "Theme & Tokens"
	case ID_ROW_A11Y:     return "Accessibility"
	}
	return "Overview"
}

kit_init :: proc(s: ^Kit_App, scheme: controls.Scheme) -> bool {
	s.scheme = scheme
	s.sec_components = true
	s.sec_workspace = true
	s.active_row = ID_ROW_OVERVIEW
	s.status = "Ready — pick an environment, filter 1,200 services, open a dialog, or push a toast."

	cap := controls.DEFAULT_CAPACITY
	cap.elements = 1536
	cap.graphics = 768
	cap.styles = 768
	if !controls.ui_init(&s.ui, scheme, capacity = cap) {
		return false
	}

	controls.split_view_init(&s.split, initial_size = 240, min_first = 180, max_first = 360, min_second = 400, axis = .Horizontal, step = 16)
	controls.toast_init(&s.toasts, ID_TOAST_BASE, .Bottom_Right, width = 340)

	for lbl, i in SELECT_LABELS {
		s.sel_options[i] = {
			id       = SELECT_OPT_BASE + dagda.Object_Id(i),
			text     = lbl,
			disabled = i == 4, // "Archive (Read-Only)" disabled to demonstrate disabled options
		}
	}
	controls.select_set_selected(&s.sel, SELECT_OPT_BASE)
	for lbl, i in MODAL_SELECT_LABELS {
		s.modal_sel_options[i] = {
			id   = MODAL_OPT_BASE + dagda.Object_Id(i),
			text = lbl,
		}
	}
	controls.select_set_selected(&s.modal_sel, MODAL_OPT_BASE)

	s.combo_options = make([]controls.Select_Option, COMBO_OPT_COUNT)
	s.combo_labels = make([]string, COMBO_OPT_COUNT)
	adjs := COMBO_ADJECTIVES
	nouns := COMBO_NOUNS
	for i in 0 ..< COMBO_OPT_COUNT {
		text: string
		switch i {
		case 420: text = fmt.aprintf("0420 — Zephyr Quantum")
		case 777: text = fmt.aprintf("0777 — Nordic Cedar")
		case:
			adj := adjs[i % len(adjs)]
			noun := nouns[(i / len(adjs)) % len(nouns)]
			text = fmt.aprintf("%04d — %s %s", i, adj, noun)
		}
		s.combo_labels[i] = text
		s.combo_options[i] = {id = COMBO_OPT_BASE + dagda.Object_Id(i), text = text}
	}

	s.key_contexts[0] = {id = ID_COMBO, name = "combobox"}
	return true
}

kit_destroy :: proc(s: ^Kit_App) {
	controls.toast_destroy(&s.toasts)
	controls.select_destroy(&s.sel)
	controls.select_destroy(&s.modal_sel)
	controls.combobox_destroy(&s.combo)
	controls.ui_destroy(&s.ui)
	for lbl in s.combo_labels {
		delete(lbl)
	}
	delete(s.combo_labels)
	delete(s.combo_options)
}

build_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	s := (^Kit_App)(user_data)
	ui := &s.ui
	size, ok := sdlhost.current_viewport()
	if !ok {
		size = {WINDOW_W, WINDOW_H}
	}
	controls.ui_begin(ui, size)
	t := ui.tokens
	pad := controls.px(t, t.pad)
	gap := controls.px(t, t.gap)
	ch := controls.px(t, t.control_h)

	// 1. Top toolbar.
	bar_h := controls.px(t, 44)
	tb := controls.toolbar_begin(ui, {ID_TOOLBAR, "kit.toolbar"}, {0, 0, size.width, bar_h})
	controls.toolbar_icon_button(ui, &tb, {ID_THEME_LIGHT, "kit.theme.light"}, icons.Icon.Sun, "Light", toggled = s.scheme == .Light)
	controls.toolbar_icon_button(ui, &tb, {ID_THEME_DARK, "kit.theme.dark"}, icons.Icon.Moon, "Dark", toggled = s.scheme == .Dark)
	controls.toolbar_separator(ui, &tb)
	controls.toolbar_button(ui, &tb, {ID_BTN_MODAL, "kit.toolbar.modal"}, "Modal Dialog")
	controls.toolbar_button(ui, &tb, {ID_BTN_NONMODAL, "kit.toolbar.nonmodal"}, "Non-Modal")
	controls.toolbar_separator(ui, &tb)
	controls.toolbar_icon_button(ui, &tb, {ID_BTN_TOAST_INFO, "kit.toolbar.toast_info"}, icons.Icon.Bell, "Info Toast")
	controls.toolbar_icon_button(ui, &tb, {ID_BTN_TOAST_WARN, "kit.toolbar.toast_warn"}, icons.Icon.Alert_Triangle, "Warning")
	controls.toolbar_end(ui, &tb)

	// 2. Main Split View: Sidebar on the left, workspace on the right.
	main_rect := dagda.Rect{pad, bar_h + pad, max(size.width - 2 * pad, 0), max(size.height - bar_h - 2 * pad, 0)}
	left_pane, right_pane := controls.split_view(ui, &s.split, {ID_SPLIT, "kit.split"}, main_rect)

	// Left pane: Sidebar with collapsible sections & selectable rows.
	sb := controls.sidebar_begin(ui, {ID_SIDEBAR, "kit.sidebar"}, left_pane, "COMPONENT KIT")
	if controls.sidebar_section(ui, &sb, {ID_SEC_COMPONENTS, "sidebar.section.components"}, "Components", s.sec_components) {
		controls.sidebar_row(ui, &sb, {ID_ROW_OVERVIEW, "sidebar.row.overview"}, "Overview", icons.Icon.Home, s.active_row == ID_ROW_OVERVIEW)
		controls.sidebar_row(ui, &sb, {ID_ROW_DIALOGS, "sidebar.row.dialogs"}, "Dialogs", icons.Icon.Maximize, s.active_row == ID_ROW_DIALOGS)
		controls.sidebar_row(ui, &sb, {ID_ROW_PICKERS, "sidebar.row.pickers"}, "Pickers", icons.Icon.Search, s.active_row == ID_ROW_PICKERS, badge = "1.2k")
		controls.sidebar_row(ui, &sb, {ID_ROW_TOASTS, "sidebar.row.toasts"}, "Toasts", icons.Icon.Bell, s.active_row == ID_ROW_TOASTS)
	}
	if controls.sidebar_section(ui, &sb, {ID_SEC_WORKSPACE, "sidebar.section.workspace"}, "Workspace", s.sec_workspace) {
		controls.sidebar_row(ui, &sb, {ID_ROW_THEMES, "sidebar.row.themes"}, "Themes", icons.Icon.Sliders, s.active_row == ID_ROW_THEMES)
		controls.sidebar_row(ui, &sb, {ID_ROW_A11Y, "sidebar.row.a11y"}, "Accessibility", icons.Icon.Check_Circle, s.active_row == ID_ROW_A11Y)
	}
	controls.sidebar_end(ui, &sb)

	// Right pane: Workspace showcase card.
	controls.panel(ui, ID_CONTENT_PANEL, right_pane, "kit.workspace")
	cx := right_pane.x + pad * 1.5
	cy := right_pane.y + pad * 1.25
	cw := max(right_pane.width - pad * 3, 0)

	controls.label(ui, {ID_HEADING, "kit.heading"}, {cx, cy, cw, controls.px(t, 28)}, row_title(s.active_row), .Title)
	cy += controls.px(t, 30)
	controls.label(ui, {ID_SUBTITLE, "kit.subtitle"}, {cx, cy, cw, controls.px(t, 20)}, "Skin-driven components: Dialog, Select, virtualized Combobox, Toast, Split view, and Sidebar.", .Muted)
	cy += controls.px(t, 34)

	// Row 1: Select & Combobox side-by-side.
	col_w := max((cw - gap * 2) / 2, 160)
	lbl_h := controls.px(t, 20)
	controls.label(ui, {ID_SELECT_LABEL, "kit.select.label"}, {cx, cy, col_w, lbl_h}, "Environment (Select)", .Small)
	controls.label(ui, {ID_COMBO_LABEL, "kit.combobox.label"}, {cx + col_w + gap * 2, cy, col_w, lbl_h}, "Service (Combobox — 1,200 fuzzy items)", .Small)
	cy += lbl_h + controls.px(t, 4)

	controls.select_trigger(ui, &s.sel, {ID_SELECT, "kit.select"}, {cx, cy, col_w, ch}, s.sel_options[:], "Choose environment...")
	controls.combobox_trigger(ui, &s.combo, {ID_COMBO, "kit.combobox"}, {cx + col_w + gap * 2, cy, col_w, ch}, s.combo_options, "Type to fuzzy-filter (e.g. zq)...")
	cy += ch + pad * 1.75

	// Row 2: Dialog & Toast trigger cards side-by-side.
	card_h := controls.px(t, 112)
	card_l := dagda.Rect{cx, cy, col_w, card_h}
	card_r := dagda.Rect{cx + col_w + gap * 2, cy, col_w, card_h}

	controls.panel(ui, ID_CARD_DIALOGS, card_l, "kit.card.dialogs")
	controls.label(ui, {ID_CARD_DLG_HDR, "kit.card.dialogs.title"}, {card_l.x + pad, card_l.y + pad, max(card_l.width - 2 * pad, 0), controls.px(t, 22)}, "Dialogs (Modal & Non-Modal)", .Body)
	btn_w := max((card_l.width - 2 * pad - gap) / 2, 90)
	controls.button(ui, {ID_OPEN_MODAL, "kit.open_modal"}, {card_l.x + pad, card_l.y + card_h - pad - ch, btn_w, ch}, "Open Modal", .Primary)
	controls.button(ui, {ID_OPEN_NONMODAL, "kit.open_nonmodal"}, {card_l.x + pad + btn_w + gap, card_l.y + card_h - pad - ch, btn_w, ch}, "Non-Modal", .Standard)

	controls.panel(ui, ID_CARD_TOASTS, card_r, "kit.card.toasts")
	controls.label(ui, {ID_CARD_TST_HDR, "kit.card.toasts.title"}, {card_r.x + pad, card_r.y + pad, max(card_r.width - 2 * pad, 0), controls.px(t, 22)}, "Toast Notifications (Hover Pauses)", .Body)
	controls.button(ui, {ID_PUSH_SUCCESS, "kit.push_success"}, {card_r.x + pad, card_r.y + card_h - pad - ch, btn_w, ch}, "Success Toast", .Standard)
	controls.button(ui, {ID_PUSH_DANGER, "kit.push_danger"}, {card_r.x + pad + btn_w + gap, card_r.y + card_h - pad - ch, btn_w, ch}, "Alert Toast", .Danger)
	cy += card_h + pad * 1.5

	// Split metric & live status lines kept clear of the bottom-right toast zone.
	metric := fmt.bprintf(s.metric_buf[:], "Sidebar width: %d px (min 180, max 360)  |  Active toasts: %d  |  Combobox matches: %d", int(left_pane.width + 0.5), s.toasts.count, len(s.combo.filtered))
	controls.label(ui, {ID_SPLIT_METRIC, "kit.metric"}, {cx, cy, cw, controls.px(t, 22)}, metric, .Small)
	cy += controls.px(t, 26)
	controls.label(ui, {ID_STATUS, "kit.status"}, {cx, cy, cw, controls.px(t, 22)}, s.status, .Muted)

	// 3. Popups (Select & Combobox) layered above page content.
	controls.select_popup(ui, &s.sel, {ID_SELECT, "kit.select"}, s.sel_options[:])
	controls.combobox_popup(ui, &s.combo, {ID_COMBO, "kit.combobox"}, s.combo_options)

	// 4. Stacked corner toasts (layered below non-modal and modal dialogs so
	// toasts never bury dialog actions or intercept clicks on them).
	controls.toasts(ui, &s.toasts)

	// 5. Non-modal dialog placed in the lower-left of the workspace, clear of
	// the bottom-right toast stack and painted above toasts even on narrow windows.
	if s.nonmodal_dlg.open {
		toast_col_left := size.width - controls.px(t, 340) - controls.px(t, 16)
		nonmodal_w := controls.px(t, 332)
		nonmodal_x := min(cx, max(toast_col_left - nonmodal_w - controls.px(t, 14), pad))
		nd := controls.dialog_begin(ui, {ID_NONMODAL_DLG, "kit.dialog.nonmodal"}, "Quick Inspector", {332, 176}, modal = false, origin = dagda.Point{nonmodal_x, size.height - 208})
		controls.label(ui, {ID_NONMODAL_BODY, "kit.dialog.nonmodal.body"}, {nd.body.x, nd.body.y, nd.body.width, controls.px(t, 24)}, "Background stays interactive while open.", .Body)
		controls.dialog_button(ui, &nd, {ID_NONMODAL_APPLY, "kit.dialog.nonmodal.apply"}, "Apply", is_default = true)
		controls.dialog_button(ui, &nd, {ID_NONMODAL_CLOSE, "kit.dialog.nonmodal.close"}, "Close", is_cancel = true)
		controls.dialog_end(ui, &nd)
	}

	// 6. Modal dialog (painted above toasts and non-modal dialogs so its scrim dims them cleanly).
	if s.modal_dlg.open {
		d := controls.dialog_begin(ui, {ID_MODAL_DLG, "kit.dialog.modal"}, "Deploy Release", {420, 272}, modal = true)
		controls.label(ui, {ID_MODAL_BODY, "kit.dialog.modal.body"}, {d.body.x, d.body.y, d.body.width, controls.px(t, 22)}, "Press Return to confirm or Escape to cancel.", .Body)
		controls.checkbox(ui, {ID_MODAL_CHECK, "kit.dialog.modal.check"}, {d.body.x, d.body.y + controls.px(t, 28), d.body.width, controls.px(t, 26)}, "Notify subscribers after deploy", s.modal_checked ? .On : .Off)
		controls.label(ui, {ID_MODAL_SEL_LBL, "kit.dialog.modal.select_label"}, {d.body.x, d.body.y + controls.px(t, 60), d.body.width, controls.px(t, 18)}, "Rollout strategy", .Small)
		controls.select_trigger(ui, &s.modal_sel, {ID_MODAL_SEL, "kit.dialog.modal.select"}, {d.body.x, d.body.y + controls.px(t, 80), d.body.width, ch}, s.modal_sel_options[:], "Choose rollout...")
		controls.dialog_button(ui, &d, {ID_MODAL_CONFIRM, "kit.dialog.modal.confirm"}, "Deploy", is_default = true)
		controls.dialog_button(ui, &d, {ID_MODAL_CANCEL, "kit.dialog.modal.cancel"}, "Cancel", is_cancel = true)
		controls.dialog_end(ui, &d)
		controls.select_popup(ui, &s.modal_sel, {ID_MODAL_SEL, "kit.dialog.modal.select"}, s.modal_sel_options[:])
	}

	return controls.ui_end(ui)
}

apply_control_event :: proc(s: ^Kit_App, ev: controls.Event) -> bool {
	switch ev.item {
	case ID_THEME_LIGHT:
		s.scheme = .Light
		controls.set_theme(&s.ui, .Light)
		set_status(s, "Theme switched to Light.")
		return true
	case ID_THEME_DARK:
		s.scheme = .Dark
		controls.set_theme(&s.ui, .Dark)
		set_status(s, "Theme switched to Dark.")
		return true
	case ID_BTN_MODAL, ID_OPEN_MODAL:
		s.sel.open = false
		s.modal_sel.open = false
		s.combo.open = false
		controls.dialog_open(&s.modal_dlg, modal = true, opener = ev.item)
		set_status(s, "Opened modal dialog.")
		return true
	case ID_BTN_NONMODAL, ID_OPEN_NONMODAL:
		s.sel.open = false
		s.combo.open = false
		controls.dialog_open(&s.nonmodal_dlg, modal = false, opener = ev.item)
		set_status(s, "Opened non-modal dialog.")
		return true
	case ID_BTN_TOAST_INFO:
		_ = controls.toast_push(&s.toasts, "Sync complete", "All 1,200 services are up to date.", .Info, duration_ms = 3000)
		set_status(s, "Pushed info toast (%d active).", s.toasts.count)
		return true
	case ID_BTN_TOAST_WARN:
		_ = controls.toast_push(&s.toasts, "High latency", "EU-West gateway exceeded 250 ms.", .Warning, duration_ms = 4000)
		set_status(s, "Pushed warning toast (%d active).", s.toasts.count)
		return true
	case ID_PUSH_SUCCESS:
		_ = controls.toast_push(&s.toasts, "Saved changes", "Configuration updated cleanly.", .Success, duration_ms = 3000, action_label = "Undo", action_id = ID_TOAST_UNDO)
		set_status(s, "Pushed success toast (%d active).", s.toasts.count)
		return true
	case ID_PUSH_DANGER:
		_ = controls.toast_push(&s.toasts, "Build failed", "Check logs for details.", .Danger, duration_ms = 5000)
		set_status(s, "Pushed alert toast (%d active).", s.toasts.count)
		return true
	case ID_SEC_COMPONENTS:
		s.sec_components = ev.checked
		set_status(s, "Components section %s.", ev.checked ? "expanded" : "collapsed")
		return true
	case ID_SEC_WORKSPACE:
		s.sec_workspace = ev.checked
		set_status(s, "Workspace section %s.", ev.checked ? "expanded" : "collapsed")
		return true
	case ID_ROW_OVERVIEW, ID_ROW_DIALOGS, ID_ROW_PICKERS, ID_ROW_TOASTS, ID_ROW_THEMES, ID_ROW_A11Y:
		s.active_row = ev.item
		set_status(s, "Selected sidebar item: %s.", row_title(ev.item))
		return true
	case ID_MODAL_CHECK:
		s.modal_checked = ev.checked
		return true
	case ID_MODAL_CONFIRM:
		s.modal_sel.open = false
		controls.dialog_close(&s.modal_dlg)
		set_status(s, "Modal dialog confirmed.")
		return true
	case ID_MODAL_CANCEL:
		s.modal_sel.open = false
		controls.dialog_close(&s.modal_dlg)
		set_status(s, "Modal dialog cancelled.")
		return true
	case ID_NONMODAL_APPLY:
		controls.dialog_close(&s.nonmodal_dlg)
		set_status(s, "Non-modal dialog applied.")
		return true
	case ID_NONMODAL_CLOSE:
		controls.dialog_close(&s.nonmodal_dlg)
		set_status(s, "Non-modal dialog closed.")
		return true
	}
	return false
}

handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	s := (^Kit_App)(user_data)
	if tev, ok := controls.toast_activate(&s.toasts, id); ok {
		if tev.kind == .Action && tev.action_id == ID_TOAST_UNDO {
			set_status(s, "Toast Undo action invoked.")
		} else {
			set_status(s, "Toast dismissed (%d active).", s.toasts.count)
		}
		return true
	}
	if sev, ok := controls.select_activate(&s.modal_sel, id); ok {
		if sev.kind == .Selected && sev.index >= 0 && sev.index < len(s.modal_sel_options) {
			set_status(s, "Selected rollout: %s.", s.modal_sel_options[sev.index].text)
		}
		return true
	}
	if sev, ok := controls.select_activate(&s.sel, id); ok {
		if sev.kind == .Opened {
			s.combo.open = false
		} else if sev.kind == .Selected && sev.index >= 0 && sev.index < len(s.sel_options) {
			set_status(s, "Selected environment: %s.", s.sel_options[sev.index].text)
		}
		return true
	}
	if cev, ok := controls.combobox_activate(&s.combo, id, s.combo_options); ok {
		if cev.kind == .Opened {
			s.sel.open = false
		} else if cev.kind == .Selected && cev.index >= 0 && cev.index < len(s.combo_options) {
			set_status(s, "Picked service: %s.", s.combo_options[cev.index].text)
		}
		return true
	}
	if ev, ok := controls.activate(&s.ui, id); ok {
		return apply_control_event(s, ev)
	}
	return false
}

on_key :: proc(user_data: rawptr, k: sdlhost.Key, mods: sdlhost.Key_Mods, repeat: bool) -> bool {
	_ = repeat
	s := (^Kit_App)(user_data)
	focused := sdlhost.current_focused_button()
	// Open popups consume navigation and Escape before enclosing dialogs.
	if sev, ok := controls.select_key(&s.modal_sel, k, mods, focused); ok {
		if sev.kind == .Selected && sev.index >= 0 && sev.index < len(s.modal_sel_options) {
			set_status(s, "Selected rollout: %s.", s.modal_sel_options[sev.index].text)
		}
		return true
	}
	if sev, ok := controls.select_key(&s.sel, k, mods, focused); ok {
		if sev.kind == .Selected && sev.index >= 0 && sev.index < len(s.sel_options) {
			set_status(s, "Selected environment: %s.", s.sel_options[sev.index].text)
		}
		return true
	}
	if cev, ok := controls.combobox_key(&s.combo, k, mods, focused, s.combo_options); ok {
		if cev.kind == .Selected && cev.index >= 0 && cev.index < len(s.combo_options) {
			set_status(s, "Picked service: %s.", s.combo_options[cev.index].text)
		}
		return true
	}
	if controls.split_view_key(&s.split, k, mods, focused) {
		set_status(s, "Split resized to %d px.", int(s.split.size + 0.5))
		return true
	}
	if ev, ok := controls.key(&s.ui, k, mods, focused); ok {
		return apply_control_event(s, ev)
	}
	return false
}

on_action :: proc(user_data: rawptr, inv: sdlhost.Action_Invocation) -> bool {
	s := (^Kit_App)(user_data)
	if cev, ok := controls.combobox_action(&s.combo, inv, s.combo_options); ok {
		if cev.kind == .Selected && cev.index >= 0 && cev.index < len(s.combo_options) {
			set_status(s, "Picked service: %s.", s.combo_options[cev.index].text)
		}
		return true
	}
	if ev, ok := controls.dialog_action(&s.ui, inv); ok {
		return apply_control_event(s, ev)
	}
	return false
}

on_pointer :: proc(user_data: rawptr, ev: sdlhost.Pointer_Event) -> bool {
	s := (^Kit_App)(user_data)
	changed := false
	if _, ok := controls.select_pointer(&s.modal_sel, ev); ok {
		changed = true
	}
	if _, ok := controls.select_pointer(&s.sel, ev); ok {
		changed = true
	}
	if _, ok := controls.combobox_pointer(&s.combo, ev); ok {
		changed = true
	}
	if controls.split_view_pointer(&s.split, ev) {
		changed = true
	}
	return changed
}

on_hover_change :: proc(user_data: rawptr, change: sdlhost.Hover_Change) -> bool {
	s := (^Kit_App)(user_data)
	changed := false
	if controls.toast_hover(&s.toasts, change) {
		changed = true
	}
	if controls.split_view_hover(&s.split, change) {
		changed = true
	}
	return changed
}

on_focus_change :: proc(user_data: rawptr, change: sdlhost.Focus_Change) -> bool {
	s := (^Kit_App)(user_data)
	if ev, ok := controls.focus_changed(&s.ui, change); ok {
		return apply_control_event(s, ev)
	}
	return false
}

on_text_commit :: proc(user_data: rawptr, id: dagda.Object_Id, new_text: string) -> bool {
	s := (^Kit_App)(user_data)
	if id == ID_COMBO {
		s.sel.open = false
		return controls.combobox_set_query(&s.combo, new_text, s.combo_options)
	}
	return false
}

on_text_selection :: proc(user_data: rawptr, sel: sdlhost.Text_Selection) -> bool {
	s := (^Kit_App)(user_data)
	if controls.combobox_text_selection(&s.combo, sel, s.combo_options) {
		s.sel.open = false
		return true
	}
	return false
}

pointer_shape :: proc(user_data: rawptr, ev: sdlhost.Hover_Event) -> sdlhost.Pointer_Shape {
	s := (^Kit_App)(user_data)
	return controls.split_view_cursor(&s.split, ev)
}

main :: proc() {
	scheme := controls.Scheme.Light
	show_toast_on_start := false
	show_modal_on_start := false
	show_nonmodal_on_start := false
	show_combo_on_start := false
	filtered := make([dynamic]string)
	defer delete(filtered)
	for i := 1; i < len(os.args); i += 1 {
		arg := os.args[i]
		if arg == "--theme" && i + 1 < len(os.args) {
			i += 1
			if os.args[i] == "dark" {
				scheme = .Dark
			} else if os.args[i] == "light" {
				scheme = .Light
			} else {
				fmt.eprintln("unknown --theme (expected light or dark)")
				os.exit(2)
			}
		} else if arg == "--demo-toast" {
			show_toast_on_start = true
		} else if arg == "--demo-modal" {
			show_modal_on_start = true
		} else if arg == "--demo-nonmodal" {
			show_nonmodal_on_start = true
		} else if arg == "--demo-combo" {
			show_combo_on_start = true
		} else {
			append(&filtered, arg)
		}
	}
	opts, ok := sdlhost.parse_cli_args(filtered[:])
	if !ok {
		fmt.eprintln("usage: kit [--theme light|dark] [--demo-toast] [--demo-modal] [--demo-nonmodal] [--demo-combo] [sdlhost flags...]")
		os.exit(2)
	}

	s := new(Kit_App)
	defer {
		kit_destroy(s)
		free(s)
	}
	if !kit_init(s, scheme) {
		os.exit(1)
	}
	if show_toast_on_start {
		_ = controls.toast_push(&s.toasts, "Saved changes", "Configuration updated cleanly.", .Success, duration_ms = 0, action_label = "Undo", action_id = ID_TOAST_UNDO)
		_ = controls.toast_push(&s.toasts, "High latency", "EU-West gateway exceeded 250 ms.", .Warning, duration_ms = 0)
	}
	if show_modal_on_start {
		controls.dialog_open(&s.modal_dlg, modal = true)
	}
	if show_nonmodal_on_start {
		controls.dialog_open(&s.nonmodal_dlg, modal = false)
	}
	if show_combo_on_start {
		controls.combobox_set_selected(&s.combo, s.combo_options[2])
		s.combo.open = true
	}

	actions := controls.combobox_actions()
	app := sdlhost.App{
		title             = "Dagda — Component Kit",
		width             = WINDOW_W,
		height            = WINDOW_H,
		user_data         = s,
		canvas            = build_canvas,
		handle            = handle,
		on_key            = on_key,
		on_action         = on_action,
		on_pointer        = on_pointer,
		on_hover_change   = on_hover_change,
		on_focus_change   = on_focus_change,
		on_text_selection = on_text_selection,
		pointer_shape     = pointer_shape,
		text_edit         = {on_commit = on_text_commit},
		actions           = actions[:],
		key_contexts      = s.key_contexts[:],
		keymap            = controls.COMBOBOX_KEYMAP,
	}
	controls.attach(&s.ui, &app)
	code := sdlhost.run(app, opts)
	if code != 0 {
		os.exit(code)
	}
}
