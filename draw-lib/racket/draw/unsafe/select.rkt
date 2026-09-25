#lang racket/base
;; `define-backend-selector`: makes the enclosing module re-export, at run time, either a
;; native (Cairo/Pango/libpng/libjpeg) implementation module or a Skia one, without
;; instantiating the other. The exported names are computed at compile time from the
;; native module's exports, and the Skia module must export exactly the same names
;; (checked at compile time). Modules that require the selector therefore do not need
;; recompiling when the backend changes; see "skia-config.rkt" for how it is chosen.
(require (for-syntax racket/base
                     racket/struct-info
                     compiler/cm-accomplice)
         racket/runtime-path
         "skia-config.rkt")

(provide define-backend-selector
         draw-backend)

;; (define-backend-selector native-path skia-path
;;   [struct-name constructor predicate (accessor ...) (mutator ...)] ...)
;; The module paths are relative strings. Both modules are declared (not instantiated) at
;; compile time to read their exports, and registered with the compilation manager as
;; dependencies; the compiled selector does not require either one, so at run time only
;; the chosen implementation needs to exist.
(define-syntax (define-backend-selector stx)
  (syntax-case stx ()
    [(_ native-path skia-path [sname ctor pred (acc ...) (mut ...)] ...)
     (let* ([src (syntax-source stx)]
            [dir (let-values ([(base name dir?) (split-path src)]) base)]
            [resolve (lambda (rel)
                       (define p (simplify-path (build-path dir (syntax-e rel))))
                       ((current-module-name-resolver) p #f #f #t)
                       (register-external-module p)
                       p)]
            [exports (lambda (p)
                       (define-values (vars stxs) (module->exports p))
                       (values (sort (for*/list ([ph (in-list vars)] #:when (eqv? 0 (car ph))
                                                 [e (in-list (cdr ph))])
                                       (car e))
                                     symbol<?)
                               (sort (for*/list ([ph (in-list stxs)] #:when (eqv? 0 (car ph))
                                                 [e (in-list (cdr ph))])
                                       (car e))
                                     symbol<?)))]
            [native (resolve #'native-path)]
            [skia (resolve #'skia-path)])
       (define-values (n-vars n-stxs) (exports native))
       (define-values (s-vars s-stxs) (exports skia))
       (unless (and (equal? n-vars s-vars) (equal? n-stxs s-stxs))
         (raise-syntax-error
          #f
          (format "~a and ~a export different names\n  only native: ~s\n  only skia: ~s"
                  (syntax-e #'native-path) (syntax-e #'skia-path)
                  (append (filter (lambda (x) (not (memq x s-vars))) n-vars)
                          (filter (lambda (x) (not (memq x s-stxs))) n-stxs))
                  (append (filter (lambda (x) (not (memq x n-vars))) s-vars)
                          (filter (lambda (x) (not (memq x n-stxs))) s-stxs)))
          stx))
       (define declared-structs (map syntax-e (syntax->list #'(sname ...))))
       (unless (equal? (sort declared-structs symbol<?) n-stxs)
         (raise-syntax-error #f (format "struct names must be declared: ~s" n-stxs) stx))
       (with-syntax ([(var ...) (for/list ([v (in-list n-vars)]) (datum->syntax stx v))]
                     [(qvar ...) (for/list ([v (in-list n-vars)]) (datum->syntax stx `(quote ,v)))])
         #'(begin
             (define-runtime-module-path-index native-mpi native-path)
             (define-runtime-module-path-index skia-mpi skia-path)
             (define-values (var ...)
               (let ([mpi (if (eq? (draw-backend) 'skia) skia-mpi native-mpi)])
                 (values (dynamic-require mpi qvar) ...)))
             (provide (protect-out var ...))
             (define-syntax sname
               (make-struct-info
                (lambda ()
                  (list #f
                        (quote-syntax ctor)
                        (quote-syntax pred)
                        (reverse (list (quote-syntax acc) ...))
                        (reverse (list (quote-syntax mut) ...))
                        #t))))
             ...
             (provide sname ...))))]))
