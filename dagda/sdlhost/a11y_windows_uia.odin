#+build windows
package sdlhost

import "base:runtime"
import "core:c"
import "core:sync"
import win "core:sys/windows"

// Pure Odin Windows UI Automation (UIAutomationCore.dll) COM definitions,
// dynamic loader, VARIANT/BSTR/SAFEARRAY helpers, and HWND subclassing.

foreign import oleaut32_a11y "system:OleAut32.lib"
foreign import comctl32_a11y "system:Comctl32.lib"

@(private = "file")
@(default_calling_convention = "system")
foreign oleaut32_a11y {
	SysAllocStringLen     :: proc(psz: [^]u16, length: u32) -> win.BSTR ---
	VariantClear          :: proc(pvarg: ^UIA_VARIANT) -> win.HRESULT ---
	SafeArrayCreateVector :: proc(vt: u16, lLbound: i32, cElements: u32) -> ^UIA_SAFEARRAY ---
	SafeArrayPutElement   :: proc(psa: ^UIA_SAFEARRAY, rgIndices: ^i32, pv: rawptr) -> win.HRESULT ---
	SafeArrayDestroy      :: proc(psa: ^UIA_SAFEARRAY) -> win.HRESULT ---
}

@(private = "package")
@(default_calling_convention = "system")
foreign comctl32_a11y {
	RemoveWindowSubclass :: proc(
		hwnd: win.HWND,
		pfn: win.SUBCLASSPROC,
		uid: win.UINT_PTR,
	) -> win.BOOL ---
}

// --- COM / UIA Constants ---

UIA_ROOT_OBJECT_ID    :: i32(-25)
UIA_APPEND_RUNTIME_ID :: i32(3)

UIA_S_OK                     :: win.HRESULT(0x00000000)
UIA_S_FALSE                  :: win.HRESULT(0x00000001)
UIA_E_NOTIMPL                :: win.HRESULT(-2147467263) // 0x80004001
UIA_E_NOINTERFACE            :: win.HRESULT(-2147467262) // 0x80004002
UIA_E_POINTER                :: win.HRESULT(-2147467261) // 0x80004003
UIA_E_INVALIDARG             :: win.HRESULT(-2147024809) // 0x80070057
UIA_E_OUTOFMEMORY            :: win.HRESULT(-2147024882) // 0x8007000E
UIA_RPC_E_CHANGED_MODE       :: win.HRESULT(-2147417850) // 0x80010106
UIA_E_ELEMENTNOTENABLED      :: win.HRESULT(-2147220992) // 0x80040200
UIA_E_ELEMENTNOTAVAILABLE    :: win.HRESULT(-2147220991) // 0x80040201
UIA_E_INVALIDOPERATION       :: win.HRESULT(-2146233079) // 0x80131509

// VARIANT VARTYPE constants
UIA_VT_EMPTY   :: u16(0)
UIA_VT_I4      :: u16(3)
UIA_VT_R8      :: u16(5)
UIA_VT_BSTR    :: u16(8)
UIA_VT_BOOL    :: u16(11)
UIA_VT_UNKNOWN :: u16(13)

UIA_VARIANT_TRUE  :: i16(-1)
UIA_VARIANT_FALSE :: i16(0)

// ProviderOptions
UIA_ProviderOptions :: i32
UIA_PROVIDER_OPTIONS_SERVER_SIDE            :: UIA_ProviderOptions(0x00000002)
UIA_PROVIDER_OPTIONS_PROVIDER_OWNS_SET_FOCUS :: UIA_ProviderOptions(0x00000010)
UIA_PROVIDER_OPTIONS_USE_COM_THREADING      :: UIA_ProviderOptions(0x00000020)

// NavigateDirection
UIA_NavigateDirection :: enum i32 {
	Parent          = 0,
	NextSibling     = 1,
	PreviousSibling = 2,
	FirstChild      = 3,
	LastChild       = 4,
}

// ToggleState
UIA_ToggleState :: enum i32 {
	Off           = 0,
	On            = 1,
	Indeterminate = 2,
}

// SupportedTextSelection
UIA_SupportedTextSelection :: enum i32 {
	None     = 0,
	Single   = 1,
	Multiple = 2,
}

// TextPatternRangeEndpoint
UIA_TextPatternRangeEndpoint :: enum i32 {
	Start = 0,
	End   = 1,
}

// TextUnit
UIA_TextUnit :: enum i32 {
	Character = 0,
	Format    = 1,
	Word      = 2,
	Line      = 3,
	Paragraph = 4,
	Page      = 5,
	Document  = 6,
}

// ControlType IDs
UIA_ButtonControlTypeId    :: i32(50000)
UIA_EditControlTypeId      :: i32(50004)
UIA_HyperlinkControlTypeId :: i32(50005)
UIA_MenuControlTypeId      :: i32(50009)
UIA_MenuItemControlTypeId :: i32(50011)
UIA_TextControlTypeId     :: i32(50020)
UIA_WindowControlTypeId   :: i32(50032)

// Pattern IDs
UIA_InvokePatternId :: i32(10000)
UIA_ValuePatternId  :: i32(10002)
UIA_TextPatternId   :: i32(10014)
UIA_TogglePatternId :: i32(10015)

// Event IDs
UIA_AutomationFocusChangedEventId :: i32(20005)
UIA_Text_TextSelectionChangedEventId :: i32(20014)
UIA_Text_TextChangedEventId       :: i32(20015)

// Property IDs
UIA_ControlTypePropertyId          :: i32(30003)
UIA_LocalizedControlTypePropertyId :: i32(30004)
UIA_NamePropertyId                 :: i32(30005)
UIA_HasKeyboardFocusPropertyId     :: i32(30008)
UIA_IsKeyboardFocusablePropertyId  :: i32(30009)
UIA_IsEnabledPropertyId            :: i32(30010)
UIA_AutomationIdPropertyId         :: i32(30011)
UIA_IsControlElementPropertyId     :: i32(30016)
UIA_IsContentElementPropertyId     :: i32(30017)
UIA_IsPasswordPropertyId           :: i32(30019)
UIA_IsOffscreenPropertyId          :: i32(30022)
UIA_FrameworkIdPropertyId          :: i32(30024)
UIA_ValueValuePropertyId           :: i32(30045)
UIA_ValueIsReadOnlyPropertyId      :: i32(30046)
UIA_ToggleToggleStatePropertyId    :: i32(30086)
UIA_AriaRolePropertyId             :: i32(30101)
UIA_HeadingLevelPropertyId         :: i32(30173)

// HeadingLevel IDs
UIA_HeadingLevel_None :: i32(80050)
UIA_HeadingLevel1     :: i32(80051)

// --- UIA Structs ---

UIA_SAFEARRAY :: struct {}

UIA_VARIANT :: struct {
	vt:        u16,
	reserved1: u16,
	reserved2: u16,
	reserved3: u16,
	data: struct #raw_union {
		lVal:    i32,
		boolVal: i16,
		dblVal:  f64,
		bstrVal: win.BSTR,
		punkVal: rawptr,
		parray:  ^UIA_SAFEARRAY,
		_pad:    [2]uintptr,
	},
}
#assert(size_of(UIA_VARIANT) == 24)

UIA_Rect :: struct {
	left:   f64,
	top:    f64,
	width:  f64,
	height: f64,
}

UIA_Point :: struct {
	x: f64,
	y: f64,
}

// --- UIA Interface GUIDs ---

IID_IUnknown := win.IID{0x00000000, 0x0000, 0x0000, {0xC0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}}
IID_IRawElementProviderSimple := win.IID{0xD6DD68D1, 0x86FD, 0x4332, {0x86, 0x66, 0x9A, 0xBE, 0xDE, 0xA2, 0xD2, 0x4C}}
IID_IRawElementProviderFragment := win.IID{0xF7063DA8, 0x8359, 0x439C, {0x92, 0x97, 0xBB, 0xC5, 0x29, 0x9A, 0x7D, 0x87}}
IID_IRawElementProviderFragmentRoot := win.IID{0x620CE2A5, 0xAB8F, 0x40A9, {0x86, 0xCB, 0xDE, 0x3C, 0x75, 0x59, 0x9B, 0x58}}
IID_IInvokeProvider := win.IID{0x54FCB24B, 0xE18E, 0x47A2, {0xB4, 0xD3, 0xEC, 0xCB, 0xE7, 0x75, 0x99, 0xA2}}
IID_IToggleProvider := win.IID{0x56D00BD0, 0xC4F4, 0x433C, {0xA8, 0x36, 0x1A, 0x52, 0xA5, 0x7E, 0x08, 0x92}}
IID_IValueProvider := win.IID{0xC7935180, 0x6FB3, 0x4201, {0xB1, 0x74, 0x7D, 0xF7, 0x3A, 0xDB, 0xF6, 0x4A}}
IID_ITextProvider := win.IID{0x3589C92C, 0x63F3, 0x4367, {0x99, 0xBB, 0xAD, 0xA6, 0x53, 0xB7, 0x7C, 0xF2}}
IID_ITextRangeProvider := win.IID{0x5347AD7B, 0xC355, 0x46F8, {0xAF, 0xF5, 0x90, 0x90, 0x33, 0x58, 0x2F, 0x63}}

uia_guid_equal :: proc "contextless" (a: win.REFIID, b: ^win.IID) -> bool {
	if a == nil || b == nil {
		return false
	}
	return a.Data1 == b.Data1 && a.Data2 == b.Data2 && a.Data3 == b.Data3 && a.Data4 == b.Data4
}

// --- UIA COM Interface Definitions ---

IRawElementProviderSimple :: struct {
	vtbl: ^IRawElementProviderSimple_VTable,
}
IRawElementProviderSimple_VTable :: struct {
	QueryInterface:            proc "system" (this: ^IRawElementProviderSimple, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:                    proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG,
	Release:                   proc "system" (this: ^IRawElementProviderSimple) -> win.ULONG,
	get_ProviderOptions:       proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^UIA_ProviderOptions) -> win.HRESULT,
	GetPatternProvider:        proc "system" (this: ^IRawElementProviderSimple, patternId: i32, pRetVal: ^^win.IUnknown) -> win.HRESULT,
	GetPropertyValue:          proc "system" (this: ^IRawElementProviderSimple, propertyId: i32, pRetVal: ^UIA_VARIANT) -> win.HRESULT,
	get_HostRawElementProvider: proc "system" (this: ^IRawElementProviderSimple, pRetVal: ^^IRawElementProviderSimple) -> win.HRESULT,
}

IRawElementProviderFragment :: struct {
	vtbl: ^IRawElementProviderFragment_VTable,
}
IRawElementProviderFragment_VTable :: struct {
	QueryInterface:           proc "system" (this: ^IRawElementProviderFragment, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:                   proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG,
	Release:                  proc "system" (this: ^IRawElementProviderFragment) -> win.ULONG,
	Navigate:                 proc "system" (this: ^IRawElementProviderFragment, direction: UIA_NavigateDirection, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT,
	GetRuntimeId:             proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
	get_BoundingRectangle:    proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^UIA_Rect) -> win.HRESULT,
	GetEmbeddedFragmentRoots: proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
	SetFocus:                 proc "system" (this: ^IRawElementProviderFragment) -> win.HRESULT,
	get_FragmentRoot:         proc "system" (this: ^IRawElementProviderFragment, pRetVal: ^^IRawElementProviderFragmentRoot) -> win.HRESULT,
}

IRawElementProviderFragmentRoot :: struct {
	vtbl: ^IRawElementProviderFragmentRoot_VTable,
}
IRawElementProviderFragmentRoot_VTable :: struct {
	QueryInterface:           proc "system" (this: ^IRawElementProviderFragmentRoot, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:                   proc "system" (this: ^IRawElementProviderFragmentRoot) -> win.ULONG,
	Release:                  proc "system" (this: ^IRawElementProviderFragmentRoot) -> win.ULONG,
	ElementProviderFromPoint: proc "system" (this: ^IRawElementProviderFragmentRoot, x: f64, y: f64, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT,
	GetFocus:                 proc "system" (this: ^IRawElementProviderFragmentRoot, pRetVal: ^^IRawElementProviderFragment) -> win.HRESULT,
}

IInvokeProvider :: struct {
	vtbl: ^IInvokeProvider_VTable,
}
IInvokeProvider_VTable :: struct {
	QueryInterface: proc "system" (this: ^IInvokeProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:         proc "system" (this: ^IInvokeProvider) -> win.ULONG,
	Release:        proc "system" (this: ^IInvokeProvider) -> win.ULONG,
	Invoke:         proc "system" (this: ^IInvokeProvider) -> win.HRESULT,
}

IToggleProvider :: struct {
	vtbl: ^IToggleProvider_VTable,
}
IToggleProvider_VTable :: struct {
	QueryInterface:  proc "system" (this: ^IToggleProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:          proc "system" (this: ^IToggleProvider) -> win.ULONG,
	Release:         proc "system" (this: ^IToggleProvider) -> win.ULONG,
	Toggle:          proc "system" (this: ^IToggleProvider) -> win.HRESULT,
	get_ToggleState: proc "system" (this: ^IToggleProvider, pRetVal: ^UIA_ToggleState) -> win.HRESULT,
}

IValueProvider :: struct {
	vtbl: ^IValueProvider_VTable,
}
IValueProvider_VTable :: struct {
	QueryInterface: proc "system" (this: ^IValueProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:         proc "system" (this: ^IValueProvider) -> win.ULONG,
	Release:        proc "system" (this: ^IValueProvider) -> win.ULONG,
	SetValue:       proc "system" (this: ^IValueProvider, val: win.LPCWSTR) -> win.HRESULT,
	get_Value:      proc "system" (this: ^IValueProvider, pRetVal: ^win.BSTR) -> win.HRESULT,
	get_IsReadOnly: proc "system" (this: ^IValueProvider, pRetVal: ^win.BOOL) -> win.HRESULT,
}

ITextProvider :: struct {
	vtbl: ^ITextProvider_VTable,
}
ITextProvider_VTable :: struct {
	QueryInterface:             proc "system" (this: ^ITextProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:                     proc "system" (this: ^ITextProvider) -> win.ULONG,
	Release:                    proc "system" (this: ^ITextProvider) -> win.ULONG,
	GetSelection:               proc "system" (this: ^ITextProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
	GetVisibleRanges:           proc "system" (this: ^ITextProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
	RangeFromChild:             proc "system" (this: ^ITextProvider, childElement: ^IRawElementProviderSimple, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	RangeFromPoint:             proc "system" (this: ^ITextProvider, point: UIA_Point, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	get_DocumentRange:          proc "system" (this: ^ITextProvider, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	get_SupportedTextSelection: proc "system" (this: ^ITextProvider, pRetVal: ^UIA_SupportedTextSelection) -> win.HRESULT,
}

ITextRangeProvider :: struct {
	vtbl: ^ITextRangeProvider_VTable,
}
ITextRangeProvider_VTable :: struct {
	QueryInterface:        proc "system" (this: ^ITextRangeProvider, riid: win.REFIID, ppv: ^rawptr) -> win.HRESULT,
	AddRef:                proc "system" (this: ^ITextRangeProvider) -> win.ULONG,
	Release:               proc "system" (this: ^ITextRangeProvider) -> win.ULONG,
	Clone:                 proc "system" (this: ^ITextRangeProvider, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	Compare:               proc "system" (this: ^ITextRangeProvider, range: ^ITextRangeProvider, pRetVal: ^win.BOOL) -> win.HRESULT,
	CompareEndpoints:      proc "system" (this: ^ITextRangeProvider, endpoint: UIA_TextPatternRangeEndpoint, targetRange: ^ITextRangeProvider, targetEndpoint: UIA_TextPatternRangeEndpoint, pRetVal: ^c.int) -> win.HRESULT,
	ExpandToEnclosingUnit: proc "system" (this: ^ITextRangeProvider, unit: UIA_TextUnit) -> win.HRESULT,
	FindAttribute:         proc "system" (this: ^ITextRangeProvider, attributeId: i32, val: UIA_VARIANT, backward: win.BOOL, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	FindText:              proc "system" (this: ^ITextRangeProvider, text: win.BSTR, backward: win.BOOL, ignoreCase: win.BOOL, pRetVal: ^^ITextRangeProvider) -> win.HRESULT,
	GetAttributeValue:     proc "system" (this: ^ITextRangeProvider, attributeId: i32, pRetVal: ^UIA_VARIANT) -> win.HRESULT,
	GetBoundingRectangles: proc "system" (this: ^ITextRangeProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
	GetEnclosingElement:   proc "system" (this: ^ITextRangeProvider, pRetVal: ^^IRawElementProviderSimple) -> win.HRESULT,
	GetText:               proc "system" (this: ^ITextRangeProvider, maxLength: c.int, pRetVal: ^win.BSTR) -> win.HRESULT,
	Move:                  proc "system" (this: ^ITextRangeProvider, unit: UIA_TextUnit, count: c.int, pRetVal: ^c.int) -> win.HRESULT,
	MoveEndpointByUnit:    proc "system" (this: ^ITextRangeProvider, endpoint: UIA_TextPatternRangeEndpoint, unit: UIA_TextUnit, count: c.int, pRetVal: ^c.int) -> win.HRESULT,
	MoveEndpointByRange:   proc "system" (this: ^ITextRangeProvider, endpoint: UIA_TextPatternRangeEndpoint, targetRange: ^ITextRangeProvider, targetEndpoint: UIA_TextPatternRangeEndpoint) -> win.HRESULT,
	Select:                proc "system" (this: ^ITextRangeProvider) -> win.HRESULT,
	AddToSelection:        proc "system" (this: ^ITextRangeProvider) -> win.HRESULT,
	RemoveFromSelection:   proc "system" (this: ^ITextRangeProvider) -> win.HRESULT,
	ScrollIntoView:        proc "system" (this: ^ITextRangeProvider, alignToTop: win.BOOL) -> win.HRESULT,
	GetChildren:           proc "system" (this: ^ITextRangeProvider, pRetVal: ^^UIA_SAFEARRAY) -> win.HRESULT,
}

// --- Dynamic UIAutomationCore.dll Loader ---

UIA_API :: struct {
	loaded:                              bool,
	module:                              win.HMODULE,
	ReturnRawElementProvider:            proc "system" (hwnd: win.HWND, wParam: win.WPARAM, lParam: win.LPARAM, el: ^IRawElementProviderSimple) -> win.LRESULT,
	HostProviderFromHwnd:                proc "system" (hwnd: win.HWND, ppProvider: ^^IRawElementProviderSimple) -> win.HRESULT,
	RaiseAutomationEvent:                proc "system" (pProvider: ^IRawElementProviderSimple, id: i32) -> win.HRESULT,
	RaiseAutomationPropertyChangedEvent: proc "system" (pProvider: ^IRawElementProviderSimple, id: i32, oldValue: UIA_VARIANT, newValue: UIA_VARIANT) -> win.HRESULT,
	DisconnectProvider:                  proc "system" (pProvider: ^IRawElementProviderSimple) -> win.HRESULT,
	ClientsAreListening:                 proc "system" () -> win.BOOL,
}

@(private = "file")
uia_api_mu: sync.Mutex
@(private = "file")
uia_api_singleton: UIA_API
@(private = "file")
uia_api_attempted: bool

@(private = "package")
uia_load_api :: proc() -> ^UIA_API {
	sync.mutex_lock(&uia_api_mu)
	defer sync.mutex_unlock(&uia_api_mu)
	if uia_api_attempted {
		return uia_api_singleton.loaded ? &uia_api_singleton : nil
	}
	uia_api_attempted = true
	mod := win.LoadLibraryW(win.L("UIAutomationCore.dll"))
	if mod == nil {
		return nil
	}
	ret_raw := win.GetProcAddress(mod, "UiaReturnRawElementProvider")
	host_hwnd := win.GetProcAddress(mod, "UiaHostProviderFromHwnd")
	raise_ev := win.GetProcAddress(mod, "UiaRaiseAutomationEvent")
	raise_prop := win.GetProcAddress(mod, "UiaRaiseAutomationPropertyChangedEvent")
	disc := win.GetProcAddress(mod, "UiaDisconnectProvider")
	listening := win.GetProcAddress(mod, "UiaClientsAreListening")
	if ret_raw == nil || host_hwnd == nil || raise_ev == nil || raise_prop == nil || disc == nil || listening == nil {
		win.FreeLibrary(mod)
		return nil
	}
	uia_api_singleton = {
		loaded                              = true,
		module                              = mod,
		ReturnRawElementProvider            = auto_cast ret_raw,
		HostProviderFromHwnd                = auto_cast host_hwnd,
		RaiseAutomationEvent                = auto_cast raise_ev,
		RaiseAutomationPropertyChangedEvent = auto_cast raise_prop,
		DisconnectProvider                  = auto_cast disc,
		ClientsAreListening                 = auto_cast listening,
	}
	return &uia_api_singleton
}

// --- VARIANT / BSTR / SAFEARRAY Helpers ---

uia_variant_empty :: proc "contextless" () -> UIA_VARIANT {
	return {vt = UIA_VT_EMPTY}
}

uia_variant_i4 :: proc(v: i32) -> UIA_VARIANT {
	res := UIA_VARIANT{vt = UIA_VT_I4}
	res.data.lVal = v
	return res
}

uia_variant_bool :: proc(v: bool) -> UIA_VARIANT {
	res := UIA_VARIANT{vt = UIA_VT_BOOL}
	res.data.boolVal = v ? UIA_VARIANT_TRUE : UIA_VARIANT_FALSE
	return res
}

uia_alloc_bstr_utf16 :: proc(units: []u16) -> win.BSTR {
	if len(units) == 0 {
		empty: [1]u16 = {0}
		return SysAllocStringLen(&empty[0], 0)
	}
	return SysAllocStringLen(&units[0], u32(len(units)))
}

uia_alloc_bstr_utf8 :: proc(s: string) -> win.BSTR {
	if len(s) == 0 {
		empty: [1]u16 = {0}
		return SysAllocStringLen(&empty[0], 0)
	}
	units := a11y_utf8_to_utf16(s)
	defer delete(units)
	return uia_alloc_bstr_utf16(units)
}

uia_variant_bstr_utf8 :: proc(s: string) -> UIA_VARIANT {
	bstr := uia_alloc_bstr_utf8(s)
	if bstr == nil {
		return uia_variant_empty()
	}
	res := UIA_VARIANT{vt = UIA_VT_BSTR}
	res.data.bstrVal = bstr
	return res
}

uia_variant_bstr_utf16 :: proc(units: []u16) -> UIA_VARIANT {
	bstr := uia_alloc_bstr_utf16(units)
	if bstr == nil {
		return uia_variant_empty()
	}
	res := UIA_VARIANT{vt = UIA_VT_BSTR}
	res.data.bstrVal = bstr
	return res
}

uia_variant_clear :: proc(v: ^UIA_VARIANT) {
	if v != nil && v.vt != UIA_VT_EMPTY {
		_ = VariantClear(v)
	}
}

uia_make_runtime_id_safearray :: proc(id: u64) -> ^UIA_SAFEARRAY {
	sa := SafeArrayCreateVector(UIA_VT_I4, 0, 3)
	if sa == nil {
		return nil
	}
	vals := [3]i32{
		UIA_APPEND_RUNTIME_ID,
		i32(u32(id & 0xFFFFFFFF)),
		i32(u32((id >> 32) & 0xFFFFFFFF)),
	}
	for i := i32(0); i < 3; i += 1 {
		idx := i
		if SafeArrayPutElement(sa, &idx, &vals[i]) != UIA_S_OK {
			_ = SafeArrayDestroy(sa)
			return nil
		}
	}
	return sa
}

uia_destroy_provider_array :: proc(sa: ^UIA_SAFEARRAY) { _ = SafeArrayDestroy(sa) }

uia_provider_array :: proc(items: []^IRawElementProviderSimple) -> ^UIA_SAFEARRAY {
	sa := SafeArrayCreateVector(UIA_VT_UNKNOWN, 0, u32(len(items)))
	if sa == nil { return nil }
	for item, i in items {
		idx := i32(i)
		if SafeArrayPutElement(sa, &idx, rawptr(item)) != UIA_S_OK {
			_ = SafeArrayDestroy(sa)
			return nil
		}
	}
	return sa
}

uia_make_unknown_safearray_1 :: proc(unk: ^win.IUnknown) -> ^UIA_SAFEARRAY {
	sa := SafeArrayCreateVector(UIA_VT_UNKNOWN, 0, 1)
	if sa == nil {
		return nil
	}
	idx: i32 = 0
	// SafeArrayPutElement for VT_UNKNOWN expects the IUnknown* directly and calls AddRef on it.
	if SafeArrayPutElement(sa, &idx, rawptr(unk)) != UIA_S_OK {
		_ = SafeArrayDestroy(sa)
		return nil
	}
	return sa
}

uia_make_empty_safearray :: proc "contextless" (vt: u16) -> ^UIA_SAFEARRAY {
	return SafeArrayCreateVector(vt, 0, 0)
}

uia_make_rect_safearray :: proc(r: UIA_Rect) -> ^UIA_SAFEARRAY {
	sa := SafeArrayCreateVector(UIA_VT_R8, 0, 4)
	if sa == nil {
		return nil
	}
	vals := [4]f64{r.left, r.top, r.width, r.height}
	for i := i32(0); i < 4; i += 1 {
		idx := i
		if SafeArrayPutElement(sa, &idx, &vals[i]) != UIA_S_OK {
			_ = SafeArrayDestroy(sa)
			return nil
		}
	}
	return sa
}

uia_lpcwstr_to_utf8_checked :: proc(ws: win.LPCWSTR, allocator := context.allocator) -> (s: string, ok: bool) {
	if ws == nil {
		return "", true
	}
	n := 0
	ptr := ([^]u16)(ws)
	for ptr[n] != 0 {
		n += 1
	}
	if n == 0 {
		return "", true
	}
	return a11y_utf16_to_utf8_checked(ptr[:n], allocator)
}

uia_lpcwstr_to_utf8 :: proc(ws: win.LPCWSTR, allocator := context.allocator) -> string {
	s, _ := uia_lpcwstr_to_utf8_checked(ws, allocator)
	return s
}

// --- Process-Lifetime Synchronized Allocator for OS-Retained COM Objects ---
//
// COM/UIA clients may release a provider on an arbitrary RPC thread even after
// sdlhost.run returns and any caller-scoped allocator has been torn down.
// Backing OS-retained provider storage with Win32's serialized process heap
// guarantees safe deallocation across thread and lifetime boundaries.

@(private = "file")
win_a11y_heap_alloc_aligned :: proc(heap: win.HANDLE, size, alignment: int, zeroed: bool) -> (rawptr, runtime.Allocator_Error) {
	if size <= 0 {
		return nil, nil
	}
	align := max(alignment, align_of(rawptr))
	if (align & (align - 1)) != 0 {
		return nil, .Invalid_Argument
	}
	// Allocate space for alignment padding + stored raw base pointer just before the aligned pointer.
	total := size + align + size_of(rawptr)
	flags := zeroed ? win.HEAP_ZERO_MEMORY : win.DWORD(0)
	raw := win.HeapAlloc(heap, flags, win.SIZE_T(total))
	if raw == nil {
		return nil, .Out_Of_Memory
	}
	base := uintptr(raw) + uintptr(size_of(rawptr))
	mask := uintptr(align - 1)
	aligned := (base + mask) & ~mask
	(^rawptr)(aligned - uintptr(size_of(rawptr)))^ = raw
	return rawptr(aligned), nil
}

@(private = "file")
win_a11y_heap_free_aligned :: proc(heap: win.HANDLE, ptr: rawptr) {
	if ptr == nil {
		return
	}
	raw := (^rawptr)(uintptr(ptr) - uintptr(size_of(rawptr)))^
	if raw != nil {
		_ = win.HeapFree(heap, 0, raw)
	}
}

@(private = "file")
win_a11y_process_heap_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	_ = allocator_data
	_ = location
	heap := win.GetProcessHeap()
	if heap == nil {
		return nil, .Out_Of_Memory
	}
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		p, err := win_a11y_heap_alloc_aligned(heap, size, alignment, mode == .Alloc)
		if err != nil || p == nil {
			return nil, err
		}
		return ([^]byte)(p)[:size], nil
	case .Free:
		win_a11y_heap_free_aligned(heap, old_memory)
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		if old_memory == nil {
			p, err := win_a11y_heap_alloc_aligned(heap, size, alignment, mode == .Resize)
			if err != nil || p == nil {
				return nil, err
			}
			return ([^]byte)(p)[:size], nil
		}
		if size <= 0 {
			win_a11y_heap_free_aligned(heap, old_memory)
			return nil, nil
		}
		p, err := win_a11y_heap_alloc_aligned(heap, size, alignment, mode == .Resize)
		if err != nil || p == nil {
			return nil, err
		}
		copy_n := min(old_size, size)
		if copy_n > 0 {
			runtime.mem_copy_non_overlapping(p, old_memory, copy_n)
		}
		win_a11y_heap_free_aligned(heap, old_memory)
		return ([^]byte)(p)[:size], nil
	case .Free_All:
		return nil, .Mode_Not_Implemented
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, .Mode_Not_Implemented
}

@(private = "package")
win_a11y_process_heap_allocator :: proc() -> runtime.Allocator {
	return {
		procedure = win_a11y_process_heap_alloc_proc,
		data      = nil,
	}
}
