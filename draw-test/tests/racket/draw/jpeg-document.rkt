#lang racket/base
(require racket/class
         racket/draw
         racket/file
         net/base64
         rackunit)

;; Check that a bitmap loaded from a JPEG file with
;; `#:save-data-from-file? #t` is written to a document as the
;; original JPEG data, but without the file's metadata

(define plain (file->bytes (collection-file-path "wizard-image.jpg" "icons")))

(define (segment marker body)
  (bytes-append (bytes #xFF marker)
                (integer->integer-bytes (+ 2 (bytes-length body)) 2 #f #t)
                body))

(define (contains? bstr sub)
  (regexp-match? (byte-regexp (regexp-quote sub)) bstr))

;; The compressed image data is at the end of the file
(define image (subbytes plain (- (bytes-length plain) 5000)))

(define jpeg (bytes-append (subbytes plain 0 2)
                           (segment #xE1 #"Exif\0\0SECRET-LOCATION")
                           (segment #xFE #"SECRET-COMMENT")
                           (subbytes plain 2)))

(define (load #:save? [save? #t] #:kind [kind 'unknown/alpha] #:scale [scale 1.0] [bstr jpeg])
  (read-bitmap (open-input-bytes bstr) kind
               #:backing-scale scale
               #:save-data-from-file? save?))

(define (document bm [class pdf-dc%])
  (define o (open-output-bytes))
  (define dc
    (if (eq? class svg-dc%)
        (new svg-dc% [width 500] [height 500] [output o])
        (new class [interactive #f] [width 500] [height 500] [output o])))
  (send dc start-doc "test")
  (send dc start-page)
  (send dc draw-bitmap bm 10 10)
  (send dc end-page)
  (send dc end-doc)
  (get-output-bytes o))

(define (has-jpeg? bm) (contains? (document bm) image))

(for ([kind '(unknown unknown/alpha jpeg jpeg/alpha)])
  (check-true (has-jpeg? (load #:kind kind)) (format "~a" kind)))
(check-true (has-jpeg? (load #:scale 2.0)))

;; PostScript and SVG documents have the data in base 85 and base 64
(define (base85-decode bstr)
  (define o (open-output-bytes))
  (define (flush digits) ; most significant digit last
    (define n (length digits))
    (define v (for/fold ([v 0]) ([d (in-list (append (reverse digits)
                                                     (vector->list (make-vector (- 5 n) 84))))])
                (+ (* v 85) d)))
    (write-bytes (integer->integer-bytes v 4 #f #t) o 0 (sub1 n)))
  (define rest
    (for/fold ([digits '()]) ([b (in-bytes bstr)]
                              #:unless (memv b '(10 13 32)))
      (cond
        [(= b (char->integer #\z)) (write-bytes #"\0\0\0\0" o) digits]
        [else
         (define new-digits (cons (- b 33) digits))
         (cond
           [(= 5 (length new-digits)) (flush new-digits) '()]
           [else new-digits])])))
  (unless (null? rest) (flush rest))
  (get-output-bytes o))
(let ([m (regexp-match #rx#"DCTDecode.*?\ncairo_image\n(.*?)~>" (document (load) post-script-dc%))])
  (check-true (and m (contains? (base85-decode (cadr m)) image))))
(let ([m (regexp-match #rx#"data:image/jpeg;base64,([^\"]*)" (document (load) svg-dc%))])
  (check-true (and m (contains? (base64-decode (cadr m)) image))))

;; Only on request, and without the metadata
(check-false (has-jpeg? (load #:save? #f)))
(for ([class (list pdf-dc% post-script-dc% svg-dc%)])
  (check-false (contains? (document (load) class) #"SECRET")))
(check-equal? (vector-ref (send (load) get-data-from-file) 2) jpeg)

;; `load-file` replaces or removes the data
(let ([bm (make-object bitmap% 10 10)])
  (check-true (send bm load-file (open-input-bytes jpeg) 'jpeg #:save-data-from-file? #t))
  (check-true (has-jpeg? bm))
  (check-true (send bm load-file (open-input-bytes jpeg) 'jpeg))
  (check-false (has-jpeg? bm)))

;; A changed bitmap must not be written as the original image
(define (pixels bm)
  (define w (send bm get-width))
  (define h (send bm get-height))
  (define bstr (make-bytes (* 4 w h)))
  (send bm get-argb-pixels 0 0 w h bstr)
  bstr)
(for ([change! (list
                (lambda (bm)
                  (define dc (send bm make-dc))
                  (send dc draw-rectangle 0 0 10 10)
                  (send dc set-bitmap #f))
                (lambda (bm)
                  (define dc (send bm make-dc))
                  (send dc erase))
                (lambda (bm)
                  (send bm set-argb-pixels 0 0 1 1 (bytes 255 1 2 3))))])
  (for ([kind '(jpeg jpeg/alpha)])
    (define bm (load #:kind kind))
    (change! bm)
    (check-false (has-jpeg? bm))))

;; Using the bitmap in other ways still works, and drawing it on
;; another bitmap gives the same pixels
(let ([bm (load)]
      [ref (load #:save? #f)])
  (define (copy bm)
    (define to (make-bitmap (send bm get-width) (send bm get-height)))
    (send (send to make-dc) draw-bitmap bm 0 0)
    (pixels to))
  (check-equal? (copy bm) (copy ref))
  (check-true (has-jpeg? bm))
  (check-equal? (pixels bm) (pixels ref))
  (define o (open-output-bytes))
  (check-true (send (load) save-file o 'png)))

;; Setting only alphas changes the pixels of a bitmap without an alpha channel
(let ([bm (load #:kind 'jpeg)])
  (send bm set-argb-pixels 0 0 1 1 (bytes 5 1 2 3) #t)
  (check-false (has-jpeg? bm)))
