#lang racket/base
;; Configuration for the Skia backend of racket/draw that a host application can set
;; *before* racket/draw is instantiated. This module loads nothing.
;;
;;   (require racket/draw/unsafe/skia-config)
;;   (skia-lib-path "/path/to/libSkiaSharp.dylib")   ; or a framework binary on iOS
;;
;; Library lookup order (see "skia.rkt"): env SKIA_LIB, then `skia-lib-path`, then next to
;; the running executable / in the app bundle's Frameworks, then the development tree.
(provide skia-lib-path
         skia-font-directories
         draw-backend)

;; #f or a path string naming libSkiaSharp
(define skia-lib-path (make-parameter #f))

;; extra directories whose .ttf/.otf files are registered as font families
(define skia-font-directories (make-parameter '()))

;; 'skia or 'native: which implementation racket/draw/unsafe/cairo and .../pango select.
;; Decided once, the first time it is asked (by those modules' instantiation).
(define chosen #f)
(define (draw-backend)
  (unless chosen
    (set! chosen
          (cond
            [(eq? (system-type 'os*) 'ios) 'skia]
            [(let ([v (getenv "PLT_DRAW_BACKEND")])
               (and v (string-ci=? v "skia")))
             'skia]
            [else 'native])))
  chosen)
