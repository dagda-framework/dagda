#+test
package controls

import "core:testing"
import "dagda:dagda"
import "dagda:dagda/sdlhost"

@(test)
test_controls_text_input_masked :: proc(t: ^testing.T) {
	ui: Ui
	testing.expect(t, ui_init(&ui, .Dark))
	defer ui_destroy(&ui)

	app: sdlhost.App
	attach(&ui, &app)
	testing.expect(t, len(app.masked_fields) == len(ui.masked_fields))

	ui_begin(&ui, {400, 300})
	text_input(&ui, {id = 10, role = "form.user"}, {20, 20, 300, 70}, "Username", "alice")
	text_input(&ui, {id = 20, role = "form.pass"}, {20, 110, 300, 70}, "Password", "secret", masked = true, revealed = false)
	_ = ui_end(&ui)

	testing.expect_value(t, ui.n_masked_fields, 1)
	testing.expect_value(t, ui.masked_fields[0], dagda.Masked_Field{id = 20, revealed = false})
	testing.expect_value(t, ui.masked_fields[1].id, ui.reserved_id)

	// Reveal toggle on rebuild updates entry in place.
	ui_begin(&ui, {400, 300})
	text_input(&ui, {id = 10, role = "form.user"}, {20, 20, 300, 70}, "Username", "alice")
	text_input(&ui, {id = 20, role = "form.pass"}, {20, 110, 300, 70}, "Password", "secret", masked = true, revealed = true)
	_ = ui_end(&ui)

	testing.expect_value(t, ui.n_masked_fields, 1)
	testing.expect_value(t, ui.masked_fields[0], dagda.Masked_Field{id = 20, revealed = true})
}
