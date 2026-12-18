;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; The service a caller meets: a real Artanis server, on a port of its own,
;;; answering real HTTP requests.
;;;
;;; Everything here is the deployment's own rather than a stand-in: the tree is
;;; copied out of the checkout, `conf/artanis.conf` is the shipped configuration
;;; with only the host, the port and the database file moved, and the database
;;; is built from the project's migrations.  What the spec then does is what a
;;; program that wires itself up to pingwing does -- post a task, read the queue
;;; back -- and what it does not do is what a test must never do: a task naming
;;; a mail server a message could leave for.  The one server the copy names is
;;; this machine's own closed port, so a delivery attempt fails where it stands.
;;;
;;; The server outlives nothing: `with-server' takes it down and removes the
;;; copy however the readings end, so a failed request cannot leave a process
;;; behind.  The assertions compare the captured answers, never a live server.
;;;
;;; This spec is the integration category, which is why the runner looks for it
;;; only when asked for that type -- `maak test' asks for it.

(define-module (veritas integration api-spec)
  #:use-module (veritas veritas)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:use-module (ice-9 format)
  #:use-module (ice-9 threads)
  #:use-module (ice-9 iconv)
  #:use-module (ice-9 textual-ports)
  #:use-module (rnrs bytevectors)
  #:use-module (json)
  #:use-module (web client)
  #:use-module (web response)
  #:use-module (web uri)
  #:use-module (support sqlite-fixture)
  #:export (spec))

;;; ====== where the server runs ======

(define test-port
  (string->number (or (getenv "PINGWING_TEST_PORT") "50078")))

(define host "127.0.0.1")

(define base-url
  (format #f "http://~a:~a" host test-port))

(define temp-root
  (string-append (or (getenv "TMPDIR") "/tmp")
                 "/pingwing-integration-"
                 (number->string (getpid))))

(define app-dir
  (string-append temp-root "/app"))

(define server-log
  (string-append temp-root "/server.log"))

;;; ====== the copy the server runs from ======
;;;
;;; A server started in the checkout would write its route cache into it and
;;; would need the developer's own `env.scm'.  A copy is the same tree with
;;; nothing of anybody's in it; `env.scm' is written here because a deployment
;;; gets one from `maak import-production-env' and the checkout deliberately
;;; carries none.

(define (sh . args)
  (let ((status (apply system* args)))
    (unless (zero? status)
      (error "could not run" args status))))

(define (write-env-scm!)
  (call-with-output-file (string-append app-dir "/env.scm")
    (lambda (port)
      (display "\
;; Written by the integration spec: a mail server that refuses, so a delivery
;; attempt fails instead of sending anything anywhere.
(define-public pingwing-mail-access-key \"integration-key\")
(define-public pingwing-mail-access-secret \"integration-secret\")
(define-public pingwing-mail-access-server \"127.0.0.1\")
(define-public pingwing-mail-access-port 2525)
" port))))

(define (rewrite-line line db-name)
  "LINE with the three settings this spec moves, and every other line as it is."
  (cond
    ((string-prefix? "host.name = " line)
     (format #f "host.name = localhost:~a" test-port))
    ((string-prefix? "host.port = " line)
     (format #f "host.port = ~a" test-port))
    ((string-prefix? "db.name = " line)
     (format #f "db.name = ~a" db-name))
    (else line)))

(define (write-conf! db-name)
  "Write the shipped configuration into the copy, with only the host, the port
and the database file moved."
  (call-with-output-file (string-append app-dir "/conf/artanis.conf")
    (lambda (out)
      (call-with-input-file "conf/artanis.conf"
        (lambda (in)
          (let loop ((line (get-line in)))
            (unless (eof-object? line)
              (display (rewrite-line line db-name) out)
              (newline out)
              (loop (get-line in)))))))))

(define (copy-tree!)
  "Copy the parts of the checkout a server needs into APP-DIR."
  (sh "mkdir" "-p" app-dir)
  (for-each (lambda (path)
              (sh "cp" "-a" path app-dir))
            '("ENTRY" "app" "lib" "conf" "pub" "sys" "resources"))
  ;; Artanis keeps its route cache under tmp/ in the directory it runs from.
  (sh "mkdir" "-p" (string-append app-dir "/tmp/cache")))

;;; ====== starting and stopping it ======

(define (server-log-text)
  "Everything the server wrote."
  (catch #t
         (lambda ()
           (call-with-input-file server-log
             (lambda (port)
               (let loop ((line (get-line port)) (kept '()))
                 (if (eof-object? line)
                     (string-join kept "\n")
                     (loop (get-line port) (append kept (list line))))))))
         (lambda args "")))

(define (port-answers?)
  "Whether a server answers on the integration port, asked the way a caller
asks -- a health request that does not raise."
  (catch #t
         (lambda ()
           (http-get (string->uri (string-append base-url "/api/v1/health")))
           #t)
         (lambda args #f)))

(define* (wait-for-server #:key (tries 600))
  "Wait until the port answers, and fail with the server's own log if it does
not: a server that never came up is a fact about the code, not a timeout."
  (let loop ((left tries))
    (cond ((port-answers?) #t)
          ((zero? left)
           (error "the integration server did not come up" server-log
                  (server-log-text)))
          (else (usleep 100000) (loop (- left 1))))))

(define (spawn-server!)
  "Start `art work' in the copy on a fork of this process, and answer its pid."
  (let ((pid (primitive-fork)))
    (if (zero? pid)
        (begin
          (chdir app-dir)
          (let ((log (open-file server-log "w")))
            (dup->fdes log 1)
            (dup->fdes log 2))
          (execlp "art" "art" "work" "-c" "conf/artanis.conf")
          ;; Only reached when the exec itself failed; the parent reports the
          ;; log either way.
          (primitive-exit 127))
        pid)))

;; SIGTERM and SIGKILL by number: Guile names neither, and the server exits on
;; the first -- Artanis installs a handler for SIGINT only.
(define (stop-server! pid)
  (catch #t (lambda () (kill pid 15)) (lambda args #f))
  (let loop ((left 50))
    (let ((waited (waitpid pid 1)))     ;WNOHANG
      (cond ((not (zero? (car waited))) 'stopped)
            ((zero? left)
             (catch #t (lambda () (kill pid 9)) (lambda args #f))
             (waitpid pid 0)
             'killed)
            (else (usleep 100000) (loop (- left 1)))))))

(define (with-server thunk)
  "Make the copy, build its database, run THUNK with the server up, and take
both down again however THUNK ends.

A request that raises must not leave a server running: nothing else would stop
it, and the run after this one would find its port taken."
  (copy-tree!)
  (when (port-answers?)
    (error "another server already answers on the integration port" test-port
           "stop it, or name a free one in PINGWING_TEST_PORT"))
  (let ((db-file
         (make-test-database (string-append "pingwing-integration-"
                                            (number->string (getpid))
                                            ".db"))))
    (write-env-scm!)
    ;; pingwing appends `.db' to `db.name', so the name is the file without it.
    (write-conf! (string-drop-right db-file 3))
    (let ((pid (spawn-server!)))
      (dynamic-wind
       (lambda () #t)
       (lambda ()
         (wait-for-server)
         (thunk))
       (lambda ()
         (stop-server! pid)
         ;; The database is a sibling of the copy, not inside it, so both go.
         (sh "rm" "-rf" temp-root db-file
             (string-append db-file "-wal")
             (string-append db-file "-shm")))))))

;;; ====== what a caller asks it ======

(define (body-text body)
  "BODY as text: the web client answers with bytes, a string or a port."
  (cond ((string? body) body)
        ((bytevector? body) (utf8->string body))
        (else (get-string-all body))))

(define (parsed text)
  (and (not (string-null? text))
       (json-string->scm text)))

(define (get* path)
  "The status code, the content type and the parsed answer of a GET of PATH."
  (call-with-values (lambda ()
                      (http-get (string->uri (string-append base-url path))))
    (lambda (response body)
      (values (response-code response)
              (response-content-type response)
              (parsed (body-text body))))))

(define (post-task body)
  "The status code and the parsed answer of a POST of BODY to the task API."
  (post-task-with body '()))

(define (post-task-with body headers)
  "The status code and the parsed answer of a POST of BODY with HEADERS.

The headers are how a caller speaks the two things a deployment's log is joined
by: a `traceparent' it is already inside, and the `x-request-id' its own proxy
gave the request."
  (call-with-values (lambda ()
                      (http-post (string->uri
                                  (string-append base-url "/api/v1/tasks"))
                                 #:body body
                                 #:headers (cons '(content-type
                                                   application/json)
                                                 headers)))
    (lambda (response answer)
      (values (response-code response)
              (parsed (body-text answer))))))

(define* (task-body #:key
                    (task-type "send-email")
                    (template "password-reset")
                    (template-vars
                     "{\"system-name\":\"Acme\",\"user\":\"joe@x.y\",\"reset-link\":\"https://acme.invalid/reset/abc\"}")
                    (recipients
                     "[{\"name\":\"Joe\",\"address\":\"j@example.invalid\"}]")
                    (sender-address "n@example.invalid")
                    (subject "reset"))
  "A task as a caller posts one: the fields the API requires, one keyword per
field so a reading can send all of them but one."
  (string-append
   "{\"task-type\":" (scm->json-string task-type)
   ",\"template\":" (scm->json-string template)
   ",\"template-vars\":" template-vars
   ",\"recipients\":" recipients
   (if sender-address
       (string-append ",\"sender-address\":"
                      (scm->json-string sender-address))
       "")
   ",\"subject\":" (scm->json-string subject)
   "}"))

;;; ====== the readings ======
;;;
;;; Taken once, inside the server's lifetime, so every assertion below compares
;;; a value rather than talking to a server.

(define health-code #f)
(define health-content-type #f)
(define health-body #f)
(define unknown-path-code #f)
(define wrong-type-code #f)
(define wrong-type-body #f)
(define unknown-template-code #f)
(define unknown-template-body #f)
(define no-recipients-code #f)
(define no-recipients-body #f)
(define recipient-without-address-code #f)
(define recipient-without-address-body #f)
(define no-sender-code #f)
(define no-sender-body #f)
(define custom-no-heading-code #f)
(define custom-no-heading-body #f)
(define posted-code #f)
(define posted-body #f)
(define list-code #f)
(define list-body #f)
(define worker-claimed? #f)

(define (only-task)
  "The single task the list holds, or #f."
  (and (vector? list-body)
       (= 1 (vector-length list-body))
       (vector-ref list-body 0)))

(define (field-of-task key)
  (and (only-task)
       (assoc-ref (only-task) key)))

;;; ====== the log two threads share ======
;;;
;;; The one task this spec posts arrives inside a trace and under a name, the
;;; way a request from a program that traces its own calls does.  What the
;;; deployment should answer with is the same two ids, three times over: in the
;;; access line Artanis writes, in the line the API writes when it queues the
;;; task, and -- seconds later, on the queue worker's own thread -- in the line
;;; its delivery is logged under.

(define caller-request-id
  (format #f "pingwing-integration-~a" (getpid)))

(define caller-trace-id "a3ce929d0e0e47364bf92f3577b34da6")

(define caller-traceparent
  (format #f "00-~a-00f067aa0ba902b7-01" caller-trace-id))

(define (log-lines-matching needle)
  "The lines of the deployment's log that contain NEEDLE."
  (filter (lambda (line)
            (string-contains line needle))
          (string-split (server-log-text) #\newline)))

(define* (wait-for-log-line needle #:key (tries 40))
  "The first line containing NEEDLE, waited for, or #f when none arrives.

The worker writes its line when it picks the task up, which is after the POST
has been answered: a reading taken in the same breath as the request would be a
reading of a line not yet written."
  (let loop ((left tries))
    (let ((found (log-lines-matching needle)))
      (cond ((pair? found)
             (car found))
            ((zero? left)
             #f)
            (else (usleep 250000) (loop (- left 1)))))))

(define (worker-has-the-task?)
  "Whether the queue row of the posted task has left `pending' for a worker."
  (call-with-values (lambda ()
                      (get* "/api/v1/tasks?limit=50"))
    (lambda (code content-type body)
      (set! list-body body)
      (let ((status (field-of-task "task-status")))
        (and status
             (not (equal? status "pending")))))))

(define (wait-for-worker-line)
  "The line the worker logged the posted task under, or #f when none came."
  (let ((id (and posted-body
                 (assoc-ref posted-body "id"))))
    (and id
         (wait-for-log-line (format #f "task-id=~a" id)))))

;; The line Artanis writes for the POST, the line the API writes when it queues
;; the task, and the line the worker writes for its delivery.
(define access-line #f)
(define queued-line #f)
(define worker-line #f)

(define (message-of body)
  (and (list? body)
       (assoc-ref body "message")))

(define* (poll-until done? #:key (tries 40))
  "Ask DONE? every quarter of a second until it answers true, and answer
whether it ever did: ten seconds is longer than the worker's five-second rest."
  (let loop ((left tries))
    (cond ((done?) #t)
          ((zero? left) #f)
          (else (usleep 250000) (loop (- left 1))))))

(define (take-readings!)
  (call-with-values (lambda () (get* "/api/v1/health"))
    (lambda (code content-type body)
      (set! health-code code)
      (set! health-content-type content-type)
      (set! health-body body)))
  (set! unknown-path-code
        (call-with-values (lambda () (get* "/api/v1/no-such-thing"))
          (lambda (code content-type body) code)))
  (call-with-values (lambda () (post-task (task-body #:task-type "send-sms")))
    (lambda (code body)
      (set! wrong-type-code code)
      (set! wrong-type-body body)))
  (call-with-values (lambda ()
                      (post-task (task-body #:template
                                            "a-template-from-the-future")))
    (lambda (code body)
      (set! unknown-template-code code)
      (set! unknown-template-body body)))
  (call-with-values (lambda () (post-task (task-body #:recipients "[]")))
    (lambda (code body)
      (set! no-recipients-code code)
      (set! no-recipients-body body)))
  ;; The same mistake one level down: a recipient list that is a list, holding
  ;; an object with no address.  Queued, its delivery is an attempt spent on a
  ;; message with nowhere to go.
  (call-with-values (lambda ()
                      (post-task (task-body #:recipients
                                            "[{\"name\":\"Joe\",\"address\":false}]")))
    (lambda (code body)
      (set! recipient-without-address-code code)
      (set! recipient-without-address-body body)))
  (call-with-values (lambda () (post-task (task-body #:sender-address #f)))
    (lambda (code body)
      (set! no-sender-code code)
      (set! no-sender-body body)))
  ;; A custom mail is the client's words, so the two without which there would
  ;; be no mail at all are refused where every other required field is.
  (call-with-values (lambda ()
                      (post-task (task-body #:template "custom"
                                            #:template-vars
                                            "{\"body\":\"nothing to title it with\"}")))
    (lambda (code body)
      (set! custom-no-heading-code code)
      (set! custom-no-heading-body body)))
  ;; The one task this spec does post: nothing is wrong with it, so it is in the
  ;; queue -- and the queue is where the reading below finds it again.  It is
  ;; posted inside a trace and under a name, so the log can be read for both.
  (call-with-values (lambda ()
                      (post-task-with (task-body #:subject
                                                 "a subject with it's apostrophe")
                                      `((traceparent . ,caller-traceparent)
                                        (x-request-id . ,caller-request-id))))
    (lambda (code body)
      (set! posted-code code)
      (set! posted-body body)))
  (call-with-values (lambda () (get* "/api/v1/tasks?limit=50"))
    (lambda (code content-type body)
      (set! list-code code)
      (set! list-body body)))
  ;; The worker is the other half of the deployment, and its start is not
  ;; something the HTTP surface says directly: what says it is the task leaving
  ;; the queue.  A sweep takes the row into `processing' before it tries to send
  ;; anything, so one poll after the five-second rest is enough -- and the row
  ;; stays there while the delivery attempt runs, which is longer than the poll.
  (set! worker-claimed? (poll-until worker-has-the-task?))
  ;; The three lines that should name the request and the delivery it became.
  (set! access-line (wait-for-log-line "POST /api/v1/tasks -> 201"))
  (set! queued-line (wait-for-log-line "queued a send-email task"))
  (set! worker-line (wait-for-worker-line)))

(with-server take-readings!)

;;; ====== the readings ======

(define service-suite
  (suite "the service answers"
         (test "a liveness probe is answered"
               (assert-equal #:name "health answers 200"
                             #:expect 200
                             #:got health-code)
               (assert-equal #:name "and says the service is up"
                             #:expect "ok"
                             #:got (and (list? health-body)
                                        (assoc-ref health-body "status")))
               (assert-equal #:name "and which service it is"
                             #:expect "pingwing"
                             #:got (and (list? health-body)
                                        (assoc-ref health-body "service"))))
         (test "the answer is JSON"
               (assert-equal #:name
                "a caller can read the body as JSON without guessing"
                #:expect '(application/json)
                #:got health-content-type))
         (test "a path nothing routes is a 404"
               (assert-equal #:name "an unknown path is not answered"
                             #:expect 404
                             #:got unknown-path-code))))

(define refusal-suite
  (suite "a request with something wrong in it"
         (test "a task type this deployment does not implement is refused"
               (assert-equal #:name "the whole request is refused, not queued"
                             #:expect 400
                             #:got wrong-type-code)
               (assert-contains #:name "and the answer names the type it got"
                                #:expect (message-of wrong-type-body)
                                #:got "send-sms")
               (assert-contains #:name "and the one it does implement"
                                #:expect (message-of wrong-type-body)
                                #:got "send-email"))
         (test "an unknown template is refused and the known ones are listed"
               (assert-equal #:name "the request is refused"
                             #:expect 400
                             #:got unknown-template-code)
               (assert-contains #:name
                "the answer names the templates a caller may use"
                #:expect (message-of unknown-template-body)
                #:got "password-reset")
               (assert-contains #:name
                "and offers the confirmation one as well"
                #:expect (message-of unknown-template-body)
                #:got "verify-email")
               (assert-contains #:name
                "and the one a client writes itself"
                #:expect (message-of unknown-template-body)
                #:got "custom"))
         (test "a custom mail with nothing to say is refused"
               (assert-equal #:name "a blank custom mail is not queued"
                             #:expect 400
                             #:got custom-no-heading-code)
               (assert-contains #:name
                "and the answer names the value it wants"
                #:expect (message-of custom-no-heading-body)
                #:got "heading"))
         (test "a task with no recipients is refused"
               (assert-equal #:name "an empty recipient list is not a task"
                             #:expect 400
                             #:got no-recipients-code)
               (assert-contains #:name "and the answer says so"
                                #:expect (message-of no-recipients-body)
                                #:got "recipients"))
         (test "a recipient with no address is refused"
               (assert-equal #:name
                             "a mail with nowhere to go is not queued"
                             #:expect 400
                             #:got recipient-without-address-code)
               (assert-contains #:name
                                "and the answer names the recipient it came with"
                                #:expect (message-of
                                          recipient-without-address-body)
                                #:got "address"))
         (test "a task with no sender is refused"
               (assert-equal #:name "a message with no sender is not a task"
                             #:expect 400
                             #:got no-sender-code)
               (assert-contains #:name
                "and the answer says which field is missing"
                #:expect (message-of no-sender-body)
                #:got "sender-address"))))

(define queue-suite
  (suite "a task posted and read back"
         (test "posting a task is answered with its id"
               (assert-equal #:name "a task that was accepted answers 201"
                             #:expect 201
                             #:got posted-code)
               (assert-true (string? (and posted-body
                                          (assoc-ref posted-body "id")))
                            #:name "and the id the queue knows it by")
               (assert-contains #:name "and says what happened to it"
                                #:expect (message-of posted-body)
                                #:got "saved task"))
         (test "the queue lists the task that was posted"
               (assert-equal #:name "the list answers 200"
                             #:expect 200
                             #:got list-code)
               (assert-equal #:name "and holds the one task this spec queued"
                             #:expect (and posted-body
                                           (assoc-ref posted-body "id"))
                             #:got (field-of-task "id"))
               (assert-equal #:name "with the subject it was sent with"
                             #:expect "a subject with it's apostrophe"
                             #:got (field-of-task "subject")))
         (test "the list carries no secret of the task"
               ;; The columns, not the values: a column a task has no value for
               ;; would arrive as `false', which is exactly what a leak of an
               ;; empty list would look like too.
               (assert-not-contains #:name
                "a reset link is not on the way to a browser"
                #:expect (and (only-task)
                              (map car (only-task)))
                #:got "template-vars")
               (assert-not-contains #:name
                "and neither is the recipient list"
                #:expect (and (only-task)
                              (map car (only-task)))
                #:got "recipients"))))

(define worker-suite
  (suite "what runs beside the server"
         (test "the queue worker takes the posted task"
               (assert-true worker-claimed?
                            #:name
                            "a posted task leaves the queue for a worker")
               (assert-equal #:name "and the row says the worker has it"
                             #:expect "processing"
                             #:got (field-of-task "task-status")))))

(define log-suite
  (suite "the log of one request and the delivery it asked for"
         (test "the access line names the request by the id its caller gave it"
               (assert-true (string? access-line)
                            #:name "the deployment wrote an access line")
               (assert-contains #:name "with the status it answered"
                                #:expect access-line
                                #:got "status=201")
               (assert-contains #:name "under the caller's own name for it"
                                #:expect access-line
                                #:got (format #f "request-id=~a"
                                              caller-request-id))
               (assert-contains #:name "and inside the caller's trace"
                                #:expect access-line
                                #:got (format #f "trace-id=~a"
                                              caller-trace-id)))
         (test "the line the API wrote when it queued the task is the same line"
               (assert-true (string? queued-line)
                            #:name "the API reported the task it queued")
               (assert-contains #:name
                "under the same id as the access line"
                #:expect queued-line
                #:got (format #f "request-id=~a" caller-request-id))
               (assert-contains #:name "in the same trace"
                                #:expect queued-line
                                #:got (format #f "trace-id=~a"
                                              caller-trace-id)))
         (test "the worker's lines for the delivery continue that trace"
               (assert-true (string? worker-line)
                            #:name
                            "the worker logged the task it took, by its id")
               (assert-contains #:name
                "in the trace of the request that queued it"
                #:expect worker-line
                #:got (format #f "trace-id=~a" caller-trace-id)))))

(define (spec)
  (veritas-run service-suite refusal-suite queue-suite worker-suite log-suite))
