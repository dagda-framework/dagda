// Native reference fixture for #171 (macOS): the stock AppKit version of
// examples/counter's layout — a label over a wide push button in a
// 360x180 window — rendered with no styling of our own, so CI can capture
// what "unspecified" looks like on this platform.
//
//   clang -framework AppKit -o counter-reference counter_reference.m
//   ./counter-reference reference.png metrics.json
//
// The button keeps its stock height (sizeToFit) inside the same content
// box Dagda's layout gives it (x=16, width=328, top at y=98 in a 360x180
// window, y down). Metrics are printed even if the pixel capture fails;
// the exit code is non-zero then, so CI shows the failure instead of an
// empty artifact claiming success.
#import <AppKit/AppKit.h>
#include <stdio.h>

static void write_metrics(NSButton *button, NSTextField *label, BOOL captured) {
    NSRect bf = [button frame];
    NSFont *bf_font = [button font];
    NSFont *lf = [label font];
    printf("{\n");
    printf("  \"platform\": \"macos\",\n");
    printf("  \"appearance\": \"%s\",\n", [[[NSApp effectiveAppearance] name] UTF8String]);
    printf("  \"button\": {\"width\": %.1f, \"height\": %.1f, \"font_name\": \"%s\", \"font_size\": %.1f},\n",
           bf.size.width, bf.size.height,
           [[bf_font fontName] UTF8String], [bf_font pointSize]);
    printf("  \"label\": {\"font_name\": \"%s\", \"font_size\": %.1f},\n",
           [[lf fontName] UTF8String], [lf pointSize]);
    printf("  \"capture_ok\": %s\n", captured ? "true" : "false");
    printf("}\n");
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc < 2) {
            fprintf(stderr, "usage: counter-reference <out.png>\n");
            return 2;
        }
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        NSRect content = NSMakeRect(0, 0, 360, 180);
        NSWindow *window = [[NSWindow alloc]
            initWithContentRect:content
                      styleMask:NSWindowStyleMaskTitled
                        backing:NSBackingStoreBuffered
                          defer:NO];
        NSView *root = [window contentView];

        // Dagda's label box is (16, 42, 328, 48) in y-down coordinates;
        // AppKit is y-up, so convert: y = 180 - 42 - 48 = 90.
        NSTextField *label = [NSTextField labelWithString:@"0"];
        [label setFrame:NSMakeRect(16, 90, 328, 48)];
        [label setAlignment:NSTextAlignmentCenter];
        [root addSubview:label];

        NSButton *button = [NSButton buttonWithTitle:@"Increment" target:nil action:nil];
        [button sizeToFit];
        NSRect bf = [button frame];
        // Same top edge and width as Dagda's button box (y-down y=98 ->
        // y-up 180 - 98 - height), stock height kept.
        bf.origin.x = 16;
        bf.size.width = 328;
        bf.origin.y = 180 - 98 - bf.size.height;
        [button setFrame:bf];
        [root addSubview:button];

        [window makeKeyAndOrderFront:nil];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];

        NSBitmapImageRep *rep = [root bitmapImageRepForCachingDisplayInRect:[root bounds]];
        BOOL captured = rep != nil;
        if (captured) {
            // Flatten over the native window background first: the
            // content view is transparent where nothing draws, and a
            // bare alpha PNG composes to black over those pixels,
            // hiding dark text (the "0" label).
            [NSGraphicsContext saveGraphicsState];
            [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithBitmapImageRep:rep]];
            [[NSColor windowBackgroundColor] setFill];
            NSRectFill(NSMakeRect(0, 0, [rep pixelsWide], [rep pixelsHigh]));
            [root cacheDisplayInRect:[root bounds] toBitmapImageRep:rep];
            [NSGraphicsContext restoreGraphicsState];
            NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            captured = [png writeToFile:[NSString stringWithUTF8String:argv[1]] atomically:YES];
        }
        write_metrics(button, label, captured);
        return captured ? 0 : 3;
    }
}
