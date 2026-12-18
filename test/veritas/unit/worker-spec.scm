;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; The worker's own half of the queue: the batch it runs, and what it writes
;;; back for each task.
;;;
;;; A sweep is the one place three things meet -- the repository, the fiber
;;; orchestration and the per-task bookkeeping -- and each of them can be wrong
;;; on its own in a way the others hide.  So the readings below take them one
;;; at a time: the batch, the message a task asks for, the processor against a
;;; real SQLite file, and finally a whole sweep.
;;;
;;; Nothing here talks to a mail server.  A task whose template pingwing does
;;; not know, and one whose template variables are not JSON, both end before
;;; `do-send-mail' is reached -- which is exactly the path that decides whether
;;; a task is retried or given up on, so it is the path worth pinning down.  A
;;; recipient with no address ends inside `do-send-mail': the row is answered
;;; before the sender is handed `#f' to build a file name and a curl option
;;; out of, which is what an older release answered with a type error naming
;;; nothing.
;;;
;;; The parties that spawn fibers run inside a suite of their own that is not
;;; concurrent: veritas runs the tests of a concurrent suite in fibers, and a
;;; fiber scheduler cannot be started from inside one.  The database work that
;;; spawns nothing happens while this file loads, the way the repository spec
;;; does it, because `database-path' is one parameter for the whole run.

(define-module (veritas unit worker-spec)
  #:use-module (veritas veritas)
  #:use-module (srfi srfi-1)
  #:use-module (ice-9 format)
  #:use-module (ice-9 atomic)
  #:use-module (fibers)
  #:use-module (support sqlite-fixture)
  #:use-module (pingwing tasks)
  #:use-module (pingwing sqlite util)
  #:use-module (pingwing sqlite task)
  #:use-module (pingwing domain task)
  #:export (spec))

;;; ====== settings ======
;;;
;;; What ENTRY hands the worker.  The mail group is inert here: no task below
;;; gets as far as a send, and the server it names is a local port nothing is
;;; listening on anyway.  The batch and the staleness are the sweep's own knobs.

(define settings
  `((mail (access-key . "worker-spec-key")
          (access-secret . "worker-spec-secret")
          (access-server . "127.0.0.1")
          (access-port . 2525)
          (attempts . 1)
          (retry-delay-seconds . 0)
          (use-ssl . 0)
          (tmp-dir . "tmp")
          (verbose . #f))
    (pingwing (worker-sleep-seconds . 1)
              (worker-batch-limit . 16)
              (worker-concurrency . 2)
              (max-task-attempts . 3)
              (stale-processing-seconds . 600))))

;;; ====== running a batch ======
;;;
;;; `run-tasks-concurrently' is what a sweep hands its batch to, and the two
;;; promises it makes are that no task is skipped or run twice, and that no more
;;; of them are in the air at once than the deployment allowed.  The workers
;;; below stand in for a delivery: they count themselves in, wait long enough
;;; for a peer to start, and count themselves out -- a fiber sleep, which is
;;; what gives the other workers their turn.

(define (run-batch tasks concurrency run-one)
  "Run TASKS through RUN-ONE with CONCURRENCY workers, and answer the peak
number of workers that were in flight at once."
  (let ((in-flight (make-atomic-box 0))
        (peak (make-atomic-box 0)))
    (run-fibers (lambda ()
                  (run-tasks-concurrently tasks concurrency
                                          (lambda (task)
                                            (let ((now (+ 1
                                                          (atomic-box-ref
                                                           in-flight))))
                                              (atomic-box-set!
                                               in-flight
                                               now)
                                              (when (> now
                                                       (atomic-box-ref peak))
                                                (atomic-box-set! peak
                                                                 now))
                                              (run-one task)
                                              (atomic-box-set!
                                               in-flight
                                               (- (atomic-box-ref
                                                   in-flight) 1))))))
                #:drain? #t)
    (atomic-box-ref peak)))

(define batching-suite
  (suite "running a batch"
    #:concurrent? #f
    (test "every task of a batch is run, and none twice"
          (let ((seen '())
                (tasks '(one two three four five six)))
            (run-batch tasks
                       3
                       (lambda (task)
                         (sleep 0.01)
                         (set! seen (cons task seen))))
            (assert-equal #:name
             "a batch of six hands out six tasks, once each"
             #:expect (sort (map symbol->string tasks) string<?)
             #:got (sort (map symbol->string seen) string<?))))
    (test "a batch runs no more at once than the concurrency it was given"
          (let ((peak (run-batch '(one two three four five six)
                                 3
                                 (lambda (task)
                                   (sleep 0.01)))))
            (assert-true (<= peak 3)
                         #:name "three workers are a ceiling, not a suggestion")
            (assert-true (>= peak 2)
                         #:name
                         "a batch that peaked at one ran one at a time")))
    (test "an empty batch runs nothing"
          (let ((seen '()))
            (run-batch '() 2 (lambda (task)
                               (set! seen (cons task seen))))
            (assert-empty #:name
             "a sweep with an empty queue never calls its worker"
             #:got seen)))
    (test "a worker that raises does not hang the batch"
          (let ((seen '())
                (finished (make-atomic-box #f)))
            (run-fibers (lambda ()
                          (atomic-box-set!
                           finished
                           (run-tasks-concurrently '(a gives-up b)
                                                   3
                                                   (lambda (task)
                                                     (when (equal? task
                                                                   'gives-up)
                                                       (error "raised on purpose"))
                                                     (set! seen
                                                           (cons task seen))))))
                        #:drain? #t)
            (assert-equal #:name
             "the call answers once the other workers are done"
             #:expect #t
             #:got (atomic-box-ref finished))
            (assert-equal #:name
             "and the tasks beside the failing one still ran"
             #:expect '(a b)
             #:got (sort seen
                         (lambda (x y)
                           (string<? (symbol->string x)
                                     (symbol->string y)))))))))

;;; ====== the message a task asks for ======
;;;
;;; The processor picks the template by the name the task carries; a name
;;; pingwing does not know is answered with #f rather than with an empty
;;; message, which is what lets the processor refuse the task instead of
;;; sending a blank mail.

(define reset-vars
  "{\"system-name\":\"Acme\",\"user\":\"joe@x.y\",\"reset-link\":\"https://acme.invalid/reset/abc\"}")

(define reset-task
  `((template . "password-reset")
    (template-vars unquote reset-vars)))

(define unknown-task
  '((template . "a-template-from-the-future")
    (template-vars . "{}")))

(define verify-vars
  "{\"system-name\":\"Acme\",\"username\":\"joe\",\"user\":\"joe@x.y\",\"verify-link\":\"https://acme.invalid/verify/abc\"}")

(define verify-task
  `((template . "verify-email")
    (template-vars unquote verify-vars)))

;; A custom task carries nothing but what its caller wrote, which is the whole
;; point of the template: pingwing contributes the look and the footer, and the
;; client contributes every word above them.
(define custom-vars
  "{\"heading\":\"Backup finished\",\"body\":\"The nightly backup finished at 03:12.\",\"button-label\":\"See the report\",\"button-link\":\"https://acme.invalid/backups/1\"}")

(define custom-task
  `((template . "custom")
    (template-vars unquote custom-vars)))

(define reset-body
  (body-from-task #:task reset-task))

(define reset-html
  (html-body-from-task #:task reset-task))

(define templates-suite
  (suite "the message a task asks for"
         (test "a template pingwing knows is rendered from the task's variables"
               (assert-contains #:name
                "the reset link a caller sent reaches the body"
                #:expect reset-body
                #:got "https://acme.invalid/reset/abc")
               (assert-contains #:name
                "and so does the system it is for"
                #:expect reset-body
                #:got "Acme"))
         (test "the same task answers with both readings of the message"
               (assert-true (string? reset-html)
                            #:name
                            "an HTML body is built beside the plain one")
               (assert-contains #:name
                "the HTML body carries the link too"
                #:expect reset-html
                #:got "https://acme.invalid/reset/abc"))
         (test "a confirmation task is rendered from its own variables"
               (assert-contains #:name
                "the confirmation link a caller sent reaches the body"
                #:expect (body-from-task #:task verify-task)
                #:got "https://acme.invalid/verify/abc")
               (assert-contains #:name
                "and the HTML body carries it too"
                #:expect (html-body-from-task #:task verify-task)
                #:got "https://acme.invalid/verify/abc"))
         (test "a custom task is rendered from what its caller wrote"
               (assert-contains #:name
                "the body the caller sent reaches the plain part"
                #:expect (body-from-task #:task custom-task)
                #:got "The nightly backup finished at 03:12.")
               (assert-contains #:name
                "and the HTML body carries it too"
                #:expect (html-body-from-task #:task custom-task)
                #:got "The nightly backup finished at 03:12.")
               (assert-contains #:name "and the heading the caller chose"
                #:expect (html-body-from-task #:task custom-task)
                #:got "Backup finished")
               (assert-contains #:name "and the button it pointed somewhere"
                #:expect (html-body-from-task #:task custom-task)
                #:got "https://acme.invalid/backups/1"))
         (test "a template pingwing does not know answers with nothing"
               (assert-false (body-from-task #:task unknown-task)
                             #:name
                             "no body is made up for an unknown template")
               (assert-false (html-body-from-task #:task unknown-task)
                             #:name
                             "and no HTML body either"))))

;;; ====== the processor against a real database ======
;;;
;;; Every reading from here on is taken through the same repository the server
;;; and the worker use, against a file built from the project's migrations.

(define spec-database
  (make-test-database "pingwing-worker-spec.db"))

(database-path spec-database)

(define repository
  (make-sqlite-task-repository))

(define* (task #:key id
               (status "pending")
               (created-at 1)
               (attempts 0)
               (subject "a subject")
               (template "password-reset")
               (template-vars reset-vars)
               (recipients
                "[{\"name\":\"Joe\",\"address\":\"j@example.invalid\"}]")
               (updated-at #f)
               (last-error ""))
  "A task as a caller inserts one, with nothing invented beyond what the API
requires."
  `((id unquote id)
    (task-status unquote status)
    (task-type . "send-email")
    (template unquote template)
    (template-vars unquote template-vars)
    (sender-name . "No Reply")
    (sender-address . "n@x.y")
    (subject unquote subject)
    (recipients unquote recipients)
    (created-at unquote created-at)
    ,@(if updated-at
          `((updated-at unquote updated-at))
          '())
    (attempts unquote attempts)
    (last-error unquote last-error)))

(define (row-of id)
  "The task ID as the repository reads it back, or #f."
  (car (filter (lambda (t)
                 (equal? (assq-ref t
                                   'id) id))
               (get-recent-tasks repository 50))))

(define (full-row-of id)
  "The task ID as the worker reads it: the whole row, recipients and template
variables included -- the narrow list an operator reads leaves those two out."
  (car (filter (lambda (t)
                 (equal? (assq-ref t
                                   'id) id))
               (get-pending-tasks repository 50))))

(define (status-of id)
  (let ((row (row-of id)))
    (and row
         (assq-ref row
                   'task-status))))

;; Two ways a task can end before a send: a template pingwing does not know, and
;; template variables that are not JSON at all.  The first is refused by the
;; processor, the second raises inside it and is caught by `run-one-task' -- the
;; safety net that makes sure a row always says how its task went.

(insert-task repository
             (task #:id "no-such-template"
                   #:template "a-template-from-the-future"
                   #:created-at 1))

(insert-task repository
             (task #:id "unreadable-vars"
                   #:created-at 2
                   #:template-vars "this is not JSON"))

;; A row the queue holds since before the inbox refused one: the recipient's
;; address is `false', and `attempts' is one short of the ceiling so this run
;; is the last one it gets and the row ends `failed' rather than requeued.
(insert-task repository
             (task #:id "no-recipient-address"
                   #:created-at 3
                   #:attempts 2
                   #:recipients "[{\"name\":\"Joe\",\"address\":false}]"))

(run-one-task #:task-repo repository
              #:task (row-of "no-such-template")
              #:settings settings)

(run-one-task #:task-repo repository
              #:task (row-of "unreadable-vars")
              #:settings settings)

(run-one-task #:task-repo repository
              #:task (full-row-of "no-recipient-address")
              #:settings settings)

(define refused
  (row-of "no-such-template"))

(define crashed
  (row-of "unreadable-vars"))

(define addressee-less
  (row-of "no-recipient-address"))

(define processing-suite
  (suite "the processor"
         (test "a task naming a template pingwing does not know is failed"
               (assert-equal #:name
                "the row is not left pending for ever"
                #:expect "failed"
                #:got (assq-ref refused
                                'task-status))
               (assert-contains #:name
                "and it says which name it did not know"
                #:expect (assq-ref refused
                                  'last-error)
                #:got "unknown template")
               (assert-contains #:name
                "and which names it did"
                #:expect (assq-ref refused
                                  'last-error)
                #:got "password-reset"))
         (test "a task that raises is still written down"
               (assert-equal #:name
                "the catch beside the processor marks the row failed"
                #:expect "failed"
                #:got (assq-ref crashed
                                'task-status))
               (assert-true (not (string-null? (assq-ref crashed
                                                          'last-error)))
                            #:name "the reason is not left blank"))
         (test "a recipient with no address fails the task with words"
               (assert-equal #:name
                "the row is failed, not left pending"
                #:expect "failed"
                #:got (assq-ref addressee-less
                                'task-status))
               (assert-contains #:name
                "and the reason says what is missing, not what type it was"
                #:expect (assq-ref addressee-less
                                  'last-error)
                #:got "the recipient has no address to deliver to")
               (assert-not-contains #:name
                "and no type error of the sender's is left in it"
                #:expect (assq-ref addressee-less
                                  'last-error)
                #:got "misc-error"))))

;;; ====== a whole sweep ======
;;;
;;; A sweep is the processor, the claim and the batch in one call: it puts back
;;; what a stopped worker left processing, takes the pending rows, marks them
;;; processing, runs them, and answers how many it ran.  It spawns fibers, so it
;;; runs in a suite of its own that veritas does not run concurrently -- and as
;;; one test, because each sweep sees whatever the one before it left pending.
;;; The rows below name a template pingwing does not know, so no message is
;;; built and nothing leaves the machine.

(insert-task repository
             (task #:id "sweep-a"
                   #:template "a-template-from-the-future"
                   #:created-at 10))

(insert-task repository
             (task #:id "sweep-b"
                   #:template "a-template-from-the-future"
                   #:created-at 11))

(define sweep-suite
  (suite "a whole sweep"
    #:concurrent? #f
    (test "a sweep runs the pending rows, then only what it put back"
      ;; The two pending rows of this spec, and nothing else: the processor left
      ;; its own rows failed, so the queue is exactly these two.
      (let ((first-run (run-sweep #:task-repo repository
                                  #:settings settings)))
        (assert-equal #:name
         "both pending tasks were run"
         #:expect 2
         #:got first-run)
        (assert-equal #:name
         "and each row says how its task ended"
         #:expect '("failed" "failed")
         #:got (list (status-of "sweep-a") (status-of "sweep-b"))))
      (assert-equal #:name
       "a sweep of an empty queue runs nothing"
       #:expect 0
       #:got (run-sweep #:task-repo repository #:settings settings))
      ;; A row a worker never came back from: older than the staleness the
      ;; settings name, so the next sweep puts it back -- and then runs it.
      (insert-task repository
                   (task #:id "stale-by-sweep"
                         #:status "processing"
                         #:template "a-template-from-the-future"
                         #:created-at 20
                         #:updated-at 60))
      (assert-equal #:name
       "the requeued row is the one task the next sweep ran"
       #:expect 1
       #:got (run-sweep #:task-repo repository #:settings settings))
      (assert-equal #:name
       "and it went through the processor like any other"
       #:expect "failed"
       #:got (status-of "stale-by-sweep")))))

(define (spec)
  (veritas-run batching-suite templates-suite processing-suite sweep-suite))
