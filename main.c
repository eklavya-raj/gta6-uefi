// todo sound card driver
// todo motorbikes maybe
// todo try it on a real pc not just qemu

#include "efi.h"
#include "base.c"

static BootServices *bs;
static u8 *arena;
static usize arena_left;
// arena first then beg the firmware for memory
static u32 *pool(usize bytes) {
    bytes = (bytes + 15) & ~(usize)15;
    if (arena && arena_left >= bytes) {
        void *p = arena;
        arena += bytes; arena_left -= bytes;
        return (u32 *)p;
    }
    void *p = 0;
    bs->alloc_pool(2, bytes, &p);
    return (u32 *)p;
}
// port io asm i never remember this syntax lol
static inline u8 inb(u16 port) { u8 v; __asm__ volatile("inb %1, %0" : "=a"(v) : "Nd"(port)); return v; }
static inline void outb(u16 port, u8 v) { __asm__ volatile("outb %0, %1" : : "a"(v), "Nd"(port)); }
#include "mp.c"
static inline int abs_i(int x) { return x < 0 ? -x : x; }

// one big build no linker drama
#include "gfx.c"
#include "tex.c"
#include "models.c"
#include "lzma.c"
#include "world.c"
#include "signs.c"
#include "game.c"
#include "people.c"
#include "jobs.c"
#ifdef POSETEST
#define AIMHOLD || 1
#else
#define AIMHOLD
#endif
#include "hud.c"
#include "map.c"

static Gop *gop;
static TextIn *con_in;


static int raw_kbd;
static u8 kdown[256];
static int k_ext;

// mouse shares the keyboard chip ngl 3 byte packets
static u8 mpk[4];
static int mpn;
static void ps2_wait(void) { for (int i = 0; i < 100000 && (inb(0x64) & 2); i++) {} }
static void ps2_mouse_cmd(u8 c) {
    ps2_wait(); outb(0x64, 0xd4);
    ps2_wait(); outb(0x60, c);
    for (int i = 0; i < 100000; i++) if ((inb(0x64) & 0x21) == 0x21) { inb(0x60); break; }
}
// wheel unlock is 3 sample rates then it says id 3 lowkey cursed
static void mouse_on(void) {
    ps2_wait(); outb(0x64, 0xa8);
    ps2_mouse_cmd(0xf6);
    static const u8 rates[3] = {200, 100, 80};
    for (int i = 0; i < 3; i++) { ps2_mouse_cmd(0xf3); ps2_mouse_cmd(rates[i]); }
    ps2_wait(); outb(0x64, 0xd4);
    ps2_wait(); outb(0x60, 0xf2);
    u8 got[2] = {0, 0};
    int n = 0;
    for (int i = 0; i < 400000 && n < 2; i++) if ((inb(0x64) & 0x21) == 0x21) got[n++] = inb(0x60);
    mouse_wheel_ok = n == 2 && got[1] == 3;
    ps2_mouse_cmd(0xf4);
    while (inb(0x64) & 1) inb(0x60);
    mpn = 0;
}
static void mouse_byte(u8 b) {
    if (mpn == 0 && !(b & 8)) return;
    mpk[mpn++] = b;
    if (mpn < (mouse_wheel_ok ? 4 : 3)) return;
    mpn = 0;
    if (mpk[0] & 0xc0) return;
    int dx = mpk[1] - ((mpk[0] << 4) & 0x100), dy = mpk[2] - ((mpk[0] << 3) & 0x100);
    mouse_dx += dx; mouse_dy += dy;
    mouse_left = mpk[0] & 1;
    mouse_right = (mpk[0] >> 1) & 1;
    if (mouse_wheel_ok) mwheel += (int)((i8)(mpk[3] << 4) >> 4);
}

static void raw_keys(void) {
    for (int n = 0; n < 64; n++) {
        // port 64 says if a byte is waiting 60 is the byte
        u8 st = inb(0x64);
        if (!(st & 1)) break;
        u8 sc = inb(0x60);
        if (st & 0x20) { mouse_byte(sc); continue; }
        if (sc == 0xe0) { k_ext = 128; continue; }
        if (sc == 0xe1 || sc == 0xfa || sc == 0xfe) { k_ext = 0; continue; }
        // top bit set means the key got let go
        int code = (sc & 0x7f) | k_ext, down = !(sc & 0x80);
        k_ext = 0;
        if (down && !kdown[code]) {
            if (code == 0x29) {                           // ` / ~ opens the cheat menu
                if (!dev_on && map_open) map_toggle();
                dev_key(DEV_TOGGLE);
            }
            else if (dev_on) {                           // menu keys only while its up
                if (code == 0x48 || code == 0xc8) dev_key(DEV_UP);
                else if (code == 0x50 || code == 0xd0) dev_key(DEV_DOWN);
                else if (code == 0x4b || code == 0xcb) dev_key(DEV_LEFT);
                else if (code == 0x4d || code == 0xcd) dev_key(DEV_RIGHT);
                else if (code == 0x1c || code == 0x9c) dev_key(DEV_CONFIRM);
            } else {
                if (code == 0x1c || code == 0x21 || code == 0x9c) enter_tap = 1;
                if (code == 0x24) key_job = 1;
                if (code == 0x32 || (code == 0x01 && map_open)) key_map = 1;
                if (code >= 0x02 && code <= 0x04) key_wpn = code - 1;
            }
        }
        kdown[code] = (u8)down;
    }
    int map[5][3] = {{0xc8, 0x11, 0}, {0xd0, 0x1f, 0}, {0xcd, 0x20, 0}, {0xcb, 0x1e, 0}, {0x39, 0, 0}};
    for (int i = 0; i < 5; i++) {
        int d = 0;
        for (int j = 0; j < 3; j++) if (map[i][j] && kdown[map[i][j]]) d = 1;
        hold[i] = d ? 8 : 0;
    }
    fire_held = kdown[0x1d] || kdown[0x9d] || kdown[0x2d];
}

static void read_keys(void) {
    if (raw_kbd) { raw_keys(); return; }
    InputKey k;
    while (con_in->read_key(con_in, &k) == 0) {
        if (k.ch == '`' || k.ch == '~') {
            if (!dev_on && map_open) map_toggle();
            dev_key(DEV_TOGGLE);
        }
        else if (dev_on) {
            if (k.scan == 1) dev_key(DEV_UP);
            else if (k.scan == 2) dev_key(DEV_DOWN);
            else if (k.scan == 3) dev_key(DEV_RIGHT);
            else if (k.scan == 4) dev_key(DEV_LEFT);
            else if (k.ch == 13) dev_key(DEV_CONFIRM);
        } else if (k.ch == 13 || k.ch == 'f' || k.ch == 'F') enter_tap = 1;
        else if (k.ch == ' ') hold[4] = 18;
        else if (k.ch == 'x' || k.ch == 'X') fire_tap = 18;
        else if (k.ch == 'j' || k.ch == 'J') key_job = 1;
        else if (k.ch == 'm' || k.ch == 'M') key_map = 1;
        else if (k.ch >= '1' && k.ch <= '3') key_wpn = k.ch - '0';
        else if (k.scan >= 1 && k.scan <= 4) hold[k.scan - 1] = 18;
    }
}

#include "frame.c"

static u32 *vram_p;
static int vram_pitch;
static void copy_job(int w, int nw) {
    for (int y = 0; y < H; y++) {
        if (nw > 1 && ((y >> 3) % nw) != w) { y |= 7; continue; }
        u64 *d = (u64 *)(vram_p + (usize)y * vram_pitch), *sr = (u64 *)(fb + (usize)y * W);
        for (int x = 0; x < W / 2; x++) d[x] = sr[x];
    }
}

static u64 clock(void) {
    u32 lo, hi;
    __asm__ volatile("rdtsc" : "=a"(lo), "=d"(hi));
    return (u64)hi << 32 | lo;
}

int frames;
EFIAPI u64 efi_main(void *image, SystemTable *st) {
    (void)image;
    bs = st->boot;
    con_in = st->con_in;
    bs->watchdog(0, 0, 0, 0);
    // gop guid from the uefi spec nobody remembers this
    Guid gop_guid = {0x9042a9de, 0x23dc, 0x4a38, {0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a}};
    bs->locate_proto(&gop_guid, 0, (void **)&gop);
    W = (int)gop->mode->info->width;
    H = (int)gop->mode->info->height;
    half_w = W * 0.5f;
    half_h = H * 0.5f;
    focal = half_w / 0.9f;
    fb = pool((usize)W * H * 4);
    zb = (float *)pool((usize)W * H * 4);
    sbuf = (u8 *)pool((usize)W * H);
    arena_left = (usize)48 << 20;
    arena = (u8 *)pool(arena_left);
    if (!arena) arena_left = 0;
    make_textures();
    make_facades();
    make_paving();
    make_model_tex();
    load_people();
    make_light_tex();
    init_game();
    qt = (QT *)pool((usize)QCAP * sizeof(QT));
#ifndef ONECORE
    mp_start();
#endif
    u64 t0 = clock();
    // time a tenth of a second then a sixth of it is one step
    bs->stall(100000);
    u64 per_step = (clock() - t0) / 6;
    u32 *vram = 0;
    int pitch = (int)gop->mode->info->pitch;
    if (gop->mode->fb_base && gop->mode->info->format == 1 && pitch >= W) vram = (u32 *)gop->mode->fb_base;
#ifndef NORAW
    if (vram && arena && inb(0x64) != 0xff) {
        while (inb(0x64) & 1) inb(0x60);
        mouse_on();
#ifndef NOTPL
        // tpl 16 blocks the firmware key timer 31 froze everything lol
        ((u64 (EFIAPI *)(u64))bs->raise_tpl)(16);
#endif
        raw_kbd = 1;
    }
#endif

    u64 last = clock();
    for (;;) {
        read_keys();
        if (key_map) { key_map = 0; map_toggle(); }
        if (map_open) {
            map_frame();
            if (raw_kbd) { vram_p = vram; vram_pitch = pitch; run_job(copy_job); }
            else gop->blt(gop, fb, 2, 0, 0, 0, 0, (usize)W, (usize)H, 0);
            last = clock();
            continue;
        }
        u64 now = clock();
        int n = (int)((now - last) / per_step);
        if (!n) continue;
        last += (u64)n * per_step;
        if (n > 4) n = 4;
        while (n--) step();
        draw_world();
#ifndef NOAA
        smooth_edges();
#endif
        draw_hud();
        if (raw_kbd) {
            vram_p = vram; vram_pitch = pitch;
            run_job(copy_job);
        } else gop->blt(gop, fb, 2, 0, 0, 0, 0, (usize)W, (usize)H, 0);
#ifdef FPS
        frames++;
#endif
    }
}
