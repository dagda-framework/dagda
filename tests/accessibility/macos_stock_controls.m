// Stock AppKit controls: the platform baseline for macos_ax_acceptance.py.
//
// A window with AppKit's own read-only label, an editable single-line text
// field and a push button. The acceptance sends them the same AX writes it
// sends the Dagda fixture, to tell what AppKit itself reports for a write a
// control does not accept (a platform no-op or an AX error).
//
// Underlying state, independent of accessibility, goes to stdout as
// "STATE {json}" at start and whenever it changes (polled every 50 ms):
// each control's stringValue, the first responder's identifier and the
// field editor's selected range. "READY" follows the first STATE line.
//
//   clang -fobjc-arc -framework AppKit macos_stock_controls.m -o stock

#import <AppKit/AppKit.h>
#include <signal.h>

static NSTextField *label, *field;
static NSButton *button;
static NSWindow *window;
static NSString *last;

static NSString *identifier_of(id responder) {
	if (responder == nil) return @"";
	if ([responder isKindOfClass:[NSTextView class]] && [(NSTextView *)responder isFieldEditor]) {
		id delegate = [(NSTextView *)responder delegate];
		if ([delegate respondsToSelector:@selector(accessibilityIdentifier)]) return [delegate accessibilityIdentifier] ?: @"";
	}
	if ([responder respondsToSelector:@selector(accessibilityIdentifier)]) return [responder accessibilityIdentifier] ?: @"";
	return @"";
}

static void report(void) {
	id fr = [window firstResponder];
	NSRange sel = {0, 0};
	if ([fr isKindOfClass:[NSTextView class]]) sel = [(NSTextView *)fr selectedRange];
	NSDictionary *state = @{
		@"label": label.stringValue,
		@"field": field.stringValue,
		@"button": button.title,
		@"first_responder": identifier_of(fr),
		@"selection": @[@(sel.location), @(sel.length)],
	};
	NSData *json = [NSJSONSerialization dataWithJSONObject:state options:NSJSONWritingSortedKeys error:nil];
	NSString *line = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
	if (![line isEqualToString:last]) {
		last = line;
		printf("STATE %s\n", line.UTF8String);
		fflush(stdout);
	}
}

int main(void) {
	@autoreleasepool {
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
		window = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 360, 180)
		                                     styleMask:NSWindowStyleMaskTitled
		                                       backing:NSBackingStoreBuffered
		                                         defer:NO];
		window.title = @"Stock Controls";

		label = [NSTextField labelWithString:@"Stock label"];
		label.frame = NSMakeRect(20, 130, 300, 24);
		label.accessibilityIdentifier = @"stock.label";

		field = [NSTextField textFieldWithString:@"Stock field"];
		field.frame = NSMakeRect(20, 90, 300, 24);
		field.accessibilityIdentifier = @"stock.field";

		button = [NSButton buttonWithTitle:@"Stock button" target:nil action:nil];
		button.frame = NSMakeRect(20, 40, 140, 32);
		button.accessibilityIdentifier = @"stock.button";

		[window.contentView addSubview:label];
		[window.contentView addSubview:field];
		[window.contentView addSubview:button];
		[window makeKeyAndOrderFront:nil];
		[window makeFirstResponder:button];
		[NSApp activateIgnoringOtherApps:YES];

		[NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) { (void)t; report(); }];
		dispatch_async(dispatch_get_main_queue(), ^{
			report();
			printf("READY\n");
			fflush(stdout);
		});
		signal(SIGTERM, SIG_DFL);
		[NSApp run];
	}
	return 0;
}
