// Stock AppKit controls: the platform baseline for macos_ax_acceptance.py.
//
// A window with AppKit's own read-only label, an editable single-line text
// field and a push button, and a "Stock" menu with an enabled and a disabled
// item that share one counting action. The acceptance sends them the same AX writes it
// sends the Dagda fixture, to tell what AppKit itself reports for a write a
// control does not accept (a platform no-op or an AX error).
//
// Underlying state, independent of accessibility, goes to stdout as
// "STATE {json}" at start and whenever it changes (polled every 50 ms):
// each control's stringValue, the first responder's identifier and the
// field editor's selected range, and how many times a menu item's action ran
// ("menu_actions", with the last item's title). "READY" follows the first
// STATE line.
//
//   clang -fobjc-arc -framework AppKit macos_stock_controls.m -o stock

#import <AppKit/AppKit.h>
#include <signal.h>

static NSTextField *label, *field;
static NSButton *button;
static NSWindow *window;
static NSString *last;
static int menu_actions;
static NSString *last_menu_item = @"";

@interface StockTarget : NSObject
- (void)menuAction:(id)sender;
@end
@implementation StockTarget
- (void)menuAction:(id)sender {
	menu_actions++;
	last_menu_item = [sender title];
}
@end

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
		@"menu_actions": @(menu_actions),
		@"last_menu_item": last_menu_item,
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

		// Menu bar: the application menu, then "Stock" with an enabled and
		// a disabled item. autoenablesItems is off so the disabled item stays
		// disabled although its action and target exist.
		static StockTarget *target;
		target = [StockTarget new];
		NSMenu *bar = [NSMenu new];
		NSMenuItem *app_item = [NSMenuItem new];
		app_item.submenu = [[NSMenu alloc] initWithTitle:@"Stock Controls"];
		[bar addItem:app_item];
		NSMenuItem *stock_item = [[NSMenuItem alloc] initWithTitle:@"Stock" action:nil keyEquivalent:@""];
		NSMenu *stock_menu = [[NSMenu alloc] initWithTitle:@"Stock"];
		stock_menu.autoenablesItems = NO;
		NSMenuItem *enabled_item = [[NSMenuItem alloc] initWithTitle:@"Stock Enabled Item" action:@selector(menuAction:) keyEquivalent:@""];
		enabled_item.target = target;
		NSMenuItem *disabled_item = [[NSMenuItem alloc] initWithTitle:@"Stock Disabled Item" action:@selector(menuAction:) keyEquivalent:@""];
		disabled_item.target = target;
		disabled_item.enabled = NO;
		[stock_menu addItem:enabled_item];
		[stock_menu addItem:disabled_item];
		stock_item.submenu = stock_menu;
		[bar addItem:stock_item];
		NSApp.mainMenu = bar;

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
