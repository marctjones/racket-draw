# Our own patches to racket/draw

Nothing here is sent to Racket's developers unless Marc says so.

| Branch | What it holds |
|---|---|
| `upstream-master` | A plain copy of the original. Every patch starts at commit b7338af on it. |
| `patch/80-draw-text-leak` | One commit: `draw-text` leaks memory when a string needs a second font ([write-up](fixes/issue-80.md)) |
| `patch/81-spline-end-point` | One commit: an aligned `draw-spline` ends at the wrong height ([write-up](fixes/issue-81.md)) |
| `patch/82-cut-off-images` | One commit: cut-off JPEG and PNG files give internal errors ([write-up](fixes/issue-82.md)) |
| `patch/83-scaled-bitmap-memory` | One commit: memory of high-resolution bitmaps is counted too low ([write-up](fixes/issue-83.md)) |
| `patch/88-jpeg-in-documents` | One commit: JPEG images are recompressed in documents ([write-up](fixes/issue-88.md)) |
| `patch-notes` | This folder: write-ups and scripts |
| `all-patches` | The notes and every `patch/` branch merged. `all-patches.sh` makes it anew, so nobody commits to it. |

To review a patch, compare its branch with `upstream-master`. The numbers are those of the issues in marctjones/racket.

`compare.rkt` runs the tests and `measure.rkt` on `upstream-master` and on `all-patches`, or on two other commits, and prints both results.

On GitHub, `.github/workflows/our-patches.yml` runs it on Linux, macOS and Windows when `all-patches` is pushed, unless it was made with `SKIP_TESTS=1`. `open-faults.rkt` shows on each whether faults without a patch (84) are there.
