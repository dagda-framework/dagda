package driver

import "core:fmt"
import "core:slice"
import "core:strings"
import "dagda:dagda"

@(private="package")
write_data_table :: proc(b: ^strings.Builder, tables: []dagda.Data_Table_Info, id: dagda.Object_Id) {
	for t in tables {
		if t.id != id { continue }
		fmt.sbprintf(b, `,"table":{{"row_count":%d,"column_count":%d,"sort_column":%d,"sort":"%v","selected":[`, t.row_count, t.column_count, u64(t.sort_column), t.sort)
		ids := make([dynamic]u64, 0, len(t.selected))
		defer delete(ids)
		for row in t.selected { append(&ids, u64(row)) }
		slice.sort(ids[:])
		for row, i in ids {
			if i > 0 { strings.write_byte(b, ',') }
			strings.write_u64(b, row)
		}
		strings.write_string(b, "]}")
		break
	}
}
