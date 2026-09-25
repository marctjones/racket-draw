#lang racket/base
;; Selects the Pango binding at run time: "pango-native.rkt" (libpango) or
;; "pango-skia.rkt" (Skia); see "skia-config.rkt". Both export the same names.
(require "select.rkt"
         (for-syntax racket/base)
         (for-label (only-in "pango-native.rkt")
                    (only-in "pango-skia.rkt")))

(define-backend-selector "pango-native.rkt" "pango-skia.rkt"
  [PangoItem make-PangoItem PangoItem?
             (PangoItem-offset PangoItem-length PangoItem-num_chars PangoItem-shape_engine
              PangoItem-lang_engine PangoItem-font PangoItem-level PangoItem-gravity
              PangoItem-flags PangoItem-script PangoItem-language PangoItem-extra_attrs)
             (set-PangoItem-offset! set-PangoItem-length! set-PangoItem-num_chars!
              set-PangoItem-shape_engine! set-PangoItem-lang_engine! set-PangoItem-font!
              set-PangoItem-level! set-PangoItem-gravity! set-PangoItem-flags!
              set-PangoItem-script! set-PangoItem-language! set-PangoItem-extra_attrs!)]
  [PangoGlyphInfo make-PangoGlyphInfo PangoGlyphInfo?
                  (PangoGlyphInfo-glyph PangoGlyphInfo-width PangoGlyphInfo-dx PangoGlyphInfo-dy
                   PangoGlyphInfo-is_cluster_start)
                  (set-PangoGlyphInfo-glyph! set-PangoGlyphInfo-width! set-PangoGlyphInfo-dx!
                   set-PangoGlyphInfo-dy! set-PangoGlyphInfo-is_cluster_start!)]
  [PangoGlyphString make-PangoGlyphString PangoGlyphString?
                    (PangoGlyphString-num_glyphs PangoGlyphString-glyphs PangoGlyphString-log_clusters)
                    (set-PangoGlyphString-num_glyphs! set-PangoGlyphString-glyphs!
                     set-PangoGlyphString-log_clusters!)]
  [PangoGlyphItem make-PangoGlyphItem PangoGlyphItem?
                  (PangoGlyphItem-item PangoGlyphItem-glyphs)
                  (set-PangoGlyphItem-item! set-PangoGlyphItem-glyphs!)])
