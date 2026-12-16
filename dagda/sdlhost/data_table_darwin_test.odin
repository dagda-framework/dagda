#+test
#+build darwin
package sdlhost

import "core:testing"
import NS "core:sys/darwin/Foundation"

@(test)
test_table_ax_roles :: proc(t: ^testing.T) {
	cases := []struct {role: Accessibility_Role, ax: ^NS.String} {
		{.Table, NS.AT("AXTable")},
		{.Column_Header, NS.AT("AXButton")},
		{.Row, NS.AT("AXRow")},
		{.Cell, NS.AT("AXCell")},
	}
	for item in cases {
		n := A11y_Model_Node{key={kind=.Element}, node={role=item.role}}
		testing.expect(t, ns_equal(role_string(mac_role(&n)), (^NS.Object)(item.ax)))
	}
}
