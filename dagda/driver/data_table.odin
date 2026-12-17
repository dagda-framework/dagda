package driver

import "core:fmt"
import "core:slice"
import "core:strings"
import "dagda:dagda"

@(private="package")
write_data_table :: proc(b: ^strings.Builder, tables: []dagda.Data_Table_Info, id: dagda.Object_Id, full_selection := false) {
	for t in tables {
		if t.id != id { continue }
		fmt.sbprintf(b, `,"table":{{"row_count":%d,"column_count":%d,"sort_column":%d,"sort":"%v","selected_count":%d,"selected_ranges":[`, t.row_count, t.column_count, u64(t.sort_column), t.sort, len(t.selected))
		// A range begins precisely where the previous ID is absent. Dense
		// selections therefore need one sortable entry per run, even offscreen.
		starts: [dynamic]dagda.Object_Id
		defer delete(starts)
		for row in t.selected {
			if row == 0 || row-1 not_in t.selected { append(&starts, row) }
		}
		slice.sort(starts[:])
		for first, i in starts {
			last := first
			for (last != max(dagda.Object_Id) && (last+1 in t.selected)) { last += 1 }
			if i > 0 { strings.write_byte(b, ',') }
			fmt.sbprintf(b, "[%d,%d]", u64(first), u64(last))
		}
		if full_selection {
			strings.write_string(b, `],"selected":[`)
			for first, i in starts {
				row := first
				for {
					if i != 0 || row != first { strings.write_byte(b, ',') }
					strings.write_u64(b, u64(row))
					if row == max(dagda.Object_Id) || row+1 not_in t.selected { break }
					row += 1
				}
			}
		}
		strings.write_string(b, "]}")
		break
	}
}
