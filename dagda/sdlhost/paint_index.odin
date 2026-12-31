package sdlhost

// The paint index (#506): which elements a full repaint needs to visit.
//
// A long scroll list has thousands of rows, almost all of them off screen,
// and paint_cull_far_outside rejects each of those cheaply, but a full
// repaint still visits every one. The index keeps, per scroll container,
// its children that paint_cull_far_outside can reject, sorted by their top
// edge. A scroll that moves the frame (scroll_move.odin) shifts every child
// of a container by the same amount, so the order holds until the next
// rebuild. A repaint looks up each container's children whose rows could
// reach the painted region, with the widest margin paint_cull_far_outside
// uses for any of them, and visits those and every other element in paint
// order. Every element it leaves out is one paint_cull_far_outside would
// reject, so the pixels are the same.

import "base:runtime"
import "core:slice"
import "dagda:dagda"
import sdl "vendor:sdl3"

@(private = "package")
Paint_Index_Group :: struct {
	first, count: int, // run of Paint_Index.sorted
	max_h:        f32, // tallest member, canvas units
}

@(private = "package")
Paint_Index :: struct {
	valid:     bool,
	build_gen: u64,
	elements:  rawptr,
	n:         int,
	always:    [dynamic]int, // visited on every pass, ascending
	sorted:    [dynamic]int, // per group, by top edge at build time
	groups:    [dynamic]Paint_Index_Group,
	visit:     [dynamic]int, // the last pass's visit list
	// Counters for tests and profiling.
	uses:      u64,
}

// paint_index_disabled turns the index off on this thread; tests compare.
@(private = "package", thread_local)
paint_index_disabled: bool

paint_index_destroy :: proc(p: ^Paint_Index) {
	delete(p.always)
	delete(p.sorted)
	delete(p.groups)
	delete(p.visit)
	p^ = {}
}

@(private = "file")
paint_index_cullable :: proc(kind: dagda.Element_Kind) -> bool {
	#partial switch kind {
	case .Rectangle, .Ellipse, .Image, .Frame, .Label, .Button, .Handle, .Custom:
		return true
	}
	return false
}

@(private = "file")
paint_index_build :: proc(h: ^Host) {
	p := &h.paint_index
	// The index lives as long as the host, not one frame or the caller's
	// allocator; host_destroy frees it.
	if p.always.allocator.procedure == nil {
		alloc := runtime.heap_allocator()
		p.always = make([dynamic]int, alloc)
		p.sorted = make([dynamic]int, alloc)
		p.groups = make([dynamic]Paint_Index_Group, alloc)
		p.visit = make([dynamic]int, alloc)
	}
	clear(&p.always)
	clear(&p.sorted)
	clear(&p.groups)
	p.valid, p.build_gen, p.elements, p.n = true, h.scroll.build_gen, raw_data(h.frame.elements), len(h.frame.elements)
	if len(h.frame.scroll_containers) == 0 {
		return
	}
	// Group the children by container, in container order.
	group_of := make(map[dagda.Object_Id]int, len(h.frame.scroll_containers), context.temp_allocator)
	members := make([][dynamic]int, len(h.frame.scroll_containers), context.temp_allocator)
	for sc, i in h.frame.scroll_containers {
		if sc.id not_in group_of {
			group_of[sc.id] = i
			members[i] = make([dynamic]int, 0, 16, context.temp_allocator)
		}
	}
	for el, i in h.frame.elements {
		if el.has_clip && el.scroll_container_id != 0 && paint_index_cullable(el.kind) {
			if g, ok := group_of[el.scroll_container_id]; ok {
				append(&members[g], i)
				continue
			}
		}
		append(&p.always, i)
	}
	elements := h.frame.elements
	for &m in members {
		if len(m) == 0 {
			continue
		}
		// Sort by top edge; equal tops keep paint order.
		indices := m[:]
		context.user_ptr = &elements
		slice.stable_sort_by(indices, proc(a, b: int) -> bool {
			els := (^[]dagda.Resolved_Element)(context.user_ptr)^
			return els[a].bounds.y < els[b].bounds.y
		})
		max_h: f32
		for i in indices {
			max_h = max(max_h, elements[i].bounds.height)
		}
		append(&p.groups, Paint_Index_Group{first = len(p.sorted), count = len(indices), max_h = max_h})
		append(&p.sorted, ..indices)
	}
}

// paint_index_visits returns the elements a pass that paints clip (device
// pixels) with cull needs to visit, in paint order, or false when it should
// visit them all. The list is valid until the next call.
@(private = "package")
paint_index_visits :: proc(h: ^Host, cull: ^Paint_Cull, clip: sdl.Rect) -> ([]int, bool) {
	if paint_index_disabled || !cull.enabled || !cull.shapes || !cull.buttons || len(h.frame.scroll_containers) == 0 ||
	   len(h.transitions.tracks) > 0 || len(h.transitions.exiting_order) > 0 || h.popover.has_tail || h.overlay_motion.popover.active {
		return nil, false
	}
	p := &h.paint_index
	if !p.valid || p.build_gen != h.scroll.build_gen || p.elements != raw_data(h.frame.elements) || p.n != len(h.frame.elements) {
		paint_index_build(h)
	}
	if len(p.groups) == 0 || len(p.always) == len(h.frame.elements) {
		return nil, false
	}
	// The widest reach paint_cull_far_outside allows any grouped kind,
	// including the band within which a label or button with stacked marks
	// is kept.
	reach: f32
	for z in 0 ..= 1 {
		m := max(cull.shape_margin[z], cull.label_margin[z], cull.button_margin[z], 3 * max(cull.sx, cull.sy) + 6)
		m = max(m, 8 * cull.label_band[z], 8 * cull.button_band[z])
		reach = max(reach, m + cull.shadow_reach[z])
	}
	sy := cull.sy
	lo := f32(clip.y) - reach
	hi := f32(clip.y + clip.h) + reach
	elements := h.frame.elements
	picked := make([dynamic]int, 0, 256, context.temp_allocator)
	for g in p.groups {
		run := p.sorted[g.first:g.first + g.count]
		// A member can reach the clip only if its top is above hi and its
		// bottom (at most its top plus the tallest member) is below lo.
		start := paint_index_lower(elements, run, lo - g.max_h * sy, sy)
		end := paint_index_lower(elements, run, hi, sy)
		for i in run[start:end] {
			append(&picked, i)
		}
	}
	slice.sort(picked[:])
	clear(&p.visit)
	reserve(&p.visit, len(p.always) + len(picked))
	a, b := 0, 0
	for a < len(p.always) || b < len(picked) {
		if b >= len(picked) || (a < len(p.always) && p.always[a] < picked[b]) {
			append(&p.visit, p.always[a])
			a += 1
		} else {
			append(&p.visit, picked[b])
			b += 1
		}
	}
	p.uses += 1
	return p.visit[:], true
}

// paint_index_lower is the first position in run whose element's top edge,
// in device pixels, is at or below y.
@(private = "file")
paint_index_lower :: proc(elements: []dagda.Resolved_Element, run: []int, y, sy: f32) -> int {
	lo, hi := 0, len(run)
	for lo < hi {
		mid := (lo + hi) / 2
		if elements[run[mid]].bounds.y * sy < y {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}
