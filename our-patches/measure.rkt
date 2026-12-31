#lang racket/base
(require racket/class
         racket/draw
         racket/list
         racket/math
         ffi/unsafe)

;; Measures what our patches change. "compare.rkt" runs it on the
;; unpatched and the patched code. Prints one line per measurement:
;; name, tab, value, tab, unit. With the argument "times", only the
;; short times that `compare.rkt` measures with a control.

(define (report name value unit)
  (printf "~a\t~a\t~a\n" name (/ (round (* 100.0 value)) 100.0) unit))

(define (median l) (list-ref (sort l <) (quotient (length l) 2)))

;; Median milliseconds for one call of `thunk`
(define (time-ms thunk #:runs [runs 9] #:per-run [n 1])
  (for ([i (in-range n)]) (thunk))
  (median
   (for/list ([i (in-range runs)])
     (collect-garbage)
     (define start (current-inexact-milliseconds))
     (for ([i (in-range n)]) (thunk))
     (/ (- (current-inexact-milliseconds) start) n))))

;; The same as in "draw-text-leak.rkt"
(define (process-kb #:collect? [collect? #t])
  (when collect? (for ([i (in-range 3)]) (collect-garbage) (sleep 0.02)))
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

;; ----------------------------------------
;; draw-text

(define (measure-text #:memory? memory?)
  (define dc (send (make-bitmap 400 60) make-dc))
  (define (draw s n) (for ([i (in-range n)]) (send dc draw-text s 0 0)))
  (for ([(name str) (in-dict* `(("one font, 20 characters" . ,(make-string 20 #\a))
                                ("one font, 400 characters" . ,(make-string 400 #\a))
                                ("two fonts, 20 characters" . ,(string-append (make-string 19 #\a) "\u4E2D"))
                                ("two fonts, 400 characters" . ,(string-append (make-string 399 #\a) "\u4E2D"))))])
    (define n (if (> (string-length str) 100) 200 2000))
    (report (string-append "draw-text, " name ": time per draw")
            (* 1000 (time-ms #:per-run n (lambda () (draw str 1)))) "us")
    (when memory?
      (draw str 1000)
      (define before (process-kb))
      (draw str 10000)
      (report (string-append "draw-text, " name ": growth in 10000 draws")
              (- (process-kb) before) "KB"))))

(define (in-dict* l) (in-parallel (map car l) (map cdr l)))

;; ----------------------------------------
;; JPEG

;; A photo-like image: smooth areas with some noise
(define (make-jpeg w h)
  (define bstr (make-bytes (* 4 w h) 255))
  (random-seed 1)
  (for* ([y (in-range h)] [x (in-range w)])
    (define p (* 4 (+ x (* y w))))
    (define noise (random 24))
    (define (put! i v) (bytes-set! bstr (+ p i) (max 0 (min 255 (+ noise (exact-floor v))))))
    (put! 1 (+ 110 (* 100 (sin (/ x 170.0)))))
    (put! 2 (+ 110 (* 100 (sin (/ y 130.0)))))
    (put! 3 (+ 110 (* 100 (sin (/ (+ x y) 210.0))))))
  (define bm (make-bitmap w h #f))
  (send bm set-argb-pixels 0 0 w h bstr)
  (define o (open-output-bytes))
  (send bm save-file o 'jpeg 85)
  (get-output-bytes o))

(define (document kind bm w h)
  (define o (open-output-bytes))
  (define dc
    (case kind
      [("SVG") (new svg-dc% [width w] [height h] [output o])]
      [else (new (if (equal? kind "PDF") pdf-dc% post-script-dc%)
                 [interactive #f] [width w] [height h] [output o])]))
  (send dc start-doc "measure")
  (send dc start-page)
  (send dc draw-bitmap bm 0 0)
  (send dc end-page)
  (send dc end-doc)
  (bytes-length (get-output-bytes o)))

(define (measure-jpeg)
  (for ([w '(400 2000)] [h '(300 1500)])
    (define jpeg (make-jpeg w h))
    (define size (format "~ax~a" w h))
    (report (format "JPEG ~a: file" size) (/ (bytes-length jpeg) 1024) "KB")
    (for ([save? '(#t #f)])
      (define (name what)
        (format "JPEG ~a, ~a: ~a" size (if save? "data saved" "data not saved") what))
      (define (load)
        (read-bitmap (open-input-bytes jpeg) 'jpeg #:save-data-from-file? save?))
      (report (name "load") (time-ms load) "ms")
      (define bm (load))
      (define to (send (make-bitmap w h) make-dc))
      (report (name "draw to a bitmap") (time-ms (lambda () (send to draw-bitmap bm 0 0))) "ms")
      (for ([kind '("PDF" "PostScript" "SVG")])
        (report (name (string-append kind " time")) (time-ms #:runs 5 (lambda () (document kind bm w h))) "ms")
        (report (name (string-append kind " size")) (/ (document kind bm w h) 1024) "KB")))
    ;; Memory for a bitmap that is kept
    (when (= w 2000)
      (define (load) (read-bitmap (open-input-bytes jpeg) 'jpeg #:save-data-from-file? #t))
      (for ([i (in-range 5)]) (load))
      (define before (process-kb))
      (define kept (for/list ([i (in-range 10)]) (load)))
      (report (format "JPEG ~a, data saved: memory for one bitmap" size)
              (/ (- (process-kb) before) 10) "KB")
      (void (send (last kept) get-width)))))

;; ----------------------------------------
;; draw-spline

(define (measure-spline)
  (define dc (send (make-bitmap 400 400) make-dc))
  (for ([smoothing '(smoothed aligned)])
    (send dc set-smoothing smoothing)
    (report (format "draw-spline, ~a: time per draw" smoothing)
            (* 1000 (time-ms #:per-run 2000 (lambda () (send dc draw-spline 10 10 200 350 390 10)))) "us")))

;; ----------------------------------------
;; Reading a whole PNG file (for JPEG, see above)

(define (measure-png)
  (define bm (read-bitmap (open-input-bytes (make-jpeg 1000 750)) 'jpeg))
  (define o (open-output-bytes))
  (send bm save-file o 'png)
  (define png (get-output-bytes o))
  (report "PNG 1000x750: load" (time-ms (lambda () (read-bitmap (open-input-bytes png) 'png))) "ms"))

;; ----------------------------------------
;; Bitmaps that are used once, such as for an animation

(define (measure-bitmaps)
  (for ([scale '(1.0 2.0)])
    (define (use-one)
      (define dc (send (make-bitmap 1000 1000 #:backing-scale scale) make-dc))
      (send dc draw-rectangle 10 10 500 500))
    (define start-kb (process-kb))
    (define start-gc (current-gc-milliseconds))
    (define-values (ms peak-kb)
      (for/fold ([ms 0] [peak-kb 0]) ([i (in-range 40)])
        (define start (current-inexact-milliseconds))
        (for ([j (in-range 5)]) (use-one))
        (values (+ ms (- (current-inexact-milliseconds) start))
                (max peak-kb (process-kb #:collect? #f)))))
    (define (name what) (format "200 bitmaps of 1000x1000 at scale ~a, used once: ~a" scale what))
    (report (name "highest memory") (/ (- peak-kb start-kb) 1024) "MB")
    (report (name "time for each") (/ ms 200) "ms")
    (report (name "of that, garbage collection")
            (/ (max 0 (- (current-gc-milliseconds) start-gc)) 200) "ms")))

(define times-only? (equal? (current-command-line-arguments) (vector "times")))
(measure-text #:memory? (not times-only?))
(measure-spline)
(measure-png)
(unless times-only?
  (measure-bitmaps)
  (measure-jpeg))
