#lang racket/base
(require racket/class
         racket/draw
         rackunit)

;; Check that the end point of `draw-spline` is aligned to pixels in
;; each direction using that direction's scale: a straight spline must
;; touch the same rows and columns as a line between its end points

(define size 120)

;; Rows and columns of pixels that `draw` touches
(define (extent smoothing x-scale y-scale draw)
  (define bm (make-bitmap size size))
  (define dc (send bm make-dc))
  (send dc set-smoothing smoothing)
  (send dc set-pen "black" 1 'solid)
  (send dc set-scale x-scale y-scale)
  (draw dc)
  (define pixels (make-bytes (* 4 size size)))
  (send bm get-argb-pixels 0 0 size size pixels)
  (define-values (rows columns)
    (for*/fold ([rows '()] [columns '()])
               ([y (in-range size)]
                [x (in-range size)]
                #:when (positive? (bytes-ref pixels (* 4 (+ x (* y size))))))
      (values (cons y rows) (cons x columns))))
  (list (apply min rows) (apply max rows) (apply min columns) (apply max columns)))

(for* ([smoothing '(unsmoothed aligned smoothed)]
       [scales '((1 1) (0.1 1) (1 0.1) (0.25 0.5) (2 1))])
  (define-values (x-scale y-scale) (apply values scales))
  (define (x v) (/ v x-scale))
  (define (y v) (/ v y-scale))
  (for ([end '((110 60) (60 110) (110 110))])
    (define-values (x1 y1 x3 y3) (values (x 10) (y 10) (x (car end)) (y (cadr end))))
    (for ([y1 (list y1 y3)]) ; also horizontal
      (check-equal? (extent smoothing x-scale y-scale
                            (lambda (dc) (send dc draw-spline x1 y1 (/ (+ x1 x3) 2) (/ (+ y1 y3) 2) x3 y3)))
                    (extent smoothing x-scale y-scale
                            (lambda (dc) (send dc draw-line x1 y1 x3 y3)))
                    (format "~a, scale ~a, to ~a" smoothing scales end)))))
