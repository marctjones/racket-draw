# 80: `draw-text` leaks memory when a string needs a second font

Issue marctjones/racket#80. Patch: `draw-lib/racket/draw/private/dc.rkt`, commit "draw-text: free the glyph buffer when the fast path is not used". Branch `patch/80-draw-text-leak`.

## Problem

`draw-text` has a fast path that draws a whole string in one step. It works only if every character comes from the same font and has a plain glyph. To find out, `draw-text` allocates a buffer outside the garbage-collected heap, fills it in while checking each character, and frees it after drawing. When a character does not fit the fast path, the check gives up and the slower path draws the string, but the buffer is not freed.

Each such draw loses 20 bytes per character, for as long as the program runs:

```racket
(define dc (send (make-bitmap 400 60) make-dc))
(for ([i (in-range 10000)])
  (send dc draw-text (string-append (make-string 399 #\a) "中") 0 0)) ; loses 78 MB
```

It affects programs that keep redrawing mixed text, such as an editor that shows Chinese, Japanese, symbols or emoji among Latin letters. Racket's memory counts do not show it, because the buffer is not on Racket's heap. It is in the draw-lib shipped with Racket 9.4. How long it has been there was not established.

## Patch

When the check fails, the buffer is freed before the slower path starts. Nothing else changes: the check, both paths and the pixels are the same. The diff looks larger than it is because the loop is indented one step further.

## Tests, before and after

`draw-test/tests/racket/draw/draw-text-leak.rkt` draws a 400-character string with one Chinese character 5,000 times and looks at the size of the process.

| Code | Result |
|---|---|
| Unpatched | fails: `draw-text-leak: process grew by 39232 KB` |
| Patched | passes |

It reads `/proc`, so on other systems than Linux it passes without checking anything.

## Performance, before and after

| Measurement | Unpatched | Patched |
|---|---|---|
| One font, 20 characters: time per draw | 6.44 µs | 6.36 µs |
| One font, 400 characters: time per draw | 41.39 µs | 40.98 µs |
| Two fonts, 20 characters: time per draw | 25.05 µs | 24.58 µs |
| Two fonts, 400 characters: time per draw | 292.87 µs | 291.72 µs |
| One font: growth in 10,000 draws | 0 KB | 0 KB |
| Two fonts, 20 characters: growth in 10,000 draws | 4,064 KB | 0 KB |
| Two fonts, 400 characters: growth in 10,000 draws | 78,292 KB | 0 KB |

The patch does not change the speed: the time differences are 2% or less, which is within what varies from run to run. The gain is the memory.

Measured with `our-patches/compare.rkt`: the median of three rounds, unpatched and patched taking turns, Racket 9.4 on Linux x86_64 (Intel Xeon, 2.1 GHz, a virtual machine).

## Alternatives and tradeoffs

- **Check first, allocate afterwards.** No buffer would be needed when the check fails. It takes a second pass over the string when the check succeeds, and that is the common case, in code whose comment says its speed directly affects how responsive DrRacket's editor is.
- **Allocate on the garbage-collected heap.** Then nothing can leak, whatever happens. It gives the collector work on every draw and is a larger change to that same code. Not measured.
- **Wrap it in `dynamic-wind`.** This would free the buffer after an error as well, at some cost on every draw. Not measured.

The patch is the smallest change. What it leaves open: if an error were raised between allocating and freeing, the buffer would still be lost. The code already assumed that this does not happen.

## Not tested

Windows and macOS. The changed code is the same on all systems, but only Linux was run.
