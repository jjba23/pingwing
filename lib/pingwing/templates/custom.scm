;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The mail a caller writes itself.  Every other template knows what it is
;;; about -- a reset, a confirmation, an alert, a ticket -- and says so in words
;;; pingwing chose.  This one knows nothing: the caller hands in a heading, the
;;; body, an optional button and an optional closing note, and pingwing supplies
;;; what a caller cannot: the family's look, the footer, and the MIME assembly
;;; that carries it.
;;;
;;; What it does not accept is markup.  Every value arrives as a string and is
;;; escaped by `sxml->xml' where it is written, so a caller that sends
;;; `<script>' sends the eight characters and not an element.  The rule the
;;; library keeps everywhere -- what came in is escaped where it goes out -- is
;;; not suspended because the caller holds the shared secret: the words are the
;;; caller's, the markup stays pingwing's.
;;;
;;; `heading' and `body' are the two without which there is no mail at all, and
;;; the API refuses a custom task that has neither.  `button-label' with
;;; `button-link' adds the family's button, and either one alone is left out
;;; rather than shown half-drawn; `note' is the small print under the rule.

(define-module (pingwing templates custom)
  #:use-module (ice-9 format)
  #:use-module (srfi srfi-1)
  #:use-module (pingwing html)
  #:export (custom-html-template custom-plain-template))

(define (given? value)
  "Whether VALUE is something a caller sent, rather than nothing at all."
  (and (string? value)
       (not (string-null? value))))

;; A body is written as prose: a newline inside a paragraph is the space it
;; stands for, and a blank line ends one.  Reading every newline as a paragraph
;; break would put a gap between the lines a caller had only wrapped.
(define (paragraphs text)
  "TEXT's paragraphs, each joined with the spaces its line breaks stood for."
  (let loop ((lines (string-split (or text "")
                                  #\newline))
             (current '())
             (done '()))
    (define (finish)
      (if (null? current)
          done
          (cons (string-join (reverse current) " ") done)))
    (cond
      ((null? lines)
       (reverse (finish)))
      ((string-null? (string-trim-both (car lines)))
       (loop (cdr lines)
             '()
             (finish)))
      (else
       (loop (cdr lines)
             (cons (string-trim-both (car lines)) current)
             done)))))

;; The two hints a message gives beside its button: the one telling a reader
;; what to do when a client refuses the button, and the link itself, set in the
;; monospaced voice so a copy survives what a client does to a link.
(define (button-hints link)
  (list `(p (@ (class . "pw-muted")
               (style ,(mail-muted-style)))
            ,(gettext
              "If the button does not work, copy and paste this link into your browser:"))
        `(p (@ (class . "pw-mono")
               (style ,(mail-mono-style)))
            ,link)))

(define* (custom-html-template #:key heading body button-label button-link
         note)
  (mail-document->string
   (mail-document
    #:title (or heading "")
    #:content
    (append
     (if (given? heading)
         (list `(h1 (@ (class . "pw-heading")
                       (style ,(mail-heading-style)))
                    ,heading))
         '())
     (map (lambda (paragraph)
            `(p (@ (class . "pw-text")
                   (style ,(mail-text-style)))
                ,paragraph))
          (paragraphs body))
     (if (and (given? button-label)
              (given? button-link))
         (cons (mail-button #:href button-link
                            #:label button-label)
               (button-hints button-link))
         '())
     (if (given? note)
         (list (mail-rule)
               `(p (@ (class . "pw-muted")
                      (style ,(mail-muted-style)))
                   ,note))
         '())))))

(define* (custom-plain-template #:key heading body button-label button-link
         note)
  (string-join
   (append
    (if (given? heading)
        (list heading "")
        '())
    (list (or body ""))
    (if (and (given? button-label)
             (given? button-link))
        (list "" button-label button-link)
        '())
    (if (given? note)
        (list "" note)
        '())
    (list ""
          "----------------------------------"
          (gettext
           "this e-mail was powered by pingwing - the free and open Lisp-powered notification nexus")
          "https://github.com/jjba23/pingwing"
          (gettext "see pingwing's source code on GitHub")))
   "\n"))
