#lang racket/base
;; Tests for racket/draw/unsafe/bidi (the Unicode Bidirectional Algorithm used by the Skia
;; backend). Fixed cases, then, when the system has ICU (libicuuc), a comparison of resolved
;; levels with ICU's on random strings over every bidi class. Set BIDI_RANDOM_COUNT to
;; change the number of random strings (default 20000).
(require rackunit
         ffi/unsafe
         racket/list
         racket/draw/unsafe/bidi)

(define (levels s [base 'auto])
  (define-values (para lv) (bidi-levels s base))
  (cons para (bytes->list lv)))

(define (visual s [base 'auto])
  (define-values (para lv) (bidi-levels s base))
  (define order (bidi-visual-order (for/vector ([l (in-bytes lv)]) l)))
  (list->string (for/list ([i (in-vector order)]) (string-ref s i))))

;; letters: a-z left-to-right; Hebrew alef..tav right-to-left
(define A #\u05D0) (define B #\u05D1) (define C #\u05D2)
(define (heb . cs) (list->string cs))

(test-case "classes"
  (check-eq? (bidi-class #\a) 'L)
  (check-eq? (bidi-class #\u05D0) 'R)
  (check-eq? (bidi-class #\u0627) 'AL)
  (check-eq? (bidi-class #\1) 'EN)
  (check-eq? (bidi-class #\u0661) 'AN)
  (check-eq? (bidi-class #\space) 'WS)
  (check-eq? (bidi-class #\u0300) 'NSM)
  (check-eq? (bidi-class #\u2067) 'RLI)
  (check-eq? (bidi-class #\U1F600) 'ON))

(test-case "left-to-right text"
  (check-equal? (levels "hello, world") (cons 0 (make-list 12 0)))
  (check-true (bidi-trivially-ltr? "plain ASCII")))

(test-case "right-to-left text"
  (define s (heb A B C))
  (check-equal? (levels s) '(1 1 1 1))
  (check-equal? (visual s) (heb C B A)))

(test-case "mixed, automatic direction"
  ;; first strong is L: paragraph 0, Hebrew word reversed in place
  (define s (string-append "ab " (heb A B C) " cd"))
  (check-equal? (car (levels s)) 0)
  (check-equal? (visual s) (string-append "ab " (heb C B A) " cd"))
  ;; first strong is R: paragraph 1, words in right-to-left order
  (define t (string-append (heb A B) " xy"))
  (check-equal? (levels t) '(1 1 1 1 2 2))
  (check-equal? (visual t) (string-append "xy " (heb B A))))

(test-case "numbers in right-to-left text keep their order"
  (define s (string-append (heb A) " 123 " (heb B)))
  (check-equal? (visual s) (string-append (heb B) " 123 " (heb A))))

(test-case "forced base direction"
  (check-equal? (car (levels "abc" 'rtl)) 1)
  (check-equal? (levels "abc" 'rtl) '(1 2 2 2))
  (check-equal? (visual "ab cd" 'rtl) "ab cd"))

(test-case "trailing whitespace takes the paragraph level (L1)"
  (check-equal? (levels (string-append "ab" (heb A) "  ") 'ltr) '(0 0 0 1 0 0)))

(test-case "brackets pair (N0)"
  ;; "AB(CD[&ef]!)gh" from UAX #9's N0 examples, RTL paragraph: brackets follow the
  ;; embedding direction because R context surrounds them
  (define s (string-append (heb A B) "(" (heb C) "[&ef]!)gh"))
  (define-values (para lv) (bidi-levels s 'rtl))
  (check-equal? (bytes-ref lv 2) 1)   ; ( is R
  (check-equal? (bytes-ref lv 11) 1)) ; ) is R

(test-case "visual order of runs"
  (check-equal? (vector->list (bidi-visual-order (vector 0 1 1 0))) '(0 2 1 3))
  (check-equal? (vector->list (bidi-visual-order (vector 1 2 2 1))) '(3 1 2 0))
  (check-equal? (vector->list (bidi-visual-order (vector))) '()))

;; ------------------------------------------------------------------------
;; Comparison with ICU

(define icu
  (or (for/or ([v (in-range 90 50 -1)])
        (define lib (ffi-lib "libicuuc" (list (number->string v)) #:fail (lambda () #f)))
        (and lib (get-ffi-obj (format "ubidi_open_~a" v) lib _fpointer (lambda () #f))
             (cons lib v)))
      #f))

(when icu
  (define lib (car icu))
  (define (icu-fn name type) (get-ffi-obj (format "~a_~a" name (cdr icu)) lib type))
  (define ubidi_openSized (icu-fn "ubidi_openSized" (_fun _int32 _int32 _pointer -> _pointer)))
  (define ubidi_setPara (icu-fn "ubidi_setPara"
                                (_fun _pointer _pointer _int32 _uint8 _pointer _pointer -> _void)))
  (define ubidi_getLevels (icu-fn "ubidi_getLevels" (_fun _pointer _pointer -> _pointer)))
  (define ubidi_close (icu-fn "ubidi_close" (_fun _pointer -> _void)))
  (define err (malloc 4 'raw))
  (define (icu-levels s base)
    (ptr-set! err _int32 0)
    (define n (string-length s))
    (define b (ubidi_openSized n 0 err))
    (define text (malloc (* 2 (max 1 n)) 'raw))
    (for ([c (in-string s)] [i (in-naturals)]) (ptr-set! text _uint16 i (char->integer c)))
    (ubidi_setPara b text n (case base [(ltr) 0] [(rtl) 1] [else #xFE]) #f err)
    (define lp (ubidi_getLevels b err))
    (define r (for/list ([i (in-range n)]) (ptr-ref lp _uint8 i)))
    (ubidi_close b)
    (free text)
    r)
  ;; one or more characters of each class (no paragraph separators: ICU would split the
  ;; text into paragraphs)
  (define pool
    (string->list
     (string-append "ab" "\u05D0\u05D1" "\u0627\u0628" "12" "+-" "$%" "\u0661\u0662" ",:"
                    "\u0300\u0301" "\u200B" "\t" "  " "!&" "()[]{}" "\u2329\u232A\u3008\u3009"
                    "\u202A\u202B\u202C\u202D\u202E" "\u2066\u2067\u2068\u2069")))
  (define removed '(RLE LRE RLO LRO PDF BN))
  (define count (string->number (or (getenv "BIDI_RANDOM_COUNT") "20000")))
  (define rng (make-pseudo-random-generator))
  (parameterize ([current-pseudo-random-generator rng]) (random-seed 7))
  (define failures
    (for*/fold ([fails '()]) ([k (in-range count)]
                              #:break (>= (length fails) 10))
      (define len (+ 1 (random 12 rng)))
      (define s (list->string (for/list ([i (in-range len)])
                                (list-ref pool (random (length pool) rng)))))
      (define base (vector-ref #(auto ltr rtl) (random 3 rng)))
      (define-values (para lv) (bidi-levels s base))
      (define want (icu-levels s base))
      (define same?
        (for/and ([c (in-string s)] [mine (in-bytes lv)] [theirs (in-list want)])
          (or (memq (bidi-class c) removed) (= mine theirs))))
      (if same? fails (cons (list s base (bytes->list lv) want) fails))))
  (test-case (format "agrees with ICU ~a on ~a random strings" (cdr icu) count)
    (for ([f (in-list (reverse failures))])
      (printf "mismatch: ~s ~a\n  mine ~a\n  icu  ~a\n"
              (for/list ([c (in-string (car f))]) (bidi-class c))
              (cadr f) (caddr f) (cadddr f)))
    (check-equal? (length failures) 0)))
