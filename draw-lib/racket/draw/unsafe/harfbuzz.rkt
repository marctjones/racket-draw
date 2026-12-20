#lang racket/base
;; Text shaping for racket/draw's Skia backend with HarfBuzz: kerning, ligatures,
;; mark positioning and complex scripts (Arabic, Hebrew, Indic, ...).
;;
;; HarfBuzz is optional. libSkiaSharp does not contain it, so it is loaded as its own
;; library: SkiaSharp's companion libHarfBuzzSharp (NuGet HarfBuzzSharp.NativeAssets.*, the
;; same per-platform packaging as libSkiaSharp), or any other HarfBuzz build, such as a Linux
;; system's libharfbuzz.so.0, since both export HarfBuzz's own C API. Lookup: env
;; HARFBUZZ_LIB, `harfbuzz-lib-path` of "skia-config.rkt", the places libSkiaSharp is looked
;; for, then the system's libharfbuzz. Without it (or with PLT_SKIA_SHAPING=0, or
;; `harfbuzz-lib-path` set to 'none), `harfbuzz-available?` is #f and the backend draws one
;; glyph per code point, as it did before shaping existed.
;;
;; Fonts reach HarfBuzz through Skia: a HarfBuzz face reads its OpenType tables from the
;; sk_typeface (sk_typeface_get_table_data), so it works for any typeface the platform font
;; manager gives, without access to the font file.
(require ffi/unsafe
         racket/string
         "skia.rkt"
         "skia-config.rkt")

(provide harfbuzz-available?
         hb-char-script
         hb-script-common?
         hb-parse-features
         (struct-out shaped)
         hb-shape)

;; ------------------------------------------------------------------------
;; Library

(define hb-lib
  (let ([explicit (or (getenv "HARFBUZZ_LIB") (harfbuzz-lib-path))])
    (cond
      [(not (shim-opt "SHAPING")) #f]
      [(eq? explicit 'none) #f]
      [explicit (ffi-lib explicit #:fail (lambda () #f))]
      [else
       (or (for/or ([p (in-list (candidate-paths "libHarfBuzzSharp"))])
             (and (file-exists? p) (ffi-lib p #:fail (lambda () #f))))
           (ffi-lib "libHarfBuzzSharp" #:fail (lambda () #f))
           (case (system-type)
             [(macosx) (ffi-lib "libharfbuzz.0" #:fail (lambda () #f))]
             [(windows) (ffi-lib "libharfbuzz-0" #:fail (lambda () #f))]
             [else (ffi-lib "libharfbuzz" '("0" #f) #:fail (lambda () #f))]))])))

(define (harfbuzz-available?) (and hb-lib #t))

(define-syntax-rule (defhb name type)
  (define name (and hb-lib (get-ffi-obj 'name hb-lib type (lambda () #f)))))
(define-syntax-rule (defhb* [name type] ...)
  (begin (defhb name type) ...))

(define _hb_reference_table_func
  (_fun #:keep #t _pointer _uint32 _pointer -> _pointer))

(define-cstruct _hb_glyph_info ([codepoint _uint32] [mask _uint32] [cluster _uint32]
                                [var1 _uint32] [var2 _uint32]))
(define-cstruct _hb_glyph_position ([x_advance _int32] [y_advance _int32]
                                    [x_offset _int32] [y_offset _int32] [var _uint32]))
(define-cstruct _hb_feature ([tag _uint32] [value _uint32] [start _uint] [end _uint])
  #:malloc-mode 'atomic-interior)

(defhb*
  [hb_blob_create_or_fail (_fun _pointer _uint _int _pointer _pointer -> _pointer)]
  [hb_blob_get_empty (_fun -> _pointer)]
  [hb_face_create_for_tables (_fun _hb_reference_table_func _pointer _pointer -> _pointer)]
  [hb_face_set_upem (_fun _pointer _uint -> _void)]
  [hb_font_create (_fun _pointer -> _pointer)]
  [hb_font_set_scale (_fun _pointer _int _int -> _void)]
  [hb_buffer_create (_fun -> _pointer)]
  [hb_buffer_destroy (_fun _pointer -> _void)]
  [hb_buffer_add_utf32 (_fun _pointer _pointer _int _uint _int -> _void)]
  [hb_buffer_set_direction (_fun _pointer _int -> _void)]
  [hb_buffer_set_script (_fun _pointer _uint32 -> _void)]
  [hb_buffer_set_language (_fun _pointer _pointer -> _void)]
  [hb_buffer_guess_segment_properties (_fun _pointer -> _void)]
  [hb_buffer_get_length (_fun _pointer -> _uint)]
  [hb_buffer_get_glyph_infos (_fun _pointer _pointer -> _pointer)]
  [hb_buffer_get_glyph_positions (_fun _pointer _pointer -> _pointer)]
  [hb_language_get_default (_fun -> _pointer)]
  [hb_shape (_fun _pointer _pointer _pointer _uint -> _void)]
  [hb_unicode_funcs_get_default (_fun -> _pointer)]
  [hb_unicode_script (_fun _pointer _uint32 -> _uint32)]
  [hb_feature_from_string (_fun _bytes _int _hb_feature-pointer -> _bool)])

(define HB_MEMORY_MODE_DUPLICATE 0)
(define HB_DIRECTION_LTR 4)
(define HB_DIRECTION_RTL 5)

(define (tag s)
  (for/fold ([v 0]) ([c (in-string s)]) (bitwise-ior (arithmetic-shift v 8) (char->integer c))))
(define HB_SCRIPT_COMMON (tag "Zyyy"))
(define HB_SCRIPT_INHERITED (tag "Zinh"))
(define HB_SCRIPT_UNKNOWN (tag "Zzzz"))

;; ------------------------------------------------------------------------
;; Scripts

(define unicode-funcs (and hb-lib (hb_unicode_funcs_get_default)))

;; the Unicode Script of a character, as a HarfBuzz script tag
(define (hb-char-script ch)
  (hb_unicode_script unicode-funcs (char->integer ch)))

;; Common, Inherited and Unknown take the script of the text around them
(define (hb-script-common? s)
  (or (= s HB_SCRIPT_COMMON) (= s HB_SCRIPT_INHERITED) (= s HB_SCRIPT_UNKNOWN)))

;; ------------------------------------------------------------------------
;; Faces and fonts

;; HarfBuzz asks for each table it needs; the face's user data is the sk_typeface itself.
;; Typefaces used by the backend are never freed (see "pango-skia.rkt"), so the pointer stays
;; valid for the life of the face.
(define (reference-table face t tf)
  (define size (sk_typeface_get_table_size tf t))
  (cond
    [(zero? size) (hb_blob_get_empty)]
    [else
     (define data (malloc size 'atomic-interior))
     (define got (sk_typeface_get_table_data tf t 0 size data))
     (or (hb_blob_create_or_fail data got HB_MEMORY_MODE_DUPLICATE #f #f)
         (hb_blob_get_empty))]))

(define hb-fonts (make-hash))   ; typeface address -> (cons hb_font upem)

(define (typeface-hb-font tf)
  (define key (cast tf _pointer _intptr))
  (or (hash-ref hb-fonts key #f)
      (let* ([face (hb_face_create_for_tables reference-table tf #f)]
             [upem (let ([u (sk_typeface_get_units_per_em tf)]) (if (positive? u) u 1000))]
             [_ (hb_face_set_upem face upem)]
             [font (hb_font_create face)]
             [_ (hb_font_set_scale font upem upem)]
             [v (cons font upem)])
        (hash-set! hb-fonts key v)
        v)))

;; ------------------------------------------------------------------------
;; Features

;; CSS font-feature-settings syntax, as racket/draw writes it ("\"liga\" 0,\"kern\" 1"),
;; -> (cons feature-array count), or #f for none
(define (hb-parse-features s)
  (define items (for/list ([part (in-list (string-split (or s "") ","))]
                           #:unless (string=? (string-trim part) ""))
                  (string-trim part)))
  (define parsed
    (for*/list ([it (in-list items)]
                [f (in-value (make-hb_feature 0 0 0 0))]
                #:when (let ([b (string->bytes/utf-8 it)])
                         (hb_feature_from_string b (bytes-length b) f)))
      f))
  (cond
    [(null? parsed) #f]
    [else
     (define n (length parsed))
     (define arr (malloc (* n (ctype-sizeof _hb_feature)) 'atomic-interior))
     (for ([f (in-list parsed)] [i (in-naturals)])
       (memcpy arr (* i (ctype-sizeof _hb_feature)) f (ctype-sizeof _hb_feature)))
     (cons arr n)]))

;; ------------------------------------------------------------------------
;; Shaping

;; The glyphs of one run, in visual order (left to right, also for right-to-left runs).
;; Positions are in pixels for a font of size 1: multiply by the pixel size. `x-offsets`
;; and `y-offsets` displace a glyph from its pen position (y down, as in Skia); `clusters`
;; are indices into the string of the first character of each glyph's cluster.
(struct shaped (glyphs advances x-offsets y-offsets clusters))

;; hb-shape : sk_typeface (cons u32-text length) start end rtl? script features -> shaped
;; Shapes characters [start, end) of `text` (UTF-32 memory made by the caller), with the
;; rest of the text as context.
(define (hb-shape tf text start end rtl? script features)
  (define fu (typeface-hb-font tf))
  (define font (car fu))
  (define scale (/ 1.0 (cdr fu)))
  (define buf (hb_buffer_create))
  (hb_buffer_add_utf32 buf (car text) (cdr text) start (- end start))
  (hb_buffer_set_direction buf (if rtl? HB_DIRECTION_RTL HB_DIRECTION_LTR))
  (unless (hb-script-common? script) (hb_buffer_set_script buf script))
  (hb_buffer_set_language buf (hb_language_get_default))
  (hb_buffer_guess_segment_properties buf)
  (if features
      (hb_shape font buf (car features) (cdr features))
      (hb_shape font buf #f 0))
  (define n (hb_buffer_get_length buf))
  (define infos (hb_buffer_get_glyph_infos buf #f))
  (define poss (hb_buffer_get_glyph_positions buf #f))
  (define info-size (ctype-sizeof _hb_glyph_info))
  (define pos-size (ctype-sizeof _hb_glyph_position))
  (define glyphs (make-vector n 0))
  (define advances (make-vector n 0.0))
  (define xoffs (make-vector n 0.0))
  (define yoffs (make-vector n 0.0))
  (define clusters (make-vector n 0))
  (for ([i (in-range n)])
    (define ib (* i info-size))
    (define pb (* i pos-size))
    (vector-set! glyphs i (ptr-ref infos _uint32 'abs ib))
    (vector-set! clusters i (ptr-ref infos _uint32 'abs (+ ib 8)))
    (vector-set! advances i (* scale (ptr-ref poss _int32 'abs pb)))
    (vector-set! xoffs i (* scale (ptr-ref poss _int32 'abs (+ pb 8))))
    (vector-set! yoffs i (- (* scale (ptr-ref poss _int32 'abs (+ pb 12))))))
  (hb_buffer_destroy buf)
  (shaped glyphs advances xoffs yoffs clusters))
