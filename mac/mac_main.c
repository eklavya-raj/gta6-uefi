// Native macOS entry point for gta6-uefi.
//
// The game itself is portable C: it only wants a framebuffer, an allocator,
// a wall clock and a way to run jobs on several cores.  This file supplies
// those, keeps the original UEFI build untouched, and reuses every game
// source file plus the shared frame renderer.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <time.h>
#include <pthread.h>
#include <sys/sysctl.h>

#include "../efi.h"
#include "../base.c"
#include "mac_window.h"

// ---- allocator: bump arena, falling back to malloc -------------------------
static u8 *arena;
static usize arena_left;

static u32 *pool(usize bytes) {
    bytes = (bytes + 15) & ~(usize)15;
    if (arena && arena_left >= bytes) {
        void *p = arena;
        arena += bytes;
        arena_left -= bytes;
        return (u32 *)p;
    }
    void *p = malloc((size_t)bytes);
    if (!p) {
        fprintf(stderr, "gta6: out of memory (%llu bytes)\n", (unsigned long long)bytes);
        exit(1);
    }
    return (u32 *)p;
}

// ---- small pthread job pool, same (id, nworkers) contract as mp.c ----------
static int nwork = 1;
static int nworkers;
static pthread_mutex_t job_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t job_cv = PTHREAD_COND_INITIALIZER;
static pthread_cond_t done_cv = PTHREAD_COND_INITIALIZER;
static int job_seq, job_done, job_stop;
static void (*volatile job_fn)(int, int);

static void *worker_main(void *arg) {
    int id = (int)(intptr_t)arg;
    int seen = 0;
    for (;;) {
        pthread_mutex_lock(&job_mu);
        while (!job_stop && job_seq == seen) pthread_cond_wait(&job_cv, &job_mu);
        if (job_stop) { pthread_mutex_unlock(&job_mu); return NULL; }
        seen = job_seq;
        void (*fn)(int, int) = job_fn;
        int nw = nwork;
        pthread_mutex_unlock(&job_mu);

        fn(id, nw);

        pthread_mutex_lock(&job_mu);
        job_done++;
        if (job_done == nworkers) pthread_cond_signal(&done_cv);
        pthread_mutex_unlock(&job_mu);
    }
}

static void run_job(void (*fn)(int, int)) {
    if (nworkers <= 0) { fn(0, 1); return; }
    pthread_mutex_lock(&job_mu);
    job_fn = fn;
    job_done = 0;
    job_seq++;
    pthread_cond_broadcast(&job_cv);
    pthread_mutex_unlock(&job_mu);

    fn(0, nwork);

    pthread_mutex_lock(&job_mu);
    while (job_done < nworkers) pthread_cond_wait(&done_cv, &job_mu);
    pthread_mutex_unlock(&job_mu);
}

static void mp_start_native(void) {
    long ncpu = 0;
    size_t len = sizeof(ncpu);
    if (sysctlbyname("hw.logicalcpu", &ncpu, &len, NULL, 0) != 0) ncpu = 0;
    int want = (int)ncpu - 1;
    if (want < 0) want = 0;
    if (want > 7) want = 7;
    for (int i = 0; i < want; i++) {
        pthread_t t;
        if (pthread_create(&t, NULL, worker_main, (void *)(intptr_t)(i + 1)) != 0) break;
        pthread_detach(t);
        nworkers++;
    }
    nwork = nworkers + 1;
}

// ---- game sources, in the same order as main.c -----------------------------
#include "../gfx.c"
#include "../tex.c"
#include "../models.c"
#include "../lzma.c"
#include "../world.c"
#include "../signs.c"
#include "../game.c"
#include "../people.c"
#include "../jobs.c"
#include "../hud.c"
#include "../map.c"
#include "../frame.c"

// ---- native input ----------------------------------------------------------
static int key_down[256];
static int ctrl_down, shift_down;
static int btn_left, btn_right;
static int focused = 1;
static double mouse_acc_x, mouse_acc_y;

void mac_input_key(int vk, int down) {
    if (vk < 0 || vk > 255) return;
    int was = key_down[vk];
    key_down[vk] = down;
    if (!down || was) return;   // taps fire on the press edge only

    if (vk == 0x32) {                                       // ` / ~ toggles dev mode
        if (!dev_on && map_open) map_toggle();              // close the map so the overlay shows
        dev_key(DEV_TOGGLE);
        return;
    }
    if (dev_on) {                                           // menu swallows game keys
        switch (vk) {
        case 0x7E: dev_key(DEV_UP); break;                  // up arrow
        case 0x7D: dev_key(DEV_DOWN); break;                // down arrow
        case 0x7B: dev_key(DEV_LEFT); break;                // left arrow
        case 0x7C: dev_key(DEV_RIGHT); break;               // right arrow
        case 0x24: case 0x4C: case 0x03: dev_key(DEV_CONFIRM); break;
        default: break;
        }
        return;
    }

    switch (vk) {
    case 0x24: case 0x4C: case 0x03: enter_tap = 1; break;  // return / keypad enter / F
    case 0x07: fire_tap = 18; break;                        // X
    case 0x26: key_job = 1; break;                          // J
    case 0x2E: key_map = 1; break;                          // M
    case 0x12: key_wpn = 1; break;                          // 1
    case 0x13: key_wpn = 2; break;                          // 2
    case 0x14: key_wpn = 3; break;                          // 3
    case 0x35: if (map_open) key_map = 1; break;            // escape closes map
    default: break;
    }
}

void mac_input_modifier(int which, int down) {
    if (which == 0) ctrl_down = down;
    else shift_down = down;
}

void mac_input_mouse_move(double dx, double dy) {
    mouse_acc_x += dx;
    mouse_acc_y += dy;
}

void mac_input_mouse_button(int button, int down) {
    if (button == 0) btn_left = down;
    else if (button == 1) btn_right = down;
}

void mac_input_wheel(double dy) {
    if (dy > 0) mwheel++;
    else if (dy < 0) mwheel--;
}

void mac_input_focus(int f) {
    focused = f;
    if (!f) {
        memset(key_down, 0, sizeof(key_down));
        ctrl_down = shift_down = 0;
        btn_left = btn_right = 0;
    }
}

// push the held keys into the game's input globals; the game consumes these
// every simulation step (hold[] is a countdown in the original)
static void refresh_input(void) {
    int ix = (int)mouse_acc_x;
    int iy = (int)mouse_acc_y;
    mouse_acc_x -= ix;
    mouse_acc_y -= iy;
    mouse_dx += ix;
    mouse_dy += iy;

    int gas = key_down[0x0D] || key_down[0x7E];    // W or up
    int brake = key_down[0x01] || key_down[0x7D];  // S or down
    int right = key_down[0x02] || key_down[0x7C];  // D or right
    int left = key_down[0x00] || key_down[0x7B];   // A or left

    hold[0] = gas ? 8 : 0;
    hold[1] = brake ? 8 : 0;
    hold[2] = right ? 8 : 0;
    hold[3] = left ? 8 : 0;
    hold[4] = key_down[0x31] ? 8 : 0;              // space = handbrake

    fire_held = ctrl_down;
    mouse_left = btn_left;
    mouse_right = btn_right;
    mouse_wheel_ok = 1;
}

// ---- boot ------------------------------------------------------------------
static void game_boot(int w, int h) {
    W = w;
    H = h;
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
    mp_start_native();
}

// ---- frame stepping for the Cocoa timer ------------------------------------
static double sim_acc;
static int was_focused = 1;

void mac_frame_tick(double dt) {
    refresh_input();

    if (!focused) {
        was_focused = 0;
        sim_acc = 0;
        return;
    }
    if (!was_focused) { was_focused = 1; sim_acc = 0; }
    if (dt > 0.25) dt = 0.25;
    sim_acc += dt;

    int n = (int)(sim_acc * 60.0);
    if (n <= 0) return;
    sim_acc -= (double)n / 60.0;
    if (n > 4) n = 4;   // drop time after a hitch instead of spiralling

    if (key_map) { key_map = 0; map_toggle(); }
    if (map_open) {
        map_frame();
        mac_present(fb, W, H);
        return;
    }

    for (int i = 0; i < n; i++) {
        refresh_input();
        step();
    }
    draw_world();
    smooth_edges();
    draw_hud();
    mac_present(fb, W, H);
}

// ---- headless helpers ------------------------------------------------------
static double now_seconds(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void save_ppm(const char *path) {
    FILE *f = fopen(path, "wb");
    if (!f) { fprintf(stderr, "could not open %s\n", path); return; }
    fprintf(f, "P6\n%d %d\n255\n", W, H);
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            u32 c = fb[(usize)y * W + x];
            fputc((int)(c >> 16 & 255), f);
            fputc((int)(c >> 8 & 255), f);
            fputc((int)(c & 255), f);
        }
    fclose(f);
    fprintf(stderr, "wrote %s (%dx%d)\n", path, W, H);
}

int main(int argc, char **argv) {
    int w = 1280, h = 720;
    int bench = 0;
    int shot_frames = 300;
    int bench_frames = 120;
    const char *shot = NULL;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--width") && i + 1 < argc) w = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--height") && i + 1 < argc) h = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--bench")) bench = 1;
        else if (!strcmp(argv[i], "--frames") && i + 1 < argc) bench_frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--shot") && i + 1 < argc) shot = argv[++i];
        else if (!strcmp(argv[i], "--shot-frames") && i + 1 < argc) shot_frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--metal-test")) return mac_metal_selftest();
        else if (!strcmp(argv[i], "--metal")) setenv("GTA6_METAL", "1", 1);
        else if (!strcmp(argv[i], "--no-metal")) unsetenv("GTA6_METAL");
        else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
            printf("usage: %s [--width N] [--height N] [--bench] [--frames N]\n"
                   "          [--shot out.ppm] [--shot-frames N] [--metal-test]\n"
                   "          [--metal | --no-metal]\n"
                   "  GTA6_METAL=1       present through a CAMetalLayer\n"
                   "  GTA6_METAL_LOG=1   log Metal frame counts\n"
                   "  GTA6_PRESENT_LOG=1 log average present time\n"
                   "  GTA6_EXIT_AFTER=N  quit the window after N seconds\n", argv[0]);
            return 0;
        }
    }
    if (w < 320) w = 320;
    if (h < 240) h = 240;

    game_boot(w, h);

    if (bench || shot) {
        for (int i = 0; i < shot_frames; i++) { refresh_input(); step(); }

        if (bench) {
            for (int i = 0; i < 10; i++) { refresh_input(); step(); draw_world(); smooth_edges(); draw_hud(); }
            double t0 = now_seconds();
            for (int i = 0; i < bench_frames; i++) {
                refresh_input();
                step();
                draw_world();
                smooth_edges();
                draw_hud();
            }
            double t1 = now_seconds();
            double ms = (t1 - t0) * 1000.0 / bench_frames;
            printf("%dx%d: %.2f ms/frame, %.1f fps (%d threads)\n",
                   W, H, ms, 1000.0 / ms, nwork);
        }
        if (shot) {
            draw_world();
            smooth_edges();
            draw_hud();
            save_ppm(shot);
        }
        return 0;
    }

    if (mac_window_open(w, h, "GTA6 UEFI")) {
        fprintf(stderr, "could not open window\n");
        return 1;
    }
    mac_window_run();
    mac_window_close();
    return 0;
}
