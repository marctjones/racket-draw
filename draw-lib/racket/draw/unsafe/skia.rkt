#lang racket/base
;; Skia FFI for racket/draw's Skia backend: the subset of the SkiaSharp C API
;; (libSkiaSharp 3.119.4) that "cairo-skia.rkt" and "pango-skia.rkt" need.
;; Everything is an untyped `_pointer` on the C side; ownership is managed by the callers.
(require ffi/unsafe
         racket/runtime-path
         "skia-config.rkt")

(provide (protect-out (all-defined-out)))

;; ---------------------------------------------------------------- library lookup
(define-runtime-path here ".")

;; Where to look for a native library of the Skia backend, named by its base name
;; ("libSkiaSharp", "libHarfBuzzSharp"), in order.
(define (candidate-paths [base "libSkiaSharp"])
  (define exe (find-system-path 'exec-file))
  (define exe-dir
    (let ([p (if (relative-path? exe)
                 (let ([f (find-executable-path exe)]) (or f exe))
                 exe)])
      (let-values ([(base name dir?) (split-path (path->complete-path p))])
        (and (path? base) base))))
  (define names
    (list (string-append base (case (system-type)
                                [(macosx) ".dylib"]
                                [(windows) ".dll"]
                                [else ".so"]))))
  (append
   (if exe-dir
       (apply append
              (for/list ([n (in-list names)])
                ;; next to the executable; on Android the exec-file is the app's host library, so
                ;; this is the app's native library directory (lib/arm64-v8a in the APK)
                (list (build-path exe-dir n)
                      ;; iOS app bundle: <App>.app/Frameworks/libSkiaSharp.framework/libSkiaSharp
                      (build-path exe-dir "Frameworks" (string-append base ".framework") base)
                      (build-path exe-dir "Frameworks" n)
                      ;; macOS app bundle: Contents/MacOS/<exe> -> Contents/Frameworks
                      (build-path exe-dir 'up "Frameworks" (string-append base ".framework") base)
                      (build-path exe-dir 'up "Frameworks" n)
                      (build-path exe-dir 'up "lib" n))))
       '())
   ;; development tree: skiaracket/racket-draw/draw-lib/racket/draw/unsafe -> skiaracket/skia-natipkgs
   (list (build-path here 'up 'up 'up 'up 'up "skia-natipkgs"
                     (format "~a-~a"
                             (case (system-type) [(macosx) "macos"] [(windows) "windows"] [else "linux"])
                             (if (regexp-match? #rx"aarch64|arm64" (path->string (system-library-subpath #f)))
                                 "arm64"
                                 "x64"))
                     (car names)))))

(define skia-lib
  (let ([explicit (or (getenv "SKIA_LIB") (skia-lib-path))])
    (cond
      [explicit (ffi-lib explicit)]
      [else
       (or (for/or ([p (in-list (candidate-paths))])
             (and (file-exists? p) (ffi-lib p #:fail (lambda () #f))))
           ;; finally, the system's search path
           (ffi-lib "libSkiaSharp" #:fail (lambda ()
                                            (error 'racket/draw
                                                   "cannot find libSkiaSharp; set SKIA_LIB or `skia-lib-path`"))))])))

(define-syntax-rule (defsk name type)
  (define name (get-ffi-obj 'name skia-lib type)))
(define-syntax-rule (defsk* [name type] ...)
  (begin (defsk name type) ...))

;; ---------------------------------------------------------------- structs & enums
(define-cstruct _sk_rect ([left _float] [top _float] [right _float] [bottom _float])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_irect ([left _int32] [top _int32] [right _int32] [bottom _int32])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_point ([x _float] [y _float]))
(define-cstruct _sk_matrix ([scaleX _float] [skewX _float] [transX _float]
                            [skewY _float] [scaleY _float] [transY _float]
                            [persp0 _float] [persp1 _float] [persp2 _float])
  #:malloc-mode 'atomic-interior)
;; column-major 4x4 (SkM44 storage order), verified empirically
(define-cstruct _sk_matrix44 ([m00 _float] [m01 _float] [m02 _float] [m03 _float]
                              [m10 _float] [m11 _float] [m12 _float] [m13 _float]
                              [m20 _float] [m21 _float] [m22 _float] [m23 _float]
                              [m30 _float] [m31 _float] [m32 _float] [m33 _float])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_imageinfo ([colorspace _pointer] [width _int32] [height _int32]
                               [colortype _int] [alphatype _int])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_sampling_options ([max-aniso _int] [use-cubic _stdbool]
                                      [cubic-b _float] [cubic-c _float]
                                      [filter _int] [mipmap _int])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_fontmetrics ([flags _uint32] [top _float] [ascent _float] [descent _float]
                                 [bottom _float] [leading _float] [avg-char-width _float]
                                 [max-char-width _float] [xmin _float] [xmax _float]
                                 [xheight _float] [capheight _float]
                                 [underline-thickness _float] [underline-position _float]
                                 [strikeout-thickness _float] [strikeout-position _float])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_runbuffer ([glyphs _pointer] [pos _pointer] [utf8text _pointer] [clusters _pointer])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_pngencoder_options ([filter-flags _int] [zlib-level _int]
                                        [comments _pointer] [icc _pointer] [icc-desc _pointer])
  #:malloc-mode 'atomic-interior)
(define-cstruct _sk_jpegencoder_options ([quality _int] [downsample _int] [alpha-option _int]
                                         [xmp _pointer] [icc _pointer] [icc-desc _pointer])
  #:malloc-mode 'atomic-interior)

;; color types / alpha types
(define SK_COLORTYPE_ALPHA8 1)
(define SK_COLORTYPE_RGBA8888 4)
(define SK_COLORTYPE_BGRA8888 6)
(define SK_COLORTYPE_GRAY8 13)
(define SK_ALPHATYPE_OPAQUE 1)
(define SK_ALPHATYPE_PREMUL 2)
(define SK_ALPHATYPE_UNPREMUL 3)
;; paint
(define SK_PAINT_FILL 0)
(define SK_PAINT_STROKE 1)
;; path
(define SK_FILL_WINDING 0)
(define SK_FILL_EVENODD 1)
(define SK_VERB_MOVE 0)
(define SK_VERB_LINE 1)
(define SK_VERB_QUAD 2)
(define SK_VERB_CONIC 3)
(define SK_VERB_CUBIC 4)
(define SK_VERB_CLOSE 5)
(define SK_VERB_DONE 6)
;; clip
(define SK_CLIP_DIFFERENCE 0)
(define SK_CLIP_INTERSECT 1)
;; shader tiles
(define SK_TILE_CLAMP 0)
(define SK_TILE_REPEAT 1)
(define SK_TILE_MIRROR 2)
(define SK_TILE_DECAL 3)
;; filter
(define SK_FILTER_NEAREST 0)
(define SK_FILTER_LINEAR 1)
;; blend modes
(define SK_BLEND_CLEAR 0)
(define SK_BLEND_SRC 1)
(define SK_BLEND_DST 2)
(define SK_BLEND_SRCOVER 3)
(define SK_BLEND_DSTOVER 4)
(define SK_BLEND_SRCIN 5)
(define SK_BLEND_DSTIN 6)
(define SK_BLEND_SRCOUT 7)
(define SK_BLEND_DSTOUT 8)
(define SK_BLEND_SRCATOP 9)
(define SK_BLEND_DSTATOP 10)
(define SK_BLEND_XOR 11)
(define SK_BLEND_PLUS 12)
(define SK_BLEND_MODULATE 13)
(define SK_BLEND_SCREEN 14)
(define SK_BLEND_OVERLAY 15)
(define SK_BLEND_DARKEN 16)
(define SK_BLEND_LIGHTEN 17)
(define SK_BLEND_COLORDODGE 18)
(define SK_BLEND_COLORBURN 19)
(define SK_BLEND_HARDLIGHT 20)
(define SK_BLEND_SOFTLIGHT 21)
(define SK_BLEND_DIFFERENCE 22)
(define SK_BLEND_EXCLUSION 23)
(define SK_BLEND_MULTIPLY 24)
(define SK_BLEND_HUE 25)
(define SK_BLEND_SATURATION 26)
(define SK_BLEND_COLOR 27)
(define SK_BLEND_LUMINOSITY 28)
;; fonts
(define SK_EDGING_ALIAS 0)
(define SK_EDGING_ANTIALIAS 1)
(define SK_EDGING_SUBPIXEL 2)
(define SK_HINTING_NONE 0)
(define SK_HINTING_SLIGHT 1)
(define SK_HINTING_NORMAL 2)
(define SK_SLANT_UPRIGHT 0)
(define SK_SLANT_ITALIC 1)
(define SK_SLANT_OBLIQUE 2)
(define SK_TEXT_UTF8 0)
(define SK_TEXT_UTF32 2)
(define SK_TEXT_GLYPHID 3)
;; codecs
(define SK_FORMAT_JPEG 3)
(define SK_FORMAT_PNG 4)

;; ---------------------------------------------------------------- functions
(defsk*
  [sk_version_get_string (_fun -> _string)]
  [sk_version_get_milestone (_fun -> _int)]

  ;; surfaces
  [sk_surface_new_raster_direct (_fun _sk_imageinfo-pointer _pointer _size _pointer _pointer _pointer -> _pointer)]
  [sk_surface_get_canvas (_fun _pointer -> _pointer)]
  [sk_surface_unref (_fun _pointer -> _void)]

  ;; canvas
  [sk_canvas_save (_fun _pointer -> _int)]
  [sk_canvas_save_layer (_fun _pointer _sk_rect-pointer/null _pointer -> _int)]
  [sk_canvas_restore (_fun _pointer -> _void)]
  [sk_canvas_restore_to_count (_fun _pointer _int -> _void)]
  [sk_canvas_get_save_count (_fun _pointer -> _int)]
  [sk_canvas_clear (_fun _pointer _uint32 -> _void)]
  [sk_canvas_draw_path (_fun _pointer _pointer _pointer -> _void)]
  [sk_canvas_draw_paint (_fun _pointer _pointer -> _void)]
  [sk_canvas_draw_rect (_fun _pointer _sk_rect-pointer _pointer -> _void)]
  [sk_canvas_draw_image (_fun _pointer _pointer _float _float _sk_sampling_options-pointer _pointer -> _void)]
  [sk_canvas_draw_image_rect (_fun _pointer _pointer _sk_rect-pointer/null _sk_rect-pointer
                                   _sk_sampling_options-pointer _pointer -> _void)]
  [sk_canvas_draw_picture (_fun _pointer _pointer _sk_matrix-pointer/null _pointer -> _void)]
  [sk_canvas_draw_text_blob (_fun _pointer _pointer _float _float _pointer -> _void)]
  [sk_canvas_clip_path_with_operation (_fun _pointer _pointer _int _stdbool -> _void)]
  [sk_canvas_clip_rect_with_operation (_fun _pointer _sk_rect-pointer _int _stdbool -> _void)]
  [sk_canvas_reset_matrix (_fun _pointer -> _void)]
  [sk_canvas_set_matrix (_fun _pointer _sk_matrix44-pointer -> _void)]
  [sk_canvas_translate (_fun _pointer _float _float -> _void)]
  [sk_canvas_get_local_clip_bounds (_fun _pointer _sk_rect-pointer -> _stdbool)]
  [sk_canvas_get_device_clip_bounds (_fun _pointer _sk_irect-pointer -> _stdbool)]
  [sk_canvas_is_clip_empty (_fun _pointer -> _stdbool)]

  ;; paint
  [sk_paint_new (_fun -> _pointer)]
  [sk_paint_delete (_fun _pointer -> _void)]
  [sk_paint_reset (_fun _pointer -> _void)]
  [sk_paint_set_antialias (_fun _pointer _stdbool -> _void)]
  [sk_paint_set_color (_fun _pointer _uint32 -> _void)]
  [sk_paint_set_style (_fun _pointer _int -> _void)]
  [sk_paint_set_stroke_width (_fun _pointer _float -> _void)]
  [sk_paint_set_stroke_cap (_fun _pointer _int -> _void)]
  [sk_paint_set_stroke_join (_fun _pointer _int -> _void)]
  [sk_paint_set_stroke_miter (_fun _pointer _float -> _void)]
  [sk_paint_set_shader (_fun _pointer _pointer -> _void)]
  [sk_paint_set_path_effect (_fun _pointer _pointer -> _void)]
  [sk_paint_set_blendmode (_fun _pointer _int -> _void)]
  [sk_paint_get_fill_path (_fun _pointer _pointer _pointer _sk_rect-pointer/null _sk_matrix-pointer/null -> _stdbool)]

  ;; paths
  [sk_path_new (_fun -> _pointer)]
  [sk_path_delete (_fun _pointer -> _void)]
  [sk_path_clone (_fun _pointer -> _pointer)]
  [sk_path_reset (_fun _pointer -> _void)]
  [sk_path_rewind (_fun _pointer -> _void)]
  [sk_path_move_to (_fun _pointer _float _float -> _void)]
  [sk_path_line_to (_fun _pointer _float _float -> _void)]
  [sk_path_cubic_to (_fun _pointer _float _float _float _float _float _float -> _void)]
  [sk_path_close (_fun _pointer -> _void)]
  [sk_path_add_rect (_fun _pointer _sk_rect-pointer _int -> _void)]
  [sk_path_add_path (_fun _pointer _pointer _int -> _void)]
  [sk_path_set_filltype (_fun _pointer _int -> _void)]
  [sk_path_get_filltype (_fun _pointer -> _int)]
  [sk_path_transform (_fun _pointer _sk_matrix-pointer -> _void)]
  [sk_path_get_bounds (_fun _pointer _sk_rect-pointer -> _void)]
  [sk_path_compute_tight_bounds (_fun _pointer _sk_rect-pointer -> _void)]
  [sk_path_contains (_fun _pointer _float _float -> _stdbool)]
  [sk_path_is_rect (_fun _pointer _sk_rect-pointer/null _pointer _pointer -> _stdbool)]
  [sk_path_count_points (_fun _pointer -> _int)]
  [sk_path_create_rawiter (_fun _pointer -> _pointer)]
  [sk_path_rawiter_next (_fun _pointer _pointer -> _int)]
  [sk_path_rawiter_conic_weight (_fun _pointer -> _float)]
  [sk_path_rawiter_destroy (_fun _pointer -> _void)]
  [sk_path_effect_create_dash (_fun _pointer _int _float -> _pointer)]
  [sk_path_effect_unref (_fun _pointer -> _void)]

  ;; shaders
  [sk_shader_new_linear_gradient (_fun _pointer _pointer _pointer _int _int _sk_matrix-pointer/null -> _pointer)]
  [sk_shader_new_two_point_conical_gradient (_fun _sk_point-pointer _float _sk_point-pointer _float
                                                  _pointer _pointer _int _int _sk_matrix-pointer/null
                                                  -> _pointer)]
  [sk_shader_unref (_fun _pointer -> _void)]
  [sk_shader_new_color (_fun _uint32 -> _pointer)]
  [sk_shader_new_blend (_fun _int _pointer _pointer -> _pointer)]
  [sk_shader_with_local_matrix (_fun _pointer _sk_matrix-pointer -> _pointer)]
  [sk_image_make_shader (_fun _pointer _int _int _sk_sampling_options-pointer _sk_matrix-pointer/null -> _pointer)]
  [sk_picture_make_shader (_fun _pointer _int _int _int _sk_matrix-pointer/null _sk_rect-pointer/null -> _pointer)]

  ;; images & pixmaps
  [sk_pixmap_new_with_params (_fun _sk_imageinfo-pointer _pointer _size -> _pointer)]
  [sk_pixmap_destructor (_fun _pointer -> _void)]
  [sk_image_new_raster (_fun _pointer _pointer _pointer -> _pointer)]
  [sk_image_new_raster_copy (_fun _sk_imageinfo-pointer _pointer _size -> _pointer)]
  [sk_image_ref (_fun _pointer -> _void)]
  [sk_image_unref (_fun _pointer -> _void)]

  ;; pictures
  [sk_picture_recorder_new (_fun -> _pointer)]
  [sk_picture_recorder_delete (_fun _pointer -> _void)]
  [sk_picture_recorder_begin_recording (_fun _pointer _sk_rect-pointer -> _pointer)]
  [sk_picture_recorder_end_recording (_fun _pointer -> _pointer)]
  [sk_picture_unref (_fun _pointer -> _void)]
  [sk_picture_playback (_fun _pointer _pointer -> _void)]

  ;; data, codecs, encoders, streams
  [sk_data_new_with_copy (_fun _pointer _size -> _pointer)]
  [sk_data_unref (_fun _pointer -> _void)]
  [sk_data_get_data (_fun _pointer -> _pointer)]
  [sk_data_get_size (_fun _pointer -> _size)]
  [sk_codec_new_from_data (_fun _pointer -> _pointer)]
  [sk_codec_get_info (_fun _pointer _sk_imageinfo-pointer -> _void)]
  [sk_codec_get_pixels (_fun _pointer _sk_imageinfo-pointer _pointer _size _pointer -> _int)]
  [sk_codec_get_encoded_format (_fun _pointer -> _int)]
  [sk_codec_destroy (_fun _pointer -> _void)]
  [sk_dynamicmemorywstream_new (_fun -> _pointer)]
  [sk_dynamicmemorywstream_destroy (_fun _pointer -> _void)]
  [sk_dynamicmemorywstream_copy_to (_fun _pointer _pointer -> _void)]
  [sk_wstream_bytes_written (_fun _pointer -> _size)]
  [sk_pngencoder_encode (_fun _pointer _pointer _sk_pngencoder_options-pointer -> _stdbool)]
  [sk_jpegencoder_encode (_fun _pointer _pointer _sk_jpegencoder_options-pointer -> _stdbool)]
  [sk_document_create_pdf_from_stream (_fun _pointer -> _pointer)]
  [sk_document_begin_page (_fun _pointer _float _float _sk_rect-pointer/null -> _pointer)]
  [sk_document_end_page (_fun _pointer -> _void)]
  [sk_document_close (_fun _pointer -> _void)]
  [sk_document_unref (_fun _pointer -> _void)]

  ;; fonts
  [sk_fontmgr_ref_default (_fun -> _pointer)]
  [sk_fontmgr_match_family_style (_fun _pointer _string/utf-8 _pointer -> _pointer)]
  [sk_fontmgr_match_family_style_character (_fun _pointer _string/utf-8 _pointer _pointer _int _int32 -> _pointer)]
  [sk_fontmgr_count_families (_fun _pointer -> _int)]
  [sk_fontmgr_get_family_name (_fun _pointer _int _pointer -> _void)]
  [sk_fontmgr_create_styleset (_fun _pointer _int -> _pointer)]
  [sk_fontmgr_create_from_file (_fun _pointer _path _int -> _pointer)]
  [sk_fontstyleset_get_count (_fun _pointer -> _int)]
  [sk_fontstyleset_get_style (_fun _pointer _int _pointer _pointer -> _void)]
  [sk_fontstyleset_unref (_fun _pointer -> _void)]
  [sk_fontstyle_new (_fun _int _int _int -> _pointer)]
  [sk_fontstyle_delete (_fun _pointer -> _void)]
  [sk_fontstyle_get_weight (_fun _pointer -> _int)]
  [sk_fontstyle_get_slant (_fun _pointer -> _int)]
  [sk_string_new_empty (_fun -> _pointer)]
  [sk_string_get_c_str (_fun _pointer -> _bytes)]
  [sk_string_destructor (_fun _pointer -> _void)]
  [sk_typeface_create_from_file (_fun _path _int -> _pointer)]
  [sk_typeface_get_family_name (_fun _pointer -> _pointer)]
  [sk_typeface_get_font_weight (_fun _pointer -> _int)]
  [sk_typeface_get_font_slant (_fun _pointer -> _int)]
  [sk_typeface_is_fixed_pitch (_fun _pointer -> _stdbool)]
  [sk_typeface_unichar_to_glyph (_fun _pointer _int32 -> _uint16)]
  [sk_typeface_get_units_per_em (_fun _pointer -> _int)]
  [sk_typeface_get_table_size (_fun _pointer _uint32 -> _size)]
  [sk_typeface_get_table_data (_fun _pointer _uint32 _size _size _pointer -> _size)]
  [sk_typeface_unref (_fun _pointer -> _void)]
  [sk_font_new_with_values (_fun _pointer _float _float _float -> _pointer)]
  [sk_font_delete (_fun _pointer -> _void)]
  [sk_font_set_edging (_fun _pointer _int -> _void)]
  [sk_font_set_hinting (_fun _pointer _int -> _void)]
  [sk_font_set_subpixel (_fun _pointer _stdbool -> _void)]
  [sk_font_set_linear_metrics (_fun _pointer _stdbool -> _void)]
  [sk_font_set_baseline_snap (_fun _pointer _stdbool -> _void)]
  [sk_font_set_embolden (_fun _pointer _stdbool -> _void)]
  [sk_font_get_metrics (_fun _pointer _sk_fontmetrics-pointer -> _float)]
  [sk_font_get_widths_bounds (_fun _pointer _pointer _int _pointer _pointer _pointer -> _void)]
  [sk_font_unichars_to_glyphs (_fun _pointer _pointer _int _pointer -> _void)]
  [sk_font_get_path (_fun _pointer _uint16 _pointer -> _stdbool)]
  [sk_textblob_builder_new (_fun -> _pointer)]
  [sk_textblob_builder_delete (_fun _pointer -> _void)]
  [sk_textblob_builder_alloc_run_pos (_fun _pointer _pointer _int _sk_rect-pointer/null _sk_runbuffer-pointer -> _void)]
  [sk_textblob_builder_alloc_run_pos_h (_fun _pointer _pointer _int _float _sk_rect-pointer/null _sk_runbuffer-pointer -> _void)]
  [sk_textblob_builder_make (_fun _pointer -> _pointer)]
  [sk_textblob_unref (_fun _pointer -> _void)])

;; ---------------------------------------------------------------- GPU (Ganesh)
;; Looked up lazily: a libSkiaSharp built without GPU support simply has no GPU path.
(define-syntax-rule (defsk-optional* [name type] ...)
  (begin (define name (get-ffi-obj 'name skia-lib type (lambda () #f))) ...))
(defsk-optional*
  [gr_direct_context_make_metal (_fun _pointer _pointer -> _pointer)]
  [gr_direct_context_flush_and_submit (_fun _pointer _stdbool -> _void)]
  [gr_direct_context_flush (_fun _pointer -> _void)]
  [gr_direct_context_submit (_fun _pointer _stdbool -> _stdbool)]
  [gr_direct_context_is_abandoned (_fun _pointer -> _stdbool)]
  [gr_direct_context_get_resource_cache_usage (_fun _pointer _pointer _pointer -> _void)]
  [gr_direct_context_set_resource_cache_limit (_fun _pointer _size -> _void)]
  [gr_direct_context_purge_unlocked_resources (_fun _pointer _stdbool -> _void)]
  [gr_direct_context_free_gpu_resources (_fun _pointer -> _void)]
  [gr_recording_context_max_render_target_size (_fun _pointer -> _int)]
  ;; gr_mtl_textureinfo_t is one pointer (the MTLTexture)
  [gr_backendrendertarget_new_metal (_fun _int _int (_ptr i _pointer) -> _pointer)]
  [gr_backendrendertarget_delete (_fun _pointer -> _void)]
  ;; (context backend-render-target origin colortype colorspace props)
  [sk_surface_new_backend_render_target (_fun _pointer _pointer _int _int _pointer _pointer -> _pointer)]
  ;; (context budgeted? info samples origin props mips?)
  [sk_surface_new_render_target (_fun _pointer _stdbool _sk_imageinfo-pointer _int _int _pointer _stdbool -> _pointer)]
  [sk_surface_new_image_snapshot (_fun _pointer -> _pointer)]
  [sk_surface_draw (_fun _pointer _pointer _float _float _pointer -> _void)]
  [sk_surface_read_pixels (_fun _pointer _sk_imageinfo-pointer _pointer _size _int _int -> _stdbool)]
  [sk_image_is_texture_backed (_fun _pointer -> _stdbool)])
(define GR_SURFACE_ORIGIN_TOP_LEFT 0)

;; ---------------------------------------------------------------- helpers
(define (sk-string->string s)
  (define b (sk_string_get_c_str s))
  (bytes->string/utf-8 b #\?))
