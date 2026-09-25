#lang racket/base
;; Renders the same scenes with the native (Cairo/Pango) backend and the Skia backend of
;; racket/draw and compares them: a tolerant per-pixel difference (antialiasing and glyph
;; rasterization differ) and text extents (widths within 2%).
;;
;; The backend is chosen once per process, so each backend renders in a child process
;; (this module run with SKIA_COMPARE_OUT set); the parent compares the results.
;;   racket skia-compare.rkt              ; compare, print the metrics, fail on regressions
;;   SKIA_COMPARE_KEEP=dir racket ...     ; also keep both renderings as PNGs in dir
(require racket/class
         racket/draw
         racket/math
         racket/list
         racket/file
         racket/system
         racket/port)

(define W 160)
(define H 120)

;; ----------------------------------------
;; Scenes: name -> (dc -> void), all on a W x H white bitmap

(define (checker-bitmap alpha?)
  (define bm (make-bitmap 16 16 alpha?))
  (define dc (send bm make-dc))
  (unless alpha? (send dc clear))
  (send dc set-pen "black" 1 'transparent)
  (for* ([i 4] [j 4])
    (send dc set-brush (if (even? (+ i j)) (make-color 200 30 30 0.8) (make-color 30 30 200 0.4)) 'solid)
    (send dc draw-rectangle (* i 4) (* j 4) 4 4))
  bm)

(define (mask-bitmap)
  (define bm (make-bitmap 16 16 #f))
  (define dc (send bm make-dc))
  (send dc clear)
  (send dc set-brush "black" 'solid)
  (send dc draw-ellipse 0 0 16 16)
  bm)

(define scenes
  (list
   (cons 'shapes
         (lambda (dc)
           (send dc set-brush "orange" 'solid)
           (send dc set-pen "navy" 2 'solid)
           (send dc draw-rectangle 5 5 40 30)
           (send dc draw-rounded-rectangle 55 5 40 30 8)
           (send dc draw-ellipse 105 5 50 30)
           (send dc draw-polygon '((10 . 60) (40 . 45) (70 . 80) (20 . 90)))
           (send dc draw-line 80 50 150 110)
           (send dc draw-lines '((80 . 110) (100 . 60) (120 . 100) (150 . 55)))
           (send dc draw-spline 10 110 60 60 75 115)
           (send dc draw-point 5 115)))
   (cons 'shapes-smoothed
         (lambda (dc)
           (send dc set-smoothing 'smoothed)
           (send dc set-brush "orange" 'solid)
           (send dc set-pen "navy" 2 'solid)
           (send dc draw-rectangle 5 5 40 30)
           (send dc draw-rounded-rectangle 55 5 40 30 8)
           (send dc draw-ellipse 105 5 50 30)
           (send dc draw-polygon '((10 . 60) (40 . 45) (70 . 80) (20 . 90)) 0 0 'winding)
           (send dc draw-line 80 50 150 110)
           (send dc draw-spline 10 110 60 60 75 115)))
   (cons 'pens
         (lambda (dc)
           (for ([w '(0 1 2 5 9)] [i (in-naturals)])
             (for ([cap '(round projecting butt)] [j (in-naturals)])
               (send dc set-pen (new pen% [color "black"] [width w] [cap cap]))
               (send dc draw-line (+ 10 (* j 50)) (+ 10 (* i 12)) (+ 45 (* j 50)) (+ 10 (* i 12)))))
           (for ([s '(long-dash short-dash dot dot-dash)] [i (in-naturals)])
             (send dc set-pen "darkgreen" 1 s)
             (send dc draw-line 10 (+ 75 (* i 6)) 70 (+ 75 (* i 6)))
             (send dc set-pen "darkgreen" 3 s)
             (send dc draw-line 80 (+ 75 (* i 10)) 150 (+ 75 (* i 10))))
           (for ([j '(miter round bevel)] [i (in-naturals)])
             (send dc set-pen (new pen% [color "purple"] [width 6] [join j]))
             (send dc set-brush "white" 'transparent)
             (send dc draw-polygon (list (cons (+ 15 (* i 20)) 118) (cons (+ 20 (* i 20)) 105)
                                         (cons (+ 25 (* i 20)) 118))))))
   (cons 'brushes
         (lambda (dc)
           (send dc set-pen "black" 1 'solid)
           (for ([s '(solid hilite bdiagonal-hatch crossdiag-hatch fdiagonal-hatch cross-hatch horizontal-hatch vertical-hatch)]
                 [i (in-naturals)])
             (send dc set-brush "red" s)
             (send dc draw-rectangle (+ 5 (* (remainder i 4) 38)) (+ 5 (* (quotient i 4) 38)) 34 34))
           (send dc set-brush (make-color 0 0 255 0.3) 'solid)
           (send dc draw-ellipse 20 70 120 45)))
   (cons 'gradients
         (lambda (dc)
           (send dc set-pen "black" 1 'transparent)
           (send dc set-brush
                 (new brush% [gradient (make-object linear-gradient% 0 0 150 0
                                                    (list (list 0 (make-color 255 0 0))
                                                          (list 0.5 (make-color 0 255 0 0.5))
                                                          (list 1 (make-color 0 0 255))))]))
           (send dc draw-rectangle 5 5 150 50)
           (send dc set-brush
                 (new brush% [gradient (make-object radial-gradient% 80 90 5 80 90 30
                                                    (list (list 0 (make-color 255 255 0))
                                                          (list 1 (make-color 128 0 128))))]))
           (send dc draw-ellipse 45 60 70 58)))
   (cons 'clipping
         (lambda (dc)
           (define r1 (new region% [dc dc]))
           (send r1 set-ellipse 10 10 100 80)
           (define r2 (new region% [dc dc]))
           (send r2 set-rectangle 60 40 90 70)
           (send r1 xor r2)
           (send dc set-clipping-region r1)
           (send dc set-brush "teal" 'solid)
           (send dc set-pen "black" 3 'solid)
           (send dc draw-rectangle 0 0 W H)
           (send dc draw-line 0 0 W H)
           (send dc set-clipping-rect 20 20 40 40)
           (send dc set-brush "gold" 'solid)
           (send dc draw-ellipse 0 0 90 90)))
   (cons 'transforms
         (lambda (dc)
           (send dc set-brush "salmon" 'solid)
           (send dc set-pen "black" 2 'solid)
           (send dc set-origin 80 60)
           (send dc set-rotation (/ pi 7))
           (send dc set-scale 1.5 0.8)
           (send dc draw-rectangle -30 -20 60 40)
           (send dc set-initial-matrix (vector 1 0 0.3 1 0 0))
           (send dc set-scale 1 1)
           (send dc draw-ellipse -60 -50 30 20)))
   (cons 'text
         (lambda (dc)
           (for ([sz '(8 10 12 16 24)] [y '(2 14 28 46 70)])
             (send dc set-font (make-font #:size sz))
             (send dc draw-text "Hamburgefonts" 4 y))))
   (cons 'text-styles
         (lambda (dc)
           (for ([f (list (make-font #:size 12 #:family 'roman)
                          (make-font #:size 12 #:family 'modern)
                          (make-font #:size 12 #:family 'swiss)
                          (make-font #:size 12 #:weight 'bold)
                          (make-font #:size 12 #:style 'italic)
                          (make-font #:size 12 #:underlined? #t)
                          (make-font #:size 12 #:family 'decorative)
                          (make-font #:size 12 #:family 'script))]
                 [i (in-naturals)])
             (send dc set-font f)
             (send dc draw-text "Quick fox 123" 4 (+ 2 (* i 14))))))
   (cons 'text-transformed
         (lambda (dc)
           (send dc set-font (make-font #:size 14))
           (send dc set-text-foreground "darkred")
           (send dc draw-text "rotated" 20 110 #f 0 (/ pi 4))
           (send dc set-text-mode 'solid)
           (send dc set-text-background "lightblue")
           (send dc draw-text "solid bg" 80 10)
           (send dc set-scale 2 2)
           (send dc set-text-mode 'transparent)
           (send dc draw-text "x2" 45 30 #t)))
   (cons 'bitmaps
         (lambda (dc)
           (define cb (checker-bitmap #t))
           (define cb2 (checker-bitmap #f))
           (define m (mask-bitmap))
           (send dc set-brush "yellow" 'solid)
           (send dc draw-rectangle 0 60 W 60)
           (send dc draw-bitmap cb 5 5)
           (send dc draw-bitmap cb2 30 5)
           (send dc draw-bitmap cb2 55 5 'solid (send the-color-database find-color "black") m)
           (send dc set-alpha 0.5)
           (send dc draw-bitmap cb 80 5)
           (send dc set-alpha 1.0)
           (send dc draw-bitmap-section cb 5 70 4 4 8 8)
           (send dc set-scale 3 3)
           (send dc draw-bitmap-section cb 15 22 0 0 16 16)
           (send dc draw-bitmap cb 35 22 'solid (send the-color-database find-color "black") m)))
   ;; the Skia backend reuses the scaled image for repeated draws of an unchanged bitmap:
   ;; draws after changing the bitmap (by pixels and by drawing) must show the change
   (cons 'bitmaps-repeated
         (lambda (dc)
           (define cb (checker-bitmap #t))
           (define cdc (send cb make-dc))
           (define (row y)
             (for ([x '(2 22 42 62)]) (send dc draw-bitmap cb x y)))
           (send dc set-scale 1.5 1.5)
           (for ([sm '(smoothed unsmoothed)] [y0 '(2 42)])
             (send dc set-smoothing sm)
             (row y0)
             (send cb set-argb-pixels 4 4 4 4 (make-bytes 64 255))
             (row (+ y0 13))
             (send cdc set-brush "green" 'solid)
             (send cdc draw-ellipse 8 0 8 8)
             (row (+ y0 26)))
           ;; many sub-pixel phases of one bitmap (more than are remembered per bitmap)
           (send dc set-scale 1 1)
           (for* ([k 2] [i 70])
             (send dc draw-bitmap cb (+ 100 (* i 0.0137)) (+ 100 (* i 0.0071))))))
   (cons 'paths-arcs
         (lambda (dc)
           (send dc set-smoothing 'smoothed)
           (define p (new dc-path%))
           (send p move-to 10 10)
           (send p curve-to 60 0 40 60 90 30)
           (send p line-to 90 50)
           (send p arc 10 40 60 40 0 (* 1.5 pi))
           (send p close)
           (send p ellipse 100 10 50 30)
           (send dc set-brush "lightgreen" 'solid)
           (send dc set-pen "darkgreen" 2 'solid)
           (send dc draw-path p 0 0 'odd-even)
           (send dc set-brush "white" 'transparent)
           (for ([a '(0.5 1.5 3.0 5.0)] [i (in-naturals)])
             (send dc draw-arc (+ 5 (* i 38)) 85 32 30 0.3 a))
           (for ([r '(2 6 -0.25)] [i (in-naturals)])
             (send dc draw-rounded-rectangle (+ 100 (* i 18)) 50 15 30 r))))
   (cons 'text-path
         (lambda (dc)
           (send dc set-smoothing 'smoothed)
           (define p (new dc-path%))
           (send p text-outline (make-font #:size 40 #:weight 'bold) "Path" 10 20)
           (send dc set-brush "gold" 'solid)
           (send dc set-pen "black" 1 'solid)
           (send dc draw-path p)))))

;; strings x fonts for extents
(define extent-fonts
  (list (make-font #:size 12)
        (make-font #:size 9)
        (make-font #:size 24)
        (make-font #:size 12 #:family 'roman)
        (make-font #:size 12 #:family 'modern)
        (make-font #:size 12 #:family 'swiss)
        (make-font #:size 12 #:weight 'bold)
        (make-font #:size 12 #:style 'italic)
        (make-font #:size 13.5 #:hinting 'unaligned)))
(define extent-strings '("Hello, World!" "iiiiii" "WWWWW" "The quick brown fox jumps over the lazy dog." "0123456789" "a"))

;; ----------------------------------------
;; Child: render everything and write (hash 'scenes (hash name bytes) 'extents list 'ms n)

(define (render-all)
  (for/hash ([sc (in-list scenes)])
    (define bm (make-bitmap W H))
    (define dc (send bm make-dc))
    (send dc clear)
    ((cdr sc) dc)
    (define bstr (make-bytes (* 4 W H)))
    (send bm get-argb-pixels 0 0 W H bstr)
    (values (car sc) (cons bstr bm))))

(define (extents)
  (define dc (send (make-bitmap 1 1) make-dc))
  (for*/list ([f (in-list extent-fonts)] [s (in-list extent-strings)] [combine? '(#f #t)])
    (define-values (w h d a) (send dc get-text-extent s f combine?))
    (list (send f get-family) (send f get-size) (send f get-weight) (send f get-style) s combine? w h d)))

(define (char-metrics)
  (define dc (send (make-bitmap 1 1) make-dc))
  (for/list ([f (in-list extent-fonts)])
    (send dc set-font f)
    (list (send f get-family) (send f get-size) (send dc get-char-width) (send dc get-char-height))))

(define (child out-file keep-dir)
  (define results (render-all))
  (when keep-dir
    (for ([(k v) (in-hash results)])
      (send (cdr v) save-file (build-path keep-dir (format "~a-~a.png" k (getenv "PLT_DRAW_BACKEND"))) 'png)))
  ;; timing: render all scenes several times
  (collect-garbage)
  (define reps 20)
  (define start (current-inexact-milliseconds))
  (for ([i reps]) (render-all))
  (define ms (/ (- (current-inexact-milliseconds) start) reps))
  (with-output-to-file out-file #:exists 'truncate
    (lambda ()
      (write (list (for/hash ([(k v) (in-hash results)]) (values k (car v)))
                   (extents)
                   (char-metrics)
                   ms)))))

;; ----------------------------------------
;; Parent

(define (run-child backend dir keep-dir)
  (define out (build-path dir (format "~a.rktd" backend)))
  (define env (environment-variables-copy (current-environment-variables)))
  (environment-variables-set! env #"PLT_DRAW_BACKEND" (string->bytes/utf-8 (symbol->string backend)))
  (environment-variables-set! env #"SKIA_COMPARE_OUT" (string->bytes/utf-8 (path->string out)))
  (when keep-dir
    (environment-variables-set! env #"SKIA_COMPARE_KEEP" (string->bytes/utf-8 (path->string keep-dir))))
  (define ok?
    (parameterize ([current-environment-variables env])
      ;; a bare `racket` (found through PATH) is a relative exec-file that system* does not search
      (system* (let ([exe (find-system-path 'exec-file)])
                 (if (relative-path? exe)
                     (or (find-executable-path exe) exe)
                     exe))
               (path->string (this-file)))))
  (unless ok? (error 'skia-compare "~a renderer failed" backend))
  (call-with-input-file out read))

(define-values (this-dir this-name)
  (let-values ([(base name dir?) (split-path (variable-reference->module-source (#%variable-reference)))])
    (values base name)))
(define (this-file) (build-path this-dir this-name))

;; mean absolute difference per channel (0-255) and fraction of pixels with any channel
;; differing by more than 64
(define (pixel-diff a b)
  (define n (quotient (bytes-length a) 4))
  (for/fold ([sum 0] [bad 0] #:result (values (/ sum (* 4.0 n)) (/ bad (* 1.0 n))))
            ([i (in-range n)])
    (define d (for/fold ([m 0] [s 0] #:result (cons m s)) ([k 4])
                (define v (abs (- (bytes-ref a (+ (* 4 i) k)) (bytes-ref b (+ (* 4 i) k)))))
                (values (max m v) (+ s v))))
    (values (+ sum (cdr d)) (if ((car d) . > . 64) (add1 bad) bad))))

;; per scene: max mean difference and max fraction of strongly differing pixels
;; (measured on macOS 15 / Apple silicon: text-styles ~3.8 / 2.7%, bitmaps-repeated ~1.3 /
;; 0.3% (edges of a scaled 16x16 bitmap), everything else < 1 / 0.4%)
;; Text is rasterized by CoreText on Mac OS in both backends; on Unix the native side is
;; FreeType with fontconfig's hinting (Debian: hintslight), which Skia's rasterizer does not
;; reproduce exactly, so text scenes get wider tolerances there (metrics and placement still
;; match: see the extents check).
(define tolerances
  (if (eq? (system-type) 'unix)
      (hash 'text '(4.5 0.005) 'text-styles '(6.0 0.04) 'text-transformed '(3.0 0.025)
            'text-path '(2.0 0.02) 'bitmaps-repeated '(2.5 0.01))
      (hash 'text '(1.5 0.005) 'text-styles '(5.0 0.04) 'text-transformed '(2.0 0.015)
            'text-path '(1.5 0.01) 'bitmaps-repeated '(2.5 0.01))))
(define default-tolerance '(1.5 0.01))

(define (parent)
  (define dir (make-temporary-directory "skia-compare~a"))
  (define keep (let ([k (getenv "SKIA_COMPARE_KEEP")]) (and k (path->complete-path k))))
  (when keep (make-directory* keep))
  (define native (run-child 'native dir keep))
  (define skia (run-child 'skia dir keep))
  (delete-directory/files dir)
  (define failures 0)
  (define (fail! fmt . args)
    (set! failures (add1 failures))
    (apply printf (string-append "FAIL " fmt "\n") args))
  (printf "~a\n" "scene              mean|diff|  pixels>64")
  (for ([sc (in-list scenes)])
    (define k (car sc))
    (define-values (mean frac) (pixel-diff (hash-ref (car native) k) (hash-ref (car skia) k)))
    (define tol (hash-ref tolerances k default-tolerance))
    (printf "~a ~a  ~a%\n"
            (pad (symbol->string k) 18)
            (pad (real->decimal-string mean 3) 10)
            (real->decimal-string (* 100 frac) 2))
    (when (or (> mean (car tol)) (> frac (cadr tol)))
      (fail! "~a: mean ~a (max ~a), fraction ~a (max ~a)" k mean (car tol) frac (cadr tol))))
  ;; extents
  (define worst-w 0.0)
  (define worst-h 0.0)
  (for ([n (in-list (cadr native))] [s (in-list (cadr skia))])
    (define nw (list-ref n 6)) (define sw (list-ref s 6))
    (define nh (list-ref n 7)) (define sh (list-ref s 7))
    (define dw (if (zero? nw) (abs sw) (/ (abs (- sw nw)) nw)))
    (define dh (if (zero? nh) (abs sh) (/ (abs (- sh nh)) nh)))
    (set! worst-w (max worst-w dw))
    (set! worst-h (max worst-h dh))
    (when (> dw 0.02)
      (fail! "width ~s: native ~a skia ~a (~a%)" (take n 6) nw sw (real->decimal-string (* 100 dw) 1)))
    (when (> dh 0.10)
      (fail! "height ~s: native ~a skia ~a" (take n 6) nh sh)))
  (printf "text extents: worst width difference ~a%, worst height difference ~a% (~a measurements)\n"
          (real->decimal-string (* 100 worst-w) 2) (real->decimal-string (* 100 worst-h) 2)
          (length (cadr native)))
  (for ([n (in-list (caddr native))] [s (in-list (caddr skia))])
    (printf "char metrics ~a ~a: width ~a / ~a, height ~a / ~a (native / skia)\n"
            (car n) (cadr n)
            (real->decimal-string (caddr n) 3) (real->decimal-string (caddr s) 3)
            (real->decimal-string (cadddr n) 3) (real->decimal-string (cadddr s) 3)))
  (printf "render time per pass of all scenes: native ~a ms, skia ~a ms\n"
          (real->decimal-string (cadddr native) 2) (real->decimal-string (cadddr skia) 2))
  (unless (zero? failures)
    (error 'skia-compare "~a comparison(s) out of tolerance" failures)))

(define (pad s n) (if (< (string-length s) n) (string-append s (make-string (- n (string-length s)) #\space)) s))

(define (skia-available?)
  (with-handlers ([exn:fail? (lambda (e) #f)])
    (dynamic-require 'racket/draw/unsafe/skia 'skia-lib)
    #t))

(let ([out (getenv "SKIA_COMPARE_OUT")])
  (cond
    [out (child out (let ([k (getenv "SKIA_COMPARE_KEEP")]) (and k (string->path k))))]
    [(skia-available?) (parent)]
    [else (printf "skia-compare: skipped, libSkiaSharp is not available (set SKIA_LIB)\n")]))
