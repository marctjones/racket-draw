# 83: the memory of high-resolution bitmaps is counted too low

Issue marctjones/racket#83. Branch `patch/83-scaled-bitmap-memory`. File: `draw-lib/racket/draw/private/bitmap.rkt`.

## Problem

A bitmap's pixels are outside Racket's own memory, so `bitmap%` tells the garbage collector how large they are. It counts width times height, and forgets the backing scale. A bitmap for a Retina display has a scale of 2 and needs four times the memory it reports. The collector then waits too long, and a program that makes many such bitmaps uses more memory than it should.

## Patch

Multiply width and height by the backing scale in the count.

## Tests, before and after

`draw-test/tests/racket/draw/bitmap-memory.rkt` compares the growth that `current-memory-use` reports with the size of the pixels, at scales 1, 1.5 and 2.

| System | Unpatched | Patched |
|---|---|---|
| Linux x86_64, macOS 15 on Apple silicon, Windows Server 2022 x86_64 | fails | passes |

The nine older drawing tests pass on all three, with and without the patch.

## Performance, before and after

200 bitmaps of 1000 by 1000 at scale 2, each used once and dropped. These are single runs, so small differences in time mean nothing.

| | System | Unpatched | Patched |
|---|---|---|---|
| Highest memory | Linux | 106.7 MB | 87.6 MB |
| | macOS | 106.9 MB | 91.6 MB |
| | Windows | 91.8 MB | 76.5 MB |
| Time for each | Linux | 48.4 ms | 50.1 ms |
| | macOS | 46.0 ms | 42.8 ms |
| | Windows | 44.3 ms | 46.6 ms |
| Garbage collection in that time | Linux | 0.06 ms | 0.10 ms |
| | macOS | 0.04 ms | 0.06 ms |
| | Windows | 0.08 ms | 0.08 ms |

At scale 1 the count is the same as before, so nothing changes.

## Alternatives and tradeoffs

The collector runs a little more often in programs that make many scaled bitmaps. That is the purpose, and it costs less than 0.1 ms for each bitmap here. Freeing a bitmap's memory by hand as soon as it is not needed would save more, but the program has to know when that is.

## Not tested

Macs with Intel processors, Windows on ARM64, Linux on ARM64, and a real Retina display. The scale was set by the test.
