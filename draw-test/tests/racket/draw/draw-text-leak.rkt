#lang racket/base
(require racket/class
         racket/draw
         ffi/unsafe)

;; Check that `draw-text` frees its glyph buffer when a string can't
;; use the single-font fast path. The buffer is allocated outside the
;; garbage-collected heap, so look at the size of the process.

(define (process-kb)
  (collect-garbage)
  (collect-garbage)
  (case (system-type)
    [(windows)
     ;; PagefileUsage in PROCESS_MEMORY_COUNTERS: two 32-bit fields
     ;; and then six pointer-sized fields are before it
     (define kernel32 (ffi-lib "kernel32"))
     (define word (ctype-sizeof _intptr))
     (define size (+ 8 (* 8 word)))
     (define counters (malloc size 'raw))
     (define ok?
       ((get-ffi-obj 'K32GetProcessMemoryInfo kernel32 (_fun _pointer _pointer _uint32 -> _bool))
        ((get-ffi-obj 'GetCurrentProcess kernel32 (_fun -> _pointer)))
        counters
        size))
     (define bytes (ptr-ref (ptr-add counters (+ 8 (* 6 word))) _uintptr))
     (free counters)
     (and ok? (quotient bytes 1024))]
    [else
     (define pid ((get-ffi-obj 'getpid #f (_fun -> _int))))
     (define-values (p out in err)
       (subprocess #f #f #f "/bin/ps" "-o" "rss=" "-p" (number->string pid)))
     (close-output-port in)
     (define kb (read out))
     (close-input-port out)
     (close-input-port err)
     (subprocess-wait p)
     kb]))

(define dc (send (make-bitmap 400 60) make-dc))
;; Usually needs a second font for the last character:
(define str (string-append (make-string 399 #\a) "\u4E2D"))
(define (draw n)
  (for ([i (in-range n)])
    (send dc draw-text str 0 0)))

(draw 500) ; fill caches
(define before (process-kb))
(draw 5000)
(define growth (- (process-kb) before))

;; A leak of the buffer is 20 bytes per character per draw,
;; which is about 39000 KB here
(unless (growth . < . 15000)
  (error 'draw-text-leak "process grew by ~a KB" growth))
