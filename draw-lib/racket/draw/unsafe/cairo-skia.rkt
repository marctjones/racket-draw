#lang racket/base
;; The Cairo API that racket/draw uses ("cairo-native.rkt"), implemented over Skia.
;;
;; The provided names, cpointer tags, C structs, enums and helpers are the same as in
;; "cairo-native.rkt". Objects (cairo_t, surfaces, patterns, font options) are Racket
;; structs that are also cpointers (prop:cpointer to a small tagged block), so
;; `cpointer?`, `ptr-equal?` and `_cairo_t`-typed FFI arguments keep working.
;;
;; Model (as in Cairo):
;;  * the current path lives in device space: points are transformed by the CTM when they
;;    are appended; `cairo_copy_path` and the extents functions map back to user space;
;;  * the gstate (CTM, source + the CTM at `cairo_set_source`, stroke parameters, fill rule,
;;    operator, antialias, clip) is saved and restored by cairo_save/cairo_restore;
;;  * the clip is a list of device-space paths; it is applied lazily to the target's Skia
;;    canvas right before drawing (a canvas can be shared by several cairo_t's);
;;  * fills draw the device path with an identity canvas matrix; strokes and text draw in
;;    user space with the canvas matrix set to the CTM, so pens transform as in Cairo;
;;  * image surfaces are raster Skia surfaces over malloc'd premultiplied BGRA memory, which
;;    is exactly Cairo's native-endian ARGB32 on little-endian machines, so bitmap.rkt's
;;    direct pixel access works unchanged.
;; All entry points run in atomic mode when called from racket/draw; they must not block
;; and should not raise for ordinary inputs.
(require ffi/unsafe
         ffi/unsafe/alloc
         ffi/unsafe/atomic
         racket/flonum
         racket/math
         "skia.rkt"
         "skia-config.rkt"
         "../private/utils.rkt")

(provide _cairo_t
         _cairo_surface_t
         _cairo_pattern_t
         _cairo_font_options_t)

(define-syntax-rule (provide-protected id ...)
  (provide (protect-out id ...)))

(define-syntax-rule (define/pp (id . args) body ...)
  (begin
    (define (id . args) body ...)
    (provide (protect-out id))))

(define-syntax-rule (define/pp-wrapped id wrapper proc)
  (begin
    (define id (wrapper proc))
    (provide (protect-out id))))

;; ------------------------------------------------------------------------
;; C types shared with the native binding

(define _cairo_surface_t (_cpointer 'cairo_surface_t))
(define _cairo_t (_cpointer 'cairo_t))
(define _cairo_pattern_t (_cpointer 'cairo_pattern_t))
(define _cairo_font_options_t (_cpointer/null 'cairo_font_options_t))

(define-cstruct _cairo_matrix_t ([xx _double*]
                                 [yx _double*]
                                 [xy _double*]
                                 [yy _double*]
                                 [x0 _double*]
                                 [y0 _double*])
  #:malloc-mode 'atomic-interior)
(provide (struct-out cairo_matrix_t))

(define-cstruct _cairo_glyph_t ([index _long] [x _double*] [y _double*]))
(provide make-cairo_glyph_t)

(define cairo-lock-name #f)
(provide cairo-lock-name)

(define-cstruct _cairo_rectangle_t ([x _double]
                                    [y _double]
                                    [width _double]
                                    [height _double]))
(define-cstruct _cairo_rectangle_list_t ([status _int]
                                         [rectangles _cairo_rectangle_t-pointer/null]
                                         [num_rectangles _int]))
(provide (struct-out cairo_rectangle_t) _cairo_rectangle_t
         (struct-out cairo_rectangle_list_t))

(define-cstruct _cairo_path_data_t_header ([type _int]
                                           [length _int]))
(define-cstruct _cairo_path_data_t_point ([x _double]
                                          [y _double]))
(define _cairo_path_data_t (_union
                            _cairo_path_data_t_header
                            _cairo_path_data_t_point))
(define-cstruct _cairo_path_t ([status _int]
                               [data _pointer]
                               [num_data _int]))

;; ------------------------------------------------------------------------
;; Enums (same values as Cairo)

(define-enum
  0
  CAIRO_OPERATOR_CLEAR
  CAIRO_OPERATOR_SOURCE
  CAIRO_OPERATOR_OVER
  CAIRO_OPERATOR_IN
  CAIRO_OPERATOR_OUT
  CAIRO_OPERATOR_ATOP
  CAIRO_OPERATOR_DEST
  CAIRO_OPERATOR_DEST_OVER
  CAIRO_OPERATOR_DEST_IN
  CAIRO_OPERATOR_DEST_OUT
  CAIRO_OPERATOR_DEST_ATOP
  CAIRO_OPERATOR_XOR
  CAIRO_OPERATOR_ADD
  CAIRO_OPERATOR_SATURATE
  CAIRO_OPERATOR_MULTIPLY
  CAIRO_OPERATOR_SCREEN
  CAIRO_OPERATOR_OVERLAY
  CAIRO_OPERATOR_DARKEN
  CAIRO_OPERATOR_LIGHTEN
  CAIRO_OPERATOR_COLOR_DODGE
  CAIRO_OPERATOR_COLOR_BURN
  CAIRO_OPERATOR_HARD_LIGHT
  CAIRO_OPERATOR_SOFT_LIGHT
  CAIRO_OPERATOR_DIFFERENCE
  CAIRO_OPERATOR_EXCLUSION
  CAIRO_OPERATOR_HSL_HUE
  CAIRO_OPERATOR_HSL_SATURATION
  CAIRO_OPERATOR_HSL_COLOR
  CAIRO_OPERATOR_HSL_LUMINOSITY)

(define-enum 0 CAIRO_LINE_CAP_BUTT CAIRO_LINE_CAP_ROUND CAIRO_LINE_CAP_SQUARE)
(define-enum 0 CAIRO_LINE_JOIN_MITER CAIRO_LINE_JOIN_ROUND CAIRO_LINE_JOIN_BEVEL)
(define-enum 0 CAIRO_FILL_RULE_WINDING CAIRO_FILL_RULE_EVEN_ODD)
(define-enum 0 CAIRO_ANTIALIAS_DEFAULT CAIRO_ANTIALIAS_NONE CAIRO_ANTIALIAS_GRAY CAIRO_ANTIALIAS_SUBPIXEL)
(define-enum 0 CAIRO_FORMAT_ARGB32 CAIRO_FORMAT_RGB24 CAIRO_FORMAT_A8 CAIRO_FORMAT_A1)
(define-enum 0 CAIRO_STATUS_SUCCESS)
(define-enum 0 CAIRO_EXTEND_NONE CAIRO_EXTEND_REPEAT CAIRO_EXTEND_REFLECT CAIRO_EXTEND_PAD)
(define-enum 0 CAIRO_HINT_METRICS_DEFAULT CAIRO_HINT_METRICS_OFF CAIRO_HINT_METRICS_ON)
(define-enum 0 CAIRO_HINT_STYLE_DEFAULT CAIRO_HINT_STYLE_NONE CAIRO_HINT_STYLE_SLIGHT
  CAIRO_HINT_STYLE_MEDIUM CAIRO_HINT_STYLE_FULL)
(define-enum 0 CAIRO_PATTERN_TYPE_SOLID CAIRO_PATTERN_TYPE_SURFACE CAIRO_PATTERN_TYPE_LINEAR
  CAIRO_PATTERN_TYPE_RADIAL)
(define-enum 0 CAIRO_FILTER_FAST CAIRO_FILTER_GOOD CAIRO_FILTER_BEST CAIRO_FILTER_NEAREST
  CAIRO_FILTER_BILINEAR CAIRO_FILTER_GAUSSIAN)
(define/provide CAIRO_CONTENT_COLOR_ALPHA #x3000)
(define CAIRO_CONTENT_COLOR #x1000)
(define CAIRO_CONTENT_ALPHA #x2000)
(define-enum 6 CAIRO_SURFACE_TYPE_QUARTZ)
(define-enum 0 CAIRO_PATH_MOVE_TO CAIRO_PATH_LINE_TO CAIRO_PATH_CURVE_TO CAIRO_PATH_CLOSE_PATH)

(define CAIRO_SURFACE_TYPE_IMAGE 0)
(define CAIRO_SURFACE_TYPE_PDF 1)
(define CAIRO_SURFACE_TYPE_RECORDING 16)

;; ------------------------------------------------------------------------
;; Small helpers

(define-syntax-rule (fl x) (real->double-flonum x))

(define (make-handle tag)
  (define p (malloc 8 'atomic-interior))
  (cpointer-push-tag! p tag)
  p)

(define (clamp01 v) (cond [(fl< v 0.0) 0.0] [(fl> v 1.0) 1.0] [else v]))

(define (argb a r g b)
  (define-syntax-rule (byte v) (fl->exact-integer (flround (fl* 255.0 (clamp01 (fl v))))))
  (bitwise-ior (arithmetic-shift (byte a) 24)
               (arithmetic-shift (byte r) 16)
               (arithmetic-shift (byte g) 8)
               (byte b)))

;; Affine matrices as immutable flvectors-in-vectors: #(xx yx xy yy x0 y0)
;; x' = xx*x + xy*y + x0 ; y' = yx*x + yy*y + y0
(define identity-m (vector 1.0 0.0 0.0 1.0 0.0 0.0))

(define (m-xx m) (vector-ref m 0))
(define (m-yx m) (vector-ref m 1))
(define (m-xy m) (vector-ref m 2))
(define (m-yy m) (vector-ref m 3))
(define (m-x0 m) (vector-ref m 4))
(define (m-y0 m) (vector-ref m 5))

;; a then b (cairo_matrix_multiply (result, a, b))
(define (m-mul a b)
  (vector (fl+ (fl* (m-xx a) (m-xx b)) (fl* (m-yx a) (m-xy b)))
          (fl+ (fl* (m-xx a) (m-yx b)) (fl* (m-yx a) (m-yy b)))
          (fl+ (fl* (m-xy a) (m-xx b)) (fl* (m-yy a) (m-xy b)))
          (fl+ (fl* (m-xy a) (m-yx b)) (fl* (m-yy a) (m-yy b)))
          (fl+ (fl+ (fl* (m-x0 a) (m-xx b)) (fl* (m-y0 a) (m-xy b))) (m-x0 b))
          (fl+ (fl+ (fl* (m-x0 a) (m-yx b)) (fl* (m-y0 a) (m-yy b))) (m-y0 b))))

(define (m-det m) (fl- (fl* (m-xx m) (m-yy m)) (fl* (m-yx m) (m-xy m))))

(define (m-invert m)
  (define d (m-det m))
  (and (not (fl= d 0.0))
       (not (nan? d))
       (let ([xx (fl/ (m-yy m) d)]
             [yx (fl/ (fl- 0.0 (m-yx m)) d)]
             [xy (fl/ (fl- 0.0 (m-xy m)) d)]
             [yy (fl/ (m-xx m) d)])
         (vector xx yx xy yy
                 (fl- 0.0 (fl+ (fl* xx (m-x0 m)) (fl* xy (m-y0 m))))
                 (fl- 0.0 (fl+ (fl* yx (m-x0 m)) (fl* yy (m-y0 m))))))))

(define (m-apply m x y)
  (values (fl+ (fl+ (fl* (m-xx m) x) (fl* (m-xy m) y)) (m-x0 m))
          (fl+ (fl+ (fl* (m-yx m) x) (fl* (m-yy m) y)) (m-y0 m))))

(define (m-apply-dist m dx dy)
  (values (fl+ (fl* (m-xx m) dx) (fl* (m-xy m) dy))
          (fl+ (fl* (m-yx m) dx) (fl* (m-yy m) dy))))

(define (m-translate tx ty) (vector 1.0 0.0 0.0 1.0 tx ty))
(define (m-scale sx sy) (vector sx 0.0 0.0 sy 0.0 0.0))
(define (m-rotate a) (let ([c (flcos a)] [s (flsin a)]) (vector c s (fl- 0.0 s) c 0.0 0.0)))

(define (m-identity? m) (equal? m identity-m))

(define (cm->m p)
  (vector (fl (cairo_matrix_t-xx p)) (fl (cairo_matrix_t-yx p))
          (fl (cairo_matrix_t-xy p)) (fl (cairo_matrix_t-yy p))
          (fl (cairo_matrix_t-x0 p)) (fl (cairo_matrix_t-y0 p))))
(define (m->cm! m p)
  (set-cairo_matrix_t-xx! p (m-xx m))
  (set-cairo_matrix_t-yx! p (m-yx m))
  (set-cairo_matrix_t-xy! p (m-xy m))
  (set-cairo_matrix_t-yy! p (m-yy m))
  (set-cairo_matrix_t-x0! p (m-x0 m))
  (set-cairo_matrix_t-y0! p (m-y0 m)))

(define (m->sk m)
  (make-sk_matrix (m-xx m) (m-xy m) (m-x0 m)
                  (m-yx m) (m-yy m) (m-y0 m)
                  0.0 0.0 1.0))

(define (m->sk44 m)
  (make-sk_matrix44 (m-xx m) (m-yx m) 0.0 0.0
                    (m-xy m) (m-yy m) 0.0 0.0
                    0.0 0.0 1.0 0.0
                    (m-x0 m) (m-y0 m) 0.0 1.0))

;; bounding box of a transformed rectangle
(define (m-bbox m l t r b)
  (define-values (x1 y1) (m-apply m l t))
  (define-values (x2 y2) (m-apply m r t))
  (define-values (x3 y3) (m-apply m l b))
  (define-values (x4 y4) (m-apply m r b))
  (values (min x1 x2 x3 x4) (min y1 y2 y3 y4) (max x1 x2 x3 x4) (max y1 y2 y3 y4)))

(define (sk-rect l t r b) (make-sk_rect (fl l) (fl t) (fl r) (fl b)))

;; ------------------------------------------------------------------------
;; Surfaces

(define UNBOUNDED 4194304.0)

(struct surface (ptr
                 kind            ; 'image 'recording 'pdf 'gpu 'dead
                 format          ; CAIRO_FORMAT_*
                 width height stride
                 [pixels #:mutable] ; malloc'd raw memory (image surfaces; #f for 'gpu)
                 [sk #:mutable]      ; sk_surface (image, gpu) or #f
                 [canvas #:mutable]
                 [base-count #:mutable]
                 [applied-clip #:mutable] ; the clip list last installed on `canvas`
                 [refcount #:mutable]
                 [recorder #:mutable]     ; recording / pdf: sk_picture_recorder or document
                 [ink #:mutable]          ; recording: #f, or (vector l t r b)
                 extents                  ; recording: #f (unbounded) or (vector x y w h)
                 [quartz? #:mutable]
                 [cg #:mutable]
                 [props #:mutable]        ; hash for rarely used state
                 [shared-image #:auto #:mutable] ; image: #f or an sk_image sharing `pixels`
                 [scaled-state #:auto #:mutable]) ; image: #f or a hash (see "Reused scaled images")
  #:auto-value #f
  #:property prop:cpointer 0)

(define surface-registry (make-weak-hasheqv))

(define (register-surface! s)
  (hash-set! surface-registry (cast (surface-ptr s) _pointer _intptr) (make-weak-box s))
  s)

;; accepts a surface struct or a cpointer to one (e.g. from `cast`); a pointer to a
;; surface that this backend did not create (such as a libcairo surface) is an error
(define (->surface v)
  (cond
    [(surface? v) v]
    [(cpointer? v)
     (define b (hash-ref surface-registry (cast v _pointer _intptr) #f))
     (or (and b (weak-box-value b))
         (raise-arguments-error 'racket/draw
                                "not a surface of the Skia backend (foreign cairo_surface_t pointers are not supported)"
                                "pointer" v))]
    [else #f]))

(define (surface-bounded? s) (not (eq? (surface-kind s) 'recording)))

(define (format-stride format w)
  (cond
    [(= format CAIRO_FORMAT_A8) (* 4 (quotient (+ w 3) 4))]
    [(= format CAIRO_FORMAT_A1) (* 4 (quotient (+ w 31) 32))]
    [else (* 4 w)]))

(define (format->imageinfo format w h)
  (cond
    [(= format CAIRO_FORMAT_A8)
     (make-sk_imageinfo #f w h SK_COLORTYPE_ALPHA8 SK_ALPHATYPE_PREMUL)]
    [(= format CAIRO_FORMAT_RGB24)
     (make-sk_imageinfo #f w h SK_COLORTYPE_BGRA8888 SK_ALPHATYPE_OPAQUE)]
    [else
     (make-sk_imageinfo #f w h SK_COLORTYPE_BGRA8888 SK_ALPHATYPE_PREMUL)]))

(define CAIRO_STATUS_NO_MEMORY 1)
(define CAIRO_STATUS_INVALID_SIZE 32)
(define MAX-IMAGE-SIZE 32767) ; as in Cairo

(define (make-image-surface format w h #:quartz? [quartz? #f])
  (let* ([format (if (= format CAIRO_FORMAT_A1) CAIRO_FORMAT_A8 format)]
         [w (max 0 w)]
         [h (max 0 h)]
         [stride (format-stride format w)]
         [size (max 4 (* stride h))]
         [pixels (and (<= w MAX-IMAGE-SIZE) (<= h MAX-IMAGE-SIZE)
                      (with-handlers ([exn:fail? (lambda (e) #f)])
                        (malloc size 'raw)))])
    (define sk (and pixels (positive? w) (positive? h)
                    (sk_surface_new_raster_direct (format->imageinfo format w h) pixels stride #f #f #f)))
    (define canvas (and sk (sk_surface_get_canvas sk)))
    (cond
      [canvas
       ;; Cairo starts transparent (RGB24: opaque black)
       (sk_canvas_clear canvas (if (= format CAIRO_FORMAT_RGB24) #xFF000000 0))]
      [pixels (memset pixels 0 size)])
    (define s
      (register-surface!
       (surface (make-handle 'cairo_surface_t) 'image format
                (if pixels w 0) (if pixels h 0) (if pixels stride 0) pixels sk canvas
                (if canvas (sk_canvas_get_save_count canvas) 0)
                '() 1 #f #f #f quartz? #f #f)))
    (unless pixels
      (surface-prop-set! s 'status (if (or (> w MAX-IMAGE-SIZE) (> h MAX-IMAGE-SIZE))
                                       CAIRO_STATUS_INVALID_SIZE
                                       CAIRO_STATUS_NO_MEMORY)))
    s))

(define (make-recording-surface extents)
  (define rec (sk_picture_recorder_new))
  (define bounds (if extents
                     (sk-rect (vector-ref extents 0) (vector-ref extents 1)
                              (+ (vector-ref extents 0) (vector-ref extents 2))
                              (+ (vector-ref extents 1) (vector-ref extents 3)))
                     (sk-rect (- UNBOUNDED) (- UNBOUNDED) UNBOUNDED UNBOUNDED)))
  (define canvas (sk_picture_recorder_begin_recording rec bounds))
  (register-surface!
   (surface (make-handle 'cairo_surface_t) 'recording CAIRO_FORMAT_ARGB32
            (if extents (vector-ref extents 2) 0) (if extents (vector-ref extents 3) 0) 0
            #f #f canvas (sk_canvas_get_save_count canvas) '() 1 rec #f extents #f #f #f)))

(define (surface-prop s k [d #f]) (hash-ref (or (surface-props s) #hasheq()) k d))
(define (surface-prop-set! s k v)
  (unless (surface-props s) (set-surface-props! s (make-hasheq)))
  (hash-set! (surface-props s) k v))

(define (surface-reference! s)
  (set-surface-refcount! s (add1 (surface-refcount s))))

(define (surface-release! s)
  (when (positive? (surface-refcount s))
    (set-surface-refcount! s (sub1 (surface-refcount s)))
    (when (zero? (surface-refcount s))
      (free-surface! s))))

(define (free-surface! s)
  (case (surface-kind s)
    [(image)
     (scaled-forget-surface! s)
     (release-cg! s)
     (when (surface-shared-image s) (sk_image_unref (surface-shared-image s)))
     (set-surface-shared-image! s #f)
     (when (surface-sk s) (sk_surface_unref (surface-sk s)))
     (when (surface-pixels s) (free (surface-pixels s)))]
    [(recording)
     (sk_picture_recorder_delete (surface-recorder s))]
    [(pdf)
     (pdf-finish! s)]
    [(gpu)
     (when (surface-sk s) (sk_surface_unref (surface-sk s)))
     (define sh (surface-prop s 'shadow))
     (when sh (free sh) (surface-prop-set! s 'shadow #f))])
  (set-surface-sk! s #f)
  (set-surface-pixels! s #f)
  (set-surface-canvas! s #f)
  (set-surface-recorder! s #f))

;; A recording surface's content as an sk_picture (caller unrefs). Recording continues on
;; a fresh canvas that starts by replaying the picture.
(define (recording-picture! s)
  (define rec (surface-recorder s))
  (define pic (sk_picture_recorder_end_recording rec))
  (define ext (surface-extents s))
  (define bounds (if ext
                     (sk-rect (vector-ref ext 0) (vector-ref ext 1)
                              (+ (vector-ref ext 0) (vector-ref ext 2))
                              (+ (vector-ref ext 1) (vector-ref ext 3)))
                     (sk-rect (- UNBOUNDED) (- UNBOUNDED) UNBOUNDED UNBOUNDED)))
  (define canvas (sk_picture_recorder_begin_recording rec bounds))
  (sk_canvas_draw_picture canvas pic #f #f)
  (set-surface-canvas! s canvas)
  (set-surface-base-count! s (sk_canvas_get_save_count canvas))
  (set-surface-applied-clip! s (gensym)) ; force re-install of any clip
  pic)

;; An sk_image for an image surface (the caller unrefs it). `copy?` makes a snapshot;
;; otherwise the image shares the surface's pixels (valid only while the surface's memory
;; is). The shared image is made once per surface: on the CPU, Skia reads a raster
;; image's pixels when it draws, so later changes to the pixels show, as with Cairo.
(define (surface-image s copy?)
  (cond
    [copy?
     (define info (format->imageinfo (surface-format s) (surface-width s) (surface-height s)))
     (sk_image_new_raster_copy info (surface-pixels s) (surface-stride s))]
    [(surface-shared-image s)
     => (lambda (img) (sk_image_ref img) img)]
    [else
     (define info (format->imageinfo (surface-format s) (surface-width s) (surface-height s)))
     (define pm (sk_pixmap_new_with_params info (surface-pixels s) (surface-stride s)))
     (define img (sk_image_new_raster pm #f #f))
     (sk_pixmap_destructor pm)
     (when img
       (sk_image_ref img)
       (set-surface-shared-image! s img))
     img]))


;; ------------------------------------------------------------------------
;; GPU surfaces: a Ganesh (GPU) SkSurface made by the platform (racket/gui's window
;; backing store), never by bitmap%. Drawing works as on an image surface; everything
;; that needs CPU pixels goes through an explicit, counted and timed readback
;; (`gpu-readback!`), cached until the surface is drawn to again.

(define (make-gpu-surface ctx w h)
  (define sk (and sk_surface_new_render_target
                  (positive? w) (positive? h)
                  (sk_surface_new_render_target ctx #t
                                                (format->imageinfo CAIRO_FORMAT_ARGB32 w h)
                                                0 GR_SURFACE_ORIGIN_TOP_LEFT #f #f)))
  (and sk
       (let ([canvas (sk_surface_get_canvas sk)])
         (sk_canvas_clear canvas 0)
         (define s
           (register-surface!
            (surface (make-handle 'cairo_surface_t) 'gpu CAIRO_FORMAT_ARGB32
                     w h (* 4 w) #f sk canvas (sk_canvas_get_save_count canvas)
                     '() 1 #f #f #f #f #f #f)))
         (surface-prop-set! s 'gpu-context ctx)
         (surface-prop-set! s 'generation 0)
         s)))

(define (gpu-surface? s) (eq? (surface-kind s) 'gpu))
(define (gpu-touch! s)
  (surface-prop-set! s 'generation (add1 (surface-prop s 'generation 0))))

;; readback statistics: (vector count total-ms bytes)
(define readback-stats (vector 0 0.0 0))

;; The surface's pixels in CPU memory (premultiplied BGRA, stride 4w), or #f.
;; Valid until the next readback of this surface.
(define (gpu-readback! s)
  (define gen (surface-prop s 'generation 0))
  (cond
    [(and (surface-prop s 'shadow) (eqv? gen (surface-prop s 'shadow-generation)))
     (surface-prop s 'shadow)]
    [else
     (define t0 (current-inexact-monotonic-milliseconds))
     (define w (surface-width s))
     (define h (surface-height s))
     (define sh (or (surface-prop s 'shadow)
                    (let ([p (malloc (max 4 (* 4 w h)) 'raw)])
                      (surface-prop-set! s 'shadow p)
                      p)))
     (define ok? (sk_surface_read_pixels (surface-sk s) (format->imageinfo CAIRO_FORMAT_ARGB32 w h)
                                         sh (* 4 w) 0 0))
     (vector-set! readback-stats 0 (add1 (vector-ref readback-stats 0)))
     (vector-set! readback-stats 1 (+ (vector-ref readback-stats 1)
                                      (- (current-inexact-monotonic-milliseconds) t0)))
     (vector-set! readback-stats 2 (+ (vector-ref readback-stats 2) (* 4 w h)))
     (cond
       [ok? (surface-prop-set! s 'shadow-generation gen) sh]
       [else (surface-prop-set! s 'shadow-generation #f) #f])]))

;; An sk_image of any bitmap-like source surface `s` for drawing into target `t`
;; (caller unrefs), or #f. A GPU source drawn into a GPU target is a texture snapshot;
;; into anything else, a raster copy of its read-back pixels.
(define (source-image s t copy?)
  (cond
    [(gpu-surface? s)
     (cond
       [(gpu-surface? t) (sk_surface_new_image_snapshot (surface-sk s))]
       [else
        (define px (gpu-readback! s))
        (and px (sk_image_new_raster_copy (format->imageinfo CAIRO_FORMAT_ARGB32 (surface-width s) (surface-height s))
                                          px (* 4 (surface-width s))))])]
    [else (surface-image s copy?)]))

;; Runs `thunk` with everything drawn to GPU surface `s` limited to the device rectangle
;; l t r b (integers), for repainting part of a retained frame. A clip alone is not enough on
;; the GPU: Ganesh drops a clip that contains a draw's bounds, and its analytic anti-aliasing
;; of some curved shapes (e.g. a rounded rectangle's corners) touches a pixel just outside
;; those bounds, which would then be painted again on every partial repaint. So the pixels
;; in a ring of GPU-RING pixels around the rectangle are copied (on the GPU) before `thunk`
;; and copied back after it, exactly (SRC, nearest, integer offsets).
;; (Alternatives that were measured: a clip Ganesh cannot prove redundant is applied with the
;; stencil buffer, which on the iOS simulator made later draws into a CAMetalLayer drawable
;; disappear; an anti-aliased such clip, or a bounded saveLayer, changes the rasterization
;; inside the rectangle, so a partial repaint no longer equals a full one.)
(define GPU-RING 2)
(define (call-with-gpu-clip s l0 t0 r0 b0 thunk)
  (define l (exact-floor l0))
  (define t (exact-floor t0))
  (define r (exact-ceiling r0))
  (define b (exact-ceiling b0))
  ;; like racket/draw's entry points, the shim's own work runs in atomic mode
  (start-atomic)
  (define saved+paint (save-gpu-ring s l t r b))
  (end-atomic)
  (dynamic-wind
   void
   thunk
   (lambda ()
     (start-atomic)
     (restore-gpu-ring s l t r b saved+paint)
     (end-atomic))))

(define (save-gpu-ring s l t r b)
  (define canvas (surface-canvas s))
  (define W (surface-width s))
  (define H (surface-height s))
  (define ol (max 0 (- l GPU-RING)))
  (define ot (max 0 (- t GPU-RING)))
  (define or* (min W (+ r GPU-RING)))
  (define ob (min H (+ b GPU-RING)))
  (define rw (- or* ol))
  (define rh (- ob ot))
  (define paint (sk_paint_new))
  (sk_paint_set_blendmode paint SK_BLEND_SRC)
  (define saved
    (and (> rw 0) (> rh 0)
         (let ([sv (sk_surface_new_render_target (surface-prop s 'gpu-context) #t
                                                 (format->imageinfo CAIRO_FORMAT_ARGB32 rw rh)
                                                 0 GR_SURFACE_ORIGIN_TOP_LEFT #f #f)])
           (when sv
             (define img (sk_surface_new_image_snapshot (surface-sk s)))
             (sk_canvas_draw_image_rect (sk_surface_get_canvas sv) img
                                        (sk-rect ol ot or* ob) (sk-rect 0 0 rw rh)
                                        nearest-sampling paint)
             (sk_image_unref img))
           sv)))
  (cons saved paint))

(define (restore-gpu-ring s l t r b saved+paint)
  (define canvas (surface-canvas s))
  (define saved (car saved+paint))
  (define paint (cdr saved+paint))
  (define W (surface-width s))
  (define H (surface-height s))
  (define ol (max 0 (- l GPU-RING)))
  (define ot (max 0 (- t GPU-RING)))
  (define or* (min W (+ r GPU-RING)))
  (define ob (min H (+ b GPU-RING)))
  (let ()
     (sk_canvas_restore_to_count canvas (surface-base-count s))
     (set-surface-applied-clip! s (gensym))
     (when saved
       (define img (sk_surface_new_image_snapshot saved))
       (sk_canvas_save canvas)
       (sk_canvas_reset_matrix canvas)
       ;; the ring: above, below, left and right of the rectangle
       (for ([strip (in-list (list (vector ol ot or* t) (vector ol b or* ob)
                                   (vector ol t l b) (vector r t or* b)))])
         (define-values (x0 y0 x1 y1) (values (vector-ref strip 0) (vector-ref strip 1)
                                              (vector-ref strip 2) (vector-ref strip 3)))
         (when (and (< x0 x1) (< y0 y1))
           (sk_canvas_draw_image_rect canvas img
                                      (sk-rect (- x0 ol) (- y0 ot) (- x1 ol) (- y1 ot))
                                      (sk-rect x0 y0 x1 y1)
                                      nearest-sampling paint)))
       (sk_canvas_restore canvas)
       (sk_image_unref img)
       (sk_surface_unref saved)
       (gpu-touch! s))
     (sk_paint_delete paint)))

;; ------------------------------------------------------------------------
;; Patterns

(struct pattern (ptr
                 kind            ; 'solid 'surface 'linear 'radial
                 [refcount #:mutable]
                 [color #:mutable] ; solid: (vector r g b a)
                 surface         ; surface pattern
                 geometry        ; linear: (vector x0 y0 x1 y1); radial: (vector cx0 cy0 r0 cx1 cy1 r1)
                 [stops #:mutable]  ; reversed list of (vector offset r g b a)
                 [matrix #:mutable]
                 [extend #:mutable]
                 [filter #:mutable])
  #:property prop:cpointer 0)

(define (new-pattern kind #:color [color #f] #:surface [s #f] #:geometry [g #f] #:extend [extend CAIRO_EXTEND_NONE])
  (when s (surface-reference! s))
  (pattern (make-handle 'cairo_pattern_t) kind 1 color s g '() identity-m extend CAIRO_FILTER_GOOD))

(define (pattern-reference! p)
  (set-pattern-refcount! p (add1 (pattern-refcount p))))

(define (pattern-release! p)
  (when (positive? (pattern-refcount p))
    (set-pattern-refcount! p (sub1 (pattern-refcount p)))
    (when (and (zero? (pattern-refcount p)) (pattern-surface p))
      (surface-release! (pattern-surface p)))))

(define black-pattern-color (vector 0.0 0.0 0.0 1.0))

;; ------------------------------------------------------------------------
;; Font options (only stored; used by the Pango shim)

(struct font-options (ptr [antialias #:mutable] [hint-metrics #:mutable] [hint-style #:mutable])
  #:property prop:cpointer 0)

(define (new-font-options) (font-options (make-handle 'cairo_font_options_t)
                                         CAIRO_ANTIALIAS_DEFAULT CAIRO_HINT_METRICS_DEFAULT
                                         CAIRO_HINT_STYLE_DEFAULT))

;; ------------------------------------------------------------------------
;; Contexts

(struct clip-item (path rule aa?))   ; path: device-space sk_path, finalized

(struct gstate ([ctm #:mutable]
                [source #:mutable]
                [source-ctm #:mutable]
                [line-width #:mutable]
                [cap #:mutable]
                [join #:mutable]
                [miter #:mutable]
                [dash #:mutable]          ; #f or vector of positive flonums
                [dash-offset #:mutable]
                [fill-rule #:mutable]
                [op #:mutable]
                [antialias #:mutable]
                [clip #:mutable]          ; list of clip-item
                [font-options #:mutable])
  #:transparent)

(define (copy-gstate g)
  (pattern-reference! (gstate-source g))
  (struct-copy gstate g))

(struct cr (ptr
            [target #:mutable]
            [groups #:mutable]       ; list of (cons saved-target saves-depth)
            [gs #:mutable]
            [saves #:mutable]
            sk-path                  ; device-space sk_path (use `cr-path`: it materializes a pending rectangle)
            [has-cp? #:mutable]
            [cp-x #:mutable] [cp-y #:mutable]       ; device space
            [move-x #:mutable] [move-y #:mutable]   ; device space
            [last-op #:mutable]      ; 'none 'move 'line 'curve 'close
            [paint #:mutable]
            [dead? #:mutable]
            ;; per-context scratch memory for Skia out-parameters and arguments (a context
            ;; is used by one thread at a time), so that drawing allocates less
            scratch-rect             ; sk_rect
            scratch-flag             ; 1 byte (a C bool)
            scratch-m44              ; sk_matrix44, affine entries rewritten before each use
            [scratch-builder #:mutable] ; #f or an sk_textblob_builder (for the Pango shim)
            scratch-runbuffer        ; sk_runbuffer
            ;; a rectangle from cairo_rectangle on an empty path, kept out of the sk_path until
            ;; something other than fill/stroke needs it: #(x0 y0 dw dh) in device space
            [pend? #:mutable]
            pend
            ;; a second paint for solid fills and text whose state is remembered between
            ;; uses (see `fill-paint-for`), and one for solid strokes (`stroke-paint-for`)
            [fill-paint #:mutable] [paint-mode #:mutable] [paint-color #:mutable]
            [stroke-paint #:mutable] stroke-key)
  #:property prop:cpointer 0)

(define (new-gstate)
  (gstate identity-m (new-pattern 'solid #:color black-pattern-color) identity-m
          2.0 CAIRO_LINE_CAP_BUTT CAIRO_LINE_JOIN_MITER 10.0 #f 0.0
          CAIRO_FILL_RULE_WINDING CAIRO_OPERATOR_OVER CAIRO_ANTIALIAS_DEFAULT '() #f))

(define (cr-ctm c) (gstate-ctm (cr-gs c)))

(define (free-sk-path p) (sk_path_delete p))

(define (make-sk-path/finalized)
  (define p (sk_path_new))
  (define box (vector p))
  (register-finalizer box (lambda (b) (sk_path_delete (vector-ref b 0))))
  (values p box))

;; ------------------------------------------------------------------------
;; Clip installation

;; Makes the target's canvas carry exactly this context's clip; returns the canvas.
(define (sync-canvas! c)
  (define s (cr-target c))
  (when (and (eq? (surface-kind s) 'pdf) (not (surface-canvas s)) (surface-recorder s))
    (pdf-begin-page! s))
  (define canvas (surface-canvas s))
  (when (eq? (surface-kind s) 'gpu) (gpu-touch! s))
  (when canvas
    (define clip (gstate-clip (cr-gs c)))
    (unless (eq? clip (surface-applied-clip s))
      (sk_canvas_restore_to_count canvas (surface-base-count s))
      (unless (null? clip)
        (sk_canvas_save canvas)
        (for ([ci (in-list (reverse clip))])
          (sk_canvas_clip_path_with_operation canvas (vector-ref (clip-item-path ci) 0)
                                              SK_CLIP_INTERSECT (clip-item-aa? ci))))
      (set-surface-applied-clip! s clip)))
  canvas)

;; device-space bounds of the clip intersected with the surface: (values l t r b) or #f if empty
(define (clip-device-bounds c)
  (define s (cr-target c))
  (define-values (l0 t0 r0 b0)
    (if (and (surface-bounded? s) (memq (surface-kind s) '(image gpu)))
        (values 0.0 0.0 (fl (surface-width s)) (fl (surface-height s)))
        (let ([e (surface-extents s)])
          (if e
              (values (fl (vector-ref e 0)) (fl (vector-ref e 1))
                      (fl (+ (vector-ref e 0) (vector-ref e 2)))
                      (fl (+ (vector-ref e 1) (vector-ref e 3))))
              (if (eq? (surface-kind s) 'pdf)
                  (values 0.0 0.0 (fl (surface-width s)) (fl (surface-height s)))
                  (values (- UNBOUNDED) (- UNBOUNDED) UNBOUNDED UNBOUNDED))))))
  (define r (make-sk_rect 0.0 0.0 0.0 0.0))
  (let loop ([clip (gstate-clip (cr-gs c))] [l l0] [t t0] [rt r0] [b b0])
    (cond
      [(or (>= l rt) (>= t b)) #f]
      [(null? clip) (values l t rt b)]
      [else
       (sk_path_compute_tight_bounds (vector-ref (clip-item-path (car clip)) 0) r)
       (define inverse? #f)
       (loop (cdr clip)
             (max l (sk_rect-left r)) (max t (sk_rect-top r))
             (min rt (sk_rect-right r)) (min b (sk_rect-bottom r)))])))

;; ------------------------------------------------------------------------
;; Ink tracking for recording surfaces

(define (note-ink! c l t r b)
  (define s (cr-target c))
  (when (eq? (surface-kind s) 'recording)
    (define-values (cl ct cr* cb)
      (let ([v (call-with-values (lambda () (clip-device-bounds c)) list)])
        (if (= (length v) 4) (apply values v) (values 0.0 0.0 0.0 0.0))))
    (define l2 (max l cl))
    (define t2 (max t ct))
    (define r2 (min r cr*))
    (define b2 (min b cb))
    (when (and (< l2 r2) (< t2 b2))
      (define-values (l3 t3 r3 b3)
        (if (= (gstate-antialias (cr-gs c)) CAIRO_ANTIALIAS_NONE)
            (values (flfloor l2) (flfloor t2) (flceiling r2) (flceiling b2))
            (values l2 t2 r2 b2)))
      (define ink (surface-ink s))
      (set-surface-ink! s (if ink
                              (vector (min l3 (vector-ref ink 0)) (min t3 (vector-ref ink 1))
                                      (max r3 (vector-ref ink 2)) (max b3 (vector-ref ink 3)))
                              (vector l3 t3 r3 b3))))))

(define (recording-target? c) (eq? (surface-kind (cr-target c)) 'recording))

;; ------------------------------------------------------------------------
;; Paint setup

(define (op->blend op)
  (case op
    [(0) SK_BLEND_CLEAR]
    [(1) SK_BLEND_SRC]
    [(2) SK_BLEND_SRCOVER]
    [(3) SK_BLEND_SRCIN]
    [(4) SK_BLEND_SRCOUT]
    [(5) SK_BLEND_SRCATOP]
    [(6) SK_BLEND_DST]
    [(7) SK_BLEND_DSTOVER]
    [(8) SK_BLEND_DSTIN]
    [(9) SK_BLEND_DSTOUT]
    [(10) SK_BLEND_DSTATOP]
    [(11) SK_BLEND_XOR]
    [(12) SK_BLEND_PLUS]
    [(13) SK_BLEND_PLUS] ; saturate: approximate
    [(14) SK_BLEND_MULTIPLY]
    [(15) SK_BLEND_SCREEN]
    [(16) SK_BLEND_OVERLAY]
    [(17) SK_BLEND_DARKEN]
    [(18) SK_BLEND_LIGHTEN]
    [(19) SK_BLEND_COLORDODGE]
    [(20) SK_BLEND_COLORBURN]
    [(21) SK_BLEND_HARDLIGHT]
    [(22) SK_BLEND_SOFTLIGHT]
    [(23) SK_BLEND_DIFFERENCE]
    [(24) SK_BLEND_EXCLUSION]
    [(25) SK_BLEND_HUE]
    [(26) SK_BLEND_SATURATION]
    [(27) SK_BLEND_COLOR]
    [(28) SK_BLEND_LUMINOSITY]
    [else SK_BLEND_SRCOVER]))

(define (extend->tile e)
  (cond
    [(= e CAIRO_EXTEND_REPEAT) SK_TILE_REPEAT]
    [(= e CAIRO_EXTEND_REFLECT) SK_TILE_MIRROR]
    [(= e CAIRO_EXTEND_PAD) SK_TILE_CLAMP]
    [else SK_TILE_DECAL]))

(define (filter->sampling f)
  (if (or (= f CAIRO_FILTER_FAST) (= f CAIRO_FILTER_NEAREST))
      nearest-sampling
      linear-sampling))

(define nearest-sampling (make-sk_sampling_options 0 #f 0.0 0.0 SK_FILTER_NEAREST 0))
(define linear-sampling (make-sk_sampling_options 0 #f 0.0 0.0 SK_FILTER_LINEAR 0))

;; must images share the source surface's memory? Not when the drawing is recorded
;; (the recording would outlive the memory) or reads the surface it draws to.
(define (need-image-copy? c s)
  (or (eq? s (cr-target c))
      (not (eq? (surface-kind (cr-target c)) 'image))))

;; A new sk_shader (caller unrefs) for pattern `p` locked to `source-ctm`, to be used
;; while the canvas matrix is `M`; #f if nothing should be drawn.
(define (pattern->shader c p source-ctm M)
  (define Pinv (or (m-invert (pattern-matrix p)) identity-m))
  (define D (m-mul Pinv source-ctm))     ; pattern space -> device
  (define Minv (or (m-invert M) identity-m))
  (define local (m->sk (m-mul D Minv)))  ; pattern space -> canvas user space
  (case (pattern-kind p)
    [(solid)
     (define col (pattern-color p))
     (sk_shader_new_color (argb (vector-ref col 3) (vector-ref col 0) (vector-ref col 1) (vector-ref col 2)))]
    [(surface)
     (define s (pattern-surface p))
     (define tile (extend->tile (pattern-extend p)))
     (case (surface-kind s)
       [(image gpu)
        (and (or (surface-pixels s) (gpu-surface? s))
             (positive? (surface-width s))
             (positive? (surface-height s))
             (let ([img (source-image s (cr-target c) (need-image-copy? c s))])
               (and img
                    (begin0
                      (sk_image_make_shader img tile tile (filter->sampling (pattern-filter p)) local)
                      (sk_image_unref img)))))]
       [(recording)
        (define pic (recording-picture! s))
        (define ext (surface-extents s))
        (define ink (surface-ink s))
        (define tile-rect (cond
                            [ext (sk-rect (vector-ref ext 0) (vector-ref ext 1)
                                          (+ (vector-ref ext 0) (vector-ref ext 2))
                                          (+ (vector-ref ext 1) (vector-ref ext 3)))]
                            [ink (sk-rect (vector-ref ink 0) (vector-ref ink 1)
                                          (vector-ref ink 2) (vector-ref ink 3))]
                            [else #f]))
        (begin0
          (and tile-rect
               (sk_picture_make_shader pic SK_TILE_DECAL SK_TILE_DECAL
                                       (if (= (pattern-filter p) CAIRO_FILTER_NEAREST) SK_FILTER_NEAREST SK_FILTER_LINEAR)
                                       local tile-rect))
          (sk_picture_unref pic))]
       [else #f])]
    [(linear radial)
     (define stops (sort (reverse (pattern-stops p)) < #:key (lambda (v) (vector-ref v 0))))
     (define n (length stops))
     (cond
       [(zero? n) #f]
       [else
        (define stops* (if (= n 1) (list (car stops) (car stops)) stops))
        (define n* (length stops*))
        (define colors (malloc (* 4 n*) 'atomic-interior))
        (define poss (malloc (* 4 n*) 'atomic-interior))
        (for ([st (in-list stops*)] [i (in-naturals)])
          (ptr-set! colors _uint32 i (argb (vector-ref st 4) (vector-ref st 1) (vector-ref st 2) (vector-ref st 3)))
          (ptr-set! poss _float i (if (= n 1) (fl i) (fl (vector-ref st 0)))))
        (define tile (extend->tile (pattern-extend p)))
        (define g (pattern-geometry p))
        (if (eq? (pattern-kind p) 'linear)
            (let ([pts (malloc (* 2 (ctype-sizeof _sk_point)) 'atomic-interior)])
              (ptr-set! pts _float 0 (fl (vector-ref g 0)))
              (ptr-set! pts _float 1 (fl (vector-ref g 1)))
              (ptr-set! pts _float 2 (fl (vector-ref g 2)))
              (ptr-set! pts _float 3 (fl (vector-ref g 3)))
              (sk_shader_new_linear_gradient pts colors poss n* tile local))
            (sk_shader_new_two_point_conical_gradient
             (make-sk_point (fl (vector-ref g 0)) (fl (vector-ref g 1))) (fl (vector-ref g 2))
             (make-sk_point (fl (vector-ref g 3)) (fl (vector-ref g 4))) (fl (vector-ref g 5))
             colors poss n* tile local))])]
    [else #f]))

;; Configures the context's paint from the gstate for drawing with canvas matrix `M`.
;; Returns #f when nothing should be drawn.
(define (setup-paint! c M [alpha 1.0] #:mask [mask #f] #:mask-ctm [mask-ctm #f])
  (define g (cr-gs c))
  (define paint (cr-paint c))
  (sk_paint_reset paint)
  (sk_paint_set_antialias paint (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE)))
  (sk_paint_set_blendmode paint (op->blend (gstate-op g)))
  (define src (gstate-source g))
  (cond
    [(and (eq? (pattern-kind src) 'solid) (not mask))
     (define col (pattern-color src))
     (sk_paint_set_color paint (argb (* alpha (vector-ref col 3))
                                     (vector-ref col 0) (vector-ref col 1) (vector-ref col 2)))
     paint]
    [else
     (define sh (pattern->shader c src (gstate-source-ctm g) M))
     (cond
       [(not sh) (and (memv (gstate-op g) (list CAIRO_OPERATOR_SOURCE CAIRO_OPERATOR_CLEAR))
                      (begin (sk_paint_set_color paint 0) paint))]
       [else
        (define sh2
          (if mask
              (let ([msh (pattern->shader c mask mask-ctm M)])
                (cond
                  [msh (begin0
                         (sk_shader_new_blend SK_BLEND_DSTIN sh msh)
                         (sk_shader_unref msh)
                         (sk_shader_unref sh))]
                  [else (sk_shader_unref sh) #f]))
              sh))
        (and sh2
             (begin
               (sk_paint_set_shader paint sh2)
               (sk_shader_unref sh2)
               (sk_paint_set_color paint (argb alpha 0.0 0.0 0.0))
               paint))])]))

;; A paint for a solid source (fills and text) that keeps its antialias/blend state between
;; uses, so that a fill costs at most one Skia call for the paint (its color) instead of four.
;; Returns #f when the source is not solid or the cache is off. Nothing else touches this
;; paint but `set-paint-color!`, which the Pango shim uses for a layout's foreground.
(define (fill-paint-for c alpha)
  (and paint-cache?
       (let* ([g (cr-gs c)]
              [src (gstate-source g)])
         (and (eq? (pattern-kind src) 'solid)
              (let* ([p (or (cr-fill-paint c)
                            (let ([n (sk_paint_new)]) (set-cr-fill-paint! c n) n))]
                     [aa? (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE))]
                     [blend (op->blend (gstate-op g))]
                     [mode (+ (if aa? 1 0) (* 2 blend))]
                     [col (pattern-color src)]
                     [color (argb (* alpha (vector-ref col 3))
                                  (vector-ref col 0) (vector-ref col 1) (vector-ref col 2))])
                (unless (eqv? mode (cr-paint-mode c))
                  (sk_paint_reset p)
                  (sk_paint_set_antialias p aa?)
                  (sk_paint_set_blendmode p blend)
                  (set-cr-paint-mode! c mode)
                  (set-cr-paint-color! c #f))
                (unless (eqv? color (cr-paint-color c))
                  (sk_paint_set_color p color)
                  (set-cr-paint-color! c color))
                p)))))

(define (set-paint-color! c paint color)
  (cond
    [(eq? paint (cr-fill-paint c))
     (unless (eqv? color (cr-paint-color c))
       (sk_paint_set_color paint color)
       (set-cr-paint-color! c color))]
    [else (sk_paint_set_color paint color)]))

;; The same for solid, undashed strokes (state in `stroke-key`: mode, color, width, cap,
;; join, miter); #f when not applicable.
(define (stroke-paint-for c g k)
  (and paint-cache?
       (not (gstate-dash g))
       (let ([src (gstate-source g)])
         (and (eq? (pattern-kind src) 'solid)
              (let* ([p (or (cr-stroke-paint c)
                            (let ([n (sk_paint_new)]) (set-cr-stroke-paint! c n) n))]
                     [key (cr-stroke-key c)]
                     [aa? (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE))]
                     [blend (op->blend (gstate-op g))]
                     [mode (fl (+ (if aa? 1 0) (* 2 blend)))]
                     [col (pattern-color src)]
                     [color (fl (argb (vector-ref col 3)
                                      (vector-ref col 0) (vector-ref col 1) (vector-ref col 2)))]
                     [w (fl* k (fl (gstate-line-width g)))]
                     [cap (fl (gstate-cap g))]
                     [join (fl (gstate-join g))]
                     [miter (fl (gstate-miter g))])
                (unless (and (fl= mode (flvector-ref key 0)) (fl= color (flvector-ref key 1))
                             (fl= w (flvector-ref key 2)) (fl= cap (flvector-ref key 3))
                             (fl= join (flvector-ref key 4)) (fl= miter (flvector-ref key 5)))
                  (sk_paint_reset p)
                  (sk_paint_set_antialias p aa?)
                  (sk_paint_set_blendmode p blend)
                  (sk_paint_set_color p (fl->exact-integer color))
                  (sk_paint_set_style p SK_PAINT_STROKE)
                  (sk_paint_set_stroke_width p w)
                  (sk_paint_set_stroke_cap p (gstate-cap g))
                  (sk_paint_set_stroke_join p (gstate-join g))
                  (sk_paint_set_stroke_miter p miter)
                  (flvector-set! key 0 mode) (flvector-set! key 1 color) (flvector-set! key 2 w)
                  (flvector-set! key 3 cap) (flvector-set! key 4 join) (flvector-set! key 5 miter))
                p)))))

(define (set-canvas-matrix! c canvas m)
  (define s (cr-scratch-m44 c))
  (set-sk_matrix44-m00! s (m-xx m))
  (set-sk_matrix44-m01! s (m-yx m))
  (set-sk_matrix44-m10! s (m-xy m))
  (set-sk_matrix44-m11! s (m-yy m))
  (set-sk_matrix44-m30! s (m-x0 m))
  (set-sk_matrix44-m31! s (m-y0 m))
  (sk_canvas_set_matrix canvas s))

;; #t when `m` is a translation (glyphs and strokes then need no canvas matrix)
(define (m-translation? m)
  (and (fl= (m-xx m) 1.0) (fl= (m-yy m) 1.0) (fl= (m-yx m) 0.0) (fl= (m-xy m) 0.0)))

;; The factor s > 0 when `m` scales uniformly by s (possibly with reflections) and
;; translates: then a pen stroked in user space equals the device-space path stroked with
;; the pen scaled by s. Otherwise #f.
(define (m-uniform-scale m)
  (and (fl= (m-yx m) 0.0) (fl= (m-xy m) 0.0)
       (let ([s (flabs (m-xx m))])
         (and (fl= s (flabs (m-yy m)))
              (fl> s 0.0)
              s))))

;; Draws the device-space path `p`: as a rectangle when it is one (Skia's rectangle
;; blitters are about twice as fast as its path rasterizer), else as a path.
;; `mode`: 'fill; 'stroke (the rectangle's outline must be closed); or #f to always draw
;; a path (a dashed stroke, whose dashes start where the path starts).
(define (draw-device-path! c canvas p paint mode)
  (define r (cr-scratch-rect c))
  (define flag (cr-scratch-flag c))
  (if (and mode
           (sk_path_is_rect p r #f flag)
           (or (eq? mode 'fill) (not (zero? (ptr-ref flag _uint8)))))
      (sk_canvas_draw_rect canvas r paint)
      (sk_canvas_draw_path canvas p paint)))

;; ------------------------------------------------------------------------
;; Path construction (device space)

(define rect-fast? (shim-opt "RECT_FAST"))
(define paint-cache? (shim-opt "PAINT_CACHE"))

(define (cr-path c)
  (when (cr-pend? c) (materialize-rect! c))
  (cr-sk-path c))

;; puts the pending rectangle into the sk_path, as cairo_rectangle's move_to, three
;; line_to's and close_path would have (the current point etc. are already those of the
;; closed rectangle)
(define (materialize-rect! c)
  (define v (cr-pend c))
  (define p (cr-sk-path c))
  (define x0 (flvector-ref v 0))
  (define y0 (flvector-ref v 1))
  (define x1 (fl+ x0 (flvector-ref v 2)))
  (define y1 (fl+ y0 (flvector-ref v 3)))
  (set-cr-pend?! c #f)
  (sk_path_move_to p x0 y0)
  (sk_path_line_to p x1 y0)
  (sk_path_line_to p x1 y1)
  (sk_path_line_to p x0 y1)
  (sk_path_close p))

;; the pending rectangle as the scratch sk_rect
(define (pending-sk-rect c)
  (define v (cr-pend c))
  (define x0 (flvector-ref v 0))
  (define y0 (flvector-ref v 1))
  (define x1 (fl+ x0 (flvector-ref v 2)))
  (define y1 (fl+ y0 (flvector-ref v 3)))
  (define r (cr-scratch-rect c))
  (set-sk_rect-left! r (flmin x0 x1))
  (set-sk_rect-right! r (flmax x0 x1))
  (set-sk_rect-top! r (flmin y0 y1))
  (set-sk_rect-bottom! r (flmax y0 y1))
  r)

(define (reset-path! c)
  (cond
    [(cr-pend? c) (set-cr-pend?! c #f)]     ; nothing in the sk_path yet
    [(not (eq? (cr-last-op c) 'none)) (sk_path_rewind (cr-sk-path c))])
  (set-cr-has-cp?! c #f)
  (set-cr-last-op! c 'none))

;; A move_to is kept pending (last-op 'move, or 'close for the implicit move back to the
;; subpath's start) and only reaches the Skia path when a segment follows, so that
;; consecutive move_to's replace each other as in Cairo.
(define (dev-move-to! c x y)
  (set-cr-has-cp?! c #t)
  (set-cr-cp-x! c x) (set-cr-cp-y! c y)
  (set-cr-move-x! c x) (set-cr-move-y! c y)
  (set-cr-last-op! c 'move))

(define (flush-move! c)
  (when (memq (cr-last-op c) '(move close))
    (sk_path_move_to (cr-path c) (cr-move-x c) (cr-move-y c))))

(define (dev-line-to! c x y)
  (cond
    [(not (cr-has-cp? c)) (dev-move-to! c x y)]
    [(and (not (memq (cr-last-op c) '(move close)))
          (fl= x (cr-cp-x c)) (fl= y (cr-cp-y c)))
     ;; degenerate segment: Cairo drops it
     (void)]
    [else
     (flush-move! c)
     (sk_path_line_to (cr-path c) x y)
     (set-cr-cp-x! c x) (set-cr-cp-y! c y)
     (set-cr-last-op! c 'line)]))

(define (dev-curve-to! c x1 y1 x2 y2 x3 y3)
  (unless (cr-has-cp? c) (dev-move-to! c x1 y1))
  (flush-move! c)
  (sk_path_cubic_to (cr-path c) x1 y1 x2 y2 x3 y3)
  (set-cr-cp-x! c x3) (set-cr-cp-y! c y3)
  (set-cr-last-op! c 'curve))

(define (dev-close! c)
  (when (and (cr-has-cp? c) (memq (cr-last-op c) '(line curve)))
    (sk_path_close (cr-path c))
    (set-cr-cp-x! c (cr-move-x c)) (set-cr-cp-y! c (cr-move-y c))
    (set-cr-last-op! c 'close)))

(define (user->dev c x y) (m-apply (cr-ctm c) (fl x) (fl y)))

;; Appends an sk_path given in user space (only move/line/quad/conic/cubic/close) to the
;; context's path, transforming it by the CTM. Used for glyph outlines.
(define (append-user-sk-path! c p [dx 0.0] [dy 0.0])
  (define m (m-mul (m-translate dx dy) (cr-ctm c)))
  (define it (sk_path_create_rawiter p))
  (define pts (malloc (* 4 (ctype-sizeof _sk_point)) 'atomic-interior))
  (define (pt i) (m-apply m (fl (ptr-ref pts _float (* 2 i))) (fl (ptr-ref pts _float (add1 (* 2 i))))))
  (let loop ()
    (define v (sk_path_rawiter_next it pts))
    (unless (= v SK_VERB_DONE)
      (cond
        [(= v SK_VERB_MOVE) (let-values ([(x y) (pt 0)]) (dev-move-to! c x y))]
        [(= v SK_VERB_LINE) (let-values ([(x y) (pt 1)]) (dev-line-to! c x y))]
        [(= v SK_VERB_QUAD)
         (let-values ([(x0 y0) (pt 0)] [(x1 y1) (pt 1)] [(x2 y2) (pt 2)])
           (dev-curve-to! c
                          (fl+ x0 (fl* (/ 2.0 3.0) (fl- x1 x0))) (fl+ y0 (fl* (/ 2.0 3.0) (fl- y1 y0)))
                          (fl+ x2 (fl* (/ 2.0 3.0) (fl- x1 x2))) (fl+ y2 (fl* (/ 2.0 3.0) (fl- y1 y2)))
                          x2 y2))]
        [(= v SK_VERB_CONIC)
         ;; approximate the conic by a cubic with the conic's weight
         (let-values ([(x0 y0) (pt 0)] [(x1 y1) (pt 1)] [(x2 y2) (pt 2)])
           (define w (fl (sk_path_rawiter_conic_weight it)))
           (define k (fl/ (fl* 4.0 w) (fl* 3.0 (fl+ 1.0 w))))
           (dev-curve-to! c
                          (fl+ x0 (fl* k (fl- x1 x0))) (fl+ y0 (fl* k (fl- y1 y0)))
                          (fl+ x2 (fl* k (fl- x1 x2))) (fl+ y2 (fl* k (fl- y1 y2)))
                          x2 y2))]
        [(= v SK_VERB_CUBIC)
         (let-values ([(x1 y1) (pt 1)] [(x2 y2) (pt 2)] [(x3 y3) (pt 3)])
           (dev-curve-to! c x1 y1 x2 y2 x3 y3))]
        [(= v SK_VERB_CLOSE) (dev-close! c)])
      (loop)))
  (sk_path_rawiter_destroy it))

;; A new sk_path (caller deletes) with the current path mapped to user space by `inv`.
(define (path-in-space c inv)
  (define p (sk_path_clone (cr-path c)))
  (unless (m-identity? inv) (sk_path_transform p (m->sk inv)))
  p)

;; ------------------------------------------------------------------------
;; Drawing primitives

(define (fill-rule->sk r) (if (= r CAIRO_FILL_RULE_EVEN_ODD) SK_FILL_EVENODD SK_FILL_WINDING))

(define (do-fill c)
  (define canvas (sync-canvas! c))
  (when canvas
    (define paint (or (fill-paint-for c 1.0) (setup-paint! c identity-m)))
    (when paint
      (if (cr-pend? c)
          (let ([r (pending-sk-rect c)])
            (sk_canvas_draw_rect canvas r paint)
            (when (recording-target? c)
              (note-ink! c (sk_rect-left r) (sk_rect-top r) (sk_rect-right r) (sk_rect-bottom r))))
          (do-fill-path c canvas paint)))))

(define (do-fill-path c canvas paint)
  (let ()
    (let ()
      (define p (cr-path c))
      (sk_path_set_filltype p (fill-rule->sk (gstate-fill-rule (cr-gs c))))
      (draw-device-path! c canvas p paint 'fill)
      (when (recording-target? c)
        (define r (make-sk_rect 0.0 0.0 0.0 0.0))
        (sk_path_compute_tight_bounds p r)
        (note-ink! c (sk_rect-left r) (sk_rect-top r) (sk_rect-right r) (sk_rect-bottom r))))))

;; `k`: the pen's scale (see m-uniform-scale), 1.0 when stroking in user space
(define (configure-stroke! paint g [k 1.0])
  (sk_paint_set_style paint SK_PAINT_STROKE)
  (sk_paint_set_stroke_width paint (fl* k (fl (gstate-line-width g))))
  (sk_paint_set_stroke_cap paint (gstate-cap g))
  (sk_paint_set_stroke_join paint (gstate-join g))
  (sk_paint_set_stroke_miter paint (fl (gstate-miter g)))
  (define dash (gstate-dash g))
  (when dash
    (define v (if (odd? (vector-length dash)) (vector-append dash dash) dash))
    (define arr (malloc (* 4 (vector-length v)) 'atomic-interior))
    (for ([d (in-vector v)] [i (in-naturals)]) (ptr-set! arr _float i (fl* k (fl d))))
    (define pe (sk_path_effect_create_dash arr (vector-length v) (fl* k (fl (gstate-dash-offset g)))))
    (when pe
      (sk_paint_set_path_effect paint pe)
      (sk_path_effect_unref pe))))

(define (vector-append a b) (list->vector (append (vector->list a) (vector->list b))))

;; stroke outline of the current path in user space (caller deletes), or #f
(define (stroke-outline c)
  (define g (cr-gs c))
  (define inv (m-invert (gstate-ctm g)))
  (and inv
       (let ([user (path-in-space c inv)]
             [paint (sk_paint_new)]
             [out (sk_path_new)])
         (sk_paint_set_antialias paint #t)
         (configure-stroke! paint g)
         (sk_paint_get_fill_path paint user out #f (m->sk (gstate-ctm g)))
         (sk_paint_delete paint)
         (sk_path_delete user)
         out)))

(define (do-stroke c)
  (define g (cr-gs c))
  (define canvas (sync-canvas! c))
  (define ctm (gstate-ctm g))
  (define inv (m-invert ctm))
  (when (and canvas inv (positive? (gstate-line-width g)))
    (define k (m-uniform-scale ctm))
    (define paint (or (and k (stroke-paint-for c g k))
                      (let ([p (setup-paint! c (if k identity-m ctm))])
                        (when (and p k) (configure-stroke! p g k))
                        p)))
    (when paint
      (cond
        [k
         ;; no rotation or shear: stroke the device path with the pen scaled by k
         (if (and (cr-pend? c) (not (gstate-dash g)))
             (sk_canvas_draw_rect canvas (pending-sk-rect c) paint)
             (draw-device-path! c canvas (cr-path c) paint (and (not (gstate-dash g)) 'stroke)))]
        [else
         (configure-stroke! paint g)
         (define user (path-in-space c inv))
         (sk_canvas_save canvas)
         (set-canvas-matrix! c canvas ctm)
         (sk_canvas_draw_path canvas user paint)
         (sk_canvas_restore canvas)
         (sk_path_delete user)])
      (when (recording-target? c)
        (define out (stroke-outline c))
        (when out
          (define r (make-sk_rect 0.0 0.0 0.0 0.0))
          (sk_path_compute_tight_bounds out r)
          (sk_path_delete out)
          (define-values (l t rt b) (m-bbox ctm (sk_rect-left r) (sk_rect-top r) (sk_rect-right r) (sk_rect-bottom r)))
          (note-ink! c l t rt b))))))

;; Cairo uses a mask as coverage: dst' = (src op dst) * m + dst * (1 - m). For OVER and
;; the other operators where that equals compositing src*m, one pass with the product
;; shader is right; SOURCE and CLEAR need the explicit lerp.
(define (draw-masked-special! c canvas alpha mask mask-ctm)
  (define g (cr-gs c))
  (define op (gstate-op g))
  (define paint (cr-paint c))
  ;; pass 1: dst *= (1 - m)
  (define msh (pattern->shader c mask mask-ctm identity-m))
  (when msh
    (sk_paint_reset paint)
    (sk_paint_set_antialias paint #t)
    (sk_paint_set_blendmode paint SK_BLEND_DSTOUT)
    (sk_paint_set_shader paint msh)
    (sk_shader_unref msh)
    (sk_canvas_draw_paint canvas paint)
    ;; pass 2 (SOURCE): dst += src * m
    (when (= op CAIRO_OPERATOR_SOURCE)
      (define p2 (setup-paint! c identity-m alpha #:mask mask #:mask-ctm mask-ctm))
      (when p2
        (sk_paint_set_blendmode p2 SK_BLEND_PLUS)
        (sk_canvas_draw_paint canvas p2)))))

;; Operators for which a transparent source leaves the destination unchanged, so that a
;; paint can be limited to the source's extent (as Cairo does).
(define (bounded-op? op)
  (not (memv op (list CAIRO_OPERATOR_CLEAR CAIRO_OPERATOR_SOURCE CAIRO_OPERATOR_IN
                      CAIRO_OPERATOR_OUT CAIRO_OPERATOR_DEST_IN CAIRO_OPERATOR_DEST_ATOP))))

;; Device-space bounds of the source when it is a surface without extension:
;; (values l t r b D) with the pattern-space rectangle and D mapping it to device space,
;; or #f
(define (source-extent c)
  (define g (cr-gs c))
  (define src (gstate-source g))
  (and (eq? (pattern-kind src) 'surface)
       (= (pattern-extend src) CAIRO_EXTEND_NONE)
       (let ([s (pattern-surface src)])
         (define r
           (case (surface-kind s)
             [(recording) (let ([ink (surface-ink s)])
                            (if ink
                                (vector (vector-ref ink 0) (vector-ref ink 1) (vector-ref ink 2) (vector-ref ink 3))
                                (vector 0.0 0.0 0.0 0.0)))]
             [(image gpu) (vector 0.0 0.0 (fl (surface-width s)) (fl (surface-height s)))]
             [else #f]))
         (and r
              (cons r (m-mul (or (m-invert (pattern-matrix src)) identity-m) (gstate-source-ctm g)))))))

;; Fast path: an image surface source under an axis-aligned transformation is drawn with
;; drawImageRect instead of a shader. Returns #t if it drew.
(define (draw-image-fast! c canvas alpha)
  (define ext (source-extent c))
  (define g (cr-gs c))
  (define src (gstate-source g))
  (define s (pattern-surface src))
  (and ext
       (or (and (eq? (surface-kind s) 'image) (surface-pixels s))
           (gpu-surface? s))
       (positive? (surface-width s)) (positive? (surface-height s))
       (let ([D (cdr ext)])
         (and (zero? (m-yx D)) (zero? (m-xy D))
              (positive? (m-xx D)) (positive? (m-yy D))
              (let* ([paint (cr-paint c)]
                     [w (fl (surface-width s))]
                     [h (fl (surface-height s))]
                     [dst (cr-scratch-rect c)]
                     ;; a CPU image into a GPU surface: copy only the visible part
                     [gpu-part? (and (gpu-surface? (cr-target c)) (eq? (surface-kind s) 'image))])
                (sk_paint_reset paint)
                (sk_paint_set_antialias paint (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE)))
                (sk_paint_set_blendmode paint (op->blend (gstate-op g)))
                (sk_paint_set_color paint (if (fl= alpha 1.0) #xFF000000 (argb alpha 0.0 0.0 0.0)))
                (define-values (l t) (m-apply D 0.0 0.0))
                (define-values (r b) (m-apply D w h))
                (define sampling (filter->sampling (pattern-filter src)))
                (define scaled
                  (and (not (and (fl= (m-xx D) 1.0) (fl= (m-yy D) 1.0)))
                       (eq? (surface-kind s) 'image)
                       (not (recording-target? c))
                       (= (gstate-op g) CAIRO_OPERATOR_OVER)
                       (not (need-image-copy? c s))
                       (scaled-image-for s D (pattern-filter src) sampling
                                         (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE)))))
                (cond
                  [scaled
                   ;; (the shim normally runs in atomic mode already; the cache is shared)
                   (start-atomic)
                   (sk_canvas_draw_image canvas (scaled-image scaled)
                                         (flfloor l) (flfloor t) nearest-sampling paint)
                   (end-atomic)]
                  [gpu-part?
                   (define-values (img src-rect dst-rect) (gpu-target-image-part c s D l t r b))
                   (when img
                     (sk_canvas_draw_image_rect canvas img src-rect dst-rect sampling paint)
                     (sk_image_unref img))]
                  [else
                   (define img (source-image s (cr-target c) (need-image-copy? c s)))
                   (when img
                     (set-sk_rect-left! dst l)
                     (set-sk_rect-top! dst t)
                     (set-sk_rect-right! dst r)
                     (set-sk_rect-bottom! dst b)
                     (sk_canvas_draw_image_rect canvas img #f dst sampling paint)
                     (sk_image_unref img))])
                (when (recording-target? c) (note-ink! c l t r b))
                #t)))))

;; A CPU image drawn into a GPU surface is uploaded when the GPU work is flushed, so it
;; must be a copy; copy (and upload) only the part inside the clip, not the whole image
;; (a canvas's backing store is most of a window, and a keystroke repaints a few lines).
;; Returns (values image src-rect dst-rect); image is #f when nothing is visible.
(define (gpu-target-image-part c s D l t r b)
  (define-values (cl ct cr* cb)
    (let ([v (call-with-values (lambda () (clip-device-bounds c)) list)])
      (if (= (length v) 4) (apply values v) (values 0.0 0.0 0.0 0.0))))
  (define sx (m-xx D))
  (define sy (m-yy D))
  (define sw (surface-width s))
  (define sh (surface-height s))
  ;; visible part in source pixels, outset by one pixel for filtering
  (define x0 (max 0 (sub1 (exact-floor (/ (- (max l cl) l) sx)))))
  (define y0 (max 0 (sub1 (exact-floor (/ (- (max t ct) t) sy)))))
  (define x1 (min sw (add1 (exact-ceiling (/ (- (min r cr*) l) sx)))))
  (define y1 (min sh (add1 (exact-ceiling (/ (- (min b cb) t) sy)))))
  (cond
    [(or (>= x0 x1) (>= y0 y1)) (values #f #f #f)]
    [(and (= x0 0) (= y0 0) (= x1 sw) (= y1 sh))
     (values (surface-image s #t) #f (make-sk_rect l t r b))]
    [else
     (define stride (surface-stride s))
     (define img (sk_image_new_raster_copy (format->imageinfo (surface-format s) (- x1 x0) (- y1 y0))
                                           (ptr-add (surface-pixels s)
                                                    (+ (* y0 stride)
                                                       (* x0 (if (= (surface-format s) CAIRO_FORMAT_A8) 1 4))))
                                           stride))
     (values img #f (make-sk_rect (+ l (* x0 sx)) (+ t (* y0 sy)) (+ l (* x1 sx)) (+ t (* y1 sy))))]))

;; ------------------------------------------------------------------------
;; Reused scaled images
;;
;; Skia's software bilinear sampling is several times slower than pixman's (with the
;; libSkiaSharp build used, ~4.7 vs ~1.4 ns per destination pixel on Apple silicon; nearest
;; ~1.5 vs ~0.8), and programs tend to draw the same bitmap at the same scale again and
;; again (every repaint). So when an image surface is drawn scaled with OVER a second time
;; with the same scale, filter, antialiasing and sub-pixel phase, the scaled source is drawn
;; once into an offscreen image and later draws composite that image 1:1 (Skia's sprite
;; blitter). The offscreen holds what the direct draw composites (the filtered source times
;; the edge coverage, premultiplied), so the pixels are the same up to one rounding step.
;; Each entry keeps a copy of the source's pixels and is used only while the source still
;; has exactly those pixels (compared with memcmp, which costs a fraction of the sampling),
;; so pixels written directly are noticed without relying on cairo_surface_mark_dirty. A
;; source that changed between two draws is not cached again.

;; The per-source state lives in the source surface (`surface-scaled-state`: key -> entry,
;; 'once or 'volatile), so no global table keeps a surface (and its pixels) alive; the
;; global table only lists entries, for the size limits.
(struct scaled (state key copy nbytes image pixels [stamp #:mutable]))

(define memcmp (get-ffi-obj 'memcmp #f (_fun _pointer _pointer _size -> _int) (lambda () #f)))

(define scaled-entries (make-hasheq))     ; scaled -> #t
(define scaled-bytes 0)
(define scaled-clock 0)
(define SCALED-MAX-BYTES (* 32 1024 1024))
(define SCALED-MAX-ENTRIES 128)
(define SCALED-MAX-KEYS-PER-SOURCE 64)
(define SCALED-MAX-SOURCE-BYTES (* 4 1024 1024))
(define SCALED-MAX-DEST-PIXELS (* 1024 1024))

;; the entry to composite 1:1 for drawing image surface `s` with D (axis-aligned, positive
;; scales; pattern space -> device), or #f to draw directly
(define (scaled-image-for s D filter sampling aa?)
  (and memcmp
       (memv (surface-format s) (list CAIRO_FORMAT_ARGB32 CAIRO_FORMAT_RGB24))
       (begin
         (start-atomic)
         (begin0
           (scaled-image-for* s D filter sampling aa?)
           (end-atomic)))))

(define (scaled-image-for* s D filter sampling aa?)
  (define x0 (m-x0 D))
  (define y0 (m-y0 D))
  ;; the sub-pixel phase, to 1/1024 pixel: positions computed by scaling often differ only
  ;; by floating-point noise, and a shift of at most 1/2048 pixel is invisible
  (define-syntax-rule (phase v) (fl/ (flround (fl* (fl- v (flfloor v)) 1024.0)) 1024.0))
  (define key (vector (m-xx D) (m-yy D) (phase x0) (phase y0) filter aa?))
  (define st (or (surface-scaled-state s)
                 (let ([st (make-hash)])
                   (set-surface-scaled-state! s st)
                   st)))
  (define v (hash-ref st key #f))
  (cond
    [(scaled? v)
     (cond
       [(zero? (memcmp (scaled-copy v) (surface-pixels s) (* (surface-stride s) (surface-height s))))
        (set! scaled-clock (add1 scaled-clock))
        (set-scaled-stamp! v scaled-clock)
        v]
       [else
        (scaled-drop! v)
        (hash-set! st key 'volatile)
        #f])]
    [(eq? v 'once) (make-scaled! st key s D sampling aa?)]
    [(eq? v 'volatile) #f]
    [else
     (when ((hash-count st) . >= . SCALED-MAX-KEYS-PER-SOURCE)
       ;; drawn at many scales or phases: start over
       (for ([v (in-list (hash-values st))])
         (when (scaled? v) (scaled-drop! v)))
       (hash-clear! st))
     (hash-set! st key 'once)
     #f]))

(define (make-scaled! st key s D sampling aa?)
  (define fx (vector-ref key 2))
  (define fy (vector-ref key 3))
  (define r (fl+ fx (fl* (m-xx D) (fl (surface-width s)))))
  (define b (fl+ fy (fl* (m-yy D) (fl (surface-height s)))))
  (define tw (fl->exact-integer (flceiling r)))
  (define th (fl->exact-integer (flceiling b)))
  (define n (* (surface-stride s) (surface-height s)))
  (and (<= (* tw th) SCALED-MAX-DEST-PIXELS)
       (<= n SCALED-MAX-SOURCE-BYTES)
       (let* ([stride (* 4 tw)]
              [size (* stride th)]
              [px (malloc (max 4 size) 'raw)]
              [info (make-sk_imageinfo #f tw th SK_COLORTYPE_BGRA8888 SK_ALPHATYPE_PREMUL)]
              [sk (sk_surface_new_raster_direct info px stride #f #f #f)])
         (cond
           [(not sk) (free px) #f]
           [else
            (define cv (sk_surface_get_canvas sk))
            (sk_canvas_clear cv 0)
            (define p (sk_paint_new))
            (sk_paint_set_antialias p aa?)
            (sk_paint_set_color p #xFF000000)
            (define img (surface-image s #f))
            (sk_canvas_draw_image_rect cv img #f (make-sk_rect fx fy r b) sampling p)
            (sk_image_unref img)
            (sk_paint_delete p)
            (sk_surface_unref sk)
            (define pm (sk_pixmap_new_with_params info px stride))
            (define timg (sk_image_new_raster pm #f #f))
            (sk_pixmap_destructor pm)
            (define copy (malloc (max 4 n) 'raw))
            (memcpy copy (surface-pixels s) n)
            (set! scaled-clock (add1 scaled-clock))
            (define e (scaled st key copy (+ n size) timg px scaled-clock))
            (hash-set! st key e)
            (hash-set! scaled-entries e #t)
            (set! scaled-bytes (+ scaled-bytes (scaled-nbytes e)))
            (let loop ()
              (when (and ((hash-count scaled-entries) . > . 1)
                         (or (scaled-bytes . > . SCALED-MAX-BYTES)
                             ((hash-count scaled-entries) . > . SCALED-MAX-ENTRIES)))
                (define old (for/fold ([old #f]) ([v (in-hash-keys scaled-entries)])
                              (if (or (not old) (< (scaled-stamp v) (scaled-stamp old))) v old)))
                (hash-remove! (scaled-state old) (scaled-key old))
                (scaled-drop! old)
                (loop)))
            e]))))

;; frees an entry's memory (the caller updates the source's state)
(define (scaled-drop! e)
  (hash-remove! scaled-entries e)
  (set! scaled-bytes (- scaled-bytes (scaled-nbytes e)))
  (sk_image_unref (scaled-image e))
  (free (scaled-pixels e))
  (free (scaled-copy e)))

;; a surface's memory is about to go away
(define (scaled-forget-surface! s)
  (when (surface-scaled-state s)
    (start-atomic)
    (scaled-forget-surface!* s)
    (end-atomic)))

(define (scaled-forget-surface!* s)
  (for ([v (in-list (hash-values (surface-scaled-state s)))])
    (when (scaled? v) (scaled-drop! v)))
  (set-surface-scaled-state! s #f))

(define (do-paint c alpha #:mask [mask #f] #:mask-ctm [mask-ctm #f])
  (define canvas (sync-canvas! c))
  (when canvas
    (define op (gstate-op (cr-gs c)))
    (define special? (and mask (memv op (list CAIRO_OPERATOR_SOURCE CAIRO_OPERATOR_CLEAR))))
    (define fast? (and (not mask) (bounded-op? op) (draw-image-fast! c canvas alpha)))
    (define paint (if (or special? fast?)
                      (begin (when special? (draw-masked-special! c canvas alpha mask mask-ctm)) #f)
                      (setup-paint! c identity-m alpha #:mask mask #:mask-ctm mask-ctm)))
    (when special? (note-ink! c (- UNBOUNDED) (- UNBOUNDED) UNBOUNDED UNBOUNDED))
    (when paint
      (define ext (and (bounded-op? op) (source-extent c)))
      (cond
        [ext
         ;; cover the source rectangle, outset by one source pixel for filtering
         (define r (car ext))
         (define D (cdr ext))
         (define l (- (vector-ref r 0) 1.0))
         (define t (- (vector-ref r 1) 1.0))
         (define rt (+ (vector-ref r 2) 1.0))
         (define b (+ (vector-ref r 3) 1.0))
         (define p (sk_path_new))
         (define-values (x1 y1) (m-apply D l t))
         (define-values (x2 y2) (m-apply D rt t))
         (define-values (x3 y3) (m-apply D rt b))
         (define-values (x4 y4) (m-apply D l b))
         (sk_path_move_to p x1 y1)
         (sk_path_line_to p x2 y2)
         (sk_path_line_to p x3 y3)
         (sk_path_line_to p x4 y4)
         (sk_path_close p)
         (sk_canvas_draw_path canvas p paint)
         (sk_path_delete p)
         (when (recording-target? c)
           (define-values (l2 t2 r2 b2) (m-bbox D (vector-ref r 0) (vector-ref r 1) (vector-ref r 2) (vector-ref r 3)))
           (note-ink! c l2 t2 r2 b2))]
        [else
         (sk_canvas_draw_paint canvas paint)
         (note-ink! c (- UNBOUNDED) (- UNBOUNDED) UNBOUNDED UNBOUNDED)]))))

;; Draws with the canvas matrix set to the CTM: `proc` receives canvas and paint.
;; Used by the Pango shim for glyphs. Returns #f if nothing can be drawn.
(define (call-with-user-canvas c proc)
  (define canvas (sync-canvas! c))
  (define ctm (cr-ctm c))
  (when (and canvas (m-invertible? ctm))
    (define paint (or (fill-paint-for c 1.0) (setup-paint! c ctm)))
    (when paint
      (sk_canvas_save canvas)
      (set-canvas-matrix! c canvas ctm)
      (proc canvas paint)
      (sk_canvas_restore canvas))))

;; Like call-with-user-canvas, but `proc` also receives the offset (dx, dy) to add to user
;; coordinates: when the CTM is a translation, the canvas matrix is left alone (identity)
;; and (dx, dy) is the translation, which draws the same pixels with fewer Skia calls.
(define (call-with-user-canvas/offset c proc)
  (define ctm (cr-ctm c))
  (cond
    [(m-translation? ctm)
     (define canvas (sync-canvas! c))
     (when canvas
       (define paint (or (fill-paint-for c 1.0) (setup-paint! c identity-m)))
       (when paint
         (proc canvas paint (m-x0 ctm) (m-y0 ctm))))]
    [else
     (call-with-user-canvas c (lambda (canvas paint) (proc canvas paint 0.0 0.0)))]))

(define (m-invertible? m)
  (define d (m-det m))
  (not (or (fl= d 0.0) (nan? d))))

;; ------------------------------------------------------------------------
;; Public API: contexts

(define (cairo_version) 11800)
(provide-protected cairo_version)

(define (cairo_create* s-in)
  (define s (->surface s-in))
  (surface-reference! s)
  (define paint (sk_paint_new))
  (cr (make-handle 'cairo_t) s '() (new-gstate) '()
      (sk_path_new) #f 0.0 0.0 0.0 0.0 'none paint #f
      (make-sk_rect 0.0 0.0 0.0 0.0)
      (malloc 8 'atomic-interior)
      (m->sk44 identity-m)
      #f
      (make-sk_runbuffer #f #f #f #f)
      #f (make-flvector 4 0.0) #f #f #f #f (make-flvector 6 -1.0)))

;; a text blob builder owned by the context (sk_textblob_builder_make leaves it empty)
(define (cr-text-builder c)
  (or (cr-scratch-builder c)
      (let ([b (sk_textblob_builder_new)])
        (set-cr-scratch-builder! c b)
        b)))

(define (cairo_destroy* c)
  (unless (cr-dead? c)
    (set-cr-dead?! c #t)
    (let loop ()
      (unless (null? (cr-saves c))
        (cairo_restore c)
        (loop)))
    (let loop ()
      (unless (null? (cr-groups c))
        (define gp (cairo_pop_group c))
        (pattern-release! gp)
        (loop)))
    (pattern-release! (gstate-source (cr-gs c)))
    (define s (cr-target c))
    ;; drop our clip from a shared canvas
    (when (and (surface-canvas s) (not (null? (gstate-clip (cr-gs c))))
               (eq? (surface-applied-clip s) (gstate-clip (cr-gs c))))
      (sk_canvas_restore_to_count (surface-canvas s) (surface-base-count s))
      (set-surface-applied-clip! s '()))
    (surface-release! s)
    (sk_path_delete (cr-sk-path c))
    (sk_paint_delete (cr-paint c))
    (when (cr-fill-paint c) (sk_paint_delete (cr-fill-paint c)))
    (when (cr-stroke-paint c) (sk_paint_delete (cr-stroke-paint c)))
    (when (cr-scratch-builder c)
      (sk_textblob_builder_delete (cr-scratch-builder c))
      (set-cr-scratch-builder! c #f))))

(define cairo_destroy ((deallocator) cairo_destroy*))
(define cairo_create ((allocator cairo_destroy) cairo_create*))
(provide-protected cairo_destroy cairo_create)

(define/pp (cairo_get_target c) (cr-target-base c))
(define (cr-target-base c)
  (if (null? (cr-groups c)) (cr-target c) (car (last (cr-groups c)))))
(define (last l) (if (null? (cdr l)) (car l) (last (cdr l))))

(define/pp (cairo_save c)
  (set-cr-saves! c (cons (cr-gs c) (cr-saves c)))
  (set-cr-gs! c (copy-gstate (cr-gs c))))

(define/pp (cairo_restore c)
  (unless (null? (cr-saves c))
    (pattern-release! (gstate-source (cr-gs c)))
    (set-cr-gs! c (car (cr-saves c)))
    (set-cr-saves! c (cdr (cr-saves c)))))

;; ------------------------------------------------------------------------
;; Transformations

(define (set-ctm! c m) (set-gstate-ctm! (cr-gs c) m))

;; Translations by 0, scales by 1 and rotations by 0 (as racket/draw applies for every
;; matrix reset, and for each clipping region) leave the matrix alone.
(define-syntax-rule (unless-identity [v id] ... body)
  (unless (and (fl= v id) ...) body))

(define/pp (cairo_translate c tx ty)
  (let ([tx (fl tx)] [ty (fl ty)])
    (unless-identity [tx 0.0] [ty 0.0]
      (set-ctm! c (m-mul (m-translate tx ty) (cr-ctm c))))))
(define/pp (cairo_scale c sx sy)
  (let ([sx (fl sx)] [sy (fl sy)])
    (unless-identity [sx 1.0] [sy 1.0]
      (set-ctm! c (m-mul (m-scale sx sy) (cr-ctm c))))))
(define/pp (cairo_rotate c a)
  (let ([a (fl a)])
    (unless-identity [a 0.0]
      (set-ctm! c (m-mul (m-rotate a) (cr-ctm c))))))
(define/pp (cairo_transform c mp) (set-ctm! c (m-mul (cm->m mp) (cr-ctm c))))
(define/pp (cairo_identity_matrix c) (set-ctm! c identity-m))
(define/pp (cairo_get_matrix c mp) (m->cm! (cr-ctm c) mp))
(define/pp (cairo_set_matrix c mp) (set-ctm! c (cm->m mp)))

(define/pp (cairo_matrix_init_translate mp tx ty) (m->cm! (m-translate (fl tx) (fl ty)) mp))
(define/pp (cairo_matrix_init mp xx yx xy yy x0 y0) (m->cm! (vector (fl xx) (fl yx) (fl xy) (fl yy) (fl x0) (fl y0)) mp))
(define/pp (cairo_matrix_translate mp tx ty)
  (let ([tx (fl tx)] [ty (fl ty)])
    (unless-identity [tx 0.0] [ty 0.0]
      (m->cm! (m-mul (m-translate tx ty) (cm->m mp)) mp))))
(define/pp (cairo_matrix_scale mp sx sy)
  (let ([sx (fl sx)] [sy (fl sy)])
    (unless-identity [sx 1.0] [sy 1.0]
      (m->cm! (m-mul (m-scale sx sy) (cm->m mp)) mp))))
(define/pp (cairo_matrix_rotate mp a)
  (let ([a (fl a)])
    (unless-identity [a 0.0]
      (m->cm! (m-mul (m-rotate a) (cm->m mp)) mp))))
(define/pp (cairo_matrix_multiply r a b) (m->cm! (m-mul (cm->m a) (cm->m b)) r))

;; ------------------------------------------------------------------------
;; Sources and stroke parameters

(define (set-source! c p)
  (pattern-reference! p)
  (define g (cr-gs c))
  (pattern-release! (gstate-source g))
  (set-gstate-source! g p)
  (set-gstate-source-ctm! g (gstate-ctm g)))

(define (set-source-color! c r g b a)
  (define gs (cr-gs c))
  (define old (gstate-source gs))
  (cond
    [(and (eq? (pattern-kind old) 'solid) (eqv? (pattern-refcount old) 1))
     ;; only the current gstate refers to the source (Cairo would release it now), so
     ;; change it in place instead of allocating a pattern per color change
     (set-pattern-color! old (vector (fl r) (fl g) (fl b) (fl a)))
     (set-gstate-source-ctm! gs (gstate-ctm gs))]
    [else
     (define p (new-pattern 'solid #:color (vector (fl r) (fl g) (fl b) (fl a))))
     (set-source! c p)
     (pattern-release! p)]))

(define/pp (cairo_set_source_rgb c r g b) (set-source-color! c r g b 1.0))
(define/pp (cairo_set_source_rgba c r g b a) (set-source-color! c r g b a))
(define/pp (cairo_set_source c p) (set-source! c p))
(define/pp (cairo_get_source c) (gstate-source (cr-gs c)))
(define/pp (cairo_set_source_surface c s x y)
  (define p (new-pattern 'surface #:surface (->surface s)))
  (set-pattern-matrix! p (m-translate (fl (- x)) (fl (- y))))
  (set-source! c p)
  (pattern-release! p))

(define/pp (cairo_set_line_width c w) (set-gstate-line-width! (cr-gs c) (fl w)))
(define/pp (cairo_set_line_cap c v) (set-gstate-cap! (cr-gs c) v))
(define/pp (cairo_set_line_join c v) (set-gstate-join! (cr-gs c) v))
(define/pp (cairo_set_dash c v offset)
  (define g (cr-gs c))
  (define total (for/sum ([d (in-vector v)]) d))
  (cond
    [(or (zero? (vector-length v)) (not (positive? total)))
     (set-gstate-dash! g #f)]
    [else
     (set-gstate-dash! g (for/vector ([d (in-vector v)]) (fl (max d 0.0))))
     (set-gstate-dash-offset! g (fl offset))]))
(define/pp (cairo_set_antialias c v) (set-gstate-antialias! (cr-gs c) v))
(define/pp (cairo_set_fill_rule c v) (set-gstate-fill-rule! (cr-gs c) v))
(define/pp (cairo_get_operator c) (gstate-op (cr-gs c)))
(define/pp (cairo_set_operator c v) (set-gstate-op! (cr-gs c) v))

;; ------------------------------------------------------------------------
;; Paths

(define/pp (cairo_new_path c) (reset-path! c))

(define/pp (cairo_move_to c x y)
  (define-values (dx dy) (user->dev c x y))
  (cond
    [(eq? (cr-last-op c) 'move)
     ;; Cairo replaces a trailing move_to; Skia does, too
     (dev-move-to! c dx dy)]
    [else (dev-move-to! c dx dy)]))

(define/pp (cairo_line_to c x y)
  (define-values (dx dy) (user->dev c x y))
  (dev-line-to! c dx dy))

(define/pp (cairo_rel_move_to c x y)
  (when (cr-has-cp? c)
    (define-values (dx dy) (m-apply-dist (cr-ctm c) (fl x) (fl y)))
    (dev-move-to! c (fl+ (cr-cp-x c) dx) (fl+ (cr-cp-y c) dy))))

(define/pp (cairo_rel_line_to c x y)
  (when (cr-has-cp? c)
    (define-values (dx dy) (m-apply-dist (cr-ctm c) (fl x) (fl y)))
    (dev-line-to! c (fl+ (cr-cp-x c) dx) (fl+ (cr-cp-y c) dy))))

(define/pp (cairo_curve_to c x1 y1 x2 y2 x3 y3)
  (define-values (a b) (user->dev c x1 y1))
  (define-values (d e) (user->dev c x2 y2))
  (define-values (f g) (user->dev c x3 y3))
  (dev-curve-to! c a b d e f g))

(define/pp (cairo_close_path c) (dev-close! c))

(define/pp (cairo_rectangle c x y w h)
  (let ([x (fl x)] [y (fl y)] [w (fl w)] [h (fl h)])
    (define ctm (cr-ctm c))
    (define-values (dw dh) (m-apply-dist ctm w h))
    (cond
      [(and rect-fast?
            (eq? (cr-last-op c) 'none)
            (fl= (m-yx ctm) 0.0) (fl= (m-xy ctm) 0.0)
            (fl> (flabs dw) 0.0) (fl> (flabs dh) 0.0)
            (fl< (flabs dw) 1e15) (fl< (flabs dh) 1e15))
       ;; an axis-aligned rectangle on an empty path: kept as it is until the path is needed
       (define-values (x0 y0) (m-apply ctm x y))
       (define v (cr-pend c))
       (flvector-set! v 0 x0) (flvector-set! v 1 y0)
       (flvector-set! v 2 dw) (flvector-set! v 3 dh)
       (set-cr-pend?! c #t)
       (dev-move-to! c x0 y0)
       (set-cr-last-op! c 'close)]
      [else (cairo_rectangle/path c x y w h)])))

(define (cairo_rectangle/path c x y w h)
  (let ()
    (cairo_move_to c x y)
    (cairo_rel_line_to c w 0.0)
    (cairo_rel_line_to c 0.0 h)
    (cairo_rel_line_to c (fl- 0.0 w) 0.0)
    (cairo_close_path c)))

;; Arcs, following cairo-arc.c so that paths have the same shape
(define arc-error-table
  (vector (cons (/ pi 1.0) 0.0185185185185185036127)
          (cons (/ pi 2.0) 0.000272567143730179811158)
          (cons (/ pi 3.0) 2.38647043651461047433e-05)
          (cons (/ pi 4.0) 4.2455377443222443279e-06)
          (cons (/ pi 5.0) 1.11281001494389081528e-06)
          (cons (/ pi 6.0) 3.72662000942734705475e-07)
          (cons (/ pi 7.0) 1.47783685574284411325e-07)
          (cons (/ pi 8.0) 6.63240432022601149057e-08)
          (cons (/ pi 9.0) 3.2715520137536980553e-08)
          (cons (/ pi 10.0) 1.73863223499021216974e-08)
          (cons (/ pi 11.0) 9.81410988043554039085e-09)))

(define (arc-error-normalized angle)
  (* k2/27 (expt (sin (/ angle 4.0)) 6) (/ 1.0 (expt (cos (/ angle 4.0)) 2))))
(define k2/27 (/ 2.0 27.0))

(define (arc-max-angle tolerance)
  (or (for/first ([e (in-vector arc-error-table)] #:when (< (cdr e) tolerance)) (car e))
      (let loop ([i 12])
        (define angle (/ pi i))
        (if (and (> (arc-error-normalized angle) tolerance) (< i 1000))
            (loop (add1 i))
            angle))))

(define (arc-segments-needed angle radius ctm tolerance)
  (define a (m-xx ctm)) (define b (m-yx ctm)) (define c (m-xy ctm)) (define d (m-yy ctm))
  (define i (+ (* a a) (* b b)))
  (define j (+ (* c c) (* d d)))
  (define f (* 0.5 (+ i j)))
  (define g (* 0.5 (- i j)))
  (define h (+ (* a c) (* b d)))
  (define major-axis (* radius (sqrt (+ f (sqrt (+ (* g g) (* h h)))))))
  (if (<= major-axis 0.0)
      1
      (max 1 (inexact->exact (ceiling (/ (abs angle) (arc-max-angle (/ 0.1 major-axis))))))))

(define (arc-segment c xc yc radius angle-a angle-b)
  (define r-sin-a (* radius (sin angle-a)))
  (define r-cos-a (* radius (cos angle-a)))
  (define r-sin-b (* radius (sin angle-b)))
  (define r-cos-b (* radius (cos angle-b)))
  (define h (* k4/3 (tan (/ (- angle-b angle-a) 4.0))))
  (cairo_curve_to c
                  (- (+ xc r-cos-a) (* h r-sin-a)) (+ yc r-sin-a (* h r-cos-a))
                  (+ xc r-cos-b (* h r-sin-b)) (- (+ yc r-sin-b) (* h r-cos-b))
                  (+ xc r-cos-b) (+ yc r-sin-b)))
(define k4/3 (/ 4.0 3.0))

(define (arc-in-direction c xc yc radius angle-min angle-max forward?)
  (let ([angle-max (let loop ([am angle-max])
                     (if (> (- am angle-min) (* 4 pi)) (loop (- am (* 2 pi))) am))])
    (cond
      [(> (- angle-max angle-min) pi)
       (define mid (+ angle-min (/ (- angle-max angle-min) 2.0)))
       (if forward?
           (begin (arc-in-direction c xc yc radius angle-min mid forward?)
                  (arc-in-direction c xc yc radius mid angle-max forward?))
           (begin (arc-in-direction c xc yc radius mid angle-max forward?)
                  (arc-in-direction c xc yc radius angle-min mid forward?)))]
      [(not (= angle-max angle-min))
       (define segments (arc-segments-needed (- angle-max angle-min) radius (cr-ctm c) 0.1))
       (define step0 (/ (- angle-max angle-min) segments))
       (define-values (a0 a1 step)
         (if forward?
             (values angle-min angle-max step0)
             (values angle-max angle-min (- step0))))
       (cairo_line_to c (+ xc (* radius (cos a0))) (+ yc (* radius (sin a0))))
       (let loop ([i 0] [a a0])
         (if (< i (sub1 segments))
             (begin (arc-segment c xc yc radius a (+ a step))
                    (loop (add1 i) (+ a step)))
             (arc-segment c xc yc radius a a1)))])))

(define/pp (cairo_arc c xc yc radius angle1 angle2)
  (let* ([xc (fl xc)] [yc (fl yc)] [radius (fl radius)] [angle1 (fl angle1)] [angle2 (fl angle2)]
         [angle2 (if (< angle2 angle1)
                     (let* ([a (- angle2 angle1)]
                            [a (- a (* (* 2 pi) (truncate (/ a (* 2 pi)))))]
                            [a (if (< a 0) (+ a (* 2 pi)) a)])
                       (+ a angle1))
                     angle2)])
    (cond
      [(<= radius 0.0) (cairo_line_to c xc yc)]
      [else
       (cairo_line_to c (+ xc (* radius (cos angle1))) (+ yc (* radius (sin angle1))))
       (when (> angle2 angle1)
         (arc-in-direction c xc yc radius angle1 angle2 #t))])))

(define/pp (cairo_arc_negative c xc yc radius angle1 angle2)
  (let* ([xc (fl xc)] [yc (fl yc)] [radius (fl radius)] [angle1 (fl angle1)] [angle2 (fl angle2)]
         [angle2 (if (> angle2 angle1)
                     (let* ([a (- angle2 angle1)]
                            [a (- a (* (* 2 pi) (truncate (/ a (* 2 pi)))))]
                            [a (if (> a 0) (- a (* 2 pi)) a)])
                       (+ a angle1))
                     angle2)])
    (cond
      [(<= radius 0.0) (cairo_line_to c xc yc)]
      [else
       (cairo_line_to c (+ xc (* radius (cos angle1))) (+ yc (* radius (sin angle1))))
       (when (< angle2 angle1)
         (arc-in-direction c xc yc radius angle2 angle1 #f))])))

;; ------------------------------------------------------------------------
;; Drawing

(define/pp (cairo_paint c) (do-paint c 1.0))
(define/pp (cairo_paint_with_alpha c a) (do-paint c (fl a)))
(define/pp (cairo_fill c) (do-fill c) (reset-path! c))
(define/pp (cairo_fill_preserve c) (do-fill c))
(define/pp (cairo_stroke c) (do-stroke c) (reset-path! c))
(define/pp (cairo_stroke_preserve c) (do-stroke c))

(define/pp (cairo_mask c p)
  (do-paint c 1.0 #:mask p #:mask-ctm (cr-ctm c)))

(define/pp (cairo_mask_surface c s x y)
  (define p (new-pattern 'surface #:surface (->surface s)))
  (set-pattern-matrix! p (m-translate (fl (- x)) (fl (- y))))
  (do-paint c 1.0 #:mask p #:mask-ctm (cr-ctm c))
  (pattern-release! p))

(define/pp (cairo_show_page c)
  (define s (cr-target c))
  (when (eq? (surface-kind s) 'pdf)
    (pdf-next-page! s)))

;; ------------------------------------------------------------------------
;; Clipping

(define/pp (cairo_clip c)
  (define g (cr-gs c))
  (define p (sk_path_clone (cr-path c)))
  (sk_path_set_filltype p (fill-rule->sk (gstate-fill-rule g)))
  (define box (vector p))
  (register-finalizer box (lambda (b) (sk_path_delete (vector-ref b 0))))
  (set-gstate-clip! g (cons (clip-item box (gstate-fill-rule g)
                                       (not (= (gstate-antialias g) CAIRO_ANTIALIAS_NONE)))
                            (gstate-clip g)))
  (reset-path! c))

(define/pp (cairo_reset_clip c)
  (set-gstate-clip! (cr-gs c) '()))

(define/pp (cairo_clip_extents c)
  (define-values (l t r b)
    (let ([v (call-with-values (lambda () (clip-device-bounds c)) list)])
      (if (= 4 (length v)) (apply values v) (values 0.0 0.0 0.0 0.0))))
  (cond
    [(and (= l r) (= t b) (= l 0.0)) (values 0.0 0.0 0.0 0.0)]
    [else
     (define inv (or (m-invert (cr-ctm c)) identity-m))
     (m-bbox inv l t r b)]))

(define (cairo_rectangle_list_destroy l) (void))
(define (cairo_copy_clip_rectangle_list c) (make-cairo_rectangle_list_t -1 #f 0))
(provide-protected cairo_rectangle_list_destroy cairo_copy_clip_rectangle_list)

(define/pp (cairo_in_fill c x y)
  (define-values (dx dy) (user->dev c x y))
  (define p (cr-path c))
  (sk_path_set_filltype p (fill-rule->sk (gstate-fill-rule (cr-gs c))))
  (sk_path_contains p dx dy))

;; ------------------------------------------------------------------------
;; Extents

(define (user-bounds-of p tight?)
  (define r (make-sk_rect 0.0 0.0 0.0 0.0))
  (if tight? (sk_path_compute_tight_bounds p r) (sk_path_get_bounds p r))
  (values (fl (sk_rect-left r)) (fl (sk_rect-top r)) (fl (sk_rect-right r)) (fl (sk_rect-bottom r))))

(define/pp (cairo_path_extents c)
  (define inv (m-invert (cr-ctm c)))
  (cond
    [(or (not inv) (zero? (sk_path_count_points (cr-path c)))) (values 0.0 0.0 0.0 0.0)]
    [else
     (define p (path-in-space c inv))
     (begin0 (user-bounds-of p #t) (sk_path_delete p))]))

(define/pp (cairo_fill_extents c)
  (define inv (m-invert (cr-ctm c)))
  (cond
    [(or (not inv) (zero? (sk_path_count_points (cr-path c)))) (values 0.0 0.0 0.0 0.0)]
    [else
     (define p (path-in-space c inv))
     (define-values (l t r b) (user-bounds-of p #t))
     (sk_path_delete p)
     (if (or (= l r) (= t b))
         (values 0.0 0.0 0.0 0.0)
         (values l t r b))]))

(define/pp (cairo_stroke_extents c)
  (define out (and (positive? (gstate-line-width (cr-gs c)))
                   (positive? (sk_path_count_points (cr-path c)))
                   (stroke-outline c)))
  (cond
    [(not out) (values 0.0 0.0 0.0 0.0)]
    [else
     (define-values (l t r b) (user-bounds-of out #t))
     (sk_path_delete out)
     (values l t r b)]))

;; ------------------------------------------------------------------------
;; copy_path

(define (cairo_path_destroy* p)
  (free (cairo_path_t-data p))
  (free p))
(define cairo_path_destroy ((deallocator) cairo_path_destroy*))

(define (cairo_copy_path* c)
  (define inv (or (m-invert (cr-ctm c)) identity-m))
  (define it (sk_path_create_rawiter (cr-path c)))
  (define pts (malloc (* 4 (ctype-sizeof _sk_point)) 'atomic-interior))
  (define (pt i) (m-apply inv (fl (ptr-ref pts _float (* 2 i))) (fl (ptr-ref pts _float (add1 (* 2 i))))))
  ;; collect elements: (list 'move x y) ...
  (define elems
    (let loop ([acc '()])
      (define v (sk_path_rawiter_next it pts))
      (cond
        [(= v SK_VERB_DONE)
         ;; a pending move_to (including the one after close_path) is part of Cairo's path
         (reverse (if (memq (cr-last-op c) '(move close))
                      (let-values ([(x y) (m-apply inv (cr-move-x c) (cr-move-y c))])
                        (cons (list 'move x y) acc))
                      acc))]
        [(= v SK_VERB_MOVE)
         (define-values (x y) (pt 0))
         (loop (cons (list 'move x y) acc))]
        [(= v SK_VERB_LINE)
         (define-values (x y) (pt 1))
         (loop (cons (list 'line x y) acc))]
        [(= v SK_VERB_CUBIC)
         (define-values (x1 y1) (pt 1))
         (define-values (x2 y2) (pt 2))
         (define-values (x3 y3) (pt 3))
         (loop (cons (list 'curve x1 y1 x2 y2 x3 y3) acc))]
        [(= v SK_VERB_CLOSE)
         (loop (cons (list 'close) acc))]
        [else (loop acc)])))
  (sk_path_rawiter_destroy it)
  (define n (for/sum ([e (in-list elems)])
              (case (car e) [(move line) 2] [(curve) 4] [(close) 1])))
  (define sz (ctype-sizeof _cairo_path_data_t))
  (define data (malloc (* (max n 1) sz) 'raw))
  (let loop ([elems elems] [i 0])
    (unless (null? elems)
      (define e (car elems))
      (define (hdr! type len)
        (ptr-set! data _int (quotient (* i sz) 4) type)
        (ptr-set! data _int (add1 (quotient (* i sz) 4)) len))
      (define (pt! j x y)
        (ptr-set! data _double (* 2 (+ i j)) x)
        (ptr-set! data _double (add1 (* 2 (+ i j))) y))
      (case (car e)
        [(move) (hdr! CAIRO_PATH_MOVE_TO 2) (pt! 1 (cadr e) (caddr e)) (loop (cdr elems) (+ i 2))]
        [(line) (hdr! CAIRO_PATH_LINE_TO 2) (pt! 1 (cadr e) (caddr e)) (loop (cdr elems) (+ i 2))]
        [(curve) (hdr! CAIRO_PATH_CURVE_TO 4)
                 (pt! 1 (list-ref e 1) (list-ref e 2))
                 (pt! 2 (list-ref e 3) (list-ref e 4))
                 (pt! 3 (list-ref e 5) (list-ref e 6))
                 (loop (cdr elems) (+ i 4))]
        [(close) (hdr! CAIRO_PATH_CLOSE_PATH 1) (loop (cdr elems) (+ i 1))])))
  (define path (malloc _cairo_path_t 'raw))
  (cpointer-push-tag! path 'cairo_path_t)
  (set-cairo_path_t-status! path 0)
  (set-cairo_path_t-data! path data)
  (set-cairo_path_t-num_data! path n)
  path)

(define cairo_copy_path ((allocator cairo_path_destroy) cairo_copy_path*))
(provide-protected cairo_path_destroy cairo_copy_path)

(provide cairo-path->list)
(define (cairo-path->list path)
  (define len (cairo_path_t-num_data path))
  (define data (cairo_path_t-data path))
  (let loop ([i 0])
    (if (= i len)
        null
        (let ([h (union-ref (ptr-ref data _cairo_path_data_t i) 0)])
          (cons (let ([t (cairo_path_data_t_header-type h)])
                  (cond
                   [(or (= t CAIRO_PATH_MOVE_TO)
                        (= t CAIRO_PATH_LINE_TO))
                    (define a (union-ref (ptr-ref data _cairo_path_data_t (add1 i)) 1))
                    (list (if (= t CAIRO_PATH_MOVE_TO) 'move 'line)
                          (cairo_path_data_t_point-x a)
                          (cairo_path_data_t_point-y a))]
                   [(= t CAIRO_PATH_CURVE_TO)
                    (define a (union-ref (ptr-ref data _cairo_path_data_t (+ 1 i)) 1))
                    (define b (union-ref (ptr-ref data _cairo_path_data_t (+ 2 i)) 1))
                    (define c (union-ref (ptr-ref data _cairo_path_data_t (+ 3 i)) 1))
                    (list 'curve
                          (cairo_path_data_t_point-x a) (cairo_path_data_t_point-y a)
                          (cairo_path_data_t_point-x b) (cairo_path_data_t_point-y b)
                          (cairo_path_data_t_point-x c) (cairo_path_data_t_point-y c))]
                   [(= t CAIRO_PATH_CLOSE_PATH)
                    '(close)]))
                (loop (+ i (cairo_path_data_t_header-length h))))))))

;; ------------------------------------------------------------------------
;; Surfaces: public API

(define (cairo_surface_destroy* s-in)
  (define s (->surface s-in))
  (when s (surface-release! s)))
(define cairo_surface_destroy ((deallocator) cairo_surface_destroy*))
(provide-protected cairo_surface_destroy)

(define cairo_image_surface_create
  ((allocator cairo_surface_destroy)
   (lambda (format w h) (make-image-surface format w h))))
(provide-protected cairo_image_surface_create)

(define/pp (cairo_surface_create_similar s-in content w h)
  (make-image-surface (cond
                        [(= content CAIRO_CONTENT_COLOR) CAIRO_FORMAT_RGB24]
                        [(= content CAIRO_CONTENT_ALPHA) CAIRO_FORMAT_A8]
                        [else CAIRO_FORMAT_ARGB32])
                      w h))

(define/pp (cairo_surface_status s-in)
  (define s (->surface s-in))
  (if s (surface-prop s 'status CAIRO_STATUS_SUCCESS) CAIRO_STATUS_SUCCESS))
(define/pp (cairo_surface_get_type s-in)
  (define s (->surface s-in))
  (case (surface-kind s)
    [(recording) CAIRO_SURFACE_TYPE_RECORDING]
    [(pdf) CAIRO_SURFACE_TYPE_PDF]
    [else (if (surface-quartz? s) CAIRO_SURFACE_TYPE_QUARTZ CAIRO_SURFACE_TYPE_IMAGE)]))

(define/pp (cairo_surface_finish s-in)
  (define s (->surface s-in))
  (when (eq? (surface-kind s) 'pdf)
    (pdf-finish! s)))
(define/pp (cairo_surface_flush s) (void))
(define/pp (cairo_surface_mark_dirty s) (void))

(define/pp (cairo_image_surface_get_data s-in)
  (define s (->surface s-in))
  (define n (* (surface-stride s) (surface-height s)))
  (define bstr (make-bytes n))
  (define px (if (gpu-surface? s) (gpu-readback! s) (surface-pixels s)))
  (when px (memcpy bstr px n))
  bstr)
(define/pp (cairo_image_surface_get_data* s-in) (surface-pixels (->surface s-in)))
(define/pp (cairo_image_surface_get_width s-in) (surface-width (->surface s-in)))
(define/pp (cairo_image_surface_get_height s-in) (surface-height (->surface s-in)))
(define/pp (cairo_image_surface_get_stride s-in) (surface-stride (->surface s-in)))
(define/pp (cairo_image_surface_get_format s-in) (surface-format (->surface s-in)))

(define cairo_recording_surface_create
  ((allocator cairo_surface_destroy)
   (lambda (content rect)
     (make-recording-surface (and rect (vector (cairo_rectangle_t-x rect) (cairo_rectangle_t-y rect)
                                               (cairo_rectangle_t-width rect) (cairo_rectangle_t-height rect)))))))
(provide-protected cairo_recording_surface_create)

(define/pp (cairo_recording_surface_ink_extents s-in)
  (define s (->surface s-in))
  (define ink (surface-ink s))
  (if ink
      (values (vector-ref ink 0) (vector-ref ink 1)
              (- (vector-ref ink 2) (vector-ref ink 0))
              (- (vector-ref ink 3) (vector-ref ink 1)))
      (values 0.0 0.0 0.0 0.0)))

(define/pp (cairo_surface_set_user_data s-in key data destroy)
  (define s (->surface s-in))
  (surface-prop-set! s (cast key _pointer _intptr) (cons data destroy))
  CAIRO_STATUS_SUCCESS)

;; ------------------------------------------------------------------------
;; Groups (offscreen surfaces of the target's size)

(define/pp (cairo_push_group c)
  (define base (cr-target c))
  (define s (case (surface-kind base)
              [(image gpu) (make-image-surface CAIRO_FORMAT_ARGB32 (surface-width base) (surface-height base))]
              [else (make-recording-surface (surface-extents base))]))
  (cairo_save c)
  (set-cr-groups! c (cons (cons base (length (cr-saves c))) (cr-groups c)))
  (set-cr-target! c s)
  (set-surface-applied-clip! s (gensym)))

(define (pop-group! c)
  (define gp (car (cr-groups c)))
  (define s (cr-target c))
  (set-cr-groups! c (cdr (cr-groups c)))
  (set-cr-target! c (car gp))
  (let loop ()
    (when (> (length (cr-saves c)) (sub1 (cdr gp)))
      (cairo_restore c)
      (loop)))
  (define p (new-pattern 'surface #:surface s))
  ;; as in Cairo, the group pattern's matrix is the CTM, so that pattern space is device space
  (set-pattern-matrix! p (cr-ctm c))
  (surface-release! s)
  p)

(define/pp (cairo_pop_group c)
  (if (null? (cr-groups c)) #f (pop-group! c)))

(define/pp (cairo_pop_group_to_source c)
  (unless (null? (cr-groups c))
    (define p (pop-group! c))
    (set-source! c p)
    (pattern-release! p)))

;; ------------------------------------------------------------------------
;; Patterns: public API

(define (cairo_pattern_destroy* p) (pattern-release! p))
(define cairo_pattern_destroy ((deallocator) cairo_pattern_destroy*))
(define cairo_pattern_create_for_surface
  ((allocator cairo_pattern_destroy)
   (lambda (s) (new-pattern 'surface #:surface (->surface s)))))
(define cairo_pattern_reference
  ((retainer cairo_pattern_destroy car)
   (lambda (p) (pattern-reference! p))))
(define cairo_pattern_create_linear
  ((allocator cairo_pattern_destroy)
   (lambda (x0 y0 x1 y1)
     (new-pattern 'linear #:geometry (vector x0 y0 x1 y1) #:extend CAIRO_EXTEND_PAD))))
(define cairo_pattern_create_radial
  ((allocator cairo_pattern_destroy)
   (lambda (cx0 cy0 r0 cx1 cy1 r1)
     (new-pattern 'radial #:geometry (vector cx0 cy0 r0 cx1 cy1 r1) #:extend CAIRO_EXTEND_PAD))))
(provide-protected cairo_pattern_destroy cairo_pattern_create_for_surface cairo_pattern_reference
                   cairo_pattern_create_linear cairo_pattern_create_radial)

(define/pp (cairo_pattern_set_matrix p mp) (set-pattern-matrix! p (cm->m mp)))
(define/pp (cairo_pattern_get_matrix p mp) (m->cm! (pattern-matrix p) mp))
(define/pp (cairo_pattern_set_extend p e) (set-pattern-extend! p e))
(define/pp (cairo_pattern_get_extend p) (pattern-extend p))
(define/pp (cairo_pattern_set_filter p f) (set-pattern-filter! p f))
(define/pp (cairo_pattern_get_filter p) (pattern-filter p))
(define/pp (cairo_pattern_status p) CAIRO_STATUS_SUCCESS)
(define/pp (cairo_pattern_get_type p)
  (case (pattern-kind p)
    [(solid) CAIRO_PATTERN_TYPE_SOLID]
    [(surface) CAIRO_PATTERN_TYPE_SURFACE]
    [(linear) CAIRO_PATTERN_TYPE_LINEAR]
    [else CAIRO_PATTERN_TYPE_RADIAL]))
(define/pp (cairo_pattern_get_surface p) (pattern-surface p))
(define/pp (cairo_pattern_add_color_stop_rgb p offset r g b)
  (cairo_pattern_add_color_stop_rgba p offset r g b 1.0))
(define/pp (cairo_pattern_add_color_stop_rgba p offset r g b a)
  (set-pattern-stops! p (cons (vector (fl offset) (fl r) (fl g) (fl b) (fl a)) (pattern-stops p))))

;; ------------------------------------------------------------------------
;; Font options and glyphs

(define cairo_font_options_destroy ((deallocator) (lambda (o) (void))))
(define cairo_font_options_create ((allocator cairo_font_options_destroy) new-font-options))
(provide-protected cairo_font_options_destroy cairo_font_options_create)
(define/pp (cairo_font_options_copy dest src)
  (set-font-options-antialias! dest (font-options-antialias src))
  (set-font-options-hint-metrics! dest (font-options-hint-metrics src))
  (set-font-options-hint-style! dest (font-options-hint-style src)))
(define/pp (cairo_get_font_options c o)
  (define fo (gstate-font-options (cr-gs c)))
  (when fo (cairo_font_options_copy o fo)))
(define/pp (cairo_set_font_options c o)
  (define fo (new-font-options))
  (cairo_font_options_copy fo o)
  (set-gstate-font-options! (cr-gs c) fo))
(define/pp (cairo_font_options_set_antialias o v) (set-font-options-antialias! o v))
(define/pp (cairo_font_options_set_hint_metrics o v) (set-font-options-hint-metrics! o v))
(define/pp (cairo_font_options_set_hint_style o v) (set-font-options-hint-style! o v))

;; Cairo's own "toy" text API is not used by racket/draw; glyphs are drawn by the
;; Pango shim instead.
(define/pp (cairo_show_glyphs c glyphs n) (void))

;; ------------------------------------------------------------------------
;; PNG streams via Skia codecs

(define (encode-surface-png s)
  ;; returns bytes or #f
  (define info (format->imageinfo (surface-format s) (surface-width s) (surface-height s)))
  (define pm (sk_pixmap_new_with_params info (surface-pixels s) (surface-stride s)))
  (define ws (sk_dynamicmemorywstream_new))
  (define ok? (sk_pngencoder_encode ws pm (make-sk_pngencoder_options #xF8 6 #f #f #f)))
  (define n (sk_wstream_bytes_written ws))
  (define bstr (make-bytes n))
  (when ok? (sk_dynamicmemorywstream_copy_to ws bstr))
  (sk_dynamicmemorywstream_destroy ws)
  (sk_pixmap_destructor pm)
  (and ok? bstr))

(define/pp (cairo_surface_write_to_png_stream s-in proc)
  (define s (->surface s-in))
  (define bstr (and (eq? (surface-kind s) 'image) (encode-surface-png s)))
  (cond
    [bstr
     (define n (bytes-length bstr))
     (define buf (malloc (max 1 n) 'raw))
     (memcpy buf bstr n)
     (define r (proc #f buf n))
     (free buf)
     r]
    [else 1]))

;; decode PNG/JPEG bytes into a new ARGB32 image surface, or #f
(define (decode-image-bytes bstr)
  (define data (sk_data_new_with_copy bstr (bytes-length bstr)))
  (define codec (sk_codec_new_from_data data))
  (cond
    [(not codec) (sk_data_unref data) #f]
    [else
     (define info (make-sk_imageinfo #f 0 0 0 0))
     (sk_codec_get_info codec info)
     (define w (sk_imageinfo-width info))
     (define h (sk_imageinfo-height info))
     (define s (make-image-surface CAIRO_FORMAT_ARGB32 w h))
     (define r (sk_codec_get_pixels codec (format->imageinfo CAIRO_FORMAT_ARGB32 w h)
                                    (surface-pixels s) (surface-stride s) #f))
     (sk_codec_destroy codec)
     (sk_data_unref data)
     (if (memv r '(0 1)) s (begin (surface-release! s) #f))]))

(define/pp (cairo_image_surface_create_from_png_stream proc)
  ;; read the PNG chunk by chunk: signature, then (len type data crc)* up to IEND
  (define buf (malloc 65536 'raw))
  (define (read-n n)
    (let loop ([n n] [acc '()])
      (cond
        [(zero? n) (apply bytes-append (reverse acc))]
        [else
         (define k (min n 65536))
         (define st (proc #f buf k))
         (cond
           [(not (= st CAIRO_STATUS_SUCCESS)) #f]
           [else
            (define b (make-bytes k))
            (memcpy b buf k)
            (loop (- n k) (cons b acc))])])))
  (define all
    (let ([sig (read-n 8)])
      (and sig
           (let loop ([acc (list sig)])
             (define hdr (read-n 8))
             (cond
               [(not hdr) #f]
               [else
                (define len (integer-bytes->integer hdr #f #t 0 4))
                (define rest (read-n (+ len 4)))
                (cond
                  [(not rest) #f]
                  [(equal? (subbytes hdr 4 8) #"IEND") (apply bytes-append (reverse (list* rest hdr acc)))]
                  [else (loop (list* rest hdr acc))])])))))
  (free buf)
  (and all (decode-image-bytes all)))

;; ------------------------------------------------------------------------
;; PDF via sk_document; PS and SVG are not available

(define (pdf-surface-create proc w h)
  (define ws (sk_dynamicmemorywstream_new))
  (define doc (sk_document_create_pdf_from_stream ws))
  (define s (register-surface!
             (surface (make-handle 'cairo_surface_t) 'pdf CAIRO_FORMAT_ARGB32 w h 0 #f #f #f 0
                      '() 1 doc #f #f #f #f #f)))
  (surface-prop-set! s 'stream ws)
  (surface-prop-set! s 'proc proc)
  ;; pages begin lazily, on the first drawing or show_page
  s)

(define (pdf-begin-page! s)
  (define canvas (sk_document_begin_page (surface-recorder s) (fl (surface-width s)) (fl (surface-height s)) #f))
  (set-surface-canvas! s canvas)
  (set-surface-base-count! s (sk_canvas_get_save_count canvas))
  (set-surface-applied-clip! s '()))

(define (pdf-next-page! s)
  (when (surface-recorder s)
    (unless (surface-canvas s) (pdf-begin-page! s))
    (sk_document_end_page (surface-recorder s))
    (set-surface-canvas! s #f)))

(define (pdf-finish! s)
  (define doc (surface-recorder s))
  (when doc
    (when (surface-canvas s) (sk_document_end_page doc))
    (sk_document_close doc)
    (sk_document_unref doc)
    (set-surface-recorder! s #f)
    (set-surface-canvas! s #f)
    (define ws (surface-prop s 'stream))
    (define n (sk_wstream_bytes_written ws))
    (define buf (malloc (max n 1) 'raw))
    (sk_dynamicmemorywstream_copy_to ws buf)
    (sk_dynamicmemorywstream_destroy ws)
    ((surface-prop s 'proc) buf n)
    (free buf)))

(define (stream-surface-allocator make)
  ((allocator cairo_surface_destroy) make))

(define cairo_pdf_surface_create_for_stream
  (stream-surface-allocator (lambda (proc w h) (pdf-surface-create proc w h))))
(define (not-available who)
  (lambda args
    (raise (exn:fail:unsupported
            (format "~a: not available in the Skia backend of racket/draw" who)
            (current-continuation-marks)))))
(define cairo_ps_surface_create_for_stream (not-available 'cairo_ps_surface_create_for_stream))
(define cairo_svg_surface_create_for_stream (not-available 'cairo_svg_surface_create_for_stream))
(define cairo_ps_surface_create (not-available 'cairo_ps_surface_create))
(define (cairo_ps_surface_set_eps s b) (void))
(define (cairo_ps_surface_dsc_begin_setup s) (void))
(define (cairo_ps_surface_dsc_comment s str) (void))
(provide-protected cairo_pdf_surface_create_for_stream cairo_ps_surface_create_for_stream
                   cairo_svg_surface_create_for_stream cairo_ps_surface_create
                   cairo_ps_surface_set_eps cairo_ps_surface_dsc_begin_setup cairo_ps_surface_dsc_comment)

;; ------------------------------------------------------------------------
;; Platform surfaces
;;
;; "Quartz" surfaces are image surfaces that can also hand out a CoreGraphics bitmap
;; context over their pixels (used by racket/draw's emoji rendering on Mac OS and iOS).
;; Win32 and Xlib surfaces are not available.

(define cairo_quartz_surface_create
  ((allocator cairo_surface_destroy)
   (lambda (format w h) (make-image-surface format w h #:quartz? #t))))
(define cairo_quartz_surface_create_for_cg_context
  (not-available 'cairo_quartz_surface_create_for_cg_context))

(define cg-lib
  (and (eq? 'macosx (system-type))
       (ffi-lib "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics" #:fail (lambda () #f))))
(define-syntax-rule (defcg name type)
  (define name (and cg-lib (get-ffi-obj 'name cg-lib type (lambda () #f)))))
(define _CGContextRef (_cpointer 'CGContextRef))
(define _CGFloat (if (eqv? 64 (system-type 'word)) _double _float))
(define-cstruct _CGRect ([x _CGFloat] [y _CGFloat] [w _CGFloat] [h _CGFloat]))
(defcg CGColorSpaceCreateDeviceRGB (_fun -> _pointer))
(defcg CGColorSpaceRelease (_fun _pointer -> _void))
(defcg CGBitmapContextCreate (_fun _pointer _size _size _size _size _pointer _uint32 -> (_or-null _CGContextRef)))
(defcg CGContextRelease (_fun _CGContextRef -> _void))
(defcg CGContextTranslateCTM (_fun _CGContextRef _CGFloat _CGFloat -> _void))
(defcg CGContextScaleCTM (_fun _CGContextRef _CGFloat _CGFloat -> _void))
(defcg CGContextSaveGState (_fun _CGContextRef -> _void))
(defcg CGContextRestoreGState (_fun _CGContextRef -> _void))
(defcg CGContextClipToRect (_fun _CGContextRef _CGRect -> _void))

(define (surface-cg-context s)
  (or (surface-cg s)
      (and (surface-quartz? s)
           CGBitmapContextCreate
           (surface-pixels s)
           (= (surface-format s) CAIRO_FORMAT_ARGB32)
           (let* ([cs (CGColorSpaceCreateDeviceRGB)]
                  ;; kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little = BGRA premultiplied
                  [cg (CGBitmapContextCreate (surface-pixels s) (surface-width s) (surface-height s)
                                             8 (surface-stride s) cs (bitwise-ior 2 (arithmetic-shift 2 12)))])
             (CGColorSpaceRelease cs)
             (when cg
               ;; Cairo's device space: origin at the top left, y down
               (CGContextTranslateCTM cg 0.0 (fl (surface-height s)))
               (CGContextScaleCTM cg 1.0 -1.0)
               (set-surface-cg! s cg))
             cg))))

(define (release-cg! s)
  (when (surface-cg s)
    (CGContextRelease (surface-cg s))
    (set-surface-cg! s #f)))

(define/pp (cairo_quartz_surface_get_cg_context s-in)
  (define s (->surface s-in))
  (and s (surface-cg-context s)))

(define/pp (cairo_quartz_get_cg_context_with_clip c)
  (define s (cr-target c))
  (define cg (surface-cg-context s))
  (when cg
    (CGContextSaveGState cg)
    (define-values (l t r b)
      (let ([v (call-with-values (lambda () (clip-device-bounds c)) list)])
        (if (= 4 (length v)) (apply values v) (values 0.0 0.0 0.0 0.0))))
    (unless (null? (gstate-clip (cr-gs c)))
      (CGContextClipToRect cg (make-CGRect l t (- r l) (- b t)))))
  cg)

(define/pp (cairo_quartz_finish_cg_context_with_clip c)
  (define cg (surface-cg (cr-target c)))
  (when cg (CGContextRestoreGState cg)))

(define cairo_win32_surface_create (not-available 'cairo_win32_surface_create))
(define cairo_win32_printing_surface_create (not-available 'cairo_win32_printing_surface_create))
(define cairo_win32_surface_create_with_dib (not-available 'cairo_win32_surface_create_with_dib))
(define cairo_win32_surface_create_with_ddb (not-available 'cairo_win32_surface_create_with_ddb))
(define cairo_win32_surface_get_dc (not-available 'cairo_win32_surface_get_dc))
(define cairo_xlib_surface_create (not-available 'cairo_xlib_surface_create))
(provide-protected cairo_quartz_surface_create cairo_quartz_surface_create_for_cg_context
                   cairo_win32_surface_create cairo_win32_printing_surface_create
                   cairo_win32_surface_create_with_dib cairo_win32_surface_create_with_ddb
                   cairo_win32_surface_get_dc cairo_xlib_surface_create)

;; ------------------------------------------------------------------------
;; Internal interface for "pango-skia.rkt" (not part of the Cairo API)

(module+ internal
  (provide cr? cr-ctm cr-has-cp? cr-cp-x cr-cp-y
           cr-gs gstate-font-options gstate-antialias
           font-options? font-options-antialias font-options-hint-metrics font-options-hint-style
           new-font-options
           m-invert m-apply m-mul m-bbox identity-m
           call-with-user-canvas call-with-user-canvas/offset
           cr-text-builder cr-scratch-runbuffer set-paint-color!
           append-user-sk-path!
           recording-target? note-ink!
           make-image-surface surface-release! decode-image-bytes
           surface-pixels surface-stride surface-width surface-height ->surface))

;; ------------------------------------------------------------------------
;; GPU surfaces, for the platform (racket/gui's skia windows); see "skia-gpu.rkt"

(module+ gpu
  (provide make-gpu-surface gpu-surface? gpu-readback! readback-stats call-with-gpu-clip
           surface-sk surface-width surface-height ->surface surface-release!
           gpu-touch!))
