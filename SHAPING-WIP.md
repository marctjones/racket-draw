# Shaping and bidi for the Skia backend: work in progress (paused 2026-12-20)

Paused by the owner's decision to defer the Skia track. Nothing here is wired into
`pango-skia.rkt` yet; the backend still draws one glyph per code point.

## What is on this branch

* `draw-lib/racket/draw/unsafe/bidi.rkt`: the Unicode Bidirectional Algorithm (UAX #9,
  rules P2-P3, X1-X10, W1-W7, N0-N2, I1-I2, L1, L2) in pure Racket, one paragraph per
  string. No native dependency.
* `bidi-data.rkt` (generated) and `gen-bidi-data.py` (generator): Bidi_Class and paired
  bracket data, from ICU 74 (Unicode 15.1).
* `harfbuzz.rkt`: optional HarfBuzz FFI. Loads libHarfBuzzSharp (NuGet
  HarfBuzzSharp.NativeAssets.*, 8.3.1.x pairs with SkiaSharp 3.119.x) or a system
  libharfbuzz; faces read their tables from the `sk_typeface`
  (`sk_typeface_get_table_data`), so any platform typeface works. Without the library,
  `harfbuzz-available?` is #f and the plan is to keep today's behavior. Compiles; not yet
  exercised.
* `skia.rkt`: `candidate-paths` takes a library base name (reused for HarfBuzz); three
  typeface table functions added. `skia-config.rkt`: `harfbuzz-lib-path`.
* `draw-test/tests/racket/draw/skia-bidi.rkt`: fixed cases plus a random comparison with the
  system ICU.

## Status of the tests (Linux x64, Racket 9.3.0.8 built from racket-cs)

* Plain LTR, RTL, mixed, numbers, forced direction, L1 and reordering cases pass.
* Open: the N0 bracket case fails (level 2 instead of 1 for `(`), and the ICU comparison
  disagrees on strings with explicit embeddings/isolates (LRE, RLO, FSI, ...): ICU reports
  lower levels than ours. A direct ICU call on "RLE a b !" gives (2 2 2 1), so ICU itself
  handles embeddings; the next step is to check whether the harness or X1-X8 here is wrong.

## Next steps when resumed

1. Fix the two open bidi issues until the ICU comparison is clean.
2. In `pango-skia.rkt` `compute-layout`: itemize by font (keep the per-character fallback,
   but keep marks and joiners with the previous font), by script (`hb-char-script`), and
   by bidi level; shape each item with `hb-shape`; order items with `bidi-visual-order`;
   store x/y offsets in the PangoGlyphInfo geometry and draw with
   `sk_textblob_builder_alloc_run_pos` when any y offset is non-zero. Add the font-feature
   string to the layout cache key.
3. skia-compare scenes for Arabic, Hebrew, Devanagari, ligatures and kerning against the
   native Pango backend.

## Packaging notes

* bidi is pure Racket, so it could ship in any package.
* HarfBuzz is a native binary per platform, like libSkiaSharp. For a published package it
  belongs in per-platform native packages (Racket's `natipkg` convention), with HarfBuzz as
  an optional dependency of the Skia backend, not of a raw Skia binding package.
* Racket's switch between Cairo and Skia is already one run-time choice
  (`PLT_DRAW_BACKEND=skia`, see SKIA.md).
