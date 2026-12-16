#+test
package driver

import "core:strings"
import "core:testing"
import "dagda:dagda"

@(test)
test_write_data_table :: proc(t: ^testing.T) {
	tables := [1]dagda.Data_Table_Info{{id = 42, row_count = 100000, column_count = 3, sort_column = 17, sort = .Descending}}
	defer delete(tables[0].selected)
	b: strings.Builder
	defer strings.builder_destroy(&b)
	write_data_table(&b, tables[:], 0)
	testing.expect_value(t, strings.to_string(b), "")
	write_data_table(&b, tables[:], 42)
	prefix :: `,"table":{"row_count":100000,"column_count":3,"sort_column":17,"sort":"Descending",`
	testing.expect_value(t, strings.to_string(b), prefix + `"selected_count":0,"selected_ranges":[]}`)
	for id in ([?]dagda.Object_Id{18, 0, 17, 20, 19, max(dagda.Object_Id)}) { tables[0].selected[id] = true }
	for full in ([?]bool{false, true}) {
		strings.builder_reset(&b)
		write_data_table(&b, tables[:], 42, full)
		ranges :: `"selected_count":6,"selected_ranges":[[0,0],[17,20],[18446744073709551615,18446744073709551615]]`
		testing.expect_value(t, strings.to_string(b), full ? prefix + ranges + `,"selected":[0,17,18,19,20,18446744073709551615]}` : prefix + ranges + "}")
	}
}
