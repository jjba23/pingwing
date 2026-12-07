;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; What the log knows that a bare logger does not: which request a line
;;; belongs to, which task, and which trace continues where.
;;;
;;; Every reading below takes a real line out of a real Scriba logger and reads
;;; it back, because the contract is about what a reader greps, not about the
;;; value a procedure returns.  The logger writes into a string port here and
;;; into a console, a file or syslog in a deployment; nothing in `(pingwing log)'
;;; decides which.
;;;
;;; The readings are taken by `take-readings!', when the suite runs, rather than
;;; while this file loads: a request is served on a thread of its own, and Guile
;;; holds a module's own lock while it loads -- a thread that resolves a binding
;;; in that module before it has finished loading waits for ever.  The thread
;;; matters because Artanis serves a request on the thread that read it and the
;;; queue worker is a thread that serves none, and because a thread starts with
;;; no request noted even when the one that made it has one.

(define-module (veritas unit log-spec)
  #:use-module (veritas veritas)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 format)
  #:use-module (web request)
  #:use-module (web uri)
  #:use-module (scriba scriba)
  #:use-module (scriba console)
  #:use-module (pingwing log)
  #:export (spec))

;;; ====== reading a line back ======

(define (in-thread thunk)
  "Answer what THUNK answers, run on a thread of its own.

`join-thread' hands back the answer and re-raises what the thread raised, so a
reading that goes wrong fails here rather than hanging."
  (join-thread (call-with-new-thread thunk)))

(define (lines-written-by thunk)
  "The lines THUNK writes, with the deployment's logger writing into a string.

The logger is installed the way a deployment installs one -- through Scriba's
own seam, which `(pingwing log)' reads per line -- so what the readings below
read back is what a running process would have written.  It is cleared
afterwards, because a logger left installed would capture another spec's lines."
  (let ((port (open-output-string)))
    (dynamic-wind
     (lambda ()
       (set-current-logger! (scriba-console-logger
                             #:name 'pingwing
                             #:out-port port
                             #:level 'trace
                             #:layout '(level message context))))
     (lambda () (in-thread thunk))
     (lambda () (set-current-logger! #f)))
    (get-output-string port)))

(define* (request path #:key (method 'GET) (headers '()))
  "The request Artanis would hand the log for PATH, with HEADERS.

A method that carries a body needs a port to read it from even when the body is
empty, so every request is built with one; it is not a socket, which is why
these lines name no peer."
  (build-request (string->uri (string-append "http://localhost" path))
                 #:method method
                 #:headers headers
                 #:port (open-input-string "")))

(define* (lines-of-a-request req write)
  "The lines WRITE writes while REQ is served on a thread of its own."
  (lines-written-by (lambda ()
                      (serve-request! req "")
                      (write))))

;;; ====== the readings ======
;;;
;;; Taken once, by `take-readings!', so every assertion below compares a value
;;; rather than serving a request of its own.

(define trace-id "4bf92f3577b34da6a3ce929d0e0e4736")

(define caller-span "00f067aa0ba902b7")

(define incoming-traceparent
  (format #f "00-~a-~a-01" trace-id caller-span))

(define traced-request
  (request "/api/v1/tasks"
           #:method 'POST
           #:headers `((traceparent . ,incoming-traceparent))))

(define plain-request
  (request "/api/v1/tasks"))

;; The ids `serve-request!' noted for a request that arrived inside a trace, as
;; `(id . traceparent)'.
(define served-traced-request #f)

;; The id a request carrying a proxy's `x-request-id' is logged under.
(define id-of-a-proxied-request #f)

;; The id of a request that arrived with nothing to name it.
(define id-of-an-untraced-request #f)

;; The line a handler writes while the traced request is served.
(define line-of-a-handler #f)

;; The line a thread with no request of its own writes.
(define line-of-a-thread-serving-nothing #f)

;; The line Artanis writes for a request it answered with a 201, and with a 500.
(define access-line-of-a-201 #f)
(define access-line-of-a-500 #f)

;; The line a delivery writes, continuing the trace of its request, and the one
;; a delivery whose row carries no traceparent writes.
(define line-of-a-task #f)
(define line-of-an-untraced-task #f)

;; The key and arguments `(car 5)' raises, the line such a failure is written
;; as, and the way a row or an answer carries it.
(define raised-by-car #f)
(define line-of-a-failure #f)
(define rendered-failure #f)

(define (take-readings!)
  (set! served-traced-request
        (in-thread (lambda ()
                     (serve-request! traced-request "")
                     (cons (current-request-id) (request-traceparent)))))
  (set! id-of-a-proxied-request
        (in-thread (lambda ()
                     (serve-request! (request "/api/v1/tasks"
                                              #:headers '((x-request-id
                                                           . "req-42")))
                                     "")
                     (current-request-id))))
  (set! id-of-an-untraced-request
        (in-thread (lambda ()
                     (serve-request! (request "/api/v1/health") "")
                     (current-request-id))))
  (set! line-of-a-handler
        (lines-of-a-request traced-request
                            (lambda ()
                              (log-warning! "a marker for ~a" "the reader"))))
  (set! line-of-a-thread-serving-nothing
        (lines-written-by (lambda ()
                            (log-info! "a worker's line"))))
  (set! access-line-of-a-201
        (lines-of-a-request traced-request
                            (lambda ()
                              ((server-logger) 'client 201 'json
                                               #:request traced-request))))
  (set! access-line-of-a-500
        (lines-of-a-request plain-request
                            (lambda ()
                              ((server-logger) 'client 500 'json
                                               #:request plain-request))))
  (set! line-of-a-task
        (lines-written-by (lambda ()
                            (call-with-task-context
                             "task-1"
                             (lambda ()
                               (log-info! "sending a message"))
                             #:traceparent incoming-traceparent))))
  (set! line-of-an-untraced-task
        (lines-written-by (lambda ()
                            (call-with-task-context
                             "task-2"
                             (lambda ()
                               (log-info! "sending a message"))))))
  (set! raised-by-car
        (catch #t
          (lambda ()
            (car 5)
            'nothing-raised)
          (lambda (key . args)
            (cons key args))))
  (set! line-of-a-failure
        (lines-written-by (lambda ()
                            (log-exception! (car raised-by-car)
                                            (cdr raised-by-car)))))
  (set! rendered-failure
        (exception-text (car raised-by-car) (cdr raised-by-car))))

;;; ====== naming a request ======

(define naming-suite
  (suite "naming a request"
         (test "a request that arrives inside a trace keeps it"
               (assert-equal #:name
                "the caller's trace id is the request's name"
                #:expect trace-id
                #:got (car served-traced-request))
               (assert-contains #:name
                "and the trace it hands on is the same trace"
                #:expect (cdr served-traced-request)
                #:got trace-id)
               (assert-not-contains #:name
                "below the caller's span rather than beside it"
                #:expect (cdr served-traced-request)
                #:got caller-span))
         (test "a request named by a proxy is logged under the proxy's name"
               (assert-equal #:name
                "the id the proxy wrote is the one a ticket carries"
                #:expect "req-42"
                #:got id-of-a-proxied-request))
         (test "a request that carries nothing is given a trace of its own"
               (assert-true (and (string? id-of-an-untraced-request)
                                 (= 32 (string-length
                                        id-of-an-untraced-request)))
                            #:name
                            "a 32-hex trace id names an untraced request")
               (assert-equal #:name
                "and it is hex, so it greps like any other trace id"
                #:expect id-of-an-untraced-request
                #:got (string-downcase id-of-an-untraced-request)))))

;;; ====== what a line carries ======

(define line-suite
  (suite "the lines a deployment writes"
         (test "a line written while a request is served names it"
               (assert-contains #:name "the message reaches the line"
                                #:expect line-of-a-handler
                                #:got "a marker for the reader")
               (assert-contains #:name "at the severity it was written at"
                                #:expect line-of-a-handler
                                #:got "WARNING")
               (assert-contains #:name "with the request's method"
                                #:expect line-of-a-handler
                                #:got "method=POST")
               (assert-contains #:name "and its path"
                                #:expect line-of-a-handler
                                #:got "path=/api/v1/tasks")
               (assert-contains #:name "and the id of the request"
                                #:expect line-of-a-handler
                                #:got "request-id="))
         (test "a line written by a thread serving no request invents none"
               (assert-contains #:name "the line is still written"
                                #:expect line-of-a-thread-serving-nothing
                                #:got "a worker's line")
               (assert-not-contains #:name
                "and names no request it never had"
                #:expect line-of-a-thread-serving-nothing
                #:got "request-id="))
         (test "the framework's own access line names the request it is about"
               (assert-contains #:name "what was answered"
                                #:expect access-line-of-a-201
                                #:got "status=201")
               (assert-contains #:name "with the request it answered"
                                #:expect access-line-of-a-201
                                #:got "path=/api/v1/tasks")
               (assert-contains #:name
                "under the id the handler's own lines carry"
                #:expect access-line-of-a-201
                #:got (format #f "request-id=~a" trace-id))
               (assert-contains #:name "and as INFO, which a 201 deserves"
                                #:expect access-line-of-a-201
                                #:got "INFO"))
         (test "a 5xx access line is an ERROR, so a quiet deployment keeps it"
               (assert-contains #:name "the failure is at ERROR"
                                #:expect access-line-of-a-500
                                #:got "ERROR"))))

;;; ====== the trace that crosses the queue ======

(define task-suite
  (suite "a task's lines"
         (test "a delivery continues the trace of the request that queued it"
               (assert-contains #:name "the task is named"
                                #:expect line-of-a-task
                                #:got "task-id=task-1")
               (assert-contains #:name "and so is the trace it continues"
                                #:expect line-of-a-task
                                #:got (format #f "trace-id=~a" trace-id))
               (assert-contains #:name
                "with a span of this process' own below the caller's"
                #:expect line-of-a-task
                #:got "parent-id="))
         (test "a task with no traceparent is named by its id alone"
               (assert-contains #:name "the line is the task's"
                                #:expect line-of-an-untraced-task
                                #:got "task-id=task-2")
               (assert-not-contains #:name
                "and names no trace it never had"
                #:expect line-of-an-untraced-task
                #:got "trace-id="))))

;;; ====== an exception, in Guile's own words ======

(define exception-suite
  (suite "an exception"
         (test "is written as one line at the severity it was logged at"
               (assert-contains #:name
                "the message is Guile's own rendering"
                #:expect line-of-a-failure
                #:got "Wrong type")
               (assert-contains #:name "and it is one line"
                                #:expect line-of-a-failure
                                #:got "ERROR"))
         (test "is rendered the same way for a row or an answer"
               (assert-contains #:name
                "a last_error column says what Guile says"
                #:expect rendered-failure
                #:got "Wrong type")
               (assert-not-contains #:name
                "on one line, because a column is one line"
                #:expect rendered-failure
                #:got "\n"))))

(define (spec)
  (take-readings!)
  (veritas-run naming-suite line-suite task-suite exception-suite))
