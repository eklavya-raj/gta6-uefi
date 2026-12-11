// Cocoa window, keyboard/mouse input and framebuffer presentation.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <dispatch/dispatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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

// optional Metal presentation: the CPU still draws the framebuffer, but the
// upload + present goes through a CAMetalLayer instead of a CGImage blit
static id<MTLDevice> g_mtl_device;
static id<MTLCommandQueue> g_mtl_queue;
static CAMetalLayer *g_mtl_layer;
static id<MTLTexture> g_mtl_tex[3];
static int g_mtl_tex_i;
static dispatch_semaphore_t g_mtl_sem;
static int g_mtl_ready;
static int g_mtl_log;
static unsigned long g_mtl_frames;
static double g_exit_at;

// presentation timing (GTA6_PRESENT_LOG=1)
static int g_present_log;
static double g_present_sum;
static double g_present_first;
static unsigned long g_present_count;

static void present_stats(const char *mode, double t0) {
    if (!g_present_log) return;
    double now = mac_time_seconds();
    if (g_present_count == 0) g_present_first = t0;
    g_present_sum += (now - t0) * 1000.0;
    g_present_count++;
    if ((g_present_count % 120) == 0) {
        double elapsed = now - g_present_first;
        fprintf(stderr, "present[%s]: %.2f ms avg, %.1f fps over %lu frames\n",
                mode, g_present_sum / (double)g_present_count,
                elapsed > 0 ? (double)g_present_count / elapsed : 0.0,
                g_present_count);
    }
}

double mac_time_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

// ---- metal ----------------------------------------------------------------
// The game renders on the CPU into an RGBA buffer whose bytes are B,G,R,X.
// A BGRA8Unorm texture matches that layout, so presenting is a straight
// upload + blit. This does not move rasterization to the GPU; it only uses
// Metal for the final copy to the display.
static int metal_wanted(void) {
    const char *v = getenv("GTA6_METAL");
    return v && *v && strcmp(v, "0") != 0;
}

static void metal_setup(NSView *view) {
    if (!metal_wanted()) return;

    g_mtl_device = MTLCreateSystemDefaultDevice();
    if (!g_mtl_device) {
        fprintf(stderr, "metal: no Metal device, using CoreGraphics\n");
        return;
    }
    g_mtl_queue = [g_mtl_device newCommandQueue];
    if (!g_mtl_queue) {
        fprintf(stderr, "metal: no command queue, using CoreGraphics\n");
        g_mtl_device = nil;
        return;
    }

    g_mtl_layer = [CAMetalLayer layer];
    g_mtl_layer.device = g_mtl_device;
    g_mtl_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    g_mtl_layer.framebufferOnly = YES;
    g_mtl_layer.opaque = YES;
    g_mtl_layer.contentsScale = 1.0;
    g_mtl_layer.contentsGravity = kCAGravityResizeAspect;
    g_mtl_layer.magnificationFilter = kCAFilterLinear;
    g_mtl_layer.frame = view.bounds;

    view.wantsLayer = YES;
    view.layer = g_mtl_layer;

    g_mtl_sem = dispatch_semaphore_create(3);
    g_mtl_ready = 1;
    g_mtl_log = getenv("GTA6_METAL_LOG") != NULL;
    fprintf(stderr, "metal: presenting via %s\n", [[g_mtl_device name] UTF8String]);
}

static int metal_textures_ok(int width, int height) {
    if (g_mtl_tex[0] && (int)[g_mtl_tex[0] width] == width && (int)[g_mtl_tex[0] height] == height)
        return 1;

    // drain in-flight copies before replacing their source textures
    for (int i = 0; i < 3; i++) dispatch_semaphore_wait(g_mtl_sem, DISPATCH_TIME_FOREVER);
    for (int i = 0; i < 3; i++) {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:(NSUInteger)width
                                                              height:(NSUInteger)height
                                                            mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeShared;
        g_mtl_tex[i] = [g_mtl_device newTextureWithDescriptor:desc];
    }
    g_mtl_tex_i = 0;
    g_mtl_layer.drawableSize = CGSizeMake((CGFloat)width, (CGFloat)height);
    for (int i = 0; i < 3; i++) dispatch_semaphore_signal(g_mtl_sem);

    if (!g_mtl_tex[0] || !g_mtl_tex[1] || !g_mtl_tex[2]) {
        fprintf(stderr, "metal: could not create %dx%d textures\n", width, height);
        return 0;
    }
    return 1;
}

static int metal_present(const unsigned int *fb, int width, int height) {
    if (!g_mtl_ready) return 0;
    if (!metal_textures_ok(width, height)) return 1;

    // up to 3 frames in flight; the semaphore tells us when a staging texture
    // has been consumed so it is safe to overwrite it
    dispatch_semaphore_wait(g_mtl_sem, DISPATCH_TIME_FOREVER);
    int idx = g_mtl_tex_i;
    g_mtl_tex_i = (g_mtl_tex_i + 1) % 3;

    [g_mtl_tex[idx] replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height)
                      mipmapLevel:0
                        withBytes:fb
                      bytesPerRow:(NSUInteger)width * 4];

    id<CAMetalDrawable> drawable = [g_mtl_layer nextDrawable];
    if (!drawable) {
        dispatch_semaphore_signal(g_mtl_sem);
        return 1;
    }

    id<MTLCommandBuffer> cb = [g_mtl_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:g_mtl_tex[idx]
              sourceSlice:0
              sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
                toTexture:drawable.texture
         destinationSlice:0
         destinationLevel:0
        destinationOrigin:MTLOriginMake(0, 0, 0)];
    [blit endEncoding];
    [cb presentDrawable:drawable];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)done;
        dispatch_semaphore_signal(g_mtl_sem);
    }];
    [cb commit];

    g_mtl_frames++;
    if (g_mtl_log && (g_mtl_frames % 120) == 0)
        fprintf(stderr, "metal: presented %lu frames\n", g_mtl_frames);
    return 1;
}

// Headless check used by `--metal-test`: upload a pattern, blit it, read it
// back. Proves the Metal device and copy path work without opening a window.
int mac_metal_selftest(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("Metal: no device\n");
            return 1;
        }
        printf("Metal device: %s\n", [[dev name] UTF8String]);
        printf("Unified memory: %s\n", [dev hasUnifiedMemory] ? "yes" : "no");

        enum { N = 64 };
        unsigned int src[N * N], out[N * N];
        for (int y = 0; y < N; y++)
            for (int x = 0; x < N; x++)
                src[y * N + x] = 0xff000000u | ((unsigned)(x * 4) << 16) |
                                 ((unsigned)(y * 4) << 8) | (unsigned)((x + y) * 2);

        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:N
                                                              height:N
                                                            mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        desc.storageMode = MTLStorageModeShared;
        id<MTLTexture> a = [dev newTextureWithDescriptor:desc];
        id<MTLTexture> b = [dev newTextureWithDescriptor:desc];
        if (!a || !b) {
            printf("Metal blit test: FAIL (texture allocation)\n");
            return 2;
        }

        [a replaceRegion:MTLRegionMake2D(0, 0, N, N)
             mipmapLevel:0
               withBytes:src
             bytesPerRow:N * 4];

        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit copyFromTexture:a
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(N, N, 1)
                    toTexture:b
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];

        memset(out, 0, sizeof(out));
        [b getBytes:out bytesPerRow:N * 4 fromRegion:MTLRegionMake2D(0, 0, N, N) mipmapLevel:0];

        int ok = memcmp(src, out, sizeof(src)) == 0;
        printf("Metal blit test: %s\n", ok ? "PASS" : "FAIL");
        return ok ? 0 : 2;
    }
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

- (void)layout {
    [super layout];
    if (g_mtl_layer) g_mtl_layer.frame = self.bounds;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (g_mtl_ready) return;   // the CAMetalLayer presents directly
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
    g_present_log = getenv("GTA6_PRESENT_LOG") != NULL;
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
        metal_setup(g_view);
        [g_win makeKeyAndOrderFront:nil];
        [g_win makeFirstResponder:g_view];
        [NSApp activateIgnoringOtherApps:YES];
    }
    return 0;
}

void mac_present(const unsigned int *fb, int width, int height) {
    if (!fb || width <= 0 || height <= 0) return;
    double t0 = g_present_log ? mac_time_seconds() : 0;
    g_fb = fb; g_fw = width; g_fh = height;

    if (metal_present(fb, width, height)) {
        present_stats("metal", t0);
        return;
    }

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

    present_stats("cgimage", t0);
}

void mac_window_run(void) {
    @autoreleasepool {
        g_last_time = mac_time_seconds();
        const char *exit_s = getenv("GTA6_EXIT_AFTER");
        if (exit_s && *exit_s) g_exit_at = g_last_time + atof(exit_s);
        g_timer = [NSTimer timerWithTimeInterval:(1.0 / 120.0) repeats:YES block:^(NSTimer *t) {
            (void)t;
            @autoreleasepool {
                if (g_quit) return;
                double now = mac_time_seconds();
                if (g_exit_at > 0 && now >= g_exit_at) {
                    fprintf(stderr, "auto-quit\n");
                    [NSApp terminate:nil];
                    return;
                }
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
        g_mtl_ready = 0;
        g_mtl_tex[0] = g_mtl_tex[1] = g_mtl_tex[2] = nil;
        g_mtl_sem = nil;
        g_mtl_layer = nil;
        g_mtl_queue = nil;
        g_mtl_device = nil;
        g_quit = 1;
    }
}
