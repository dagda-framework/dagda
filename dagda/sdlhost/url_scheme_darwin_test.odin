#+test
#+build darwin
package sdlhost

import "base:intrinsics"
import "core:strings"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import "core:testing"

@(test)
test_darwin_apple_event_url_delivery :: proc(t: ^testing.T) {
	// In-process test of our NSAppleEventManager GURL handler using a real
	// NSAppleEventDescriptor. Does NOT touch LaunchServices or register any scheme.
	darwin_url_install(true)
	defer darwin_url_uninstall()

	pool := intrinsics.objc_send(^NS.Object, intrinsics.objc_send(^NS.Object, (^NS.Object)(objc.objc_lookUpClass("NSAutoreleasePool")), "alloc"), "init")
	defer if pool != nil { intrinsics.objc_send(nil, pool, "drain") }

	desc_cls := (^NS.Object)(objc.objc_lookUpClass("NSAppleEventDescriptor"))
	str_cls := (^NS.Object)(objc.objc_lookUpClass("NSString"))
	testing.expect(t, desc_cls != nil && str_cls != nil)
	if desc_cls == nil || str_cls == nil { return }

	want := "dagda-demo://apple-event/42?src=test"
	ns_url := intrinsics.objc_send(^NS.Object, str_cls, "stringWithUTF8String:", cstring("dagda-demo://apple-event/42?src=test"))
	url_desc := intrinsics.objc_send(^NS.Object, desc_cls, "descriptorWithString:", ns_url)
	ae_event := intrinsics.objc_send(
		^NS.Object,
		desc_cls,
		"appleEventWithEventClass:eventID:targetDescriptor:returnID:transactionID:",
		u32(0x4755524C), // 'GURL'
		u32(0x4755524C), // 'GURL'
		(^NS.Object)(nil),
		i16(0),
		i32(0),
	)
	testing.expect(t, url_desc != nil && ae_event != nil)
	if url_desc == nil || ae_event == nil { return }
	intrinsics.objc_send(nil, ae_event, "setParamDescriptor:forKeyword:", url_desc, u32(0x2D2D2D2D)) // '----'

	handler_cls := (^NS.Object)(objc.objc_lookUpClass("DagdaURLAppleEventHandler"))
	testing.expect(t, handler_cls != nil)
	if handler_cls == nil { return }
	handler := intrinsics.objc_send(^NS.Object, intrinsics.objc_send(^NS.Object, handler_cls, "alloc"), "init")
	defer if handler != nil { intrinsics.objc_send(nil, handler, "release") }
	intrinsics.objc_send(nil, handler, "handleGetURLEvent:withReplyEvent:", ae_event, (^NS.Object)(nil))

	testing.expect(t, darwin_url_has_pending())

	State :: struct {
		got: string,
	}
	st: State
	defer delete(st.got)
	h: Host
	h.app = {
		user_data = &st,
		on_open_url = proc(data: rawptr, url: string) -> bool {
			s := (^State)(data)
			delete(s.got)
			s.got = strings.clone(url)
			return true
		},
	}

	rebuilt := host_poll_url_and_instance(&h)
	testing.expect(t, rebuilt)
	testing.expect_value(t, st.got, want)
	testing.expect_value(t, h.single_instance.raise_count, 1)
	testing.expect(t, !darwin_url_has_pending())
}
