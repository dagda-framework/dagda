package installer_ui

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "dagda:dagda"
import "dagda:dagda/controls"
import "dagda:dagda/i18n"
import "dagda:dagda/sdlhost"

WINDOW_WIDTH :: 520
WINDOW_HEIGHT :: 360
ICON_SIZE :: f32(96)

// Stable element IDs and roles (#427).
ICON_ID :: dagda.Object_Id(1)
TITLE_ID :: dagda.Object_Id(2)
VERSION_ID :: dagda.Object_Id(3)
PUBLISHER_ID :: dagda.Object_Id(4)
INSTALL_ID :: dagda.Object_Id(5)
PROGRESS_ID :: dagda.Object_Id(6)
STATUS_ID :: dagda.Object_Id(7)
OPEN_ID :: dagda.Object_Id(8)
CLOSE_ID :: dagda.Object_Id(9)
RETRY_ID :: dagda.Object_Id(10)
NOTICE_ID :: dagda.Object_Id(11)

// Non-interactive visual accents.
PROGRESS_FILL_ID :: dagda.Object_Id(101)
STATUS_CARD_ID :: dagda.Object_Id(102)

// Padding ID for unused slots in fixed host tables.
UNUSED_ID :: dagda.Object_Id(0xDA6D_1000_FFFF_FFFF)

ICON_IMAGE_ID :: u64(1)

MAX_ELEMENTS :: 16
MAX_GRAPHICS :: 8
MAX_LABEL_STYLES :: 8
MAX_BUTTON_STYLES :: 4
MAX_A11Y :: 16

EN_CATALOGUE :: #load("locales/en.json", string)

Installer_App :: struct {
	engine:       Engine,
	meta:         Metadata,
	bundle:       i18n.Bundle,
	locale:       string,
	handle:       sdlhost.Rebuild_Handle,

	// Theme state derived from the default Dagda skin + system appearance.
	palette:      dagda.Palette,

	// Per-frame formatted text arena (reset on every canvas build).
	frame_text:   virtual.Arena,
	err_buf:      [512]u8,
	log_buf:      [512]u8,

	// Fixed-capacity borrowed host tables.
	images:        [1]sdlhost.Image_Source,
	wrap_targets:  [2]dagda.Object_Id,
	elements:      [MAX_ELEMENTS]dagda.Canvas_Element,
	graphics:      [MAX_GRAPHICS]sdlhost.Graphic,
	label_styles:  [MAX_LABEL_STYLES]dagda.Label_Style_Entry,
	button_styles: [MAX_BUTTON_STYLES]dagda.Button_Style_Entry,
	a11y:          [MAX_A11Y]sdlhost.Accessibility_Node,

	n_elements:      int,
	n_graphics:      int,
	n_label_styles:  int,
	n_button_styles: int,
	n_a11y:          int,
}

format_bytes :: proc(n: i64, allocator := context.temp_allocator) -> string {
	if n < 0 {
		return "0 B"
	}
	if n < 1024 {
		return fmt.aprintf("%d B", n, allocator = allocator)
	}
	kb := f64(n) / 1024.0
	if kb < 1024.0 {
		return fmt.aprintf("%.1f KB", kb, allocator = allocator)
	}
	mb := kb / 1024.0
	if mb < 1024.0 {
		return fmt.aprintf("%.1f MB", mb, allocator = allocator)
	}
	gb := mb / 1024.0
	return fmt.aprintf("%.2f GB", gb, allocator = allocator)
}

@(private = "file")
make_button_style :: proc(t: controls.Tokens, primary: bool) -> dagda.Button_Style {
	s := dagda.Button_Style{
		corner_radius = controls.px(t, t.radius),
		font_size     = controls.px(t, t.font_body),
	}
	if primary {
		s.fill = t.accent
		s.hover = t.accent_hover
		s.pressed = t.accent_pressed
		s.border = t.accent
		s.text = t.text_on_accent
	} else {
		s.fill = t.control
		s.hover = t.control_hover
		s.pressed = t.control_pressed
		s.border = t.border
		s.text = t.text
	}
	return s
}

@(private = "file")
app_reset_frame :: proc(a: ^Installer_App) {
	a.n_elements = 0
	a.n_graphics = 0
	a.n_label_styles = 0
	a.n_button_styles = 0
	a.n_a11y = 0
}

@(private = "file")
app_pad_tables :: proc(a: ^Installer_App) {
	for &g in a.graphics[a.n_graphics:] { g = {id = UNUSED_ID} }
	for &s in a.label_styles[a.n_label_styles:] { s = {id = UNUSED_ID} }
	for &s in a.button_styles[a.n_button_styles:] { s = {id = UNUSED_ID} }
	for &n in a.a11y[a.n_a11y:] { n = {id = UNUSED_ID} }
}

@(private = "file")
push_element :: proc(a: ^Installer_App, el: dagda.Canvas_Element) {
	if a.n_elements < len(a.elements) {
		a.elements[a.n_elements] = el
		a.n_elements += 1
	}
}

@(private = "file")
push_graphic :: proc(a: ^Installer_App, g: sdlhost.Graphic) {
	if a.n_graphics < len(a.graphics) {
		a.graphics[a.n_graphics] = g
		a.n_graphics += 1
	}
}

@(private = "file")
push_label :: proc(
	a: ^Installer_App,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	text: string,
	color: dagda.Color,
	font_size: f32,
	align := dagda.Label_H_Align.Center,
	valign := dagda.Label_V_Align.Middle,
	inset: f32 = 4,
) {
	push_element(a, {
		info   = {id = id, role = role},
		kind   = .Label,
		text   = text,
		bounds = bounds,
	})
	if a.n_label_styles < len(a.label_styles) {
		a.label_styles[a.n_label_styles] = {
			id = id,
			style = {
				box       = .None,
				color     = color,
				font_size = font_size,
				align     = align,
				valign    = valign,
				inset     = inset,
			},
		}
		a.n_label_styles += 1
	}
}

@(private = "file")
push_button :: proc(
	a: ^Installer_App,
	t: controls.Tokens,
	id: dagda.Object_Id,
	role: string,
	bounds: dagda.Rect,
	text: string,
	primary: bool,
) {
	push_element(a, {
		info   = {id = id, role = role},
		kind   = .Button,
		text   = text,
		bounds = bounds,
	})
	if a.n_button_styles < len(a.button_styles) {
		a.button_styles[a.n_button_styles] = {
			id    = id,
			style = make_button_style(t, primary),
		}
		a.n_button_styles += 1
	}
}

@(private = "file")
push_a11y :: proc(a: ^Installer_App, node: sdlhost.Accessibility_Node) {
	if a.n_a11y < len(a.a11y) {
		a.a11y[a.n_a11y] = node
		a.n_a11y += 1
	}
}

@(private = "file")
tr :: proc(a: ^Installer_App, id: string, args: []i18n.Arg = nil) -> string {
	tag := len(a.locale) > 0 ? a.locale : "en"
	return i18n.tr(&a.bundle, tag, id, args)
}

@(private = "file")
version_line_text :: proc(a: ^Installer_App) -> string {
	switch a.meta.mode {
	case .Upgrade:
		args := [?]i18n.Arg{
			{"name", a.meta.app_name},
			{"from", a.meta.installed_version},
			{"to", a.meta.version},
		}
		return tr(a, i18n.key("installer.upgrade_title"), args[:])
	case .Reinstall:
		args := [?]i18n.Arg{{"version", a.meta.version}}
		return tr(a, i18n.key("installer.reinstall_subtitle"), args[:])
	case .Install, .Already_Newer:
		args := [?]i18n.Arg{{"version", a.meta.version}}
		return tr(a, i18n.key("installer.version"), args[:])
	}
	return ""
}

@(private = "file")
install_button_text :: proc(a: ^Installer_App) -> string {
	switch a.meta.mode {
	case .Upgrade:
		return tr(a, i18n.key("installer.action.update"))
	case .Reinstall:
		return tr(a, i18n.key("installer.action.reinstall"))
	case .Install, .Already_Newer:
		return tr(a, i18n.key("installer.action.install"))
	}
	return tr(a, i18n.key("installer.action.install"))
}

app_canvas :: proc(user_data: rawptr) -> dagda.Canvas {
	a := (^Installer_App)(user_data)
	virtual.arena_free_all(&a.frame_text)
	context.temp_allocator = virtual.arena_allocator(&a.frame_text)

	app_reset_frame(a)

	appearance := sdlhost.system_appearance()
	if len(a.locale) == 0 {
		a.locale = i18n.choose(&a.bundle, {appearance.locale})
	}
	scheme := controls.scheme_for(appearance)
	t := controls.tokens(scheme, scale = 1, high_contrast = appearance.contrast == .High)
	a.palette = controls.palette_of(t)

	vp, has_vp := sdlhost.current_viewport()
	size := has_vp ? vp : dagda.Size{WINDOW_WIDTH, WINDOW_HEIGHT}
	w := size.width

	snap := a.engine.snapshot(a.engine.user_data, a.err_buf[:], a.log_buf[:])

	// 1. App icon (96x96 centered at top).
	icon_x := (w - ICON_SIZE) * 0.5
	icon_rect := dagda.Rect{x = icon_x, y = 28, width = ICON_SIZE, height = ICON_SIZE}
	shadow_color := scheme == .Light ? dagda.Color{15, 23, 42, 34} : dagda.Color{0, 0, 0, 96}
	if len(a.meta.icon.bytes) > 0 && a.meta.icon.format != .None {
		push_element(a, {
			info   = {id = ICON_ID, role = "installer.icon"},
			kind   = .Image,
			bounds = icon_rect,
		})
		push_graphic(a, {
			id        = ICON_ID,
			image_id  = ICON_IMAGE_ID,
			image_fit = .Fit,
			shadow    = {offset = {0, 4}, blur = 12, color = shadow_color},
		})
	} else {
		push_element(a, {
			info   = {id = ICON_ID, role = "installer.icon"},
			kind   = .Rectangle,
			bounds = icon_rect,
		})
		push_graphic(a, {
			id            = ICON_ID,
			fill          = t.accent,
			corner_radius = 20,
			shadow        = {offset = {0, 4}, blur = 12, color = shadow_color},
		})
	}
	push_a11y(a, {id = ICON_ID, role = .Auto, name = a.meta.app_name})

	// 2. App title, version/mode subtitle, and publisher.
	push_label(a, TITLE_ID, "installer.title", {x = 32, y = 136, width = w - 64, height = 30}, a.meta.app_name, t.text, 21)
	push_a11y(a, {id = TITLE_ID, role = .Heading, level = 1})

	ver_text := version_line_text(a)
	ver_color := a.meta.mode == .Upgrade ? t.text : t.text_muted
	push_label(a, VERSION_ID, "installer.version", {x = 32, y = 168, width = w - 64, height = 22}, ver_text, ver_color, 14)

	pub_text := len(a.meta.publisher) > 0 ? a.meta.publisher : tr(a, i18n.key("installer.publisher_unverified"))
	push_label(a, PUBLISHER_ID, "installer.publisher", {x = 32, y = 192, width = w - 64, height = 20}, pub_text, t.text_muted, 13)

	// 3. State-specific middle region + bottom action row.
	btn_y := f32(296)
	btn_h := f32(36)

	switch snap.state {
	case .Ready:
		if a.meta.machine_wide_copy {
			notice_args := [?]i18n.Arg{{"name", a.meta.app_name}}
			push_label(a, NOTICE_ID, "installer.notice", {x = 32, y = 224, width = w - 64, height = 44}, tr(a, i18n.key("installer.notice.machine_wide"), notice_args[:]), t.text_muted, 13)
		}
		btn_w := f32(164)
		push_button(a, t, INSTALL_ID, "installer.install", {x = (w - btn_w) * 0.5, y = btn_y, width = btn_w, height = btn_h}, install_button_text(a), true)

	case .Installing:
		track_w := f32(360)
		track_h := f32(8)
		track_x := (w - track_w) * 0.5
		track_y := f32(246)
		push_element(a, {
			info   = {id = PROGRESS_ID, role = "installer.progress"},
			kind   = .Rectangle,
			bounds = {x = track_x, y = track_y, width = track_w, height = track_h},
		})
		push_graphic(a, {
			id            = PROGRESS_ID,
			fill          = t.surface_sunken,
			stroke        = t.border,
			stroke_width  = 1,
			corner_radius = 4,
		})

		pct := 0
		frac := f32(0)
		if snap.bytes_total > 0 {
			clamped := clamp(snap.bytes_done, 0, snap.bytes_total)
			pct = int(clamped * 100 / snap.bytes_total)
			frac = f32(f64(clamped) / f64(snap.bytes_total))
		}
		if frac > 0 {
			fill_w := max(track_h, track_w * frac)
			push_element(a, {
				info   = {id = PROGRESS_FILL_ID, role = "installer.progress.fill"},
				kind   = .Rectangle,
				bounds = {x = track_x, y = track_y, width = fill_w, height = track_h},
			})
			push_graphic(a, {
				id            = PROGRESS_FILL_ID,
				fill          = t.accent,
				corner_radius = 4,
			})
		}

		status_str: string
		if snap.bytes_total > 0 {
			args := [?]i18n.Arg{
				{"percent", fmt.tprintf("%d", pct)},
				{"done", format_bytes(snap.bytes_done)},
				{"total", format_bytes(snap.bytes_total)},
			}
			status_str = tr(a, i18n.key("installer.status.installing"), args[:])
		} else {
			status_str = tr(a, i18n.key("installer.status.installing_starting"))
		}
		push_label(a, STATUS_ID, "installer.status", {x = 32, y = 264, width = w - 64, height = 22}, status_str, t.text_muted, 13)
		push_a11y(a, {id = PROGRESS_ID, role = .Label, name = status_str})

	case .Waiting_For_App:
		card_w := f32(416)
		card_x := (w - card_w) * 0.5
		push_element(a, {
			info   = {id = STATUS_CARD_ID, role = "installer.status.card"},
			kind   = .Rectangle,
			bounds = {x = card_x, y = 230, width = card_w, height = 44},
		})
		push_graphic(a, {
			id            = STATUS_CARD_ID,
			fill          = t.surface,
			stroke        = t.border,
			stroke_width  = 1,
			corner_radius = 8,
		})
		args := [?]i18n.Arg{{"name", a.meta.app_name}}
		wait_str := tr(a, i18n.key("installer.status.waiting"), args[:])
		push_label(a, STATUS_ID, "installer.status", {x = card_x + 12, y = 234, width = card_w - 24, height = 36}, wait_str, t.text, 13.5)

		gap := f32(12)
		close_w := f32(112)
		retry_w := f32(112)
		row_x := (w - (close_w + gap + retry_w)) * 0.5
		push_button(a, t, CLOSE_ID, "installer.close", {x = row_x, y = btn_y, width = close_w, height = btn_h}, tr(a, i18n.key("installer.action.close")), false)
		push_button(a, t, RETRY_ID, "installer.retry", {x = row_x + close_w + gap, y = btn_y, width = retry_w, height = btn_h}, tr(a, i18n.key("installer.action.retry")), true)

	case .Done:
		done_str: string
		if a.meta.mode == .Upgrade {
			args := [?]i18n.Arg{{"name", a.meta.app_name}, {"version", a.meta.version}}
			done_str = tr(a, i18n.key("installer.status.done_upgrade"), args[:])
		} else {
			args := [?]i18n.Arg{{"name", a.meta.app_name}}
			done_str = tr(a, i18n.key("installer.status.done"), args[:])
		}
		push_label(a, STATUS_ID, "installer.status", {x = 32, y = 240, width = w - 64, height = 24}, done_str, t.text, 14)

		open_args := [?]i18n.Arg{{"name", a.meta.app_name}}
		open_label := tr(a, i18n.key("installer.action.open"), open_args[:])
		gap := f32(12)
		close_w := f32(104)
		open_w := f32(180)
		row_x := (w - (close_w + gap + open_w)) * 0.5
		push_button(a, t, CLOSE_ID, "installer.close", {x = row_x, y = btn_y, width = close_w, height = btn_h}, tr(a, i18n.key("installer.action.close")), false)
		push_button(a, t, OPEN_ID, "installer.open", {x = row_x + close_w + gap, y = btn_y, width = open_w, height = btn_h}, open_label, true)

	case .Failed:
		card_w := f32(456)
		card_x := (w - card_w) * 0.5
		push_element(a, {
			info   = {id = STATUS_CARD_ID, role = "installer.status.card"},
			kind   = .Rectangle,
			bounds = {x = card_x, y = 216, width = card_w, height = 70},
		})
		push_graphic(a, {
			id            = STATUS_CARD_ID,
			fill          = t.surface,
			stroke        = t.border,
			stroke_width  = 1,
			corner_radius = 8,
		})
		err_msg := len(snap.error_text) > 0 ? snap.error_text : tr(a, i18n.key("installer.status.failed_generic"))
		fail_str: string
		if len(snap.log_path) > 0 {
			args := [?]i18n.Arg{{"error", err_msg}, {"log", snap.log_path}}
			fail_str = tr(a, i18n.key("installer.status.failed_with_log"), args[:])
		} else {
			args := [?]i18n.Arg{{"error", err_msg}}
			fail_str = tr(a, i18n.key("installer.status.failed"), args[:])
		}
		push_label(a, STATUS_ID, "installer.status", {x = card_x + 12, y = 220, width = card_w - 24, height = 62}, fail_str, t.danger, 12.5, .Center, .Middle, 8)

		gap := f32(12)
		close_w := f32(112)
		retry_w := f32(112)
		row_x := (w - (close_w + gap + retry_w)) * 0.5
		push_button(a, t, CLOSE_ID, "installer.close", {x = row_x, y = btn_y, width = close_w, height = btn_h}, tr(a, i18n.key("installer.action.close")), false)
		push_button(a, t, RETRY_ID, "installer.retry", {x = row_x + close_w + gap, y = btn_y, width = retry_w, height = btn_h}, tr(a, i18n.key("installer.action.retry")), true)

	case .Already_Newer:
		installed := len(a.meta.installed_version) > 0 ? a.meta.installed_version : a.meta.version
		args := [?]i18n.Arg{{"name", a.meta.app_name}, {"installed", installed}}
		newer_str := tr(a, i18n.key("installer.status.already_newer"), args[:])
		push_label(a, STATUS_ID, "installer.status", {x = 32, y = 240, width = w - 64, height = 24}, newer_str, t.text, 14)

		btn_w := f32(140)
		push_button(a, t, CLOSE_ID, "installer.close", {x = (w - btn_w) * 0.5, y = btn_y, width = btn_w, height = btn_h}, tr(a, i18n.key("installer.action.close")), true)
	}

	app_pad_tables(a)
	return dagda.Canvas{
		size     = size,
		elements = a.elements[:a.n_elements],
	}
}

// One handler: window clicks, keyboard Enter/Space, and driver invoke all reach here.
app_handle :: proc(user_data: rawptr, id: dagda.Object_Id, action: dagda.Action) -> bool {
	if action != .Activate {
		return false
	}
	a := (^Installer_App)(user_data)
	switch id {
	case INSTALL_ID:
		return a.engine.install(a.engine.user_data)
	case RETRY_ID:
		return a.engine.retry(a.engine.user_data)
	case OPEN_ID:
		return a.engine.open_app(a.engine.user_data)
	case CLOSE_ID:
		_ = sdlhost.request_close(a.handle)
		return true
	}
	return false
}

app_ready :: proc(user_data: rawptr, handle: sdlhost.Rebuild_Handle) {
	a := (^Installer_App)(user_data)
	a.handle = handle
	if a.engine.set_rebuild_handle != nil {
		a.engine.set_rebuild_handle(a.engine.user_data, handle)
	}
}

app_appearance :: proc(user_data: rawptr, appearance: dagda.System_Appearance) {
	a := (^Installer_App)(user_data)
	a.locale = i18n.choose(&a.bundle, {appearance.locale})
}

app_supports_locale :: proc(user_data: rawptr, tag: string) -> bool {
	a := (^Installer_App)(user_data)
	_, ok := i18n.match(&a.bundle, {tag})
	return ok
}

@(private = "file")
icon_image_source :: proc(icon: Icon) -> sdlhost.Image_Source {
	if len(icon.bytes) == 0 || icon.format == .None {
		return {}
	}
	src := sdlhost.Image_Source{
		id       = ICON_IMAGE_ID,
		width    = icon.width,
		height   = icon.height,
		bytes    = icon.bytes,
		scale    = icon.scale,
		sampling = .Smooth,
	}
	switch icon.format {
	case .None: return {}
	case .RGBA: src.format = .RGBA
	case .PNG:  src.format = .PNG
	case .SVG:  src.format = .SVG
	}
	return src
}

main :: proc() {
	demo_state := Demo_State.Ready
	demo_step_ms := DEMO_DEFAULT_STEP_MS
	real: Real_Options

	host_args := make([dynamic]string)
	defer delete(host_args)

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		switch {
		// Real install, passed by setup.exe (tools/dagda-setup).
		case arg == "--payload" && i + 1 < len(args):
			i += 1
			real.payload = args[i]
		case arg == "--dir" && i + 1 < len(args):
			i += 1
			real.install_dir = args[i]
		case arg == "--log" && i + 1 < len(args):
			i += 1
			real.log_path = args[i]
		case arg == "--allow-downgrade":
			real.allow_downgrade = true
		case arg == "--wait-pid" && i + 1 < len(args):
			i += 1
			v, ok := strconv.parse_uint(args[i])
			if !ok {
				fmt.eprintfln("dagda-setup-ui: --wait-pid must be a process id")
				os.exit(2)
			}
			real.wait_pid = u32(v)
		case arg == "--demo-state" && i + 1 < len(args):
			i += 1
			parsed, ok := parse_demo_state(args[i])
			if !ok {
				fmt.eprintfln(
					"dagda-setup-ui: unknown --demo-state %q (expected ready, upgrade, reinstall, unverified, installing, waiting, done, failed, already-newer, or machine-wide)",
					args[i],
				)
				os.exit(2)
			}
			demo_state = parsed
		case arg == "--demo-step-ms" && i + 1 < len(args):
			i += 1
			v, ok := strconv.parse_int(args[i])
			if !ok || v <= 0 {
				fmt.eprintfln("dagda-setup-ui: --demo-step-ms must be a positive integer")
				os.exit(2)
			}
			demo_step_ms = v
		case:
			append(&host_args, arg)
		}
	}

	opts, ok := sdlhost.parse_cli_args(host_args[:])
	if !ok {
		fmt.eprintln("usage: dagda-setup-ui [--payload <setup.exe> [--dir D] [--log F] [--wait-pid P] [--allow-downgrade]] [--demo-state <state>] [--demo-step-ms <ms>] [host options]")
		os.exit(2)
	}

	// Without --payload the window runs on the fake engine, for screenshots
	// and tests.
	fe: ^Fake_Engine
	re: ^Real_Engine
	defer {
		if fe != nil { fake_engine_destroy(fe); free(fe) }
		if re != nil { real_engine_destroy(re); free(re) }
	}

	a := new(Installer_App)
	defer free(a)
	if len(real.payload) > 0 {
		re = new(Real_Engine)
		real_engine_init(re, real)
		a.engine = real_engine_interface(re)
	} else {
		fe = new(Fake_Engine)
		fake_engine_init(fe, demo_state, demo_step_ms)
		a.engine = fake_engine_interface(fe)
	}
	a.meta = a.engine.metadata(a.engine.user_data)
	a.bundle = i18n.Bundle{source = "en", development = ODIN_DEBUG}
	defer i18n.destroy(&a.bundle)
	if !i18n.load(&a.bundle, "en", EN_CATALOGUE) {
		fmt.eprintln("dagda-setup-ui: failed to load en locale catalogue")
		os.exit(1)
	}
	if virtual.arena_init_growing(&a.frame_text) != nil {
		fmt.eprintln("dagda-setup-ui: out of memory")
		os.exit(1)
	}
	defer virtual.arena_destroy(&a.frame_text)

	a.images[0] = icon_image_source(a.meta.icon)
	a.wrap_targets[0] = STATUS_ID
	a.wrap_targets[1] = NOTICE_ID
	app_pad_tables(a)

	title_args := [?]i18n.Arg{{"name", a.meta.app_name}}
	window_title := i18n.tr(&a.bundle, "en", i18n.key("installer.window_title"), title_args[:])

	app := sdlhost.App{
		title               = window_title,
		width               = WINDOW_WIDTH,
		height              = WINDOW_HEIGHT,
		fixed_size          = true,
		user_data           = a,
		canvas              = app_canvas,
		handle              = app_handle,
		on_ready            = app_ready,
		on_appearance       = app_appearance,
		supports_locale     = app_supports_locale,
		images              = a.images[:],
		wrap_text_targets   = a.wrap_targets[:],
		graphics            = a.graphics[:],
		label_styles        = a.label_styles[:],
		button_styles       = a.button_styles[:],
		accessibility_nodes = a.a11y[:],
		palette             = &a.palette,
	}

	code := sdlhost.run(app, opts)
	if a.engine.close != nil {
		a.engine.close(a.engine.user_data)
	}
	if code == 0 && re != nil && len(opts.snap_path) == 0 && len(opts.tree_path) == 0 {
		// setup.exe returns this, so scripts see the install result. A
		// --snap or --tree run renders one frame and still exits 0.
		code = real_engine_exit_code(re)
	}
	if code != 0 {
		os.exit(code)
	}
}
