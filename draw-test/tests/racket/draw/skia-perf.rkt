#lang racket/base
;; racket/draw performance workloads for comparing the native (Cairo/Pango) and Skia
;; backends. Not a test (the `test` submodule is empty). The backend is chosen by
;; PLT_DRAW_BACKEND as usual.
;;
;;   racket skia-perf.rkt                  all workloads: median ms of 5 runs (after a warm-up)
;;   racket skia-perf.rkt -r 9 text ...    selected workloads, 9 runs
;;   racket skia-perf.rkt --profile NAME   one workload under the sampling profiler
;;   racket skia-perf.rkt --loop NAME SEC  repeat one workload for SEC seconds (for `sample`)
;;   racket skia-perf.rkt --compare 3 ...  3 rounds of alternating subprocesses, one per variant
;;                                         (default: native and skia); prints the minimum
;;   racket skia-perf.rkt --compare 3 -v before=PLT_DRAW_BACKEND=skia,PLTCOMPILEDROOTS=/x:same -v skia=PLT_DRAW_BACKEND=skia
;; Times are process CPU milliseconds on Mac OS (the least disturbed by other load), else wall.
(require racket/class
         racket/draw
         racket/list
         racket/cmdline
         racket/math
         (only-in ffi/unsafe get-ffi-obj _fun _int _uint64))

(module test racket/base)

(define bm (make-bitmap 800 600))
(define dc (send bm make-dc))
(define src (make-bitmap 64 64))
(let ([d (send src make-dc)])
  (send d set-brush "green" 'solid)
  (send d draw-ellipse 0 0 64 64))
(define big (make-bitmap 400 300))
(define px (make-bytes (* 4 800 600)))
(define png-bytes
  (let ([o (open-output-bytes)]) (send bm save-file o 'png) (get-output-bytes o)))

(define (reset-dc!)
  (send dc set-scale 1 1)
  (send dc set-origin 0 0)
  (send dc set-rotation 0)
  (send dc set-smoothing 'unsmoothed)
  (send dc set-font (make-font))
  (send dc set-pen "black" 1 'solid)
  (send dc set-brush "white" 'solid)
  (send dc set-clipping-region #f))

(define lazy-libs (make-hash))
(define (lib mod name) (hash-ref! lazy-libs (cons mod name) (lambda () (dynamic-require mod name))))

(define workloads
  (list
   (cons 'text-per-char-2000
         (lambda ()
           (for ([i 2000]) (send dc draw-text "The quick brown fox" (modulo i 600) (modulo (* 7 i) 580)))))
   (cons 'text-combined-2000
         (lambda ()
           (for ([i 2000]) (send dc draw-text "The quick brown fox" (modulo i 600) (modulo (* 7 i) 580) #t))))
   (cons 'text-extent-20000
         (lambda () (for ([i 20000]) (send dc get-text-extent "The quick brown fox"))))
   (cons 'text-varied-2000 ; distinct strings, like an editor's lines
         (lambda ()
           (for ([i 2000]) (send dc draw-text (format "(define (f~a x) (+ x ~a))" i (* i 7))
                                 (modulo i 600) (modulo (* 7 i) 580)))))
   (cons 'text-fonts-2000
         (lambda ()
           (for ([i 2000])
             (send dc set-font (make-font #:size (+ 8 (modulo i 17))
                                          #:family (vector-ref #(default roman modern swiss) (modulo i 4))
                                          #:weight (if (even? i) 'normal 'bold)))
             (send dc draw-text "Mixed fonts 123" (modulo i 600) (modulo (* 7 i) 580)))))
   (cons 'rects-colors-5000 ; as guibench's canvas: a new brush color per rectangle
         (lambda ()
           (send dc set-pen "black" 1 'solid)
           (for ([i 5000])
             (send dc set-brush (make-object color% (modulo (* i 7) 255) 100 150) 'solid)
             (send dc draw-rectangle (modulo (* i 13) 700) (modulo (* i 29) 560) 30 20))))
   (cons 'ellipses-smoothed-5000
         (lambda ()
           (send dc set-smoothing 'smoothed)
           (send dc set-brush "red" 'solid)
           (for ([i 5000]) (send dc draw-ellipse (modulo i 700) (modulo (* 3 i) 500) 40 30))))
   (cons 'lines-1px-5000
         (lambda ()
           (send dc set-pen "blue" 1 'solid)
           (for ([i 5000]) (send dc draw-line (modulo i 700) 0 (modulo (* 3 i) 800) 600))))
   (cons 'dashed-lines-5000
         (lambda ()
           (send dc set-pen "blue" 3 'long-dash)
           (for ([i 5000]) (send dc draw-line (modulo i 700) 0 (modulo (* 3 i) 800) 600))))
   (cons 'polygon-smoothed-2000
         (lambda ()
           (send dc set-smoothing 'smoothed)
           (send dc set-brush "orange" 'solid)
           (define pts (for/list ([k 12]) (cons (* 30 (cos (* k (/ pi 6)))) (* 30 (sin (* k (/ pi 6)))))))
           (for ([i 2000]) (send dc draw-polygon pts (modulo i 700) (modulo (* 3 i) 500)))))
   (cons 'bitmap-64-5000
         (lambda () (for ([i 5000]) (send dc draw-bitmap src (modulo i 700) (modulo (* 3 i) 500)))))
   (cons 'bitmap-400x300-500
         (lambda () (for ([i 500]) (send dc draw-bitmap big (modulo i 400) (modulo (* 3 i) 300)))))
   (cons 'bitmap-composite-900x700-50 ; as racket/gui's skia platform composites a canvas
         (lambda ()
           (define-values (src dst) (composite-bitmaps))
           (define d (send dst make-dc))
           (for ([i 50]) (send d draw-bitmap src 0 0))))
   (cons 'bitmap-scaled-2000
         (lambda ()
           (send dc set-scale 1.7 1.7)
           (for ([i 2000]) (send dc draw-bitmap src (modulo i 400) (modulo (* 3 i) 300)))))
   (cons 'bitmap-scaled-smoothed-2000
         (lambda ()
           (send dc set-scale 1.7 1.7)
           (send dc set-smoothing 'smoothed)
           (for ([i 2000]) (send dc draw-bitmap src (modulo i 400) (modulo (* 3 i) 300)))))
   (cons 'bitmap-section-2000
         (lambda ()
           (for ([i 2000]) (send dc draw-bitmap-section src (modulo i 700) (modulo (* 3 i) 500) 8 8 40 40))))
   (cons 'argb-get+set-800x600-10
         (lambda ()
           (for ([i 10])
             (send bm get-argb-pixels 0 0 800 600 px)
             (send bm set-argb-pixels 0 0 800 600 px))))
   (cons 'png-write-800x600-10
         (lambda () (for ([i 10]) (send bm save-file (open-output-bytes) 'png))))
   (cons 'png-read-800x600-10
         (lambda () (for ([i 10]) (read-bitmap (open-input-bytes png-bytes) 'png))))
   (cons 'pict-scene
         (lambda ()
           (define vc-append (lib 'pict 'vc-append))
           (define hc-append (lib 'pict 'hc-append))
           (define text (lib 'pict 'text))
           ((lib 'pict 'pict->bitmap)
            ((lib 'pict 'scale)
             (vc-append 10
                        (hc-append 10 ((lib 'pict 'standard-fish) 100 50) ((lib 'pict 'jack-o-lantern) 80)
                                   ((lib 'pict/face 'face) 'happy))
                        (hc-append 10 ((lib 'pict 'cloud) 80 50) ((lib 'pict/flash 'filled-flash) 60 40)
                                   ((lib 'pict 'rotate) (text "rotated" 'roman 20) 0.5))
                        (apply vc-append (for/list ([f '(default roman modern swiss)])
                                           (text (format "The quick brown fox (~a)" f) f 14))))
             2))))
   (cons 'htdp-scene
         (lambda ()
           (define place-image (lib '2htdp/image 'place-image))
           (define scene
             (for/fold ([sc ((lib '2htdp/image 'empty-scene) 600 400)]) ([i 60])
               (place-image (if (even? i)
                                ((lib '2htdp/image 'rotate) (* 7 i)
                                                            ((lib '2htdp/image 'overlay)
                                                             ((lib '2htdp/image 'text) (format "~a" i) 12 "black")
                                                             ((lib '2htdp/image 'star) 20 "solid" "gold")))
                                ((lib '2htdp/image 'above) ((lib '2htdp/image 'circle) 10 "outline" "red")
                                                           ((lib '2htdp/image 'rectangle) 30 10 "solid" "blue")))
                            (modulo (* 37 i) 600) (modulo (* 53 i) 400) sc)))
           (define b (make-bitmap 600 400))
           ((lib 'mrlib/image-core 'render-image) scene (send b make-dc) 0 0)))
   (cons 'plot-2d
         (lambda ()
           ((lib 'plot/no-gui 'plot-bitmap)
            (list ((lib 'plot/no-gui 'function) sin -5 5 #:label "sin")
                  ((lib 'plot/no-gui 'function) cos -5 5 #:style 'long-dash #:label "cos")
                  ((lib 'plot/no-gui 'points) (for/list ([i 50]) (vector (- (/ i 5) 5) (sin (* i 0.7))))))
            #:width 600 #:height 400)))
   (cons 'plot-3d
         (lambda ()
           ((lib 'plot/no-gui 'plot3d-bitmap)
            ((lib 'plot/no-gui 'surface3d) (lambda (x y) (* (sin x) (cos y))) -3 3 -3 3)
            #:width 600 #:height 400)))
   ;; racket/gui (only when named; the platform is chosen as usual, e.g. PLT_GUI_BACKEND=skia
   ;; and PLT_SKIA_HOST): a 900x700 frame with a canvas painting 1500 rectangles and 150
   ;; texts (as guibench.rkt), or an editor. The CPU time includes rendering and presenting
   ;; the window, whichever thread does it.
   (cons 'gui-canvas-30
         (lambda ()
           (define c (gui-canvas))
           (for ([i 30]) (send c refresh-now) ((lib 'racket/gui/base 'yield)))
           (gui-settle)))
   (cons 'gui-typing-600
         (lambda ()
           (define t (gui-editor #f))
           (for ([i 600])
             (send t insert (if (zero? (modulo i 60)) "\n" "x"))
             (when (zero? (modulo i 20)) ((lib 'racket/gui/base 'yield))))
           (gui-settle)))
   (cons 'gui-scroll-40
         (lambda ()
           (define t (gui-editor #t))
           (for ([i 20]) (send t move-position 'down #f 'page) ((lib 'racket/gui/base 'yield)))
           (for ([i 20]) (send t move-position 'up #f 'page) ((lib 'racket/gui/base 'yield)))
           (gui-settle)))))

;; a canvas-like bitmap (alpha channel, opaque content) and a window-like one (no alpha)
(define composite-bitmaps
  (let ([bms #f])
    (lambda ()
      (unless bms
        (define src (make-bitmap 900 700 #t))
        (define d (send src make-dc))
        (send d set-background "white")
        (send d clear)
        (for ([i 300])
          (send d set-brush (make-object color% (modulo (* i 7) 255) 100 150) 'solid)
          (send d draw-rectangle (modulo (* i 13) 800) (modulo (* i 29) 650) 60 40))
        (set! bms (cons src (make-bitmap 900 700 #f))))
      (values (car bms) (cdr bms)))))

(define gui-frames (make-hash))
(define (gui-frame kind make-content)
  (hash-ref! gui-frames kind
             (lambda ()
               (define f (new (lib 'racket/gui/base 'frame%) [label "skia-perf"] [width 900] [height 700]))
               (define content (make-content f))
               (send f show #t)
               (gui-settle)
               content)))
(define (gui-settle)
  (define yield (lib 'racket/gui/base 'yield))
  (yield)
  (sleep 0.02)
  (yield))
(define (gui-canvas)
  (gui-frame 'canvas
             (lambda (f)
               (new (lib 'racket/gui/base 'canvas%)
                    [parent f]
                    [paint-callback
                     (lambda (c dc)
                       (for ([i 1500])
                         (send dc set-brush (make-object color% (modulo (* i 7) 255) 100 150) 'solid)
                         (send dc draw-rectangle (modulo (* i 13) 500) (modulo (* i 29) 600) 30 20))
                       (for ([i 150]) (send dc draw-text (format "line ~a" i) 10 (* i 4))))]))))
(define (gui-editor long?)
  (define t
    (gui-frame (if long? 'long-editor 'editor)
               (lambda (f)
                 (define ec (new (lib 'racket/gui/base 'editor-canvas%) [parent f]))
                 (define t (new (lib 'racket/gui/base 'text%)))
                 (send ec set-editor t)
                 (when long?
                   (for ([i 400])
                     (send t insert (format "(define (line-~a x) (+ x ~a)) ; some more text here\n" i (* i i))))
                   (send t set-position 0))
                 t)))
  (unless long? (send t erase))
  t)

(define (run-one name)
  (define thunk (cdr (or (assq name workloads) (error 'skia-perf "unknown workload: ~a" name))))
  (reset-dc!)
  (thunk))

;; Process CPU time (the machine may be busy with other work), in ms; wall time where the
;; OS offers no fine-grained CPU clock.
(define cpu-ms
  (let ([f (and (eq? (system-type) 'macosx)
                (get-ffi-obj 'clock_gettime_nsec_np #f (_fun _int -> _uint64) (lambda () #f)))])
    (if f
        (lambda () (/ (f 12) 1e6)) ; CLOCK_PROCESS_CPUTIME_ID
        (lambda () (current-inexact-monotonic-milliseconds)))))

(define (time-one name)
  (collect-garbage 'minor)
  (define t (cpu-ms))
  (run-one name)
  (- (cpu-ms) t))

(define (median l)
  (define s (sort l <))
  (define n (length s))
  (if (odd? n) (list-ref s (quotient n 2)) (/ (+ (list-ref s (sub1 (quotient n 2))) (list-ref s (quotient n 2))) 2)))

(define runs 5)
(define mode 'time)
(define rounds 3)
(define variants '())
(define loop-secs 5.0)
(define names
  (command-line
   #:once-each
   [("-r" "--runs") n "runs per workload (median)" (set! runs (string->number n))]
   [("--profile") "profile the (single) workload" (set! mode 'profile)]
   [("--loop") secs "repeat the (single) workload for secs seconds" (set! mode 'loop)
               (set! loop-secs (string->number secs))]
   [("--compare") n "rounds of alternating subprocesses" (set! mode 'compare) (set! rounds (string->number n))]
   #:multi
   [("-v" "--variant") v "label=VAR=VAL,VAR=VAL (for --compare)" (set! variants (append variants (list v)))]
   #:args names
   (if (null? names) (map car workloads) (map string->symbol names))))

(case mode
  [(time)
   (printf "backend: ~a (process CPU ms: median [min-max] of ~a runs)\n" (or (getenv "PLT_DRAW_BACKEND") "native") runs)
   (for ([name (in-list names)])
     (run-one name) ; warm-up (fonts, library loading)
     (define ts (for/list ([i runs]) (time-one name)))
     (printf "~a\t~a\t[~a-~a]\n" name
             (/ (round (* 10 (median ts))) 10.0)
             (/ (round (* 10 (apply min ts))) 10.0)
             (/ (round (* 10 (apply max ts))) 10.0)))]
  [(compare)
   (define vs
     (for/list ([v (in-list (if (null? variants)
                                '("native=PLT_DRAW_BACKEND=native" "skia=PLT_DRAW_BACKEND=skia")
                                variants))])
       (define m (regexp-match #rx"^([^=]+)=(.*)$" v))
       (cons (cadr m)
             (for/list ([kv (in-list (regexp-split #rx"," (caddr m)))])
               (define m2 (regexp-match #rx"^([^=]+)=(.*)$" kv))
               (cons (cadr m2) (caddr m2))))))
   (define results (make-hash)) ; (cons label name) -> list of (cons median min)
   (for* ([r (in-range rounds)] [v (in-list vs)])
     (define env (environment-variables-copy (current-environment-variables)))
     (for ([kv (in-list (cdr v))])
       (environment-variables-set! env (string->bytes/utf-8 (car kv)) (string->bytes/utf-8 (cdr kv))))
     (define out
       (parameterize ([current-environment-variables env])
         (with-output-to-string
           (lambda ()
             (apply system* (find-system-path 'exec-file)
                    (path->string (syntax-source #'here))
                    "-r" (number->string runs)
                    (map symbol->string names))))))
     (for ([line (in-list (regexp-split #rx"\n" out))])
       (define m (regexp-match #rx"^([^\t]+)\t([0-9.]+)\t\\[([0-9.]+)-" line))
       (when m
         (hash-update! results (cons (car v) (string->symbol (cadr m)))
                       (lambda (l) (cons (cons (string->number (caddr m)) (string->number (cadddr m))) l))
                       '()))))
   (printf "process CPU ms, minimum over ~a rounds x ~a runs (median of the rounds' medians)\n" rounds runs)
   (printf "workload~a\n" (apply string-append (for/list ([v (in-list vs)]) (format "\t~a" (car v)))))
   (for ([name (in-list names)])
     (printf "~a~a\n" name
             (apply string-append
                    (for/list ([v (in-list vs)])
                      (define l (hash-ref results (cons (car v) name) '()))
                      (if (null? l)
                          "\t-"
                          (format "\t~a (~a)" (apply min (map cdr l))
                                  (/ (round (* 10 (median (map car l)))) 10.0)))))))]
  [(profile)
   (define name (car names))
   (run-one name)
   ((dynamic-require 'profile 'profile-thunk)
    (lambda () (for ([i runs]) (run-one name)))
    #:delay 0.001)]
  [(loop)
   (define name (car names))
   (run-one name)
   (printf "looping ~a (pid ~a)\n" name (getpid))
   (flush-output)
   (define end (+ (current-inexact-milliseconds) (* 1000 loop-secs)))
   (let loop ([n 0])
     (if (< (current-inexact-milliseconds) end)
         (begin (run-one name) (loop (add1 n)))
         (printf "~a iterations\n" n)))])

;; a shown frame would keep `racket` running
(flush-output)
(exit 0)

(require (only-in racket/os getpid)
         (only-in racket/system system*)
         (only-in racket/port with-output-to-string))
