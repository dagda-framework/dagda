#+build windows
package sdlhost

import "core:mem"
import win32 "core:sys/windows"
import "core:unicode/utf16"

// Windows Credential Manager backend (#351).
//
// Uses Generic Credentials (CRED_TYPE_GENERIC, CRED_PERSIST_LOCAL_MACHINE) via
// advapi32 CredWriteW / CredReadW / CredDeleteW / CredFree. TargetName is an
// injective encoding of (service, account) so multiple accounts under the same
// service never collide; UserName stores account as metadata. Secret bytes are
// stored as raw UTF-8 bytes and wiped before CredFree. Never logs or traces
// secret material.

@(private = "file") CRED_TYPE_GENERIC                     :: u32(1)
@(private = "file") CRED_PERSIST_LOCAL_MACHINE            :: u32(2)
@(private = "file") CRED_MAX_CREDENTIAL_BLOB_SIZE         :: 5 * 512
@(private = "file") CRED_MAX_GENERIC_TARGET_NAME_LENGTH   :: 32767
@(private = "file") CRED_MAX_USERNAME_LENGTH              :: 513

@(private = "file") WIN_ERROR_ACCESS_DENIED               :: u32(5)
@(private = "file") WIN_ERROR_NOT_ENOUGH_MEMORY           :: u32(8)
@(private = "file") WIN_ERROR_OUTOFMEMORY                 :: u32(14)
@(private = "file") WIN_ERROR_INVALID_PARAMETER           :: u32(87)
@(private = "file") WIN_ERROR_INVALID_FLAGS               :: u32(1004)
@(private = "file") WIN_ERROR_SERVICE_NOT_ACTIVE          :: u32(1062)
@(private = "file") WIN_ERROR_NOT_FOUND                   :: u32(1168)
@(private = "file") WIN_ERROR_CANCELLED                   :: u32(1223)
@(private = "file") WIN_ERROR_NO_SUCH_LOGON_SESSION       :: u32(1312)
@(private = "file") WIN_RPC_S_SERVER_UNAVAILABLE          :: u32(1722)
@(private = "file") WIN_ERROR_BAD_USERNAME                :: u32(2202)

@(private = "file")
WIN_CREDENTIAL_ATTRIBUTEW :: struct {
	Keyword:   win32.LPWSTR,
	Flags:     u32,
	ValueSize: u32,
	Value:     ^u8,
}

@(private = "file")
WIN_CREDENTIALW :: struct {
	Flags:              u32,
	Type:               u32,
	TargetName:         win32.LPWSTR,
	Comment:            win32.LPWSTR,
	LastWritten:        win32.FILETIME,
	CredentialBlobSize: u32,
	CredentialBlob:     ^u8,
	Persist:            u32,
	AttributeCount:     u32,
	Attributes:         ^WIN_CREDENTIAL_ATTRIBUTEW,
	TargetAlias:        win32.LPWSTR,
	UserName:           win32.LPWSTR,
}

when size_of(rawptr) == 8 {
	#assert(size_of(WIN_CREDENTIAL_ATTRIBUTEW) == 24)
	#assert(size_of(WIN_CREDENTIALW) == 80)
}

foreign import advapi32_cred "system:advapi32.lib"
foreign advapi32_cred {
	CredWriteW  :: proc "system" (Credential: ^WIN_CREDENTIALW, Flags: u32) -> win32.BOOL ---
	CredReadW   :: proc "system" (TargetName: win32.LPCWSTR, Type: u32, Flags: u32, Credential: ^^WIN_CREDENTIALW) -> win32.BOOL ---
	CredDeleteW :: proc "system" (TargetName: win32.LPCWSTR, Type: u32, Flags: u32) -> win32.BOOL ---
	CredFree    :: proc "system" (Buffer: rawptr) ---
}

@(private = "package")
windows_credential_map_error :: proc(code: u32) -> Credential_Error {
	switch code {
	case 0:
		return .None
	case WIN_ERROR_NOT_FOUND:
		return .Not_Found
	case WIN_ERROR_NO_SUCH_LOGON_SESSION, WIN_RPC_S_SERVER_UNAVAILABLE, WIN_ERROR_SERVICE_NOT_ACTIVE:
		return .Unavailable
	case WIN_ERROR_ACCESS_DENIED, WIN_ERROR_CANCELLED:
		return .Access_Denied
	case WIN_ERROR_INVALID_PARAMETER, WIN_ERROR_INVALID_FLAGS, WIN_ERROR_BAD_USERNAME:
		return .Invalid_Argument
	case WIN_ERROR_NOT_ENOUGH_MEMORY, WIN_ERROR_OUTOFMEMORY:
		return .Out_Of_Memory
	}
	return .Failed
}

// windows_utf8_to_utf16z converts a UTF-8 string into an owned NUL-terminated
// UTF-16 slice (excluding the NUL from n_units). Returns ok=false on OOM.
@(private = "file")
windows_utf8_to_utf16z :: proc(s: string, allocator := context.allocator) -> (buf: []u16, n_units: int, ok: bool) {
	// At most 1 UTF-16 code unit per UTF-8 byte (surrogate pairs take 2 UTF-16
	// units for a 4-byte UTF-8 sequence) plus the trailing NUL.
	cap_units := len(s) + 1
	raw, err := make([]u16, cap_units, allocator)
	if err != nil || len(raw) != cap_units {
		delete(raw, allocator)
		return nil, 0, false
	}
	n := utf16.encode_string(raw[:len(s)], s)
	raw[n] = 0
	return raw, n, true
}

@(private = "file")
windows_make_target_utf16z :: proc(service: string, account: string) -> (wbuf: []u16, err: Credential_Error) {
	target, ok := credential_encode_target_name(service, account, context.allocator)
	if !ok {
		return nil, .Out_Of_Memory
	}
	defer delete(target)

	buf, n_units, w_ok := windows_utf8_to_utf16z(target, context.allocator)
	if !w_ok {
		return nil, .Out_Of_Memory
	}
	if n_units > CRED_MAX_GENERIC_TARGET_NAME_LENGTH {
		delete(buf)
		return nil, .Invalid_Argument
	}
	return buf, .None
}

@(private = "package")
platform_credential_set :: proc(service: string, account: string, secret: string) -> Credential_Error {
	if len(secret) > CRED_MAX_CREDENTIAL_BLOB_SIZE {
		return .Invalid_Argument
	}
	target_w, t_err := windows_make_target_utf16z(service, account)
	if t_err != .None {
		return t_err
	}
	defer delete(target_w)

	user_w, user_units, u_ok := windows_utf8_to_utf16z(account, context.allocator)
	if !u_ok {
		return .Out_Of_Memory
	}
	defer delete(user_w)
	if user_units > CRED_MAX_USERNAME_LENGTH {
		return .Invalid_Argument
	}

	cred := WIN_CREDENTIALW{
		Type               = CRED_TYPE_GENERIC,
		TargetName         = &target_w[0],
		CredentialBlobSize = u32(len(secret)),
		CredentialBlob     = len(secret) > 0 ? raw_data(secret) : nil,
		Persist            = CRED_PERSIST_LOCAL_MACHINE,
		UserName           = &user_w[0],
	}
	if !CredWriteW(&cred, 0) {
		return windows_credential_map_error(win32.GetLastError())
	}
	return .None
}

@(private = "package")
platform_credential_get :: proc(service: string, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error) {
	target_w, t_err := windows_make_target_utf16z(service, account)
	if t_err != .None {
		return "", t_err
	}
	defer delete(target_w)

	cred: ^WIN_CREDENTIALW
	if !CredReadW(win32.LPCWSTR(&target_w[0]), CRED_TYPE_GENERIC, 0, &cred) {
		return "", windows_credential_map_error(win32.GetLastError())
	}
	if cred == nil {
		return "", .Failed
	}
	defer {
		if cred.CredentialBlob != nil && cred.CredentialBlobSize > 0 {
			mem.zero_explicit(cred.CredentialBlob, int(cred.CredentialBlobSize))
		}
		CredFree(cred)
	}

	n := int(cred.CredentialBlobSize)
	if n == 0 {
		return "", .None
	}
	if cred.CredentialBlob == nil {
		return "", .Failed
	}
	buf, alloc_err := make([]u8, n, allocator)
	if alloc_err != nil || len(buf) != n {
		delete(buf, allocator)
		return "", .Out_Of_Memory
	}
	mem.copy(raw_data(buf), cred.CredentialBlob, n)
	return string(buf), .None
}

@(private = "package")
platform_credential_delete :: proc(service: string, account: string) -> Credential_Error {
	target_w, t_err := windows_make_target_utf16z(service, account)
	if t_err != .None {
		return t_err
	}
	defer delete(target_w)

	if !CredDeleteW(win32.LPCWSTR(&target_w[0]), CRED_TYPE_GENERIC, 0) {
		return windows_credential_map_error(win32.GetLastError())
	}
	return .None
}
