# Fonts bundled with the Skia backend of racket/draw

Inter (Regular 400, Medium 500, SemiBold 600, Bold 700), unmodified, from Avalonia's
`Avalonia.Fonts.Inter` package. Inter is by Rasmus Andersson and is licensed under the
SIL Open Font License 1.1 (see `OFL.txt`).

`unsafe/pango-skia.rkt` registers these as the family "Inter" and uses them as the last-resort
sans-serif face when the platform's font manager has none of the requested or alias families
(for example on a minimal Linux or in an iOS app without system font access). Italics are
synthesized by skewing. Only the Skia backend uses these files.
