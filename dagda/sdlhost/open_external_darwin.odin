#+build darwin
package sdlhost

import "base:intrinsics"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"

// macOS backend for open_url, open_path and reveal_in_file_manager (#433):
// NSWorkspace, which Apple documents as safe to use from any thread. Each
// call runs on the request's worker thread inside its own autorelease pool.

foreign import open_objc "system:objc"

@(private = "file", default_calling_convention = "c")
foreign open_objc {
	@(link_name = "objc_autoreleasePoolPush")
	open_pool_push :: proc() -> rawptr ---
	@(link_name = "objc_autoreleasePoolPop")
	open_pool_pop :: proc(pool: rawptr) ---
}

@(private = "file")
Obj :: ^NS.Object

@(private = "file")
send :: intrinsics.objc_send

@(private = "file")
open_cls :: proc "contextless" (name: cstring) -> Obj {
	return (Obj)(objc.objc_lookUpClass(name))
}

// open_ns_str returns an autoreleased NSString holding the UTF-8 bytes of s.
@(private = "file")
open_ns_str :: proc "contextless" (s: string) -> Obj {
	str := send(Obj, open_cls("NSString"), "alloc")
	if str == nil {
		return nil
	}
	str = send(Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4) /* UTF-8 */)
	if str == nil {
		return nil
	}
	return send(Obj, str, "autorelease")
}

@(private = "file")
open_workspace :: proc "contextless" () -> Obj {
	cls := open_cls("NSWorkspace")
	if cls == nil {
		return nil
	}
	return send(Obj, cls, "sharedWorkspace")
}

@(private = "file")
open_file_url :: proc "contextless" (path: string) -> Obj {
	s := open_ns_str(path)
	if s == nil {
		return nil
	}
	return send(Obj, open_cls("NSURL"), "fileURLWithPath:", s)
}

@(private = "file")
open_ns_url :: proc "contextless" (url: Obj) -> bool {
	ws := open_workspace()
	if ws == nil || url == nil {
		return false
	}
	return bool(send(NS.BOOL, ws, "openURL:", url))
}

@(private = "package")
platform_open_url :: proc(url: string) -> bool {
	pool := open_pool_push()
	defer open_pool_pop(pool)
	s := open_ns_str(url)
	if s == nil {
		return false
	}
	return open_ns_url(send(Obj, open_cls("NSURL"), "URLWithString:", s))
}

@(private = "package")
platform_open_path :: proc(path: string) -> bool {
	pool := open_pool_push()
	defer open_pool_pop(pool)
	return open_ns_url(open_file_url(path))
}

@(private = "package")
platform_reveal :: proc(path: string) -> bool {
	pool := open_pool_push()
	defer open_pool_pop(pool)
	ws := open_workspace()
	url := open_file_url(path)
	if ws == nil || url == nil {
		return false
	}
	urls := send(Obj, open_cls("NSArray"), "arrayWithObject:", url)
	if urls == nil {
		return false
	}
	// activateFileViewerSelectingURLs: returns nothing; the path was checked
	// to exist before the request was accepted.
	send(nil, ws, "activateFileViewerSelectingURLs:", urls)
	return true
}
