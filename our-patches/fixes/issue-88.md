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

Both are in `draw-test/tests/racket/draw/`. The failing checks are the ones that look for the JPEG data in a document.

A PDF and an SVG file with a photo drawn whole, with transparency, as a section and rotated were also rendered with and without the patch, the PDF by Poppler and the SVG by Chromium. The largest difference in any pixel was 11 of 255 in the PDF and 16 of 255 in the SVG. For PostScript, the test decodes the data in the document and finds the original, but no PostScript file was rendered.

## Performance, before and after

A 2000x1500 photo-like image, JPEG file of 675 KB, read with `#:save-data-from-file? #t`:

| Measurement | Unpatched | Patched |
|---|---|---|
| PDF | 7,695 KB, 337 ms | 676 KB, 5 ms |
| PostScript | 9,891 KB, 985 ms | 870 KB, 32 ms |
| SVG | 6,182 KB, 960 ms | 900 KB, 7 ms |
| Load the file | 89.8 ms | 90.2 ms |
| Draw to another bitmap | 2.3 ms | 2.2 ms |

A 400x300 image, JPEG file of 28 KB:

| Measurement | Unpatched | Patched |
|---|---|---|
| PDF | 248 KB, 13.0 ms | 29 KB, 0.9 ms |
| PostScript | 320 KB, 35.1 ms | 38 KB, 2.0 ms |
| SVG | 237 KB, 36.5 ms | 37 KB, 0.8 ms |
| Load the file | 4.0 ms | 4.0 ms |

Without `#:save-data-from-file? #t`, sizes are identical and times are the same to within what varies from run to run.

The cost is one more copy of the JPEG data while the bitmap lives, here 0.7 MB beside 12 MB of pixels. That is worked out from the code. In the measurement it was too small to tell from the variation.

Measured with `our-patches/compare.rkt`: the median of three rounds, unpatched and patched taking turns, Racket 9.4 on Linux x86_64 (Intel Xeon, 2.1 GHz, a virtual machine).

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

Windows and macOS, printing, and viewers other than Poppler and Chromium.
