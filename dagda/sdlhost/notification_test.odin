#+test
package sdlhost

import "core:strings"
import "core:testing"
import "dagda:dagda/driver"

@(test)
test_notification_guards_off_host_and_in_builder :: proc(t: ^testing.T) {
	// Outside any host callback: every API refuses cleanly.
	prev_d := dispatch_host
	prev_c := callback_host
	prev_b := dispatch_in_builder
	dispatch_host = nil
	callback_host = nil
	dispatch_in_builder = false
	defer {
		dispatch_host = prev_d
		callback_host = prev_c
		dispatch_in_builder = prev_b
	}

	testing.expect_value(t, post_notification({id = "a", title = "Hi"}), Notification_Error.No_Host)
	testing.expect_value(t, withdraw_notification("a"), Notification_Error.No_Host)
	testing.expect_value(t, request_notification_permission(), Notification_Error.No_Host)
	testing.expect_value(t, set_unread_badge({kind = .Count, count = 2}), false)
	testing.expect_value(t, request_attention(.Briefly), false)
	testing.expect_value(t, notification_permission(), Notification_Permission.Unknown)
	testing.expect_value(t, unread_badge(), Unread_Badge{})

	// Inside a view/canvas builder: side-effecting calls are also refused.
	h: Host
	defer host_destroy_notifications(&h)
	dispatch_host = &h
	dispatch_in_builder = true
	testing.expect_value(t, post_notification({id = "a", title = "Hi"}), Notification_Error.No_Host)
	testing.expect_value(t, withdraw_notification("a"), Notification_Error.No_Host)
	testing.expect_value(t, request_notification_permission(), Notification_Error.No_Host)
	testing.expect_value(t, set_unread_badge({kind = .Dot}), false)
	testing.expect_value(t, request_attention(.Until_Focused), false)
}

@(test)
test_notification_post_replace_withdraw_and_driver_ops :: proc(t: ^testing.T) {
	Activated_Rec :: struct {
		count:         int,
		last_id:       [64]u8,
		last_id_len:   int,
		cleared_badge: bool,
	}
	on_notif :: proc(ud: rawptr, ev: Notification_Event) -> bool {
		rec := (^Activated_Rec)(ud)
		rec.count += 1
		n := min(len(ev.id), len(rec.last_id))
		copy(rec.last_id[:n], ev.id[:n])
		rec.last_id_len = n
		// Host-thread APIs work inside App.on_notification.
		rec.cleared_badge = set_unread_badge({kind = .None})
		return true
	}

	rec: Activated_Rec
	h: Host
	h.app.user_data = &rec
	h.app.on_notification = on_notif
	defer host_destroy_notifications(&h)

	srv: driver.Server
	testing.expect_value(t, notification_register_ops(&srv, &h), driver.Host_Op_Error.None)

	// Verify op access classes.
	acc, ok := driver.op_access(&srv, "notifications")
	testing.expect(t, ok && acc == .Read)
	acc, ok = driver.op_access(&srv, "notification-activate")
	testing.expect(t, ok && acc == .Mutate)
	acc, ok = driver.op_access(&srv, "notification-mode")
	testing.expect(t, ok && acc == .Mutate)

	prev_d := dispatch_host
	prev_c := callback_host
	dispatch_host = &h
	callback_host = &h
	defer {
		dispatch_host = prev_d
		callback_host = prev_c
	}

	// Input validation.
	testing.expect_value(t, post_notification({id = "", title = "Hi"}), Notification_Error.Invalid_Id)
	testing.expect_value(t, post_notification({id = "m1", title = ""}), Notification_Error.Invalid_Title)
	testing.expect_value(t, withdraw_notification(""), Notification_Error.Invalid_Id)
	testing.expect_value(t, withdraw_notification("missing"), Notification_Error.Not_Found)

	// Post two notifications; replace the first by same ID.
	testing.expect_value(t, post_notification({id = "m1", title = "First", body = "Old body", image_path = "/tmp/a.png"}), Notification_Error.None)
	testing.expect_value(t, post_notification({id = "m1", title = "First Updated", body = "New body", image_path = "/tmp/b.png"}), Notification_Error.None)
	testing.expect_value(t, post_notification({id = "m2", title = "Second", body = "Hello"}), Notification_Error.None)
	testing.expect_value(t, len(h.notifications.posted), 2)

	// Badge and attention state.
	testing.expect(t, set_unread_badge({kind = .Count, count = 4}))
	testing.expect_value(t, unread_badge(), Unread_Badge{kind = .Count, count = 4})
	testing.expect(t, request_attention(.Until_Focused))

	// Query via driver op "notifications".
	list_reply, list_applied := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"notifications"}`)
	defer delete(list_reply)
	testing.expect(t, !list_applied)
	testing.expect(t, strings.contains(list_reply, `"ok":true`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"id":"m1"`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"title":"First Updated"`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"body":"New body"`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"image_path":"/tmp/b.png"`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"id":"m2"`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"badge":{"kind":"count","count":4}`), list_reply)
	testing.expect(t, strings.contains(list_reply, `"attention":"until_focused"`), list_reply)

	// Focus gained clears .Until_Focused attention.
	host_notifications_on_focus_gained(&h)
	testing.expect_value(t, h.notifications.attention, Attention_Mode.Cancel)

	// Withdraw m2.
	testing.expect_value(t, withdraw_notification("m2"), Notification_Error.None)
	testing.expect_value(t, withdraw_notification("m2"), Notification_Error.Not_Found)
	testing.expect_value(t, len(h.notifications.posted), 1)

	// Activate missing / invalid IDs via driver op.
	err_missing, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"notification-activate","id":"m2"}`)
	defer delete(err_missing)
	testing.expect(t, strings.contains(err_missing, `"Notification_Not_Found"`), err_missing)

	err_empty, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"notification-activate","id":""}`)
	defer delete(err_empty)
	testing.expect(t, strings.contains(err_empty, `"Invalid_Notification_Id"`), err_empty)

	// Activate m1 via driver op: raises window, calls on_notification, removes m1, requests rebuild.
	act_reply, act_applied := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"notification-activate","id":"m1"}`)
	defer delete(act_reply)
	testing.expect(t, act_applied)
	testing.expect(t, strings.contains(act_reply, `"activated":true`), act_reply)
	testing.expect(t, strings.contains(act_reply, `"raised":true`), act_reply)
	testing.expect_value(t, rec.count, 1)
	testing.expect_value(t, string(rec.last_id[:rec.last_id_len]), "m1")
	testing.expect(t, rec.cleared_badge)
	testing.expect_value(t, unread_badge(), Unread_Badge{kind = .None, count = 0})
	testing.expect_value(t, h.notifications.raise_count, u64(1))
	testing.expect_value(t, len(h.notifications.posted), 0)
}

@(test)
test_notification_badge_normalization_and_attention :: proc(t: ^testing.T) {
	h: Host
	defer host_destroy_notifications(&h)

	prev_d := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_d

	// Non-positive count normalizes to .None.
	testing.expect(t, set_unread_badge({kind = .Count, count = 0}))
	testing.expect_value(t, unread_badge(), Unread_Badge{kind = .None, count = 0})
	testing.expect(t, set_unread_badge({kind = .Count, count = -7}))
	testing.expect_value(t, unread_badge(), Unread_Badge{kind = .None, count = 0})

	// Dot ignores count field.
	testing.expect(t, set_unread_badge({kind = .Dot, count = 99}))
	testing.expect_value(t, unread_badge(), Unread_Badge{kind = .Dot, count = 0})

	// Attention transitions.
	testing.expect(t, request_attention(.Briefly))
	testing.expect_value(t, h.notifications.attention, Attention_Mode.Briefly)
	testing.expect(t, request_attention(.Cancel))
	testing.expect_value(t, h.notifications.attention, Attention_Mode.Cancel)
}

@(test)
test_notification_permission_and_async_inbox :: proc(t: ^testing.T) {
	Perm_Rec :: struct {
		called: bool,
		perm:   Notification_Permission,
		err:    Notification_Error,
	}
	on_perm :: proc(ud: rawptr, perm: Notification_Permission, err: Notification_Error) -> bool {
		r := (^Perm_Rec)(ud)
		r.called = true
		r.perm = perm
		r.err = err
		return true
	}

	Act_Rec :: struct {
		called: bool,
		id:     [32]u8,
		id_len: int,
	}
	on_notif :: proc(ud: rawptr, ev: Notification_Event) -> bool {
		r := (^Act_Rec)(ud)
		r.called = true
		n := min(len(ev.id), len(r.id))
		copy(r.id[:n], ev.id[:n])
		r.id_len = n
		return true
	}

	act_rec: Act_Rec
	perm_rec: Perm_Rec
	h: Host
	h.app.user_data = &act_rec
	h.app.on_notification = on_notif

	srv: driver.Server
	testing.expect_value(t, notification_register_ops(&srv, &h), driver.Host_Op_Error.None)

	prev_d := dispatch_host
	dispatch_host = &h
	defer dispatch_host = prev_d

	// Permission request delivers asynchronously on host_poll_notifications.
	testing.expect_value(t, request_notification_permission(on_perm, &perm_rec), Notification_Error.None)
	testing.expect(t, !perm_rec.called)
	testing.expect(t, host_poll_notifications(&h))
	testing.expect(t, perm_rec.called)
	testing.expect_value(t, perm_rec.perm, Notification_Permission.Granted)
	testing.expect_value(t, perm_rec.err, Notification_Error.None)

	// Native async activation delivered via inbox + host_poll_notifications.
	testing.expect_value(t, post_notification({id = "async-1", title = "Async"}), Notification_Error.None)
	box := notification_ensure_inbox(&h)
	testing.expect(t, box != nil)
	notification_inbox_retain(box)
	notification_inbox_push_activation(box, "async-1")
	testing.expect(t, host_poll_notifications(&h))
	testing.expect(t, act_rec.called)
	testing.expect_value(t, string(act_rec.id[:act_rec.id_len]), "async-1")
	testing.expect_value(t, h.notifications.raise_count, u64(1))
	testing.expect_value(t, len(h.notifications.posted), 0)

	// Driver notification-mode: denied blocks posting.
	mode_reply, _ := driver.server_dispatch_line(&srv, {}, nil, nil, {}, false, `{"op":"notification-mode","automated":true,"permission":"denied"}`)
	defer delete(mode_reply)
	testing.expect(t, strings.contains(mode_reply, `"permission":"denied"`), mode_reply)
	testing.expect_value(t, post_notification({id = "blocked", title = "Blocked"}), Notification_Error.Denied)

	// Teardown marks inbox closed; late native pushes are ignored safely without leaking.
	host_destroy_notifications(&h)
	notification_inbox_push_activation(box, "late-after-close")
	notification_inbox_release(box)
}

when ODIN_OS == .Darwin {
	@(test)
	test_notification_darwin_bare_binary_returns_not_bundled :: proc(t: ^testing.T) {
		// Bare test executable is not a .app bundle with CFBundleIdentifier.
		// Must return .Not_Bundled without touching UNUserNotificationCenter.
		testing.expect(t, !darwin_has_app_bundle(), "bare test binary should not report an app bundle")
		h: Host
		defer host_destroy_notifications(&h)
		testing.expect_value(t, notification_platform_request_permission(&h), Notification_Error.Not_Bundled)
		testing.expect_value(t, notification_platform_post(&h, {id = "n1", title = "Test"}), Notification_Error.Not_Bundled)
		testing.expect(t, len(notification_error_string(.Not_Bundled)) > 0)
	}
}
