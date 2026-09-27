# racket/draw on Skia

This branch (`skia`) adds a second backend to racket/draw: the Cairo and Pango calls that
draw-lib makes are served by Skia (libSkiaSharp 3.119.4's C API) instead of libcairo and
libpango. The drawing classes (`dc<%>`, `bitmap%`, `region%`, `dc-path%`, `record-dc%`,
gradients, fonts, ...) are **unchanged**; only the modules that bind the C libraries are
replaced. The goal is a racket/draw that runs where Cairo and Pango do not exist (iOS), with
the same results as the native backend elsewhere.

## Choosing the backend

The choice is made once per process, when racket/draw is first instantiated
(`draw-lib/racket/draw/unsafe/skia-config.rkt`):

* Skia when `(system-type 'os*)` is `'ios`, or when the environment variable
  `PLT_DRAW_BACKEND=skia` is set;
* the native Cairo/Pango backend otherwise (for now).

Compiled code does not depend on the choice: switching backends needs no recompilation.

Skia library lookup (`unsafe/skia.rkt`): `SKIA_LIB`; the `skia-lib-path` parameter of
`racket/draw/unsafe/skia-config` (set it before racket/draw is instantiated); next to the
executable, in an app bundle's `Frameworks` (`libSkiaSharp.framework/libSkiaSharp` on iOS,
`Contents/Frameworks` on macOS); the development tree `../skia-natipkgs/<os>-<arch>/`; finally
the system search path. `skia-font-directories` (same module) adds directories of .ttf/.otf
files as font families.

With the Skia backend, libcairo, libpango, glib, fontconfig, libpng and libjpeg are never
loaded (checked with `DYLD_PRINT_LIBRARIES=1 ... 2>&1 | grep -ci cairo` → 0, also for pict,
2htdp/image and plot programs).

## Design

`unsafe/cairo.rkt`, `pango.rkt`, `png.rkt` and `jpeg.rkt` keep their names and exports but
are now tiny selector modules. The original bodies moved, unmodified, to `*-native.rkt`
(`git mv`, so `git log --follow` works). The Skia implementations are `*-skia.rkt`.

* `unsafe/select.rkt` — `define-backend-selector`: at compile time it reads the native
  module's exports, **checks that the Skia module exports exactly the same names** (a compile
  error lists any difference), and defines each export from a `dynamic-require` of the chosen
  implementation (via `define-runtime-module-path-index`). Struct names used with
  `struct-out` (`cairo_matrix_t`, `PangoItem`, ...) get struct-info over the selected
  constructors and accessors. Both implementations are declared only at compile time and
  recorded as dependencies with `register-external-module`; the compiled selector requires
  neither, so at run time the unselected implementation is not loaded and need not even exist
  (verified by deleting the `*-native.rkt` files and their `.zo`s and running under Skia).
* `unsafe/skia.rkt` — the FFI subset of the SkiaSharp C API that the shim needs.
* `unsafe/cairo-skia.rkt` — the Cairo API over Skia:
  * `cairo_t`, surfaces, patterns and font options are Racket structs that are also
    cpointers (`prop:cpointer` to a small block tagged `cairo_t`, `cairo_surface_t`, ...), so
    `cpointer?`, `ptr-equal?` and `_cairo_t`-typed FFI arguments keep working. A cpointer to
    a surface (e.g. from `cast`, as in `make-handle-brush`) is mapped back through a registry.
  * Reference counting and the `allocator`/`deallocator`/`retainer` wrappers mirror
    Cairo's (e.g. `(cairo_surface_destroy s)` right after `(cairo_create s)` is fine).
  * The current path is kept in device space (points are transformed by the CTM when they are
    appended, as in Cairo); `cairo_copy_path` returns a real `cairo_path_t` in malloc'd memory
    in Cairo's layout (so `cairo-path->list` is shared code), mapped back to user space.
    Consecutive `move_to`s replace each other and `close_path` leaves an explicit `move_to`,
    as in Cairo. Arcs are split into Béziers with Cairo's segment-count rule.
  * The gstate (CTM, source and the CTM at `cairo_set_source`, line width/cap/join/miter,
    dash, fill rule, operator, antialias, clip, font options) is saved and restored by
    `cairo_save`/`cairo_restore`. Sources are locked to the user space in effect at
    `cairo_set_source`, as in Cairo.
  * The clip is a list of device-space paths; it is installed lazily on the target's Skia
    canvas right before drawing (so several `cairo_t`s can share a surface, and
    `cairo_reset_clip` is just an empty list: the canvas is restored to its base save count).
  * Fills draw the device path with an identity canvas matrix; strokes and text draw in user
    space with the canvas matrix set to the CTM, so pens transform as in Cairo. When the CTM
    only scales uniformly and translates (racket/draw's usual case, including a backing
    scale), strokes draw the device path with the pen scaled instead, and text under a pure
    translation draws without a canvas matrix; a fill or undashed stroke whose device path is
    a rectangle uses `drawRect` (see Performance).
  * Image surfaces are raster Skia surfaces over malloc'd **premultiplied BGRA** memory, which
    is Cairo's native-endian ARGB32 on little-endian machines; `cairo_image_surface_get_data`,
    `_stride`, `_width`, `_height`, `_format`, `flush` and `mark_dirty` behave as bitmap.rkt
    expects (it reads and writes the pixels directly). A8 and RGB24 are supported; sources are
    wrapped as `sk_image`s that share the pixels, made once per surface (copied when drawing a
    surface onto itself or into a recording). A bitmap drawn scaled again with the same scale,
    filter and sub-pixel phase reuses its scaled image (see Performance). Sizes over Cairo's
    32767 limit give an error status.
  * Patterns (solid, surface with matrix/extend/filter, linear, radial with color stops)
    become `sk_shader`s. `cairo_mask` treats the mask as coverage like Cairo (SOURCE and CLEAR
    lerp with the destination). Paints of a surface source are limited to the source's extent
    for operators where that is equivalent (as Cairo does); axis-aligned image sources use
    `drawImageRect`.
  * Recording surfaces use `sk_picture_recorder`, with ink extents tracked per operation;
    groups (`push_group`/`pop_group`) use offscreen surfaces of the target's kind.
  * PDF surfaces use `sk_document_create_pdf_from_stream` (text stays text; pages begin
    lazily). PS and SVG surfaces, and Win32/Xlib surfaces, raise `exn:fail:unsupported`.
  * "Quartz" surfaces (`cairo_quartz_surface_create`, used by `make-platform-bitmap` on
    Mac OS/iOS) are image surfaces that can also hand out a CoreGraphics bitmap context over
    their pixels, so racket/draw's CoreText emoji rendering works unchanged.
  * PNG streams (`cairo_image_surface_create_from_png_stream`,
    `cairo_surface_write_to_png_stream`) use Skia's codecs.
  * GPU surfaces (kind `'gpu`, see below) wrap a Skia GPU render target made by a platform.
* `unsafe/pango-skia.rkt` — the Pango API: font maps, families and faces (the platform font
  manager plus bundled fonts), font descriptions (`from_string`/`to_string` in Pango's
  syntax), contexts, attributes, single-line layouts, iterators and runs, metrics, coverage,
  and the `pango_cairo_*` drawing functions, which draw through the shim's `cairo_t` with its
  CTM and source. Runs carry real `PangoGlyphItem`/`PangoItem`/`PangoGlyphString` memory, so
  dc.rkt's per-character layout cache, its glyph-string fast path
  (`pango_cairo_show_glyph_string`) and `pango_layout_get_unknown_glyphs_count` work as
  written. Glyphs are placed like Cairo's image backend (whole device pixels under
  axis-aligned transformations).
* `unsafe/png-skia.rkt`, `unsafe/jpeg-skia.rkt` — the reader/writer interfaces that bitmap.rkt
  uses, over Skia codecs (libpng/libjpeg are not available on iOS). 1-bit grayscale PNGs are
  read as black-and-white bitmaps and written by a small PNG writer (Skia cannot write 1-bit).
* `fonts/` — Inter (Regular, Medium, SemiBold, Bold; SIL OFL 1.1, see `fonts/OFL.txt`), the
  last-resort face when no requested or alias family exists.

### GPU surfaces (`unsafe/skia-gpu.rkt`)

For platforms that show racket/draw drawing on screen (racket/gui's `wx/skia` windows on
Metal, macOS and iOS), a cairo surface can wrap a Skia **GPU** (Ganesh) surface. The
platform owns the device and makes the `GrDirectContext` (`make-metal-context` from an
`id<MTLDevice>` and command queue, or an existing context such as the iOS host's);
`make-gpu-bitmap` then gives a `bitmap%` subclass (an "alternate" bitmap like
`quartz-bitmap%`) over a GPU render target. `bitmap%` itself never makes GPU surfaces: every
bitmap a program creates stays a CPU raster, and so does everything that reads pixels.

* Drawing (`make-dc`, every `cairo_*` drawing call, text) works on a GPU surface as on an image
  surface; the canvas records GPU work, sent by `gpu-flush!` (the platform does it when it
  presents a frame).
* A CPU image drawn into a GPU surface (e.g. a canvas's backing bitmap composited into a
  window) is uploaded when the work is flushed, so it is copied first; only the part inside the
  clip is copied and uploaded (a typing repaint uploads a few lines, not the whole canvas).
* A GPU surface drawn into a GPU surface of the same context is a texture snapshot (no copy
  through the CPU); drawn into anything else (a CPU bitmap, a recording, PDF) it is **read
  back**: `sk_surface_read_pixels` into a CPU copy that is cached until the surface is drawn to
  again. So `get-argb-pixels`, `save-file` and drawing the bitmap into a CPU bitmap work (as for
  any alternate bitmap, through `call-with-alt-bitmap`), at the cost of a readback;
  `gpu-readback-stats` counts them (number, total ms, bytes). `cairo_image_surface_get_data*`
  returns `#f` for a GPU surface, `cairo_image_surface_get_data` a read-back copy.
* `call-with-gpu-bitmap-clip` is for repainting part of a retained GPU frame: Ganesh drops a
  clip that contains a draw's bounds, and its analytic anti-aliasing of rounded-rectangle
  corners touches a pixel just outside those bounds, which would be painted again on every
  partial repaint (and drift toward the fill color). So the ring of 2 pixels around the
  rectangle is copied on the GPU before the repaint and copied back after it (SRC, nearest,
  integer offsets: exact). Measured alternatives: a clip Ganesh cannot prove redundant (a
  second contour outside the surface) also works, but Ganesh applies it with a stencil
  buffer attached to the frame; an anti-aliased such clip, or a `saveLayer` bounded to the
  rectangle, changes the rasterization inside the rectangle, so a partial repaint no longer
  equals a full one.
* The GPU entry points of libSkiaSharp are looked up optionally (`skia.rkt`): without them
  `gpu-supported?` is `#f` and platforms stay on the CPU.
* One context has one user at a time: Racket CS runs a place's threads on one OS thread, so
  all use from one place is serialized; a platform must not use a context from two places.
* Ganesh has GL, Vulkan and Direct3D back ends too; only Metal contexts are made here (Linux
  and Windows would use `gr_direct_context_make_gl`/`_vulkan` — future work).

Measured on an M5 (a 120×80 scene at scale 2: rectangles, a line, text, a bitmap): the GPU
frame equals the CPU frame except in 2 of 153,600 bytes (> 40 levels apart). A 900×700
(1800×1400 px) scene of 1500 rectangles with 1500 brushes costs about the same on the GPU as
on the CPU (11.1 vs 11.3 ms per frame, the shim's per-call work dominates); 150 texts
0.9 vs 1.1 ms.

### Fonts and families

racket/draw's font-name directory is unchanged, so the symbolic families resolve to the same
names as with Pango (`'default` → "Lucida Grande" on Mac OS, `'modern` → "Courier New",
`'roman` → "Serif", `'swiss`/`'decorative` → "Helvetica", `'script` → "Apple Chancery,
Italic", `'symbol` → "Symbol"). A family list is resolved by exact name through the platform
font manager, then through aliases: "Serif" → Times, Times New Roman, DejaVu Serif, ...;
"Sans" → Helvetica, Arial, DejaVu Sans, ..., Inter; "Monospace" (and "Courier New"/"Courier"
when missing) → **Menlo**, SF Mono, Monaco, Courier New, Courier, DejaVu Sans Mono, ...;
"Lucida Grande" (absent on iOS) → Helvetica Neue, Helvetica, ...; "Apple Chancery" → Snell
Roundhand, Zapfino, ...; then Helvetica/Arial/..., then the bundled Inter. So `'modern` is
always monospace: Courier New where it exists (Mac OS and iOS ship it, matching the native
backend's metrics), otherwise Menlo or another system monospace. No monospace font is bundled.
Missing italics are synthesized by skewing (as Pango's CoreText backend does); missing bold is
synthesized only for bundled fonts. Characters missing from the font use the platform's
per-character fallback (`sk_fontmgr_match_family_style_character`), so CJK, Greek, symbols
and emoji render; only characters no font covers count as unknown glyphs.

Metrics follow Pango 1.42's CoreText backend (the Pango in Racket 9.3's Mac build): advances,
ascent and descent are not rounded (racket/draw rounds widths itself for `'aligned` hinting),
and the ascent/descent of `pango_font_get_metrics` are divided by the context's vertical
scale, which racket/draw's `get-font-metric` compensates for. That compensation depends on the
platform and on `pango_version`: the shim reports 1.42 on Mac OS and iOS (verified, including
`dc.rkt`'s backing-scale test) and 1.50.10 elsewhere, where it also scales
`approximate_char_width` by the context's horizontal scale as newer Pango does (not verified
on Linux yet).

## Linux (Unix) specifics

Verified in the `racket-skia-bench` image (Debian bookworm, arm64, Cairo 1.16 +
Pango 1.50 + FreeType, fonts-dejavu; `racket-skia/bench-linux`), 2026-09-25:

* Glyph advances are rounded to whole device pixels, as Pango >= 1.44 does
  (`round_glyph_positions`), in layouts and in the approximate char width; with
  hinted metrics (racket/draw's `'aligned` hinting) ascent and descent are
  rounded up to whole device pixels, as cairo-ft does. `get-char-height` at
  12/9/24 pt is now 19/15/38 like the native backend (was 18.625/13.969/37.25).
* `'script` ("Chancery") falls back to the sans list, which is what fontconfig
  gives Pango; an unknown family takes fontconfig's substitute before the
  built-in last resort.
* skia-compare on Linux, native vs Skia, mean |diff| and pixels > 64: text
  14.43/10.36% -> 3.60/0.00%, text-styles 22.08/16.76% -> 4.57/0.00%,
  text-transformed 5.18/5.08% -> 2.43/2.02%, text-path 3.09/3.30% -> 1.60/1.64%;
  text extents: worst width 12.5% -> 1.32%, worst height 6.9% -> 0%. What
  remains is rasterization (FreeType with fontconfig's `hintslight` vs Skia), so
  the text scenes have wider tolerances on Unix. macOS results are unchanged.
* Resolving the symbolic families: missing families are remembered (fontconfig
  matches cost ~0.5 ms each): 6 families after the first 16 -> 12 ms (Pango: 2 ms).
* Not done: glyph hinting follows fontconfig's `hintstyle` (the shim uses
  Skia's slight hinting everywhere).

## Limits

* **No shaping**: libSkiaSharp has no HarfBuzz, so each code point maps to one glyph. No
  kerning, ligatures, complex-script shaping (Arabic, Indic, ...) or bidi reordering, even in
  `draw-text`'s combine mode. (The native backend's default per-character mode does not
  shape either.) Font feature settings are accepted and ignored.
* Layouts are single lines (racket/draw never asks for more).
* `get-face-list` lists the platform font manager's families; the `#:all-variants?` names
  come from the font manager's style names and differ in detail from Pango's.
* `get-char-width` is the average advance of Pango's sample sentence at the font's size.
  (The native Pango 1.42 build returns the same value for all sizes of a family — a caching
  quirk that is not replicated.)
* PostScript and SVG output (`post-script-dc%`, `svg-dc%`) are not available; PDF output is.
* `cairo_copy_clip_rectangle_list` reports "not representable" (status -1), like the
  binding's fallback for old Cairos; `cairo_show_glyphs` (Cairo's toy text API, unused by
  racket/draw) draws nothing.
* `cairo_push_group`/`cairo_pop_group` are implemented (offscreen surfaces; the popped
  pattern's matrix is the CTM, as in Cairo) but racket/draw itself does not use them.
* Unbounded Cairo operators (IN, OUT, DEST_IN, DEST_ATOP) are applied with Skia's bounded
  semantics except for masks with SOURCE/CLEAR; SATURATE is approximated by ADD.
* Recording-surface ink extents use path/stroke bounds and, for text, advance boxes.
* PNG gamma chunks are ignored; 16-bit PNGs are reduced to 8 bits.
* Surfaces created by libcairo (foreign `cairo_surface_t` pointers) are rejected with a clear
  error.
* Emoji use CoreText and so render only on Mac OS and iOS (as with the native backend).
* Scaled bitmap drawing: the first draw of a bitmap at a given scale and sub-pixel phase
  goes through Skia's software sampling, ~3x slower per pixel than pixman (bilinear);
  repeated draws reuse the scaled image (see Performance). With nearest sampling
  ('unsmoothed), the first (direct) draw and the reused ones can differ by one source row or
  column where float rounding lands on a sample boundary (0.12% of the pixels of a test
  scene). A reused entry keeps a copy of the source's pixels and the scaled image (at most
  128 entries / 32 MB in all, sources up to 4 MB, results up to 1M pixels); the per-source
  state lives in the source surface and goes away with it.

## Upstream files touched

Only these existing upstream files differ from upstream (`efefd7c`):

| file | change |
| --- | --- |
| `draw-lib/racket/draw/unsafe/cairo.rkt` | body moved to `cairo-native.rkt` (unchanged); now a 25-line selector |
| `draw-lib/racket/draw/unsafe/pango.rkt` | body moved to `pango-native.rkt` (unchanged); now a selector |
| `draw-lib/racket/draw/unsafe/png.rkt` | body moved to `png-native.rkt` (unchanged); now a selector |
| `draw-lib/racket/draw/unsafe/jpeg.rkt` | body moved to `jpeg-native.rkt` (unchanged); now a selector |

`dc.rkt`, `bitmap.rkt`, `bitmap-dc.rkt`, `region.rkt`, `record-dc.rkt`, `dc-path.rkt`,
`gradient.rkt`, `font.rkt`, `font-dir.rkt`, `emoji.rkt`, `brush.rkt`, `cairo-lib.rkt`,
`glib.rkt`, `libs.rkt` and all other upstream files are unchanged. New files:
`unsafe/{select,skia-config,skia,cairo-skia,pango-skia,png-skia,jpeg-skia,skia-gpu}.rkt`, `fonts/*`,
`draw-test/tests/racket/draw/skia-compare.rkt`, `draw-test/tests/racket/draw/skia-perf.rkt`,
and this file.

## Tests

Development Racket: `skiaracket/racket-dev` (Racket 9.3 with draw-lib linked to this repo).
After editing, `racket-dev/bin/raco setup -D -l racket/draw`.

```sh
cd racket-draw
../racket-dev/bin/raco test draw-test/tests/racket/draw                       # native
PLT_DRAW_BACKEND=skia ../racket-dev/bin/raco test draw-test/tests/racket/draw # Skia
../racket-dev/bin/racket draw-test/tests/racket/draw/skia-compare.rkt         # both, compared
SKIA_COMPARE_KEEP=/tmp/cmp ../racket-dev/bin/racket draw-test/tests/racket/draw/skia-compare.rkt  # keep PNGs
```

Results on macOS 15, Apple silicon (2026-09-25):

* native: all 17 files pass (dc.rkt: 1386/1386; 44 rackunit checks in the others).
* Skia: 15 of 17 files pass (dc.rkt: 1386/1386, including bitmaps, regions, clipping,
  text extents, record-dc and ink extents, PNG/JPEG/BMP/GIF round trips, the font-maps test
  that measures in a place). The two failures are **inherently Cairo-specific**:
  * `unsafe-draw.rkt` creates a surface with libcairo directly (`cairo-lib`) and passes the raw
    pointer to `make-handle-brush`; a Skia racket/draw cannot use a libcairo surface.
  * `draw.rkt` is the interactive GUI test and requires `unsafe-draw.rkt` (and, as a GUI
    test, also needs the Skia racket/gui platform).
* `skia-compare.rkt` renders 13 scenes (shapes, smoothed shapes, pens/caps/joins/dashes,
  hatched and alpha brushes, linear/radial gradients, region clipping, transformations, text at
  several sizes, text styles/families/underline, rotated/solid-background/scaled text, bitmaps
  with alpha/masks/`draw-bitmap-section` with scaling, `dc-path` with arcs and rounded
  rectangles, text outlines) with both backends. Mean absolute difference per channel
  (0–255) and share of pixels differing by more than 64 in some channel:

  | scene | mean | pixels > 64 |
  | --- | --- | --- |
  | shapes | 0.135 | 0.11% |
  | shapes-smoothed | 0.265 | 0.01% |
  | pens | 0.595 | 0.34% |
  | brushes | 0.185 | 0.11% |
  | gradients | 0.191 | 0.08% |
  | clipping | 0.098 | 0.00% |
  | transforms | 0.096 | 0.07% |
  | text | 0.581 | 0.02% |
  | text-styles | 3.815 | 2.71% |
  | text-transformed | 0.880 | 0.80% |
  | bitmaps | 0.271 | 0.25% |
  | paths-arcs | 0.525 | 0.02% |
  | text-path | 0.466 | 0.30% |

  Text extents (9 fonts × 6 strings × per-character/combined = 108 measurements): worst
  width difference 1.52%, heights identical. `get-char-height` identical; `get-char-width`
  identical at 12pt (see Limits for other sizes).
* Real programs rendered headless with `PLT_DRAW_BACKEND=skia` and compared by eye with the
  native output: picts (`standard-fish`, `jack-o-lantern`, `face`, `cloud`, `filled-flash`,
  text picts in several families, rotated text), a 2htdp/image scene, `plot/no-gui` 2D (lines,
  dashed lines, points, legend) and 3D surface plots, emoji and CJK text, and a two-page PDF.
  All match the native rendering closely; Cairo is not loaded.

Performance: see the Performance section below.

## Performance

Issue #3 (milestone "Skia performance"): re-profile everything, including racket/gui's render
thread, and add Skia-native fast paths only in the shim and only where a profile shows the
time. `dc.rkt`, `bitmap.rkt` and the other upstream files are unchanged.

### Method

* Workloads: `draw-test/tests/racket/draw/skia-perf.rkt` (racket/draw micro-benchmarks,
  pict/2htdp/plot scenes, and — loading racket/gui dynamically — a guibench-style canvas,
  typing into a `text%` and paging through a 400-line editor). Final tables: headless
  (`PLT_SKIA_HOST=headless`): live windows took the user's focus.
* Times are **process CPU ms** (`CLOCK_PROCESS_CPUTIME_ID`), not wall time: the machine
  (Apple M5, macOS) ran unrelated jobs at load averages of 15–70 during this work, which made
  wall-clock numbers (guibench, the old table) unreproducible. `--compare N` runs the
  variants as alternating subprocesses N times; tables give the **minimum** (the least
  disturbed run). Absolute values are only comparable within one table.
* **skia-before** is the shim as of `609a1c4` (before this work), loaded from a compiled
  root: its `.zo` files for `unsafe/{cairo,pango,png,jpeg}-skia.rkt` and `skia.rkt` in a
  scratch directory (touched to be newer than the sources) and
  `PLTCOMPILEDROOTS=<dir>:same`. Same process, same inputs, only the shim differs.
* Racket-level profiles: profile-lib cannot sample inside `dc.rkt`'s atomic `with-cr`
  sections, so all shim time used to show up as `dc.rkt` self time (the earlier "draw-text
  15% self"). For profiling only, a copy of `dc.rkt` whose `with-cr*` does not enter atomic
  mode was compiled into another scratch compiled root (the checkout was not touched).
  racket/gui profiles use `profile/sampler` on the main thread **and** a custodian that owns
  the frame, so the eventspace handler and the skia platform's render thread are sampled.
* Native time: macOS `sample` on the same workloads in a loop, classified by the module at
  the top of the stack (libSkiaSharp, Racket code, the Racket runtime's C code — mostly GC —,
  malloc).
* FFI crossing: a Skia call through Racket CS's FFI costs 10–20 ns (`sk_paint_set_color` 10,
  `sk_path_line_to` 18); a struct argument allocated per call (`make-sk_rect`) 40, an
  `sk_matrix44` 77.

### Where the time goes

Share of CPU time by layer (Racket-level shares from the non-atomic profiles; native shares
from `sample`), **before** the changes below; "shim" = `cairo-skia.rkt`/`pango-skia.rkt`
Racket code, FFI calls included (they are 10–20 ns each and not separable in the profile).

| workload | wxme/snips | racket/class + contracts | dc.rkt | other racket/draw | shim | native Skia | platform wx/skia+common | GC/runtime C |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| typing into `text%` (headless, all threads) | 28% | 29% | 15% | 9% | 8% | ~3% | 6% | ~6% |
| paging a 400-line editor (headless) | 17% | 16% | 26% | 12% | 18% | ~45%* | 2% | ~5% |
| canvas: 1500 rects + 150 texts (headless) | – | 36% | 12% | 16% | 25% | ~6% (+10% malloc) | 1% | ~4% |
| 5000 `draw-rectangle`s (racket/draw) | – | ~45% | ~10% | ~5% | ~40% | 10% (+15% malloc) | – | 3% |
| 2000 per-char `draw-text` | – | 6% | ~50% | 11% (`emoji?`) | 21% | 43%* | – | 6% |
| scaled `draw-bitmap`, 400x300 `draw-bitmap` | – | – | – | – | <2% | 99% | – | <1% |
| PNG read 800x600 | – | – | – | 26% (`install-bytes-rows`) | 63% (`create-png-reader`) | 4% | – | – |

\* `sample` and the Racket profiler measure different things (native vs. Racket frames);
where Skia's share is large the Racket shares are of the remaining time. The render thread
itself is cheap: rendering the view tree and presenting is 1–3.5% (`wx/skia`), the IOSurface
copy ~1%; there is no platform hot spot. Most of the GUI time is upstream code (wxme,
racket/class dispatch, `dc.rkt`), identical on both backends.

### What changed (each measured before/after)

| change (commit) | why (profile) | effect (CPU ms, this machine) |
| --- | --- | --- |
| rectangles through `sk_canvas_draw_rect` when the device path is a rectangle (fills and undashed strokes) | `drawPath` of a 30x20 AA rect costs 568 ns in Skia, `drawRect` 269; strokes 596 vs 217 | rects 41 → 29 (native 27) |
| strokes in device space with the pen scaled when the CTM is a uniform scale + translation (no path clone/transform/canvas matrix) | stroke was 1.6–2.0 µs per rect vs 0.74 in Cairo | lines 36 → 28, dashes 179 → 133 |
| glyph runs written straight into the text blob (`alloc_run_pos_h`), no intermediate lists, no per-draw font edging change, no canvas matrix under a translation; one blob builder per context | per-char text: glyph list building and `reverse` ~15% | per-char text 14.6 → 8.9 (native 8.0); varied 22 → 14 |
| solid source changed in place when only the gstate holds it; flonum `argb`; scratch `sk_rect`/`sk_matrix44` per context | `set-source-color!`, `argb`, `make-sk_matrix44` in every profile | a few % everywhere |
| one shared `sk_image` per image surface instead of a pixmap+image per draw | per-draw wrapping visible in `draw-bitmap` | bitmap-64 38 → 27 (native 34) |
| **scaled images reused**: a bitmap drawn scaled again with the same scale/filter/AA/phase composites a cached scaled copy 1:1, valid while the source's pixels equal a copy (memcmp) | Skia bilinear ~4.7 ns/px vs pixman ~1.4 (99% native Skia) | scaled 49 → 20 (native 29); **scaled smoothed 139 → 21 (native 42)** |
| translate/scale/rotate by 0/1/0 skip the matrix arithmetic | racket/draw resets the matrix on every clip/transform | small |
| PNG reading: fixnum/unsafe compositing loop instead of generic arithmetic + `list-ref` per channel | `create-png-reader` 63% self | png-read 228 → 74 (native 71) |

### Before / after

Measured 2026-09-25: `racket skia-perf.rkt --compare 5 -r 5` (draw) and `--compare 5 -r 3`
(racket/gui, headless host); process CPU ms, minimum of 5 rounds.

| workload | native (Cairo/Pango) | skia-before | skia |
| --- | --- | --- | --- |
| text-per-char-2000 | 8.0 | 14.6 | 8.9 |
| text-combined-2000 | 30.4 | 30.6 | 21.5 |
| text-extent-20000 | 10.3 | 13.3 | 10.9 |
| text-varied-2000 | 12.8 | 22.0 | 14.3 |
| text-fonts-2000 | 251.3 | 271.1 | 200.4 |
| rects-colors-5000 | 27.3 | 41.3 | 29.4 |
| ellipses-smoothed-5000 | 345.5 | 63.5 | 47.3 |
| lines-1px-5000 | 99.6 | 36.2 | 27.9 |
| dashed-lines-5000 | 281.4 | 178.8 | 133.4 |
| polygon-smoothed-2000 | 107.6 | 25.3 | 17.6 |
| bitmap-64-5000 | 33.5 | 37.8 | 27.4 |
| bitmap-400x300-500 | 26.1 | 39.4 | 30.1 |
| bitmap-composite-900x700-50 | 11.3 | 19.0 | 14.5 |
| bitmap-scaled-2000 | 29.3 | 49.1 | 19.7 |
| bitmap-scaled-smoothed-2000 | 41.6 | 139.0 | 20.6 |
| bitmap-section-2000 | 10.0 | 16.5 | 11.6 |
| argb-get+set-800x600-10 | 82.8 | 91.3 | 67.0 |
| png-write-800x600-10 | 342.3 | 259.3 | 202.1 |
| png-read-800x600-10 | 70.8 | 228.2 | 74.0 |
| pict-scene | 16.0 | 11.0 | 8.9 |
| htdp-scene | 8.2 | 5.7 | 6.0 |
| plot-2d | 16.4 | 6.9 | 6.0 |
| plot-3d | 78.8 | 34.1 | 28.2 |

| workload (racket/gui skia platform, headless) | racket/draw on Cairo | skia-before | skia |
| --- | --- | --- | --- |
| gui-canvas-30 | 284.7 | 292.6 | 264.1 |
| gui-typing-600 | 36.6 | 41.9 | 41.5 |
| gui-scroll-40 | 19.0 | 24.4 | 22.3 |

### What remains, and whose it is

* **1:1 bitmap compositing** (400x300 30 vs 26, 900x700 canvas composite 14.5 vs 11.3):
  99% inside libSkiaSharp's raster pipeline; nothing left in the shim. Owner: the GPU branch
  (compositing on the GPU) or a libSkiaSharp build with a faster CPU blitter.
* **First scaled draw** of a bitmap at a new scale/phase still pays Skia's sampling. Same owner.
* **Text**: per-character `draw-text` is at parity; the rest of its time is upstream:
  `dc.rkt`'s `do-text` self time and `emoji?` (`private/emoji.rkt:24`, a hash lookup per
  character from `dc.rkt:1759`, 10–17% of text workloads). Upstream-friendly change: cache the
  emoji flag in the per-character `layout-info` vector that `do-text` already keeps
  (dc.rkt:1716), or skip the lookup for code points below U+00A9 (no emoji there). Owner:
  upstream racket/draw.
* **racket/class dispatch** (`find-method/who`, `object-ref/unwrap`: 10–30% of every GUI
  profile) and **wxme** (`refresh`, `get-extent`, `mline` sums) dominate typing and scrolling
  on both backends. Upstream-friendly changes: `send`s with a known class in `dc.rkt`/wxme hot
  loops could use `send-generic`/`generic` objects, and `find-or-create-brush` +
  `make-object color%` per brush (the guibench canvas pattern) could reuse the immutable color.
  Owner: upstream racket/draw, racket/gui (wxme), racket/class.
* **PNG read**: remaining cost is `bitmap.rkt`'s `install-bytes-rows` (upstream, shared with
  the native backend).
* **GUI**: headless, the skia platform with the Skia backend is now 7% faster than with Cairo
  on the canvas and 12–17% slower on typing/scrolling, where the difference is the
  per-character text path above (upstream) and `pango_cairo_show_glyph_string`.
* Live macOS runs: not repeated here (headless only, see Method); the host is not a hot spot.
  A crash seen during the live runs is reported to racket-gui (see issue #3).

Notes for the GPU branch: `surface-shared-image` and the scaled-image reuse assume CPU raster
surfaces (`surface-pixels`, `sk_surface_new_raster_direct`, `memcmp` of pixels); both are
reached only for image surfaces with pixels, so a GPU-backed surface must keep
`surface-pixels` #f (or skip `scaled-image-for`) and leave `shared-image` unset. The drawing
fast paths (`draw-device-path!`, `m-uniform-scale`, glyph runs) do not touch surface plumbing.

### Optimization round 2 (2026-09-25: #4, #5, #6, #7)

Measured while working on racket/gui's keystroke path (racket-gui SKIA.md,
"Optimization round 2"); tag `v0.5.0-perf2`.

* **Lazy font setup (#7), done for Unix.** Resolving a font and racket/draw's 7
  symbolic families (first `get-text-extent` with each, fresh process):
  macOS Skia 7.5-7.9 ms vs Pango 42-70 ms (already faster, unchanged); Linux
  (skia-krun VM) Skia **28-34 ms → 8-10 ms**, Pango 5.6 ms. Each miss in the
  alias lists was a fontconfig match (~0.5-1 ms); on Unix the generic names
  (`Serif`, `Sans`, `Monospace`, ...) now go to fontconfig's substitute in one
  match, as Pango does, and the alias lists end in those generics. The text
  extents of all 64 family/weight/style combinations are the same as before
  and as Pango's. What is left on Linux: `Chancery` and `Symbol` still try
  4-5 names before the generic (3-5 ms), once per process.
* **Paint/shader caching and batching (#5): not done; the shim is not the
  cost on macOS.** Splitting guibench's canvas (1500 `set-brush` +
  `draw-rectangle`, fill and stroke) into the Cairo-level calls alone and
  the whole: macOS Skia 3.95 ms Cairo-level / 9.25 ms whole vs Cairo 4.45 /
  9.10 (at parity; the rest is `dc.rkt` and racket/class, the same code on
  both). Linux: Skia 6.8-7.8 / 11.4 vs libcairo 4.7-4.9 / 8.0, i.e. ~2.5 ms per
  1500 rectangles in the shim + Skia's CPU raster on arm64 Linux; a native
  profile there was not possible (the VM shares the loaded Mac's cores and
  repeated runs of one configuration varied 9-19 ms). Next step: `perf` in
  the container on a quiet machine, then a rectangle fast path (a
  `cairo_rectangle` path kept as a pending `sk_rect` until a fill/stroke).
* **1:1 compositing (#6): unchanged.** A 1560x1120-pixel canvas composite is
  0.73-0.81 ms whether the source has alpha or not, and drawing it with
  `drawImage` + nearest sampling instead of `drawImageRect` made no difference
  (Skia already uses its sprite blitter for an integer translation). It is
  Skia's raster pipeline; what cut composite work in racket/gui is compositing
  less (canvas damage: a keystroke frame is now 0.3-0.6% of the window).
* **Text blobs and glyph cache (#4): not done.** After canvas damage, a
  keystroke's frame is 0.08-0.15 ms of rendering on macOS, and text drawing
  inside DrRacket's key handling is wxme's own `draw-text` calls (upstream
  `dc.rkt`), which a blob cache in the shim would not reach.

### Optimization round 3 (2026-09-27: #4, #5, #6; racket-gui #12); tag `v0.6.0-perf3`

Four changes to `cairo-skia.rkt`/`pango-skia.rkt`, each behind an env switch
(`PLT_SKIA_RECT_FAST`, `PLT_SKIA_PAINT_CACHE`, `PLT_SKIA_GLYPH_CACHE`,
`PLT_SKIA_LAYOUT_CACHE`; `=0` disables, default on):

* **Rectangle fast path (#5).** `cairo_rectangle` on an empty path, under an
  axis-aligned CTM, is kept as a pending device-space rectangle (`cr-pend`)
  instead of four `sk_path_*` calls; `cairo_fill`/`cairo_stroke` draw it with
  `sk_canvas_draw_rect` directly, and any other path operation (or a second
  `cairo_rectangle` on the same path) materializes it into the `sk_path` first,
  so the path is identical to before once anything reads it.
* **Cached fill/stroke paints (#5).** A context keeps one `sk_paint` for solid
  fills (fills and Pango text; `set-paint-color!` tracks the last-set color so
  same-color runs cost one `sk_paint_set_color` and nothing else) and one for
  solid, undashed strokes (keyed on antialias/blend/color/width/cap/join/miter),
  instead of `sk_paint_reset` + 3-6 setters per draw call.
* **Glyph and advance caches (#4).** `sk_typeface_unichar_to_glyph` (per
  typeface) and `sk_font_get_widths_bounds` (per font) results are memoized;
  a layout's computed runs are also cached by (text, font, x/y-scale) for short
  strings, so repeat `draw-text`/`get-text-extent` calls on the same string and
  font skip shaping entirely.
* **1:1 compositing (#6): still unchanged.** No `drawImage`/`drawImageRect`
  variant, sampling option or unpremul avoidance moved the needle beyond noise
  in isolated micro-benchmarks (`comp.rkt`, 1560x1120 composite, interleaved):
  Skia's raster pipeline is the cost, as in round 2.

**Before/after, macOS** (M5, guibench's canvas paint callback replayed on a
bitmap dc — 1500 `set-brush`+`draw-rectangle` and 150 `draw-text`; 7 interleaved
runs per config, `PLT_DRAW_BACKEND=skia`, CPU idle gated >=85%, medians):

| metric (ms) | all off (round-2 baseline) | rect only | paint only | glyph only | layout only | all on |
|---|---|---|---|---|---|---|
| 1500 rectangles | 8.875 | 8.115 | 8.712 | 8.668 | 8.623 | **7.976** |
| canvas frame (rects + texts) | 9.382 | 8.641 | 9.195 | 9.303 | 9.195 | **8.486** |
| 150 `draw-text` alone | 0.474 | 0.465 | 0.466 | 0.471 | 0.466 | 0.463 |
| `draw-bitmap` x20 | 3.627 | 3.626 | 3.642 | 3.617 | 3.651 | 3.618 |

A modest, consistent, non-regressing ~10% on the rectangle-heavy frame, driven
mainly by the rectangle fast path; as round 2 found, the shim is not macOS's
bottleneck, so the ceiling here is small. **Linux** (the platform racket-gui
#12 is about): a `perf` profile of the rectangle loop alone (skia-krun VM,
switches off) attributes only 13% of samples to `libSkiaSharp`, 58% to Racket
(shim + `dc.rkt`/class), 20% to the kernel; with the switches on, total
samples fell ~20% (6597 -> 5276 at the same sample rate), consistent with the
shim being most of racket-gui #12's ~2.5 ms/1500-rect gap over libcairo. A
rigorous gated Linux A/B (guibench Skia vs GTK, interleaved, idle-gated) is
still pending a quiet run of the container; do that next and update this
table and racket-gui #12 with the result.

## Rebasing on upstream

```sh
git fetch upstream            # push to upstream is disabled; never push there
git rebase upstream/master    # or the tag of the Racket release being tracked
```

* Changes upstream makes to `unsafe/cairo.rkt`, `pango.rkt`, `png.rkt` or `jpeg.rkt` must land
  in the corresponding `*-native.rkt` (git's rename detection usually does this; otherwise apply
  the hunk there by hand) and the selector files stay as they are.
* Then `raco setup -D -l racket/draw`: if upstream added or removed a binding, compiling the
  selector fails with the list of names that differ between `*-native.rkt` and `*-skia.rkt`;
  implement (or stub) them in the Skia module. New `struct-out` structs must also be declared
  in the selector's `define-backend-selector` form.
* Run both test configurations and `skia-compare.rkt`.

## Notes for hosts (racket/gui's Skia platform, iOS)

* A `bitmap%`'s pixels are the surface's memory: `(send bm get-handle)` is the surface,
  `cairo_image_surface_get_data*`/`_stride` give premultiplied BGRA for presenting it.
* A host with a GPU can render its windows into GPU surfaces instead (`unsafe/skia-gpu.rkt`,
  above) and blit them to the screen on the GPU; reading such a frame's pixels is a readback.
* `PLT_DRAW_BACKEND=skia` together with the existing Cocoa/GTK/Win32 racket/gui platforms
  works only for headless drawing: their window code creates Quartz/Xlib/Win32 Cairo surfaces
  (`cairo_quartz_surface_create_for_cg_context`, `cairo_xlib_surface_create`, ...), which
  the Skia backend does not provide (they raise `exn:fail:unsupported`). On-screen drawing with
  the Skia racket/draw needs racket/gui's `wx/skia` platform.
* The implementation modules are reached by `dynamic-require` through runtime module paths.
  An iOS build that flattens or prunes modules must keep `unsafe/{cairo,pango,png,jpeg}-skia.rkt`
  (and `skia.rkt`, `skia-config.rkt`, `select.rkt`, `fonts/`, and `skia-gpu.rkt`, which a
  platform reaches with `lazy-require`); the `*-native.rkt` modules are
  not needed at run time and can be dropped (verified).
