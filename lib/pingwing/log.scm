;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; One logger, one id per request, and one trace across the queue.
;;;
;;; Three things make a line worth keeping, and this module is where pingwing
;;; names all three.
;;;
;;; The logger is Scriba's, read per line rather than captured once: a logger a
;;; deployment installed with `set-current-logger!' -- by a SIGHUP handler that
;;; moves a running server to another level, say -- is the one the next line goes
;;; through, and with none installed the logger the `SCRIBA_*' variables of the
;;; process describe is built on first use and kept.  `ENTRY' hands Artanis'
;;; own events to the same seam (`server-logger'), so the framework's access
;;; lines and pingwing's are one stream.
;;;
;;; The id is the one a reader greps for.  A request that arrives with an
;;; `x-request-id' -- a proxy that names its requests has the last word -- keeps
;;; it; every other request is named by the trace id opened for it, which the
;;; access line, the lines its handler wrote and the task it queued all carry.
;;; `serve-request!' notes the request on the thread serving it, so a line
;;; written in a handler names the request without the handler passing anything
;;; down.
;;;
;;; The trace is the W3C one `(scriba trace)' speaks, and it is the half that
;;; crosses a queue.  A request that arrives with a `traceparent' keeps its
;;; trace id and opens a span of its own below the caller's; a request that
;;; arrives without one opens a root trace, so even an untraced deployment has
;;; one id per request.  The `traceparent' of the request that queued a task is
;;; stored on the task's row, and the worker continues it
;;; (`with-task-context'), so a delivery's lines and the line that asked for it
;;; name the same trace -- a `POST /api/v1/tasks' and the SMTP conversation it
;;; caused are one story in the log, minutes apart.
;;;
;;; Nothing here decides format or destination: that is Scriba's, chosen by the
;;; environment (see "Logs" in the manual).  What pingwing keeps is what it knows
;;; and the framework does not -- which request a line belongs to, which task,
;;; and which trace continues where.
;;;
;;; ```mermaid
;;; flowchart LR
;;;   call["a caller"] -->|"traceparent, x-request-id"| request["serve-request!"]
;;;   request --> handler["a route's lines<br/>request-id, path, method"]
;;;   handler -->|"the task row carries it"| row["tasks.traceparent"]
;;;   row --> worker["the queue worker<br/>task-id, trace-id"]
;;;   worker -->|"one grep"| reader["the reader"]
;;;   handler -->|"one grep"| reader
;;; ```

;;; Code:

(define-module (pingwing log)
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (web request)
  #:use-module (web uri)
  #:use-module (scriba scriba)
  #:use-module (scriba auto)
  #:use-module ((scriba exception)
                #:select (make-exception-report log-exception
                                               exception-report-message))
  #:use-module ((scriba text)
                #:select (single-line))
  #:use-module (scriba trace)
  #:use-module (scriba artanis)
  #:export (server-logger
            serve-request!
            log-trace!
            log-debug!
            log-info!
            log-success!
            log-warning!
            log-error!
            log-critical!
            log-exception!
            exception-text
            with-task-context
            call-with-task-context
            with-request-context
            current-request-id
            current-request
            request-traceparent
            current-line-fields))

;;; ====== The logger, and writing one line ======

(define (deployment-logger)
  "The logger every line pingwing writes goes through.

Read per line rather than captured once, because that read is what lets a
deployment replace its logger while the process runs: a `SIGHUP' handler that
calls `set-current-logger!' changes the logger of the next line.  With nothing
installed, the logger the `SCRIBA_*' variables describe is built on first use
and memoized by `(scriba auto)'."
  (or (current-logger)
      (scriba-auto-logger)))

(define (level-procedure level)
  "The Scriba procedure that writes a line at LEVEL.

An unknown level raises here rather than silently writing at `info': the six
levels are the vocabulary of every call site, and a misspelling is a bug in
pingwing, not a line a reader should be handed at the wrong severity."
  (case level
    ((trace)
     log-trace)
    ((debug)
     log-debug)
    ((info)
     log-info)
    ((success)
     log-success)
    ((warning)
     log-warning)
    ((error)
     log-error)
    ((critical)
     log-critical)
    (else (error "pingwing log: no line is written at this level" level))))

(define (line-message format-string args)
  "FORMAT-STRING applied to ARGS, folded onto one line.

The format is applied here, and folded, rather than handed to Scriba as a format
string: one event is one line, and a message that spans several -- a query and
its statement, Guile's rendering of a syntax error -- would otherwise reach a
destination that frames one record per line as several.  A message with no
arguments is passed on as it is, so a lone `~' in it stays a character."
  (single-line (if (null? args)
                   (if (string? format-string)
                       format-string
                       (format #f "~a" format-string))
                   (apply format #f format-string args))))

(define (call-with-line-context thunk)
  "Call THUNK with the context every line it writes should carry.

The trace and the request of the thread are bound for the one line, then
whatever an enclosing `with-task-context' or `with-log-context' bound.  A thread
serving no request -- the queue worker, a task `maak' runs -- has no request to
name and none is invented; the trace of the task is still named when there is
one, because the enclosing binding is left alone rather than replaced.

THUNK is called inside both bindings rather than handed to one of them:
`with-log-context' and `with-trace' are macros that evaluate their body, and a
procedure passed as that body would be returned instead of run."
  (let ((trace (fluid-ref %trace)))
    (with-log-context (current-line-fields)
      (if trace
          (with-trace trace (thunk))
          (thunk)))))

(define (log! level format-string . args)
  "Write one line at LEVEL about whatever this thread is serving or running.

The line carries the trace of the request this thread serves, the fields that
name it (`request-id', `method', `path'), the task an enclosing
`with-task-context' named, and anything else bound with `with-log-context'.

What the line looks like is Scriba's: the layout, the destination and the level
a deployment keeps are the `SCRIBA_*' variables', so nothing here has to know
whether the line ends up in a console, a JSON stream, a file or syslog."
  (call-with-line-context
   (lambda ()
     ((level-procedure level) (deployment-logger)
                              (line-message format-string args)))))

(define (log-trace! format-string . args)
  "Write one TRACE line -- the finest step of a path worth following."
  (apply log! 'trace format-string args))

(define (log-debug! format-string . args)
  "Write one DEBUG line -- what a maintainer reads when something is off."
  (apply log! 'debug format-string args))

(define (log-info! format-string . args)
  "Write one INFO line -- the normal course of the deployment."
  (apply log! 'info format-string args))

(define (log-success! format-string . args)
  "Write one SUCCESS line -- an operation that did what it was asked to."
  (apply log! 'success format-string args))

(define (log-warning! format-string . args)
  "Write one WARNING line -- a fault the deployment carried on through."
  (apply log! 'warning format-string args))

(define (log-error! format-string . args)
  "Write one ERROR line -- an operation that did not complete."
  (apply log! 'error format-string args))

(define (log-critical! format-string . args)
  "Write one CRITICAL line -- the deployment cannot go on."
  (apply log! 'critical format-string args))

;;; ====== An exception, rendered the way Guile renders it ======

(define (exception-text key args)
  "The one-line rendering Guile itself gives the exception KEY and ARGS.

This is what a `last_error' column and an answer to a caller carry: Guile's own
printer knows every key's message shape -- the strerror text of a system error,
the position of a wrong-type-argument, the location of a syntax error -- so
nothing here reimplements one and falls behind."
  (single-line (exception-report-message (make-exception-report key args))))

(define* (log-exception! key args #:key (level 'error))
  "Write KEY and ARGS as one line at LEVEL, with the request's context.

No stack is reported: a `catch' handler runs after the stack has unwound, so the
frames that raised are gone by the time this is called.  A caller that wants a
trace logs from a pre-unwind handler with `(scriba exception)' directly."
  (call-with-line-context
   (lambda ()
     (log-exception (deployment-logger)
                    (make-exception-report key args)
                    #:level level))))

;;; ====== The request this thread is serving ======

;;; Guile gives each thread its own dynamic state, and Artanis serves a request
;;; on the thread that read it -- dispatching the route, writing the handler's
;;; lines and logging the access line all happen there.  So what is noted here
;;; when a request starts is still readable at the end of that request, and is
;;; never readable by another request on another thread.
(define %request
  (make-fluid #f))

(define %request-id
  (make-fluid #f))

(define %trace
  (make-fluid #f))

(define (inbound-header request name)
  "The value of the header NAME in REQUEST, or #f when it carries none.

`request-headers' is Guile's symbol-keyed alist, which is what the adapter of
`(scriba artanis)' is handed too."
  (and request
       (assq-ref (request-headers request) name)))

(define (opened-trace request)
  "The trace REQUEST belongs to, adopting the one it carries or opening one.

A `traceparent' a proxy or another service sent is adopted the way a service in
a trace adopts it: the trace id and the caller's span are kept, the flags travel
on, and a fresh span id is opened here.  A request that carries none -- or
something malformed, which `(scriba trace)' refuses rather than raises on --
opens a root trace of its own, so one id names the request either way.

The trace is picked once, when the request starts, and kept: adopting it per
line would open a new span per line, and a log where every line of one request
has a different span is a log nothing can be grouped by."
  (let ((header (inbound-header request 'traceparent))
        (adopted #f))
    (call-with-traceparent header
                           (lambda () (set! adopted (current-trace))))
    (if adopted
        adopted
        (let ((root #f))
          (call-with-span (lambda () (set! root (current-trace))))
          root))))

(define (request-name request trace)
  "The name this deployment logs REQUEST under.

A proxy that names the requests it forwards has the last word: the id it wrote
is the one its own log and a support ticket carry, so the header wins.  Every
other request is named by the trace id opened for it, which the access line,
the handler's lines and the task it queued all already carry -- one word to
grep for, rather than two ids for one request."
  (or (inbound-header request 'x-request-id)
      (assq-ref trace 'trace-id)))

(define (serve-request! request request-body)
  "Note the request this thread is about to serve, and the trace it is part of.

Registered once, in `ENTRY', with `(run-after-request! serve-request!)':
Artanis runs the hook on the thread that will serve the request, before the
route is dispatched, and the hook's answer is not used.  REQUEST-BODY is
Artanis' -- the body is read by the route, not here -- and is accepted because
the hook is called with it."
  (let* ((request (if (request? request)
                      request
                      #f))
         (trace (opened-trace request))
         (name (request-name request trace)))
    (fluid-set! %request request)
    (fluid-set! %trace trace)
    (fluid-set! %request-id name)
    name))

(define (current-request)
  "The request this thread is serving, or #f when it is serving none."
  (fluid-ref %request))

(define (current-request-id)
  "The id the request this thread is serving is logged under, or #f.

The same id the access line carries, so an answer, an error report or a reader
who quotes an id names one request."
  (fluid-ref %request-id))

(define (request-traceparent)
  "The `traceparent' of the request this thread is serving, or #f.

Stored on the task a request queues, this is what continues the trace across the
queue: the trace id and flags travel, and the span id is the one this process
opened for the request, which is the parent the worker's span names.  A thread
serving no request has no trace to continue.

It is the trace noted when the request started rather than Scriba's
`current-traceparent', because that one is only bound inside a `with-trace' --
the span of one line -- and what a caller wants here is the span of the request."
  (let ((trace (fluid-ref %trace)))
    (and trace
         (format-traceparent trace))))

(define (current-line-fields)
  "The context pairs every line pingwing writes about the current request adds.

Empty outside a request: the queue worker and the tasks `maak' runs serve no
request, and a line they write names the task it belongs to
(`with-task-context') rather than a request it does not have."
  (let ((name (fluid-ref %request-id)))
    (if name
        (let ((request (fluid-ref %request)))
          (filter (lambda (pair) (cdr pair))
                  (list (cons 'request-id name)
                        (cons 'method
                              (and request
                                   (request-method request)))
                        (cons 'path
                              (and request
                                   (let ((uri (request-uri request)))
                                     (and uri (uri-path uri))))))))
        '())))

;;; ====== Naming a task, and the trace it continues ======

(define* (call-with-task-context task-id thunk #:key traceparent)
  "Call THUNK with every line it writes named after TASK-ID, in TRACEPARENT.

A task runs for seconds and writes lines of its own -- the send, its retries, the
row it writes back -- and a reader looking at one delivery needs those lines to
be that delivery's.  TRACEPARENT is the header stored on the task's row, so the
lines of a delivery open a span below the request that queued it and the reader
who greps the request's trace id finds both.

A task whose row carries no traceparent -- one queued before pingwing stored
one, or by something that is not an HTTP request -- is named by its id alone.
`call-with-traceparent' leaves the current trace alone for a header it cannot
read, which is why nothing here has to check one."
  (with-log-context (list (cons 'task-id task-id))
    (call-with-traceparent traceparent thunk)))

(define-syntax-rule (with-task-context task-id body ...)
  "Run BODY with the lines it writes named after TASK-ID.

  (with-task-context (assq-ref task 'id)
    (log-info! \"delivered to ~a\" address))"
  (call-with-task-context task-id (lambda () body ...)))

(define (with-request-context thunk)
  "Call THUNK with the trace and the fields of the current request bound.

`log!' already binds both for the one line it writes; this is for a piece of work
that writes several -- a unit that writes a line per step of what it does -- so
the reader gets the same ids on all of them without the caller threading an
argument through."
  (call-with-line-context thunk))

;;; ====== The framework's own lines ======

(define (server-logger)
  "The procedure Artanis writes its events through; `ENTRY' installs it.

Two of the adapter's arguments are the reason this module exists rather than a
bare `(make-artanis-logger)':

`#:trace' adopts a request's `traceparent', so the access line of a request that
arrived inside a trace names the trace and the caller's span.  `#:context' adds
the fields the request is logged under here -- its id, and the span this process
opened for it -- so an untraced request is named as well, and every access line
carries the one id the handler's lines carry.

The fields are read from the request this thread noted rather than minted per
event, because the access line and the handler's lines have to agree; an event
that carries no request, or one this thread did not note, adds nothing rather
than an id of its own."
  (make-artanis-logger #:trace #t
                       #:context (lambda (request)
                                   (if (eq? request (fluid-ref %request))
                                       (let ((trace (fluid-ref %trace)))
                                         (append (if trace
                                                     (list (cons 'trace-id
                                                                 (assq-ref trace
                                                                           'trace-id))
                                                           (cons 'span-id
                                                                 (assq-ref trace
                                                                           'span-id)))
                                                     '())
                                                 (if (fluid-ref %request-id)
                                                     (list (cons 'request-id
                                                                 (fluid-ref %request-id)))
                                                     '())))
                                       '()))))
