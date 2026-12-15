#+test
package sdlhost

import "core:crypto"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
cred_test_unique_service :: proc(buf: []u8) -> string {
	rnd: [8]u8
	crypto.rand_bytes(rnd[:])
	val: u64
	for b in rnd {
		val = (val << 8) | u64(b)
	}
	if val == 0 {
		val = u64(time.now()._nsec)
	}
	return fmt.bprintf(buf, "dev.dagda.test.%d.%016x", os.get_pid(), val)
}

@(test)
test_credential_invalid_arguments :: proc(t: ^testing.T) {
	bad_utf8_bytes := [?]u8{0xff, 0xfe}
	with_nul_bytes := [?]u8{'a', 0, 'b'}
	bad_utf8 := string(bad_utf8_bytes[:])
	with_nul := string(with_nul_bytes[:])

	testing.expect_value(t, credential_set("", "acct", "secret"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_set("svc", "", "secret"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_set(with_nul, "acct", "secret"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_set("svc", with_nul, "secret"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_set(bad_utf8, "acct", "secret"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_set("svc", bad_utf8, "secret"), Credential_Error.Invalid_Argument)

	s, err := credential_get("", "acct")
	testing.expect_value(t, s, "")
	testing.expect_value(t, err, Credential_Error.Invalid_Argument)

	s, err = credential_get("svc", "")
	testing.expect_value(t, s, "")
	testing.expect_value(t, err, Credential_Error.Invalid_Argument)

	s, err = credential_get(with_nul, "acct")
	testing.expect_value(t, s, "")
	testing.expect_value(t, err, Credential_Error.Invalid_Argument)

	testing.expect_value(t, credential_delete("", "acct"), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_delete("svc", ""), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_delete("svc", with_nul), Credential_Error.Invalid_Argument)
	testing.expect_value(t, credential_delete("svc", bad_utf8), Credential_Error.Invalid_Argument)
}

@(test)
test_credential_error_string_and_zeroing :: proc(t: ^testing.T) {
	for e in Credential_Error {
		msg := credential_error_string(e)
		testing.expectf(t, len(msg) > 0, "empty error string for %v", e)
	}

	buf := [?]u8{'s', 'e', 'c', 'r', 'e', 't'}
	credential_zero(buf[:])
	for b in buf {
		testing.expect_value(t, b, u8(0))
	}

	secret, cerr := strings.clone("ephemeral-token-value")
	testing.expect(t, cerr == nil)
	credential_secret_destroy(&secret)
	testing.expect_value(t, secret, "")

	// Destroying an already-empty or nil secret is a safe no-op.
	credential_secret_destroy(&secret)
	credential_secret_destroy(nil)
}

@(test)
test_credential_target_name_encoding :: proc(t: ^testing.T) {
	t1, ok1 := credential_encode_target_name("com.acme.notes", "alice@acme.com")
	defer delete(t1)
	testing.expect(t, ok1)
	testing.expect_value(t, t1, "com.acme.notes:alice@acme.com")

	// Injectivity with ':' and '\\' in service or account.
	a, oka := credential_encode_target_name("a:b", "c")
	defer delete(a)
	b, okb := credential_encode_target_name("a", "b:c")
	defer delete(b)
	testing.expect(t, oka && okb)
	testing.expect(t, a != b)

	c, okc := credential_encode_target_name("a\\:b", "c")
	defer delete(c)
	d, okd := credential_encode_target_name("a\\", "b:c")
	defer delete(d)
	testing.expect(t, okc && okd)
	testing.expect(t, c != d)
	testing.expect(t, c != a)
}

@(test)
test_credential_platform_error_mapping :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		testing.expect_value(t, darwin_credential_map_status(0), Credential_Error.None)
		testing.expect_value(t, darwin_credential_map_status(-25300), Credential_Error.Not_Found)         // errSecItemNotFound
		testing.expect_value(t, darwin_credential_map_status(-25291), Credential_Error.Unavailable)       // errSecNotAvailable
		testing.expect_value(t, darwin_credential_map_status(-25294), Credential_Error.Unavailable)       // errSecNoSuchKeychain
		testing.expect_value(t, darwin_credential_map_status(-25295), Credential_Error.Unavailable)       // errSecInvalidKeychain
		testing.expect_value(t, darwin_credential_map_status(-25308), Credential_Error.Locked)            // errSecInteractionNotAllowed
		testing.expect_value(t, darwin_credential_map_status(-25293), Credential_Error.Access_Denied)     // errSecAuthFailed
		testing.expect_value(t, darwin_credential_map_status(-128), Credential_Error.Access_Denied)       // errSecUserCanceled
		testing.expect_value(t, darwin_credential_map_status(-34018), Credential_Error.Access_Denied)     // errSecMissingEntitlement
		testing.expect_value(t, darwin_credential_map_status(-108), Credential_Error.Out_Of_Memory)       // errSecAllocate
		testing.expect_value(t, darwin_credential_map_status(-50), Credential_Error.Invalid_Argument)     // errSecParam
		testing.expect_value(t, darwin_credential_map_status(-99999), Credential_Error.Failed)
	} else when ODIN_OS == .Windows {
		testing.expect_value(t, windows_credential_map_error(0), Credential_Error.None)
		testing.expect_value(t, windows_credential_map_error(1168), Credential_Error.Not_Found)
		testing.expect_value(t, windows_credential_map_error(1312), Credential_Error.Unavailable)
		testing.expect_value(t, windows_credential_map_error(1722), Credential_Error.Unavailable)
		testing.expect_value(t, windows_credential_map_error(1062), Credential_Error.Unavailable)
		testing.expect_value(t, windows_credential_map_error(5), Credential_Error.Access_Denied)
		testing.expect_value(t, windows_credential_map_error(1223), Credential_Error.Access_Denied)
		testing.expect_value(t, windows_credential_map_error(87), Credential_Error.Invalid_Argument)
		testing.expect_value(t, windows_credential_map_error(2202), Credential_Error.Invalid_Argument)
		testing.expect_value(t, windows_credential_map_error(8), Credential_Error.Out_Of_Memory)
		testing.expect_value(t, windows_credential_map_error(99999), Credential_Error.Failed)

		// Windows CredWriteW caps CredentialBlobSize at 2560 bytes.
		oversized := make([]u8, 2561)
		defer delete(oversized)
		for &b in oversized {
			b = 'x'
		}
		testing.expect_value(t, credential_set("dev.dagda.test.oversized", "acct", string(oversized)), Credential_Error.Invalid_Argument)
	} else when ODIN_OS == .Linux {
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.ServiceUnknown"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.NameHasNoOwner"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.NoServer"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.FileNotFound"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.Disconnected"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.NotSupported"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.Spawn.ServiceNotFound"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.Spawn.ExecFailed"), Credential_Error.Unavailable)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.Secret.Error.IsLocked"), Credential_Error.Locked)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.Secret.Error.NoSuchObject"), Credential_Error.Not_Found)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.UnknownObject"), Credential_Error.Not_Found)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.AccessDenied"), Credential_Error.Access_Denied)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.NoMemory"), Credential_Error.Out_Of_Memory)
		testing.expect_value(t, linux_credential_map_dbus_error("org.freedesktop.DBus.Error.InvalidArgs"), Credential_Error.Invalid_Argument)
		testing.expect_value(t, linux_credential_map_dbus_error("org.example.Unknown"), Credential_Error.Failed)
	}
}

when ODIN_OS == .Linux {
	@(test)
	test_credential_linux_no_keyring_returns_unavailable :: proc(t: ^testing.T) {
		prev, had_prev := os.lookup_env("DBUS_SESSION_BUS_ADDRESS", context.allocator)
		defer {
			if had_prev {
				_ = os.set_env("DBUS_SESSION_BUS_ADDRESS", prev)
				delete(prev)
			} else {
				_ = os.unset_env("DBUS_SESSION_BUS_ADDRESS")
			}
		}

		// Explicit empty bus address -> .Unavailable.
		_ = os.set_env("DBUS_SESSION_BUS_ADDRESS", "")
		testing.expect_value(t, credential_set("dev.dagda.test.nokeyring", "acct", "tok"), Credential_Error.Unavailable)
		got_empty, err_empty := credential_get("dev.dagda.test.nokeyring", "acct")
		testing.expect_value(t, got_empty, "")
		testing.expect_value(t, err_empty, Credential_Error.Unavailable)
		testing.expect_value(t, credential_delete("dev.dagda.test.nokeyring", "acct"), Credential_Error.Unavailable)

		// Unreachable socket address -> .Unavailable.
		_ = os.set_env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/tmp/dagda-nonexistent-dbus-351.sock")
		testing.expect_value(t, credential_set("dev.dagda.test.nokeyring", "acct", "tok"), Credential_Error.Unavailable)
		got_bad, err_bad := credential_get("dev.dagda.test.nokeyring", "acct")
		testing.expect_value(t, got_bad, "")
		testing.expect_value(t, err_bad, Credential_Error.Unavailable)
		testing.expect_value(t, credential_delete("dev.dagda.test.nokeyring", "acct"), Credential_Error.Unavailable)
	}
}

@(private = "file")
Cred_Worker_Job :: struct {
	service:     string,
	account:     string,
	secret:      string,
	set_err:     Credential_Error,
	get_err:     Credential_Error,
	delete_err:  Credential_Error,
	matched:     bool,
}

@(private = "file")
cred_worker_proc :: proc(data: rawptr) {
	job := (^Cred_Worker_Job)(data)
	job.set_err = credential_set(job.service, job.account, job.secret)
	if job.set_err == .None {
		got, gerr := credential_get(job.service, job.account)
		defer credential_secret_destroy(&got)
		job.get_err = gerr
		job.matched = (gerr == .None && got == job.secret)
	}
	job.delete_err = credential_delete(job.service, job.account)
}

@(test)
test_credential_roundtrip_set_get_overwrite_delete :: proc(t: ^testing.T) {
	svc_buf: [96]u8
	service := cred_test_unique_service(svc_buf[:])

	// Always clean up every item this test could create, leaving the OS
	// credential store exactly as we found it.
	defer {
		_ = credential_delete(service, "primary")
		_ = credential_delete(service, "secondary")
		_ = credential_delete(service, "empty")
		_ = credential_delete(service, "worker")
	}

	// Probe availability by writing our unique test entry.
	set_err := credential_set(service, "primary", "tok-initial-αβγ-1234")
	if set_err == .Unavailable || set_err == .Locked || set_err == .Unsupported {
		log.infof("SKIP test_credential_roundtrip_set_get_overwrite_delete: %s (%v)", credential_error_string(set_err), set_err)
		return
	}
	testing.expect_value(t, set_err, Credential_Error.None)
	if set_err != .None {
		return
	}

	// Get returns the stored secret.
	got1, err1 := credential_get(service, "primary")
	defer credential_secret_destroy(&got1)
	testing.expect_value(t, err1, Credential_Error.None)
	testing.expect_value(t, got1, "tok-initial-αβγ-1234")

	// Overwrite updates the existing item in place.
	testing.expect_value(t, credential_set(service, "primary", "tok-rotated-日本語-5678"), Credential_Error.None)
	got2, err2 := credential_get(service, "primary")
	defer credential_secret_destroy(&got2)
	testing.expect_value(t, err2, Credential_Error.None)
	testing.expect_value(t, got2, "tok-rotated-日本語-5678")

	// A second account under the same service is isolated from the first.
	testing.expect_value(t, credential_set(service, "secondary", "tok-second-account"), Credential_Error.None)
	got_sec, err_sec := credential_get(service, "secondary")
	defer credential_secret_destroy(&got_sec)
	testing.expect_value(t, err_sec, Credential_Error.None)
	testing.expect_value(t, got_sec, "tok-second-account")

	got_pri_again, err_pri_again := credential_get(service, "primary")
	defer credential_secret_destroy(&got_pri_again)
	testing.expect_value(t, err_pri_again, Credential_Error.None)
	testing.expect_value(t, got_pri_again, "tok-rotated-日本語-5678")

	// Empty secret round-trips cleanly.
	testing.expect_value(t, credential_set(service, "empty", ""), Credential_Error.None)
	got_empty, err_empty := credential_get(service, "empty")
	defer credential_secret_destroy(&got_empty)
	testing.expect_value(t, err_empty, Credential_Error.None)
	testing.expect_value(t, got_empty, "")

	// Calls are safe from a worker thread (their intended call site).
	job := Cred_Worker_Job{
		service = service,
		account = "worker",
		secret  = "tok-from-worker-thread-99",
	}
	w := thread.create_and_start_with_data(&job, cred_worker_proc)
	testing.expect(t, w != nil)
	if w != nil {
		thread.join(w)
		thread.destroy(w)
		testing.expect_value(t, job.set_err, Credential_Error.None)
		testing.expect_value(t, job.get_err, Credential_Error.None)
		testing.expect(t, job.matched)
		testing.expect_value(t, job.delete_err, Credential_Error.None)
	}

	// Delete removes the item; subsequent get and delete report .Not_Found.
	testing.expect_value(t, credential_delete(service, "primary"), Credential_Error.None)
	got_after, err_after := credential_get(service, "primary")
	defer credential_secret_destroy(&got_after)
	testing.expect_value(t, got_after, "")
	testing.expect_value(t, err_after, Credential_Error.Not_Found)
	testing.expect_value(t, credential_delete(service, "primary"), Credential_Error.Not_Found)

	testing.expect_value(t, credential_delete(service, "secondary"), Credential_Error.None)
	testing.expect_value(t, credential_delete(service, "empty"), Credential_Error.None)
}
