#lang racket/base
;; The PNG reader/writer interface of "png-native.rkt" (libpng), implemented with Skia's
;; codecs (libpng is not available on iOS). Same exports; the raw libpng entry points are
;; stubs that raise `exn:fail:unsupported`.
;;
;; Reading decodes the whole stream with sk_codec and produces rows in the formats that
;; bitmap.rkt expects: packed 1-bit rows for 1-bit grayscale images (1 = white),
;; RGBA rows when alpha is kept, and RGB rows composited over a background otherwise.
;; Writing encodes RGB/RGBA rows with Skia's PNG encoder, and 1-bit rows with a small
;; PNG writer here (Skia cannot write 1-bit PNGs). Gamma chunks are ignored.
(require ffi/unsafe
         file/gzip
         racket/unsafe/ops
         "skia.rkt"
         "../private/utils.rkt")

(define/provide PNG_COLOR_MASK_PALETTE    1)
(define/provide PNG_COLOR_MASK_COLOR      2)
(define/provide PNG_COLOR_MASK_ALPHA      4)

(define/provide PNG_COLOR_TYPE_GRAY 0)
(define/provide PNG_COLOR_TYPE_PALETTE  (bitwise-ior PNG_COLOR_MASK_COLOR PNG_COLOR_MASK_PALETTE))
(define/provide PNG_COLOR_TYPE_RGB      PNG_COLOR_MASK_COLOR)
(define/provide PNG_COLOR_TYPE_RGB_ALPHA  (bitwise-ior PNG_COLOR_MASK_COLOR PNG_COLOR_MASK_ALPHA))
(define/provide PNG_COLOR_TYPE_GRAY_ALPHA PNG_COLOR_MASK_ALPHA)

(define/provide PNG_INTERLACE_NONE        0)
(define/provide PNG_INTERLACE_ADAM7       1)

(define/provide PNG_FILTER_TYPE_BASE      0)
(define/provide PNG_INTRAPIXEL_DIFFERENCING 64)
(define/provide PNG_FILTER_TYPE_DEFAULT   PNG_FILTER_TYPE_BASE)

(define/provide PNG_COMPRESSION_TYPE_BASE 0)
(define/provide PNG_COMPRESSION_TYPE_DEFAULT PNG_COMPRESSION_TYPE_BASE)

(define/provide PNG_BACKGROUND_GAMMA_UNKNOWN 0)
(define/provide PNG_BACKGROUND_GAMMA_SCREEN  1)
(define/provide PNG_BACKGROUND_GAMMA_FILE    2)
(define/provide PNG_BACKGROUND_GAMMA_UNIQUE  3)

(define/provide PNG_INFO_tRNS #x0010)

(define-syntax-rule (define-unavailable id ...)
  (begin
    (define (id . args)
      (raise (exn:fail:unsupported (format "~a: not available in the Skia backend of racket/draw" 'id)
                                   (current-continuation-marks))))
    ...
    (provide id ...)))

(define-unavailable
  png_access_version_number png_create_info_struct png_create_read_struct png_create_write_struct
  png_get_IHDR png_get_bKGD png_get_gAMA png_get_io_ptr png_get_rowbytes png_get_valid png_read_end
  png_read_info png_read_rows png_read_update_info png_set_IHDR png_set_background
  png_set_expand_gray_1_2_4_to_8 png_set_filler png_set_gamma png_set_gray_1_2_4_to_8
  png_set_gray_to_rgb png_set_interlace_handling png_set_invert_alpha png_set_palette_to_rgb
  png_set_read_fn png_set_strip_16 png_set_strip_alpha png_set_tRNS_to_alpha png_set_write_fn
  png_write_end png_write_image png_write_info)

;; ----------------------------------------
;; Reading

(provide create-png-reader
         read-png
         destroy-png-reader)

(struct reader (rows))

(define (be32 bstr pos) (integer-bytes->integer bstr #f #t pos (+ pos 4)))

;; chunk-type -> list of data byte strings
(define (png-chunks bstr)
  (let loop ([pos 8] [acc '()])
    (cond
      [((+ pos 8) . > . (bytes-length bstr)) (reverse acc)]
      [else
       (define len (be32 bstr pos))
       (define type (subbytes bstr (+ pos 4) (+ pos 8)))
       (define end (min (bytes-length bstr) (+ pos 8 len)))
       (define acc2 (cons (cons type (subbytes bstr (+ pos 8) end)) acc))
       (if (equal? type #"IEND")
           (reverse acc2)
           (loop (+ pos 12 len) acc2))])))

(define (create-png-reader in keep-alpha? bg-rgb)
  (define bstr (let ([b (read-bytes-all in)]) (if (eof-object? b) #"" b)))
  (unless (and ((bytes-length bstr) . >= . 33)
               (equal? (subbytes bstr 0 8) #"\211PNG\r\n\32\n"))
    (error 'png "not a PNG file"))
  (define chunks (png-chunks bstr))
  (define ihdr (cdr (or (assoc #"IHDR" chunks) (error 'png "missing IHDR"))))
  (define w (be32 ihdr 0))
  (define h (be32 ihdr 4))
  (define depth (bytes-ref ihdr 8))
  (define color-type (bytes-ref ihdr 9))
  (define tRNS? (and (assoc #"tRNS" chunks) #t))
  (define b&w? (and (= depth 1)
                    (= color-type PNG_COLOR_TYPE_GRAY)
                    (not tRNS?)))
  ;; like the libpng binding (whose alpha test is always true), keep alpha when asked
  (define alpha? (and keep-alpha? (not b&w?)))
  ;; decode to unpremultiplied RGBA
  (define data (sk_data_new_with_copy bstr (bytes-length bstr)))
  (define codec (sk_codec_new_from_data data))
  (unless codec
    (sk_data_unref data)
    (error 'png "cannot decode PNG data"))
  (define stride (* 4 w))
  (define pixels (malloc (max 1 (* stride h)) 'atomic-interior))
  (memset pixels 0 (max 1 (* stride h)))
  (define r (sk_codec_get_pixels codec (make-sk_imageinfo #f w h SK_COLORTYPE_RGBA8888 SK_ALPHATYPE_UNPREMUL)
                                 pixels stride #f))
  (sk_codec_destroy codec)
  (sk_data_unref data)
  (unless (memv r '(0 1)) (error 'png "error decoding PNG data (~a)" r))
  (define bg (or bg-rgb
                 (let ([b (assoc #"bKGD" chunks)])
                   (and b
                        (let ([d (cdr b)])
                          (define (sample i)
                            (define v (integer-bytes->integer d #f #t (* 2 i) (+ 2 (* 2 i))))
                            (if (= depth 16) (arithmetic-shift v -8) (min 255 (* v (quotient 255 (sub1 (expt 2 (min depth 8))))))))
                          (cond
                            [(and (memv color-type '(0 4)) ((bytes-length d) . >= . 2))
                             (let ([g (sample 0)]) (list g g g))]
                            [(and (memv color-type '(2 6)) ((bytes-length d) . >= . 6))
                             (list (sample 0) (sample 1) (sample 2))]
                            [else #f]))))
                 '(255 255 255)))
  (define bg-r (car bg))
  (define bg-g (cadr bg))
  (define bg-b (caddr bg))
  (define rows
    (for/vector #:length h ([j (in-range h)])
      (define row (make-bytes stride))
      (memcpy row (ptr-add pixels (* j stride)) stride)
      (cond
        [b&w?
         (define out (make-bytes (quotient (+ w 7) 8) 0))
         (for ([i (in-range w)])
           (when ((bytes-ref row (* 4 i)) . > . 127)
             (define b (quotient i 8))
             (bytes-set! out b (bitwise-ior (bytes-ref out b) (arithmetic-shift 128 (- (remainder i 8)))))))
         out]
        [alpha? row]
        [else
         ;; composite over the background (the bytes are unpremultiplied RGBA); the
         ;; indices stay within `row` and `out`, whose sizes are fixed above
         (define out (make-bytes (* 3 w)))
         (let loop ([i 0] [o 0])
           (when (unsafe-fx< i stride)
             (define a (unsafe-bytes-ref row (unsafe-fx+ i 3)))
             (cond
               [(unsafe-fx= a 255)
                (unsafe-bytes-set! out o (unsafe-bytes-ref row i))
                (unsafe-bytes-set! out (unsafe-fx+ o 1) (unsafe-bytes-ref row (unsafe-fx+ i 1)))
                (unsafe-bytes-set! out (unsafe-fx+ o 2) (unsafe-bytes-ref row (unsafe-fx+ i 2)))]
               [else
                (define na (unsafe-fx- 255 a))
                (define-syntax-rule (mix k bgk)
                  (unsafe-bytes-set! out (unsafe-fx+ o k)
                                     (unsafe-fxquotient
                                      (unsafe-fx+ (unsafe-fx+ (unsafe-fx* (unsafe-bytes-ref row (unsafe-fx+ i k)) a)
                                                              (unsafe-fx* bgk na))
                                                  127)
                                      255)))
                (mix 0 bg-r)
                (mix 1 bg-g)
                (mix 2 bg-b)])
             (loop (unsafe-fx+ i 4) (unsafe-fx+ o 3))))
         out])))
  (values (reader rows) w h b&w? alpha?))

(define (read-bytes-all in)
  (define o (open-output-bytes))
  (let loop ()
    (define b (read-bytes 65536 in))
    (unless (eof-object? b)
      (write-bytes b o)
      (loop)))
  (get-output-bytes o))

(define (read-png r) (reader-rows r))
(define (destroy-png-reader r) (void))

;; ----------------------------------------
;; Writing

(provide create-png-writer
         write-png
         destroy-png-writer)

(struct writer (out w h b&w? alpha?))

(define (create-png-writer out w h b&w? alpha?)
  (writer out w h b&w? alpha?))

(define (destroy-png-writer w) (void))

(define (write-png wr rows)
  (define out (writer-out wr))
  (define w (writer-w wr))
  (define h (writer-h wr))
  (cond
    [(writer-b&w? wr) (write-1bit-png out w h rows)]
    [else
     (define stride (* 4 w))
     (define pixels (malloc (max 1 (* stride h)) 'atomic-interior))
     (define alpha? (writer-alpha? wr))
     (for ([row (in-vector rows)] [j (in-naturals)])
       (define base (* j stride))
       (if alpha?
           (memcpy pixels base row (min stride (bytes-length row)))
           (for ([i (in-range w)])
             (ptr-set! pixels _uint8 (+ base (* 4 i)) (bytes-ref row (* 3 i)))
             (ptr-set! pixels _uint8 (+ base (* 4 i) 1) (bytes-ref row (+ 1 (* 3 i))))
             (ptr-set! pixels _uint8 (+ base (* 4 i) 2) (bytes-ref row (+ 2 (* 3 i))))
             (ptr-set! pixels _uint8 (+ base (* 4 i) 3) 255))))
     (define info (make-sk_imageinfo #f w h SK_COLORTYPE_RGBA8888
                                     (if alpha? SK_ALPHATYPE_UNPREMUL SK_ALPHATYPE_OPAQUE)))
     (define pm (sk_pixmap_new_with_params info pixels stride))
     (define ws (sk_dynamicmemorywstream_new))
     (define ok? (sk_pngencoder_encode ws pm (make-sk_pngencoder_options #xF8 6 #f #f #f)))
     (define n (sk_wstream_bytes_written ws))
     (define bstr (make-bytes n))
     (sk_dynamicmemorywstream_copy_to ws bstr)
     (sk_dynamicmemorywstream_destroy ws)
     (sk_pixmap_destructor pm)
     (unless ok? (error 'png "error encoding PNG data"))
     (write-bytes bstr out)])
  (flush-output out))

;; A minimal PNG writer for 1-bit grayscale images
(define crc-table
  (for/vector ([n (in-range 256)])
    (for/fold ([c n]) ([k (in-range 8)])
      (if (odd? c)
          (bitwise-xor #xEDB88320 (arithmetic-shift c -1))
          (arithmetic-shift c -1)))))

(define (crc32 bstr)
  (bitwise-xor
   #xFFFFFFFF
   (for/fold ([c #xFFFFFFFF]) ([b (in-bytes bstr)])
     (bitwise-xor (vector-ref crc-table (bitwise-and (bitwise-xor c b) #xFF))
                  (arithmetic-shift c -8)))))

(define (adler32 bstr)
  (define-values (a b)
    (for/fold ([a 1] [b 0]) ([v (in-bytes bstr)])
      (define a2 (modulo (+ a v) 65521))
      (values a2 (modulo (+ b a2) 65521))))
  (bitwise-ior (arithmetic-shift b 16) a))

(define (write-chunk out type data)
  (write-bytes (integer->integer-bytes (bytes-length data) 4 #f #t) out)
  (define td (bytes-append type data))
  (write-bytes td out)
  (write-bytes (integer->integer-bytes (crc32 td) 4 #f #t) out))

(define (write-1bit-png out w h rows)
  (define raw (apply bytes-append (for/list ([r (in-vector rows)]) (bytes-append #"\0" r))))
  (define z (open-output-bytes))
  (deflate (open-input-bytes raw) z)
  (define zdata (bytes-append #"\x78\x9c" (get-output-bytes z)
                             (integer->integer-bytes (adler32 raw) 4 #f #t)))
  (write-bytes #"\211PNG\r\n\32\n" out)
  (write-chunk out #"IHDR" (bytes-append (integer->integer-bytes w 4 #f #t)
                                         (integer->integer-bytes h 4 #f #t)
                                         (bytes 1 0 0 0 0)))
  (write-chunk out #"IDAT" zdata)
  (write-chunk out #"IEND" #""))
