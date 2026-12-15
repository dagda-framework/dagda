// macos_menubar_client: reads and drives an app's macOS system menu bar from
// a separate process, through the AXUIElement API that VoiceOver uses (#352).
//
//   macos_menubar_client trusted
//   macos_menubar_client locked                     whether the screen is locked
//   macos_menubar_client menubar <pid>              the AXMenuBar as JSON,
//                                                   without the Apple menu
//   macos_menubar_client press   <pid> <Menu/Item>  AXPress on a menu item
//   macos_menubar_client frontmost <pid>            asks for the app to be in front,
//                                                   then reports which app is
//   macos_menubar_client key     <pid> <keycode>    Command+key, posted to the app
//   macos_menubar_client search  <pid> <text> [--choose]
//                                                   opens Help, types text into
//                                                   its search field, prints the
//                                                   results; --choose picks the
//                                                   first menu-item result
//
// A path names menu bar item and item titles separated by '/', for example
// "File/Stamp" or "Slide/Layout/Title Slide".
//
// Exit status: 0 on success, 2 usage, 3 not trusted for accessibility, 4 an
// element is missing, 5 an AX call fails.
// Build: clang -framework ApplicationServices -framework CoreFoundation

#include <ApplicationServices/ApplicationServices.h>
#include <stdbool.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void json_string(const char *s) {
	putchar('"');
	for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
		if (*p == '"' || *p == '\\') printf("\\%c", *p);
		else if (*p < 0x20) printf("\\u%04x", *p);
		else putchar(*p);
	}
	putchar('"');
}

static int cfstr(CFTypeRef v, char *buf, size_t n) {
	buf[0] = 0;
	if (!v || CFGetTypeID(v) != CFStringGetTypeID()) return 0;
	return CFStringGetCString((CFStringRef)v, buf, (CFIndex)n, kCFStringEncodingUTF8);
}

static CFTypeRef attr(AXUIElementRef el, CFStringRef name) {
	CFTypeRef v = NULL;
	if (AXUIElementCopyAttributeValue(el, name, &v) != kAXErrorSuccess) return NULL;
	return v;
}

static int string_attr(AXUIElementRef el, CFStringRef name, char *buf, size_t n) {
	CFTypeRef v = attr(el, name);
	int ok = cfstr(v, buf, n);
	if (v) CFRelease(v);
	return ok;
}

static long number_attr(AXUIElementRef el, CFStringRef name, long fallback) {
	CFTypeRef v = attr(el, name);
	long out = fallback;
	if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberLongType, &out);
	if (v) CFRelease(v);
	return out;
}

static int bool_attr(AXUIElementRef el, CFStringRef name) {
	CFTypeRef v = attr(el, name);
	int out = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)v);
	if (v) CFRelease(v);
	return out;
}

static CFArrayRef children(AXUIElementRef el) {
	CFTypeRef v = attr(el, kAXChildrenAttribute);
	if (v && CFGetTypeID(v) != CFArrayGetTypeID()) { CFRelease(v); return NULL; }
	return (CFArrayRef)v;
}

// Prints an AXMenuBarItem or AXMenuItem and, through its AXMenu child, its items.
static void print_item(AXUIElementRef el, int depth) {
	char title[512], role[128], key[32], mark[32];
	string_attr(el, kAXTitleAttribute, title, sizeof title);
	string_attr(el, kAXRoleAttribute, role, sizeof role);
	printf("{\"role\":");
	json_string(role);
	printf(",\"title\":");
	json_string(title);
	printf(",\"enabled\":%s", bool_attr(el, kAXEnabledAttribute) ? "true" : "false");
	if (string_attr(el, kAXMenuItemCmdCharAttribute, key, sizeof key)) {
		printf(",\"key\":");
		json_string(key);
		printf(",\"mods\":%ld", number_attr(el, kAXMenuItemCmdModifiersAttribute, -1));
	}
	if (string_attr(el, kAXMenuItemMarkCharAttribute, mark, sizeof mark) && mark[0]) {
		printf(",\"mark\":");
		json_string(mark);
	}
	CFArrayRef kids = depth < 10 ? children(el) : NULL;
	if (kids) {
		for (CFIndex i = 0; i < CFArrayGetCount(kids); i++) {
			AXUIElementRef menu = (AXUIElementRef)CFArrayGetValueAtIndex(kids, i);
			char mrole[64];
			string_attr(menu, kAXRoleAttribute, mrole, sizeof mrole);
			if (strcmp(mrole, "AXMenu")) continue;
			CFArrayRef items = children(menu);
			printf(",\"items\":[");
			for (CFIndex k = 0; items && k < CFArrayGetCount(items); k++) {
				if (k) putchar(',');
				print_item((AXUIElementRef)CFArrayGetValueAtIndex(items, k), depth + 1);
			}
			putchar(']');
			if (items) CFRelease(items);
			break;
		}
		CFRelease(kids);
	}
	putchar('}');
}

static AXUIElementRef menu_bar(pid_t pid) {
	AXUIElementRef app = AXUIElementCreateApplication(pid);
	AXUIElementRef bar = (AXUIElementRef)attr(app, kAXMenuBarAttribute);
	CFRelease(app);
	return bar;
}

// Finds the child of el (looking through an AXMenu child) titled name.
static AXUIElementRef find_child(AXUIElementRef el, const char *name) {
	CFArrayRef kids = children(el);
	AXUIElementRef found = NULL;
	for (CFIndex i = 0; kids && !found && i < CFArrayGetCount(kids); i++) {
		AXUIElementRef c = (AXUIElementRef)CFArrayGetValueAtIndex(kids, i);
		char role[64], title[512];
		string_attr(c, kAXRoleAttribute, role, sizeof role);
		if (!strcmp(role, "AXMenu")) {
			found = find_child(c, name);
			continue;
		}
		if (string_attr(c, kAXTitleAttribute, title, sizeof title) && !strcmp(title, name)) {
			found = (AXUIElementRef)CFRetain(c);
		}
	}
	if (kids) CFRelease(kids);
	return found;
}

static AXUIElementRef find_path(pid_t pid, const char *path) {
	AXUIElementRef cur = menu_bar(pid);
	char buf[1024];
	snprintf(buf, sizeof buf, "%s", path);
	for (char *part = strtok(buf, "/"); cur && part; part = strtok(NULL, "/")) {
		AXUIElementRef next = find_child(cur, part);
		CFRelease(cur);
		cur = next;
	}
	return cur;
}

// Finds the first element with role want below el, depth first.
static AXUIElementRef find_role(AXUIElementRef el, const char *want, int depth) {
	char role[64];
	string_attr(el, kAXRoleAttribute, role, sizeof role);
	if (!strcmp(role, want)) return (AXUIElementRef)CFRetain(el);
	if (depth > 6) return NULL;
	CFArrayRef kids = children(el);
	AXUIElementRef found = NULL;
	for (CFIndex i = 0; kids && !found && i < CFArrayGetCount(kids); i++) {
		found = find_role((AXUIElementRef)CFArrayGetValueAtIndex(kids, i), want, depth + 1);
	}
	if (kids) CFRelease(kids);
	return found;
}

// Prints the AXValue of every static text below el: the search results.
static void print_values(AXUIElementRef el, int depth, int *first) {
	char role[64], value[512];
	string_attr(el, kAXRoleAttribute, role, sizeof role);
	if (!strcmp(role, "AXStaticText") && string_attr(el, kAXValueAttribute, value, sizeof value) && value[0]) {
		if (!*first) putchar(',');
		*first = 0;
		json_string(value);
	}
	if (depth > 6) return;
	CFArrayRef kids = children(el);
	for (CFIndex i = 0; kids && i < CFArrayGetCount(kids); i++) {
		print_values((AXUIElementRef)CFArrayGetValueAtIndex(kids, i), depth + 1, first);
	}
	if (kids) CFRelease(kids);
}

int main(int argc, char **argv) {
	if (argc < 2) { fputs("usage: see source header\n", stderr); return 2; }
	if (!strcmp(argv[1], "locked")) {
		// Menus open on screen only while the session is unlocked.
		CFDictionaryRef session = CGSessionCopyCurrentDictionary();
		int locked = 0;
		if (session) {
			CFTypeRef v = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
			if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) locked = CFBooleanGetValue((CFBooleanRef)v);
			else if (v && CFGetTypeID(v) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &locked);
			CFRelease(session);
		}
		printf("{\"locked\":%s}\n", locked ? "true" : "false");
		return 0;
	}
	if (!strcmp(argv[1], "trusted")) {
		printf("{\"trusted\":%s}\n", AXIsProcessTrusted() ? "true" : "false");
		return 0;
	}
	if (argc < 3) return 2;
	if (!AXIsProcessTrusted()) { puts("{\"error\":\"not_trusted\"}"); return 3; }
	pid_t pid = (pid_t)atoi(argv[2]);
	if (!strcmp(argv[1], "menubar")) {
		AXUIElementRef bar = menu_bar(pid);
		if (!bar) { puts("{\"error\":\"no_menu_bar\"}"); return 4; }
		CFArrayRef items = children(bar);
		printf("{\"menus\":[");
		// The first item is the system's Apple menu (with the person's
		// recent items): left out.
		for (CFIndex i = 1; items && i < CFArrayGetCount(items); i++) {
			if (i > 1) putchar(',');
			print_item((AXUIElementRef)CFArrayGetValueAtIndex(items, i), 0);
		}
		puts("]}");
		if (items) CFRelease(items);
		CFRelease(bar);
		return 0;
	}
	if (!strcmp(argv[1], "press") && argc >= 4) {
		AXUIElementRef el = find_path(pid, argv[3]);
		if (!el) { puts("{\"error\":\"missing\"}"); return 4; }
		AXError err = AXUIElementPerformAction(el, kAXPressAction);
		CFRelease(el);
		printf("{\"pressed\":%s,\"ax_error\":%d}\n", err == kAXErrorSuccess ? "true" : "false", (int)err);
		return err == kAXErrorSuccess ? 0 : 5;
	}
	if (!strcmp(argv[1], "frontmost")) {
		// Asks for the app to be frontmost, then reports which application
		// has keyboard focus: macOS may keep another app in front.
		AXUIElementRef app = AXUIElementCreateApplication(pid);
		AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
		CFRelease(app);
		usleep(500000);
		// Ask the app itself. On macOS 26 the system-wide focused-application
		// query can fail with kAXErrorCannotComplete even in an unlocked
		// session, so it only names the other app when this one is not in
		// front.
		AXUIElementRef self_app = AXUIElementCreateApplication(pid);
		CFTypeRef is_front = attr(self_app, kAXFrontmostAttribute);
		CFRelease(self_app);
		bool in_front = is_front && CFGetTypeID(is_front) == CFBooleanGetTypeID() && CFBooleanGetValue((CFBooleanRef)is_front);
		if (is_front) CFRelease(is_front);
		pid_t front = in_front ? pid : 0;
		char name[256] = "";
		if (!in_front) {
			AXUIElementRef sys = AXUIElementCreateSystemWide();
			AXUIElementRef focused = (AXUIElementRef)attr(sys, kAXFocusedApplicationAttribute);
			CFRelease(sys);
			if (focused) {
				AXUIElementGetPid(focused, &front);
				string_attr(focused, kAXTitleAttribute, name, sizeof name);
				CFRelease(focused);
			}
		}
		printf("{\"frontmost\":%s,\"pid\":%d,\"name\":", in_front ? "true" : "false", (int)front);
		json_string(name);
		puts("}");
		return 0;
	}
	if (!strcmp(argv[1], "key") && argc >= 4) {
		// Command+<virtual key code> to the app, as a keyboard sends it: the
		// Command key first as its own flags-changed event (SDL tracks
		// modifiers from those), then the key, then Command up.
		AXUIElementRef app = AXUIElementCreateApplication(pid);
		AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
		CFRelease(app);
		usleep(300000);
		CGKeyCode code = (CGKeyCode)atoi(argv[3]);
		struct { CGKeyCode key; int down; CGEventFlags flags; int flags_changed; } steps[] = {
			{55, 1, kCGEventFlagMaskCommand, 1}, // kVK_Command
			{code, 1, kCGEventFlagMaskCommand, 0},
			{code, 0, kCGEventFlagMaskCommand, 0},
			{55, 0, 0, 1},
		};
		for (int i = 0; i < 4; i++) {
			CGEventRef ev = CGEventCreateKeyboardEvent(NULL, steps[i].key, steps[i].down);
			if (steps[i].flags_changed) CGEventSetType(ev, kCGEventFlagsChanged);
			CGEventSetFlags(ev, steps[i].flags);
			CGEventPostToPid(pid, ev);
			CFRelease(ev);
			usleep(40000);
		}
		puts("{\"posted\":true}");
		return 0;
	}
	if (!strcmp(argv[1], "search") && argc >= 4) {
		int choose = argc >= 5 && !strcmp(argv[4], "--choose");
		// The menu opens only for the active application.
		AXUIElementRef app = AXUIElementCreateApplication(pid);
		AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
		CFRelease(app);
		usleep(300000);
		AXUIElementRef help = find_path(pid, "Help");
		if (!help) { puts("{\"error\":\"no_help_menu\"}"); return 4; }
		AXUIElementPerformAction(help, kAXPressAction); // opens the menu
		AXUIElementRef field = NULL;
		for (int i = 0; i < 40 && !field; i++) {
			usleep(100000);
			field = find_role(help, "AXTextField", 0);
		}
		if (!field) {
			AXUIElementPerformAction(help, kAXCancelAction);
			CFRelease(help);
			puts("{\"error\":\"no_search_field\"}");
			return 4;
		}
		// Setting AXValue does not start a search: type the text, as a
		// person does, into the open menu's focused search field.
		usleep(800000); // the menu finishes opening
		AXUIElementSetAttributeValue(field, kAXFocusedAttribute, kCFBooleanTrue);
		AXUIElementSetAttributeValue(field, kAXValueAttribute, CFSTR(""));
		usleep(300000);
		for (const char *p = argv[3]; *p; p++) {
			UniChar ch = (UniChar)(unsigned char)*p;
			for (int down = 1; down >= 0; down--) {
				CGEventRef ev = CGEventCreateKeyboardEvent(NULL, 0, down);
				CGEventKeyboardSetUnicodeString(ev, 1, &ch);
				CGEventPostToPid(pid, ev);
				CFRelease(ev);
			}
			usleep(60000);
		}
		// The search runs asynchronously: wait for its first row.
		AXUIElementRef table = NULL;
		for (int i = 0; i < 50; i++) {
			usleep(100000);
			if (table) CFRelease(table);
			table = find_role(help, "AXTable", 0);
			AXUIElementRef row = table ? find_role(table, "AXRow", 0) : NULL;
			if (row) {
				CFRelease(row);
				usleep(500000);
				break;
			}
		}
		printf("{\"results\":[");
		int first = 1;
		if (table) print_values(table, 0, &first);
		putchar(']');
		CFRelease(field);
		if (table) CFRelease(table);
		if (choose) {
			// Down to the first menu-item result, then Return: AppKit runs
			// that item's action, as for a person choosing it.
			CGKeyCode keys[] = {125, 36};
			for (int k = 0; k < 2; k++) {
				for (int down = 1; down >= 0; down--) {
					CGEventRef ev = CGEventCreateKeyboardEvent(NULL, keys[k], down);
					CGEventPostToPid(pid, ev);
					CFRelease(ev);
				}
				usleep(400000);
			}
			printf(",\"chosen\":true");
		} else {
			AXUIElementRef menu = find_role(help, "AXMenu", 0);
			if (menu) { AXUIElementPerformAction(menu, kAXCancelAction); CFRelease(menu); }
		}
		puts("}");
		CFRelease(help);
		return 0;
	}
	return 2;
}
