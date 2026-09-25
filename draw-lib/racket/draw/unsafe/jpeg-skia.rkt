#lang racket/base
;; The JPEG interface of "jpeg-native.rkt" (libjpeg), implemented with Skia's codecs
;; (libjpeg is not available on iOS). Same exports, emulating the libjpeg call sequence
;; that bitmap.rkt uses: the whole image is decoded (or encoded) at once, and scanlines
;; are copied to (or from) a sample buffer.
(require ffi/unsafe
         "skia.rkt"
         "../private/utils.rkt")

(define-enum
  0
  JCS_UNKNOWN
  JCS_GRAYSCALE
  JCS_RGB
  JCS_YCbCr
  JCS_CMYK
  JCS_YCCK)

(define JPOOL_IMAGE 1)

(struct decompress (in [w #:mutable] [h #:mutable] [pixels #:mutable] [row #:mutable] [buf #:mutable]))
(struct compress (out [w #:mutable] [h #:mutable] [components #:mutable] [color-space #:mutable]
                      [quality #:mutable] [rows #:mutable] [buf #:mutable]))

(define (read-bytes-all in)
  (define o (open-output-bytes))
  (let loop ()
    (define b (read-bytes 65536 in))
    (unless (eof-object? b)
      (write-bytes b o)
      (loop)))
  (get-output-bytes o))

(define (create-decompress in) (decompress in 0 0 #f 0 #f))
(define (destroy-decompress d) (void))

(define (jpeg_read_header d require-image?)
  (define bstr (read-bytes-all (decompress-in d)))
  (define data (sk_data_new_with_copy bstr (bytes-length bstr)))
  (define codec (sk_codec_new_from_data data))
  (unless codec
    (sk_data_unref data)
    (error 'jpeg "cannot decode JPEG data"))
  (define info (make-sk_imageinfo #f 0 0 0 0))
  (sk_codec_get_info codec info)
  (define w (sk_imageinfo-width info))
  (define h (sk_imageinfo-height info))
  (define stride (* 4 w))
  (define pixels (malloc (max 1 (* stride h)) 'atomic-interior))
  (define r (sk_codec_get_pixels codec (make-sk_imageinfo #f w h SK_COLORTYPE_RGBA8888 SK_ALPHATYPE_UNPREMUL)
                                 pixels stride #f))
  (sk_codec_destroy codec)
  (sk_data_unref data)
  (unless (memv r '(0 1)) (error 'jpeg "error decoding JPEG data (~a)" r))
  (set-decompress-w! d w)
  (set-decompress-h! d h)
  (set-decompress-pixels! d pixels))

(define (jpeg_start_decompress d) (void))
(define (jpeg_finish_decompress d) 1)

(define (jpeg_decompress_struct-output_width d) (decompress-w d))
(define (jpeg_decompress_struct-output_height d) (decompress-h d))
(define (jpeg_decompress_struct-output_components d) 3)
(define (jpeg_decompress_struct-mem d) #f)

;; returns a "sample array" handle and the row buffer (a pointer)
(define (create-jpeg-sample-array m len)
  (define buf (malloc (max 1 len) 'atomic-interior))
  (if (decompress? m)
      (set-decompress-buf! m buf)
      (set-compress-buf! m buf))
  (values m buf))

(define (jpeg_read_scanlines d samps n)
  (define w (decompress-w d))
  (define j (decompress-row d))
  (when (< j (decompress-h d))
    (define buf (decompress-buf d))
    (define src (decompress-pixels d))
    (define base (* j 4 w))
    (for ([i (in-range w)])
      (ptr-set! buf _uint8 (* 3 i) (ptr-ref src _uint8 (+ base (* 4 i))))
      (ptr-set! buf _uint8 (+ 1 (* 3 i)) (ptr-ref src _uint8 (+ base (* 4 i) 1)))
      (ptr-set! buf _uint8 (+ 2 (* 3 i)) (ptr-ref src _uint8 (+ base (* 4 i) 2))))
    (set-decompress-row! d (add1 j))))

(define (create-compress out) (compress out 0 0 3 JCS_RGB 75 '() #f))
(define (destroy-compress c) (void))
(define (set-jpeg_compress_struct-image_width! c v) (set-compress-w! c v))
(define (set-jpeg_compress_struct-image_height! c v) (set-compress-h! c v))
(define (set-jpeg_compress_struct-input_components! c v) (set-compress-components! c v))
(define (set-jpeg_compress_struct-in_color_space! c v) (set-compress-color-space! c v))
(define (jpeg_set_defaults c) 0)
(define (jpeg_set_quality c q force-baseline?) (set-compress-quality! c q) 0)
(define (jpeg_start_compress c write-all?) (void))

(define (jpeg_write_scanlines c samps n)
  (define len (* (compress-components c) (compress-w c)))
  (define row (make-bytes len))
  (memcpy row (compress-buf c) len)
  (set-compress-rows! c (cons row (compress-rows c))))

(define (jpeg_finish_compress c)
  (define w (compress-w c))
  (define h (compress-h c))
  (define k (compress-components c))
  (define stride (* 4 w))
  (define pixels (malloc (max 1 (* stride h)) 'atomic-interior))
  (for ([row (in-list (reverse (compress-rows c)))] [j (in-naturals)])
    (define base (* j stride))
    (for ([i (in-range w)])
      (define (s o) (bytes-ref row (+ (* k i) (if (= k 1) 0 o))))
      (ptr-set! pixels _uint8 (+ base (* 4 i)) (s 0))
      (ptr-set! pixels _uint8 (+ base (* 4 i) 1) (s 1))
      (ptr-set! pixels _uint8 (+ base (* 4 i) 2) (s 2))
      (ptr-set! pixels _uint8 (+ base (* 4 i) 3) 255)))
  (define info (make-sk_imageinfo #f w h SK_COLORTYPE_RGBA8888 SK_ALPHATYPE_OPAQUE))
  (define pm (sk_pixmap_new_with_params info pixels stride))
  (define ws (sk_dynamicmemorywstream_new))
  (define ok? (sk_jpegencoder_encode ws pm (make-sk_jpegencoder_options (compress-quality c) 0 0 #f #f #f)))
  (define n (sk_wstream_bytes_written ws))
  (define bstr (make-bytes n))
  (sk_dynamicmemorywstream_copy_to ws bstr)
  (sk_dynamicmemorywstream_destroy ws)
  (sk_pixmap_destructor pm)
  (unless ok? (error 'jpeg "error encoding JPEG data"))
  (write-bytes bstr (compress-out c))
  (flush-output (compress-out c))
  1)

(provide create-decompress
         destroy-decompress
         create-compress
         destroy-compress
         create-jpeg-sample-array
         jpeg_decompress_struct-output_width
         jpeg_decompress_struct-output_height
         jpeg_decompress_struct-output_components
         jpeg_decompress_struct-mem
         set-jpeg_compress_struct-image_width!
         set-jpeg_compress_struct-image_height!
         set-jpeg_compress_struct-input_components!
         set-jpeg_compress_struct-in_color_space!
         jpeg_finish_compress
         jpeg_read_header
         jpeg_start_decompress
         jpeg_read_scanlines
         jpeg_finish_decompress
         jpeg_set_defaults
         jpeg_set_quality
         jpeg_start_compress
         jpeg_write_scanlines
         JPOOL_IMAGE)
