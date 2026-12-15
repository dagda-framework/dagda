#+build darwin
package sdlhost

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import cf "core:sys/darwin/CoreFoundation"
import NS "core:sys/darwin/Foundation"
import objc "core:sys/darwin/ObjectiveC"

// macOS system notifications (UNUserNotificationCenter) and Dock badge
// (NSApplication.sharedApplication.dockTile) (#348).
//
// Important macOS constraint: UNUserNotificationCenter requires the process
// to be running inside a bundled .app with a CFBundleIdentifier in Info.plist.
// Calling [UNUserNotificationCenter currentNotificationCenter] from a bare
// binary throws an Objective-C NSInternalInconsistencyException and aborts.
// darwin_has_app_bundle() checks the main bundle before touching
// UserNotifications.framework; bare binaries return Notification_Error.Not_Bundled
// cleanly. UserNotifications.framework is also loaded dynamically on demand so
// bare binaries and apps that never post notifications do not load it.

foreign import notif_objc "system:objc"
foreign import notif_system "system:System"

@(private = "file", default_calling_convention = "c")
foreign notif_objc {
	@(link_name = "objc_autoreleasePoolPush")
	darwin_notif_pool_push :: proc() -> rawptr ---
	@(link_name = "objc_autoreleasePoolPop")
	darwin_notif_pool_pop  :: proc(pool: rawptr) ---
}

@(private = "file")
foreign notif_system {
	_NSConcreteGlobalBlock: intrinsics.objc_class
}

@(private = "file")
Obj :: ^NS.Object

@(private = "file")
send :: intrinsics.objc_send

@(private = "file")
K_CF_STRING_ENCODING_UTF8 :: cf.StringEncoding(0x08000100)

// UNAuthorizationOptions: Badge (1<<0) | Sound (1<<1) | Alert (1<<2)
@(private = "file")
UN_AUTH_OPTIONS_DEFAULT :: NS.UInteger((1 << 0) | (1 << 1) | (1 << 2))

// UNNotificationPresentationOptions (macOS 11+): Sound (1<<1) | List (1<<3) | Banner (1<<4)
@(private = "file")
UN_PRESENTATION_OPTIONS_DEFAULT :: NS.UInteger((1 << 1) | (1 << 3) | (1 << 4))

// Objective-C ABI block structures for global completion handlers and invoking
// Apple-supplied completion blocks.
@(private = "file")
Objc_Block_Descriptor :: struct {
	reserved: c.ulong,
	size:     c.ulong,
}

@(private = "file")
Objc_Global_Block :: struct {
	isa:        rawptr,
	flags:      c.int,
	reserved:   c.int,
	invoke:     rawptr,
	descriptor: ^Objc_Block_Descriptor,
}

@(private = "file")
Objc_Block_Void :: struct {
	isa:      rawptr,
	flags:    c.int,
	reserved: c.int,
	invoke:   proc "c" (block: rawptr),
}

@(private = "file")
Objc_Block_UInt :: struct {
	isa:      rawptr,
	flags:    c.int,
	reserved: c.int,
	invoke:   proc "c" (block: rawptr, value: NS.UInteger),
}

@(private = "file")
BLOCK_IS_GLOBAL :: c.int(1 << 28)

@(private = "package")
Notification_Platform_State :: struct {
	delegate:  Obj,
	badge_set: bool,
	auth_sent: bool,
}

@(private = "file")
g_darwin_notif_mu: sync.Mutex
@(private = "file")
g_darwin_notif_inbox: ^Notification_Inbox
@(private = "file")
g_darwin_un_loaded: bool
@(private = "file")
g_darwin_un_lib: dynlib.Library
@(private = "file")
g_darwin_delegate_cls: objc.Class

@(private = "file")
g_darwin_auth_desc := Objc_Block_Descriptor{
	reserved = 0,
	size     = c.ulong(size_of(Objc_Global_Block)),
}

@(private = "file")
g_darwin_auth_block := Objc_Global_Block{
	isa        = rawptr(&_NSConcreteGlobalBlock),
	flags      = BLOCK_IS_GLOBAL,
	reserved   = 0,
	invoke     = rawptr(darwin_auth_completion),
	descriptor = &g_darwin_auth_desc,
}

@(private = "file")
darwin_cls :: proc "contextless" (name: cstring) -> Obj {
	return (Obj)(objc.objc_lookUpClass(name))
}

@(private = "file")
darwin_ns_str :: proc "contextless" (s: string) -> Obj {
	str := send(Obj, darwin_cls("NSString"), "alloc")
	if str == nil {
		return nil
	}
	str = send(Obj, str, "initWithBytes:length:encoding:", raw_data(s), NS.UInteger(len(s)), NS.UInteger(4))
	if str == nil {
		return nil
	}
	return send(Obj, str, "autorelease")
}

// darwin_has_app_bundle reports whether the running process is executing from
// a bundled .app with a non-empty CFBundleIdentifier. Bare binaries return
// false so UNUserNotificationCenter is never called outside an app bundle.
@(private = "package")
darwin_has_app_bundle :: proc() -> bool {
	bundle := cf.BundleGetMainBundle()
	if bundle == nil {
		return false
	}
	ident := cf.BundleGetIdentifier(bundle)
	if ident == nil {
		return false
	}
	id_buf: [256]u8
	if !cf.StringGetCString(ident, cstring(raw_data(id_buf[:])), cf.Index(len(id_buf)), K_CF_STRING_ENCODING_UTF8) {
		return false
	}
	if id_buf[0] == 0 {
		return false
	}
	url := cf.BundleCopyBundleURL(bundle)
	if url == nil {
		return false
	}
	defer cf.Release(cf.TypeRef(url))
	path_buf: [1024]u8
	if !cf.URLGetFileSystemRepresentation(url, true, raw_data(path_buf[:]), cf.Index(len(path_buf))) {
		return false
	}
	n := 0
	for n < len(path_buf) && path_buf[n] != 0 {
		n += 1
	}
	path := string(path_buf[:n])
	for len(path) > 1 && path[len(path) - 1] == '/' {
		path = path[:len(path) - 1]
	}
	return strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".app")
}

@(private = "file")
darwin_load_user_notifications :: proc() -> bool {
	sync.mutex_lock(&g_darwin_notif_mu)
	defer sync.mutex_unlock(&g_darwin_notif_mu)
	if g_darwin_un_loaded {
		return true
	}
	if objc.objc_lookUpClass("UNUserNotificationCenter") != nil {
		g_darwin_un_loaded = true
		return true
	}
	lib, ok := dynlib.load_library("/System/Library/Frameworks/UserNotifications.framework/UserNotifications")
	if !ok {
		return false
	}
	if objc.objc_lookUpClass("UNUserNotificationCenter") == nil {
		_ = dynlib.unload_library(lib)
		return false
	}
	g_darwin_un_lib = lib
	g_darwin_un_loaded = true
	return true
}

@(private = "file")
darwin_auth_completion :: proc "c" (block: rawptr, granted: objc.BOOL, ns_err: Obj) {
	_ = block
	context = runtime.default_context()
	sync.mutex_lock(&g_darwin_notif_mu)
	box := g_darwin_notif_inbox
	if box != nil {
		notification_inbox_retain(box)
	}
	sync.mutex_unlock(&g_darwin_notif_mu)
	if box == nil {
		return
	}
	defer notification_inbox_release(box)
	perm: Notification_Permission = bool(granted) ? .Granted : .Denied
	err: Notification_Error = .None
	if !bool(granted) && ns_err != nil {
		err = .Failed
	}
	notification_inbox_push_permission(box, perm, err)
}

@(private = "file")
darwin_delegate_did_receive :: proc "c" (self: Obj, _cmd: objc.SEL, center: Obj, response: Obj, completion: rawptr) {
	_, _, _ = self, _cmd, center
	context = runtime.default_context()
	if response != nil {
		notif := send(Obj, response, "notification")
		req := notif != nil ? send(Obj, notif, "request") : nil
		ident := req != nil ? send(Obj, req, "identifier") : nil
		cs := ident != nil ? send(cstring, ident, "UTF8String") : nil
		if cs != nil {
			id := string(cs)
			if len(id) > 0 {
				sync.mutex_lock(&g_darwin_notif_mu)
				box := g_darwin_notif_inbox
				if box != nil {
					notification_inbox_retain(box)
				}
				sync.mutex_unlock(&g_darwin_notif_mu)
				if box != nil {
					notification_inbox_push_activation(box, id)
					notification_inbox_release(box)
				}
			}
		}
	}
	if completion != nil {
		blk := (^Objc_Block_Void)(completion)
		if blk.invoke != nil {
			blk.invoke(completion)
		}
	}
}

@(private = "file")
darwin_delegate_will_present :: proc "c" (self: Obj, _cmd: objc.SEL, center: Obj, notification: Obj, completion: rawptr) {
	_, _, _, _ = self, _cmd, center, notification
	if completion != nil {
		blk := (^Objc_Block_UInt)(completion)
		if blk.invoke != nil {
			blk.invoke(completion, UN_PRESENTATION_OPTIONS_DEFAULT)
		}
	}
}

@(private = "file")
darwin_ensure_delegate_class :: proc() -> objc.Class {
	sync.mutex_lock(&g_darwin_notif_mu)
	defer sync.mutex_unlock(&g_darwin_notif_mu)
	if g_darwin_delegate_cls != nil {
		return g_darwin_delegate_cls
	}
	if existing := objc.objc_lookUpClass("DagdaNotificationDelegate"); existing != nil {
		g_darwin_delegate_cls = existing
		return existing
	}
	ns_object := objc.objc_lookUpClass("NSObject")
	if ns_object == nil {
		return nil
	}
	cls := objc.objc_allocateClassPair(ns_object, "DagdaNotificationDelegate", 0)
	if cls == nil {
		return nil
	}
	_ = objc.class_addMethod(
		cls,
		objc.sel_registerName("userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:"),
		objc.IMP(darwin_delegate_did_receive),
		"v@:@@@",
	)
	_ = objc.class_addMethod(
		cls,
		objc.sel_registerName("userNotificationCenter:willPresentNotification:withCompletionHandler:"),
		objc.IMP(darwin_delegate_will_present),
		"v@:@@@",
	)
	objc.objc_registerClassPair(cls)
	g_darwin_delegate_cls = cls
	return cls
}

@(private = "file")
darwin_ensure_center :: proc(h: ^Host) -> (center: Obj, err: Notification_Error) {
	if !darwin_has_app_bundle() {
		return nil, .Not_Bundled
	}
	if !darwin_load_user_notifications() {
		return nil, .Unavailable
	}
	center_cls := darwin_cls("UNUserNotificationCenter")
	if center_cls == nil {
		return nil, .Unavailable
	}
	center = send(Obj, center_cls, "currentNotificationCenter")
	if center == nil {
		return nil, .Unavailable
	}
	box := notification_ensure_inbox(h)
	if box == nil {
		return nil, .Failed
	}
	sync.mutex_lock(&g_darwin_notif_mu)
	if g_darwin_notif_inbox != box {
		old := g_darwin_notif_inbox
		notification_inbox_retain(box)
		g_darwin_notif_inbox = box
		sync.mutex_unlock(&g_darwin_notif_mu)
		if old != nil {
			notification_inbox_release(old)
		}
	} else {
		sync.mutex_unlock(&g_darwin_notif_mu)
	}
	if h.notifications.platform.delegate == nil {
		if del_cls := darwin_ensure_delegate_class(); del_cls != nil {
			inst := send(Obj, send(Obj, Obj(del_cls), "alloc"), "init")
			if inst != nil {
				h.notifications.platform.delegate = inst
				send(rawptr, center, "setDelegate:", inst)
			}
		}
	}
	return center, .None
}

// UNNotificationAttachment moves the URL's file into the system notification
// store, so copy the caller's image file to a temporary file first.
@(private = "file")
darwin_stage_image_attachment :: proc(id: string, image_path: string) -> Obj {
	if len(image_path) == 0 || !os.exists(image_path) {
		return nil
	}
	data, read_err := os.read_entire_file(image_path, context.allocator)
	if read_err != nil || len(data) == 0 {
		delete(data)
		return nil
	}
	defer delete(data)

	ext := filepath.ext(image_path)
	if len(ext) == 0 {
		ext = ".png"
	}
	tmp_dir, dir_err := os.make_directory_temp("", "dagda-notif-*", context.temp_allocator)
	if dir_err != nil {
		return nil
	}
	staged := fmt.tprintf("%s/image%s", tmp_dir, ext)
	if os.write_entire_file(staged, data) != nil {
		_ = os.remove_all(tmp_dir)
		return nil
	}
	ns_path := darwin_ns_str(staged)
	url := send(Obj, darwin_cls("NSURL"), "fileURLWithPath:", ns_path)
	if url == nil {
		_ = os.remove_all(tmp_dir)
		return nil
	}
	att_cls := darwin_cls("UNNotificationAttachment")
	if att_cls == nil {
		_ = os.remove_all(tmp_dir)
		return nil
	}
	ns_err: Obj
	att := send(Obj, att_cls, "attachmentWithIdentifier:URL:options:error:", darwin_ns_str(id), url, Obj(nil), &ns_err)
	if att == nil {
		_ = os.remove_all(tmp_dir)
		return nil
	}
	return att
}

@(private = "package")
notification_platform_request_permission :: proc(h: ^Host) -> Notification_Error {
	pool := darwin_notif_pool_push()
	defer darwin_notif_pool_pop(pool)
	center, err := darwin_ensure_center(h)
	if err != .None {
		return err
	}
	h.notifications.platform.auth_sent = true
	send(rawptr, center, "requestAuthorizationWithOptions:completionHandler:", UN_AUTH_OPTIONS_DEFAULT, rawptr(&g_darwin_auth_block))
	return .None
}

@(private = "package")
notification_platform_post :: proc(h: ^Host, n: Notification) -> Notification_Error {
	pool := darwin_notif_pool_push()
	defer darwin_notif_pool_pop(pool)
	center, err := darwin_ensure_center(h)
	if err != .None {
		return err
	}
	if !h.notifications.platform.auth_sent && h.notifications.permission == .Unknown {
		h.notifications.platform.auth_sent = true
		send(rawptr, center, "requestAuthorizationWithOptions:completionHandler:", UN_AUTH_OPTIONS_DEFAULT, rawptr(&g_darwin_auth_block))
	}

	content_cls := darwin_cls("UNMutableNotificationContent")
	req_cls := darwin_cls("UNNotificationRequest")
	if content_cls == nil || req_cls == nil {
		return .Unavailable
	}
	content := send(Obj, send(Obj, content_cls, "alloc"), "init")
	if content == nil {
		return .Failed
	}
	defer send(rawptr, content, "release")

	send(rawptr, content, "setTitle:", darwin_ns_str(n.title))
	if len(n.body) > 0 {
		send(rawptr, content, "setBody:", darwin_ns_str(n.body))
	}
	if sound_cls := darwin_cls("UNNotificationSound"); sound_cls != nil {
		if def_sound := send(Obj, sound_cls, "defaultSound"); def_sound != nil {
			send(rawptr, content, "setSound:", def_sound)
		}
	}
	if len(n.image_path) > 0 {
		if att := darwin_stage_image_attachment(n.id, n.image_path); att != nil {
			arr := send(Obj, darwin_cls("NSArray"), "arrayWithObject:", att)
			if arr != nil {
				send(rawptr, content, "setAttachments:", arr)
			}
		}
	}

	req := send(Obj, req_cls, "requestWithIdentifier:content:trigger:", darwin_ns_str(n.id), content, Obj(nil))
	if req == nil {
		return .Failed
	}
	send(rawptr, center, "addNotificationRequest:withCompletionHandler:", req, rawptr(nil))
	return .None
}

@(private = "package")
notification_platform_withdraw :: proc(h: ^Host, id: string) {
	if !darwin_has_app_bundle() || !g_darwin_un_loaded {
		return
	}
	pool := darwin_notif_pool_push()
	defer darwin_notif_pool_pop(pool)
	center_cls := darwin_cls("UNUserNotificationCenter")
	if center_cls == nil {
		return
	}
	center := send(Obj, center_cls, "currentNotificationCenter")
	if center == nil {
		return
	}
	arr := send(Obj, darwin_cls("NSArray"), "arrayWithObject:", darwin_ns_str(id))
	if arr == nil {
		return
	}
	send(rawptr, center, "removePendingNotificationRequestsWithIdentifiers:", arr)
	send(rawptr, center, "removeDeliveredNotificationsWithIdentifiers:", arr)
}

@(private = "package")
notification_platform_set_badge :: proc(h: ^Host, badge: Unread_Badge) -> bool {
	pool := darwin_notif_pool_push()
	defer darwin_notif_pool_pop(pool)
	app_cls := darwin_cls("NSApplication")
	if app_cls == nil {
		return false
	}
	app := send(Obj, app_cls, "sharedApplication")
	if app == nil {
		return false
	}
	tile := send(Obj, app, "dockTile")
	if tile == nil {
		return false
	}
	label: Obj
	switch badge.kind {
	case .None:
		label = nil
		h.notifications.platform.badge_set = false
	case .Count:
		buf: [32]u8
		s := fmt.bprintf(buf[:], "%d", badge.count)
		label = darwin_ns_str(s)
		h.notifications.platform.badge_set = true
	case .Dot:
		label = darwin_ns_str("\u2022")
		h.notifications.platform.badge_set = true
	}
	send(rawptr, tile, "setBadgeLabel:", label)
	send(rawptr, tile, "display")
	return true
}

@(private = "package")
notification_platform_poll :: proc(h: ^Host) {
	_ = h // macOS delivers UNUserNotificationCenter callbacks via Notification_Inbox + SDL wake
}

@(private = "package")
notification_platform_destroy :: proc(h: ^Host) {
	if h == nil {
		return
	}
	pool := darwin_notif_pool_push()
	defer darwin_notif_pool_pop(pool)

	if h.notifications.platform.badge_set {
		_ = notification_platform_set_badge(h, {kind = .None})
	}
	if h.notifications.platform.delegate != nil {
		if darwin_has_app_bundle() && g_darwin_un_loaded {
			if center_cls := darwin_cls("UNUserNotificationCenter"); center_cls != nil {
				if center := send(Obj, center_cls, "currentNotificationCenter"); center != nil {
					if send(Obj, center, "delegate") == h.notifications.platform.delegate {
						send(rawptr, center, "setDelegate:", Obj(nil))
					}
				}
			}
		}
		send(rawptr, h.notifications.platform.delegate, "release")
		h.notifications.platform.delegate = nil
	}
	sync.mutex_lock(&g_darwin_notif_mu)
	if g_darwin_notif_inbox != nil && g_darwin_notif_inbox == h.notifications.inbox {
		old := g_darwin_notif_inbox
		g_darwin_notif_inbox = nil
		sync.mutex_unlock(&g_darwin_notif_mu)
		notification_inbox_release(old)
	} else {
		sync.mutex_unlock(&g_darwin_notif_mu)
	}
}
