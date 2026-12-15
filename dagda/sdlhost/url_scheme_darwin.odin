#+build darwin
package sdlhost

import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"
import sdl "vendor:sdl3"

// macOS Apple Event (kInternetEventClass / kAEGetURL) open-URL handler (#350).
//
// Registers an Objective-C target on [NSAppleEventManager sharedAppleEventManager]
// for eventClass 'GURL' and eventID 'GURL' before SDL finishes launching Cocoa.
// Both launch-time and runtime open-URL Apple Events are extracted from the
// event's keyDirectObject ('----') descriptor and queued into a thread-safe
// buffer drained on the host thread by host_poll_url_and_instance.

@(private = "file")
AE_INTERNET_EVENT_CLASS :: u32(0x4755524C) // 'GURL'
@(private = "file")
AE_GET_URL :: u32(0x4755524C) // 'GURL'
@(private = "file")
AE_KEY_DIRECT_OBJECT :: u32(0x2D2D2D2D) // '----'

@(private = "file")
AE_Obj :: ^NS.Object

@(private = "file")
ae_send :: intrinsics.objc_send

@(private = "file")
g_darwin_url_mu: sync.Mutex
@(private = "file")
g_darwin_url_count: int // atomic shadow of len(g_darwin_urls) for fast-path polling
@(private = "file")
g_darwin_urls: [dynamic]string
@(private = "file")
g_darwin_url_class: objc.Class
@(private = "file")
g_darwin_url_handler: AE_Obj
@(private = "file")
g_darwin_url_installed: bool
@(private = "file")
g_darwin_url_wake_type: u32

@(private = "file")
ae_lookup_class :: proc "contextless" (name: cstring) -> AE_Obj {
	return (AE_Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
darwin_url_enqueue :: proc(url: string) {
	if len(url) == 0 || !url_is_valid(url) {
		return
	}
	heap := runtime.heap_allocator()
	cloned, err := strings.clone(url, heap)
	if err != nil || len(cloned) != len(url) {
		if len(cloned) > 0 {
			delete(cloned, heap)
		}
		return
	}
	wake_type: u32
	sync.mutex_lock(&g_darwin_url_mu)
	if g_darwin_urls.allocator.procedure == nil {
		g_darwin_urls = make([dynamic]string, 0, 4, heap)
	}
	_, aerr := append(&g_darwin_urls, cloned)
	if aerr != nil {
		delete(cloned, heap)
	} else {
		sync.atomic_store(&g_darwin_url_count, len(g_darwin_urls))
		wake_type = g_darwin_url_wake_type
	}
	sync.mutex_unlock(&g_darwin_url_mu)

	if wake_type != 0 {
		ev: sdl.Event
		ev.type = sdl.EventType(wake_type)
		_ = sdl.PushEvent(&ev)
	}
}

// darwin_extract_url_from_descriptor extracts the UTF-8 URL string from an
// NSAppleEventDescriptor (either directly via keyDirectObject param or stringValue).
@(private = "package")
darwin_extract_url_from_event :: proc "c" (event: AE_Obj) -> cstring {
	if event == nil {
		return nil
	}
	desc := ae_send(AE_Obj, event, "paramDescriptorForKeyword:", AE_KEY_DIRECT_OBJECT)
	if desc == nil {
		return nil
	}
	ns_str := ae_send(AE_Obj, desc, "stringValue")
	if ns_str == nil {
		return nil
	}
	return ae_send(cstring, ns_str, "UTF8String")
}

@(private = "file")
darwin_handle_get_url_imp :: proc "c" (self: AE_Obj, _cmd: objc.SEL, event: AE_Obj, reply: AE_Obj) {
	_ = self
	_ = _cmd
	_ = reply
	context = runtime.default_context()
	cstr := darwin_extract_url_from_event(event)
	if cstr == nil {
		return
	}
	darwin_url_enqueue(string(cstr))
}

@(private = "file")
darwin_ensure_url_handler_class :: proc() -> objc.Class {
	if g_darwin_url_class != nil {
		return g_darwin_url_class
	}
	existing := objc.objc_lookUpClass("DagdaURLAppleEventHandler")
	if existing != nil {
		g_darwin_url_class = existing
		return existing
	}
	super := objc.objc_lookUpClass("NSObject")
	if super == nil {
		return nil
	}
	cls := objc.objc_allocateClassPair(super, "DagdaURLAppleEventHandler", 0)
	if cls == nil {
		return nil
	}
	sel := objc.sel_registerName("handleGetURLEvent:withReplyEvent:")
	if !objc.class_addMethod(cls, sel, objc.IMP(darwin_handle_get_url_imp), "v@:@@") {
		objc.objc_disposeClassPair(cls)
		return nil
	}
	objc.objc_registerClassPair(cls)
	g_darwin_url_class = cls
	return cls
}

// darwin_url_install registers the macOS GURL Apple Event handler when enabled.
// Safe to call before sdl.Init so launch-time Apple Events are captured.
@(private = "package")
darwin_url_install :: proc(enabled: bool) {
	if !enabled {
		return
	}
	sync.mutex_lock(&g_darwin_url_mu)
	if g_darwin_url_installed {
		sync.mutex_unlock(&g_darwin_url_mu)
		return
	}
	cls := darwin_ensure_url_handler_class()
	if cls == nil {
		sync.mutex_unlock(&g_darwin_url_mu)
		return
	}
	mgr_cls := ae_lookup_class("NSAppleEventManager")
	if mgr_cls == nil {
		sync.mutex_unlock(&g_darwin_url_mu)
		return
	}
	mgr := ae_send(AE_Obj, mgr_cls, "sharedAppleEventManager")
	if mgr == nil {
		sync.mutex_unlock(&g_darwin_url_mu)
		return
	}
	pool := ae_send(AE_Obj, ae_send(AE_Obj, ae_lookup_class("NSAutoreleasePool"), "alloc"), "init")
	defer if pool != nil { ae_send(nil, pool, "drain") }

	handler := ae_send(AE_Obj, ae_send(AE_Obj, AE_Obj(cls), "alloc"), "init")
	if handler == nil {
		sync.mutex_unlock(&g_darwin_url_mu)
		return
	}
	sel := objc.sel_registerName("handleGetURLEvent:withReplyEvent:")
	ae_send(
		nil,
		mgr,
		"setEventHandler:andSelector:forEventClass:andEventID:",
		handler,
		sel,
		AE_INTERNET_EVENT_CLASS,
		AE_GET_URL,
	)
	g_darwin_url_handler = handler
	g_darwin_url_installed = true
	sync.mutex_unlock(&g_darwin_url_mu)
}

@(private = "package")
darwin_url_set_wake :: proc(event_type: u32) {
	sync.mutex_lock(&g_darwin_url_mu)
	g_darwin_url_wake_type = event_type
	sync.mutex_unlock(&g_darwin_url_mu)
}

@(private = "package")
darwin_url_uninstall :: proc() {
	sync.mutex_lock(&g_darwin_url_mu)
	defer sync.mutex_unlock(&g_darwin_url_mu)
	g_darwin_url_wake_type = 0
	if g_darwin_url_installed {
		pool := ae_send(AE_Obj, ae_send(AE_Obj, ae_lookup_class("NSAutoreleasePool"), "alloc"), "init")
		if mgr_cls := ae_lookup_class("NSAppleEventManager"); mgr_cls != nil {
			if mgr := ae_send(AE_Obj, mgr_cls, "sharedAppleEventManager"); mgr != nil {
				ae_send(nil, mgr, "removeEventHandlerForEventClass:andEventID:", AE_INTERNET_EVENT_CLASS, AE_GET_URL)
			}
		}
		if g_darwin_url_handler != nil {
			ae_send(nil, g_darwin_url_handler, "release")
			g_darwin_url_handler = nil
		}
		if pool != nil {
			ae_send(nil, pool, "drain")
		}
		g_darwin_url_installed = false
	}
	heap := runtime.heap_allocator()
	for s in g_darwin_urls {
		delete(s, heap)
	}
	delete(g_darwin_urls)
	g_darwin_urls = {}
	sync.atomic_store(&g_darwin_url_count, 0)
}

@(private = "package")
darwin_url_has_pending :: proc() -> bool {
	return sync.atomic_load(&g_darwin_url_count) > 0
}

// darwin_url_drain moves any queued Apple Event URLs into out (cloned with
// out's allocator) and frees the internal heap copies.
@(private = "package")
darwin_url_drain :: proc(out: ^[dynamic]string) -> bool {
	if !darwin_url_has_pending() {
		return false
	}
	sync.mutex_lock(&g_darwin_url_mu)
	defer sync.mutex_unlock(&g_darwin_url_mu)
	if len(g_darwin_urls) == 0 {
		sync.atomic_store(&g_darwin_url_count, 0)
		return false
	}
	heap := runtime.heap_allocator()
	alloc := out.allocator.procedure != nil ? out.allocator : context.allocator
	for s in g_darwin_urls {
		if cloned, err := strings.clone(s, alloc); err == nil {
			append(out, cloned)
		}
		delete(s, heap)
	}
	clear(&g_darwin_urls)
	sync.atomic_store(&g_darwin_url_count, 0)
	return len(out) > 0
}
