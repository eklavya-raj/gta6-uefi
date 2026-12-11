# GTA6 UEFI — native macOS build

This folder contains the Cocoa wrapper that runs the game as a normal Mac app,
without UEFI or QEMU.

## Does this build use Metal?

The game is still a **CPU software renderer**, but it now has an optional Metal
**presentation** path.

- `frame.c` / `world.c` write every pixel into an RGBA framebuffer (`fb`).
- By default `mac_window.m` wraps that buffer in a `CGImage` and presents it
  with `CGContextDrawImage` inside `-drawRect:`.
- With `GTA6_METAL=1` (or `--metal`), it uploads the framebuffer to a
  `CAMetalLayer` texture and blits it to the drawable instead. Uploads are
  triple-buffered and non-blocking.
- **No GPU rasterization yet.** Geometry, the z-buffer and lighting still run
  on the CPU. Moving the renderer in `frame.c` / `world.c` to Metal shaders is
  the change that would actually make the GPU do the work.

Verified on this Mac (`Apple M4`, Metal 4):

```sh
$ ./GTA6.app/Contents/MacOS/gta6 --metal-test
Metal device: Apple M4
Unified memory: yes
Metal blit test: PASS
```

Windowed comparison at 1280x720 (same CPU rendering, 8 second runs):

| Present path | CPU present time | Window FPS |
| --- | --- | --- |
| CoreGraphics (`CGImage`) | ~0.3 ms | ~48 fps |
| Metal (`CAMetalLayer`) | ~0.6 ms | ~55 fps |

The `CGImage` call returns before compositing, so its CPU time is not directly
comparable; end-to-end FPS is the useful number. Metal presentation is a small
win here because the frame is CPU-bound. A real speed-up requires porting the
rasterizer, not just the presentation.

### Headless CPU benchmark

| Resolution | Time per frame | FPS |
| --- | --- | --- |
| 1280x720 | ~11.5 ms | ~87 fps |
| 1920x1080 | ~41.9 ms | ~24 fps |

```sh
./GTA6.app/Contents/MacOS/gta6 --bench
./GTA6.app/Contents/MacOS/gta6 --bench --width 1920 --height 1080 --frames 60
```

## Build and run

Requires Xcode Command Line Tools. The default architecture is the host
(`ARCH=$(uname -m)`), i.e. arm64 on Apple Silicon.

```sh
sh mac/build.sh      # builds GTA6.app
open GTA6.app        # launches the game
```

Useful command-line flags:

```sh
./GTA6.app/Contents/MacOS/gta6 --help
./GTA6.app/Contents/MacOS/gta6 --width 1280 --height 720
./GTA6.app/Contents/MacOS/gta6 --shot frame.ppm --shot-frames 300

# Metal presentation (CoreGraphics is still the default)
GTA6_METAL=1 ./GTA6.app/Contents/MacOS/gta6
open GTA6.app --args --metal

# diagnostics
./GTA6.app/Contents/MacOS/gta6 --metal-test
GTA6_METAL=1 GTA6_METAL_LOG=1 GTA6_PRESENT_LOG=1 GTA6_EXIT_AFTER=8 \
    ./GTA6.app/Contents/MacOS/gta6
```

## Keyboard and mouse tutorial

Keys are read from the macOS virtual keycodes, so the layout below is for a
standard US/ANSI keyboard. `WASD` and the arrow keys both work.

### Driving (in a car or boat)

| Key | Action |
| --- | --- |
| `W` / `↑` | Accelerate |
| `S` / `↓` | Brake, then reverse |
| `A` / `←` | Steer left |
| `D` / `→` | Steer right |
| `Space` | Handbrake |
| `Enter` / `Return` / keypad `Enter` / `F` | Get out (only when nearly stopped) |

### On foot

| Key | Action |
| --- | --- |
| `W` / `↑` | Walk forward |
| `S` / `↓` | Walk backward |
| `A` / `←` | Turn left |
| `D` / `→` | Turn right |
| Mouse move | Look around (free camera; the character keeps its own facing) |
| `Enter` / `F` | Enter the nearest car or boat |

To steal a moving car, walk up to it and press `Enter`; the driver is pulled
out. Boats can only be exited near land (`GET CLOSER TO LAND`).

### Combat

Aiming follows the **character's facing**, so turn with `A` / `D` to aim.

| Key | Action |
| --- | --- |
| Left mouse button | Punch (fists) / shoot (gun) |
| `Ctrl` (hold) | Shoot |
| `X` | Fire (tap) |
| `1` | Fists |
| `2` | Pistol |
| `3` | SMG (after picking one up) |

You start with a pistol and 60 rounds. Ammo pickups refill the pistol and SMG.

### Dev mode / cheats

Press `~` (the grave/tilde key) to open the dev overlay. The game keeps running
underneath, so time changes and spawned cars are visible immediately.

| Key | Action |
| --- | --- |
| `~` | Open / close dev mode |
| `↑` / `↓` | Select a row |
| `←` / `→` | Change time of day (±10 min) or cycle clock speed |
| `Enter` | Toggle / confirm the selected row |

| Row | What it does |
| --- | --- |
| `TIME OF DAY` | Jump the in-game clock to any hour |
| `TIME SPEED` | 1x, 2x, 5x, 10x or 60x game time |
| `PAUSE CLOCK` | Freeze time at the current moment |
| `FAST WALK` | 3.2x on-foot movement speed |
| `SPAM VEHICLES` | Keep dropping parked cars around you |
| `SPAWN VEHICLE` | Spawn one car next to you |

### Map

| Key | Action |
| --- | --- |
| `M` | Open / close the full-screen map |
| Left-drag | Pan the map |
| Scroll wheel | Zoom in / out at the cursor |
| Left click (without dragging) | Set a waypoint |
| Right click | Clear the waypoint / GPS |
| `WASD` / arrow keys | Pan the map |
| `Esc` | Close the map |

### Taxi jobs

| Key | Action |
| --- | --- |
| `J` | Start / end a taxi job while driving a taxi |

Pick up the fare, then follow the GPS to the drop-off. Press `J` again to end
the job early.

### Window and app

| Key | Action |
| --- | --- |
| `Ctrl` + `Cmd` + `F` | Toggle full screen |
| `Cmd` + `Q` | Quit |
| Close the window | Quit |

While the game window is focused the pointer is captured and hidden so the
mouse can be used for camera look. To get the cursor back, switch to another
app (`Cmd` + `Tab`); focus loss releases the mouse. `Esc` does **not** release
it — it only closes the map.
