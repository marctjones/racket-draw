#lang racket/base
;; Selects the jpeg reader/writer at run time: "jpeg-native.rkt" (libjpeg) or
;; "jpeg-skia.rkt" (Skia codecs); see "skia-config.rkt". Both export the same names.
(require "select.rkt"
         (for-syntax racket/base)
         (for-label (only-in "jpeg-native.rkt")
                    (only-in "jpeg-skia.rkt")))

(define-backend-selector "jpeg-native.rkt" "jpeg-skia.rkt")
