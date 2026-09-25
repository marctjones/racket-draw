#lang racket/base
;; Selects the Cairo binding at run time: "cairo-native.rkt" (libcairo) or
;; "cairo-skia.rkt" (Skia); see "skia-config.rkt". Both export the same names.
(require "select.rkt"
         (for-syntax racket/base)
         (for-label (only-in "cairo-native.rkt")
                    (only-in "cairo-skia.rkt")))

(define-backend-selector "cairo-native.rkt" "cairo-skia.rkt"
  [cairo_matrix_t make-cairo_matrix_t cairo_matrix_t?
                  (cairo_matrix_t-xx cairo_matrix_t-yx cairo_matrix_t-xy
                   cairo_matrix_t-yy cairo_matrix_t-x0 cairo_matrix_t-y0)
                  (set-cairo_matrix_t-xx! set-cairo_matrix_t-yx! set-cairo_matrix_t-xy!
                   set-cairo_matrix_t-yy! set-cairo_matrix_t-x0! set-cairo_matrix_t-y0!)]
  [cairo_rectangle_t make-cairo_rectangle_t cairo_rectangle_t?
                     (cairo_rectangle_t-x cairo_rectangle_t-y
                      cairo_rectangle_t-width cairo_rectangle_t-height)
                     (set-cairo_rectangle_t-x! set-cairo_rectangle_t-y!
                      set-cairo_rectangle_t-width! set-cairo_rectangle_t-height!)]
  [cairo_rectangle_list_t make-cairo_rectangle_list_t cairo_rectangle_list_t?
                          (cairo_rectangle_list_t-status cairo_rectangle_list_t-rectangles
                           cairo_rectangle_list_t-num_rectangles)
                          (set-cairo_rectangle_list_t-status! set-cairo_rectangle_list_t-rectangles!
                           set-cairo_rectangle_list_t-num_rectangles!)])
