# 82: cut-off JPEG and PNG files

Issue marctjones/racket#82. Branch `patch/82-cut-off-images`. Files: `draw-lib/racket/draw/unsafe/jpeg.rkt` and `png.rkt`.

## Problem

Two faults, when a file ends too early, as after an interrupted download:

- **JPEG:** loading fails with an internal error, `zero?: contract violation ... given: #<eof>`. The code meant for this case tests for a length of 0, but Racket reports the end of a file as `eof`, so the code never runs.
- **PNG:** the function that hands data to the PNG library says nothing when it has less than the library asked for. The library then decodes whatever was in that memory before. The outcome depends on chance: usually a misleading error such as `IDAT: CRC error` or `bad adaptive filter value`.

## Patch

- **JPEG:** at the end of the file, give the library an end-of-image marker, as its documentation asks. It then returns the part that arrived and fills the rest with gray.
- **PNG:** raise an error that says the file ended unexpectedly. The PNG library expects its read function to do that.

## Tests, before and after

`draw-test/tests/racket/draw/cut-off-images.rkt` loads files cut off at different places.

| System | Unpatched | Patched |
|---|---|---|
| Linux x86_64, macOS 15 on Apple silicon, Windows Server 2022 x86_64 | fails | passes |

The nine older drawing tests pass on all three, with and without the patch.

## Performance, before and after

Loading a whole PNG of 1000 by 750 pixels, in milliseconds, the median of 12 runs:

| System | Unpatched | Patched | Unpatched again |
|---|---|---|---|
| Linux | 30.6 | 30.6 | 30.4 |
| macOS | 19.2 | 19.3 | 19.2 |
| Windows | 26.6 | 26.8 | 26.4 |

Loading a JPEG was measured together with [patch 88](issue-88.md), which changes it more. This patch adds nothing there for a whole file.

## Alternatives and tradeoffs

- **Raise an error for a cut-off JPEG too.** Then a program would notice every damaged file. But browsers and most viewers show what arrived, and it is what the library does by default. The library prints a warning, "premature end of data segment", to the error output, and a program does not get it as a value. A program that must know whether a JPEG is complete still has to check that itself.
- **Return the partial PNG.** It needs more code, to keep the rows that were read when the library jumps out with an error. Nobody asked for it.

## Not tested

Macs with Intel processors, Windows on ARM64, and Linux on ARM64.
