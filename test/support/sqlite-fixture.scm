;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; A throwaway SQLite file for a spec to read and write.
;;;
;;; The schema is the project's own migrations, applied by mutastructura, rather
;;; than a CREATE TABLE restated here: a spec that builds the database the way a
;;; deployment does fails the day a migration and a repository disagree, which
;;; is the reading a spec of the repository is for.  Mutastructura is also the
;;; thing that makes the ledger table, and a migration reads it: the one that
;;; forgets the stale row of a mutastructura 0.8 ledger and the one that
;;; realigns a checksum both work on a row, so a database built by piping the
;;; files into sqlite3 would fail on the table that is not there.  The file
;;; lives under the temporary directory and is deleted and rebuilt every time a
;;; spec asks for it, so a run that stopped halfway cannot leave a half-migrated
;;; database behind for the next one.
;;;
;;; This is not a spec: the veritas runner only loads what sits under
;;; test/veritas/<type>/, and this module is the fixture those specs share.

(define-module (support sqlite-fixture)
  #:use-module (ice-9 format)
  #:export (make-test-database migrations-directory))

(define migrations-directory
  "resources/migrations/sqlite")

(define (delete-if-present path)
  (when (file-exists? path)
    (delete-file path)))

(define (make-test-database name)
  "Build a fresh SQLITE file named NAME under TMPDIR, and answer its path.

The migrations are applied with the same tool and the same arguments a
deployment's `maak migrate' gives it, so the file a spec gets is the one a
deployment ends up with."
  (let ((path (string-append (or (getenv "TMPDIR") "/tmp") "/" name))
        (log (string-append (or (getenv "TMPDIR") "/tmp") "/" name
                            "-migrate.log")))
    (for-each delete-if-present
              (list path (string-append path "-wal")
                    (string-append path "-shm")))
    (let ((status (system (format #f
                                  "mutastructura --database sqlite3 --connection ~s --migrations ~s > ~s 2>&1"
                                  path migrations-directory log))))
      (unless (zero? status)
        (error "could not apply the pingwing migrations" status
               (catch #t
                      (lambda ()
                        (call-with-input-file log get-string-all))
                      (lambda args ""))))
      (delete-if-present log))
    path))
