#lang racket/base
(require          ffi/unsafe
         openssl/libcrypto)

;; Shows whether faults that have an issue but no patch yet are there
;; on this system, and which OpenSSL Racket loads. Prints one row for each.

(define (row issue what result)
  (printf "| ~a | ~a | ~a |\n" issue what result))

(printf "| Issue | Check | Result |\n|---|---|---|\n")

(row 84 "OpenSSL that Racket loads"
     (if libcrypto
         ((get-ffi-obj 'OpenSSL_version libcrypto (_fun _int -> _string)) 0)
         "none"))
