#lang racket/base
(require racket/class
         racket/draw)

;; Check that `draw-text` frees its glyph buffer when a string can't
;; use the single-font fast path. The buffer is allocated outside the
;; garbage-collected heap, so look at the size of the process, which
;; is easy to get at only on Linux.

(define statm "/proc/self/statm")

(define (resident-kb)
  (collect-garbage)
  (collect-garbage)
  (* 4 (call-with-input-file statm (lambda (i) (read i) (read i)))))

(when (file-exists? statm)
  (define dc (send (make-bitmap 400 60) make-dc))
  ;; Usually needs a second font for the last character:
  (define str (string-append (make-string 399 #\a) "\u4E2D"))
  (define (draw n)
    (for ([i (in-range n)])
      (send dc draw-text str 0 0)))

  (draw 500) ; fill caches
  (define before (resident-kb))
  (draw 5000)
  (define growth (- (resident-kb) before))

  ;; A leak of the buffer is 20 bytes per character per draw,
  ;; which is about 39000 KB here
  (unless (growth . < . 15000)
    (error 'draw-text-leak "process grew by ~a KB" growth)))
