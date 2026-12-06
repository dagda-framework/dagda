// Separate real Windows UI Automation (IUIAutomation) client acceptance check
// for Dagda's native Windows SDL host (issue #150).
//
// Connects to the running Dagda HWND via the real Windows UIA subsystem
// (WM_GETOBJECT -> UiaReturnRawElementProvider -> cross-process COM), inspects
// the semantic tree, verifies roles/states/heading level/disabled/checked,
// tests focus, UTF-16 text editing & selection (including surrogate pairs),
// and invokes native actions.

#define UNICODE
#define _UNICODE

#include <windows.h>
#include <ole2.h>
#include <uiautomation.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "oleaut32.lib")
#pragma comment(lib, "user32.lib")

struct FindHwndCtx {
	DWORD pid;
	HWND hwnd;
};

static BOOL CALLBACK enum_windows_cb(HWND hwnd, LPARAM lparam) {
	auto* ctx = reinterpret_cast<FindHwndCtx*>(lparam);
	DWORD wpid = 0;
	GetWindowThreadProcessId(hwnd, &wpid);
	if (wpid != ctx->pid) {
		return TRUE;
	}
	if (!IsWindowVisible(hwnd)) {
		return TRUE;
	}
	wchar_t title[256] = {};
	GetWindowTextW(hwnd, title, 256);
	if (wcscmp(title, L"Dagda Accessibility") == 0) {
		ctx->hwnd = hwnd;
		return FALSE;
	}
	return TRUE;
}

static std::string w2utf8(const std::wstring& ws) {
	if (ws.empty()) return {};
	int n = WideCharToMultiByte(CP_UTF8, 0, ws.data(), (int)ws.size(), nullptr, 0, nullptr, nullptr);
	std::string out(n, '\0');
	WideCharToMultiByte(CP_UTF8, 0, ws.data(), (int)ws.size(), &out[0], n, nullptr, nullptr);
	return out;
}

static std::wstring bstr_to_wstr(BSTR b) {
	if (!b) return {};
	return std::wstring(b, SysStringLen(b));
}

static std::wstring get_auto_id(IUIAutomationElement* el) {
	BSTR b = nullptr;
	if (SUCCEEDED(el->get_CurrentAutomationId(&b)) && b) {
		std::wstring s = bstr_to_wstr(b);
		SysFreeString(b);
		return s;
	}
	return {};
}

static std::wstring get_name(IUIAutomationElement* el) {
	BSTR b = nullptr;
	if (SUCCEEDED(el->get_CurrentName(&b)) && b) {
		std::wstring s = bstr_to_wstr(b);
		SysFreeString(b);
		return s;
	}
	return {};
}

static IUIAutomationElement* find_child_by_auto_id(
	IUIAutomationTreeWalker* walker,
	IUIAutomationElement* root,
	const wchar_t* target_id
) {
	IUIAutomationElement* cur = nullptr;
	if (FAILED(walker->GetFirstChildElement(root, &cur)) || !cur) {
		return nullptr;
	}
	while (cur) {
		if (get_auto_id(cur) == target_id) {
			return cur;
		}
		IUIAutomationElement* next = nullptr;
		HRESULT hr = walker->GetNextSiblingElement(cur, &next);
		cur->Release();
		if (FAILED(hr)) {
			return nullptr;
		}
		cur = next;
	}
	return nullptr;
}

static bool fail(const char* msg, HRESULT hr = S_OK) {
	if (hr != S_OK) {
		std::fprintf(stderr, "FAIL: %s (hr=0x%08lx)\n", msg, (unsigned long)hr);
	} else {
		std::fprintf(stderr, "FAIL: %s\n", msg);
	}
	return false;
}

int main(int argc, char** argv) {
	DWORD target_pid = 0;
	DWORD timeout_ms = 15000;
	bool verify_stale_on_stdin = false;
	for (int i = 1; i < argc; i++) {
		if (std::strcmp(argv[i], "--pid") == 0 && i + 1 < argc) {
			target_pid = (DWORD)std::strtoul(argv[++i], nullptr, 10);
		} else if (std::strcmp(argv[i], "--timeout-ms") == 0 && i + 1 < argc) {
			timeout_ms = (DWORD)std::strtoul(argv[++i], nullptr, 10);
		} else if (std::strcmp(argv[i], "--verify-stale-on-stdin") == 0) {
			verify_stale_on_stdin = true;
		}
	}
	if (target_pid == 0) {
		std::fprintf(stderr, "usage: win_uia_client --pid <PID> [--timeout-ms <MS>]\n");
		return 2;
	}

	HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
	if (FAILED(hr)) {
		fail("CoInitializeEx failed", hr);
		return 1;
	}

	int exit_code = 1;
	IUIAutomation2* uia = nullptr;
	IUIAutomationTreeWalker* walker = nullptr;
	IUIAutomationElement* win_el = nullptr;

	auto cleanup = [&]() {
		if (win_el) win_el->Release();
		if (walker) walker->Release();
		if (uia) uia->Release();
		CoUninitialize();
	};

	hr = CoCreateInstance(CLSID_CUIAutomation8, nullptr, CLSCTX_INPROC_SERVER, IID_IUIAutomation2, (void**)&uia);
	if (FAILED(hr) || !uia) {
		fail("CoCreateInstance(CLSID_CUIAutomation8, IID_IUIAutomation2) failed", hr);
		cleanup();
		return 1;
	}
	// Disable client-side AutoSetFocus (defaults to TRUE in UIA) so pattern
	// calls (Invoke/Toggle/SetValue) do not synthesize SetFocus on the target
	// before invoking Dagda's provider, letting us verify that Dagda preserves
	// focus and caret/selection across native accessibility actions while
	// explicit SetFocus() calls still move focus.
	hr = uia->put_AutoSetFocus(FALSE);
	if (FAILED(hr)) {
		fail("IUIAutomation2::put_AutoSetFocus(FALSE) failed", hr);
		cleanup();
		return 1;
	}

	hr = uia->get_ControlViewWalker(&walker);
	if (FAILED(hr) || !walker) {
		fail("get_ControlViewWalker failed", hr);
		cleanup();
		return 1;
	}

	// 1. Poll for the real Dagda HWND belonging to target_pid.
	DWORD deadline = GetTickCount() + timeout_ms;
	HWND hwnd = nullptr;
	while (GetTickCount() < deadline) {
		FindHwndCtx ctx{target_pid, nullptr};
		EnumWindows(enum_windows_cb, reinterpret_cast<LPARAM>(&ctx));
		if (ctx.hwnd != nullptr) {
			hwnd = ctx.hwnd;
			break;
		}
		Sleep(50);
	}
	if (!hwnd) {
		fail("Timed out waiting for Dagda Accessibility HWND");
		cleanup();
		return 1;
	}
	std::printf("OK: found HWND=%p for pid=%lu\n", (void*)hwnd, (unsigned long)target_pid);

	// 2. Connect via real UIA ElementFromHandle (triggers WM_GETOBJECT) and wait
	//    until Dagda's provider tree is attached (not just Win32's native TitleBar).
	while (GetTickCount() < deadline) {
		hr = uia->ElementFromHandle(hwnd, &win_el);
		if (SUCCEEDED(hr) && win_el) {
			IUIAutomationElement* probe = find_child_by_auto_id(walker, win_el, L"canvas.heading");
			if (probe) {
				probe->Release();
				break;
			}
			win_el->Release();
			win_el = nullptr;
		}
		Sleep(50);
	}
	if (!win_el) {
		// Dump whatever children exist on the HWND for diagnostics.
		if (SUCCEEDED(uia->ElementFromHandle(hwnd, &win_el)) && win_el) {
			IUIAutomationElement* cur = nullptr;
			if (SUCCEEDED(walker->GetFirstChildElement(win_el, &cur))) {
				while (cur) {
					CONTROLTYPEID dct = 0;
					cur->get_CurrentControlType(&dct);
					std::fprintf(stderr, "DIAG child: ct=%d auto_id='%s' name='%s'\n",
						(int)dct, w2utf8(get_auto_id(cur)).c_str(), w2utf8(get_name(cur)).c_str());
					IUIAutomationElement* next = nullptr;
					HRESULT nhr = walker->GetNextSiblingElement(cur, &next);
					cur->Release();
					if (FAILED(nhr)) break;
					cur = next;
				}
			}
		}
		fail("ElementFromHandle timed out waiting for Dagda UIA tree (canvas.heading)");
		cleanup();
		return 1;
	}

	CONTROLTYPEID win_ct = 0;
	win_el->get_CurrentControlType(&win_ct);
	if (win_ct != UIA_WindowControlTypeId) {
		fail("Root element ControlType is not Window");
		cleanup();
		return 1;
	}
	std::wstring win_name = get_name(win_el);
	if (win_name != L"Dagda Accessibility") {
		std::fprintf(stderr, "FAIL: unexpected window name: %s\n", w2utf8(win_name).c_str());
		cleanup();
		return 1;
	}
	std::printf("OK: root window control type & name verified\n");

	// 3. Locate and verify semantic nodes via ControlViewWalker.
	auto* el_heading = find_child_by_auto_id(walker, win_el, L"canvas.heading");
	auto* el_body    = find_child_by_auto_id(walker, win_el, L"canvas.body");
	auto* el_title   = find_child_by_auto_id(walker, win_el, L"canvas.title");
	auto* el_submit  = find_child_by_auto_id(walker, win_el, L"canvas.submit");
	auto* el_bold    = find_child_by_auto_id(walker, win_el, L"toolbar.bold");
	auto* el_save    = find_child_by_auto_id(walker, win_el, L"menu.file.save");
	auto* el_wrap    = find_child_by_auto_id(walker, win_el, L"menu.view.wrap");

	auto release_nodes = [&]() {
		if (el_heading) el_heading->Release();
		if (el_body) el_body->Release();
		if (el_title) el_title->Release();
		if (el_submit) el_submit->Release();
		if (el_bold) el_bold->Release();
		if (el_save) el_save->Release();
		if (el_wrap) el_wrap->Release();
	};

	if (!el_heading || !el_body || !el_title || !el_submit || !el_bold || !el_save || !el_wrap) {
		std::fprintf(stderr, "DIAG missing: heading=%d body=%d title=%d submit=%d bold=%d save=%d wrap=%d\n",
			el_heading != nullptr, el_body != nullptr, el_title != nullptr,
			el_submit != nullptr, el_bold != nullptr, el_save != nullptr, el_wrap != nullptr);
		fail("Missing one or more expected UIA child nodes");
		release_nodes();
		cleanup();
		return 1;
	}

	// Verify Heading: ControlType=Text, Name="Accessibility Demo", HeadingLevel=HeadingLevel1
	CONTROLTYPEID ct = 0;
	el_heading->get_CurrentControlType(&ct);
	if (ct != UIA_TextControlTypeId || get_name(el_heading) != L"Accessibility Demo") {
		fail("Heading control type or name mismatch");
		release_nodes();
		cleanup();
		return 1;
	}
	VARIANT hlevel;
	VariantInit(&hlevel);
	hr = el_heading->GetCurrentPropertyValue(UIA_HeadingLevelPropertyId, &hlevel);
	if (FAILED(hr) || hlevel.vt != VT_I4 || hlevel.lVal != HeadingLevel1) {
		VariantClear(&hlevel);
		fail("Heading level is not HeadingLevel1");
		release_nodes();
		cleanup();
		return 1;
	}
	VariantClear(&hlevel);
	std::printf("OK: heading verified (level 1)\n");

	// Verify Disabled menu item (Save)
	BOOL enabled = TRUE;
	el_save->get_CurrentIsEnabled(&enabled);
	if (enabled != FALSE) {
		fail("Disabled menu item 'Save' reported IsEnabled=TRUE");
		release_nodes();
		cleanup();
		return 1;
	}
	if (SUCCEEDED(el_save->SetFocus())) {
		fail("SetFocus on disabled menu item unexpectedly succeeded");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: disabled menu item verified\n");

	// Verify Checked menu item (Word Wrap)
	IUIAutomationTogglePattern* wrap_toggle = nullptr;
	hr = el_wrap->GetCurrentPatternAs(UIA_TogglePatternId, IID_IUIAutomationTogglePattern, (void**)&wrap_toggle);
	if (FAILED(hr) || !wrap_toggle) {
		fail("Checked menu item 'Word Wrap' missing TogglePattern", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	ToggleState wrap_state = ToggleState_Off;
	wrap_toggle->get_CurrentToggleState(&wrap_state);
	wrap_toggle->Release();
	if (wrap_state != ToggleState_On) {
		fail("Checked menu item 'Word Wrap' ToggleState != On");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: checked menu item verified\n");

	// Verify Editable Paragraph (body) initial value & Focus via UIA
	el_body->get_CurrentControlType(&ct);
	if (ct != UIA_EditControlTypeId || get_name(el_body) != L"Document body") {
		fail("Body paragraph control type or name mismatch");
		release_nodes();
		cleanup();
		return 1;
	}
	IUIAutomationValuePattern* body_val = nullptr;
	hr = el_body->GetCurrentPatternAs(UIA_ValuePatternId, IID_IUIAutomationValuePattern, (void**)&body_val);
	if (FAILED(hr) || !body_val) {
		fail("Body missing ValuePattern", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	BSTR init_bstr = nullptr;
	body_val->get_CurrentValue(&init_bstr);
	std::wstring init_text = bstr_to_wstr(init_bstr);
	if (init_bstr) SysFreeString(init_bstr);
	if (init_text != L"Hello caf\u00E9") {
		std::fprintf(stderr, "FAIL: unexpected initial body value: %s\n", w2utf8(init_text).c_str());
		body_val->Release();
		release_nodes();
		cleanup();
		return 1;
	}

	// Focus body via UIA SetFocus()
	hr = el_body->SetFocus();
	if (FAILED(hr)) {
		body_val->Release();
		fail("Body SetFocus failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	bool focused_ok = false;
	DWORD focus_deadline = GetTickCount() + 5000;
	while (GetTickCount() < focus_deadline) {
		BOOL has_focus = FALSE;
		if (SUCCEEDED(el_body->get_CurrentHasKeyboardFocus(&has_focus)) && has_focus) {
			focused_ok = true;
			break;
		}
		Sleep(25);
	}
	if (!focused_ok) {
		body_val->Release();
		fail("Body did not report HasKeyboardFocus=TRUE after SetFocus");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: focus transition verified via UIA SetFocus\n");

	// 4. Edit body text via ValuePattern.SetValue with UTF-16 surrogate pair (emoji)!
	const std::wstring target_text = L"Hello caf\u00E9 \xD83D\xDE00!";
	BSTR set_bstr = SysAllocStringLen(target_text.data(), (UINT)target_text.size());
	hr = body_val->SetValue(set_bstr);
	SysFreeString(set_bstr);
	if (FAILED(hr)) {
		body_val->Release();
		fail("ValuePattern.SetValue failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}

	bool edit_ok = false;
	DWORD edit_deadline = GetTickCount() + 5000;
	while (GetTickCount() < edit_deadline) {
		BSTR cur = nullptr;
		if (SUCCEEDED(body_val->get_CurrentValue(&cur)) && cur) {
			std::wstring cur_s = bstr_to_wstr(cur);
			SysFreeString(cur);
			if (cur_s == target_text) {
				edit_ok = true;
				break;
			}
		}
		Sleep(25);
	}
	body_val->Release();
	if (!edit_ok) {
		fail("Body text did not update to UTF-16 multibyte + emoji value");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: ValuePattern.SetValue multibyte/surrogate edit verified\n");

	// 5. TextPattern: verify UTF-16 selection & caret mapping across surrogate pair.
	IUIAutomationTextPattern* body_text = nullptr;
	hr = el_body->GetCurrentPatternAs(UIA_TextPatternId, IID_IUIAutomationTextPattern, (void**)&body_text);
	if (FAILED(hr) || !body_text) {
		fail("Body missing TextPattern", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	IUIAutomationTextRange* doc_range = nullptr;
	hr = body_text->get_DocumentRange(&doc_range);
	if (FAILED(hr) || !doc_range) {
		body_text->Release();
		fail("TextPattern.get_DocumentRange failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}

	// Build sub-range "café 😀" (UTF-16 offsets 6..13: c(6)a(7)f(8)é(9) (10)😀(11..12))
	IUIAutomationTextRange* sel_req = nullptr;
	hr = doc_range->Clone(&sel_req);
	if (FAILED(hr) || !sel_req) {
		doc_range->Release();
		body_text->Release();
		fail("TextRange.Clone failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	int moved = 0;
	// Move start forward 6 chars -> at 'c', collapse, then move end forward 6 chars -> after '😀'
	sel_req->Move(TextUnit_Character, 6, &moved);
	sel_req->MoveEndpointByUnit(TextPatternRangeEndpoint_End, TextUnit_Character, 6, &moved);

	BSTR req_bstr = nullptr;
	sel_req->GetText(-1, &req_bstr);
	std::wstring req_s = bstr_to_wstr(req_bstr);
	if (req_bstr) SysFreeString(req_bstr);
	const std::wstring expected_sel = L"caf\u00E9 \xD83D\xDE00";
	if (req_s != expected_sel) {
		std::fprintf(stderr, "FAIL: constructed TextRange text mismatch: %s\n", w2utf8(req_s).c_str());
		sel_req->Release();
		doc_range->Release();
		body_text->Release();
		release_nodes();
		cleanup();
		return 1;
	}

	hr = sel_req->Select();
	sel_req->Release();
	if (FAILED(hr)) {
		doc_range->Release();
		body_text->Release();
		fail("TextRange.Select failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}

	bool sel_ok = false;
	DWORD sel_deadline = GetTickCount() + 5000;
	while (GetTickCount() < sel_deadline) {
		IUIAutomationTextRangeArray* arr = nullptr;
		if (SUCCEEDED(body_text->GetSelection(&arr)) && arr) {
			int len = 0;
			arr->get_Length(&len);
			if (len == 1) {
				IUIAutomationTextRange* r = nullptr;
				if (SUCCEEDED(arr->GetElement(0, &r)) && r) {
					BSTR sb = nullptr;
					r->GetText(-1, &sb);
					std::wstring ss = bstr_to_wstr(sb);
					if (sb) SysFreeString(sb);
					int cmp_start = -1, cmp_end = -1;
					r->CompareEndpoints(TextPatternRangeEndpoint_Start, doc_range, TextPatternRangeEndpoint_Start, &cmp_start);
					r->CompareEndpoints(TextPatternRangeEndpoint_End, doc_range, TextPatternRangeEndpoint_Start, &cmp_end);
					r->Release();
					if (ss == expected_sel && cmp_start == 6 && cmp_end == 13) {
						sel_ok = true;
					}
				}
			}
			arr->Release();
			if (sel_ok) break;
		}
		Sleep(25);
	}
	doc_range->Release();
	body_text->Release();
	if (!sel_ok) {
		fail("TextPattern.GetSelection did not reflect expected UTF-16 range [6..13]");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: TextPattern UTF-16 selection & surrogate offsets [6..13] verified\n");

	// 6. Native Action: Invoke Submit button once and verify focus + established
	//    UTF-16 selection [6..13] on canvas.body are preserved across the action.
	IUIAutomationInvokePattern* submit_inv = nullptr;
	hr = el_submit->GetCurrentPatternAs(UIA_InvokePatternId, IID_IUIAutomationInvokePattern, (void**)&submit_inv);
	if (FAILED(hr) || !submit_inv) {
		fail("Submit button missing InvokePattern", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	hr = submit_inv->Invoke();
	submit_inv->Release();
	if (FAILED(hr)) {
		fail("Submit InvokePattern.Invoke failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	// Allow host loop to drain and rebuild after Invoke.
	Sleep(100);
	std::printf("OK: Submit button InvokePattern.Invoke succeeded\n");

	// 7. Verify focus and established UTF-16 selection [6..13] are preserved after Submit Invoke.
	{
		BOOL still_focused = FALSE;
		HRESULT hr_hf = el_body->get_CurrentHasKeyboardFocus(&still_focused);
		IUIAutomationElement* foc = nullptr;
		std::wstring foc_id;
		if (SUCCEEDED(uia->GetFocusedElement(&foc)) && foc) {
			foc_id = get_auto_id(foc);
			foc->Release();
		}
		if (FAILED(hr_hf) || !still_focused || foc_id != L"canvas.body") {
			std::fprintf(stderr, "DIAG focus after Submit: hr=0x%08lx still_focused=%d uia_focused_id='%s'\n",
				(unsigned long)hr_hf, (int)still_focused, w2utf8(foc_id).c_str());
			fail("Body lost keyboard focus after Submit Invoke action");
			release_nodes();
			cleanup();
			return 1;
		}
		IUIAutomationTextPattern* tp2 = nullptr;
		if (FAILED(el_body->GetCurrentPatternAs(UIA_TextPatternId, IID_IUIAutomationTextPattern, (void**)&tp2)) || !tp2) {
			fail("Body TextPattern unavailable after action");
			release_nodes();
			cleanup();
			return 1;
		}
		IUIAutomationTextRange* dr2 = nullptr;
		IUIAutomationTextRangeArray* arr2 = nullptr;
		bool preserved = false;
		if (SUCCEEDED(tp2->get_DocumentRange(&dr2)) && dr2 && SUCCEEDED(tp2->GetSelection(&arr2)) && arr2) {
			int len2 = 0;
			arr2->get_Length(&len2);
			if (len2 == 1) {
				IUIAutomationTextRange* r2 = nullptr;
				if (SUCCEEDED(arr2->GetElement(0, &r2)) && r2) {
					int s2 = -1, e2 = -1;
					r2->CompareEndpoints(TextPatternRangeEndpoint_Start, dr2, TextPatternRangeEndpoint_Start, &s2);
					r2->CompareEndpoints(TextPatternRangeEndpoint_End, dr2, TextPatternRangeEndpoint_Start, &e2);
					BSTR sb2 = nullptr;
					r2->GetText(-1, &sb2);
					std::wstring ss2 = bstr_to_wstr(sb2);
					if (sb2) SysFreeString(sb2);
					r2->Release();
					if (ss2 == expected_sel && s2 == 6 && e2 == 13) {
						preserved = true;
					}
				}
			}
		}
		if (arr2) arr2->Release();
		if (dr2) dr2->Release();
		tp2->Release();
		if (!preserved) {
			fail("Established UTF-16 selection [6..13] was not preserved after Submit Invoke action");
			release_nodes();
			cleanup();
			return 1;
		}
		std::printf("OK: focus and established UTF-16 selection [6..13] preserved after Submit Invoke\n");
	}

	// 8. Toggle Bold button once via TogglePattern.Toggle (Off -> On).
	IUIAutomationTogglePattern* bold_toggle = nullptr;
	hr = el_bold->GetCurrentPatternAs(UIA_TogglePatternId, IID_IUIAutomationTogglePattern, (void**)&bold_toggle);
	if (FAILED(hr) || !bold_toggle) {
		fail("Bold button missing TogglePattern", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	ToggleState bold_before = ToggleState_On;
	bold_toggle->get_CurrentToggleState(&bold_before);
	if (bold_before != ToggleState_Off) {
		bold_toggle->Release();
		fail("Bold initial ToggleState != Off");
		release_nodes();
		cleanup();
		return 1;
	}
	hr = bold_toggle->Toggle();
	if (FAILED(hr)) {
		bold_toggle->Release();
		fail("Bold TogglePattern.Toggle failed", hr);
		release_nodes();
		cleanup();
		return 1;
	}
	bool toggle_ok = false;
	DWORD tog_deadline = GetTickCount() + 5000;
	while (GetTickCount() < tog_deadline) {
		ToggleState st = ToggleState_Off;
		if (SUCCEEDED(bold_toggle->get_CurrentToggleState(&st)) && st == ToggleState_On) {
			toggle_ok = true;
			break;
		}
		Sleep(25);
	}
	bold_toggle->Release();
	if (!toggle_ok) {
		fail("Bold ToggleState did not transition to On");
		release_nodes();
		cleanup();
		return 1;
	}
	std::printf("OK: Bold TogglePattern.Toggle transitioned Off -> On\n");

	// 8b. Verify focused body + preserved UTF-16 selection [6..13] AFTER Bold Toggle
	//     (with ProviderOptions_ProviderOwnsSetFocus on virtual child nodes).
	{
		BOOL post_focused = FALSE;
		HRESULT hr_pf = el_body->get_CurrentHasKeyboardFocus(&post_focused);
		IUIAutomationElement* pfoc = nullptr;
		std::wstring pfoc_id;
		if (SUCCEEDED(uia->GetFocusedElement(&pfoc)) && pfoc) {
			pfoc_id = get_auto_id(pfoc);
			pfoc->Release();
		}
		IUIAutomationTextPattern* tp3 = nullptr;
		int s3 = -1, e3 = -1;
		std::wstring ss3;
		if (SUCCEEDED(el_body->GetCurrentPatternAs(UIA_TextPatternId, IID_IUIAutomationTextPattern, (void**)&tp3)) && tp3) {
			IUIAutomationTextRange* dr3 = nullptr;
			IUIAutomationTextRangeArray* arr3 = nullptr;
			if (SUCCEEDED(tp3->get_DocumentRange(&dr3)) && dr3 && SUCCEEDED(tp3->GetSelection(&arr3)) && arr3) {
				int len3 = 0;
				arr3->get_Length(&len3);
				if (len3 == 1) {
					IUIAutomationTextRange* r3 = nullptr;
					if (SUCCEEDED(arr3->GetElement(0, &r3)) && r3) {
						r3->CompareEndpoints(TextPatternRangeEndpoint_Start, dr3, TextPatternRangeEndpoint_Start, &s3);
						r3->CompareEndpoints(TextPatternRangeEndpoint_End, dr3, TextPatternRangeEndpoint_Start, &e3);
						BSTR sb3 = nullptr;
						r3->GetText(-1, &sb3);
						ss3 = bstr_to_wstr(sb3);
						if (sb3) SysFreeString(sb3);
						r3->Release();
					}
				}
			}
			if (arr3) arr3->Release();
			if (dr3) dr3->Release();
			tp3->Release();
		}
		std::printf("TRACE post-Bold toggle: body_focused=%d uia_focused='%s' sel=[%d..%d] text='%s'\n",
			(int)post_focused, w2utf8(pfoc_id).c_str(), s3, e3, w2utf8(ss3).c_str());
		if (FAILED(hr_pf) || !post_focused || pfoc_id != L"canvas.body" || ss3 != expected_sel || s3 != 6 || e3 != 13) {
			fail("Body focus or established UTF-16 selection [6..13] changed after Bold Toggle");
			release_nodes();
			cleanup();
			return 1;
		}
		std::printf("OK: focus and established UTF-16 selection [6..13] preserved after Bold Toggle\n");
	}

	// 8. Optionally hold stale UIA element across host teardown and verify unavailable behavior.
	if (verify_stale_on_stdin) {
		std::printf("READY_FOR_TEARDOWN\n");
		std::fflush(stdout);
		char line[64] = {};
		if (!std::fgets(line, sizeof(line), stdin)) {
			fail("EOF while waiting for host teardown confirmation");
			release_nodes();
			cleanup();
			return 1;
		}
		VARIANT stale_v;
		VariantInit(&stale_v);
		HRESULT hr_prop = el_body->GetCurrentPropertyValue(UIA_NamePropertyId, &stale_v);
		VariantClear(&stale_v);
		HRESULT hr_focus = el_body->SetFocus();
		if (SUCCEEDED(hr_prop) || SUCCEEDED(hr_focus)) {
			std::fprintf(stderr, "FAIL: stale UIA element unexpectedly succeeded after host teardown (prop=0x%08lx, focus=0x%08lx)\n",
				(unsigned long)hr_prop, (unsigned long)hr_focus);
			release_nodes();
			cleanup();
			return 1;
		}
		std::printf("OK: stale UIA element cleanly unavailable after host teardown (prop=0x%08lx, focus=0x%08lx)\n",
			(unsigned long)hr_prop, (unsigned long)hr_focus);
	}

	exit_code = 0;
	release_nodes();
	cleanup();
	return exit_code;
}
