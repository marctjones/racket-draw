# Our own patches to racket/draw

Each patch is one commit with its tests, and has a write-up in `fixes/`:

- [80: `draw-text` leaks memory when a string needs a second font](fixes/80-draw-text-leak.md)
- [88: JPEG images are recompressed in documents](fixes/88-jpeg-in-documents.md)

`compare.sh` runs the tests and `measure.rkt` on the code without our patches and on this checkout, and prints both results. Its header says what it needs.

The numbers are those of the issues in marctjones/racket.
