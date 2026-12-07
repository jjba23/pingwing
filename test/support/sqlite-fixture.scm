;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; A throwaway SQLite file for a spec to read and write.
;;;
;;; The schema is the project's own migrations, applied by sqlite3, rather than
;;; a CREATE TABLE restated here: a spec that builds the database the way a
;;; deployment does fails the day a migration and a repository disagree, which
;;; is the reading a spec of the repository is for.  The file lives under the
;;; temporary directory and is deleted and rebuilt every time a spec asks for
;;; it, so a run that stopped halfway cannot leave a half-migrated database
;;; behind for the next one.
;;;
;;; This is not a spec: the veritas runner only loads what sits under
;;; test/veritas/<type>/, and this module is the fixture those specs share.

(define-module (support sqlite-fixture)
  #:use-module (ice-9 format)
  #:use-module (ice-9 ftw)
  #:use-module (srfi srfi-1)
  #:use-module (srfi srfi-13)
  #:export (make-test-database migrations-directory))

(define migrations-directory
  "resources/migrations/sqlite")

(define (sql-file? name)
  (string-suffix? ".sql" name))

(define (migration-files)
  "The migrations, oldest first, the way their file names sort."
  (sort (map (lambda (name)
               (string-append migrations-directory "/" name))
             (filter sql-file?
                     (scandir migrations-directory))) string<?))

(define (delete-if-present path)
  (when (file-exists? path)
    (delete-file path)))

(define (make-test-database name)
  "Build a fresh SQLITE file named NAME under TMPDIR, and answer its path.

The migrations are applied in file order, so the file a spec gets is the one a
deployment's `maak migrate' would have produced."
  (let ((path (string-append (or (getenv "TMPDIR") "/tmp") "/" name)))
    (for-each delete-if-present
              (list path (string-append path "-wal")
                    (string-append path "-shm")))
    (for-each (lambda (migration)
                (let ((status (system (format #f "sqlite3 ~s < ~s" path
                                              migration))))
                  (unless (zero? status)
                    (error "could not apply a pingwing migration" migration
                           status))))
              (migration-files))
    path))
