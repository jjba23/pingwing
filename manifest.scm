;; pingwing - the free and open Lisp-powered notification nexus
;;
;; SPDX-License-Identifier: MIT
;; Copyright © Josep Bigorra <jjbigorra@gmail.com>

(use-modules (gnu)
             (gnu packages)
             (guix gexp)
             (guix packages)
             (guix git-download)
             (guix build-system gnu)
             (gnu packages bash)
             (gnu packages curl)
             (gnu packages guile)
             ;; Only the bindings this manifest uses are named: these are the
             ;; names a running Guix may still carry copies of in
             ;; `(gnu packages guile-xyz)', and a `#:select' keeps them from
             ;; colliding with the channel's packages imported below.
             ((gnu packages guile-xyz)
              #:select (guile-ares-rs
                        guile-dbi
                        guile-dbd-sqlite3
                        guile-redis
                        guile-uuid))
             (gnu packages gettext)
             (gnu packages gnupg)
             (gnu packages linux)
             (gnu packages nss)
             (gnu packages password-utils)
             (gnu packages pkg-config)
             (gnu packages sqlite)
             (gnu packages texinfo)
             (gnu packages autotools)
             (gnu packages rust-apps)
             ;; The collection pingwing is built from -- guile-kracht,
             ;; guile-scriba, guile-veritas, guile-bewaking, guile-hygguile,
             ;; mutastructura and guile-dokgen -- is taken from the
             ;; `jointhefreeworld' channel named in channels.scm, which is what
             ;; pins the release of each.  None of them is defined in this file:
             ;; a version bump is a channel pin there, not an edit here.  They
             ;; come after the `(gnu ...)' imports so that, should Guix ever
             ;; carry one of the same names again, the channel's copy is the one
             ;; the name below refers to.
             (jointhefreeworld packages applications)
             (jointhefreeworld packages guile)
             ((guix licenses)
              #:prefix license:))

;; Artanis runs from the tip of upstream's master branch rather than from the
;; 1.3.0 release the pinned channel carries, so it is the one package still
;; defined here: what the pin is worth is that it is upstream's newest, and no
;; channel carries that.  The commit below is the pin; bump it (and the hash)
;; here when a newer master is wanted.  Upstream's `artanis/third-party' json
;; and redis modules are the framework's own thin wrappers around guile-json and
;; guile-redis, which is why both are propagated inputs.
;;
;; `current-logger' is what makes the Adapter of `(scriba artanis)' worth having:
;; it is the seam `ENTRY' installs the deployment's log on, added upstream in
;; "Add customizable logger API" and therefore in this pin.
;;
;; Artanis' own database pool is off (`db.enable' in conf/artanis.conf), since
;; pingwing talks to its SQLite file through guile-sqlite3 and never calls
;; `(artanis db)'; so no phase trims that module's autoload of the guile-dbi
;; names a newer guile-dbi would bring, and no prv/ directory has to exist for a
;; pool nobody opens.
(define-public artanis
  (package
    (name "artanis")
    ;; Upstream's `.ARTANIS-VERSION' still says 1.3.0, so the pin is named
    ;; after the release it is based on.
    (version "1.3.0-git")
    (source
     (origin
       (method git-fetch)
       (uri (git-reference
             (url "https://git.savannah.gnu.org/git/artanis.git")
             (commit "17b157db763e722c6d565c0e44d07dfe83f3d651")))
       (file-name (git-file-name name version))
       (sha256
        (base32 "0ljxpzvd1day787qk34l8l2lyxr2ix54p31488kblqq40rwqmfp7"))))
    (build-system gnu-build-system)
    ;; guile-readline is what the REPL the `art' command opens reads with;
    ;; guile-curl is what `(artanis client)' requests with.
    (propagated-inputs (list guile-json-4 guile-curl guile-readline guile-redis))
    (inputs (list argon2 bash-minimal guile-3.0-latest nspr nss))
    (native-inputs
     (list autoconf
           automake
           gnu-gettext                 ;for 'AC_LIB_LINKFLAGS_FROM_LIBS' macro
           bash-minimal                           ;for the `source' builtin
           pkg-config
           util-linux))                           ;for the `script' command
    (arguments
     `(#:modules (((guix build guile-build-system)
                   #:select (target-guile-effective-version))
                  ,@%default-gnu-modules)
       #:imported-modules ((guix build guile-build-system)
                           ,@%default-gnu-imported-modules)
       #:make-flags
       ;; The site paths are MOD_PATH here rather than (%site-dir), and guile
       ;; is passed by path because this runs before the set-paths phase.
       (let* ((out (assoc-ref %outputs "out"))
              (effective-version (target-guile-effective-version
                                  (assoc-ref %build-inputs "guile")))
              (scm (string-append out "/share/guile/site/" effective-version))
              (go (string-append out "/lib/guile/" effective-version
                                 "/site-ccache")))
         (list (string-append "MOD_PATH=" scm)
               (string-append "MOD_COMPILED_PATH=" go)))
       #:test-target "test"
       #:phases
       (modify-phases %standard-phases
         (add-after 'unpack 'patch-site-dir
           (lambda* (#:key outputs #:allow-other-keys)
             (substitute* "artanis/commands/help.scm"
               (("\\(%site-dir\\)")
                (string-append "\""
                               (assoc-ref outputs "out")
                               "/share/guile/site/"
                               (target-guile-effective-version)
                               "\"")))))
         (add-after 'unpack 'patch-reference-to-libnss
           (lambda* (#:key inputs #:allow-other-keys)
             (substitute* "artanis/security/nss.scm"
               (("ffi-binding \"libnss3\"")
                (string-append
                 "ffi-binding \""
                 (assoc-ref inputs "nss") "/lib/nss/libnss3.so"
                 "\""))
               (("ffi-binding \"libssl3\"")
                (string-append
                 "ffi-binding \"" (assoc-ref inputs "nss") "/lib/nss/libssl3.so\"")))))
         ;; Master hashes passwords with Argon2 through a foreign call, so the
         ;; library is loaded by absolute path just as libnss3 is.
         (add-after 'unpack 'patch-reference-to-libargon2
           (lambda* (#:key inputs #:allow-other-keys)
             (substitute* "artanis/security/passwd.scm"
               (("ffi-binding \"libargon2\"")
                (string-append "ffi-binding \""
                               (assoc-ref inputs "argon2")
                               "/lib/libargon2.so\"")))))
         (add-before 'build 'set-shell
           (lambda _ (setenv "SHELL" "/bin/sh")))
         (add-before 'install 'substitute-root-dir
           (lambda* (#:key outputs #:allow-other-keys)
             (let ((out (assoc-ref outputs "out")))
               (substitute* "Makefile"   ;ignore the execution of bash.bashrc
                 ((" /etc/bash.bashrc") " /dev/null"))
               (substitute* "Makefile"   ;set the root of config files to OUT
                 ((" /etc") (string-append " " out "/etc")))
               (mkdir-p (string-append out "/bin")))))
         (add-after 'install 'wrap-art
           (lambda* (#:key inputs outputs #:allow-other-keys)
             (let* ((out (assoc-ref outputs "out"))
                    (effective-version (target-guile-effective-version))
                    (bin (string-append out "/bin"))
                    (scm (string-append out "/share/guile/site/" effective-version))
                    (go (string-append out "/lib/guile/" effective-version
                                       "/site-ccache")))
               (wrap-program (string-append bin "/art")
                 `("GUILE_LOAD_PATH" ":" prefix
                   (,scm ,(getenv "GUILE_LOAD_PATH")))
                 `("GUILE_LOAD_COMPILED_PATH" ":" prefix
                   (,go ,(getenv "GUILE_LOAD_COMPILED_PATH"))))))))))
    (synopsis "Web application framework written in Guile")
    (description "GNU Artanis is a web application framework written in Guile
Scheme.  A web application framework (WAF) is a software framework that is
designed to support the development of dynamic websites, web applications, web
services and web resources.  The framework aims to alleviate the overhead
associated with common activities performed in web development.  Artanis
provides several tools for web development: database access, templating
frameworks, session management, URL-remapping for RESTful, page caching, and
more.")
    (home-page "https://www.gnu.org/software/artanis/")
    (license (list license:gpl3+ license:lgpl3+)))) ;dual license

(packages->manifest (list (specification->package "make")
                          (specification->package "gettext")
                          guile-next
                          guile-ares-rs
                          artanis
                          guile-hygguile
                          ;; Scriba is the channel's, like the rest of the
                          ;; collection: its 1.2.1 is what carries
                          ;; `(scriba artanis)', the adapter `ENTRY' installs,
                          ;; and `(scriba trace)', which names a request and the
                          ;; task it queued by one id.
                          guile-scriba
                          guile-bewaking
                          guile-uuid
                          guile-kracht
                          ;; The sqlite layer binds its values through
                          ;; guile-sqlite3; guile-dbi (which Artanis uses) can
                          ;; only take a finished SQL string, and so cannot
                          ;; bind one at all.
                          (specification->package "guile-sqlite3")
                          guile-dbi
                          guile-dbd-sqlite3
                          guile-gcrypt
                          guile-veritas
                          mutastructura
                          ;; The reference `maak docs' generates is written by
                          ;; guile-dokgen, which is the channel's too.
                          guile-dokgen
                          (specification->package "texinfo")
                          watchexec
                          sqlite
                          bash-minimal
                          guile-curl))
