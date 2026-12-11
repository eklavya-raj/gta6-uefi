// Cocoa window, keyboard/mouse input and framebuffer presentation.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <time.h>
#include "mac_window.h"

// Apple virtual keycodes (HIToolbox/Events.h values, kept local so we don't
// need to pull in Carbon just for a handful of constants)
enum {
    kVK_ANSI_A = 0x00, kVK_ANSI_S = 0x01, kVK_ANSI_D = 0x02, kVK_ANSI_F = 0x03,
    kVK_ANSI_X = 0x07, kVK_ANSI_W = 0x0D, kVK_ANSI_1 = 0x12, kVK_ANSI_2 = 0x13,
    kVK_ANSI_3 = 0x14, kVK_Return = 0x24, kVK_ANSI_J = 0x26, kVK_ANSI_M = 0x2E,
    kVK_Space = 0x31, kVK_Escape = 0x35, kVK_Control = 0x3B, kVK_RightControl = 0x3E,
    kVK_Shift = 0x38, kVK_RightShift = 0x3C, kVK_ANSI_KeypadEnter = 0x4C,
    kVK_LeftArrow = 0x7B, kVK_RightArrow = 0x7C, kVK_DownArrow = 0x7D, kVK_UpArrow = 0x7E
};

static NSWindow *g_win;
static NSView *g_view;
static id g_delegate;
static NSTimer *g_timer;
static int g_quit;

static const unsigned int *g_fb;
static int g_fw, g_fh;
static int g_iw, g_ih;
static const unsigned int *g_ifb;
static CGImageRef g_img;

static double g_last_time;
static int g_captured;
static int g_skip_move;

double mac_time_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void set_capture(int on) {
    if (on == g_captured) return;
    if (on) {
        // park the pointer in the middle of the window, then detach it from
        // the cursor so the game gets relative deltas forever
        if (g_win && g_view) {
            NSRect b = g_view.bounds;
            NSPoint p = [g_win convertPointToScreen:NSMakePoint(NSMidX(b), NSMidY(b))];
            NSScreen *main = [[NSScreen screens] firstObject];
            CGFloat top = main ? NSMaxY(main.frame) : NSMaxY([NSScreen mainScreen].frame);
            CGWarpMouseCursorPosition(CGPointMake(p.x, top - p.y));
            g_skip_move = 2;
        }
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
        g_captured = 1;
    } else {
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
        g_captured = 0;
    }
}

// ---- view -----------------------------------------------------------------
@interface GameView : NSView
@end

@implementation GameView

- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)becomeFirstResponder { [[self window] setAcceptsMouseMovedEvents:YES]; return YES; }

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    [[NSColor blackColor] setFill];
    NSRectFill(self.bounds);
    if (!g_img) return;

    NSRect b = self.bounds;
    double sx = b.size.width / (double)g_fw;
    double sy = b.size.height / (double)g_fh;
    double s = sx < sy ? sx : sy;
    if (s <= 0) return;
    NSRect dst = NSMakeRect(b.origin.x + (b.size.width - g_fw * s) * 0.5,
                            b.origin.y + (b.size.height - g_fh * s) * 0.5,
                            g_fw * s, g_fh * s);
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    CGContextSetInterpolationQuality(ctx, kCGInterpolationLow);
    CGContextDrawImage(ctx, dst, g_img);
}

- (void)keyDown:(NSEvent *)e {
    if (e.modifierFlags & NSEventModifierFlagCommand) { [super keyDown:e]; return; }
    int vk = (int)[e keyCode];
    mac_input_key(vk, 1);
}

- (void)keyUp:(NSEvent *)e {
    int vk = (int)[e keyCode];
    mac_input_key(vk, 0);
}

- (void)flagsChanged:(NSEvent *)e {
    NSUInteger f = e.modifierFlags;
    mac_input_modifier(0, (f & NSEventModifierFlagControl) ? 1 : 0);
    mac_input_modifier(1, (f & NSEventModifierFlagShift) ? 1 : 0);
}

- (void)mouseMoved:(NSEvent *)e {
    if (!g_captured) return;
    if (g_skip_move > 0) { g_skip_move--; return; }
    mac_input_mouse_move([e deltaX], [e deltaY]);
}

- (void)mouseDragged:(NSEvent *)e {
    if (!g_captured) return;
    mac_input_mouse_move([e deltaX], [e deltaY]);
}

- (void)rightMouseDragged:(NSEvent *)e {
    if (!g_captured) return;
    mac_input_mouse_move([e deltaX], [e deltaY]);
}

- (void)otherMouseDragged:(NSEvent *)e {
    if (!g_captured) return;
    mac_input_mouse_move([e deltaX], [e deltaY]);
}

- (void)mouseDown:(NSEvent *)e        { if (!g_captured) set_capture(1); mac_input_mouse_button(0, 1); }
- (void)mouseUp:(NSEvent *)e          { mac_input_mouse_button(0, 0); }
- (void)rightMouseDown:(NSEvent *)e   { mac_input_mouse_button(1, 1); }
- (void)rightMouseUp:(NSEvent *)e     { mac_input_mouse_button(1, 0); }
- (void)scrollWheel:(NSEvent *)e      { mac_input_wheel([e scrollingDeltaY]); }

@end

// ---- app delegate ---------------------------------------------------------
@interface GameDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate>
@end

@implementation GameDelegate
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}
- (void)applicationWillTerminate:(NSNotification *)n {
    (void)n;
    set_capture(0);
}
- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    mac_input_focus(1);
    set_capture(1);
}
- (void)windowDidResignKey:(NSNotification *)n {
    (void)n;
    mac_input_focus(0);
    set_capture(0);
}
- (void)windowWillClose:(NSNotification *)n {
    (void)n;
    g_quit = 1;
    [NSApp terminate:nil];
}
@end

// ---- public C interface ---------------------------------------------------
int mac_window_open(int width, int height, const char *title) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        NSMenu *bar = [[NSMenu alloc] init];
        NSMenuItem *appItem = [[NSMenuItem alloc] init];
        [bar addItem:appItem];
        NSMenu *appMenu = [[NSMenu alloc] init];
        NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About GTA6 UEFI"
                                                       action:@selector(orderFrontStandardAboutPanel:)
                                                keyEquivalent:@""];
        [appMenu addItem:about];
        [appMenu addItem:[NSMenuItem separatorItem]];
        NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit"
                                                      action:@selector(terminate:)
                                               keyEquivalent:@"q"];
        [appMenu addItem:quit];
        [appItem setSubmenu:appMenu];
        [NSApp setMainMenu:bar];

        NSMenuItem *viewItem = [[NSMenuItem alloc] init];
        [bar addItem:viewItem];
        NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
        NSMenuItem *full = [[NSMenuItem alloc] initWithTitle:@"Toggle Full Screen"
                                                      action:@selector(toggleFullScreen:)
                                               keyEquivalent:@"f"];
        [full setKeyEquivalentModifierMask:NSEventModifierFlagControl | NSEventModifierFlagCommand];
        [viewMenu addItem:full];
        [viewItem setSubmenu:viewMenu];

        NSRect rect = NSMakeRect(0, 0, width, height);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        g_win = [[NSWindow alloc] initWithContentRect:rect styleMask:style
                                              backing:NSBackingStoreBuffered defer:NO];
        [g_win setTitle:[NSString stringWithUTF8String:title ? title : "GTA6 UEFI"]];
        [g_win setAcceptsMouseMovedEvents:YES];
        [g_win setReleasedWhenClosed:NO];
        [g_win setBackgroundColor:[NSColor blackColor]];
        [g_win center];

        g_delegate = [[GameDelegate alloc] init];
        [g_win setDelegate:g_delegate];
        [NSApp setDelegate:g_delegate];

        g_view = [[GameView alloc] initWithFrame:rect];
        [g_view setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
        [g_win setContentView:g_view];
        [g_win makeKeyAndOrderFront:nil];
        [g_win makeFirstResponder:g_view];
        [NSApp activateIgnoringOtherApps:YES];
    }
    return 0;
}

void mac_present(const unsigned int *fb, int width, int height) {
    if (!fb || width <= 0 || height <= 0) return;
    g_fb = fb; g_fw = width; g_fh = height;

    if (!g_img || g_ifb != fb || g_iw != width || g_ih != height) {
        if (g_img) { CGImageRelease(g_img); g_img = NULL; }
        size_t stride = (size_t)width * 4;
        CGDataProviderRef prov = CGDataProviderCreateWithData(NULL, fb, stride * (size_t)height, NULL);
        if (prov) {
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            g_img = CGImageCreate((size_t)width, (size_t)height, 8, 32, stride, cs,
                                  kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little,
                                  prov, NULL, false, kCGRenderingIntentDefault);
            CGColorSpaceRelease(cs);
            CGDataProviderRelease(prov);
        }
        g_ifb = fb; g_iw = width; g_ih = height;
    }

    if (g_view) {
        [g_view setNeedsDisplay:YES];
        [g_view display];
    }
}

void mac_window_run(void) {
    @autoreleasepool {
        g_last_time = mac_time_seconds();
        g_timer = [NSTimer timerWithTimeInterval:(1.0 / 120.0) repeats:YES block:^(NSTimer *t) {
            (void)t;
            @autoreleasepool {
                if (g_quit) return;
                double now = mac_time_seconds();
                double dt = now - g_last_time;
                g_last_time = now;
                if (dt > 0.25) dt = 0.25;
                mac_frame_tick(dt);
            }
        }];
        [g_timer setTolerance:0.0];
        [[NSRunLoop mainRunLoop] addTimer:g_timer forMode:NSRunLoopCommonModes];
        [NSApp run];
    }
}

void mac_window_close(void) {
    @autoreleasepool {
        if (g_timer) { [g_timer invalidate]; g_timer = nil; }
        set_capture(0);
        if (g_img) { CGImageRelease(g_img); g_img = NULL; }
        if (g_win) { [g_win close]; g_win = nil; }
        g_quit = 1;
    }
}
