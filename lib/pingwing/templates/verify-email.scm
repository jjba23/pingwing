;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

;;; Commentary:
;;;
;;; The mail that confirms an address.  An instance that lets a visitor sign up
;;; has to be sure the address is the visitor's before the account can do
;;; anything, and the link in this message is the whole proof: it is sent to the
;;; address, so opening it says the person who reads that mailbox asked for the
;;; account.  The wording says only that -- what confirming grants is the
;;; instance's own business, and a template cannot know it.
;;;
;;; `user' is the address and `username' the name that was typed; either may be
;;; missing, since a caller may ask to confirm an address before a name is
;;; chosen, and a person reading a mail must never see "Hello #f".

(define-module (pingwing templates verify-email)
  #:use-module (ice-9 format)
  #:use-module (pingwing html)
  #:export (verify-email-html-template verify-email-plain-template))

(define* (verify-email-html-template #:key system-name username user
         verify-link)
  (let* ((tree (mail-document #:title (gettext "Confirm your email address")
                              #:content `((h1 (@ (class . "pw-heading")
                                                 (style ,(mail-heading-style)))
                                              ,(format #f "~a ~a"
                                                       (gettext
                                                        "Confirm your email address")
                                                       (or system-name "")))
                                          (p (@ (class . "pw-text")
                                                (style ,(mail-text-style)))
                                             ,(gettext
                                               "This address was typed into a form that asked to use it, and this message is what proves the address is yours. Opening the link below is the only step left; until it is opened, nothing on the account can be used."))
                                          ,(mail-inner (list (mail-facts (list
                                                                          (cons
                                                                           (gettext
                                                                            "Account")
                                                                           (mail-mono
                                                                            (or
                                                                             user
                                                                             "")))
                                                                          (cons
                                                                           (gettext
                                                                            "Name")
                                                                           (mail-mono
                                                                            (or
                                                                             username
                                                                             "")))))))
                                          ,(mail-button #:href (or verify-link
                                                                   "#")
                                                        #:label (gettext
                                                                 "Confirm your email address"))
                                          (p (@ (class . "pw-muted")
                                                (style ,(mail-muted-style)))
                                             ,(gettext
                                               "If the button does not work, copy and paste this link into your browser:"))
                                          (p (@ (class . "pw-mono")
                                                (style ,(mail-mono-style)))
                                             ,(or verify-link ""))
                                          ,(mail-rule)
                                          (p (@ (class . "pw-muted")
                                                (style ,(mail-muted-style)))
                                             ,(gettext
                                               "This message was sent because this address was used to ask for an account. If that was not you, no action is needed and the address is not confirmed.")))))
         (_ tree))
    (mail-document->string tree)))

(define* (verify-email-plain-template #:key system-name username user
         verify-link)
  (let* ((content (list (format #f "~a ~a"
                                (gettext "Confirm your email address:")
                                (or system-name ""))
                        ""
                        (gettext
                         "This address was typed into a form that asked to use it:")
                        (format #f "~a ~a"
                                (gettext "Account:")
                                (or user ""))
                        (format #f "~a ~a"
                                (gettext "Name:")
                                (or username ""))
                        ""
                        (gettext "Follow this link to confirm the address:")
                        (or verify-link "")
                        ""
                        "----------------------------------"
                        (gettext
                         "If you did not ask for this, you can ignore this message.")
                        (gettext
                         "If you had trouble clicking the link, copy and paste it:")
                        (or verify-link "")
                        "----------------------------------"
                        (gettext
                         "this e-mail was powered by pingwing - the free and open Lisp-powered notification nexus")
                        "https://github.com/jjba23/pingwing"
                        (gettext "see pingwing's source code on GitHub"))))
    (string-join content "\n")))
