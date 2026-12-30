#+test
package pdf

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "dagda:dagda/pdf/proto"
import "dagda:dagda/sdlhost"

@(private = "file")
test_serial_mu: sync.Mutex

@(private = "file")
stub_once: sync.Once
@(private = "file")
stub_path_buf: [1024]u8
@(private = "file")
stub_path_len: int

@(private = "file")
get_stub_helper :: proc(t: ^testing.T) -> string {
	sync.once_do(&stub_once, proc() {
		if env_p, ok := os.lookup_env("DAGDA_PDF_TEST_HELPER", context.temp_allocator); ok && len(env_p) > 0 && os.is_file(env_p) {
			stub_path_len = copy(stub_path_buf[:], env_p)
			return
		}
		exe_name := ODIN_OS == .Windows ? "dagda-pdf-stub.exe" : "dagda-pdf-stub"
		cand, _ := filepath.join({"build", exe_name}, context.temp_allocator)
		if os.is_file(cand) {
			if abs, aerr := filepath.abs(cand, context.temp_allocator); aerr == nil {
				stub_path_len = copy(stub_path_buf[:], abs)
				return
			}
			stub_path_len = copy(stub_path_buf[:], cand)
			return
		}
		// Build the stub helper once using the pinned compiler.
		_ = os.make_directory("build")
		out_arg := fmt.tprintf("-out:%s", cand)
		cmd: []string
		when ODIN_OS == .Windows {
			odin_bin, has_odin := os.lookup_env("ODIN", context.temp_allocator)
			if !has_odin || len(odin_bin) == 0 {
				// Fall back to powershell scripts/odin.ps1.
				cmd = {"powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "scripts/odin.ps1", "build", "examples/pdf-view/tests/stub_helper", "-collection:dagda=.", out_arg}
			} else {
				cmd = {odin_bin, "build", "examples/pdf-view/tests/stub_helper", "-collection:dagda=.", out_arg}
			}
		} else {
			cmd = {"./scripts/odin.sh", "build", "examples/pdf-view/tests/stub_helper", "-collection:dagda=.", out_arg}
		}
		if p, perr := os.process_start({command = cmd}); perr == nil {
			_, _ = os.process_wait(p, 60 * time.Second)
		}
		if os.is_file(cand) {
			if abs, aerr := filepath.abs(cand, context.temp_allocator); aerr == nil {
				stub_path_len = copy(stub_path_buf[:], abs)
			} else {
				stub_path_len = copy(stub_path_buf[:], cand)
			}
		}
	})
	path := string(stub_path_buf[:stub_path_len])
	testing.expect(t, len(path) > 0 && os.is_file(path), "stub helper must be available for dagda/pdf tests")
	return path
}

@(private = "file")
drain_until :: proc(pool: ^sdlhost.Task_Pool, pred: proc(ctx: rawptr) -> bool, ctx: rawptr, timeout := 5 * time.Second) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		_ = sdlhost.task_pool_drain(pool)
		if pred(ctx) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	_ = sdlhost.task_pool_drain(pool)
	return pred(ctx)
}

@(private = "file")
drain_idle :: proc(pool: ^sdlhost.Task_Pool, timeout := 5 * time.Second) {
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		_ = sdlhost.task_pool_drain(pool)
		if !sdlhost.task_pool_busy(pool) && !g_client.in_flight && len(g_client.queue) == 0 {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
}

@(private = "file")
clear_stub_env :: proc() {
	_ = os.unset_env("DAGDA_PDF_STUB_MODE")
	_ = os.unset_env("DAGDA_PDF_STUB_HANG_ONCE")
	_ = os.unset_env("DAGDA_PDF_STUB_CRASH_ONCE")
	_ = os.unset_env("DAGDA_PDF_STUB_CORRUPT_ONCE")
	_ = os.unset_env("DAGDA_PDF_STUB_DELAY_MS")
}

@(private = "file")
Open_Result :: struct {
	called: bool,
	doc:    Doc,
	err:    Error,
}

@(private = "file")
on_open_cb :: proc(doc: Doc, err: Error, user: rawptr) {
	r := (^Open_Result)(user)
	r.called = true
	r.doc = doc
	r.err = err
}

@(private = "file")
Render_Result :: struct {
	called: bool,
	req:    Request_Id,
	width:  u32,
	height: u32,
	rgba:   []u8,
	err:    Error,
}

@(private = "file")
on_render_cb :: proc(req: Request_Id, width, height: u32, rgba: []u8, err: Error, user: rawptr) {
	r := (^Render_Result)(user)
	r.called = true
	r.req = req
	r.width = width
	r.height = height
	r.rgba = rgba
	r.err = err
}

@(test)
test_pdf_open_render_close_and_cached_metadata :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 4)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	ores: Open_Result
	req := open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, req != 0)
	ok := drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores)
	testing.expect(t, ok, "open should complete")
	testing.expect_value(t, ores.err, Error.None)
	testing.expect(t, ores.doc != 0)

	// Cached metadata: no IPC.
	testing.expect_value(t, page_count(ores.doc), 3)
	s0 := page_size(ores.doc, 0)
	s1 := page_size(ores.doc, 1)
	s2 := page_size(ores.doc, 2)
	testing.expect_value(t, s0.width, f32(400))
	testing.expect_value(t, s0.height, f32(300))
	testing.expect_value(t, s1.width, f32(300))
	testing.expect_value(t, s1.height, f32(450))
	testing.expect_value(t, s2.width, f32(500))
	testing.expect_value(t, s2.height, f32(250))

	// Render page 0 at scale 1.0 -> 400x300 RGBA8.
	rres: Render_Result
	rreq := render(ores.doc, 0, 1.0, on_render_cb, &rres)
	testing.expect(t, rreq != 0)
	rok := drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres)
	testing.expect(t, rok, "render should complete")
	defer free_pixels(rres.rgba)

	testing.expect_value(t, rres.err, Error.None)
	testing.expect_value(t, rres.req, rreq)
	testing.expect_value(t, rres.width, u32(400))
	testing.expect_value(t, rres.height, u32(300))
	testing.expect_value(t, len(rres.rgba), 400 * 300 * 4)

	// Verify known red rectangle at top-down (60, 60) -> ~(220, 40, 40, 255).
	off := (60 * 400 + 60) * 4
	testing.expect_value(t, rres.rgba[off + 0], u8(220))
	testing.expect_value(t, rres.rgba[off + 1], u8(40))
	testing.expect_value(t, rres.rgba[off + 2], u8(40))
	testing.expect_value(t, rres.rgba[off + 3], u8(255))

	// Encrypted PDF returns Password_Required cleanly.
	eres: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/encrypted.pdf", on_open_cb, &eres)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &eres))
	testing.expect_value(t, eres.err, Error.Password_Required)

	// Missing file returns Not_Found cleanly.
	nres: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/does-not-exist.pdf", on_open_cb, &nres)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &nres))
	testing.expect_value(t, nres.err, Error.Not_Found)

	// Out-of-range page index returns Not_Found (not Unsupported).
	oor_hi: Render_Result
	_ = render(ores.doc, 99, 1.0, on_render_cb, &oor_hi)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &oor_hi))
	testing.expect_value(t, oor_hi.err, Error.Not_Found)

	oor_lo: Render_Result
	_ = render(ores.doc, -1, 1.0, on_render_cb, &oor_lo)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &oor_lo))
	testing.expect_value(t, oor_lo.err, Error.Not_Found)

	close(ores.doc)
	testing.expect_value(t, page_count(ores.doc), 0)
	drain_idle(&pool)
}

@(test)
test_pdf_helper_missing :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test("", true)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.doc, Doc(0))
	testing.expect_value(t, ores.err, Error.Helper_Missing)
}

@(test)
test_pdf_queue_serialization_cancel_and_pool_fairness :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	_ = os.set_env("DAGDA_PDF_STUB_DELAY_MS", "120")

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 4)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)

	// Queue 3 renders: only 1 should be submitted to the pool; 2 remain in g_client.queue.
	r0, r1, r2: Render_Result
	req0 := render(ores.doc, 0, 0.5, on_render_cb, &r0)
	req1 := render(ores.doc, 1, 0.5, on_render_cb, &r1)
	req2 := render(ores.doc, 2, 0.5, on_render_cb, &r2)
	testing.expect(t, req0 != 0 && req1 != 0 && req2 != 0)
	testing.expect(t, g_client.in_flight)
	testing.expect_value(t, len(g_client.queue), 2)

	// Cancel req1 while still queued: it must be dropped immediately before dispatch.
	cancel(req1)
	testing.expect_value(t, len(g_client.queue), 1)

	// Worker-pool fairness: submit an independent non-PDF task while req0 is
	// sleeping in the helper. It must complete promptly on another pool worker
	// BEFORE req0 finishes!
	Other_Job :: struct {
		done: bool,
	}
	other: Other_Job
	other_tid := sdlhost.task_pool_submit(&pool, {
		work    = proc(raw: rawptr, _: ^sdlhost.Task_Cancel) {},
		deliver = proc(_: rawptr, raw: rawptr) -> bool { (^Other_Job)(raw).done = true; return false },
		job     = &other,
	})
	testing.expect(t, other_tid != 0)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Other_Job)(p).done }, &other, 80 * time.Millisecond),
		"independent pool task must not be starved by a slow PDF render")

	// Wait for req0 and req2 to finish; req1 must never have been delivered.
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &r2, 5 * time.Second))
	defer free_pixels(r0.rgba)
	defer free_pixels(r2.rgba)

	testing.expect(t, r0.called && r0.err == .None)
	testing.expect(t, !r1.called, "cancelled queued render must never be delivered")
	testing.expect(t, r2.called && r2.err == .None)

	close(ores.doc)
	drain_idle(&pool)
}

@(test)
test_pdf_crash_and_corrupt_frame_recovery :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	corrupt_flag := "build/pdf_test_corrupt_flag"
	crash_flag := "build/pdf_test_crash_flag"
	_ = os.make_directory("build")
	_ = os.remove(corrupt_flag)
	_ = os.remove(crash_flag)
	defer _ = os.remove(corrupt_flag)
	defer _ = os.remove(crash_flag)
	// Set flag-path env vars BEFORE spawning the helper so the child inherits them.
	_ = os.set_env("DAGDA_PDF_STUB_CORRUPT_ONCE", corrupt_flag)
	_ = os.set_env("DAGDA_PDF_STUB_CRASH_ONCE", crash_flag)

	// Open a valid document first.
	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)
	doc1 := ores.doc

	// Trigger a corrupt frame on the next render (helper stays alive with bad bytes!).
	_ = os.write_entire_file(corrupt_flag, transmute([]u8)string("1"))

	rres: Render_Result
	_ = render(doc1, 0, 0.5, on_render_cb, &rres)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres))
	testing.expect_value(t, rres.err, Error.Helper_Crashed)
	// Helper must have been killed & reaped (never reused after decode error).
	testing.expect(t, !helper_is_running(&g_client.helper), "helper must be killed after corrupt frame")

	// Subsequent render on doc1 transparently spawns a fresh helper, reopens
	// doc1 from its cached path, and returns valid pixels.
	rres2: Render_Result
	_ = render(doc1, 0, 0.5, on_render_cb, &rres2)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres2))
	defer free_pixels(rres2.rgba)
	testing.expect_value(t, rres2.err, Error.None)
	testing.expect_value(t, rres2.width, u32(200))
	testing.expect_value(t, rres2.height, u32(150))

	// Helper dies while idle: helper_is_alive detects the dead process before
	// reusing it, spawns a fresh helper, reopens doc1, and renders cleanly.
	sync.mutex_lock(&g_client.helper_mu)
	gen_before_idle_death := g_client.helper.gen
	helper_kill_externally_for_test(&g_client.helper)
	sync.mutex_unlock(&g_client.helper_mu)

	rres3: Render_Result
	_ = render(doc1, 1, 0.5, on_render_cb, &rres3)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres3))
	defer free_pixels(rres3.rgba)
	testing.expect_value(t, rres3.err, Error.None)
	testing.expect_value(t, rres3.width, u32(150))
	testing.expect_value(t, rres3.height, u32(225))
	sync.mutex_lock(&g_client.helper_mu)
	gen_after_idle_death := g_client.helper.gen
	sync.mutex_unlock(&g_client.helper_mu)
	testing.expect(t, gen_after_idle_death > gen_before_idle_death, "idle dead helper must be replaced")
	close(doc1)

	// Also test mid-reply crash/exit (Truncated).
	_ = os.write_entire_file(crash_flag, transmute([]u8)string("1"))

	ores_crash: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores_crash)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores_crash))
	testing.expect_value(t, ores_crash.err, Error.Helper_Crashed)
	testing.expect(t, !helper_is_running(&g_client.helper))

	// Fresh open respawns a healthy helper and renders cleanly!
	ores_ok: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores_ok)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores_ok))
	testing.expect_value(t, ores_ok.err, Error.None)
	testing.expect_value(t, page_count(ores_ok.doc), 3)

	rres_ok: Render_Result
	_ = render(ores_ok.doc, 0, 0.5, on_render_cb, &rres_ok)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres_ok))
	defer free_pixels(rres_ok.rgba)
	testing.expect_value(t, rres_ok.err, Error.None)
	testing.expect_value(t, rres_ok.width, u32(200))
	testing.expect_value(t, rres_ok.height, u32(150))

	close(ores_ok.doc)
	drain_idle(&pool)
}

@(test)
test_pdf_timeout_kill_and_respawn :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)
	set_timeout_ms(200)

	hang_flag := "build/pdf_test_hang_flag"
	_ = os.make_directory("build")
	_ = os.write_entire_file(hang_flag, transmute([]u8)string("1"))
	defer _ = os.remove(hang_flag)
	_ = os.set_env("DAGDA_PDF_STUB_HANG_ONCE", hang_flag)

	ores_hang: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores_hang)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores_hang, 3 * time.Second))
	testing.expect_value(t, ores_hang.err, Error.Timed_Out)
	testing.expect(t, !helper_is_running(&g_client.helper), "timed-out helper must be killed")

	// Next open respawns a fresh helper and succeeds.
	ores_ok: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores_ok)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores_ok, 3 * time.Second))
	testing.expect_value(t, ores_ok.err, Error.None)
	testing.expect_value(t, page_count(ores_ok.doc), 3)

	close(ores_ok.doc)
	drain_idle(&pool)
}

@(test)
test_pdf_shutdown_while_hung_in_flight :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	_ = os.set_env("DAGDA_PDF_STUB_MODE", "hang_open")

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)
	set_timeout_ms(10_000)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	// Give the worker a moment to spawn the helper and enter the read wait.
	time.sleep(50 * time.Millisecond)

	start := time.tick_now()
	shutdown()
	sdlhost.task_pool_destroy(&pool)
	elapsed := time.tick_since(start)
	testing.expect(t, elapsed < 2 * time.Second, "shutdown must abort hung helper promptly")
	testing.expect(t, !ores.called, "shutdown must drop undelivered callbacks")
}

@(test)
test_pdf_submit_without_active_pool_returns_zero :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	// No test_pool and no active sdlhost.run window: open must return 0
	// immediately instead of returning a non-zero ID whose callback never runs.
	set_task_pool_for_test(nil)
	ores: Open_Result
	req := open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect_value(t, req, Request_Id(0))
	testing.expect(t, !ores.called)
	shutdown()
}

@(test)
test_pdf_soft_cancel_keeps_helper_alive_and_teardown_aborts :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	_ = os.set_env("DAGDA_PDF_STUB_DELAY_MS", "120")

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)
	set_timeout_ms(10_000)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)

	sync.mutex_lock(&g_client.helper_mu)
	gen_before := g_client.helper.gen
	sync.mutex_unlock(&g_client.helper_mu)

	// App cancel on an in-flight render: drops result without killing the helper.
	rres_canceled: Render_Result
	creq := render(ores.doc, 0, 0.5, on_render_cb, &rres_canceled)
	testing.expect(t, creq != 0)
	time.sleep(30 * time.Millisecond)
	cancel(creq)
	drain_idle(&pool, 3 * time.Second)
	testing.expect(t, !rres_canceled.called, "soft-canceled render callback must not fire")

	sync.mutex_lock(&g_client.helper_mu)
	still_running := helper_is_running(&g_client.helper)
	gen_after_cancel := g_client.helper.gen
	sync.mutex_unlock(&g_client.helper_mu)
	testing.expect(t, still_running, "app cancel must not kill the helper")
	testing.expect_value(t, gen_after_cancel, gen_before)

	// Next render on the same doc succeeds on the SAME helper generation.
	rres_ok: Render_Result
	_ = render(ores.doc, 0, 0.5, on_render_cb, &rres_ok)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres_ok))
	defer free_pixels(rres_ok.rgba)
	testing.expect_value(t, rres_ok.err, Error.None)
	testing.expect_value(t, rres_ok.width, u32(200))
	testing.expect_value(t, rres_ok.height, u32(150))

	sync.mutex_lock(&g_client.helper_mu)
	gen_after_next := g_client.helper.gen
	sync.mutex_unlock(&g_client.helper_mu)
	testing.expect_value(t, gen_after_next, gen_before)

	// Pool teardown without explicit pdf.shutdown() must still abort a hung
	// render promptly via Task_Cancel instead of waiting out the 10 s timeout.
	hang_flag := "build/pdf_test_teardown_hang_flag"
	_ = os.make_directory("build")
	_ = os.write_entire_file(hang_flag, transmute([]u8)string("1"))
	defer _ = os.remove(hang_flag)
	_ = os.set_env("DAGDA_PDF_STUB_HANG_ONCE", hang_flag)
	_ = os.unset_env("DAGDA_PDF_STUB_DELAY_MS")

	// Restart helper so it sees DAGDA_PDF_STUB_HANG_ONCE, then hang on render.
	sync.mutex_lock(&g_client.helper_mu)
	helper_kill_and_reap(&g_client.helper)
	sync.mutex_unlock(&g_client.helper_mu)

	rres_hung: Render_Result
	hung_req := render(ores.doc, 0, 0.5, on_render_cb, &rres_hung)
	testing.expect(t, hung_req != 0)
	time.sleep(80 * time.Millisecond)

	start := time.tick_now()
	sdlhost.task_pool_destroy(&pool)
	elapsed := time.tick_since(start)
	shutdown()
	testing.expect(t, elapsed < 2 * time.Second, "pool teardown must abort hung helper promptly via Task_Cancel")
	testing.expect(t, !rres_hung.called)
}

@(test)
test_pdf_queued_ops_fail_via_callback_when_pump_submit_fails :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	_ = os.set_env("DAGDA_PDF_STUB_DELAY_MS", "80")

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)

	// Queue 3 renders: req0 is in flight, req1 and req2 are queued with
	// non-zero Request_Ids already handed to the caller.
	r0, r1, r2: Render_Result
	req0 := render(ores.doc, 0, 0.5, on_render_cb, &r0)
	req1 := render(ores.doc, 1, 0.5, on_render_cb, &r1)
	req2 := render(ores.doc, 2, 0.5, on_render_cb, &r2)
	testing.expect(t, req0 != 0 && req1 != 0 && req2 != 0)
	testing.expect_value(t, len(g_client.queue), 2)

	// Simulate submit_task returning 0 when worker_cleanup pumps req1:
	// neither req1 nor req2 may vanish silently — both callbacks must fire.
	g_client.test_fail_next_submit = true

	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &r2, 5 * time.Second))
	defer free_pixels(r0.rgba)
	testing.expect(t, r0.called && r0.err == .None)
	testing.expect(t, r1.called && r1.err == .Helper_Crashed, "queued req1 must receive an error callback, never vanish")
	testing.expect(t, r2.called && r2.err == .Helper_Crashed, "queued req2 must receive an error callback, never vanish")
	testing.expect_value(t, len(g_client.queue), 0)

	close(ores.doc)
	drain_idle(&pool)
}

@(test)
test_pdf_64mp_render_throughput :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)

	// 400x300 pt at scale 23.09 => 9236x6927 = 63,977,772 pixels (~255.9 MiB RGBA).
	start := time.tick_now()
	rres: Render_Result
	_ = render(ores.doc, 0, 23.09, on_render_cb, &rres)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &rres, 9 * time.Second))
	elapsed_ms := time.duration_milliseconds(time.tick_since(start))
	defer free_pixels(rres.rgba)

	testing.expect_value(t, rres.err, Error.None)
	testing.expect_value(t, rres.width, u32(9236))
	testing.expect_value(t, rres.height, u32(6927))
	testing.expect_value(t, len(rres.rgba), 9236 * 6927 * 4)
	fmt.printf("64MP PDF render round-trip: %dx%d (%d bytes) in %.1f ms\n", rres.width, rres.height, len(rres.rgba), elapsed_ms)

	close(ores.doc)
	drain_idle(&pool)
}

@(private = "file")
Reentrant_Submit_Ctx :: struct {
	doc:                Doc,
	fail_reentrant:     bool,
	r1_called:          bool,
	r1_err:             Error,
	reentrant_req:      Request_Id,
	reentrant_res:      Render_Result,
}

@(private = "file")
on_reentrant_submit_cb :: proc(req: Request_Id, width, height: u32, rgba: []u8, err: Error, user: rawptr) {
	ctx := (^Reentrant_Submit_Ctx)(user)
	free_pixels(rgba)
	ctx.r1_called = true
	ctx.r1_err = err
	if ctx.fail_reentrant {
		g_client.test_fail_next_submit = true
	}
	ctx.reentrant_req = render(ctx.doc, 0, 0.5, on_render_cb, &ctx.reentrant_res)
}

@(test)
test_pdf_reentrant_callback_on_submit_failure :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	_ = os.set_env("DAGDA_PDF_STUB_DELAY_MS", "80")

	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	ores: Open_Result
	_ = open("examples/pdf-view/tests/fixtures/sample.pdf", on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)

	// Case 1: re-entrant render() inside req1's error callback ALSO fails submit.
	// req2 must still receive its error callback (not be silently dropped), and
	// the re-entrant call must return 0 with NO callback invoked.
	{
		r0, r2: Render_Result
		ctx := Reentrant_Submit_Ctx{doc = ores.doc, fail_reentrant = true}
		req0 := render(ores.doc, 0, 0.5, on_render_cb, &r0)
		req1 := render(ores.doc, 1, 0.5, on_reentrant_submit_cb, &ctx)
		req2 := render(ores.doc, 2, 0.5, on_render_cb, &r2)
		testing.expect(t, req0 != 0 && req1 != 0 && req2 != 0)

		g_client.test_fail_next_submit = true
		testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &r2, 5 * time.Second))
		defer free_pixels(r0.rgba)
		defer free_pixels(ctx.reentrant_res.rgba)

		testing.expect(t, r0.called && r0.err == .None)
		testing.expect(t, ctx.r1_called && ctx.r1_err == .Helper_Crashed)
		testing.expect(t, r2.called && r2.err == .Helper_Crashed, "older queued req2 must still fire after re-entrant render()")
		testing.expect_value(t, ctx.reentrant_req, Request_Id(0))
		testing.expect(t, !ctx.reentrant_res.called, "re-entrant render() returning 0 must never also invoke its callback")
		testing.expect_value(t, len(g_client.queue), 0)
	}

	// Case 2: re-entrant render() inside req1's error callback succeeds.
	// req2 still receives its error callback, and the re-entrant render completes cleanly.
	{
		r0, r2: Render_Result
		ctx := Reentrant_Submit_Ctx{doc = ores.doc, fail_reentrant = false}
		req0 := render(ores.doc, 0, 0.5, on_render_cb, &r0)
		req1 := render(ores.doc, 1, 0.5, on_reentrant_submit_cb, &ctx)
		req2 := render(ores.doc, 2, 0.5, on_render_cb, &r2)
		testing.expect(t, req0 != 0 && req1 != 0 && req2 != 0)

		g_client.test_fail_next_submit = true
		testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &ctx.reentrant_res, 5 * time.Second))
		defer free_pixels(r0.rgba)
		defer free_pixels(ctx.reentrant_res.rgba)

		testing.expect(t, r0.called && r0.err == .None)
		testing.expect(t, ctx.r1_called && ctx.r1_err == .Helper_Crashed)
		testing.expect(t, r2.called && r2.err == .Helper_Crashed)
		testing.expect(t, ctx.reentrant_req != 0)
		testing.expect(t, ctx.reentrant_res.called && ctx.reentrant_res.err == .None)
		testing.expect_value(t, len(g_client.queue), 0)
	}

	close(ores.doc)
	drain_idle(&pool)
}

@(test)
test_pdf_reopen_refreshes_changed_page_count_and_sizes :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_serial_mu)
	clear_stub_env()
	defer clear_stub_env()

	stub := get_stub_helper(t)
	pool: sdlhost.Task_Pool
	sdlhost.task_pool_init(&pool, 2)
	defer {
		shutdown()
		sdlhost.task_pool_destroy(&pool)
	}
	set_task_pool_for_test(&pool)
	set_helper_path_for_test(stub, true)

	_ = os.make_directory("build")
	tmp_pdf := "build/test_reopen_changed_pdf.pdf"
	defer _ = os.remove(tmp_pdf)

	sample_bytes, serr := os.read_entire_file("examples/pdf-view/tests/fixtures/sample.pdf", context.allocator)
	testing.expect(t, serr == nil, "read sample.pdf fixture")
	defer delete(sample_bytes)
	rotated_bytes, rerr := os.read_entire_file("examples/pdf-view/tests/fixtures/rotated.pdf", context.allocator)
	testing.expect(t, rerr == nil, "read rotated.pdf fixture")
	defer delete(rotated_bytes)
	// Same-length patch so xref offsets stay valid: [0 0 300 400] (/Rotate 90 -> 400x300)
	// becomes [0 0 612 792] (/Rotate 90 -> 792x612).
	patched_str, patched_ok := strings.replace_all(string(rotated_bytes), "[0 0 300 400]", "[0 0 612 792]", context.allocator)
	testing.expect(t, patched_ok, "patch rotated.pdf MediaBox")
	defer delete(patched_str)

	testing.expect(t, os.write_entire_file(tmp_pdf, sample_bytes) == nil)

	ores: Open_Result
	_ = open(tmp_pdf, on_open_cb, &ores)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Open_Result)(p).called }, &ores))
	testing.expect_value(t, ores.err, Error.None)
	testing.expect_value(t, page_count(ores.doc), 3)
	orig_sz := page_size(ores.doc, 0)
	testing.expect_value(t, orig_sz.width, f32(400))
	testing.expect_value(t, orig_sz.height, f32(300))

	// Kill helper externally while idle, then replace the file on disk with
	// a 1-page PDF of different dimensions before issuing a render.
	helper_kill_externally_for_test(&g_client.helper)
	testing.expect(t, os.write_entire_file(tmp_pdf, transmute([]u8)patched_str) == nil)

	// Requesting page 2 (previously valid on 3-page sample.pdf) must reopen,
	// refresh cached page_count/page_size to the 1-page patched PDF, and return .Not_Found.
	r_oob: Render_Result
	req_oob := render(ores.doc, 2, 1.0, on_render_cb, &r_oob)
	testing.expect(t, req_oob != 0)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &r_oob))
	defer free_pixels(r_oob.rgba)
	testing.expect_value(t, r_oob.err, Error.Not_Found)
	testing.expect_value(t, page_count(ores.doc), 1)
	new_sz := page_size(ores.doc, 0)
	testing.expect_value(t, new_sz.width, f32(792))
	testing.expect_value(t, new_sz.height, f32(612))

	// Rendering page 0 on the reopened doc must succeed with the refreshed dimensions.
	r_ok: Render_Result
	req_ok := render(ores.doc, 0, 1.0, on_render_cb, &r_ok)
	testing.expect(t, req_ok != 0)
	testing.expect(t, drain_until(&pool, proc(p: rawptr) -> bool { return (^Render_Result)(p).called }, &r_ok))
	defer free_pixels(r_ok.rgba)
	testing.expect_value(t, r_ok.err, Error.None)
	testing.expect_value(t, r_ok.width, u32(new_sz.width))
	testing.expect_value(t, r_ok.height, u32(new_sz.height))

	close(ores.doc)
	drain_idle(&pool)
}
