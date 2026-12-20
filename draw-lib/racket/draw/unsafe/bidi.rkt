#lang racket/base
;; The Unicode Bidirectional Algorithm (UAX #9, revision for Unicode 15.1) for one line of
;; text, in Racket: resolved embedding levels (rules P2-P3, X1-X10, W1-W7, N0-N2, I1-I2, L1)
;; and the visual order of a line (L2). Mirroring (L4) is left to the shaper (HarfBuzz
;; mirrors in right-to-left runs). The whole string is one paragraph: a paragraph separator
;; gets the paragraph level, like a segment separator.
;;
;; The Skia backend of racket/draw uses it to order a layout's runs (Pango uses FriBidi for
;; the same job). The data comes from "bidi-data.rkt", generated from ICU by
;; "gen-bidi-data.py".
(require racket/fixnum
         "bidi-data.rkt")

(provide bidi-class
         bidi-levels
         bidi-visual-order
         bidi-trivially-ltr?
         bidi-unicode-version)

(define bidi-unicode-version unicode-version)

;; ------------------------------------------------------------------------
;; Character data

(define n-ranges (quotient (vector-length bidi-class-ranges) 3))

;; Bidi_Class of a character (a symbol: L R AL EN ES ET AN CS NSM BN B S WS ON
;; LRE LRO RLE RLO PDF LRI RLI FSI PDI)
(define (bidi-class ch)
  (define cp (if (char? ch) (char->integer ch) ch))
  (let loop ([lo 0] [hi n-ranges])
    (if (fx>= lo hi)
        'L
        (let* ([mid (fxquotient (fx+ lo hi) 2)]
               [i (fx* 3 mid)])
          (cond
            [(fx< cp (vector-ref bidi-class-ranges i)) (loop lo mid)]
            [(fx> cp (vector-ref bidi-class-ranges (fx+ i 1))) (loop (fx+ mid 1) hi)]
            [else (vector-ref bidi-class-ranges (fx+ i 2))])))))

;; code point -> (cons paired-code-point 'o-or-c)
(define brackets
  (let ([h (make-hasheqv)])
    (for ([i (in-range 0 (vector-length bidi-brackets) 3)])
      (hash-set! h (vector-ref bidi-brackets i)
                 (cons (vector-ref bidi-brackets (+ i 1)) (vector-ref bidi-brackets (+ i 2)))))
    h))

;; BD16 compares brackets up to canonical equivalence: U+2329/U+232A decompose to
;; U+3008/U+3009.
(define (canonical-bracket cp)
  (case cp
    [(#x2329) #x3008]
    [(#x232A) #x3009]
    [else cp]))

;; No character below U+0590 is right-to-left, Arabic-number or an explicit formatting
;; character, so a string of such characters in a left-to-right (or automatic) paragraph
;; has all levels 0.
(define (bidi-trivially-ltr? s [start 0] [end (string-length s)])
  (for/and ([c (in-string s start end)])
    (char<? c #\u0590)))

;; ------------------------------------------------------------------------
;; Levels

(define max-depth 125)

(define (strong? t) (memq t '(L R AL)))
(define (isolate-initiator? t) (memq t '(LRI RLI FSI)))
(define (removed-by-x9? t) (memq t '(RLE LRE RLO LRO PDF BN)))
(define (neutral-or-isolate? t) (memq t '(B S WS ON LRI RLI FSI PDI)))

;; P2-P3 over classes[from, to): the level of the first strong character, skipping
;; characters between an isolate initiator and its matching PDI; `default` if none.
(define (first-strong-level classes from to default)
  (let loop ([i from] [depth 0])
    (cond
      [(fx>= i to) default]
      [else
       (define t (vector-ref classes i))
       (cond
         [(isolate-initiator? t) (loop (fx+ i 1) (fx+ depth 1))]
         [(eq? t 'PDI) (if (fx> depth 0) (loop (fx+ i 1) (fx- depth 1)) (loop (fx+ i 1) depth))]
         [(fx> depth 0) (loop (fx+ i 1) depth)]
         [(eq? t 'L) 0]
         [(memq t '(R AL)) 1]
         [else (loop (fx+ i 1) depth)])])))

;; BD9: index of the PDI matching each isolate initiator (or #f), as a vector
(define (matching-pdis classes)
  (define n (vector-length classes))
  (define match (make-vector n #f))
  (let loop ([i 0] [open '()])
    (when (fx< i n)
      (define t (vector-ref classes i))
      (cond
        [(isolate-initiator? t) (loop (fx+ i 1) (cons i open))]
        [(and (eq? t 'PDI) (pair? open))
         (vector-set! match (car open) i)
         (loop (fx+ i 1) (cdr open))]
        [(eq? t 'B) (loop (fx+ i 1) '())]
        [else (loop (fx+ i 1) open)])))
  match)

;; bidi-levels : string (or/c 'auto 'ltr 'rtl) -> (values paragraph-level levels)
;; `levels` is a mutable bytes of resolved levels, one per character. Characters that X9
;; removes (embedding controls, BN) get the level of the character before them (the
;; paragraph level at the start), so that reordering keeps them with their neighbors.
(define (bidi-levels s [base 'auto])
  (define n (string-length s))
  (define classes (for/vector #:length n ([c (in-string s)]) (bidi-class c)))
  (define para
    (case base
      [(ltr) 0]
      [(rtl) 1]
      [else (first-strong-level classes 0 n 0)]))
  (cond
    [(and (fx= para 0) (bidi-trivially-ltr? s)) (values 0 (make-bytes n 0))]
    [else (values para (resolve classes s para))]))

(define (resolve classes s para)
  (define n (vector-length classes))
  (define types (vector-copy* classes))   ; working types, changed by the rules
  (define levels (make-bytes n para))
  (define pdi-of (matching-pdis classes))

  ;; ---- X1-X8: explicit levels and directions
  ;; stack entries: (vector level override isolate?) ; override: #f, 'L or 'R
  (let loop ([i 0]
             [stack (list (vector para #f #f))]
             [overflow-isolate 0]
             [overflow-embedding 0]
             [valid-isolate 0])
    (when (fx< i n)
      (define top (car stack))
      (define cur-level (vector-ref top 0))
      (define override (vector-ref top 1))
      (define t (vector-ref classes i))
      (define (next-level rtl?)
        (if rtl?
            (if (odd? cur-level) (fx+ cur-level 2) (fx+ cur-level 1))
            (if (odd? cur-level) (fx+ cur-level 1) (fx+ cur-level 2))))
      (define (apply-override!)
        (when override (vector-set! types i override)))
      (case t
        [(RLE LRE RLO LRO)
         (bytes-set! levels i cur-level)
         (define new-level (next-level (memq t '(RLE RLO))))
         (if (and (fx<= new-level max-depth) (fx= overflow-isolate 0) (fx= overflow-embedding 0))
             (loop (fx+ i 1)
                   (cons (vector new-level
                                 (case t [(RLO) 'R] [(LRO) 'L] [else #f])
                                 #f)
                         stack)
                   overflow-isolate overflow-embedding valid-isolate)
             (loop (fx+ i 1) stack overflow-isolate
                   (if (fx= overflow-isolate 0) (fx+ overflow-embedding 1) overflow-embedding)
                   valid-isolate))]
        [(RLI LRI FSI)
         (bytes-set! levels i cur-level)
         (apply-override!)
         (define rtl?
           (case t
             [(RLI) #t]
             [(LRI) #f]
             [else (fx= 1 (first-strong-level classes (fx+ i 1) (or (vector-ref pdi-of i) n) 0))]))
         (define new-level (next-level rtl?))
         (if (and (fx<= new-level max-depth) (fx= overflow-isolate 0) (fx= overflow-embedding 0))
             (loop (fx+ i 1) (cons (vector new-level #f #t) stack)
                   overflow-isolate overflow-embedding (fx+ valid-isolate 1))
             (loop (fx+ i 1) stack (fx+ overflow-isolate 1) overflow-embedding valid-isolate))]
        [(PDI)
         (cond
           [(fx> overflow-isolate 0)
            (bytes-set! levels i cur-level)
            (apply-override!)
            (loop (fx+ i 1) stack (fx- overflow-isolate 1) overflow-embedding valid-isolate)]
           [(fx= valid-isolate 0)
            (bytes-set! levels i cur-level)
            (apply-override!)
            (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)]
           [else
            (define popped
              (let pop ([st stack])
                (if (vector-ref (car st) 2) (cdr st) (pop (cdr st)))))
            (define ntop (car popped))
            (bytes-set! levels i (vector-ref ntop 0))
            (when (vector-ref ntop 1) (vector-set! types i (vector-ref ntop 1)))
            (loop (fx+ i 1) popped overflow-isolate 0 (fx- valid-isolate 1))])]
        [(PDF)
         (bytes-set! levels i cur-level)
         (cond
           [(fx> overflow-isolate 0) (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)]
           [(fx> overflow-embedding 0)
            (loop (fx+ i 1) stack overflow-isolate (fx- overflow-embedding 1) valid-isolate)]
           [(and (not (vector-ref top 2)) (pair? (cdr stack)))
            (loop (fx+ i 1) (cdr stack) overflow-isolate overflow-embedding valid-isolate)]
           [else (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)])]
        [(B)
         ;; one paragraph: a separator ends nothing, it just takes the paragraph level
         (bytes-set! levels i para)
         (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)]
        [(BN)
         (bytes-set! levels i cur-level)
         (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)]
        [else
         (bytes-set! levels i cur-level)
         (apply-override!)
         (loop (fx+ i 1) stack overflow-isolate overflow-embedding valid-isolate)])))

  ;; ---- X9: characters that take no part in the rest
  (define kept (for/list ([i (in-range n)]
                          #:unless (removed-by-x9? (vector-ref classes i)))
                 i))

  ;; ---- X10: level runs and isolating run sequences
  (define runs   ; list of lists of indices (in order), over kept characters
    (let loop ([is kept] [cur '()] [acc '()])
      (cond
        [(null? is) (reverse (if (null? cur) acc (cons (reverse cur) acc)))]
        [(or (null? cur) (fx= (bytes-ref levels (car is)) (bytes-ref levels (car cur))))
         (loop (cdr is) (cons (car is) cur) acc)]
        [else (loop (cdr is) (list (car is)) (cons (reverse cur) acc))])))
  (define run-starting-at (make-hasheqv))
  (for ([r (in-list runs)]) (hash-set! run-starting-at (car r) r))
  (define matched-pdi? (for/hasheqv ([p (in-vector pdi-of)] #:when p) (values p #t)))
  (define sequences
    (for/list ([r (in-list runs)]
               ;; a run that starts with a PDI matching some initiator continues a sequence
               #:unless (hash-ref matched-pdi? (car r) #f))
      (let loop ([r r] [acc '()])
        (define last-i (car (reverse r)))
        (define acc2 (append acc r))
        (define pdi (and (isolate-initiator? (vector-ref classes last-i)) (vector-ref pdi-of last-i)))
        (define next (and pdi (hash-ref run-starting-at pdi #f)))
        (if next (loop next acc2) acc2))))

  (define kept-vec (list->vector kept))
  (define kept-pos (make-hasheqv))   ; index -> position in kept-vec
  (for ([i (in-vector kept-vec)] [p (in-naturals)]) (hash-set! kept-pos i p))
  (define (kept-before i)            ; nearest kept index before i, or #f
    (define p (hash-ref kept-pos i))
    (and (fx> p 0) (vector-ref kept-vec (fx- p 1))))
  (define (kept-after i)
    (define p (hash-ref kept-pos i))
    (and (fx< (fx+ p 1) (vector-length kept-vec)) (vector-ref kept-vec (fx+ p 1))))

  (for ([seq (in-list sequences)])
    (resolve-sequence! (list->vector seq) classes types levels para s pdi-of
                       kept-before kept-after))

  ;; ---- L1: separators, and whitespace before them and at the end, get the paragraph level
  (let loop ([i (fx- n 1)] [trailing? #t])
    (when (fx>= i 0)
      (define t (vector-ref classes i))
      (cond
        [(memq t '(S B)) (bytes-set! levels i para) (loop (fx- i 1) #t)]
        [(and trailing? (or (memq t '(WS LRI RLI FSI PDI)) (removed-by-x9? t)))
         (bytes-set! levels i para)
         (loop (fx- i 1) #t)]
        [else (loop (fx- i 1) #f)])))

  ;; X9-removed characters (not already reset by L1) follow the character before them
  (for ([i (in-range n)])
    (when (and (removed-by-x9? (vector-ref classes i))
               (not (fx= (bytes-ref levels i) para)))
      (bytes-set! levels i (if (fx> i 0) (bytes-ref levels (fx- i 1)) para))))
  levels)

(define (vector-copy* v)
  (define w (make-vector (vector-length v)))
  (vector-copy! w 0 v)
  w)

;; W1-W7, N0-N2 and I1-I2 for one isolating run sequence. `seq` holds the indices of its
;; characters, in order.
(define (resolve-sequence! seq classes types levels para s pdi-of kept-before kept-after)
  (define m (vector-length seq))
  (define level (bytes-ref levels (vector-ref seq 0)))
  (define first-i (vector-ref seq 0))
  (define last-i (vector-ref seq (fx- m 1)))
  (define (dir-of lvl) (if (odd? lvl) 'R 'L))
  (define sos
    (dir-of (max level (let ([b (kept-before first-i)]) (if b (bytes-ref levels b) para)))))
  (define eos
    (dir-of (max level
                 (if (isolate-initiator? (vector-ref classes last-i))
                     para
                     (let ([a (kept-after last-i)]) (if a (bytes-ref levels a) para))))))
  (define-syntax-rule (T k) (vector-ref types (vector-ref seq k)))
  (define-syntax-rule (set-T! k v) (vector-set! types (vector-ref seq k) v))

  ;; W1: NSM takes the type of the character before it (ON after an isolate initiator/PDI)
  (for ([k (in-range m)])
    (when (eq? (T k) 'NSM)
      (set-T! k (if (fx= k 0)
                    sos
                    (let ([p (T (fx- k 1))])
                      (if (memq p '(LRI RLI FSI PDI)) 'ON p))))))
  ;; W2: EN after AL becomes AN; W3: AL becomes R
  (let loop ([k 0] [last-strong sos])
    (when (fx< k m)
      (define t (T k))
      (cond
        [(memq t '(L R AL)) (loop (fx+ k 1) t)]
        [(eq? t 'EN) (when (eq? last-strong 'AL) (set-T! k 'AN)) (loop (fx+ k 1) last-strong)]
        [else (loop (fx+ k 1) last-strong)])))
  (for ([k (in-range m)]) (when (eq? (T k) 'AL) (set-T! k 'R)))
  ;; W4: a single ES between ENs, or a single CS between two numbers of the same type
  (for ([k (in-range 1 (fx- m 1))])
    (define t (T k))
    (define a (T (fx- k 1)))
    (define b (T (fx+ k 1)))
    (cond
      [(and (eq? t 'ES) (eq? a 'EN) (eq? b 'EN)) (set-T! k 'EN)]
      [(and (eq? t 'CS) (eq? a 'EN) (eq? b 'EN)) (set-T! k 'EN)]
      [(and (eq? t 'CS) (eq? a 'AN) (eq? b 'AN)) (set-T! k 'AN)]))
  ;; W5: a sequence of ETs next to an EN becomes EN
  (let loop ([k 0])
    (when (fx< k m)
      (cond
        [(eq? (T k) 'ET)
         (define end (let e ([j k]) (if (and (fx< j m) (eq? (T j) 'ET)) (e (fx+ j 1)) j)))
         (when (or (and (fx> k 0) (eq? (T (fx- k 1)) 'EN))
                   (and (fx< end m) (eq? (T end) 'EN)))
           (for ([j (in-range k end)]) (set-T! j 'EN)))
         (loop end)]
        [else (loop (fx+ k 1))])))
  ;; W6: remaining separators and terminators become ON
  (for ([k (in-range m)]) (when (memq (T k) '(ES ET CS)) (set-T! k 'ON)))
  ;; W7: EN after L (or sos L) becomes L
  (let loop ([k 0] [last-strong sos])
    (when (fx< k m)
      (define t (T k))
      (cond
        [(memq t '(L R)) (loop (fx+ k 1) t)]
        [(eq? t 'EN) (when (eq? last-strong 'L) (set-T! k 'L)) (loop (fx+ k 1) last-strong)]
        [else (loop (fx+ k 1) last-strong)])))

  ;; N0: paired brackets
  (define e (dir-of level))
  (define (strong-dir t) (case t [(L) 'L] [(R EN AN) 'R] [else #f]))
  (define pairs
    ;; BD16, over characters whose current type is ON
    (let loop ([k 0] [stack '()] [depth 0] [pairs '()])
      (cond
        [(fx>= k m) (sort pairs < #:key car)]
        [else
         (define i (vector-ref seq k))
         (define cp (char->integer (string-ref s i)))
         (define br (and (eq? (T k) 'ON) (hash-ref brackets cp #f)))
         (cond
           [(not br) (loop (fx+ k 1) stack depth pairs)]
           [(eq? (cdr br) 'o)
            (if (fx>= depth 63)
                (sort pairs < #:key car)            ; overflow: stop (BD16)
                (loop (fx+ k 1) (cons (cons (canonical-bracket (car br)) k) stack)
                      (fx+ depth 1) pairs))]
           [else
            (define want (canonical-bracket cp))
            (let find ([st stack] [d depth])
              (cond
                [(null? st) (loop (fx+ k 1) stack depth pairs)]
                [(fx= (caar st) want)
                 (loop (fx+ k 1) (cdr st) (fx- d 1) (cons (cons (cdar st) k) pairs))]
                [else (find (cdr st) (fx- d 1))]))])])))
  (for ([pr (in-list pairs)])
    (define o (car pr))
    (define c (cdr pr))
    (define inside
      (for/fold ([found #f]) ([k (in-range (fx+ o 1) c)])
        (define d (strong-dir (T k)))
        (cond [(eq? d e) e]
              [(and d (not found)) d]
              [else found])))
    (define new
      (cond
        [(not inside) #f]
        [(eq? inside e) e]
        [else
         ;; N0 c: the strong context before the opening bracket
         (define before
           (let back ([k (fx- o 1)])
             (if (fx< k 0)
                 sos
                 (or (strong-dir (T k)) (back (fx- k 1))))))
         (if (eq? before inside) inside e)]))
    (when new
      (for ([k (in-list (list o c))])
        (set-T! k new)
        ;; NSMs after a bracket (W1 made them ON) follow it
        (let fol ([j (fx+ k 1)])
          (when (and (fx< j m) (eq? (vector-ref classes (vector-ref seq j)) 'NSM))
            (set-T! j new)
            (fol (fx+ j 1)))))))

  ;; N1-N2: sequences of neutrals
  (let loop ([k 0])
    (when (fx< k m)
      (cond
        [(neutral-or-isolate? (T k))
         (define end (let f ([j k]) (if (and (fx< j m) (neutral-or-isolate? (T j))) (f (fx+ j 1)) j)))
         (define before (if (fx= k 0) sos (strong-dir (T (fx- k 1)))))
         (define after (if (fx= end m) eos (strong-dir (T end))))
         (define dir (if (and before (eq? before after)) before e))
         (for ([j (in-range k end)]) (set-T! j dir))
         (loop end)]
        [else (loop (fx+ k 1))])))

  ;; I1-I2
  (for ([k (in-range m)])
    (define i (vector-ref seq k))
    (define t (T k))
    (define lv (bytes-ref levels i))
    (bytes-set! levels i
                (if (even? lv)
                    (case t [(R) (fx+ lv 1)] [(AN EN) (fx+ lv 2)] [else lv])
                    (case t [(L EN AN) (fx+ lv 1)] [else lv])))))

;; ------------------------------------------------------------------------
;; Reordering

;; bidi-visual-order : (vectorof level) -> (vectorof index)
;; L2 over items (characters or runs) with the given levels: the logical indices of the
;; items in visual order, left to right.
(define (bidi-visual-order item-levels)
  (define n (vector-length item-levels))
  (define order (build-vector n values))
  (define highest (for/fold ([h 0]) ([l (in-vector item-levels)]) (max h l)))
  (define lowest-odd (for/fold ([lo (add1 highest)]) ([l (in-vector item-levels)])
                       (if (odd? l) (min lo l) lo)))
  (for ([lvl (in-range highest (sub1 lowest-odd) -1)])
    (let loop ([k 0])
      (when (fx< k n)
        (cond
          [(fx>= (vector-ref item-levels (vector-ref order k)) lvl)
           (define end (let f ([j k])
                         (if (and (fx< j n) (fx>= (vector-ref item-levels (vector-ref order j)) lvl))
                             (f (fx+ j 1))
                             j)))
           ;; reverse order[k, end)
           (let rev ([a k] [b (fx- end 1)])
             (when (fx< a b)
               (define t (vector-ref order a))
               (vector-set! order a (vector-ref order b))
               (vector-set! order b t)
               (rev (fx+ a 1) (fx- b 1))))
           (loop end)]
          [else (loop (fx+ k 1))]))))
  order)
