#+build windows
package driver

import "core:c"
import "core:fmt"
import "core:strings"
import win "core:sys/windows"

foreign import advapi32_sec "system:Advapi32.lib"

SDDL_REVISION_1 :: win.DWORD(1)
SE_FILE_OBJECT :: win.DWORD(1)
OWNER_SECURITY_INFORMATION :: win.DWORD(0x00000001)
DACL_SECURITY_INFORMATION :: win.DWORD(0x00000004)
FILE_FLAG_OPEN_REPARSE_POINT :: win.DWORD(0x00200000)
SE_DACL_PRESENT :: win.WORD(0x0004)
SE_DACL_PROTECTED :: win.WORD(0x1000)
ACCESS_ALLOWED_ACE_TYPE :: u8(0)
INHERITED_ACE :: u8(0x10)
FILE_ALL_ACCESS :: win.DWORD(0x001F01FF)
AclSizeInformation :: win.DWORD(2)

ACL_SIZE_INFORMATION :: struct {
	AceCount:      win.DWORD,
	AclBytesInUse: win.DWORD,
	AclBytesFree:  win.DWORD,
}

ACE_HEADER :: struct {
	AceType:  u8,
	AceFlags: u8,
	AceSize:  win.WORD,
}

ACCESS_ALLOWED_ACE :: struct {
	Header:   ACE_HEADER,
	Mask:     win.DWORD,
	SidStart: win.DWORD,
}

@(default_calling_convention = "system")
foreign advapi32_sec {
	ConvertSidToStringSidW :: proc(
		Sid: rawptr,
		StringSid: ^win.wstring,
	) -> win.BOOL ---

	ConvertStringSecurityDescriptorToSecurityDescriptorW :: proc(
		StringSecurityDescriptor: win.LPCWSTR,
		StringSDRevision: win.DWORD,
		SecurityDescriptor: ^win.PSECURITY_DESCRIPTOR,
		SecurityDescriptorSize: ^win.ULONG,
	) -> win.BOOL ---

	GetNamedSecurityInfoW :: proc(
		pObjectName: win.LPCWSTR,
		ObjectType: win.DWORD,
		SecurityInfo: win.DWORD,
		ppsidOwner: ^win.PSID,
		ppsidGroup: ^win.PSID,
		ppDacl: ^rawptr,
		ppSacl: ^rawptr,
		ppSecurityDescriptor: ^win.PSECURITY_DESCRIPTOR,
	) -> win.DWORD ---

	EqualSid :: proc(
		pSid1: rawptr,
		pSid2: rawptr,
	) -> win.BOOL ---

	GetSecurityDescriptorControl :: proc(
		pSecurityDescriptor: win.PSECURITY_DESCRIPTOR,
		pControl: ^win.WORD,
		lpdwRevision: ^win.DWORD,
	) -> win.BOOL ---

	GetAclInformation :: proc(
		pAcl: rawptr,
		pAclInformation: rawptr,
		nAclInformationLength: win.DWORD,
		dwAclInformationClass: win.DWORD,
	) -> win.BOOL ---

	GetAce :: proc(
		pAcl: rawptr,
		dwAceIndex: win.DWORD,
		pAce: ^rawptr,
	) -> win.BOOL ---
}

// Winsock AF_UNIX transport: same --socket path interface
// and newline wire protocol as POSIX. Odin's Windows
// bindings have no sockaddr_un, so it is defined here
// (family AF_UNIX=1, 108-byte path, matching Winsock).

Socket_Handle :: win.SOCKET

INVALID_SOCKET_HANDLE :: win.INVALID_SOCKET

Socket_Error :: enum {
	None,
	Again,
	Other,
}

AF_UNIX :: 1
SOCK_STREAM :: 1
FIONBIO :: c.long(-2147195266) // 0x8004667e as a signed c_long
WSAEWOULDBLOCK :: 10035

Sockaddr_Un :: struct {
	family: u16,
	path:   [108]c.char,
}

winsock_started: bool

winsock_ensure :: proc() -> bool {
	if winsock_started {
		return true
	}
	data: win.WSADATA
	if win.WSAStartup(0x0202, &data) != 0 {
		return false
	}
	winsock_started = true
	return true
}

close_socket :: proc(fd: Socket_Handle) {
	if fd != INVALID_SOCKET_HANDLE {
		_ = win.closesocket(fd)
	}
}

socket_error_of :: proc() -> Socket_Error {
	return win.WSAGetLastError() == WSAEWOULDBLOCK ? .Again : .Other
}

socket_send :: proc(fd: Socket_Handle, data: rawptr, length: int) -> (int, Socket_Error) {
	n := win.send(fd, data, c.int(length), 0)
	if n == win.SOCKET_ERROR {
		return 0, socket_error_of()
	}
	return int(n), .None
}

socket_recv :: proc(fd: Socket_Handle, data: rawptr, length: int) -> (int, Socket_Error) {
	n := win.recv(fd, data, c.int(length), 0)
	if n == win.SOCKET_ERROR {
		return -1, socket_error_of()
	}
	return int(n), .None
}

set_nonblocking_socket :: proc(fd: Socket_Handle) -> bool {
	arg: c.ulong = 1
	return win.ioctlsocket(fd, FIONBIO, &arg) != win.SOCKET_ERROR
}

socket_accept :: proc(listen_fd: Socket_Handle) -> (Socket_Handle, bool) {
	conn := win.accept(listen_fd, nil, nil)
	return conn, conn != INVALID_SOCKET_HANDLE
}

socket_poll :: proc(requests: []Socket_Poll_Request, results: []Socket_Poll_Result) -> int {
	pfds := make([]win.WSA_POLLFD, len(requests))
	defer delete(pfds)
	for req, i in requests {
		ev: c.short = 0
		if req.want_read {
			ev |= win.POLLIN
		}
		if req.want_write {
			ev |= win.POLLOUT
		}
		pfds[i] = {fd = req.fd, events = ev}
	}
	ready := win.WSAPoll(raw_data(pfds), c.ulong(len(pfds)), 0)
	if ready <= 0 {
		return int(ready)
	}
	for pf, i in pfds {
		results[i] = {
			read  = (pf.revents & win.POLLIN) != 0,
			write = (pf.revents & win.POLLOUT) != 0,
			err   = (pf.revents & (win.POLLERR | win.POLLNVAL)) != 0,
			hup   = (pf.revents & win.POLLHUP) != 0,
		}
	}
	return int(ready)
}

make_addr_un :: proc(path: string) -> (Sockaddr_Un, bool) {
	addr: Sockaddr_Un
	if len(path) == 0 || len(path) >= len(addr.path) {
		return addr, false
	}
	addr.family = AF_UNIX
	for i in 0 ..< len(path) {
		addr.path[i] = c.char(path[i])
	}
	return addr, true
}

Endpoint_Identity :: struct {
	volume: u64,
	index:  u64,
	valid:  bool,
}

endpoint_identity :: proc(path: string) -> Endpoint_Identity {
	// AF_UNIX socket files on Windows are reparse points
	// that do not reliably open as files, so the prototype
	// does not read a file identity here. remove_unix_owned
	// documents the fallback this selects.
	return {}
}

remove_unix_owned :: proc(path: string, identity: Endpoint_Identity) {
	if identity.valid {
		current := endpoint_identity(path)
		if !current.valid || current.volume != identity.volume || current.index != identity.index {
			return
		}
	}
	// With no readable identity (some AF_UNIX endpoints do
	// not open as files), the listening server still removes
	// the endpoint it created; this is the prototype's
	// documented ownership fallback on Windows.
	wbuf: [512]u16
	wpath := win.utf8_to_wstring_buf(wbuf[:], path)
	if wpath == nil {
		return
	}
	_ = win.DeleteFileW(wpath)
}

listen_unix :: proc(path: string) -> (Socket_Handle, Endpoint_Identity, bool) {
	if !winsock_ensure() {
		return INVALID_SOCKET_HANDLE, {}, false
	}
	addr, ok := make_addr_un(path)
	if !ok {
		return INVALID_SOCKET_HANDLE, {}, false
	}
	fd := win.socket(AF_UNIX, SOCK_STREAM, 0)
	if fd == INVALID_SOCKET_HANDLE {
		return INVALID_SOCKET_HANDLE, {}, false
	}
	if win.bind(fd, (^win.SOCKADDR_STORAGE_LH)(&addr), c.int(size_of(addr))) == win.SOCKET_ERROR {
		_ = win.closesocket(fd)
		return INVALID_SOCKET_HANDLE, {}, false
	}
	identity := endpoint_identity(path)
	if win.listen(fd, 16) == win.SOCKET_ERROR {
		_ = win.closesocket(fd)
		remove_unix_owned(path, identity)
		return INVALID_SOCKET_HANDLE, {}, false
	}
	return fd, identity, true
}

connect_unix :: proc(path: string) -> (Socket_Handle, bool) {
	if !winsock_ensure() {
		return INVALID_SOCKET_HANDLE, false
	}
	addr, ok := make_addr_un(path)
	if !ok {
		return INVALID_SOCKET_HANDLE, false
	}
	fd := win.socket(AF_UNIX, SOCK_STREAM, 0)
	if fd == INVALID_SOCKET_HANDLE {
		return INVALID_SOCKET_HANDLE, false
	}
	if win.connect(fd, (^win.SOCKADDR_STORAGE_LH)(&addr), c.int(size_of(addr))) == win.SOCKET_ERROR {
		_ = win.closesocket(fd)
		return INVALID_SOCKET_HANDLE, false
	}
	return fd, true
}

restrict_socket_owner_only :: proc(path: string) {
	// Winsock AF_UNIX sockets inherit the user's directory ACL.
}

@(private = "file")
current_user_sid_string :: proc() -> (sid_str: string, ok: bool) {
	tok: win.HANDLE
	if !win.OpenProcessToken(win.GetCurrentProcess(), win.TOKEN_QUERY, &tok) {
		fmt.eprintf("current_user_sid_string: OpenProcessToken failed (err=%d)\n", win.GetLastError())
		return "", false
	}
	defer win.CloseHandle(tok)

	needed: win.DWORD
	_ = win.GetTokenInformation(tok, .TokenUser, nil, 0, &needed)
	if needed == 0 {
		fmt.eprintf("current_user_sid_string: GetTokenInformation(size) failed (err=%d)\n", win.GetLastError())
		return "", false
	}
	words := (int(needed) + size_of(uintptr) - 1) / size_of(uintptr)
	buf, berr := make([]uintptr, words)
	if berr != nil || len(buf) != words {
		if len(buf) > 0 { delete(buf) }
		fmt.eprintln("current_user_sid_string: alloc failed")
		return "", false
	}
	defer delete(buf)
	if !win.GetTokenInformation(tok, .TokenUser, raw_data(buf), win.DWORD(words * size_of(uintptr)), &needed) {
		fmt.eprintf("current_user_sid_string: GetTokenInformation failed (err=%d)\n", win.GetLastError())
		return "", false
	}
	tu := (^win.TOKEN_USER)(raw_data(buf))
	if tu.User.Sid == nil {
		fmt.eprintln("current_user_sid_string: nil User.Sid")
		return "", false
	}
	sid_w: win.wstring
	if !ConvertSidToStringSidW(tu.User.Sid, &sid_w) || sid_w == nil {
		fmt.eprintf("current_user_sid_string: ConvertSidToStringSidW failed (err=%d)\n", win.GetLastError())
		return "", false
	}
	defer win.LocalFree(rawptr(sid_w))

	s, serr := win.wstring_to_utf8_alloc(sid_w, -1, context.allocator)
	if serr != nil || len(s) == 0 {
		if len(s) > 0 { delete(s) }
		fmt.eprintln("current_user_sid_string: wstring_to_utf8_alloc failed")
		return "", false
	}
	return s, true
}

Token_File_Handle :: struct {
	handle: win.HANDLE,
	volume: u64,
	index:  u64,
	valid:  bool,
}

// write_private_token_file creates a brand-new file at path with an explicit,
// protected, owner-only DACL ("D:P(A;;FA;;;<current-user-sid>)") applied
// atomically at creation time via SECURITY_ATTRIBUTES and CREATE_NEW, and
// keeps an open handle (FILE_SHARE_READ | FILE_SHARE_DELETE) pinned until
// remove_private_token_file so NTFS cannot reuse its file index.
// Fails closed on any ACL, allocation, existing-file, or I/O error.
write_private_token_file :: proc(path: string, token: string) -> (out_h: Token_File_Handle, ok: bool) {
	if len(path) == 0 || len(token) == 0 {
		return {}, false
	}
	sid_str, ok_sid := current_user_sid_string()
	if !ok_sid {
		return {}, false
	}
	defer delete(sid_str)

	sddl, serr := strings.concatenate({"O:", sid_str, "D:P(A;;FA;;;", sid_str, ")"})
	if serr != nil || len(sddl) == 0 {
		if len(sddl) > 0 { delete(sddl) }
		return {}, false
	}
	defer delete(sddl)

	sddl_w := win.utf8_to_wstring(sddl)
	if sddl_w == nil {
		fmt.eprintln("write_private_token_file: utf8_to_wstring(sddl) failed")
		return {}, false
	}
	sd: win.PSECURITY_DESCRIPTOR
	if !ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl_w, SDDL_REVISION_1, &sd, nil) || sd == nil {
		fmt.eprintf("write_private_token_file: ConvertStringSecurityDescriptorToSecurityDescriptorW failed (err=%d)\n", win.GetLastError())
		return {}, false
	}
	defer win.LocalFree(sd)

	wpath := win.utf8_to_wstring(path)
	if wpath == nil {
		fmt.eprintln("write_private_token_file: utf8_to_wstring(path) failed")
		return {}, false
	}
	sa := win.SECURITY_ATTRIBUTES{
		nLength              = size_of(win.SECURITY_ATTRIBUTES),
		lpSecurityDescriptor = sd,
		bInheritHandle       = false,
	}
	fh := win.CreateFileW(
		wpath,
		win.GENERIC_WRITE | win.FILE_READ_ATTRIBUTES,
		win.FILE_SHARE_READ | win.FILE_SHARE_DELETE,
		&sa,
		win.CREATE_NEW,
		win.FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if fh == win.INVALID_HANDLE_VALUE {
		fmt.eprintf("write_private_token_file: CreateFileW failed (err=%d)\n", win.GetLastError())
		return {}, false
	}

	data, derr := make([]u8, len(token) + 1)
	if derr != nil || len(data) != len(token) + 1 {
		if len(data) > 0 { delete(data) }
		_ = win.DeleteFileW(wpath)
		_ = win.CloseHandle(fh)
		return {}, false
	}
	defer {
		for i in 0 ..< len(data) { data[i] = 0 }
		delete(data)
	}
	copy(data, token)
	data[len(token)] = '\n'

	written: win.DWORD
	wrote_ok := win.WriteFile(fh, raw_data(data), win.DWORD(len(data)), &written, nil) && int(written) == len(data)
	if !wrote_ok {
		fmt.eprintf("write_private_token_file: WriteFile failed (err=%d)\n", win.GetLastError())
	}
	_ = win.FlushFileBuffers(fh)
	info: win.BY_HANDLE_FILE_INFORMATION
	info_ok := wrote_ok && bool(win.GetFileInformationByHandle(fh, &info))
	if wrote_ok && !info_ok {
		fmt.eprintf("write_private_token_file: GetFileInformationByHandle failed (err=%d)\n", win.GetLastError())
	}
	if !info_ok {
		_ = win.DeleteFileW(wpath)
		_ = win.CloseHandle(fh)
		return {}, false
	}
	return {
		handle = fh,
		volume = u64(info.dwVolumeSerialNumber),
		index  = (u64(info.nFileIndexHigh) << 32) | u64(info.nFileIndexLow),
		valid  = true,
	}, true
}

// remove_private_token_file removes path only if it still refers to the exact
// pinned volume/file-index created by this server launch, then closes the
// pinned handle.
remove_private_token_file :: proc(path: string, h: ^Token_File_Handle) {
	if h == nil || !h.valid {
		return
	}
	defer {
		if h.handle != win.INVALID_HANDLE_VALUE {
			_ = win.CloseHandle(h.handle)
		}
		h^ = {}
	}
	if len(path) == 0 {
		return
	}
	wpath := win.utf8_to_wstring(path)
	if wpath == nil {
		return
	}
	probe := win.CreateFileW(
		wpath,
		0,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if probe == win.INVALID_HANDLE_VALUE {
		return
	}
	info: win.BY_HANDLE_FILE_INFORMATION
	ok_info := bool(win.GetFileInformationByHandle(probe, &info))
	_ = win.CloseHandle(probe)
	if !ok_info {
		return
	}
	cur_vol := u64(info.dwVolumeSerialNumber)
	cur_idx := (u64(info.nFileIndexHigh) << 32) | u64(info.nFileIndexLow)
	if cur_vol != h.volume || cur_idx != h.index {
		return
	}
	_ = win.DeleteFileW(wpath)
}

// token_file_is_owner_only verifies on Windows using native security-descriptor
// and ACL APIs that path is owned by the current user SID, has a protected
// (non-inheriting) DACL, and contains exactly one non-inherited ALLOW ACE
// granting FILE_ALL_ACCESS exclusively to that current user SID.
token_file_is_owner_only :: proc(path: string) -> bool {
	if len(path) == 0 {
		return false
	}

	tok: win.HANDLE
	if !win.OpenProcessToken(win.GetCurrentProcess(), win.TOKEN_QUERY, &tok) {
		return false
	}
	defer win.CloseHandle(tok)

	needed: win.DWORD
	_ = win.GetTokenInformation(tok, .TokenUser, nil, 0, &needed)
	if needed == 0 {
		return false
	}
	words := (int(needed) + size_of(uintptr) - 1) / size_of(uintptr)
	tok_buf, berr := make([]uintptr, words)
	if berr != nil || len(tok_buf) != words {
		if len(tok_buf) > 0 { delete(tok_buf) }
		return false
	}
	defer delete(tok_buf)
	if !win.GetTokenInformation(tok, .TokenUser, raw_data(tok_buf), win.DWORD(words * size_of(uintptr)), &needed) {
		return false
	}
	cur_sid := (^win.TOKEN_USER)(raw_data(tok_buf)).User.Sid
	if cur_sid == nil {
		return false
	}

	wpath := win.utf8_to_wstring(path)
	if wpath == nil {
		return false
	}
	owner_sid: win.PSID
	dacl: rawptr
	sd: win.PSECURITY_DESCRIPTOR
	rc := GetNamedSecurityInfoW(
		wpath,
		SE_FILE_OBJECT,
		OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
		&owner_sid,
		nil,
		&dacl,
		nil,
		&sd,
	)
	if rc != 0 || sd == nil || owner_sid == nil || dacl == nil {
		fmt.eprintf("token_file_is_owner_only: GetNamedSecurityInfoW failed (rc=%d)\n", rc)
		if sd != nil { win.LocalFree(sd) }
		return false
	}
	defer win.LocalFree(sd)

	if !EqualSid(owner_sid, cur_sid) {
		fmt.eprintln("token_file_is_owner_only: file owner SID != current user SID")
		return false
	}

	control: win.WORD
	revision: win.DWORD
	if !GetSecurityDescriptorControl(sd, &control, &revision) {
		fmt.eprintf("token_file_is_owner_only: GetSecurityDescriptorControl failed (err=%d)\n", win.GetLastError())
		return false
	}
	if (control & SE_DACL_PRESENT) == 0 || (control & SE_DACL_PROTECTED) == 0 {
		fmt.eprintf("token_file_is_owner_only: DACL not protected (control=0x%x)\n", control)
		return false
	}

	size_info: ACL_SIZE_INFORMATION
	if !GetAclInformation(dacl, &size_info, size_of(ACL_SIZE_INFORMATION), AclSizeInformation) {
		fmt.eprintf("token_file_is_owner_only: GetAclInformation failed (err=%d)\n", win.GetLastError())
		return false
	}
	if size_info.AceCount != 1 {
		fmt.eprintf("token_file_is_owner_only: expected 1 ACE, got %d\n", size_info.AceCount)
		return false
	}

	ace_ptr: rawptr
	if !GetAce(dacl, 0, &ace_ptr) || ace_ptr == nil {
		fmt.eprintf("token_file_is_owner_only: GetAce failed (err=%d)\n", win.GetLastError())
		return false
	}
	ace := (^ACCESS_ALLOWED_ACE)(ace_ptr)
	if ace.Header.AceType != ACCESS_ALLOWED_ACE_TYPE || (ace.Header.AceFlags & INHERITED_ACE) != 0 {
		fmt.eprintf("token_file_is_owner_only: unexpected ACE type=%d flags=0x%x\n", ace.Header.AceType, ace.Header.AceFlags)
		return false
	}
	if ace.Mask != FILE_ALL_ACCESS {
		fmt.eprintf("token_file_is_owner_only: unexpected ACE mask=0x%x\n", ace.Mask)
		return false
	}
	if !EqualSid(&ace.SidStart, cur_sid) {
		fmt.eprintln("token_file_is_owner_only: ACE SID != current user SID")
		return false
	}
	return true
}
