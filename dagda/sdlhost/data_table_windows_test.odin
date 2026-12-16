#+test
#+build windows
package sdlhost

import "core:testing"

@(test)
test_table_uia_roles :: proc(t: ^testing.T) {
	cases := []struct {role: Accessibility_Role, control_type: i32, aria: string} {
		{.Table, 50036, "table"},
		{.Column_Header, 50035, "columnheader"},
		{.Row, 50029, "row"},
		{.Cell, 50029, "cell"},
	}
	for item in cases {
		role := win_a11y_map_role(item.role)
		testing.expect_value(t, win_a11y_control_type(role, {}), item.control_type)
		testing.expect_value(t, win_a11y_aria_role(role, {}), item.aria)
	}
}
