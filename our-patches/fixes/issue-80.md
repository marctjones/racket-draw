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

| System | Unpatched | Patched |
|---|---|---|
| Linux x86_64 (Ubuntu 24.04) | fails: process grew by 39,168 KB | passes |
| macOS 15, Apple silicon | fails: process grew by 40,144 KB | passes |
| Windows Server 2022, x86_64 | fails: process grew by 41,900 KB | passes |

Nine older drawing tests (`jpeg`, `font`, `bmp`, `gif`, `color`, `record-dc`, `unsafe-draw`, `parallel`, `clip-check`) pass on all three systems, with and without the patches. The tests that need a window were run only on Linux: `scale-png.rkt` passes, and `dc.rkt` reports `scale-2-height: expected 17.0; got 34.0` with and without the patches.

## Performance, before and after

Memory lost in 10,000 draws:

| String | System | Unpatched | Patched |
|---|---|---|---|
| Two fonts, 20 characters | Linux | 4,064 KB | 0 KB |
| | macOS | 3,968 KB | 0 KB |
| | Windows | 4,296 KB | 0 KB |
| Two fonts, 400 characters | Linux | 78,284 KB | 0 KB |
| | macOS | 80,320 KB | 0 KB |
| | Windows | 83,800 KB | 0 KB |

Strings in one font lose nothing with either.

Time for one draw in microseconds, the median of 12 runs. The last column is the unpatched code measured a second time, so the difference between it and the first shows how much is noise:

| String | System | Unpatched | Patched | Unpatched again |
|---|---|---|---|---|
| One font, 20 characters | Linux | 6.22 | 6.23 | 6.25 |
| | macOS | 4.89 | 4.93 | 4.89 |
| | Windows | 13.34 | 13.23 | 13.42 |
| One font, 400 characters | Linux | 33.4 | 33.4 | 33.4 |
| | macOS | 35.6 | 35.6 | 35.5 |
| | Windows | 37.5 | 37.3 | 37.4 |
| Two fonts, 20 characters | Linux | 25.9 | 25.6 | 25.9 |
| | macOS | 17.0 | 16.8 | 17.1 |
| | Windows | 30.9 | 30.8 | 31.0 |
| Two fonts, 400 characters | Linux | 273 | 267 | 273 |
| | macOS | 185.5 | 185.9 | 187.0 |
| | Windows | 341 | 340 | 341 |

The patch does not make drawing slower. An earlier run on macOS, with three rounds and the unpatched code always first, showed the patched code 12 to 30% slower, even for text in one font, where the patch changes nothing. It did not repeat in the run above, which changes the order and has the control, so it was noise.

Measured with `our-patches/compare.rkt` and the released Racket 9.4 on GitHub's machines, 2026-12-31. Compare the columns, not the systems: the machines differ.

## Alternatives and tradeoffs

- **Check first, allocate afterwards.** No buffer would be needed when the check fails. It takes a second pass over the string when the check succeeds, and that is the common case, in code whose comment says its speed directly affects how responsive DrRacket's editor is.
- **Allocate on the garbage-collected heap.** Then nothing can leak, whatever happens. It gives the collector work on every draw and is a larger change to that same code. Not measured.
- **Wrap it in `dynamic-wind`.** This would free the buffer after an error as well, at some cost on every draw. Not measured.

The patch is the smallest change. What it leaves open: if an error were raised between allocating and freeing, the buffer would still be lost. The code already assumed that this does not happen.

## Not tested

Macs with Intel processors, Windows on ARM64, and Linux on ARM64.
