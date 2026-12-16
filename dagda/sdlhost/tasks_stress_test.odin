#+test
package sdlhost

import "core:math/rand"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
Stress_Latest_State :: struct {
	req:          ^Latest_Request,
	delivered:    [dynamic]u64,
	bad_delivery: int,
	cleaned:      int,
	submitted:    int,
}

@(private = "file")
Stress_Latest_Job :: struct {
	gen:           u64,
	spin_us:       int,
	ignore_cancel: bool,
	result:        u64,
}

@(private = "file")
stress_latest_work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
	j := (^Stress_Latest_Job)(raw)
	start := time.tick_now()
	for time.duration_microseconds(time.tick_since(start)) < f64(j.spin_us) {
		if !j.ignore_cancel && task_is_canceled(cancel) {
			return
		}
	}
	j.result = j.gen
}

@(private = "file")
stress_latest_deliver :: proc(ud: rawptr, raw: rawptr) -> bool {
	s := (^Stress_Latest_State)(ud)
	j := (^Stress_Latest_Job)(raw)
	// The delivered job must be the latest generation at the moment of delivery.
	if j.gen != latest_request_generation(s.req) || j.result != j.gen {
		s.bad_delivery += 1
	}
	if len(s.delivered) > 0 && s.delivered[len(s.delivered) - 1] >= j.gen {
		s.bad_delivery += 1
	}
	append(&s.delivered, j.gen)
	return true
}

@(private = "file")
stress_latest_cleanup :: proc(ud: rawptr, raw: rawptr) {
	s := (^Stress_Latest_State)(ud)
	s.cleaned += 1
	free((^Stress_Latest_Job)(raw))
}

@(test)
test_task_pool_latest_wins_randomized_stress :: proc(t: ^testing.T) {
	pool: Task_Pool
	task_pool_init(&pool, max_workers = 4)

	req: Latest_Request
	latest_request_init(&req, {pool = &pool})

	s: Stress_Latest_State
	s.req = &req
	defer delete(s.delivered)

	for _ in 0 ..< 800 {
		j := new(Stress_Latest_Job)
		j.spin_us = int(rand.int_max(200))
		j.ignore_cancel = rand.int_max(2) == 0
		j.gen = latest_request_generation(&req) + 1
		gen, ok := latest_request_submit(&req, {
			work      = stress_latest_work,
			deliver   = stress_latest_deliver,
			cleanup   = stress_latest_cleanup,
			user_data = &s,
			job       = j,
		})
		if !ok {
			free(j)
			testing.fail(t)
			continue
		}
		testing.expect_value(t, gen, j.gen)
		s.submitted += 1
		// Randomly drain between submissions to hit completion/submit boundaries.
		if rand.int_max(3) == 0 {
			_ = task_pool_drain(&pool)
		}
		if rand.int_max(8) == 0 {
			time.sleep(time.Duration(rand.int_max(120)) * time.Microsecond)
			_ = task_pool_drain(&pool)
		}
	}
	// Let the final one complete and deliver.
	testing.expect(t, task_pool_wait(&pool, 10 * time.Second))
	_ = task_pool_drain(&pool)

	testing.expect_value(t, s.bad_delivery, 0)
	testing.expect(t, len(s.delivered) >= 1)
	if len(s.delivered) >= 1 {
		testing.expect_value(t, s.delivered[len(s.delivered) - 1], latest_request_generation(&req))
	}
	testing.expect(t, !latest_request_pending(&req))
	latest_request_destroy(&req)
	task_pool_destroy(&pool)
	testing.expect_value(t, s.cleaned, s.submitted)
}

@(private = "file")
Stress_Shutdown_State :: struct {
	cleaned:   int,
	delivered: int,
	ran:       int,
}

@(private = "file")
Stress_Shutdown_Job :: struct {
	st:      ^Stress_Shutdown_State,
	spin_us: int,
	honor:   bool,
}

@(private = "file")
stress_shutdown_work :: proc(raw: rawptr, cancel: ^Task_Cancel) {
	j := (^Stress_Shutdown_Job)(raw)
	sync.atomic_add(&j.st.ran, 1)
	start := time.tick_now()
	for time.duration_microseconds(time.tick_since(start)) < f64(j.spin_us) {
		if j.honor && task_is_canceled(cancel) {
			return
		}
	}
}

@(private = "file")
stress_shutdown_deliver :: proc(ud: rawptr, _: rawptr) -> bool {
	(^Stress_Shutdown_State)(ud).delivered += 1
	return true
}

@(private = "file")
stress_shutdown_cleanup :: proc(ud: rawptr, raw: rawptr) {
	(^Stress_Shutdown_State)(ud).cleaned += 1
	free((^Stress_Shutdown_Job)(raw))
}

@(test)
test_task_pool_shutdown_and_cancel_randomized_stress :: proc(t: ^testing.T) {
	for iter in 0 ..< 80 {
		pool: Task_Pool
		task_pool_init(&pool, max_workers = 1 + iter % 6)
		st: Stress_Shutdown_State
		n := 1 + int(rand.int_max(32))
		ids := make([dynamic]Task_Id, 0, n)
		for _ in 0 ..< n {
			j := new(Stress_Shutdown_Job)
			j^ = {st = &st, spin_us = int(rand.int_max(300)), honor = rand.int_max(2) == 0}
			id := task_pool_submit(&pool, {
				work      = stress_shutdown_work,
				deliver   = stress_shutdown_deliver,
				cleanup   = stress_shutdown_cleanup,
				user_data = &st,
				job       = j,
			})
			if id == 0 {
				free(j)
				testing.fail(t)
				continue
			}
			append(&ids, id)
		}
		// Random cancels and drains racing with completion.
		for id in ids {
			switch rand.int_max(4) {
			case 0:
				_ = task_pool_cancel(&pool, id)
			case 1:
				_ = task_pool_drain(&pool)
			case 2:
				time.sleep(time.Duration(rand.int_max(80)) * time.Microsecond)
			}
		}
		if rand.int_max(2) == 0 {
			_ = task_pool_drain(&pool)
		}
		total := len(ids)
		delete(ids)
		task_pool_destroy(&pool) // with jobs queued and running
		if st.cleaned != total {
			testing.expectf(t, false, "iter %d: cleaned %d of %d", iter, st.cleaned, total)
			return
		}
	}
}
