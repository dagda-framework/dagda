#+test
#+build !js
package dagda

import "base:runtime"
import "core:mem"
import "core:testing"

@(private = "file")
Fail_After_Allocator :: struct {
	backing:    mem.Allocator,
	allow:      int,
	statusless: bool,
	allocs:     int,
	frees:      int,
	live_count: int,
}

@(private = "file")
fail_after_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	state := (^Fail_After_Allocator)(allocator_data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if state.allocs >= state.allow {
			if state.statusless {
				return nil, .None
			}
			return nil, .Out_Of_Memory
		}
		state.allocs += 1
		data, err := state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, location)
		if err == nil {
			state.live_count += 1
		}
		return data, err
	case .Free:
		if old_memory != nil {
			state.frees += 1
			state.live_count -= 1
		}
		return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, location)
	case .Free_All, .Resize, .Resize_Non_Zeroed, .Query_Features, .Query_Info:
		return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, location)
	}
	return nil, .Mode_Not_Implemented
}

@(private = "file")
fail_after_allocator :: proc(state: ^Fail_After_Allocator) -> mem.Allocator {
	return {procedure = fail_after_proc, data = state}
}

@(test)
test_resolver_unique_ids_zero_and_order_canvas_and_flow :: proc(t: ^testing.T) {
	sizes := [?]int{1, 2, UNIQUE_ID_LINEAR_THRESHOLD, UNIQUE_ID_LINEAR_THRESHOLD + 1, 257}
	vp := Size{1280, 720}
	for n in sizes {
		c_elems := make([]Canvas_Element, n)
		defer delete(c_elems)
		f_elems := make([]Element, n)
		defer delete(f_elems)
		for i in 0 ..< n {
			// Include ID 0 at index 0, max u64 at index 1, and non-sequential IDs thereafter.
			id: Object_Id
			if i == 0 {
				id = 0
			} else if i == 1 {
				id = Object_Id(max(u64))
			} else {
				id = Object_Id(i * 7 + 13)
			}
			c_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "ok", bounds = {0, f32(i), 10, 10}}
			f_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "ok"}
		}

		// Prove both resolvers use only the passed allocator (context.allocator is nil).
		backing := context.allocator
		{
			context.allocator = mem.nil_allocator()
			cf, cok := resolve_canvas({size = vp, elements = c_elems}, vp, backing)
			testing.expect(t, cok)
			testing.expect_value(t, len(cf.elements), n)
			for i in 0 ..< n {
				testing.expect_value(t, cf.elements[i].info.id, c_elems[i].info.id)
			}
			frame_destroy(&cf)

			ff, fok := resolve({elements = f_elems}, vp, backing)
			testing.expect(t, fok)
			testing.expect_value(t, len(ff.elements), n)
			for i in 0 ..< n {
				testing.expect_value(t, ff.elements[i].info.id, f_elems[i].info.id)
			}
			frame_destroy(&ff)
		}
	}
}

@(test)
test_resolver_duplicate_rejection_canvas_and_flow :: proc(t: ^testing.T) {
	vp := Size{1280, 720}
	cases := [?]struct {
		n:     int,
		first: int,
		dup:   int,
		id:    Object_Id,
	}{
		{4, 0, 3, 0},
		{4, 1, 2, 42},
		{UNIQUE_ID_LINEAR_THRESHOLD, 0, UNIQUE_ID_LINEAR_THRESHOLD - 1, 0},
		{UNIQUE_ID_LINEAR_THRESHOLD, 5, UNIQUE_ID_LINEAR_THRESHOLD - 1, 99},
		{UNIQUE_ID_LINEAR_THRESHOLD + 1, 0, UNIQUE_ID_LINEAR_THRESHOLD, 0},
		{UNIQUE_ID_LINEAR_THRESHOLD + 1, 1, UNIQUE_ID_LINEAR_THRESHOLD, Object_Id(max(u64))},
		{UNIQUE_ID_LINEAR_THRESHOLD + 1, 1, UNIQUE_ID_LINEAR_THRESHOLD, 777},
		{200, 17, 199, 123456},
	}

	for tc in cases {
		c_elems := make([]Canvas_Element, tc.n)
		defer delete(c_elems)
		f_elems := make([]Element, tc.n)
		defer delete(f_elems)
		for i in 0 ..< tc.n {
			id := Object_Id(i + 1000)
			c_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "x", bounds = {0, 0, 10, 10}}
			f_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "x"}
		}
		c_elems[tc.first].info.id = tc.id
		c_elems[tc.dup].info.id = tc.id
		f_elems[tc.first].info.id = tc.id
		f_elems[tc.dup].info.id = tc.id

		cf, cok := resolve_canvas({size = vp, elements = c_elems}, vp)
		testing.expect(t, !cok)
		testing.expect_value(t, len(cf.elements), 0)

		ff, fok := resolve({elements = f_elems}, vp)
		testing.expect(t, !fok)
		testing.expect_value(t, len(ff.elements), 0)
	}
}

@(test)
test_resolver_allocation_failures_canvas_and_flow :: proc(t: ^testing.T) {
	vp := Size{1280, 720}
	n := UNIQUE_ID_LINEAR_THRESHOLD + 32 // guarantees hash-table path (2nd allocation)
	c_elems := make([]Canvas_Element, n)
	defer delete(c_elems)
	f_elems := make([]Element, n)
	defer delete(f_elems)
	for i in 0 ..< n {
		id := Object_Id(i)
		c_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "x", bounds = {0, 0, 10, 10}}
		f_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "x"}
	}

	// 1. Fail on the first allocation (elements slice).
	cf0, cok0 := resolve_canvas({size = vp, elements = c_elems}, vp, mem.nil_allocator())
	testing.expect(t, !cok0)
	testing.expect_value(t, len(cf0.elements), 0)

	ff0, fok0 := resolve({elements = f_elems}, vp, mem.nil_allocator())
	testing.expect(t, !fok0)
	testing.expect_value(t, len(ff0.elements), 0)

	// 2. Succeed on elements slice, fail on the hash-table allocation: elements must be freed cleanly.
	state_c := Fail_After_Allocator{backing = context.allocator, allow = 1}
	cf1, cok1 := resolve_canvas({size = vp, elements = c_elems}, vp, fail_after_allocator(&state_c))
	testing.expect(t, !cok1)
	testing.expect_value(t, len(cf1.elements), 0)
	testing.expect_value(t, state_c.live_count, 0)
	testing.expect_value(t, state_c.allocs, 1)
	testing.expect_value(t, state_c.frees, 1)

	state_f := Fail_After_Allocator{backing = context.allocator, allow = 1}
	ff1, fok1 := resolve({elements = f_elems}, vp, fail_after_allocator(&state_f))
	testing.expect(t, !fok1)
	testing.expect_value(t, len(ff1.elements), 0)
	testing.expect_value(t, state_f.live_count, 0)
	testing.expect_value(t, state_f.allocs, 1)
	testing.expect_value(t, state_f.frees, 1)

	// 3. Statusless allocator declining only the 2nd allocation (returns nil, .None).
	state_cs := Fail_After_Allocator{backing = context.allocator, allow = 1, statusless = true}
	cfs, coks := resolve_canvas({size = vp, elements = c_elems}, vp, fail_after_allocator(&state_cs))
	testing.expect(t, !coks)
	testing.expect_value(t, len(cfs.elements), 0)
	testing.expect_value(t, state_cs.live_count, 0)
	testing.expect_value(t, state_cs.allocs, 1)
	testing.expect_value(t, state_cs.frees, 1)

	state_fs := Fail_After_Allocator{backing = context.allocator, allow = 1, statusless = true}
	ffs, foks := resolve({elements = f_elems}, vp, fail_after_allocator(&state_fs))
	testing.expect(t, !foks)
	testing.expect_value(t, len(ffs.elements), 0)
	testing.expect_value(t, state_fs.live_count, 0)
	testing.expect_value(t, state_fs.allocs, 1)
	testing.expect_value(t, state_fs.frees, 1)

	// 4. Small canvas (N <= UNIQUE_ID_LINEAR_THRESHOLD) needs only 1 allocation total.
	small_c := Fail_After_Allocator{backing = context.allocator, allow = 1}
	scf, scok := resolve_canvas({size = vp, elements = c_elems[:UNIQUE_ID_LINEAR_THRESHOLD]}, vp, fail_after_allocator(&small_c))
	testing.expect(t, scok)
	testing.expect_value(t, small_c.allocs, 1)
	frame_destroy(&scf)
	testing.expect_value(t, small_c.live_count, 0)

	_ = runtime.Allocator{}
}

@(test)
test_resolver_hash_colliding_ids_canvas_and_flow :: proc(t: ^testing.T) {
	vp := Size{1280, 720}
	n := 64
	cap := 128 // matches resolved_ids_unique for n = 64
	mask := u64(cap - 1)

	// Find 16 distinct IDs that all hash to bucket 0 under the resolver's hash.
	colliders: [16]Object_Id
	found := 0
	for candidate := u64(1); found < len(colliders); candidate += 1 {
		h := candidate * 0x9e3779b97f4a7c15
		h ~= h >> 32
		if (h & mask) == 0 {
			colliders[found] = Object_Id(candidate)
			found += 1
		}
	}

	c_elems := make([]Canvas_Element, n)
	defer delete(c_elems)
	f_elems := make([]Element, n)
	defer delete(f_elems)
	for i in 0 ..< n {
		id := colliders[i] if i < len(colliders) else Object_Id(1_000_000 + i)
		c_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "c", bounds = {0, f32(i), 10, 10}}
		f_elems[i] = {info = {id = id, role = "item"}, kind = .Label, text = "c"}
	}

	// Distinct colliding IDs resolve and keep declaration order.
	cf, cok := resolve_canvas({size = vp, elements = c_elems}, vp)
	testing.expect(t, cok)
	for i in 0 ..< n {
		testing.expect_value(t, cf.elements[i].info.id, c_elems[i].info.id)
	}
	frame_destroy(&cf)

	ff, fok := resolve({elements = f_elems}, vp)
	testing.expect(t, fok)
	for i in 0 ..< n {
		testing.expect_value(t, ff.elements[i].info.id, f_elems[i].info.id)
	}
	frame_destroy(&ff)

	// Duplicating the last colliding ID is rejected cleanly.
	c_elems[n - 1].info.id = colliders[len(colliders) - 1]
	f_elems[n - 1].info.id = colliders[len(colliders) - 1]
	_, cok_dup := resolve_canvas({size = vp, elements = c_elems}, vp)
	testing.expect(t, !cok_dup)
	_, fok_dup := resolve({elements = f_elems}, vp)
	testing.expect(t, !fok_dup)
}
