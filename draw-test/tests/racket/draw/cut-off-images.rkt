#lang racket/base
(require racket/class
         racket/draw
         racket/file
         rackunit)

;; Check reading JPEG and PNG files that end early

(define jpeg (file->bytes (collection-file-path "wizard-image.jpg" "icons")))
(define jpeg-len (bytes-length jpeg))
(define whole (read-bitmap (open-input-bytes jpeg)))
(define w (send whole get-width))
(define h (send whole get-height))

(define png
  (let ([o (open-output-bytes)])
    (send whole save-file o 'png)
    (get-output-bytes o)))

(define (read-cut content len [kind 'unknown/alpha])
  (read-bitmap (open-input-bytes (subbytes content 0 len)) kind))

(define (pixels bm rows)
  (define bstr (make-bytes (* 4 w rows)))
  (send bm get-argb-pixels 0 0 w rows bstr)
  bstr)

;; Without only its end marker, a JPEG image is complete
(check-equal? (pixels (read-cut jpeg (- jpeg-len 2)) h)
              (pixels whole h))

;; Otherwise, the part before the cut is there
(let ([half (read-cut jpeg (quotient jpeg-len 2))])
  (check-equal? (send half get-width) w)
  (check-equal? (send half get-height) h)
  (check-equal? (pixels half (quotient h 5)) (pixels whole (quotient h 5)))
  (check-not-equal? (pixels half h) (pixels whole h)))

;; Without any image data, there is an error, but not an internal one
(for ([len '(0 2 3 20 200)])
  (check-exn (lambda (e) (and (exn:fail? e) (not (exn:fail:contract? e))))
             (lambda () (read-cut jpeg len 'jpeg))
             (format "JPEG, ~a bytes" len)))

;; A PNG image needs the whole file
(for ([len (list 8 20 40 (quotient (bytes-length png) 3) (- (bytes-length png) 13))])
  (check-exn #rx"unexpected end of file"
             (lambda () (read-cut png len 'png))
             (format "PNG, ~a bytes" len)))
(check-equal? (pixels (read-bitmap (open-input-bytes png)) h) (pixels whole h))

;; An error leaves nothing behind that breaks the next read
(check-equal? (pixels (read-bitmap (open-input-bytes jpeg)) h) (pixels whole h))
