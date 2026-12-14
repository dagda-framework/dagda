package dagda

import "core:math"

// Variable-height virtual lists, alignment, and O(log N) prefix-sum heights
// (issue #340).
//
// Virtual_Heights stores per-row heights as a double-ended Fenwick tree
// (a reversed `front` tree for prepends plus a forward `back` tree for initial
// rows and appends) in f64 precision:
//   - Lazy initialization: unmeasured rows store 0 and contribute `estimated`
//     without needing per-row callbacks up front.
//   - O(1) row_height & total_height queries.
//   - O(log N) row_y, row_at_y, set_height, clear_height, append, and prepend
//     per row (so frame time stays flat at 100,000+ rows).

// Virtual_Row_Id_Proc maps a 0-based row index to its stable Object_Id.
Virtual_Row_Id_Proc :: #type proc(user_data: rawptr, row_index: int) -> (id: Object_Id, ok: bool)

// Virtual_Row_Measure_Proc lazily measures the height (in content/canvas units)
// of a single row when it enters the viewport or is targeted by a jump.
Virtual_Row_Measure_Proc :: #type proc(user_data: rawptr, row_index: int, id: Object_Id) -> (height: f32, ok: bool)

// Scroll_Align controls how scroll-to-row positions the target row inside the
// container viewport.
Scroll_Align :: enum u8 {
	Nearest, // minimal scroll to bring target into view (existing default)
	Top,     // align row top with viewport top
	Center,  // align row vertical centre with viewport centre
	Bottom,  // align row bottom with viewport bottom
}

// virtual_list_is_variable reports whether spec uses variable per-row heights
// (either a lazy measure_row callback or a row_heights table).
virtual_list_is_variable :: proc(spec: Virtual_List_Spec) -> bool {
	return spec.measure_row != nil || len(spec.row_heights) > 0
}

// virtual_list_estimated_height returns the positive estimated row height for
// unmeasured rows (estimated_row_height, falling back to row_height).
virtual_list_estimated_height :: proc(spec: Virtual_List_Spec) -> f32 {
	if scroll_finite(spec.estimated_row_height) && spec.estimated_row_height > 0 {
		return spec.estimated_row_height
	}
	if scroll_finite(spec.row_height) && spec.row_height > 0 {
		return spec.row_height
	}
	return 0
}

// virtual_row_id_for_index maps a 0-based row index to its stable Object_Id.
// When spec.row_id_of is provided it takes precedence; otherwise, when
// spec.has_row_ids is true, it returns first_row_id + row_index.
virtual_row_id_for_index :: proc(spec: Virtual_List_Spec, row_index: int) -> (id: Object_Id, ok: bool) {
	if row_index < 0 || row_index >= spec.row_count {
		return 0, false
	}
	if spec.row_id_of != nil {
		return spec.row_id_of(spec.row_lookup_data, row_index)
	}
	if spec.has_row_ids {
		return Object_Id(u64(spec.first_row_id) + u64(row_index)), true
	}
	return 0, false
}

scroll_finite_f64 :: proc(v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// scroll_offset_for_span computes the clamped vertical scroll offset that
// places a row spanning [row_top, row_top + row_height) inside a viewport of
// viewport_height according to align.
scroll_offset_for_span :: proc(
	current_y: f64,
	row_top: f64,
	row_height: f64,
	viewport_height: f64,
	content_height: f64,
	align: Scroll_Align = .Nearest,
) -> f64 {
	vh := scroll_finite_f64(viewport_height) ? max(viewport_height, 0) : 0
	ch := scroll_finite_f64(content_height) ? max(content_height, 0) : 0
	max_y := max(ch - vh, 0)
	cur := scroll_finite_f64(current_y) ? clamp(current_y, 0, max_y) : 0
	if vh <= 0 || !scroll_finite_f64(row_top) || !scroll_finite_f64(row_height) || row_height < 0 {
		return cur
	}

	target := cur
	switch align {
	case .Nearest:
		if row_top < cur {
			target = row_top
		} else if row_top + row_height > cur + vh {
			target = row_top + row_height - vh
			if row_top < target {
				target = row_top
			}
		}
	case .Top:
		target = row_top
	case .Center:
		target = row_top + row_height * 0.5 - vh * 0.5
	case .Bottom:
		target = row_top + row_height - vh
	}
	return clamp(target, 0, max_y)
}

@(private = "file")
Fenwick_Delta :: struct {
	measured:    [dynamic]f32, // 0 means unmeasured (uses estimated)
	bit:         [dynamic]f64, // 1-based Fenwick tree of (height - estimated); len = len(measured) + 1 when non-empty
	total_delta: f64,
}

Virtual_Heights :: struct {
	estimated: f64,
	front:     Fenwick_Delta, // reversed: visual row i (0 <= i < F) is at front[F - 1 - i]
	back:      Fenwick_Delta, // forward:  visual row i (i >= F) is at back[i - F]
}

@(private = "file")
fenwick_destroy :: proc(f: ^Fenwick_Delta) {
	delete(f.measured)
	delete(f.bit)
	f^ = {}
}

@(private = "file")
fenwick_clear :: proc(f: ^Fenwick_Delta) {
	clear(&f.measured)
	clear(&f.bit)
	f.total_delta = 0
}

@(private = "file")
fenwick_push :: proc(f: ^Fenwick_Delta, estimated: f64, height_or_zero: f32) {
	if len(f.bit) == 0 {
		append(&f.bit, 0)
	}
	new_n := len(f.measured) + 1
	m: f32 = (scroll_finite(height_or_zero) && height_or_zero > 0) ? height_or_zero : 0
	delta: f64 = m > 0 ? f64(m) - estimated : 0

	tree_val := delta
	j := new_n - 1
	stop := new_n - (new_n & -new_n)
	for j > stop {
		tree_val += f.bit[j]
		j -= j & -j
	}
	append(&f.measured, m)
	append(&f.bit, tree_val)
	f.total_delta += delta
}

@(private = "file")
fenwick_push_unmeasured_n :: proc(f: ^Fenwick_Delta, count: int) {
	if count <= 0 {
		return
	}
	if len(f.measured) == 0 {
		resize(&f.measured, count)
		resize(&f.bit, count + 1)
		f.total_delta = 0
		return
	}
	old_n := len(f.measured)
	reserve(&f.measured, old_n + count)
	reserve(&f.bit, old_n + count + 1)
	for _ in 0 ..< count {
		new_n := len(f.measured) + 1
		tree_val: f64 = 0
		j := new_n - 1
		stop := new_n - (new_n & -new_n)
		for j > stop {
			tree_val += f.bit[j]
			j -= j & -j
		}
		append(&f.measured, 0)
		append(&f.bit, tree_val)
	}
}

@(private = "file")
fenwick_set :: proc(f: ^Fenwick_Delta, idx: int, estimated: f64, new_height: f32) -> (diff: f64, changed: bool) {
	if idx < 0 || idx >= len(f.measured) {
		return 0, false
	}
	m: f32 = (scroll_finite(new_height) && new_height > 0) ? new_height : 0
	old_m := f.measured[idx]
	if m == old_m {
		return 0, false
	}
	old_h := old_m > 0 ? f64(old_m) : estimated
	new_h := m > 0 ? f64(m) : estimated
	diff = new_h - old_h
	f.measured[idx] = m
	f.total_delta += diff

	n := len(f.measured)
	k := idx + 1
	for k <= n {
		f.bit[k] += diff
		k += k & -k
	}
	return diff, true
}

@(private = "file")
fenwick_total_height :: proc(f: ^Fenwick_Delta, estimated: f64) -> f64 {
	return f64(len(f.measured)) * estimated + f.total_delta
}

@(private = "file")
fenwick_prefix_delta :: proc(f: ^Fenwick_Delta, k: int) -> f64 {
	if k <= 0 || len(f.measured) == 0 {
		return 0
	}
	if k >= len(f.measured) {
		return f.total_delta
	}
	d: f64 = 0
	i := k
	for i > 0 {
		d += f.bit[i]
		i -= i & -i
	}
	return d
}

@(private = "file")
fenwick_prefix_height :: proc(f: ^Fenwick_Delta, k: int, estimated: f64) -> f64 {
	if k <= 0 {
		return 0
	}
	n := len(f.measured)
	if k >= n {
		return f64(n) * estimated + f.total_delta
	}
	return f64(k) * estimated + fenwick_prefix_delta(f, k)
}

@(private = "file")
fenwick_truncate :: proc(f: ^Fenwick_Delta, new_n: int) {
	if new_n <= 0 {
		fenwick_clear(f)
		return
	}
	if new_n >= len(f.measured) {
		return
	}
	d := fenwick_prefix_delta(f, new_n)
	resize(&f.measured, new_n)
	resize(&f.bit, new_n + 1)
	f.total_delta = d
}

@(private = "file")
fenwick_rebuild_bit :: proc(f: ^Fenwick_Delta, estimated: f64) {
	n := len(f.measured)
	clear(&f.bit)
	f.total_delta = 0
	if n == 0 {
		return
	}
	resize(&f.bit, n + 1)
	for i in 0 ..< n {
		m := f.measured[i]
		if m > 0 {
			delta := f64(m) - estimated
			f.total_delta += delta
			f.bit[i + 1] += delta
		}
		parent := (i + 1) + ((i + 1) & -(i + 1))
		if parent <= n {
			f.bit[parent] += f.bit[i + 1]
		}
	}
}

// fenwick_lower_bound_le returns the largest m in [0, n-1] such that
// prefix_height(m) <= target_y (used for forward `back` lookup).
@(private = "file")
fenwick_lower_bound_le :: proc(f: ^Fenwick_Delta, target_y: f64, estimated: f64) -> int {
	n := len(f.measured)
	if n == 0 {
		return 0
	}
	step := 1
	for step * 2 <= n {
		step *= 2
	}
	pos := 0
	acc: f64 = 0
	for step > 0 {
		cand := pos + step
		if cand < n {
			block_h := f64(step) * estimated + f.bit[cand]
			if acc + block_h <= target_y {
				acc += block_h
				pos = cand
			}
		}
		step >>= 1
	}
	return pos
}

// fenwick_lower_bound_lt returns the largest m in [0, n-1] such that
// prefix_height(m) < rem (used for reversed `front` lookup).
@(private = "file")
fenwick_lower_bound_lt :: proc(f: ^Fenwick_Delta, rem: f64, estimated: f64) -> int {
	n := len(f.measured)
	if n == 0 {
		return 0
	}
	step := 1
	for step * 2 <= n {
		step *= 2
	}
	pos := 0
	acc: f64 = 0
	for step > 0 {
		cand := pos + step
		if cand < n {
			block_h := f64(step) * estimated + f.bit[cand]
			if acc + block_h < rem {
				acc += block_h
				pos = cand
			}
		}
		step >>= 1
	}
	return pos
}

// virtual_heights_init initializes vh with row_count unmeasured rows using
// estimated_height (> 0). Safe to call on a zero-valued Virtual_Heights.
virtual_heights_init :: proc(vh: ^Virtual_Heights, row_count: int, estimated_height: f32) {
	virtual_heights_reset(vh, row_count, estimated_height)
}

// virtual_heights_destroy releases all backing allocations.
virtual_heights_destroy :: proc(vh: ^Virtual_Heights) {
	fenwick_destroy(&vh.front)
	fenwick_destroy(&vh.back)
	vh.estimated = 0
}

// virtual_heights_reset resets vh to row_count unmeasured rows, reusing
// existing dynamic array capacity where possible.
virtual_heights_reset :: proc(vh: ^Virtual_Heights, row_count: int, estimated_height: f32) {
	est: f64 = (scroll_finite(estimated_height) && estimated_height > 0) ? f64(estimated_height) : 32
	vh.estimated = est
	fenwick_clear(&vh.front)
	fenwick_clear(&vh.back)
	if row_count > 0 {
		fenwick_push_unmeasured_n(&vh.back, row_count)
	}
}

virtual_heights_count :: proc(vh: ^Virtual_Heights) -> int {
	return len(vh.front.measured) + len(vh.back.measured)
}

virtual_heights_total :: proc(vh: ^Virtual_Heights) -> f64 {
	return fenwick_total_height(&vh.front, vh.estimated) + fenwick_total_height(&vh.back, vh.estimated)
}

// virtual_heights_append appends `count` unmeasured rows at the bottom in
// O(count * log N).
virtual_heights_append :: proc(vh: ^Virtual_Heights, count: int) {
	fenwick_push_unmeasured_n(&vh.back, count)
}

// virtual_heights_append_heights appends rows with optional known heights
// (entries <= 0 are treated as unmeasured).
virtual_heights_append_heights :: proc(vh: ^Virtual_Heights, heights: []f32) {
	if len(heights) == 0 {
		return
	}
	reserve(&vh.back.measured, len(vh.back.measured) + len(heights))
	reserve(&vh.back.bit, len(vh.back.measured) + len(heights) + 1)
	for h in heights {
		fenwick_push(&vh.back, vh.estimated, h)
	}
}

// virtual_heights_prepend prepends `count` unmeasured rows at the top in
// O(count * log N), preserving all existing measured heights at their shifted
// visual indices.
virtual_heights_prepend :: proc(vh: ^Virtual_Heights, count: int) {
	fenwick_push_unmeasured_n(&vh.front, count)
}

// virtual_heights_prepend_heights prepends rows with optional known heights
// (heights[0] becomes visual row 0; entries <= 0 are treated as unmeasured).
virtual_heights_prepend_heights :: proc(vh: ^Virtual_Heights, heights: []f32) {
	if len(heights) == 0 {
		return
	}
	reserve(&vh.front.measured, len(vh.front.measured) + len(heights))
	reserve(&vh.front.bit, len(vh.front.measured) + len(heights) + 1)
	for i := len(heights) - 1; i >= 0; i -= 1 {
		fenwick_push(&vh.front, vh.estimated, heights[i])
	}
}

// virtual_heights_truncate shrinks the list to new_count rows from the bottom.
virtual_heights_truncate :: proc(vh: ^Virtual_Heights, new_count: int) {
	total := virtual_heights_count(vh)
	if new_count >= total {
		return
	}
	if new_count <= 0 {
		fenwick_clear(&vh.front)
		fenwick_clear(&vh.back)
		return
	}
	f_len := len(vh.front.measured)
	if new_count >= f_len {
		fenwick_truncate(&vh.back, new_count - f_len)
		return
	}
	// Truncation eats into `front`: keep visual rows [0, new_count), which live
	// at front indices [f_len - new_count, f_len).
	fenwick_clear(&vh.back)
	drop := f_len - new_count
	for i in 0 ..< new_count {
		vh.front.measured[i] = vh.front.measured[drop + i]
	}
	resize(&vh.front.measured, new_count)
	fenwick_rebuild_bit(&vh.front, vh.estimated)
}

virtual_heights_is_measured :: proc(vh: ^Virtual_Heights, row: int) -> bool {
	if row < 0 {
		return false
	}
	f_len := len(vh.front.measured)
	if row < f_len {
		return vh.front.measured[f_len - 1 - row] > 0
	}
	b_idx := row - f_len
	if b_idx < len(vh.back.measured) {
		return vh.back.measured[b_idx] > 0
	}
	return false
}

virtual_heights_row_height :: proc(vh: ^Virtual_Heights, row: int) -> f64 {
	if row < 0 {
		return 0
	}
	f_len := len(vh.front.measured)
	if row < f_len {
		m := vh.front.measured[f_len - 1 - row]
		return m > 0 ? f64(m) : vh.estimated
	}
	b_idx := row - f_len
	if b_idx < len(vh.back.measured) {
		m := vh.back.measured[b_idx]
		return m > 0 ? f64(m) : vh.estimated
	}
	return 0
}

// virtual_heights_set_height records a measured height (> 0) for visual row
// `row` in O(log N) and returns the height delta (new - old).
virtual_heights_set_height :: proc(vh: ^Virtual_Heights, row: int, height: f32) -> (delta: f64, changed: bool) {
	if row < 0 || !scroll_finite(height) || height <= 0 {
		return 0, false
	}
	f_len := len(vh.front.measured)
	if row < f_len {
		return fenwick_set(&vh.front, f_len - 1 - row, vh.estimated, height)
	}
	b_idx := row - f_len
	if b_idx < len(vh.back.measured) {
		return fenwick_set(&vh.back, b_idx, vh.estimated, height)
	}
	return 0, false
}

// virtual_heights_clear_height resets visual row `row` back to unmeasured
// (estimated) in O(log N) and returns the height delta.
virtual_heights_clear_height :: proc(vh: ^Virtual_Heights, row: int) -> (delta: f64, changed: bool) {
	if row < 0 {
		return 0, false
	}
	f_len := len(vh.front.measured)
	if row < f_len {
		return fenwick_set(&vh.front, f_len - 1 - row, vh.estimated, 0)
	}
	b_idx := row - f_len
	if b_idx < len(vh.back.measured) {
		return fenwick_set(&vh.back, b_idx, vh.estimated, 0)
	}
	return 0, false
}

// virtual_heights_row_y returns the top Y coordinate (prefix sum of rows
// 0..<row) in O(log N). For row >= count it returns total height.
virtual_heights_row_y :: proc(vh: ^Virtual_Heights, row: int) -> f64 {
	if row <= 0 {
		return 0
	}
	f_len := len(vh.front.measured)
	f_total := fenwick_total_height(&vh.front, vh.estimated)
	if row <= f_len {
		return f_total - fenwick_prefix_height(&vh.front, f_len - row, vh.estimated)
	}
	return f_total + fenwick_prefix_height(&vh.back, row - f_len, vh.estimated)
}

// virtual_heights_row_at_y returns the visual row index covering content
// coordinate y (the first row whose bottom > y, clamped to [0, count - 1])
// in O(log N).
virtual_heights_row_at_y :: proc(vh: ^Virtual_Heights, y: f64) -> int {
	total_n := virtual_heights_count(vh)
	if total_n <= 0 || !scroll_finite_f64(y) || y <= 0 {
		return 0
	}
	f_len := len(vh.front.measured)
	f_total := fenwick_total_height(&vh.front, vh.estimated)
	if f_len > 0 && y < f_total {
		rem := f_total - y
		m := fenwick_lower_bound_lt(&vh.front, rem, vh.estimated)
		return f_len - 1 - m
	}
	if len(vh.back.measured) == 0 {
		return total_n - 1
	}
	return f_len + fenwick_lower_bound_le(&vh.back, y - f_total, vh.estimated)
}

// virtual_heights_visible_range returns the contiguous visible row range for
// [offset_y, offset_y + viewport_height) with optional overscan rows on each
// side, in O(log N + visible_count).
virtual_heights_visible_range :: proc(
	vh: ^Virtual_Heights,
	offset_y: f64,
	viewport_height: f64,
	overscan: int = 1,
) -> Virtual_Row_Range {
	count := virtual_heights_count(vh)
	if count <= 0 {
		return {}
	}
	total := virtual_heights_total(vh)
	if !scroll_finite_f64(viewport_height) || viewport_height <= 0 {
		return {total_height = f32(total)}
	}
	oy := scroll_finite_f64(offset_y) ? clamp(offset_y, 0, max(total - viewport_height, 0)) : 0
	vis_first := virtual_heights_row_at_y(vh, oy)
	y := virtual_heights_row_y(vh, vis_first)
	end_y := oy + viewport_height
	vis_last_excl := vis_first
	for vis_last_excl < count && y < end_y {
		y += virtual_heights_row_height(vh, vis_last_excl)
		vis_last_excl += 1
	}
	pad := max(overscan, 0)
	first := max(vis_first - pad, 0)
	last_excl := min(vis_last_excl + pad, count)
	if last_excl <= first {
		return {first = first, count = 0, total_height = f32(total)}
	}
	return {
		first        = first,
		count        = last_excl - first,
		total_height = f32(total),
	}
}
