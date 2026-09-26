#lang racket/base
;; The Pango API that racket/draw uses ("pango-native.rkt"), implemented over Skia.
;;
;; Same provided names, cpointer tags, C structs and constants as "pango-native.rkt".
;; Limits: libSkiaSharp has no shaper, so a layout maps each code point to one glyph of the
;; first font (from the description's family list, then aliases, then the platform's
;; per-character fallback) that has it. There is no kerning, no ligatures, no complex-script
;; shaping or bidi reordering, and a layout is a single line. Font features are accepted and
;; ignored.
;;
;; Units follow Pango: extents are in Pango units (1024 per user-space pixel) and a font
;; description's absolute size is in Pango units of pixels. Metrics follow the Pango 1.42
;; CoreText backend that Racket's native build uses: advances and ascent/descent are not
;; rounded to whole pixels (racket/draw rounds widths itself for 'aligned hinting).
(require ffi/unsafe
         ffi/unsafe/alloc
         racket/runtime-path
         racket/string
         racket/flonum
         "skia.rkt"
         "skia-config.rkt"
         "cairo-skia.rkt"
         (submod "cairo-skia.rkt" internal)
         "../private/utils.rkt")

(define-syntax-rule (define/p (id . args) body ...)
  (begin (define (id . args) body ...) (provide id)))

(define (make-handle tag)
  (define p (malloc 8 'atomic-interior))
  (cpointer-push-tag! p tag)
  p)

(define-syntax-rule (fl x) (real->double-flonum x))

;; ------------------------------------------------------------------------
;; C structs shared with the native binding

(define PangoFont (_cpointer 'PangoFont))

(define-cstruct _PangoRectangle ([x _int]
                                 [y _int]
                                 [width _int]
                                 [height _int])
  #:malloc-mode 'atomic-interior)
(provide make-PangoRectangle
         PangoRectangle-x
         PangoRectangle-y
         PangoRectangle-width
         PangoRectangle-height)

(define-cstruct _PangoItem
  ([offset _int]
   [length _int]
   [num_chars _int]
   ;; Inline PangoAnalysis:
   [shape_engine _pointer]
   [lang_engine _pointer]
   [font (_or-null PangoFont)]
   [level _uint8]
   [gravity _uint8]
   [flags _uint8]
   [script _uint8]
   [language _pointer]
   [extra_attrs _pointer]))

(provide (struct-out PangoItem)
         _PangoItem _PangoItem-pointer)

(define-cstruct _PangoGlyphInfo
  ([glyph _uint32]
   [width _uint32]
   [dx _uint32]
   [dy _uint32]
   [is_cluster_start _uint]))

(provide (struct-out PangoGlyphInfo)
         _PangoGlyphInfo _PangoGlyphInfo-pointer)

(define-cstruct _PangoGlyphString
  ([num_glyphs _int]
   [glyphs _pointer]
   [log_clusters _pointer])
  #:malloc-mode 'atomic-interior)

(provide (struct-out PangoGlyphString)
         _PangoGlyphString)

(define-cstruct _PangoGlyphItem ([item _PangoItem-pointer]
                                 [glyphs _PangoGlyphString-pointer]))
(provide (struct-out PangoGlyphItem))

;; ------------------------------------------------------------------------
;; Constants

(define-enum
  0
  PANGO_STYLE_NORMAL
  PANGO_STYLE_OBLIQUE
  PANGO_STYLE_ITALIC)

(define-enum
  0
  PANGO_UNDERLINE_NONE
  PANGO_UNDERLINE_SINGLE
  PANGO_UNDERLINE_DOUBLE
  PANGO_UNDERLINE_LOW
  PANGO_UNDERLINE_ERROR)

(define/provide PANGO_WEIGHT_THIN 100)
(define/provide PANGO_WEIGHT_ULTRALIGHT 200)
(define/provide PANGO_WEIGHT_LIGHT 300)
(define/provide PANGO_WEIGHT_SEMILIGHT 350)
(define/provide PANGO_WEIGHT_BOOK 380)
(define/provide PANGO_WEIGHT_NORMAL 400)
(define/provide PANGO_WEIGHT_MEDIUM 500)
(define/provide PANGO_WEIGHT_SEMIBOLD 600)
(define/provide PANGO_WEIGHT_BOLD 700)
(define/provide PANGO_WEIGHT_ULTRABOLD 800)
(define/provide PANGO_WEIGHT_HEAVY 900)
(define/provide PANGO_WEIGHT_ULTRAHEAVY 1000)

(define/provide PANGO_SCALE 1024)
(define PANGO_GLYPH_EMPTY #x0FFFFFFF)
(define PANGO_GLYPH_UNKNOWN_FLAG #x10000000)

;; ------------------------------------------------------------------------
;; GObject-ish memory management: everything is garbage collected

(define g_object_unref ((deallocator) (lambda (p) (void))))
(define g_free ((deallocator) (lambda (p) (void))))
(provide g_object_unref g_free)

;; racket/draw's `get-font-metric` compensates for version-specific Pango behavior; report
;; the version whose behavior this module imitates: 1.42 (CoreText) on Mac OS and iOS, and
;; >= 1.50.3 elsewhere (width scaled by the context's x scale, height divided by its y scale).
(define/p (pango_version) (if (eq? (system-type) 'macosx) 14200 15010))

;; ------------------------------------------------------------------------
;; Typefaces

(define fontmgr (sk_fontmgr_ref_default))

(define-runtime-path bundled-font-dir "../fonts")

;; A resolved face: an sk_typeface plus synthesized style
(struct tfrec (tf family weight italic? synth-italic? synth-bold?))
;; The Skia calls that map characters to glyphs and glyphs to advances are made once per
;; typeface/font: results are remembered (PLT_SKIA_GLYPH_CACHE=0 turns this off).
(define glyph-cache? (shim-opt "GLYPH_CACHE"))
(define layout-cache? (shim-opt "LAYOUT_CACHE"))
(define tf-glyphs (make-weak-hasheq))     ; typeface pointer -> (hasheqv char -> glyph)
(define (typeface-glyph tf ch)
  (if glyph-cache?
      (let ([h (or (hash-ref tf-glyphs tf #f)
                   (let ([n (make-hasheqv)]) (hash-set! tf-glyphs tf n) n))])
        (or (hash-ref h ch #f)
            (let ([g (sk_typeface_unichar_to_glyph tf ch)])
              (hash-set! h ch g)
              g)))
      (sk_typeface_unichar_to_glyph tf ch)))

;; bundled/extra fonts: lowercase family -> list of (vector path weight italic?)
(define file-families #f)
(define (get-file-families)
  (unless file-families
    (set! file-families (make-hash))
    (for ([dir (in-list (cons bundled-font-dir (skia-font-directories)))])
      (when (directory-exists? dir)
        (for ([f (in-list (directory-list dir #:build? #t))])
          (when (regexp-match? #rx"(?i:[.](ttf|otf))$" (path->string f))
            (define tf (sk_typeface_create_from_file f 0))
            (when tf
              (define name (typeface-family-name tf))
              (define key (string-downcase name))
              (hash-set! file-families key
                         (cons (vector f (sk_typeface_get_font_weight tf)
                                       (not (= SK_SLANT_UPRIGHT (sk_typeface_get_font_slant tf)))
                                       name tf)
                               (hash-ref file-families key '())))))))))
  file-families)

(define (typeface-family-name tf)
  (define s (sk_typeface_get_family_name tf))
  (begin0
    (sk-string->string s)
    (sk_string_destructor s)))

(define (slant->sk style)
  (cond
    [(= style PANGO_STYLE_ITALIC) SK_SLANT_ITALIC]
    [(= style PANGO_STYLE_OBLIQUE) SK_SLANT_OBLIQUE]
    [else SK_SLANT_UPRIGHT]))

(define (make-tfrec tf family weight style)
  (define want-italic? (not (= style PANGO_STYLE_NORMAL)))
  (define has-italic? (not (= SK_SLANT_UPRIGHT (sk_typeface_get_font_slant tf))))
  (define has-weight (sk_typeface_get_font_weight tf))
  (tfrec tf family has-weight want-italic?
         (and want-italic? (not has-italic?))
         (and (>= weight 600) (< has-weight 550))))

;; Families the platform font manager does not have (it substitutes another family for any
;; name, which is rejected here so that the alias lists apply). A miss is a property of the
;; name, not of the style, so it is remembered: resolving the symbolic families walks the
;; same alias lists again and again, and each fontconfig match costs ~0.5 ms on Linux.
(define missing-families (make-hash))
(define (lookup-system name weight style)
  (define key (string-downcase name))
  (and (not (hash-ref missing-families key #f))
       (let ()
         (define st (sk_fontstyle_new weight 5 (slant->sk style)))
         (define tf (sk_fontmgr_match_family_style fontmgr name st))
         (sk_fontstyle_delete st)
         (cond
           [(not tf) (hash-set! missing-families key #t) #f]
           [else
            (define actual (typeface-family-name tf))
            (cond
              [(or (string-ci=? actual name)
                   (regexp-match? #rx"^[.]" name))
               (make-tfrec tf actual weight style)]
              [else
               (sk_typeface_unref tf)
               (hash-set! missing-families key #t)
               #f])]))))

;; On Unix, an unknown family is what fontconfig substitutes for it (as with Pango, so that
;; fontconfig's aliases and defaults apply); elsewhere the alias lists below decide.
(define (lookup-substitute name weight style)
  (and (eq? (system-type) 'unix)
       (let ()
         (define st (sk_fontstyle_new weight 5 (slant->sk style)))
         (define tf (sk_fontmgr_match_family_style fontmgr name st))
         (sk_fontstyle_delete st)
         (and tf (make-tfrec tf (typeface-family-name tf) weight style)))))

(define (lookup-file name weight style)
  (define cands (hash-ref (get-file-families) (string-downcase name) '()))
  (and (pair? cands)
       (let* ([want-italic? (not (= style PANGO_STYLE_NORMAL))]
              [score (lambda (c)
                       (+ (abs (- (vector-ref c 1) weight))
                          (if (eq? (vector-ref c 2) want-italic?) 0 1000)))]
              [best (for/fold ([b (car cands)]) ([c (in-list (cdr cands))])
                      (if (< (score c) (score b)) c b))])
         (make-tfrec (vector-ref best 4) (vector-ref best 3) weight style))))

;; fontconfig's generic families: on Unix, what fontconfig substitutes for them is the
;; answer (as with Pango), in one match instead of walking the alias lists (each miss is a
;; fontconfig match, ~0.5-1 ms: resolving the symbolic families took 20+ ms on Linux)
(define unix-generic '("serif" "sans" "sans-serif" "monospace" "mono" "cursive" "fantasy" "system-ui"))
(define (lookup-name name weight style)
  (if (and (eq? (system-type) 'unix)
           (member (string-downcase name) unix-generic))
      (lookup-substitute name weight style)
      (or (lookup-system name weight style)
          (lookup-file name weight style))))

;; On Unix, fontconfig knows the platform's choices for these (its own alias rules, as Pango
;; uses them): one generic lookup instead of a fontconfig match per name in the list
(define unix-fonts? (eq? (system-type) 'unix))
(define sans-list (if unix-fonts? '("sans-serif")
                      '("Helvetica" "Arial" "Helvetica Neue" "DejaVu Sans" "Liberation Sans"
                        "Noto Sans" "Roboto" "Inter")))
(define serif-list (if unix-fonts? '("serif")
                       '("Times" "Times New Roman" "DejaVu Serif" "Liberation Serif"
                         "Noto Serif" "Georgia")))
(define mono-list (if unix-fonts? '("monospace")
                      '("Menlo" "SF Mono" "Monaco" "Courier New" "Courier" "DejaVu Sans Mono"
                        "Liberation Mono" "Noto Sans Mono")))

(define script-fallback (if (eq? (system-type) 'unix) '("sans-serif") serif-list))

(define aliases
  (hash "sans" sans-list "sans-serif" sans-list "swiss" sans-list "helvetica" sans-list
        "arial" sans-list "tahoma" sans-list "system-ui" sans-list
        "lucida grande" (append '("Helvetica Neue") sans-list)
        "serif" serif-list "roman" serif-list "times" serif-list "times new roman" serif-list
        "monospace" mono-list "mono" mono-list "modern" mono-list
        "courier" mono-list "courier new" mono-list
        ;; a script face where there is one; otherwise, like fontconfig (Pango's default on
        ;; Unix), the sans default, and elsewhere a serif
        "apple chancery" (append '("Snell Roundhand" "Zapfino" "URW Chancery L" "Z003") script-fallback)
        "chancery" (append '("Apple Chancery" "Snell Roundhand" "URW Chancery L" "Z003") script-fallback)
        "palatino linotype" (append '("Palatino" "URW Palladio L" "P052") serif-list)
        "symbol" (append '("Apple Symbols" "Standard Symbols PS" "DejaVu Sans") sans-list)
        "decorative" sans-list "script" script-fallback "default" sans-list))

(define tf-cache (make-hash))

;; family: a comma-separated family list (or #f); returns a tfrec
(define (resolve-typeface family weight style)
  (define key (list family weight style))
  (or (hash-ref tf-cache key #f)
      (let* ([names (if family
                        (filter (lambda (s) (positive? (string-length s)))
                                (map string-trim (string-split family ",")))
                        '())]
             [r (or (for/or ([n (in-list names)]) (lookup-name n weight style))
                    (for/or ([n (in-list names)])
                      (for/or ([a (in-list (hash-ref aliases (string-downcase n) '()))])
                        (lookup-name a weight style)))
                    (for/or ([n (in-list names)]) (lookup-substitute n weight style))
                    (for/or ([a (in-list sans-list)]) (lookup-name a weight style))
                    (lookup-file "Inter" weight style)
                    (make-tfrec (let ([st (sk_fontstyle_new weight 5 (slant->sk style))])
                                  (begin0 (sk_fontmgr_match_family_style fontmgr #f st)
                                          (sk_fontstyle_delete st)))
                                "" weight style))])
        (hash-set! tf-cache key r)
        r)))

;; per-character fallback typeface for a code point, or #f
(define fallback-cache (make-hash))
(define (fallback-typeface base ch)
  (define key (cons (tfrec-tf base) ch))
  (hash-ref! fallback-cache key
             (lambda ()
               (define st (sk_fontstyle_new (tfrec-weight base) 5
                                            (if (tfrec-italic? base) SK_SLANT_ITALIC SK_SLANT_UPRIGHT)))
               (define tf (sk_fontmgr_match_family_style_character fontmgr #f st #f 0 ch))
               (sk_fontstyle_delete st)
               (and tf
                    (not (zero? (sk_typeface_unichar_to_glyph tf ch)))
                    (tfrec tf (typeface-family-name tf) (tfrec-weight base) (tfrec-italic? base)
                           (and (tfrec-italic? base)
                                (= SK_SLANT_UPRIGHT (sk_typeface_get_font_slant tf)))
                           #f)))))

;; ------------------------------------------------------------------------
;; Fonts (PangoFont): a typeface at a pixel size with rendering options

(struct pfont (ptr rec size aa? hinted? sk-font ascent descent
                   ul-pos ul-thick)
  #:property prop:cpointer 0)

(define font-registry (make-hasheqv))   ; address -> pfont (fonts are never freed)
(define font-cache (make-hash))

(define (get-pfont rec size aa? hinted?)
  (define key (vector (tfrec-tf rec) (tfrec-synth-italic? rec) (tfrec-synth-bold? rec) size aa? hinted?))
  (or (hash-ref font-cache key #f)
      (let* ([f (sk_font_new_with_values (tfrec-tf rec) (fl size) 1.0
                                         (if (tfrec-synth-italic? rec) -0.25 0.0))]
             [_ (begin
                  (sk_font_set_embolden f (tfrec-synth-bold? rec))
                  (sk_font_set_edging f (if aa? SK_EDGING_ANTIALIAS SK_EDGING_ALIAS))
                  ;; hinting affects CoreText rasterization weight; SLIGHT matches Cairo-Quartz best
                  (sk_font_set_hinting f SK_HINTING_SLIGHT)
                  (sk_font_set_subpixel f #f)
                  (sk_font_set_linear_metrics f #t))]
             [m (make-sk_fontmetrics 0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0 0.0)]
             [_ (sk_font_get_metrics f m)]
             [ul-ok? (positive? (bitwise-and (sk_fontmetrics-flags m) 3))]
             [pf (pfont (make-handle 'PangoFont) rec size aa? hinted? f
                        (fl (- (sk_fontmetrics-ascent m)))
                        (fl (sk_fontmetrics-descent m))
                        (if ul-ok? (fl (sk_fontmetrics-underline-position m)) (* size 0.1))
                        (if (and ul-ok? (positive? (sk_fontmetrics-underline-thickness m)))
                            (fl (sk_fontmetrics-underline-thickness m))
                            (max 1.0 (/ size 14.0))))])
        (hash-set! font-registry (cast (pfont-ptr pf) _pointer _intptr) pf)
        (hash-set! font-cache key pf)
        pf)))

(define (->pfont v)
  (cond
    [(pfont? v) v]
    [(loaded-font? v) (loaded-font-pf v)]
    [(cpointer? v) (hash-ref font-registry (cast v _pointer _intptr) #f)]
    [else #f]))

;; On Unix racket/draw's Pango (>= 1.44) places glyphs on whole device pixels
;; (round_glyph_positions, on by default), and with hinted metrics (racket/draw's 'aligned
;; hinting) cairo-ft rounds a font's ascent and descent up to whole device pixels.
(define unix? (eq? (system-type) 'unix))
(define (device-round-advance a scale)
  (if unix? (/ (round (* a scale)) scale) a))
(define (device-round-extent v scale hinted?)
  (if (and unix? hinted?) (/ (ceiling (- (* v scale) 1e-9)) scale) v))

(define font-advances (make-weak-hasheq))   ; pfont -> (hasheqv glyph -> advance)
(define (glyph-advances pf glyphs)
  ;; glyphs: list of uint16 glyph ids -> list of flonum advances
  (cond
    [(and glyph-cache? (pair? glyphs))
     (define h (or (hash-ref font-advances pf #f)
                   (let ([n (make-hasheqv)]) (hash-set! font-advances pf n) n)))
     (define missing (let loop ([gs glyphs] [acc '()])
                       (cond [(null? gs) acc]
                             [(or (hash-ref h (car gs) #f) (memv (car gs) acc)) (loop (cdr gs) acc)]
                             [else (loop (cdr gs) (cons (car gs) acc))])))
     (when (pair? missing)
       (for ([g (in-list missing)] [a (in-list (glyph-advances* pf missing))])
         (hash-set! h g a)))
     (for/list ([g (in-list glyphs)]) (hash-ref h g))]
    [else (glyph-advances* pf glyphs)]))
(define (glyph-advances* pf glyphs)
  (define n (length glyphs))
  (cond
    [(zero? n) '()]
    [else
     (define ga (malloc (* 2 n) 'atomic-interior))
     (define wa (malloc (* 4 n) 'atomic-interior))
     (for ([g (in-list glyphs)] [i (in-naturals)]) (ptr-set! ga _uint16 i g))
     (sk_font_get_widths_bounds (pfont-sk-font pf) ga n wa #f #f)
     (for/list ([i (in-range n)]) (fl (ptr-ref wa _float i)))]))

;; ------------------------------------------------------------------------
;; Font maps, families, faces

(struct fontmap (ptr) #:property prop:cpointer 0)
(define the-fontmap (fontmap (make-handle 'PangoFontMap)))

(define/p (pango_cairo_font_map_get_default) the-fontmap)
(define pango_cairo_font_map_new ((allocator g_object_unref) (lambda () (fontmap (make-handle 'PangoFontMap)))))
(provide pango_cairo_font_map_new)
(define/p (pango_cairo_font_map_get_resolution fm) 96.0)
(define/p (pango_core_text_add_family_for_font_descriptors fm name n descs) (void))

(struct family (ptr name) #:property prop:cpointer 0)
(struct face (ptr family-name style-name weight slant) #:property prop:cpointer 0)

(define families-cache #f)
(define/p (pango_font_map_list_families fm)
  (unless families-cache
    (define n (sk_fontmgr_count_families fontmgr))
    (define names
      (for/list ([i (in-range n)])
        (define s (sk_string_new_empty))
        (sk_fontmgr_get_family_name fontmgr i s)
        (begin0 (sk-string->string s) (sk_string_destructor s))))
    (define file-names (for/list ([(k v) (in-hash (get-file-families))]) (vector-ref (car v) 3)))
    (define all (remove-duplicates-ci (append names file-names)))
    (set! families-cache (for/list ([nm (in-list all)]
                                    #:unless (regexp-match? #rx"^[.]" nm))
                           (family (make-handle 'PangoFontFamily) nm))))
  families-cache)

(define (remove-duplicates-ci l)
  (define seen (make-hash))
  (for/list ([s (in-list l)]
             #:unless (hash-ref seen (string-downcase s) #f))
    (hash-set! seen (string-downcase s) #t)
    s))

(define/p (pango_font_family_get_name f) (family-name f))

(define mono-cache (make-hash))
(define/p (pango_font_family_is_monospace f)
  (hash-ref! mono-cache (family-name f)
             (lambda ()
               (define r (lookup-name (family-name f) 400 PANGO_STYLE_NORMAL))
               (and r (sk_typeface_is_fixed_pitch (tfrec-tf r))))))

(define/p (pango_font_family_list_faces f)
  (define name (family-name f))
  (define files (hash-ref (get-file-families) (string-downcase name) #f))
  (cond
    [files
     (for/list ([c (in-list files)])
       (face (make-handle 'PangoFontFace) name
             (weight->style-name (vector-ref c 1) (vector-ref c 2))
             (vector-ref c 1) (if (vector-ref c 2) SK_SLANT_ITALIC SK_SLANT_UPRIGHT)))]
    [else
     (define idx (for/first ([i (in-range (sk_fontmgr_count_families fontmgr))]
                             #:when (let ([s (sk_string_new_empty)])
                                      (sk_fontmgr_get_family_name fontmgr i s)
                                      (begin0 (string=? name (sk-string->string s))
                                              (sk_string_destructor s))))
                   i))
     (cond
       [(not idx) '()]
       [else
        (define ss (sk_fontmgr_create_styleset fontmgr idx))
        (define n (sk_fontstyleset_get_count ss))
        (begin0
          (for/list ([i (in-range n)])
            (define st (sk_fontstyle_new 400 5 0))
            (define s (sk_string_new_empty))
            (sk_fontstyleset_get_style ss i st s)
            (define style-name (sk-string->string s))
            (sk_string_destructor s)
            (begin0
              (face (make-handle 'PangoFontFace) name style-name
                    (sk_fontstyle_get_weight st) (sk_fontstyle_get_slant st))
              (sk_fontstyle_delete st)))
          (sk_fontstyleset_unref ss))])]))

(define (weight->style-name w italic?)
  (define wn (weight-name w))
  (cond
    [(and wn italic?) (string-append wn " Italic")]
    [wn wn]
    [italic? "Italic"]
    [else "Regular"]))

(define/p (pango_font_face_get_face_name f) (face-style-name f))

(define pango_font_face_describe
  ((allocator (lambda (d) (void)))
   (lambda (f)
     (define d (new-desc))
     (set-desc-family! d (face-family-name f))
     (set-desc-weight! d (face-weight f))
     (set-desc-style! d (cond
                          [(= (face-slant f) SK_SLANT_ITALIC) PANGO_STYLE_ITALIC]
                          [(= (face-slant f) SK_SLANT_OBLIQUE) PANGO_STYLE_OBLIQUE]
                          [else PANGO_STYLE_NORMAL]))
     d)))
(provide pango_font_face_describe)

;; ------------------------------------------------------------------------
;; Font descriptions

(struct desc (ptr [family #:mutable] [style #:mutable] [weight #:mutable]
                  [size #:mutable] [absolute? #:mutable])
  #:property prop:cpointer 0)

(define (new-desc) (desc (make-handle 'PangoFontDescription) #f PANGO_STYLE_NORMAL 400 #f #f))

(define pango_font_description_free ((deallocator) (lambda (d) (void))))
(define pango_font_description_new ((allocator pango_font_description_free) new-desc))
(provide pango_font_description_free pango_font_description_new)

(define weight-words
  '(("thin" . 100) ("ultra-light" . 200) ("extra-light" . 200) ("ultralight" . 200)
    ("light" . 300) ("semi-light" . 350) ("demi-light" . 350) ("book" . 380)
    ("regular" . 400) ("normal" . 400) ("medium" . 500) ("semi-bold" . 600) ("demi-bold" . 600)
    ("semibold" . 600) ("bold" . 700) ("ultra-bold" . 800) ("extra-bold" . 800)
    ("heavy" . 900) ("black" . 900) ("ultra-heavy" . 1000) ("extra-heavy" . 1000)))
(define style-words
  `(("italic" . ,PANGO_STYLE_ITALIC) ("oblique" . ,PANGO_STYLE_OBLIQUE) ("roman" . ,PANGO_STYLE_NORMAL)))
(define ignored-words
  '("small-caps" "ultra-condensed" "extra-condensed" "condensed" "semi-condensed"
    "semi-expanded" "expanded" "extra-expanded" "ultra-expanded"))

(define (weight-name w)
  (case w
    [(100) "Thin"] [(200) "Ultra-Light"] [(300) "Light"] [(350) "Semi-Light"] [(380) "Book"]
    [(400) #f] [(500) "Medium"] [(600) "Semi-Bold"] [(700) "Bold"] [(800) "Ultra-Bold"]
    [(900) "Heavy"] [(1000) "Ultra-Heavy"]
    [else (and (not (= w 400)) (format "~a" w))]))

(define pango_font_description_from_string
  ((allocator pango_font_description_free)
   (lambda (str)
     (define d (new-desc))
     ;; words from the end: size, then style/weight keywords; the rest is the family list
     (let loop ([s (string-trim str)])
       (define m (regexp-match #px"^(.*?)[ ,]*([^ ,]+)$" s))
       (cond
         [(not m) (set-desc-family! d (and (positive? (string-length s)) s))]
         [else
          (define w (string-downcase (caddr m)))
          (define rest (cadr m))
          (cond
            [(and (not (desc-size d)) (regexp-match #px"^([0-9]*[.]?[0-9]+)(px)?$" w))
             => (lambda (nm)
                  (set-desc-size! d (inexact->exact (round (* PANGO_SCALE (string->number (cadr nm))))))
                  (set-desc-absolute?! d (and (caddr nm) #t))
                  (loop rest))]
            [(assoc w weight-words) => (lambda (p) (set-desc-weight! d (cdr p)) (loop rest))]
            [(assoc w style-words) => (lambda (p) (set-desc-style! d (cdr p)) (loop rest))]
            [(member w ignored-words) (loop rest)]
            [else
             (define fam (string-trim (regexp-replace #px"[ ,]+$" s "")))
             (set-desc-family! d (and (positive? (string-length fam)) fam))])]))
     d)))
(provide pango_font_description_from_string)

(define/p (pango_font_description_set_family d s) (set-desc-family! d s))
(define/p (pango_font_description_get_family d) (desc-family d))
(define/p (pango_font_description_set_style d s) (set-desc-style! d s))
(define/p (pango_font_description_set_weight d w) (set-desc-weight! d w))
(define/p (pango_font_description_set_size d s)
  (set-desc-size! d s)
  (set-desc-absolute?! d #f))
(define/p (pango_font_description_set_absolute_size d s)
  (set-desc-size! d s)
  (set-desc-absolute?! d #t))

(define (desc->string d)
  (string-join
   (filter values
           (list (desc-family d)
                 (weight-name (desc-weight d))
                 (cond
                   [(= (desc-style d) PANGO_STYLE_ITALIC) "Italic"]
                   [(= (desc-style d) PANGO_STYLE_OBLIQUE) "Oblique"]
                   [else #f])
                 (and (desc-size d)
                      (format "~a~a" (/ (desc-size d) (exact->inexact PANGO_SCALE))
                              (if (desc-absolute? d) "px" "")))))
   " "))

(define pango_font_description_to_string/ptr
  ((allocator g_free)
   (lambda (d)
     (define s (string->bytes/utf-8 (desc->string d)))
     (define p (malloc (add1 (bytes-length s)) 'atomic-interior))
     (memcpy p s (bytes-length s))
     (ptr-set! p _byte (bytes-length s) 0)
     p)))
(define (pango_font_description_to_string d) (desc->string d))
(provide pango_font_description_to_string/ptr pango_font_description_to_string)

;; pixel size of a description
(define (desc-pixel-size d)
  (define sz (or (desc-size d) (* 12 PANGO_SCALE)))
  (if (desc-absolute? d)
      (/ sz (exact->inexact PANGO_SCALE))
      (* (/ sz (exact->inexact PANGO_SCALE)) (/ 96.0 72.0))))

;; ------------------------------------------------------------------------
;; Contexts

(struct context (ptr [fontmap #:mutable] [matrix #:mutable] [options #:mutable])
  #:property prop:cpointer 0)

(define (new-context) (context (make-handle 'PangoContext) the-fontmap identity-m #f))

(define pango_context_new ((allocator g_object_unref) new-context))
(provide pango_context_new)
(define/p (pango_font_map_create_context fm)
  (define c (new-context))
  (set-context-fontmap! c fm)
  c)
(define/p (pango_context_get_font_map c) (context-fontmap c))
(define/p (pango_context_set_font_map c fm) (set-context-fontmap! c fm))
(define/p (pango_cairo_update_context cr c)
  (define m (cr-ctm cr))
  ;; only the linear part matters for fonts
  (set-context-matrix! c (vector (vector-ref m 0) (vector-ref m 1) (vector-ref m 2) (vector-ref m 3) 0.0 0.0)))
(define/p (pango_cairo_create_context cr)
  (define c (new-context))
  (pango_cairo_update_context cr c)
  c)
(define/p (pango_cairo_context_get_font_options c) (context-options c))
(define/p (pango_cairo_context_set_font_options c o)
  (define fo (new-font-options))
  (when o (cairo_font_options_copy fo o))
  (set-context-options! c fo))

(define (context-aa? c)
  (define o (context-options c))
  (not (and o (= (font-options-antialias o) CAIRO_ANTIALIAS_NONE))))
(define (context-hinted? c)
  (define o (context-options c))
  (not (and o (= (font-options-hint-metrics o) CAIRO_HINT_METRICS_OFF))))

(define (matrix-y-scale m)
  (let ([s (sqrt (+ (* (vector-ref m 2) (vector-ref m 2)) (* (vector-ref m 3) (vector-ref m 3))))])
    (if (zero? s) 1.0 s)))

(define (desc->pfont c d [rec #f])
  (get-pfont (or rec (resolve-typeface (desc-family d) (desc-weight d) (desc-style d)))
             (desc-pixel-size d)
             (context-aa? c)
             (context-hinted? c)))

(define/p (pango_language_get_default) #f)

;; A font as returned by pango_font_map_load_font remembers the context's vertical scale:
;; like Pango (1.42 on Mac OS, >= 1.50.3 elsewhere) its metrics' ascent and descent are
;; divided by that scale, which racket/draw's `get-font-metric` compensates for.
(struct loaded-font (ptr pf x-scale y-scale) #:property prop:cpointer 0)

(define/p (pango_font_map_load_font fm c d)
  (define m (context-matrix c))
  (loaded-font (make-handle 'PangoFont) (desc->pfont c d)
               (case (system-type)
                 [(macosx windows) 1.0]
                 [else (matrix-x-scale m)])
               (if (eq? (system-type) 'windows) 1.0 (matrix-y-scale m))))

(define (matrix-x-scale m)
  (let ([s (sqrt (+ (* (vector-ref m 0) (vector-ref m 0)) (* (vector-ref m 1) (vector-ref m 1))))])
    (if (zero? s) 1.0 s)))

;; ------------------------------------------------------------------------
;; Metrics and coverage

(struct metrics (ptr ascent descent width) #:property prop:cpointer 0)

(define sample-string "The quick brown fox jumps over the lazy dog.")

(define pango_font_metrics_unref ((deallocator) (lambda (m) (void))))
(define pango_font_get_metrics
  ((allocator pango_font_metrics_unref)
   (lambda (f lang)
     (define pf (->pfont f))
     (define glyphs (for/list ([ch (in-string sample-string)])
                      (typeface-glyph (tfrec-tf (pfont-rec pf)) (char->integer ch))))
     (define xs (if (loaded-font? f) (loaded-font-x-scale f) 1.0))
     (define ys (if (loaded-font? f) (loaded-font-y-scale f) 1.0))
     (define w (for/sum ([a (in-list (glyph-advances pf glyphs))]) (device-round-advance a xs)))
     (metrics (make-handle 'PangoFontMetrics)
              (inexact->exact (round (/ (* PANGO_SCALE (device-round-extent (pfont-ascent pf) ys (pfont-hinted? pf))) ys)))
              (inexact->exact (round (/ (* PANGO_SCALE (device-round-extent (pfont-descent pf) ys (pfont-hinted? pf))) ys)))
              (inexact->exact (round (/ (* PANGO_SCALE w (if (loaded-font? f) (loaded-font-x-scale f) 1.0))
                                        (string-length sample-string))))))))
(provide pango_font_metrics_unref pango_font_get_metrics)
(define/p (pango_font_metrics_get_approximate_char_width m) (metrics-width m))
(define/p (pango_font_metrics_get_ascent m) (metrics-ascent m))
(define/p (pango_font_metrics_get_descent m) (metrics-descent m))

(struct coverage (ptr font) #:property prop:cpointer 0)
(define pango_coverage_unref ((deallocator) (lambda (c) (void))))
(define pango_font_get_coverage
  ((allocator pango_coverage_unref)
   (lambda (f lang) (coverage (make-handle 'PangoCoverage) (->pfont f)))))
(provide pango_coverage_unref pango_font_get_coverage)
(define/p (pango_coverage_get cov ch)
  (if (zero? (sk_typeface_unichar_to_glyph (tfrec-tf (pfont-rec (coverage-font cov))) ch)) 0 3))

;; ------------------------------------------------------------------------
;; Attributes

(struct attribute (ptr kind value) #:property prop:cpointer 0)
(struct attr-list (ptr [attrs #:mutable]) #:property prop:cpointer 0)

(define pango_attribute_destroy ((deallocator) (lambda (a) (void))))
(define pango_attr_list_unref ((deallocator) (lambda (l) (void))))
(define pango_attr_list_new
  ((allocator pango_attr_list_unref) (lambda () (attr-list (make-handle 'PangoAttrList) '()))))
(define pango_attr_list_insert
  ((deallocator cadr)
   (lambda (l a) (set-attr-list-attrs! l (append (attr-list-attrs l) (list a))))))
(define-syntax-rule (define-attr name kind (arg ...) value)
  (begin
    (define name ((allocator pango_attribute_destroy)
                  (lambda (arg ...) (attribute (make-handle 'PangoAttribute) kind value))))
    (provide name)))
(define-attr pango_attr_underline_new 'underline (u) u)
(define-attr pango_attr_fallback_new 'fallback (on?) on?)
(define-attr pango_attr_font_features_new 'features (s) s)
(define-attr pango_attr_foreground_new 'foreground (r g b) (vector r g b))
(define-attr pango_attr_foreground_alpha_new 'foreground-alpha (a) a)
(provide pango_attribute_destroy pango_attr_list_unref pango_attr_list_new pango_attr_list_insert)

(define (attrs-ref l kind default)
  (if l
      (for/fold ([v default]) ([a (in-list (attr-list-attrs l))])
        (if (eq? (attribute-kind a) kind) (attribute-value a) v))
      default))

;; ------------------------------------------------------------------------
;; Layouts
;;
;; A computed layout is a list of runs; each run is a sequence of consecutive characters
;; that use the same font. Runs carry C memory in Pango's layout (PangoGlyphItem etc.),
;; which the layout keeps alive; racket/draw reads it directly.

(struct run (font glyphs advances glyph-item start end))  ; glyphs/advances: vectors
(struct computed (runs width ascent descent unknown keep))

(struct layout (ptr context [desc #:mutable] [attrs #:mutable] [text #:mutable]
                    [computed #:mutable] [matrix #:mutable])
  #:property prop:cpointer 0)

(define (new-layout c)
  (layout (make-handle 'PangoLayout) c #f #f "" #f #f))

(define pango_layout_new ((allocator g_object_unref) new-layout))
(define pango_cairo_create_layout
  ((allocator g_object_unref)
   (lambda (cr) (new-layout (pango_cairo_create_context cr)))))
(provide pango_layout_new pango_cairo_create_layout)

(define (invalidate! l) (set-layout-computed! l #f))

(define/p (pango_cairo_update_layout cr l)
  (pango_cairo_update_context cr (layout-context l))
  (invalidate! l))
(define/p (pango_layout_set_text l s)
  (unless (equal? s (layout-text l))
    (set-layout-text! l (string->immutable-string s))
    (invalidate! l)))
(define/p (pango_layout_set_font_description l d)
  ;; Pango copies the description
  (define d2 (new-desc))
  (set-desc-family! d2 (desc-family d))
  (set-desc-style! d2 (desc-style d))
  (set-desc-weight! d2 (desc-weight d))
  (set-desc-size! d2 (desc-size d))
  (set-desc-absolute?! d2 (desc-absolute? d))
  (set-layout-desc! l d2)
  (invalidate! l))
(define/p (pango_layout_set_attributes l a)
  (set-layout-attrs! l a)
  (invalidate! l))
(define/p (pango_layout_get_context l) (layout-context l))
(define/p (pango_layout_get_spacing l) 0)

(define (layout-font l)
  (desc->pfont (layout-context l) (or (layout-desc l) default-desc)))
(define default-desc (let ([d (new-desc)]) (set-desc-family! d "Sans") (set-desc-size! d (* 12 1024)) d))

(define (zero-width-char? ch)
  (or (< ch 32) (= ch 127) (<= #x200B ch #x200F) (= ch #xFEFF) (<= #xFE00 ch #xFE0F)))

(define layout-results (make-hash))   ; (vector text pfont x-scale y-scale) -> computed
(define (compute! l)
  (or (layout-computed l)
      (let* ([base (layout-font l)]
             [m (context-matrix (layout-context l))]
             [key (and layout-cache?
                       (< (string-length (layout-text l)) 200)
                       (vector (layout-text l) base
                               (if m (matrix-x-scale m) 1.0) (if m (matrix-y-scale m) 1.0)))]
             [r (or (and key (hash-ref layout-results key #f))
                    (compute-layout l))])
        (when (and key (not (hash-ref layout-results key #f)))
          (when (> (hash-count layout-results) 2000) (hash-clear! layout-results))
          (hash-set! layout-results key r))
        (set-layout-computed! l r)
        r)))

(define (compute-layout l)
  (or #f
      (let* ([c (layout-context l)]
             [base (layout-font l)]
             [base-rec (pfont-rec base)]
             [text (layout-text l)]
             [len (string-length text)])
        ;; assign a font and glyph to each character
        (define-values (fonts glyphs unknown)
          (for/fold ([fonts '()] [glyphs '()] [unknown 0]
                     #:result (values (reverse fonts) (reverse glyphs) unknown))
                    ([chr (in-string text)])
            (define ch (char->integer chr))
            (define g (typeface-glyph (tfrec-tf base-rec) ch))
            (cond
              [(positive? g) (values (cons base fonts) (cons g glyphs) unknown)]
              [(zero-width-char? ch) (values (cons base fonts) (cons PANGO_GLYPH_EMPTY glyphs) unknown)]
              [else
               (define fb (fallback-typeface base-rec ch))
               (if fb
                   (values (cons (get-pfont fb (pfont-size base) (pfont-aa? base) (pfont-hinted? base)) fonts)
                           (cons (typeface-glyph (tfrec-tf fb) ch) glyphs)
                           unknown)
                   (values (cons base fonts) (cons (bitwise-ior PANGO_GLYPH_UNKNOWN_FLAG ch) glyphs)
                           (add1 unknown)))])))
        ;; group into runs
        (define groups
          (let loop ([fs fonts] [gs glyphs] [i 0] [acc '()])
            (cond
              [(null? fs) (reverse acc)]
              [else
               (define f (car fs))
               (let inner ([fs fs] [gs gs] [j i] [cur '()])
                 (if (and (pair? fs) (eq? (car fs) f))
                     (inner (cdr fs) (cdr gs) (add1 j) (cons (car gs) cur))
                     (loop fs gs j (cons (list f (reverse cur) i j) acc))))])))
        (define keep '())
        (define (keep! v) (set! keep (cons v keep)) v)
        (define ctx-xs (let ([m (context-matrix c)]) (if m (matrix-x-scale m) 1.0)))
        (define ctx-ys (let ([m (context-matrix c)]) (if m (matrix-y-scale m) 1.0)))
        (define runs
          (for/list ([grp (in-list groups)])
            (define f (car grp))
            (define gl (cadr grp))
            (define start (caddr grp))
            (define end (cadddr grp))
            (define real-glyphs (for/list ([g (in-list gl)])
                                  (cond
                                    [(= g PANGO_GLYPH_EMPTY) 0]
                                    [(positive? (bitwise-and g PANGO_GLYPH_UNKNOWN_FLAG)) 0]
                                    [else g])))
            (define advs (for/list ([g (in-list gl)] [a (in-list (glyph-advances f real-glyphs))])
                           (if (= g PANGO_GLYPH_EMPTY) 0.0 (device-round-advance a ctx-xs))))
            (define n (length gl))
            ;; C memory
            (define infos (keep! (malloc (max 1 (* n (ctype-sizeof _PangoGlyphInfo))) 'atomic-interior)))
            (define clusters (keep! (malloc (max 1 (* n (ctype-sizeof _int))) 'atomic-interior)))
            (for ([g (in-list gl)] [a (in-list advs)] [i (in-naturals)])
              (define p (ptr-add infos (* i (ctype-sizeof _PangoGlyphInfo))))
              (ptr-set! p _uint32 0 g)
              (ptr-set! p _uint32 1 (inexact->exact (round (* PANGO_SCALE a))))
              (ptr-set! p _uint32 2 0)
              (ptr-set! p _uint32 3 0)
              (ptr-set! p _uint 4 1)
              (ptr-set! clusters _int i (string-utf-8-offset text start (+ start i))))
            (define gs (keep! (malloc _PangoGlyphString 'atomic-interior)))
            (cpointer-push-tag! gs 'PangoGlyphString)
            (set-PangoGlyphString-num_glyphs! gs n)
            (set-PangoGlyphString-glyphs! gs infos)
            (set-PangoGlyphString-log_clusters! gs clusters)
            (define item (keep! (malloc _PangoItem 'atomic-interior)))
            (memset item 0 (ctype-sizeof _PangoItem))
            (cpointer-push-tag! item 'PangoItem)
            (set-PangoItem-offset! item (string-utf-8-offset text 0 start))
            (set-PangoItem-length! item (string-utf-8-offset text start end))
            (set-PangoItem-num_chars! item n)
            (set-PangoItem-font! item (pfont-ptr f))
            (define gi (keep! (malloc _PangoGlyphItem 'atomic-interior)))
            (cpointer-push-tag! gi 'PangoGlyphItem)
            (set-PangoGlyphItem-item! gi item)
            (set-PangoGlyphItem-glyphs! gi gs)
            (run f (list->vector gl) (list->vector advs) gi start end)))
        (define width (for*/sum ([r (in-list runs)] [a (in-vector (run-advances r))])
                        (/ (round (* PANGO_SCALE a)) (exact->inexact PANGO_SCALE))))
        (define fonts-used (if (null? runs) (list base) (map run-font runs)))
        (define asc (for/fold ([m 0.0]) ([f (in-list fonts-used)])
                      (max m (device-round-extent (pfont-ascent f) ctx-ys (pfont-hinted? f)))))
        (define dsc (for/fold ([m 0.0]) ([f (in-list fonts-used)])
                      (max m (device-round-extent (pfont-descent f) ctx-ys (pfont-hinted? f)))))
        (computed runs width asc dsc unknown keep))))

(define (string-utf-8-offset s start end)
  (for/sum ([ch (in-string s start end)]) (char-utf-8-length ch)))

(define (pango-units v) (inexact->exact (round (* PANGO_SCALE v))))

(define/p (pango_layout_get_unknown_glyphs_count l) (computed-unknown (compute! l)))

(define/p (pango_layout_get_extents l ink logical)
  (define r (compute! l))
  (define asc (pango-units (computed-ascent r)))
  (define dsc (pango-units (computed-descent r)))
  (define w (pango-units (computed-width r)))
  (when logical
    (define p (cast logical _pointer _PangoRectangle-pointer))
    (set-PangoRectangle-x! p 0)
    (set-PangoRectangle-y! p 0)
    (set-PangoRectangle-width! p w)
    (set-PangoRectangle-height! p (+ asc dsc)))
  (when ink
    (define p (cast ink _pointer _PangoRectangle-pointer))
    (set-PangoRectangle-x! p 0)
    (set-PangoRectangle-y! p 0)
    (set-PangoRectangle-width! p w)
    (set-PangoRectangle-height! p (+ asc dsc))))

(define/p (pango_layout_get_baseline l)
  (pango-units (computed-ascent (compute! l))))

;; Lines: a layout has exactly one
(struct line (ptr layout) #:property prop:cpointer 0)
(define/p (pango_layout_get_line l i) (line (make-handle 'PangoLayoutLine) l))
(define/p (pango_layout_get_line_readonly l i) (pango_layout_get_line l i))

;; Iterators: runs, then the end-of-line position (no run), then done
(struct iter (ptr layout [index #:mutable]) #:property prop:cpointer 0)
(define pango_layout_iter_free ((deallocator) (lambda (it) (void))))
(define pango_layout_get_iter
  ((allocator pango_layout_iter_free)
   (lambda (l) (compute! l) (iter (make-handle 'PangoLayoutIter) l 0))))
(provide pango_layout_iter_free pango_layout_get_iter)
(define/p (pango_layout_iter_get_baseline it) (pango_layout_get_baseline (iter-layout it)))
(define/p (pango_layout_iter_next_run it)
  (define n (length (computed-runs (compute! (iter-layout it)))))
  (cond
    [(< (iter-index it) n) (set-iter-index! it (add1 (iter-index it))) #t]
    [else #f]))
(define/p (pango_layout_iter_get_run it)
  (define runs (computed-runs (compute! (iter-layout it))))
  (define i (iter-index it))
  (and (< i (length runs))
       (run-glyph-item (list-ref runs i))))
(define/p (pango_layout_iter_get_run_readonly it) (pango_layout_iter_get_run it))

;; ------------------------------------------------------------------------
;; Rendering

;; user-space origin of the current point
(define (current-user-point cr)
  (if (cr-has-cp? cr)
      (let ([inv (m-invert (cr-ctm cr))])
        (if inv
            (m-apply inv (cr-cp-x cr) (cr-cp-y cr))
            (values 0.0 0.0)))
      (values 0.0 0.0)))

;; Draws `n` glyphs on the baseline at user (x0, y0). `emit` is called with a procedure
;; `put!` that it must call exactly `n` times, in order, with a glyph id and that glyph's x
;; offset (a flonum, relative to x0); the glyphs go straight into the text blob's run.
(define (draw-glyph-run! cr pf n x0 y0 color emit)
  (when (positive? n)
    (define x0* (fl x0))
    (define y0* (fl y0))
    (define m (cr-ctm cr))
    ;; Like Cairo's image backend, put each glyph at a whole device pixel (floor) when
    ;; the transformation is axis-aligned; otherwise use the exact positions.
    (define sx (vector-ref m 0))
    (define sy (vector-ref m 3))
    (define ox (vector-ref m 4))
    (define oy (vector-ref m 5))
    (define snap? (and (fl= (vector-ref m 1) 0.0) (fl= (vector-ref m 2) 0.0)
                       (not (fl= sx 0.0)) (not (fl= sy 0.0))))
    (define-syntax-rule (snap v scale off)
      (fl/ (fl- (flfloor (fl+ (fl+ (fl* v scale) off) 1e-9)) off) scale))
    (define max-x 0.0)
    (call-with-user-canvas/offset
     cr
     (lambda (canvas paint dx dy)
       (when color (set-paint-color! cr paint color))
       (define builder (cr-text-builder cr))
       (define rb (cr-scratch-runbuffer cr))
       (define uy (if snap? (snap y0* sy oy) y0*))
       (sk_textblob_builder_alloc_run_pos_h builder (pfont-sk-font pf) n (fl+ uy dy) #f rb)
       (define gp (sk_runbuffer-glyphs rb))
       (define pp (sk_runbuffer-pos rb))
       (define i 0)
       (emit (lambda (g x)
               (when (< i n)
                 (define ux (fl+ x0* x))
                 (ptr-set! gp _uint16 i g)
                 (ptr-set! pp _float i (fl+ dx (if snap? (snap ux sx ox) ux)))
                 (set! max-x (flmax max-x x))
                 (set! i (add1 i)))))
       (define blob (sk_textblob_builder_make builder))
       (when blob
         (sk_canvas_draw_text_blob canvas blob 0.0 0.0 paint)
         (sk_textblob_unref blob))))
    (when (recording-target? cr)
      (define w (+ max-x (pfont-size pf)))
      (define-values (l t r b) (m-bbox (cr-ctm cr) x0* (fl (- y0* (pfont-ascent pf)))
                                       (fl (+ x0* w)) (fl (+ y0* (pfont-descent pf)))))
      (note-ink! cr l t r b))))

(define (fill-user-rect! cr x y w h color)
  (call-with-user-canvas
   cr
   (lambda (canvas paint)
     (when color (set-paint-color! cr paint color))
     (sk_canvas_draw_rect canvas (make-sk_rect (fl x) (fl y) (fl (+ x w)) (fl (+ y h))) paint))))

(define (foreground-color l)
  (define fg (attrs-ref (layout-attrs l) 'foreground #f))
  (define a (attrs-ref (layout-attrs l) 'foreground-alpha #f))
  (and (or fg a)
       (let ([fg (or fg (vector 0 0 0))])
         (bitwise-ior (arithmetic-shift (if a (quotient a 257) 255) 24)
                      (arithmetic-shift (quotient (vector-ref fg 0) 257) 16)
                      (arithmetic-shift (quotient (vector-ref fg 1) 257) 8)
                      (quotient (vector-ref fg 2) 257)))))

(define (visible-glyphs+xs glyphs advances)
  ;; drops empty/unknown glyphs (unknown ones draw the .notdef glyph 0)
  (let loop ([i 0] [x 0.0] [gs '()] [xs '()])
    (if (= i (vector-length glyphs))
        (values (reverse gs) (reverse xs) x)
        (let ([g (vector-ref glyphs i)]
              [a (vector-ref advances i)])
          (cond
            [(= g PANGO_GLYPH_EMPTY) (loop (add1 i) (+ x a) gs xs)]
            [(positive? (bitwise-and g PANGO_GLYPH_UNKNOWN_FLAG))
             (loop (add1 i) (+ x a) (cons 0 gs) (cons x xs))]
            [else (loop (add1 i) (+ x a) (cons g gs) (cons x xs))])))))

;; the number of glyphs that draw something (all but empty ones; unknown glyphs draw
;; the .notdef glyph 0)
(define (visible-count glyphs)
  (for/sum ([g (in-vector glyphs)]) (if (= g PANGO_GLYPH_EMPTY) 0 1)))

(define (show-line! cr l x0 y0)
  (define r (compute! l))
  (define color (foreground-color l))
  (define x-end
    (for/fold ([x (fl x0)]) ([rn (in-list (computed-runs r))])
      (define glyphs (run-glyphs rn))
      (define advances (run-advances rn))
      (draw-glyph-run! cr (run-font rn) (visible-count glyphs) x y0 color
                       (lambda (put!)
                         (for/fold ([gx 0.0]) ([g (in-vector glyphs)] [a (in-vector advances)])
                           (cond
                             [(= g PANGO_GLYPH_EMPTY) (void)]
                             [(positive? (bitwise-and g PANGO_GLYPH_UNKNOWN_FLAG)) (put! 0 gx)]
                             [else (put! g gx)])
                           (fl+ gx a))))
      (fl+ x (for/fold ([w 0.0]) ([a (in-vector advances)]) (fl+ w a)))))
  (define ul (attrs-ref (layout-attrs l) 'underline PANGO_UNDERLINE_NONE))
  (unless (= ul PANGO_UNDERLINE_NONE)
    (define f (layout-font l))
    (fill-user-rect! cr x0 (+ y0 (pfont-ul-pos f)) (- x-end x0) (pfont-ul-thick f) color)))

(define/p (pango_cairo_show_layout_line cr ln)
  (define-values (x y) (current-user-point cr))
  (show-line! cr (line-layout ln) x y))

(define/p (pango_cairo_show_layout cr l)
  ;; the layout's top-left corner is at the current point
  (define-values (x y) (current-user-point cr))
  (show-line! cr l x (+ y (computed-ascent (compute! l)))))

(define/p (pango_cairo_show_glyph_string cr f gs)
  (define pf (->pfont f))
  (when pf
    ;; read the glyph infos in place (dc.rkt's fast path for per-character drawing)
    (define n (PangoGlyphString-num_glyphs gs))
    (define infos (PangoGlyphString-glyphs gs))
    (define-syntax-rule (glyph-at i) (ptr-ref infos _uint32 'abs (* i glyph-info-size)))
    (define-syntax-rule (width-at i) (ptr-ref infos _int32 'abs (+ 4 (* i glyph-info-size))))
    (define-values (x0 y0) (current-user-point cr))
    (define visible (for/sum ([i (in-range n)]) (if (= (glyph-at i) PANGO_GLYPH_EMPTY) 0 1)))
    (draw-glyph-run! cr pf visible x0 y0 #f
                     (lambda (put!)
                       (for/fold ([x 0.0]) ([i (in-range n)])
                         (define g (glyph-at i))
                         (cond
                           [(= g PANGO_GLYPH_EMPTY) (void)]
                           [(positive? (bitwise-and g PANGO_GLYPH_UNKNOWN_FLAG)) (put! 0 x)]
                           [else (put! g x)])
                         (fl+ x (fl/ (->fl (width-at i)) pango-scale-fl)))))))

(define glyph-info-size (ctype-sizeof _PangoGlyphInfo))
(define pango-scale-fl (exact->inexact PANGO_SCALE))

(define/p (pango_cairo_layout_line_path cr ln)
  (define l (line-layout ln))
  (define r (compute! l))
  (define-values (x0 y0) (current-user-point cr))
  (define p (sk_path_new))
  (define x-end
    (for/fold ([x x0]) ([rn (in-list (computed-runs r))])
      (define-values (gs xs w) (visible-glyphs+xs (run-glyphs rn) (run-advances rn)))
      (define f (pfont-sk-font (run-font rn)))
      (for ([g (in-list gs)] [gx (in-list xs)])
        (sk_path_rewind p)
        (when (sk_font_get_path f g p)
          (append-user-sk-path! cr p (+ x gx) y0)))
      (+ x w)))
  (define ul (attrs-ref (layout-attrs l) 'underline PANGO_UNDERLINE_NONE))
  (unless (= ul PANGO_UNDERLINE_NONE)
    (define f (layout-font l))
    (sk_path_rewind p)
    (define ut (+ y0 (pfont-ul-pos f)))
    (sk_path_add_rect p (make-sk_rect (fl x0) (fl ut) (fl x-end) (fl (+ ut (pfont-ul-thick f)))) 0)
    (append-user-sk-path! cr p))
  (sk_path_delete p))

;; ------------------------------------------------------------------------
;; Windows-only functions

(define (not-available who)
  (lambda args
    (raise (exn:fail:unsupported
            (format "~a: not available in the Skia backend of racket/draw" who)
            (current-continuation-marks)))))
(define pango_win32_font_map_for_display (not-available 'pango_win32_font_map_for_display))
(define pango_win32_font_logfont (not-available 'pango_win32_font_logfont))
(define pango_win32_font_description_from_logfont (not-available 'pango_win32_font_description_from_logfont))
(define pango_win32_font_cache_unload (not-available 'pango_win32_font_cache_unload))
(define pango_win32_font_cache_load (not-available 'pango_win32_font_cache_load))
(define pango_win32_font_cache_new (not-available 'pango_win32_font_cache_new))
(provide pango_win32_font_map_for_display pango_win32_font_logfont
         pango_win32_font_description_from_logfont pango_win32_font_cache_unload
         pango_win32_font_cache_load pango_win32_font_cache_new)
