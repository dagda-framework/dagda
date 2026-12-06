// macos_ax_client: a native macOS accessibility client for Dagda acceptance.
//
// It uses the same AXUIElement API as VoiceOver and Accessibility Inspector,
// from a separate process, and prints one JSON document per command.
//
//   macos_ax_client trusted
//   macos_ax_client tree     <pid>
//   macos_ax_client focused  <pid>
//   macos_ax_client get      <pid> <identifier>
//   macos_ax_client press    <pid> <identifier>
//   macos_ax_client focus    <pid> <identifier>
//   macos_ax_client set-value <pid> <identifier> <utf8 text>
//   macos_ax_client set-range <pid> <identifier> <location> <length>
//   macos_ax_client hit      <pid> <identifier>      (hit-tests the centre of the element's frame)
//   macos_ax_client range-for-index <pid> <identifier> <index>   (AXRangeForIndex)
//   macos_ax_client observe  <pid> <seconds> <identifier>...
//
// An <identifier> of the form title:<text> matches AXTitle (menu bar and menu items).
//
// Exit status: 0 on success, 2 on usage errors, 3 when the process is not
// trusted for accessibility, 4 when an element is missing, 5 when an AX call
// fails. Build: clang -framework ApplicationServices -framework CoreFoundation

#include <ApplicationServices/ApplicationServices.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void json_string(const char *s) {
	putchar('"');
	for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
		switch (*p) {
		case '"': fputs("\\\"", stdout); break;
		case '\\': fputs("\\\\", stdout); break;
		case '\n': fputs("\\n", stdout); break;
		case '\r': fputs("\\r", stdout); break;
		case '\t': fputs("\\t", stdout); break;
		default:
			if (*p < 0x20) printf("\\u%04x", *p);
			else putchar(*p);
		}
	}
	putchar('"');
}

static void json_cfstring(CFStringRef s) {
	CFIndex n = CFStringGetMaximumSizeForEncoding(CFStringGetLength(s), kCFStringEncodingUTF8) + 1;
	char *buf = malloc((size_t)n);
	if (buf && CFStringGetCString(s, buf, n, kCFStringEncodingUTF8)) json_string(buf);
	else fputs("null", stdout);
	free(buf);
}

static void json_value(CFTypeRef v, int depth);

static void json_axvalue(AXValueRef v) {
	switch (AXValueGetType(v)) {
	case kAXValueCGRectType: {
		CGRect r; AXValueGetValue(v, kAXValueCGRectType, &r);
		printf("{\"x\":%.2f,\"y\":%.2f,\"w\":%.2f,\"h\":%.2f}", r.origin.x, r.origin.y, r.size.width, r.size.height);
		break;
	}
	case kAXValueCGPointType: {
		CGPoint p; AXValueGetValue(v, kAXValueCGPointType, &p);
		printf("{\"x\":%.2f,\"y\":%.2f}", p.x, p.y);
		break;
	}
	case kAXValueCGSizeType: {
		CGSize s; AXValueGetValue(v, kAXValueCGSizeType, &s);
		printf("{\"w\":%.2f,\"h\":%.2f}", s.width, s.height);
		break;
	}
	case kAXValueCFRangeType: {
		CFRange r; AXValueGetValue(v, kAXValueCFRangeType, &r);
		printf("{\"location\":%ld,\"length\":%ld}", (long)r.location, (long)r.length);
		break;
	}
	default: fputs("\"<axvalue>\"", stdout);
	}
}

static void json_value(CFTypeRef v, int depth) {
	if (!v) { fputs("null", stdout); return; }
	CFTypeID t = CFGetTypeID(v);
	if (t == CFStringGetTypeID()) json_cfstring((CFStringRef)v);
	else if (t == CFBooleanGetTypeID()) fputs(CFBooleanGetValue((CFBooleanRef)v) ? "true" : "false", stdout);
	else if (t == CFNumberGetTypeID()) {
		double d = 0; CFNumberGetValue((CFNumberRef)v, kCFNumberDoubleType, &d);
		if (d == (long long)d) printf("%lld", (long long)d); else printf("%g", d);
	} else if (t == AXValueGetTypeID()) json_axvalue((AXValueRef)v);
	else if (t == CFAttributedStringGetTypeID()) json_cfstring(CFAttributedStringGetString((CFAttributedStringRef)v));
	else if (t == CFArrayGetTypeID() && depth < 4) {
		putchar('[');
		CFIndex n = CFArrayGetCount((CFArrayRef)v);
		for (CFIndex i = 0; i < n; i++) { if (i) putchar(','); json_value(CFArrayGetValueAtIndex((CFArrayRef)v, i), depth + 1); }
		putchar(']');
	} else if (t == CFDictionaryGetTypeID() && depth < 4) {
		CFIndex n = CFDictionaryGetCount((CFDictionaryRef)v);
		const void **keys = calloc((size_t)n + 1, sizeof(void *));
		const void **vals = calloc((size_t)n + 1, sizeof(void *));
		CFDictionaryGetKeysAndValues((CFDictionaryRef)v, keys, vals);
		putchar('{');
		int first = 1;
		for (CFIndex i = 0; i < n; i++) {
			if (CFGetTypeID(keys[i]) != CFStringGetTypeID()) continue;
			if (!first) putchar(',');
			first = 0;
			json_cfstring((CFStringRef)keys[i]); putchar(':'); json_value(vals[i], depth + 1);
		}
		putchar('}');
		free(keys); free(vals);
	} else if (t == AXUIElementGetTypeID()) fputs("\"<element>\"", stdout);
	else fputs("\"<cf>\"", stdout);
}

static CFTypeRef copy_attr(AXUIElementRef el, CFStringRef attr) {
	CFTypeRef v = NULL;
	if (AXUIElementCopyAttributeValue(el, attr, &v) != kAXErrorSuccess) return NULL;
	return v;
}

static int string_attr_equals(AXUIElementRef el, CFStringRef attr, const char *want) {
	CFTypeRef v = copy_attr(el, attr);
	int eq = 0;
	if (v && CFGetTypeID(v) == CFStringGetTypeID()) {
		CFStringRef w = CFStringCreateWithCString(NULL, want, kCFStringEncodingUTF8);
		eq = CFStringCompare((CFStringRef)v, w, 0) == kCFCompareEqualTo;
		CFRelease(w);
	}
	if (v) CFRelease(v);
	return eq;
}

static const char *ATTRS[] = {
	"AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXValue",
	"AXIdentifier", "AXFocused", "AXEnabled", "AXFrame", "AXNumberOfCharacters",
	"AXSelectedTextRange", "AXSelectedText", "AXInsertionPointLineNumber", "AXMenuItemMarkChar",
};

static void print_actions(AXUIElementRef el) {
	CFArrayRef names = NULL;
	fputs("\"actions\":", stdout);
	if (AXUIElementCopyActionNames(el, &names) == kAXErrorSuccess && names) {
		json_value(names, 0);
		CFRelease(names);
	} else fputs("[]", stdout);
}

static void print_settable(AXUIElementRef el) {
	static const char *SETTABLE[] = {"AXValue", "AXFocused", "AXSelectedTextRange", "AXSelectedText"};
	fputs("\"settable\":[", stdout);
	int first = 1;
	for (size_t i = 0; i < sizeof SETTABLE / sizeof *SETTABLE; i++) {
		CFStringRef a = CFStringCreateWithCString(NULL, SETTABLE[i], kCFStringEncodingUTF8);
		Boolean s = false;
		if (AXUIElementIsAttributeSettable(el, a, &s) == kAXErrorSuccess && s) {
			if (!first) putchar(',');
			first = 0;
			json_string(SETTABLE[i]);
		}
		CFRelease(a);
	}
	putchar(']');
}

static void print_element(AXUIElementRef el, int depth, int max_depth) {
	putchar('{');
	int first = 1;
	for (size_t i = 0; i < sizeof ATTRS / sizeof *ATTRS; i++) {
		CFStringRef a = CFStringCreateWithCString(NULL, ATTRS[i], kCFStringEncodingUTF8);
		CFTypeRef v = copy_attr(el, a);
		CFRelease(a);
		if (!v) continue;
		if (!first) putchar(',');
		first = 0;
		json_string(ATTRS[i]); putchar(':'); json_value(v, 0);
		CFRelease(v);
	}
	if (!first) putchar(',');
	print_actions(el);
	putchar(',');
	print_settable(el);
	if (depth < max_depth) {
		CFTypeRef kids = copy_attr(el, kAXChildrenAttribute);
		fputs(",\"children\":[", stdout);
		if (kids && CFGetTypeID(kids) == CFArrayGetTypeID()) {
			CFIndex n = CFArrayGetCount(kids);
			for (CFIndex i = 0; i < n; i++) {
				if (i) putchar(',');
				print_element((AXUIElementRef)CFArrayGetValueAtIndex(kids, i), depth + 1, max_depth);
			}
		}
		putchar(']');
		if (kids) CFRelease(kids);
	}
	putchar('}');
}

// find_by_identifier walks the tree depth-first; returns a retained element.
// "title:<text>" matches AXTitle instead of AXIdentifier.
static AXUIElementRef find_by_identifier(AXUIElementRef el, const char *ident, int depth) {
	int by_title = strncmp(ident, "title:", 6) == 0;
	if (by_title ? string_attr_equals(el, kAXTitleAttribute, ident + 6) : string_attr_equals(el, kAXIdentifierAttribute, ident)) { CFRetain(el); return el; }
	if (depth > 8) return NULL;
	CFTypeRef kids = copy_attr(el, kAXChildrenAttribute);
	AXUIElementRef found = NULL;
	if (kids && CFGetTypeID(kids) == CFArrayGetTypeID()) {
		CFIndex n = CFArrayGetCount(kids);
		for (CFIndex i = 0; i < n && !found; i++)
			found = find_by_identifier((AXUIElementRef)CFArrayGetValueAtIndex(kids, i), ident, depth + 1);
	}
	if (kids) CFRelease(kids);
	return found;
}

static int fail(int code, const char *what, AXError err) {
	printf("{\"ok\":false,\"error\":"); json_string(what); printf(",\"ax_error\":%d}\n", (int)err);
	return code;
}

static AXUIElementRef app_for(const char *pid_s) {
	return AXUIElementCreateApplication((pid_t)atoi(pid_s));
}

static AXUIElementRef must_find(AXUIElementRef app, const char *ident) {
	AXUIElementRef el = find_by_identifier(app, ident, 0);
	if (!el) {
		printf("{\"ok\":false,\"error\":\"element not found\",\"identifier\":"); json_string(ident); puts("}");
	}
	return el;
}

static void observer_cb(AXObserverRef obs, AXUIElementRef el, CFStringRef note, CFDictionaryRef info, void *ctx) {
	(void)obs; (void)ctx;
	CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
	printf("{\"t\":%.3f,\"notification\":", t); json_cfstring(note);
	CFTypeRef ident = copy_attr(el, kAXIdentifierAttribute);
	fputs(",\"identifier\":", stdout); json_value(ident, 0);
	if (ident) CFRelease(ident);
	CFTypeRef role = copy_attr(el, kAXRoleAttribute);
	fputs(",\"role\":", stdout); json_value(role, 0);
	if (role) CFRelease(role);
	CFTypeRef value = copy_attr(el, kAXValueAttribute);
	fputs(",\"value\":", stdout); json_value(value, 0);
	if (value) CFRelease(value);
	CFTypeRef range = copy_attr(el, kAXSelectedTextRangeAttribute);
	fputs(",\"range\":", stdout); json_value(range, 0);
	if (range) CFRelease(range);
	fputs(",\"info\":", stdout); json_value(info, 0);
	puts("}");
	fflush(stdout);
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc < 2) { fputs("usage: see source header\n", stderr); return 2; }
	const char *cmd = argv[1];
	if (!strcmp(cmd, "trusted")) {
		printf("{\"ok\":true,\"trusted\":%s}\n", AXIsProcessTrusted() ? "true" : "false");
		return 0;
	}
	if (!AXIsProcessTrusted()) {
		puts("{\"ok\":false,\"error\":\"process is not trusted for accessibility (AXIsProcessTrusted() == false)\"}");
		return 3;
	}
	if (argc < 3) return 2;
	AXUIElementRef app = app_for(argv[2]);
	AXUIElementSetMessagingTimeout(app, 5.0f);

	if (!strcmp(cmd, "tree")) {
		printf("{\"ok\":true,\"tree\":");
		print_element(app, 0, 6);
		puts("}");
		return 0;
	}
	if (!strcmp(cmd, "focused")) {
		CFTypeRef el = copy_attr(app, kAXFocusedUIElementAttribute);
		if (!el) return fail(4, "no focused element", kAXErrorNoValue);
		printf("{\"ok\":true,\"focused\":");
		print_element((AXUIElementRef)el, 0, 0);
		puts("}");
		CFRelease(el);
		return 0;
	}
	if (!strcmp(cmd, "observe") && argc >= 5) {
		double seconds = atof(argv[3]);
		AXObserverRef obs = NULL;
		AXError err = AXObserverCreateWithInfoCallback((pid_t)atoi(argv[2]), observer_cb, &obs);
		if (err != kAXErrorSuccess) return fail(5, "AXObserverCreateWithInfoCallback", err);
		static const char *NOTES[] = {
			"AXValueChanged", "AXSelectedTextChanged", "AXFocusedUIElementChanged",
			"AXTitleChanged", "AXUIElementDestroyed", "AXCreated", "AXLayoutChanged",
		};
		// Register on the application (focus and creation) and on each named
		// element, and report where each registration landed: the element's
		// identifier and role as the server answers them, and the
		// AXObserverAddNotification result per notification.
		size_t note_count = sizeof NOTES / sizeof *NOTES;
		for (size_t i = 0; i < note_count; i++) {
			CFStringRef n = CFStringCreateWithCString(NULL, NOTES[i], kCFStringEncodingUTF8);
			AXObserverAddNotification(obs, app, n, NULL);
			CFRelease(n);
		}
		printf("{\"observing\":true,\"registered\":[");
		for (int a = 4; a < argc; a++) {
			AXUIElementRef el = find_by_identifier(app, argv[a], 0);
			printf("%s{\"requested\":", a > 4 ? "," : ""); json_string(argv[a]);
			if (!el) { fputs(",\"found\":false}", stdout); continue; }
			CFTypeRef ident = copy_attr(el, kAXIdentifierAttribute);
			fputs(",\"found\":true,\"identifier\":", stdout); json_value(ident, 0);
			if (ident) CFRelease(ident);
			CFTypeRef role = copy_attr(el, kAXRoleAttribute);
			fputs(",\"role\":", stdout); json_value(role, 0);
			if (role) CFRelease(role);
			fputs(",\"results\":{", stdout);
			for (size_t i = 0; i < note_count; i++) {
				CFStringRef n = CFStringCreateWithCString(NULL, NOTES[i], kCFStringEncodingUTF8);
				AXError e = AXObserverAddNotification(obs, el, n, NULL);
				CFRelease(n);
				printf("%s\"%s\":%d", i ? "," : "", NOTES[i], (int)e);
			}
			fputs("}}", stdout);
			CFRelease(el);
		}
		puts("]}");
		CFRunLoopAddSource(CFRunLoopGetCurrent(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
		fflush(stdout);
		CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
		puts("{\"done\":true}");
		return 0;
	}
	if (argc < 4) return 2;
	AXUIElementRef el = must_find(app, argv[3]);
	if (!el) return 4;
	AXError err = kAXErrorSuccess;
	if (!strcmp(cmd, "get")) {
		printf("{\"ok\":true,\"element\":");
		print_element(el, 0, 0);
		puts("}");
		return 0;
	} else if (!strcmp(cmd, "press")) {
		err = AXUIElementPerformAction(el, kAXPressAction);
	} else if (!strcmp(cmd, "focus")) {
		err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute, kCFBooleanTrue);
	} else if (!strcmp(cmd, "set-value") && argc >= 5) {
		CFStringRef s = CFStringCreateWithCString(NULL, argv[4], kCFStringEncodingUTF8);
		err = AXUIElementSetAttributeValue(el, kAXValueAttribute, s);
		CFRelease(s);
	} else if (!strcmp(cmd, "set-range") && argc >= 6) {
		CFRange r = CFRangeMake(atol(argv[4]), atol(argv[5]));
		AXValueRef v = AXValueCreate(kAXValueCFRangeType, &r);
		err = AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute, v);
		CFRelease(v);
	} else if (!strcmp(cmd, "range-for-index") && argc >= 5) {
		long index = atol(argv[4]);
		CFNumberRef n = CFNumberCreate(NULL, kCFNumberLongType, &index);
		CFTypeRef v = NULL;
		err = AXUIElementCopyParameterizedAttributeValue(el, kAXRangeForIndexParameterizedAttribute, n, &v);
		CFRelease(n);
		CFRange r = {0, 0};
		if (err != kAXErrorSuccess || !v) return fail(5, "AXRangeForIndex", err);
		if (CFGetTypeID(v) != AXValueGetTypeID() || !AXValueGetValue((AXValueRef)v, kAXValueCFRangeType, &r)) {
			CFRelease(v);
			return fail(5, "AXRangeForIndex is not a range", kAXErrorIllegalArgument);
		}
		CFRelease(v);
		printf("{\"ok\":true,\"index\":%ld,\"range\":{\"location\":%ld,\"length\":%ld}}\n", index, (long)r.location, (long)r.length);
		return 0;
	} else if (!strcmp(cmd, "hit")) {
		CFTypeRef frame = copy_attr(el, CFSTR("AXFrame"));
		CGRect r = CGRectZero;
		if (!frame || !AXValueGetValue((AXValueRef)frame, kAXValueCGRectType, &r)) return fail(5, "no AXFrame", kAXErrorNoValue);
		CFRelease(frame);
		AXUIElementRef hit = NULL;
		// AX screen coordinates have a top-left origin on the main display.
		err = AXUIElementCopyElementAtPosition(app, (float)(r.origin.x + r.size.width / 2), (float)(r.origin.y + r.size.height / 2), &hit);
		if (err != kAXErrorSuccess || !hit) return fail(5, "AXUIElementCopyElementAtPosition", err);
		printf("{\"ok\":true,\"hit\":");
		print_element(hit, 0, 0);
		puts("}");
		CFRelease(hit);
		return 0;
	} else {
		return 2;
	}
	if (err != kAXErrorSuccess) return fail(5, cmd, err);
	puts("{\"ok\":true}");
	return 0;
}
