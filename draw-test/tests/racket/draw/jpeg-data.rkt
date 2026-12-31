#lang racket/base
(require racket/file
         racket/draw/private/jpeg-data
         rackunit)

;; Check how the content of a JPEG file is prepared for inclusion in a
;; document. See "jpeg-document.rkt" for writing documents.

(define plain (file->bytes (collection-file-path "wizard-image.jpg" "icons")))

(define (segment marker body)
  (bytes-append (bytes #xFF marker)
                (integer->integer-bytes (+ 2 (bytes-length body)) 2 #f #t)
                body))

(define (after-soi bstr . segments)
  (bytes-append (subbytes bstr 0 2) (apply bytes-append segments) (subbytes bstr 2)))

(define (contains? bstr sub)
  (regexp-match? (byte-regexp (regexp-quote sub)) bstr))

;; ----------------------------------------
;; Preparing the data

(define image (jpeg-image-data plain))
(define exif (segment #xE1 #"Exif\0\0SECRET-LOCATION"))
(define comment (segment #xFE #"SECRET-COMMENT"))
(define adobe (segment #xEE #"Adobe\0\144\0\0\0\0\1"))

(check-true (bytes? image))
(check-equal? (jpeg-image-data image) image)
(check-equal? (jpeg-image-data (after-soi plain exif comment)) image)
(check-equal? (jpeg-image-data (bytes-append plain #"SECRET-TRAILER")) image)
(check-true (contains? (jpeg-image-data (after-soi plain adobe)) adobe))

(check-false (jpeg-image-data #""))
(check-false (jpeg-image-data #"\377\330"))
(check-false (jpeg-image-data #"\211PNG\r\n\32\n"))
(check-false (jpeg-image-data (subbytes image 0 (- (bytes-length image) 2))))
(for ([i (in-range 0 700)])
  (check-false (jpeg-image-data (subbytes image 0 i))))

;; A frame header is checked without looking at the rest
(define (with-frame marker precision ids . segments)
  (bytes-append
   #"\377\330"
   (apply bytes-append segments)
   (segment marker (apply bytes-append
                          (bytes precision 0 1 0 1 (bytes-length ids))
                          (for/list ([id (in-bytes ids)]) (bytes id #x11 0))))
   (segment #xDA #"")
   #"\1\377\0\2\377\320\3\377\331"))
(for ([marker '(#xC0 #xC1 #xC2)])
  (check-true (bytes? (jpeg-image-data (with-frame marker 8 #"\1")))))
(check-true (bytes? (jpeg-image-data (with-frame #xC0 8 #"\1\2\3"))))
(check-false (jpeg-image-data (with-frame #xC0 8 #"\1\2\3\4")) "CMYK")
(check-false (jpeg-image-data (with-frame #xC9 8 #"\1\2\3")) "arithmetic coding")
(check-false (jpeg-image-data (with-frame #xC1 12 #"\1\2\3")) "12-bit samples")
(check-false (jpeg-image-data (with-frame #xC0 8 #"RGB")) "RGB without Adobe marker")
(check-true (bytes? (jpeg-image-data (with-frame #xC0 8 #"RGB" adobe))))
