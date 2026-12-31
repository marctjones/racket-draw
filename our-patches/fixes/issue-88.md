# 88: JPEG images are recompressed in documents

Issue marctjones/racket#88. Patch: `draw-lib/racket/draw/private/{bitmap,jpeg-data}.rkt` and two bindings in `unsafe/`, commit "bitmaps: write saved JPEG data as-is to PDF, PostScript, and SVG". Branch `patch/88-jpeg-in-documents`.

## Problem

This is an improvement rather than a fault. A bitmap read from a JPEG file is decoded to pixels. Drawing it to a PDF, PostScript or SVG document compresses those pixels again without loss, which suits photos badly: a 675 KB photo becomes 7.7 MB in a PDF, and takes a third of a second to write.

Cairo can put the original JPEG data in the document instead, if it is given that data. racket/draw already keeps the data on request, but never passed it on:

```racket
(read-bitmap "photo.jpg" #:save-data-from-file? #t)
```

## Patch

With `#:save-data-from-file? #t`, the JPEG data is attached to the bitmap's Cairo surface after loading. Cairo then uses it for documents. Three details matter:

- **Changed bitmaps.** Cairo drops the attached data when the bitmap is drawn to or its pixels are accessed, so an edited bitmap is never written as the original photo.
- **Metadata.** Exif data, comments and anything after the image are removed from the attached copy. Before, a document held only pixels. Without this step, the place where a photo was taken would start to appear in documents. `get-data-from-file` still returns the file unchanged.
- **Unusual JPEGs.** CMYK, 12-bit, arithmetic-coded and damaged files are written as pixels, as before, because viewers may not show them the way Racket does.

The commit also corrects the manual, which named the argument `#:get-data-from-file?`. No such argument exists.

## Tests, before and after

| Test | Unpatched | Patched |
|---|---|---|
| `jpeg-document.rkt`: is the JPEG data in the PDF, PostScript and SVG, without metadata, and gone after the bitmap is changed? | fails, 9 checks | passes |
| `jpeg-data.rkt`: preparing the data, including damaged and unusual files | cannot apply, since it tests code that the patch adds | passes |

The results are the same on Linux x86_64, macOS 15 (Apple silicon) and Windows Server 2022 (x86_64). Both are in `draw-test/tests/racket/draw/`. The failing checks are the ones that look for the JPEG data in a document.

On Linux, a PDF and an SVG file with a photo drawn whole, with transparency, as a section and rotated were also rendered with and without the patch, the PDF by Poppler and the SVG by Chromium. The largest difference in any pixel was 11 of 255 in the PDF and 16 of 255 in the SVG. For PostScript, the test decodes the data in the document and finds the original, but no PostScript file was rendered.

## Performance, before and after

A 2000x1500 photo-like image, JPEG file of 675 KB, read with `#:save-data-from-file? #t`:

| Document | System | Unpatched | Patched |
|---|---|---|---|
| PDF | Linux | 7,691 KB, 314 ms | 676 KB, 2.9 ms |
| | macOS | 7,695 KB, 237 ms | 676 KB, 2.4 ms |
| | Windows | 7,691 KB, 318 ms | 676 KB, 2.7 ms |
| PostScript | Linux | 9,886 KB, 1026 ms | 871 KB, 28 ms |
| | macOS | 9,891 KB, 875 ms | 870 KB, 33 ms |
| | Windows | 9,886 KB, 965 ms | 871 KB, 27 ms |
| SVG | Linux | 6,230 KB, 949 ms | 901 KB, 6.2 ms |
| | macOS | 6,182 KB, 599 ms | 900 KB, 6.4 ms |
| | Windows | 6,230 KB, 905 ms | 901 KB, 5.1 ms |

A 400x300 image, JPEG file of 28 KB:

| Document | System | Unpatched | Patched |
|---|---|---|---|
| PDF | Linux | 248 KB, 12.0 ms | 29 KB, 0.7 ms |
| | macOS | 248 KB, 9.8 ms | 29 KB, 0.5 ms |
| | Windows | 248 KB, 12.2 ms | 29 KB, 0.7 ms |
| PostScript | Linux | 320 KB, 35.4 ms | 38 KB, 1.7 ms |
| | macOS | 320 KB, 31.2 ms | 38 KB, 2.3 ms |
| | Windows | 320 KB, 35.0 ms | 38 KB, 2.3 ms |
| SVG | Linux | 237 KB, 36.3 ms | 37 KB, 0.7 ms |
| | macOS | 237 KB, 23.8 ms | 37 KB, 0.6 ms |
| | Windows | 237 KB, 35.2 ms | 37 KB, 0.6 ms |

What it costs, for the large image:

| Step | System | Unpatched | Patched |
|---|---|---|---|
| Load the file | Linux | 98.8 ms | 100.5 ms |
| | macOS | 71.8 ms | 73.5 ms |
| | Windows | 68.9 ms | 70.6 ms |

Loading takes about 2 ms longer, to prepare and copy the JPEG data. That is close to the variation between runs. The patch also keeps one more copy of the JPEG data while the bitmap lives, here 0.7 MB beside 12 MB of pixels. That is worked out from the code: the measured memory for one bitmap varied by more than that between runs, in both directions.

Without `#:save-data-from-file? #t`, the documents have the same size, and times show no consistent difference.

Measured with `our-patches/compare.rkt` and the released Racket 9.4 on GitHub's machines, 2026-12-31, the median of three rounds. Compare the columns, not the systems: the machines differ.

## Alternatives and tradeoffs

- **Do it for every JPEG, not on request.** Every program would gain without a change. But every loaded photo would keep its file in memory, also in programs that never write a document, and existing programs' documents would change. This can still be done later by changing the default.
- **Keep the metadata.** Simpler, and an exact copy of the file. Rejected for the privacy reason above. The cost of removing it is that an embedded color profile goes too. Racket ignores the profile when it decodes, so colors stay as they were.
- **Compress the pixels as a new JPEG when writing.** It would also work for edited bitmaps, but loses quality a second time and takes longer.
- **Do the same for PNG.** Cairo accepts PNG data only for SVG, not for PDF or PostScript. PNG images are not compressed with loss in the first place, so there is less to gain.

Also to know:

- Reading a bitmap's pixels, or saving it to a file, makes Cairo drop the data too. The document is then as large as before, but correct.
- Drawing through a `record-dc%` copies the bitmap without the JPEG data, so it gains nothing.
- The document shows the viewer's decoding of the JPEG rather than Racket's, which explains the small pixel differences.

## Not tested

Macs with Intel processors, Windows on ARM64, Linux on ARM64, printing, and viewers other than Poppler and Chromium.
