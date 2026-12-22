#+test
package controls

import "core:testing"
import "dagda:dagda"
import "dagda:dagda/icons"

@(test)
test_icon_controls_skin_tinting_and_states :: proc(t: ^testing.T) {
	ui := new(Ui)
	defer free(ui)
	testing.expect(t, ui_init(ui, .Light))
	defer ui_destroy(ui)

	light_t := tokens(.Light)
	dark_t := tokens(.Dark)

	// Skin tones resolve distinctly in both light and dark schemes, and adapt on hover/disabled.
	testing.expect_value(t, icon_color(light_t, .Text), light_t.text)
	testing.expect_value(t, icon_color(light_t, .Muted), light_t.text_muted)
	testing.expect_value(t, icon_color(light_t, .Accent), light_t.accent)
	testing.expect_value(t, icon_color(light_t, .Danger), light_t.danger)
	testing.expect(t, icon_color(light_t, .Text, hovered = true) != icon_color(light_t, .Text))
	testing.expect(t, icon_color(light_t, .Text, disabled = true).a < 255)
	testing.expect(t, icon_color(light_t, .Text) != icon_color(dark_t, .Text))

	// Build standalone icon, by-name icon, icon_button, and toolbar_icon_button.
	ui_begin(ui, {640, 200})
	tb := toolbar_begin(ui, {id = 10, role = "toolbar"}, {8, 8, 624, 40})
	_, ok_save := toolbar_icon_button(ui, &tb, {id = 11, role = "tb.save"}, .Save, "Save", tone = .Accent)
	_, ok_del := toolbar_icon_button(ui, &tb, {id = 12, role = "tb.delete"}, .Trash, "", tone = .Danger, disabled = true)
	toolbar_end(ui, &tb)
	testing.expect(t, ok_save && ok_del)

	icon(ui, 20, {16, 70, 24, 24}, .Bell, tone = .Accent, role = "status.bell")
	testing.expect(t, icon_by_name(ui, 21, {52, 70, 24, 24}, "search", tone = .Muted, role = "status.search"))
	testing.expect(t, !icon_by_name(ui, 22, {88, 70, 24, 24}, "no-such-icon"))
	icon_button(ui, {id = 30, role = "btn.download"}, {16, 110, 140, 36}, .Download, "Export", variant = .Standard, tone = .Accent)
	_ = ui_end(ui)
	testing.expect(t, !ui.overflow)

	// Verify graphic image_id & tint for standalone icons.
	found_bell := false
	for g in ui.graphics[:ui.n_graphics] {
		if g.id == 20 {
			found_bell = true
			testing.expect_value(t, g.image_id, icons.image_id(.Bell))
			testing.expect_value(t, g.image_tint, light_t.accent)
		}
	}
	testing.expect(t, found_bell)

	// Verify button style carries icon_image_id, hover tint, and disabled tint.
	found_btn := false
	for bs in ui.button_styles[:ui.n_button_styles] {
		if bs.id == 11 {
			found_btn = true
			testing.expect_value(t, bs.style.icon_image_id, icons.image_id(.Save))
			testing.expect_value(t, bs.style.icon_tint.?, light_t.accent)
			testing.expect_value(t, bs.style.icon_hover_tint.?, light_t.accent_hover)
			testing.expect(t, bs.style.icon_disabled_tint != nil)
		}
	}
	testing.expect(t, found_btn)
}
