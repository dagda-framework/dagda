#+build darwin
package sdlhost

import "core:mem"
import cf "core:sys/darwin/CoreFoundation"
import sec "core:sys/darwin/Security"

// macOS Keychain Services credential store backend (#351).
//
// Uses Security.framework generic password items (kSecClassGenericPassword)
// keyed by (kSecAttrService, kSecAttrAccount) with kSecValueData holding the
// raw secret bytes. Never logs or traces secret material.

@(private = "file")
CRED_CF_STRING_ENCODING_UTF8 :: u32(0x08000100)

@(private = "package")
darwin_credential_map_status :: proc(status: cf.OSStatus) -> Credential_Error {
	switch status {
	case sec.errSecSuccess:
		return .None
	case sec.errSecItemNotFound:
		return .Not_Found
	case sec.errSecNotAvailable, sec.errSecNoSuchKeychain, sec.errSecInvalidKeychain:
		return .Unavailable
	case sec.errSecInteractionNotAllowed:
		return .Locked
	case sec.errSecAuthFailed, sec.errSecUserCanceled, sec.errSecMissingEntitlement, sec.errSecWrPerm, sec.errSecReadOnly:
		return .Access_Denied
	case sec.errSecAllocate:
		return .Out_Of_Memory
	case sec.errSecParam:
		return .Invalid_Argument
	}
	return .Failed
}

@(private = "file")
darwin_cf_string :: proc(s: string) -> cf.StringRef {
	if len(s) == 0 {
		empty: u8 = 0
		return cf.StringCreateWithBytes(nil, &empty, 0, cf.StringEncoding(CRED_CF_STRING_ENCODING_UTF8), false)
	}
	return cf.StringCreateWithBytes(nil, raw_data(s), cf.Index(len(s)), cf.StringEncoding(CRED_CF_STRING_ENCODING_UTF8), false)
}

@(private = "file")
darwin_cf_data :: proc(secret: string) -> cf.DataRef {
	if len(secret) == 0 {
		empty: u8 = 0
		return cf.DataCreate(nil, &empty, 0)
	}
	return cf.DataCreate(nil, raw_data(secret), cf.Index(len(secret)))
}

@(private = "package")
platform_credential_set :: proc(service: string, account: string, secret: string) -> Credential_Error {
	cf_service := darwin_cf_string(service)
	if cf_service == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_service))

	cf_account := darwin_cf_string(account)
	if cf_account == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_account))

	cf_secret := darwin_cf_data(secret)
	if cf_secret == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_secret))

	add_keys := [4]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
		rawptr(sec.kSecValueData),
	}
	add_vals := [4]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_service),
		rawptr(cf_account),
		rawptr(cf_secret),
	}
	add_dict := cf.DictionaryCreate(
		nil,
		&add_keys[0],
		&add_vals[0],
		cf.Index(len(add_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if add_dict == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(add_dict))

	status := sec.SecItemAdd(add_dict, nil)
	if status != sec.errSecDuplicateItem {
		return darwin_credential_map_status(status)
	}

	// Item already exists: overwrite its value data in place.
	query_keys := [3]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
	}
	query_vals := [3]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_service),
		rawptr(cf_account),
	}
	query_dict := cf.DictionaryCreate(
		nil,
		&query_keys[0],
		&query_vals[0],
		cf.Index(len(query_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if query_dict == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(query_dict))

	update_keys := [1]rawptr{rawptr(sec.kSecValueData)}
	update_vals := [1]rawptr{rawptr(cf_secret)}
	update_dict := cf.DictionaryCreate(
		nil,
		&update_keys[0],
		&update_vals[0],
		cf.Index(len(update_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if update_dict == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(update_dict))

	return darwin_credential_map_status(sec.SecItemUpdate(query_dict, update_dict))
}

@(private = "package")
platform_credential_get :: proc(service: string, account: string, allocator := context.allocator) -> (secret: string, err: Credential_Error) {
	cf_service := darwin_cf_string(service)
	if cf_service == nil {
		return "", .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_service))

	cf_account := darwin_cf_string(account)
	if cf_account == nil {
		return "", .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_account))

	query_keys := [5]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
		rawptr(sec.kSecReturnData),
		rawptr(sec.kSecMatchLimit),
	}
	query_vals := [5]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_service),
		rawptr(cf_account),
		rawptr(cf.kBooleanTrue),
		rawptr(sec.kSecMatchLimitOne),
	}
	query_dict := cf.DictionaryCreate(
		nil,
		&query_keys[0],
		&query_vals[0],
		cf.Index(len(query_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if query_dict == nil {
		return "", .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(query_dict))

	result: cf.TypeRef
	status := sec.SecItemCopyMatching(query_dict, &result)
	if status != sec.errSecSuccess {
		if result != nil {
			cf.Release(result)
		}
		return "", darwin_credential_map_status(status)
	}
	if result == nil {
		return "", .Failed
	}
	defer cf.Release(result)

	if cf.GetTypeID(result) != cf.DataGetTypeID() {
		return "", .Failed
	}
	data := cf.DataRef(result)
	n := int(cf.DataGetLength(data))
	if n < 0 {
		return "", .Failed
	}
	if n == 0 {
		return "", .None
	}
	src := cf.DataGetBytePtr(data)
	if src == nil {
		return "", .Failed
	}
	buf, alloc_err := make([]u8, n, allocator)
	if alloc_err != nil || len(buf) != n {
		delete(buf, allocator)
		return "", .Out_Of_Memory
	}
	mem.copy(raw_data(buf), src, n)
	return string(buf), .None
}

@(private = "package")
platform_credential_delete :: proc(service: string, account: string) -> Credential_Error {
	cf_service := darwin_cf_string(service)
	if cf_service == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_service))

	cf_account := darwin_cf_string(account)
	if cf_account == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(cf_account))

	query_keys := [3]rawptr{
		rawptr(sec.kSecClass),
		rawptr(sec.kSecAttrService),
		rawptr(sec.kSecAttrAccount),
	}
	query_vals := [3]rawptr{
		rawptr(sec.kSecClassGenericPassword),
		rawptr(cf_service),
		rawptr(cf_account),
	}
	query_dict := cf.DictionaryCreate(
		nil,
		&query_keys[0],
		&query_vals[0],
		cf.Index(len(query_keys)),
		&cf.kTypeDictionaryKeyCallBacks,
		&cf.kTypeDictionaryValueCallBacks,
	)
	if query_dict == nil {
		return .Out_Of_Memory
	}
	defer cf.Release(cf.TypeRef(query_dict))

	return darwin_credential_map_status(sec.SecItemDelete(query_dict))
}
