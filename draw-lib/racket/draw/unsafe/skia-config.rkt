#lang racket/base
;; Configuration for the Skia backend of racket/draw that a host application can set
;; *before* racket/draw is instantiated. This module loads nothing.
;;
;;   (require racket/draw/unsafe/skia-config)
;;   (skia-lib-path "/path/to/libSkiaSharp.dylib")   ; or a framework binary on iOS
;;
;; Library lookup order (see "skia.rkt"): env SKIA_LIB, then `skia-lib-path`, then next to
;; the running executable / in the app bundle's Frameworks (on Android: the app's native library
;; directory, where the host library that embeds Racket is the `exec-file`), then the development
;; tree, then the system search path (on Android, the app's linker namespace).
(provide skia-lib-path
         harfbuzz-lib-path
         skia-font-directories
         draw-backend
         shim-opt)

;; #f or a path string naming libSkiaSharp
(define skia-lib-path (make-parameter #f))

;; #f, a path string naming libHarfBuzzSharp (or another HarfBuzz build), or 'none to
;; draw text without shaping. Looked up like libSkiaSharp (env HARFBUZZ_LIB first); when no
;; HarfBuzz is found, text is drawn one glyph per code point, as before shaping existed.
(define harfbuzz-lib-path (make-parameter #f))

;; extra directories whose .ttf/.otf files are registered as font families
(define skia-font-directories (make-parameter '()))

;; Android: (system-type 'os*) is 'linux there
(define (android?) (and (getenv "ANDROID_ROOT") (eq? (system-type 'os*) 'linux) #t))

;; 'skia or 'native: which implementation racket/draw/unsafe/cairo and .../pango select.
;; Decided once, the first time it is asked (by those modules' instantiation).
(define chosen #f)
(define (draw-backend)
  (unless chosen
    (set! chosen
          (cond
            [(eq? (system-type 'os*) 'ios) 'skia]
            ;; Android reports 'linux but has no Cairo/Pango; every Android process has ANDROID_ROOT
            [(android?) 'skia]
            [(let ([v (getenv "PLT_DRAW_BACKEND")])
               (and v (string-ci=? v "skia")))
             'skia]
            [else 'native])))
  chosen)

;; Shim optimizations that can be switched off for A/B measurements: (shim-opt "RECT_FAST")
;; is #t unless the environment variable PLT_SKIA_RECT_FAST is "0". Read once per name.
(define (shim-opt name)
  (not (equal? (getenv (string-append "PLT_SKIA_" name)) "0")))
