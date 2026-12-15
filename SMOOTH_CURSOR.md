# Native Smooth Cursor for Ghostty

A first-class, native GPU-accelerated smooth cursor subsystem built directly into Ghostty's renderer — no external GLSL shaders, no `cursor-opacity = 0` workarounds, and **0% idle GPU usage**.

## Why Native Instead of a Post-Process GLSL Shader?

| Capability | Official Default | Official + GLSL Post-Process Shader | This Fork (Native SDF Metal + DisplayLink) |
| --- | --- | --- | --- |
| **Motion smoothness** | Instant discrete jump | Single-step ease-out between `iPreviousCursor` and `iCurrentCursor` | Continuous 4D exponential damper driven by hardware `CVDisplayLink` |
| **Block cursor text readability** | Crisp inverted glyph | **Obscures/blots out character underneath** (post-process runs after text rasterization) | **Per-pixel SDF inverted glyph** (drawn *before* `cell_text`, live SDF inversion per fragment — crisp even on ligatures and mid-glide) |
| **Fast key-hold / rapid typing** | Discrete steps | Resets animation timer `t = 0` on every keystroke (< 60ms repeats micro-stutter) | Never resets mid-flight; auto-boosts stiffness (`1.55x`) on rapid keystrokes (< 95ms) |
| **Modal shape morphing (`block ↔ bar`, ASCII ↔ CJK)** | Instant switch | Linearly mixes rect over already-rendered text | Smooth 4D `(x, y, w, h)` + RGBA morphing; stays behind text while shrinking `block → bar` |
| **Idle GPU / battery usage** | **0%** | **Continuous 60–120fps full-screen shader redraws** while `custom-shader-animation = true` | **0% idle CPU & GPU** — stops `CVDisplayLink` the exact frame error drops `<= 0.25px` |
| **Transparency / Blur / Display P3** | Native | Extra offscreen texture pass (+1 frame overhead), blend edge artifacts | Single main render pass, zero extra copies, native Display P3 + linear blending |
| **Setup** | Out of the box | Manual `.glsl` file + `cursor-opacity = 0` + `custom-shader-animation = true` | **Zero config** — enabled out of the box, hot-reloadable via `⌘+Shift+,` |

> **Prebuilt macOS App (`Ghostty.app`)**: Download the Apple Silicon release from the [Releases page](https://github.com/luckfunc/ghostty/releases/tag/smooth-cursor-v1).

---

## Configuration

All options are first-class entries in `config.ghostty` and support live hot-reload (`⌘+Shift+,`):

```ini
# Enable/disable native GPU smooth cursor (default: true in this fork)
# Automatically yields if `custom-shader` is configured.
cursor-smooth = true

# Exponential damping stiffness in 1/s (range: 5.0 .. 120.0, default: 30.0)
# Lower = softer glide (e.g. 22), Higher = snappier feel (e.g. 40)
cursor-smooth-speed = 30.0

# Optional soft motion trail intensity (range: 0.0 .. 1.0, default: 0.0)
# 0.0 = pure crisp VS Code-style rigid glide with zero smear
cursor-smooth-trail = 0.0

# Analytical SDF rounded corner radius in physical pixels (range: 0.0 .. 10.0, default: 1.5)
# Set to 0 for razor-sharp rectangular edges
cursor-corner-radius = 1.5
```

---

## Architecture Overview

1. **Config (`src/config/Config.zig`)** — Adds the 4 hot-reloadable options above and propagates them through `DerivedConfig`.
2. **Physics Engine (`src/renderer/smooth_cursor.zig`)** — Standalone, unit-tested 4D exponential damper tracking `(x, y, w, h)` and RGBA color with:
   - Frame-rate-independent `alpha = 1 - exp(-lambda * dt)` (automatically matches 60Hz, 120Hz ProMotion, or 144Hz+ displays via `CVDisplayLink`);
   - Rapid-keystroke stiffness boost (`< 95ms` interval → `1.55x`) without resetting in-flight position;
   - Clean snapping on first frame, window resize, font zoom, visibility/focus changes, viewport scroll anchoring (`shiftY`), and state preservation/resume across blink-off or `DECTCEM` hide/show;
   - Per-pixel analytical SDF block-cursor text inversion directly in `cell_text_fragment` (Metal & OpenGL) for ligature-accurate, zero-flicker inversion even mid-glide.
3. **First-Class Analytical SDF GPU Pipeline (`src/renderer/shaders/shaders.metal`, `src/renderer/metal/shaders.zig`, plus OpenGL GLSL parity in `src/renderer/shaders/glsl/cursor.{v,f}.glsl`)**:
   - Dedicated `cursor` pipeline rendering 1 quad (or 2 when optional trail is enabled) per frame with sub-pixel analytical rounded-box SDF anti-aliasing;
   - Supports `.block`, `.bar`, `.underline`, and `.block_hollow` natively (while `.lock` password cursor cleanly falls back to the font atlas);
   - Exact pixel-metric parity with `adjust-cursor-thickness` and `adjust-cursor-height`.
4. **Renderer Integration (`src/renderer/generic.zig`)** — Draws solid/shrinking blocks *before* `cell_text` and bars/underlines/hollow blocks *after* `cell_text`, hooks `animationWake()` / `syncDisplayLink()` for 0% idle power, and automatically yields when `custom-shader` is active.

---

## Building on macOS (Apple Silicon)

```sh
# Run smooth cursor physics unit tests
zig build test -Dtest-filter=smooth_cursor

# Build native ReleaseFast macOS app bundle -> zig-out/Ghostty.app
zig build -Doptimize=ReleaseFast -Dxcframework-target=native -Dstrip=true
```
