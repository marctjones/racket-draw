#lang racket/base
(require racket/class
         racket/draw
         racket/file
         ffi/unsafe
         openssl/libcrypto)

;; Shows whether faults that have an issue but no patch yet are there
;; on this system, and which OpenSSL Racket loads. Prints one row for each.

(define (row issue what result)
  (printf "| ~a | ~a | ~a |\n" issue what result))

(printf "| Issue | Check | Result |\n|---|---|---|\n")

;; 81: a horizontal spline should cover one or two rows
(define (spline-rows smoothing)
  (define bm (make-bitmap 120 200))
  (define dc (send bm make-dc))
  (send dc set-smoothing smoothing)
  (send dc set-pen "black" 1 'solid)
  (send dc set-scale 0.1 1)
  (send dc draw-spline 100 100 600 100 1100 100)
  (define pixels (make-bytes (* 4 120 200)))
  (send bm get-argb-pixels 0 0 120 200 pixels)
  (define rows (for/list ([y (in-range 200)]
                          #:when (for/or ([x (in-range 120)])
                                   (positive? (bytes-ref pixels (* 4 (+ x (* y 120)))))))
                 y))
  (if (null? rows)
      "nothing drawn"
      (format "rows ~a to ~a" (apply min rows) (apply max rows))))
(for ([smoothing '(smoothed aligned)])
  (row 81 (format "horizontal spline at y=100, ~a" smoothing) (spline-rows smoothing)))

;; 82: files that end early
(define jpeg (file->bytes (collection-file-path "wizard-image.jpg" "icons")))
(define png
  (let ([o (open-output-bytes)])
    (send (read-bitmap (open-input-bytes jpeg)) save-file o 'png)
    (get-output-bytes o)))
(for ([name '("JPEG" "PNG")]
      [content (list jpeg png)])
  (row 82 (format "~a cut in half" name)
       (with-handlers ([exn:fail? (lambda (e) (regexp-replace* #rx"[\n|]+ *" (exn-message e) "; "))])
         (read-bitmap (open-input-bytes (subbytes content 0 (quotient (bytes-length content) 2))))
         "no error")))

;; 83: memory that the collector counts for a bitmap
(for ([scale '(1.0 2.0)])
  (for ([i (in-range 4)]) (collect-garbage))
  (define before (current-memory-use))
  (define bm (make-bitmap 1000 1000 #:backing-scale scale))
  (collect-garbage)
  (row 83 (format "1000x1000 bitmap at scale ~a, pixels take ~a MB" scale (* 4 scale scale))
       (format "counted ~a MB" (/ (round (/ (- (current-memory-use) before) 100000.0)) 10)))
  (void (send bm get-width)))

(row 84 "OpenSSL that Racket loads"
     (if libcrypto
         ((get-ffi-obj 'OpenSSL_version libcrypto (_fun _int -> _string)) 0)
         "none"))
