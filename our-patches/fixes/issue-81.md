# 81: an aligned `draw-spline` ends at the wrong height

Issue marctjones/racket#81. Branch `patch/81-spline-end-point`. File: `draw-lib/racket/draw/private/dc.rkt`.

## Problem

When smoothing is `'aligned` or `'unsmoothed`, `draw-spline` moves its points to whole pixels. It moves the end point's y coordinate with the function for x coordinates. If the drawing context has the same scale and offset in both directions, the two functions agree and nobody notices. If they differ, the spline ends at the wrong height, and a horizontal one is drawn at a slant.

## Patch

One word: `(align-x y3)` becomes `(align-y y3)`.

## Tests, before and after

`draw-test/tests/racket/draw/spline.rkt` draws straight splines and the same lines with `draw-line`, at several scales, and compares the rows and columns they cover.

| System | Unpatched | Patched |
|---|---|---|
| Linux x86_64, macOS 15 on Apple silicon, Windows Server 2022 x86_64 | fails | passes |

The nine older drawing tests pass on all three, with and without the patch.

## Performance, before and after

Time for one spline in microseconds, the median of 12 runs. The last column is the unpatched code measured again, so it shows the noise.

| Smoothing | System | Unpatched | Patched | Unpatched again |
|---|---|---|---|---|
| Aligned | Linux | 38.0 | 38.3 | 38.1 |
| | macOS | 28.8 | 28.9 | 28.7 |
| | Windows | 41.3 | 41.3 | 41.2 |
| Smoothed (not changed) | Linux | 36.8 | 36.4 | 36.9 |
| | macOS | 27.4 | 27.4 | 27.5 |
| | Windows | 39.7 | 39.6 | 39.7 |

No difference.

## Alternatives and tradeoffs

There is no other sensible fix. A program that had made up for the wrong end point by hand would now be off, but only with unequal scales or offsets and without full smoothing.

With very unequal scales, such as 0.1 by 1, an aligned line covers several rows because the pen is scaled too. `draw-line` does the same, so the patch leaves it.

## Not tested

Macs with Intel processors, Windows on ARM64, and Linux on ARM64.
