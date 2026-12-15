#+test
package sdlhost

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "dagda:dagda/driver"

@(private = "file")
test_si_env_mu: sync.Mutex

@(test)
test_url_scheme_validation_and_matching :: proc(t: ^testing.T) {
	// Valid RFC 3986 schemes (length >= 2)
	s, ok := url_scheme_of("myapp://doc/42?x=1#top")
	testing.expect(t, ok && s == "myapp")

	s, ok = url_scheme_of("My-App+1.0://open")
	testing.expect(t, ok && s == "My-App+1.0")

	s, ok = url_scheme_of("mailto:user@example.com")
	testing.expect(t, ok && s == "mailto")

	// Rejected: empty, missing colon, single-letter Windows drive paths, invalid chars, NUL
	bad := [?]string{
		"",
		":",
		"a:",
		"C:\\Users\\alice\\doc.txt",
		"D:/projects/file.odin",
		"/tmp/some:file",
		"123://bad-start",
		"my_app://underscore-invalid",
		"no-scheme-here",
		"myapp://has\x00nul",
	}
	for u in bad {
		testing.expectf(t, !url_is_valid(u), "expected invalid URL: %q", u)
	}

	// Scheme matching: case-insensitive, supports trailing ':' or '://'
	schemes := [?]string{"myapp", "dagda-demo://", "Other:"}
	testing.expect(t, url_matches_schemes("MYAPP://hello", schemes[:]))
	testing.expect(t, url_matches_schemes("dagda-demo://item/1", schemes[:]))
	testing.expect(t, url_matches_schemes("other:payload", schemes[:]))
	testing.expect(t, !url_matches_schemes("https://example.com", schemes[:]))
	testing.expect(t, !url_matches_schemes("/path/to/file", schemes[:]))

	// Empty schemes list accepts any valid URL (scheme len >= 2)
	testing.expect(t, url_matches_schemes("https://example.com", nil))
	testing.expect(t, !url_matches_schemes("C:\\file.txt", nil))
}

@(private = "file")
test_si_make_runtime_dir :: proc(t: ^testing.T) -> (base: string, rt_dir: string, prev_env: string, had_prev: bool, ok: bool) {
	prev_env, had_prev = os.lookup_env("DAGDA_RUNTIME_DIR", context.allocator)
	tmp, err := os.make_directory_temp("", "dsi-*", context.allocator)
	if err != nil {
		if had_prev { delete(prev_env) }
		testing.expect(t, false, "could not create temp runtime dir")
		return "", "", "", false, false
	}
	rt, jerr := filepath.join({tmp, "r"}, context.allocator)
	if jerr != nil {
		_ = os.remove_all(tmp)
		delete(tmp)
		if had_prev { delete(prev_env) }
		testing.expect(t, false, "could not join runtime dir")
		return "", "", "", false, false
	}
	_ = os.set_env("DAGDA_RUNTIME_DIR", rt)
	return tmp, rt, prev_env, had_prev, true
}

@(private = "file")
test_si_cleanup_runtime_dir :: proc(base: string, rt_dir: string, prev_env: string, had_prev: bool) {
	if had_prev {
		_ = os.set_env("DAGDA_RUNTIME_DIR", prev_env)
		delete(prev_env)
	} else {
		_ = os.unset_env("DAGDA_RUNTIME_DIR")
	}
	_ = os.remove_all(base)
	delete(rt_dir)
	delete(base)
}

@(test)
test_single_instance_lock_and_forward :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_si_env_mu)
	base, rt_dir, prev, had_prev, ok_dir := test_si_make_runtime_dir(t)
	if !ok_dir { return }
	defer test_si_cleanup_runtime_dir(base, rt_dir, prev, had_prev)

	// Primary enters single-instance mode.
	app_id := "dev.dagda.TestSingleInstance"
	primary: Single_Instance_State
	should_exit, code := single_instance_try_enter(&primary, {app_id = app_id}, headless = false)
	defer single_instance_stop(&primary)
	testing.expect(t, !should_exit && code == 0 && primary.active)

	// Headless mode never locks or forwards.
	headless_state: Single_Instance_State
	h_exit, h_code := single_instance_try_enter(&headless_state, {app_id = app_id}, headless = true)
	testing.expect(t, !h_exit && h_code == 0 && !headless_state.active)

	// Run a secondary instance enter in a worker thread while primary polls.
	Worker_Data :: struct {
		app_id:      string,
		args:        []string,
		should_exit: bool,
		exit_code:   int,
		done:        bool,
	}
	fwd_args := [?]string{"dagda-test://doc/42", "--extra", "plain.txt"}
	wd := Worker_Data{app_id = app_id, args = fwd_args[:]}
	th := thread.create_and_start_with_poly_data(&wd, proc(d: ^Worker_Data) {
		sec: Single_Instance_State
		d.should_exit, d.exit_code = single_instance_try_enter(
			&sec,
			{app_id = d.app_id, launch_args = d.args, has_launch_args = true},
			headless = false,
		)
		single_instance_stop(&sec)
		sync.atomic_store(&d.done, true)
	})
	defer thread.destroy(th)

	State :: struct {
		urls:        [dynamic]string,
		second_args: [dynamic]string,
		second_hits: int,
	}
	st: State
	defer {
		for u in st.urls { delete(u) }
		delete(st.urls)
		for a in st.second_args { delete(a) }
		delete(st.second_args)
	}

	h: Host
	h.single_instance = primary
	h.app = {
		user_data   = &st,
		url_schemes = {"dagda-test"},
		on_open_url = proc(data: rawptr, url: string) -> bool {
			s := (^State)(data)
			append(&s.urls, strings.clone(url))
			return true
		},
		on_second_instance = proc(data: rawptr, args: []string) -> bool {
			s := (^State)(data)
			s.second_hits += 1
			for a in args {
				append(&s.second_args, strings.clone(a))
			}
			return true
		},
	}

	rebuilt := false
	deadline := time.tick_now()
	for !sync.atomic_load(&wd.done) && time.duration_milliseconds(time.tick_since(deadline)) < 3000 {
		if host_poll_url_and_instance(&h) {
			rebuilt = true
		}
		time.sleep(2 * time.Millisecond)
	}
	thread.join(th)
	primary = h.single_instance

	testing.expect(t, wd.should_exit && wd.exit_code == 0, "secondary instance should forward and exit 0")
	testing.expect(t, rebuilt, "callback requested rebuild")
	testing.expect_value(t, h.single_instance.raise_count, 1)
	testing.expect_value(t, st.second_hits, 1)
	testing.expect_value(t, len(st.urls), 1)
	if len(st.urls) == 1 {
		testing.expect_value(t, st.urls[0], "dagda-test://doc/42")
	}
	testing.expect_value(t, len(st.second_args), 3)
	if len(st.second_args) == 3 {
		testing.expect_value(t, st.second_args[0], "dagda-test://doc/42")
		testing.expect_value(t, st.second_args[1], "--extra")
		testing.expect_value(t, st.second_args[2], "plain.txt")
	}

	// Second launch with empty args: raises window, calls on_second_instance, not on_open_url.
	wd2 := Worker_Data{app_id = app_id, args = nil}
	th2 := thread.create_and_start_with_poly_data(&wd2, proc(d: ^Worker_Data) {
		sec: Single_Instance_State
		d.should_exit, d.exit_code = single_instance_try_enter(
			&sec,
			{app_id = d.app_id, launch_args = nil, has_launch_args = true},
			headless = false,
		)
		single_instance_stop(&sec)
		sync.atomic_store(&d.done, true)
	})
	defer thread.destroy(th2)

	deadline = time.tick_now()
	for !sync.atomic_load(&wd2.done) && time.duration_milliseconds(time.tick_since(deadline)) < 3000 {
		_ = host_poll_url_and_instance(&h)
		time.sleep(2 * time.Millisecond)
	}
	thread.join(th2)
	primary = h.single_instance

	testing.expect(t, wd2.should_exit && wd2.exit_code == 0)
	testing.expect_value(t, h.single_instance.raise_count, 2)
	testing.expect_value(t, st.second_hits, 2)
	testing.expect_value(t, len(st.urls), 1)
}

@(test)
test_single_instance_recovers_stale_socket :: proc(t: ^testing.T) {
	sync.mutex_guard(&test_si_env_mu)
	base, rt_dir, prev, had_prev, ok_dir := test_si_make_runtime_dir(t)
	if !ok_dir { return }
	defer test_si_cleanup_runtime_dir(base, rt_dir, prev, had_prev)

	app_id := "dev.dagda.StaleSocketTest"
	lock_path, sock_path, ok := single_instance_paths(app_id, context.allocator)
	testing.expect(t, ok)
	defer delete(lock_path)
	defer delete(sock_path)

	// Simulate a crashed primary that left its Unix socket on disk without holding the lock.
	stale_fd, _, listen_ok := driver.listen_unix(sock_path)
	testing.expect(t, listen_ok)
	driver.close_socket(stale_fd)
	testing.expect(t, os.exists(sock_path))

	// A new primary must acquire the lock, remove the stale socket, and bind cleanly.
	state: Single_Instance_State
	should_exit, code := single_instance_try_enter(&state, {app_id = app_id}, headless = false)
	defer single_instance_stop(&state)
	testing.expect(t, !should_exit && code == 0 && state.active)
}

@(test)
test_driver_open_url_op :: proc(t: ^testing.T) {
	State :: struct {
		last:   string,
		count:  int,
		accept: bool,
	}
	st := State{accept = true}
	defer delete(st.last)

	h: Host
	h.app = {
		user_data = &st,
		on_open_url = proc(data: rawptr, url: string) -> bool {
			s := (^State)(data)
			delete(s.last)
			s.last = strings.clone(url)
			s.count += 1
			return s.accept
		},
	}

	dispatch_one :: proc(host: ^Host, raw: string) -> (reply: string, applied: bool) {
		req, ok := driver.parse_request(raw)
		if !ok {
			return strings.clone("parse_failed"), false
		}
		defer driver.request_destroy(&req)
		return host_open_url_op(host, {}, req)
	}

	// Valid URL -> delivered, handled=true, applied=true, raised
	r1, a1 := dispatch_one(&h, `{"op":"open-url","url":"dagda-demo://doc/7?tab=2"}`)
	defer delete(r1)
	testing.expect(t, a1 && strings.contains(r1, `"ok":true`) && strings.contains(r1, `"handled":true`), r1)
	testing.expect_value(t, st.last, "dagda-demo://doc/7?tab=2")
	testing.expect_value(t, st.count, 1)
	testing.expect_value(t, h.single_instance.raise_count, 1)

	// Handler declines rebuild -> handled=false, applied=false
	st.accept = false
	r2, a2 := dispatch_one(&h, `{"op":"open-url","url":"dagda-demo://noop"}`)
	defer delete(r2)
	testing.expect(t, !a2 && strings.contains(r2, `"ok":true`) && strings.contains(r2, `"handled":false`), r2)
	testing.expect_value(t, st.count, 2)

	// Malformed requests
	for bad in ([?]string{
		`{"op":"open-url"}`,
		`{"op":"open-url","url":""}`,
		`{"op":"open-url","url":"not-a-url"}`,
		`{"op":"open-url","url":"C:/windows/path"}`,
		`{"op":"open-url","url":42}`,
	}) {
		rb, ab := dispatch_one(&h, bad)
		defer delete(rb)
		testing.expectf(t, !ab && strings.contains(rb, `"Malformed_Request"`), "bad=%s got=%s", bad, rb)
	}
	testing.expect_value(t, st.count, 2)

	// App without on_open_url -> Not_Supported
	h_no_cb: Host
	r3, a3 := dispatch_one(&h_no_cb, `{"op":"open-url","url":"dagda-demo://x"}`)
	defer delete(r3)
	testing.expect(t, !a3 && strings.contains(r3, `"Not_Supported"`), r3)
}

@(test)
test_multi_open_url_op :: proc(t: ^testing.T) {
	State :: struct {
		last:  string,
		count: int,
	}
	st: State
	defer delete(st.last)

	sess: Window_Session
	sess.app = {
		user_data = &st,
		on_open_url = proc(data: rawptr, session: ^Window_Session, url: string) {
			_ = session
			s := (^State)(data)
			delete(s.last)
			s.last = strings.clone(url)
			s.count += 1
		},
	}
	req, ok := driver.parse_request(`{"op":"open-url","url":"dagda-demo://multi/9"}`)
	testing.expect(t, ok)
	defer driver.request_destroy(&req)

	reply, _ := multi_open_url_op(&sess, {}, req)
	defer delete(reply)
	testing.expect(t, strings.contains(reply, `"ok":true`), reply)
	testing.expect_value(t, st.last, "dagda-demo://multi/9")
	testing.expect_value(t, st.count, 1)
	testing.expect_value(t, sess.single_instance.raise_count, 1)
}
