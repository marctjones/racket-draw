#lang racket/base
;; Selects the png reader/writer at run time: "png-native.rkt" (libpng) or
;; "png-skia.rkt" (Skia codecs); see "skia-config.rkt". Both export the same names.
(require "select.rkt"
         (for-syntax racket/base)
         (for-label (only-in "png-native.rkt")
                    (only-in "png-skia.rkt")))

(define-backend-selector "png-native.rkt" "png-skia.rkt")
