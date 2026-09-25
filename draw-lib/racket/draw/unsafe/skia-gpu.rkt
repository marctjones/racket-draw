#lang racket/base
;; GPU (Skia Ganesh) surfaces for a platform that shows racket/draw drawing on screen,
;; such as racket/gui's skia windows. Only meaningful with the Skia backend
;; (`(draw-backend)` is 'skia); a platform reaches this module with `dynamic-require`
;; after checking that, so the native backend never loads it.
;;
;; The platform owns the GPU device and hands a GrDirectContext to `make-gpu-bitmap`.
;; A `gpu-bitmap%` draws like any bitmap (make-dc, draw-bitmap of it, ...); reading its
;; pixels (get-argb-pixels, save-file, drawing it into a CPU bitmap) reads them back from
;; the GPU, explicitly and counted (`gpu-readback-stats`). All use of one context must
;; be from one OS thread at a time; Racket CS runs a place's threads on one OS thread.
(require ffi/unsafe
         racket/class
         "skia.rkt"
         (submod "cairo-skia.rkt" gpu)
         "../private/bitmap.rkt"
         "../private/local.rkt")

(provide gpu-supported?
         make-metal-context
         make-gpu-bitmap
         gpu-bitmap?
         gpu-bitmap-sk-surface
         call-with-gpu-bitmap-clip
         gpu-flush!
         gpu-context-abandoned?
         gpu-purge!
         gpu-cache-usage
         gpu-readback-stats
         ;; drawing onto a platform render target (e.g. a CAMetalLayer drawable)
         wrap-metal-texture
         render-target-canvas
         read-surface-argb
         release-render-target
         draw-gpu-bitmap!
         copy-gpu-bitmap-rects!
         draw-raster-pixels!
         clear-canvas!
         fill-canvas-rect!)

;; Is GPU drawing possible at all with this libSkiaSharp?
(define (gpu-supported?)
  (and gr_direct_context_make_metal sk_surface_new_render_target
       sk_surface_new_backend_render_target gr_backendrendertarget_new_metal
       sk_surface_draw sk_surface_read_pixels gr_direct_context_flush_and_submit
       #t))

;; device, queue: an id<MTLDevice> and id<MTLCommandQueue> as cpointers; -> GrDirectContext or #f
(define (make-metal-context device queue)
  (and (gpu-supported?) device queue
       (gr_direct_context_make_metal device queue)))

(define (*i s v) (inexact->exact (ceiling (* s v))))

(define gpu-bitmap%
  (class bitmap%
    (init w h backing-scale context)
    (define s (make-gpu-surface context (max 1 (*i backing-scale w)) (max 1 (*i backing-scale h))))
    (super-make-object (make-alternate-bitmap-kind w h backing-scale))
    (define/override (ok?) (and s #t))
    (define/override (is-color?) #t)
    (define/override (has-alpha-channel?) #f)
    (define/override (get-cairo-surface) s)
    (define/override (get-cairo-alpha-surface) s)
    (define/override (get-handle) s)
    (define/public (get-sk-surface) (and s (surface-sk s)))
    (define/override (release-bitmap-storage)
      (when s
        (define s2 s)
        (set! s #f)
        (surface-release! s2)))))

;; w, h in points; -> gpu-bitmap% or #f (the GPU refused the size)
(define (make-gpu-bitmap context w h #:backing-scale [scale 1.0])
  (define bm (new gpu-bitmap% [w (max 1 w)] [h (max 1 h)] [backing-scale scale] [context context]))
  (and (send bm ok?) bm))

(define (gpu-bitmap? v) (is-a? v gpu-bitmap%))
(define (gpu-bitmap-sk-surface bm) (send bm get-sk-surface))

;; Runs `thunk` with drawing into `bm` limited to the device-pixel rectangle l t r b
;; (see call-with-gpu-clip in cairo-skia.rkt): for repainting part of a retained frame.
(define (call-with-gpu-bitmap-clip bm l t r b thunk)
  (define s (send bm get-cairo-surface))
  (if s
      (call-with-gpu-clip s l t r b thunk)
      (thunk)))

;; Sends the GPU work recorded so far; with sync? waits until the GPU has finished it.
(define (gpu-flush! context [sync? #f])
  (gr_direct_context_flush_and_submit context sync?))

(define (gpu-context-abandoned? context)
  (and gr_direct_context_is_abandoned (gr_direct_context_is_abandoned context)))

(define (gpu-purge! context)
  (when gr_direct_context_free_gpu_resources
    (gr_direct_context_free_gpu_resources context)))

;; -> (values resources bytes) held in the context's resource cache
(define (gpu-cache-usage context)
  (define n (malloc 1 _int 'atomic-interior))
  (define b (malloc 1 _size 'atomic-interior))
  (gr_direct_context_get_resource_cache_usage context n b)
  (values (ptr-ref n _int) (ptr-ref b _size)))

;; -> (values count total-ms bytes) of GPU->CPU readbacks so far
(define (gpu-readback-stats)
  (values (vector-ref readback-stats 0) (vector-ref readback-stats 1) (vector-ref readback-stats 2)))

;; An sk_surface over a Metal texture (e.g. a CAMetalDrawable's), BGRA8888; release it with
;; `release-render-target` once drawn (before presenting the drawable). #f on failure.
(define (wrap-metal-texture context texture pw ph)
  (define rt (gr_backendrendertarget_new_metal pw ph texture))
  (and rt
       (begin0
         (sk_surface_new_backend_render_target context rt GR_SURFACE_ORIGIN_TOP_LEFT
                                               SK_COLORTYPE_BGRA8888 #f #f)
         (gr_backendrendertarget_delete rt))))

(define (render-target-canvas sk) (sk_surface_get_canvas sk))

;; (list a r g b), premultiplied, of pixel x, y of an sk_surface (e.g. a render target over
;; a drawable, for tests), or #f if it cannot be read
(define (read-surface-argb sk x y)
  (define b (make-bytes 4))
  (and (sk_surface_read_pixels sk (make-sk_imageinfo #f 1 1 SK_COLORTYPE_BGRA8888 SK_ALPHATYPE_PREMUL)
                               b 4 x y)
       (list (bytes-ref b 3) (bytes-ref b 2) (bytes-ref b 1) (bytes-ref b 0))))
(define (release-render-target sk) (sk_surface_unref sk))

;; Draws a gpu-bitmap's pixels (device pixels, unscaled) at device position x, y, with
;; opacity alpha.
(define (draw-gpu-bitmap! canvas bm x y [alpha 1.0])
  (define sk (send bm get-sk-surface))
  (when sk
    (cond
      [(>= alpha 1.0) (sk_surface_draw sk canvas (exact->inexact x) (exact->inexact y) #f)]
      [(<= alpha 0.0) (void)]
      [else
       (define p (sk_paint_new))
       (sk_paint_set_color p (arithmetic-shift (inexact->exact (round (* 255 alpha))) 24))
       (sk_surface_draw sk canvas (exact->inexact x) (exact->inexact y) p)
       (sk_paint_delete p)])))

;; Copies rectangles of a gpu-bitmap's pixels to the same place in `canvas` (device pixels,
;; SRC, nearest: exact copies). rects: list of #(l t r b) integers.
(define (copy-gpu-bitmap-rects! canvas bm rects)
  (define sk (send bm get-sk-surface))
  (when sk
    (define img (sk_surface_new_image_snapshot sk))
    (define p (sk_paint_new))
    (sk_paint_set_blendmode p SK_BLEND_SRC)
    (define nearest (make-sk_sampling_options 0 #f 0.0 0.0 SK_FILTER_NEAREST 0))
    (for ([r (in-list rects)])
      (define rect (make-sk_rect (exact->inexact (vector-ref r 0)) (exact->inexact (vector-ref r 1))
                                 (exact->inexact (vector-ref r 2)) (exact->inexact (vector-ref r 3))))
      (sk_canvas_draw_image_rect canvas img rect rect nearest p))
    (sk_paint_delete p)
    (sk_image_unref img)))

;; Draws premultiplied BGRA pixels in CPU memory (copied) at device position x, y.
(define (draw-raster-pixels! canvas data pw ph stride x y)
  (define img (sk_image_new_raster_copy (make-sk_imageinfo #f pw ph SK_COLORTYPE_BGRA8888 SK_ALPHATYPE_PREMUL)
                                        data stride))
  (when img
    (sk_canvas_draw_image canvas img (exact->inexact x) (exact->inexact y)
                          (make-sk_sampling_options 0 #f 0.0 0.0 SK_FILTER_NEAREST 0) #f)
    (sk_image_unref img)))

(define (clear-canvas! canvas argb) (sk_canvas_clear canvas argb))

(define (fill-canvas-rect! canvas l t r b argb)
  (define p (sk_paint_new))
  (sk_paint_set_color p argb)
  (sk_canvas_draw_rect canvas (make-sk_rect (exact->inexact l) (exact->inexact t)
                                            (exact->inexact r) (exact->inexact b))
                       p)
  (sk_paint_delete p))
