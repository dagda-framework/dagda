// Native menu reference for #171 (macOS): the stock AppKit menu bar that
// matches examples/menu-bar's host menus — File (Stamp, Locked disabled,
// Mark), View (Flip), Edit (Trim) — with the File menu opened so CI can
// capture what a native menu looks like on this platform.
//
//   clang -framework AppKit -o menu-reference menu_reference.m
//   ./menu-reference menu.png metrics.json
//
// Metrics (menu font, menu-bar height, effective appearance) are printed
// even if the open-menu pixel capture fails; capture_ok says which
// happened, and the exit code is non-zero when the capture failed.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>
#include <unistd.h>

static NSMenu *g_file_menu;
static const char *g_out_png;
static BOOL g_captured;

static void capture_open_menu(void) {
    CFArrayRef windows = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (windows == NULL) return;
    pid_t me = getpid();
    for (NSDictionary *win in (__bridge NSArray *)windows) {
        pid_t owner = [(NSNumber *)win[(id)kCGWindowOwnerPID] intValue];
        int layer = [(NSNumber *)win[(id)kCGWindowLayer] intValue];
        // Pop-up menus live at their own window level, well above the
        // app's ordinary windows (layer 0).
        if (owner != me || layer == 0) continue;
        CGRect bounds;
        CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)win[(id)kCGWindowBounds], &bounds);
        if (bounds.size.width < 40 || bounds.size.height < 20) continue;
        CGWindowID wid = [(NSNumber *)win[(id)kCGWindowNumber] unsignedIntValue];
        CGImageRef img = CGWindowListCreateImage(bounds, kCGWindowListOptionIncludingWindow, wid, kCGWindowImageBoundsIgnoreFraming);
        if (img == NULL) continue;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        g_captured = [png writeToFile:[NSString stringWithUTF8String:g_out_png] atomically:YES];
        CGImageRelease(img);
        if (g_captured) break;
    }
    CFRelease(windows);
}

@interface CaptureTimer : NSObject
@end

@implementation CaptureTimer
+ (void)fire:(NSTimer *)timer {
    capture_open_menu();
    [g_file_menu cancelTracking];
}
@end

static NSMenu *make_menu(NSString *title, NSArray<NSArray *> *items) {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:title];
    for (NSArray *spec in items) {
        NSString *name = spec[0];
        NSString *key = spec[1];
        BOOL enabled = [spec[2] boolValue];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name action:nil keyEquivalent:key];
        [item setEnabled:enabled];
        [menu addItem:item];
    }
    return menu;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: menu-reference <out.png>\n");
            return 2;
        }
        g_out_png = argv[1];
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        g_file_menu = make_menu(@"File", @[
            @[@"Stamp", @"p", @YES],
            @[@"Locked", @"", @NO],
            @[@"Mark", @"s", @YES],
        ]);
        NSMenu *view_menu = make_menu(@"View", @[@[@"Flip", @"f", @YES]]);
        NSMenu *edit_menu = make_menu(@"Edit", @[@[@"Trim", @"", @YES]]);

        NSMenu *bar = [[NSMenu alloc] init];
        for (NSMenu *m in @[g_file_menu, view_menu, edit_menu]) {
            NSMenuItem *holder = [[NSMenuItem alloc] initWithTitle:[m title] action:nil keyEquivalent:@""];
            [holder setSubmenu:m];
            [bar addItem:holder];
        }
        [NSApp setMainMenu:bar];

        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:NSMakeRect(0, 0, 360, 180)
                      styleMask:NSWindowStyleMaskTitled
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [window makeKeyAndOrderFront:nil];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]];

        NSFont *menu_font = [NSFont menuFontOfSize:0];
        NSString *appearance = [[NSApp effectiveAppearance] name];

        // Open the File menu in the window and capture it while open.
        // The timer must run in the common modes so it fires during
        // menu tracking.
        [[NSRunLoop currentRunLoop] addTimer:[NSTimer timerWithTimeInterval:0.7
                                                                      target:[CaptureTimer class]
                                                                    selector:@selector(fire:)
                                                                    userInfo:nil
                                                                     repeats:NO]
                                     forMode:NSRunLoopCommonModes];
        [g_file_menu popUpMenuPositioningItem:[g_file_menu itemAtIndex:0]
                                   atLocation:NSMakePoint(16, 40)
                                       inView:[window contentView]];

        printf("{\n");
        printf("  \"platform\": \"macos\",\n");
        printf("  \"kind\": \"menu\",\n");
        printf("  \"appearance\": \"%s\",\n", [appearance UTF8String]);
        printf("  \"menu_font\": {\"name\": \"%s\", \"size\": %.1f},\n",
               [[menu_font fontName] UTF8String], [menu_font pointSize]);
        CGFloat bar_height = 0;
        if ([bar respondsToSelector:@selector(menuBarHeight)]) {
            bar_height = [bar menuBarHeight];
        } else if ([NSMenu respondsToSelector:@selector(menuBarHeight)]) {
            bar_height = [NSMenu menuBarHeight];
        }
        printf("  \"menu_bar_height\": %.1f,\n", bar_height);
        printf("  \"capture_ok\": %s\n", g_captured ? "true" : "false");
        printf("}\n");
        return g_captured ? 0 : 3;
    }
}
