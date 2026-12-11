# GTA6 UEFI — native macOS build

This folder contains the Cocoa wrapper that runs the game as a normal Mac app,
without UEFI or QEMU.

## Does this build use Metal?

**No.** It runs natively on a Mac, but it does not use Metal.

What the current `GTA6.app` actually does:

- The executable is a `Mach-O 64-bit arm64` binary linked against **Cocoa** and
  **CoreGraphics** only (`otool -L` shows no Metal, MetalKit or QuartzCore).
- The game is a **software renderer**: `frame.c` / `world.c` write every pixel
  into an RGBA framebuffer (`fb`).
- `mac_window.m` wraps that buffer in a `CGImage` and presents it with
  `CGContextDrawImage` inside `-drawRect:`. There is no `MTLDevice`,
  `MTLCommandQueue` or `CAMetalLayer` anywhere in the source.

So the Mac's GPU is not doing the rendering — the CPU is.

Your machine *does* support Metal:

```
Chipset Model: Apple M4
Metal Support: Metal 4
```

The hardware is Metal-capable; this build simply never asks for a Metal device.
A Metal port would mean replacing the `CGImage` presentation with a
`CAMetalLayer` + `MTLTexture` blit, and (for a real speed-up) moving the
rasterizer in `frame.c` / `world.c` to Metal shaders. Just uploading the CPU
framebuffer to a texture each frame would speed up *presentation* only, not the
CPU rasterization, so the gain would be modest.

### Measured on this Mac (CPU rendering only)

| Resolution | Time per frame | FPS |
| --- | --- | --- |
| 1280x720 | ~11.5 ms | ~87 fps |
| 1920x1080 | ~41.9 ms | ~24 fps |

Run the same benchmark yourself with:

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

Useful command-line flags (same binary, no window):

```sh
./GTA6.app/Contents/MacOS/gta6 --help
./GTA6.app/Contents/MacOS/gta6 --width 1280 --height 720
./GTA6.app/Contents/MacOS/gta6 --shot frame.ppm --shot-frames 300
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
