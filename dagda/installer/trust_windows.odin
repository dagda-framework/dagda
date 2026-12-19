#+build windows
package installer

import win32 "core:sys/windows"

// signature_trusted asks Windows whether path carries an Authenticode
// signature that chains to a trusted root (WinVerifyTrust with the generic
// verify action). Unsigned, tampered and test-signed files all return false.

foreign import wintrust "system:Wintrust.lib"

@(private = "file")
WINTRUST_FILE_INFO :: struct {
	cbStruct:       win32.DWORD,
	pcwszFilePath:  win32.LPCWSTR,
	hFile:          win32.HANDLE,
	pgKnownSubject: ^win32.GUID,
}

@(private = "file")
WINTRUST_DATA :: struct {
	cbStruct:            win32.DWORD,
	pPolicyCallbackData: rawptr,
	pSIPClientData:      rawptr,
	dwUIChoice:          win32.DWORD,
	fdwRevocationChecks: win32.DWORD,
	dwUnionChoice:       win32.DWORD,
	pFile:               ^WINTRUST_FILE_INFO,
	dwStateAction:       win32.DWORD,
	hWVTStateData:       win32.HANDLE,
	pwszURLReference:    win32.LPCWSTR,
	dwProvFlags:         win32.DWORD,
	dwUIContext:         win32.DWORD,
	pSignatureSettings:  rawptr,
}

@(default_calling_convention = "system")
foreign wintrust {
	@(private = "file")
	WinVerifyTrust :: proc(hwnd: win32.HWND, pgActionID: ^win32.GUID, pWVTData: rawptr) -> win32.LONG ---
}

@(private = "file")
WTD_UI_NONE :: 2
@(private = "file")
WTD_REVOKE_NONE :: 0
@(private = "file")
WTD_CHOICE_FILE :: 1
@(private = "file")
WTD_STATEACTION_VERIFY :: 1
@(private = "file")
WTD_STATEACTION_CLOSE :: 2
@(private = "file")
WTD_CACHE_ONLY_URL_RETRIEVAL :: 0x1000

// WINTRUST_ACTION_GENERIC_VERIFY_V2
@(private = "file")
generic_verify_v2 := win32.GUID{0x00AAC56B, 0xCD44, 0x11D0, {0x8C, 0xC2, 0x00, 0xC0, 0x4F, 0xC2, 0x95, 0xEE}}

signature_trusted :: proc(path: string) -> bool {
	path_w := win32.utf8_to_wstring(path, context.temp_allocator)
	file := WINTRUST_FILE_INFO{
		cbStruct      = size_of(WINTRUST_FILE_INFO),
		pcwszFilePath = path_w,
	}
	data := WINTRUST_DATA{
		cbStruct            = size_of(WINTRUST_DATA),
		dwUIChoice          = WTD_UI_NONE,
		fdwRevocationChecks = WTD_REVOKE_NONE,
		dwUnionChoice       = WTD_CHOICE_FILE,
		pFile               = &file,
		dwStateAction       = WTD_STATEACTION_VERIFY,
		dwProvFlags         = WTD_CACHE_ONLY_URL_RETRIEVAL,
	}
	status := WinVerifyTrust(nil, &generic_verify_v2, &data)
	data.dwStateAction = WTD_STATEACTION_CLOSE
	_ = WinVerifyTrust(nil, &generic_verify_v2, &data)
	return status == 0
}
