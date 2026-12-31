#lang racket/base
(require racket/class
         racket/draw
         rackunit)

;; Check that a bitmap counts for as much memory as its pixels take, so
;; that the garbage collector runs often enough

(define (memory-use)
  (for ([i (in-range 4)]) (collect-garbage))
  (current-memory-use))

(define (memory-for make)
  (define before (memory-use))
  (define bm (make))
  (define after (memory-use))
  (send bm get-width) ; keeps `bm` until here
  (- after before))

(define size 1000)
(define (check-memory scale make)
  (define pixels (* 4 size size scale scale))
  (define counted (memory-for make))
  (check-true (< (abs (- counted pixels)) 500000)
              (format "scale ~a: counted ~a for ~a bytes of pixels" scale counted pixels)))

(void (memory-for (lambda () (make-bitmap 10 10)))) ; set up first
(for ([scale '(1.0 1.5 2.0)])
  (check-memory scale (lambda () (make-bitmap size size #:backing-scale scale)))
  (check-memory scale (lambda () (make-bitmap size size #f #:backing-scale scale))))
