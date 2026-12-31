#lang racket/base

;; Prepares the content of a JPEG file to be attached to a Cairo
;; surface, so that PDF, PostScript, and SVG output can include the
;; compressed image as-is.

(provide jpeg-image-data)

(define SOI #xD8)
(define EOI #xD9)
(define SOS #xDA)
(define COM #xFE)

;; bytes? -> (or/c bytes? #f)
;; Returns a JPEG stream with the same image as `bstr`, but without
;; metadata (such as Exif, which can include a location) and without
;; anything after the image. The result is #f if `bstr` is not a
;; well-formed JPEG stream or if it is one that a document viewer might
;; not show the same way that we decode it.
(define (jpeg-image-data bstr)
  (define len (bytes-length bstr))
  (define out (open-output-bytes))
  (define (byte-at i) (if (i . < . len) (bytes-ref bstr i) 0))
  (define (keep! start end) (write-bytes bstr out start end))

  ;; `pos` is where a marker is expected
  (define (segments pos frame? adobe?)
    (define marker (and (= #xFF (byte-at pos)) (byte-at (add1 pos))))
    (cond
      [(not marker) #f]
      ;; extra #xFF bytes are allowed before a marker:
      [(= marker #xFF) (segments (add1 pos) frame? adobe?)]
      [(= marker EOI)
       (keep! pos (+ pos 2))
       (and frame? (get-output-bytes out))]
      [((+ pos 4) . > . len) #f]
      [else
       (define size (integer-bytes->integer bstr #f #t (+ pos 2) (+ pos 4)))
       (define end (+ pos 2 size))
       (define body (+ pos 4))
       (cond
         [(or (size . < . 2) (end . > . len)) #f]
         [(= marker SOS)
          (define next (scan-end end))
          (and frame?
               next
               (begin
                 (keep! pos next)
                 (segments next frame? adobe?)))]
         [(frame-marker? marker)
          (and (not frame?)
               (supported-frame? marker body end adobe?)
               (begin
                 (keep! pos end)
                 (segments end #t adobe?)))]
         [(metadata? marker)
          (segments end frame? adobe?)]
         [else
          (keep! pos end)
          (segments end frame? (or adobe? (= marker #xEE)))])]))

  ;; Finds the marker that ends the entropy-coded data at `pos`
  (define (scan-end pos)
    (cond
      [((add1 pos) . >= . len) #f]
      [(not (= #xFF (bytes-ref bstr pos))) (scan-end (add1 pos))]
      [else
       (define next (bytes-ref bstr (add1 pos)))
       (cond
         [(or (= next 0) (<= #xD0 next #xD7)) (scan-end (+ pos 2))]
         [(= next #xFF) (scan-end (add1 pos))]
         [else pos])]))

  ;; Baseline, extended, or progressive with 8-bit samples; gray or
  ;; YCbCr, or RGB if an Adobe segment tells the viewer so
  (define (supported-frame? marker body end adobe?)
    (and (<= #xC0 marker #xC2)
         ((+ body 6) . <= . end)
         (= 8 (bytes-ref bstr body))
         (let ([components (bytes-ref bstr (+ body 5))])
           (case components
             [(1) #t]
             [(3) (and (= end (+ body 6 (* 3 components)))
                       (or adobe?
                           (not (and (= (char->integer #\R) (bytes-ref bstr (+ body 6)))
                                     (= (char->integer #\G) (bytes-ref bstr (+ body 9)))
                                     (= (char->integer #\B) (bytes-ref bstr (+ body 12)))))))]
             [else #f]))))

  (and (= #xFF (byte-at 0))
       (= SOI (byte-at 1))
       (begin
         (keep! 0 2)
         (segments 2 #f #f))))

;; SOF markers; the skipped ones are DHT, JPG, and DAC
(define (frame-marker? marker)
  (and (<= #xC0 marker #xCF)
       (not (memv marker '(#xC4 #xC8 #xCC)))))

;; Comments and application segments, except for APP0 (JFIF) and
;; APP14 (Adobe), which affect how the image is decoded
(define (metadata? marker)
  (or (= marker COM)
      (and (<= #xE0 marker #xEF)
           (not (memv marker '(#xE0 #xEE))))))
