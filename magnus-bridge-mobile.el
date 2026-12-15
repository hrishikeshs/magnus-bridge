;;; magnus-bridge-mobile.el --- Export Magnus read state to Bridge -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Hrishikesh S
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; This module builds the read-only Mobile Magnus projection and publishes it
;; through the active magnus-bridge lease.  Magnus remains authoritative; the
;; Bridge daemon keeps only a bounded in-memory replacement snapshot.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'seq)
(require 'subr-x)

;; The main adapter owns transport and lifecycle.  These are late-bound so the
;; exporter remains independently testable under `emacs -Q'.
(declare-function magnus-bridge--request "magnus-bridge"
                  (method path body callback))
(declare-function magnus-bridge--fail-rehello "magnus-bridge" ())
(defvar magnus-bridge--connected)
(defvar magnus-bridge--contacts)
(defvar magnus-bridge--generation)
(defvar magnus-bridge--lease)

;; Magnus registry, health, coordination, expertise, and review APIs.
(declare-function magnus-instances-list "magnus-instances" ())
(declare-function magnus-instance-id "magnus-instances" (instance))
(declare-function magnus-instance-name "magnus-instances" (instance))
(declare-function magnus-instance-directory "magnus-instances" (instance))
(declare-function magnus-instance-provider "magnus-instances" (instance))
(declare-function magnus-instance-status "magnus-instances" (instance))
(declare-function magnus-instance-created-at "magnus-instances" (instance))
(declare-function magnus-instance-purged-at "magnus-instances" (instance))
(declare-function magnus-instance-effective-kind "magnus-instances" (instance))
(declare-function magnus-health-get "magnus-health" (instance))
(declare-function magnus-coord-agent-busy-p "magnus-coord" (instance))
(declare-function magnus--agents-index-get "magnus" (directory name))
(defvar magnus-attention-queue)
(defvar magnus-coord--do-not-disturb)

(declare-function magnus-review-list "magnus-review" ())
(declare-function magnus-review-id "magnus-review" (review))
(declare-function magnus-review-project-root "magnus-review" (review))
(declare-function magnus-review-author-instance-id "magnus-review" (review))
(declare-function magnus-review-author-name "magnus-review" (review))
(declare-function magnus-review-reviewer-name "magnus-review" (review))
(declare-function magnus-review-reviewer-provider "magnus-review" (review))
(declare-function magnus-review-task "magnus-review" (review))
(declare-function magnus-review-lifecycle "magnus-review" (review))
(declare-function magnus-review-updated-at "magnus-review" (review))
(declare-function magnus-review-rounds "magnus-review" (review))
(declare-function magnus-review-execution "magnus-review" (review))
(declare-function magnus-review-read-state "magnus-review" (review))
(declare-function magnus-review-read-verified-result "magnus-review"
                  (review round))
(declare-function magnus-review-round-report-path "magnus-review"
                  (review round))
(declare-function magnus-review-scope-number "magnus-review" (round))
(declare-function magnus-review-round-completed-at "magnus-review" (round))
(declare-function magnus-review-scope-created-at "magnus-review" (round))
(declare-function magnus-review-round-verdict "magnus-review" (round))
(declare-function magnus-review-round-finding-count "magnus-review" (round))

(defgroup magnus-bridge-mobile nil
  "Read-only Mobile Magnus projection for Bridge."
  :group 'magnus-bridge
  :prefix "magnus-bridge-mobile-")

(defcustom magnus-bridge-mobile-publish-interval 5
  "Seconds between checks for Mobile Magnus projection changes."
  :type 'number
  :group 'magnus-bridge-mobile)

(defcustom magnus-bridge-mobile-workspace-roots '("~/workspace")
  "Parent directories scanned one level deep for candidate repositories.
Real non-hidden, non-symlink child directories under existing roots are
added to the exported Mobile Magnus project allowlist so new agents can
be spawned into repositories that currently have zero Magnus instances."
  :type '(repeat directory)
  :group 'magnus-bridge-mobile)

(defconst magnus-bridge-mobile--schema-version 1)
(defconst magnus-bridge-mobile--max-agents 500)
(defconst magnus-bridge-mobile--max-reviews 500)
(defconst magnus-bridge-mobile--max-projects 250)
(defconst magnus-bridge-mobile--max-root-entries 512)
(defconst magnus-bridge-mobile--max-rounds 100)
(defconst magnus-bridge-mobile--max-findings 500)
(defconst magnus-bridge-mobile--max-expertise 32)
(defconst magnus-bridge-mobile--max-markdown-bytes (* 512 1024))
(defconst magnus-bridge-mobile--max-finding-body-bytes (* 32 1024))
(defconst magnus-bridge-mobile--max-detail-bytes (* 4 1024 1024))
(defconst magnus-bridge-mobile--max-coord-bytes (* 2 1024 1024))

(defvar magnus-bridge-mobile-snapshot-function
  #'magnus-bridge-mobile-build-snapshot
  "Function returning the current JSON-ready projection content.")

(defvar magnus-bridge-mobile--timer nil)
(defvar magnus-bridge-mobile--generation nil)
(defvar magnus-bridge-mobile--seq 0)
(defvar magnus-bridge-mobile--sent-digest nil)
(defvar magnus-bridge-mobile--inflight nil)
(defvar magnus-bridge-mobile--queued nil)
(defvar magnus-bridge-mobile--review-errors (make-hash-table :test #'equal))

(defun magnus-bridge-mobile--json-bool (value)
  "Return JSON boolean representation for VALUE."
  (if value t :false))

(defun magnus-bridge-mobile--json-null (value)
  "Return VALUE for `json-serialize', encoding nil as `:null'."
  (if (null value) :null value))

(defun magnus-bridge-mobile--symbol-name (value &optional fallback)
  "Return VALUE as a string, or FALLBACK."
  (cond ((symbolp value) (symbol-name value))
        ((stringp value) value)
        (t fallback)))

(defun magnus-bridge-mobile--truncate (value max-bytes)
  "Return string VALUE bounded to MAX-BYTES of UTF-8."
  (let ((text (if (stringp value) value (format "%s" (or value "")))))
    (if (<= (string-bytes text) max-bytes)
        text
      (let ((low 0) (high (length text)))
        (while (< low high)
          (let ((mid (/ (+ low high 1) 2)))
            (if (<= (string-bytes (substring text 0 mid)) max-bytes)
                (setq low mid)
              (setq high (1- mid)))))
        (substring text 0 low)))))

(defun magnus-bridge-mobile--timestamp (value)
  "Return VALUE as an RFC3339 timestamp, or nil."
  (cond
   ((null value) nil)
   ((and (stringp value)
         (string-match-p
          "\\`[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}T" value))
    value)
   (t (condition-case nil
          (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" value t)
        (error nil)))))

(defun magnus-bridge-mobile--canonical-directory (directory)
  "Return stable physical spelling of DIRECTORY."
  (condition-case nil
      (directory-file-name (file-truename (expand-file-name directory)))
    (error (directory-file-name (expand-file-name directory)))))

(defun magnus-bridge-mobile--project-id (directory)
  "Return stable project identity for DIRECTORY."
  (secure-hash 'sha256 (magnus-bridge-mobile--canonical-directory directory)))

(defun magnus-bridge-mobile--real-directory-p (path)
  "Return non-nil when PATH names an existing non-symlink directory."
  (and (stringp path)
       (not (string-empty-p path))
       (ignore-errors
         (and (not (file-symlink-p path))
              (file-directory-p path)))))

(defun magnus-bridge-mobile--git-repo-p (directory)
  "Return non-nil when DIRECTORY contains a `.git' directory or worktree file."
  (let ((git (expand-file-name ".git" directory)))
    (ignore-errors
      (and (not (file-symlink-p git))
           (file-exists-p git)))))

(defun magnus-bridge-mobile--discover-workspace-directories ()
  "Return prioritized one-level child directories under workspace roots."
  (let (git-dirs other-dirs)
    (dolist (raw-root magnus-bridge-mobile-workspace-roots)
      (when (stringp raw-root)
        (let ((expanded (ignore-errors
                          (directory-file-name (expand-file-name raw-root)))))
          (when (and expanded
                     (not (member expanded '("" "/")))
                     (magnus-bridge-mobile--real-directory-p expanded))
            (let ((entries
                   (condition-case nil
                       (seq-take (directory-files expanded nil "\\`[^.]")
                                 magnus-bridge-mobile--max-root-entries)
                     (error nil))))
              (dolist (name entries)
                (let ((child (expand-file-name name expanded)))
                  (when (magnus-bridge-mobile--real-directory-p child)
                    (let ((canonical
                           (magnus-bridge-mobile--canonical-directory child)))
                      (if (magnus-bridge-mobile--git-repo-p canonical)
                          (push canonical git-dirs)
                        (push canonical other-dirs)))))))))))
    (delete-dups
     (append (sort git-dirs #'string<)
             (sort other-dirs #'string<)))))

(defun magnus-bridge-mobile--contact-map ()
  "Return Magnus instance ID to Bridge contact ID mapping."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (contact magnus-bridge--contacts table)
      (when (and (stringp (plist-get contact :instance-id))
                 (stringp (plist-get contact :id)))
        (puthash (plist-get contact :instance-id)
                 (plist-get contact :id) table)))))

(defun magnus-bridge-mobile--attention-count (instance)
  "Return pending attention count belonging to INSTANCE."
  (if (and (boundp 'magnus-attention-queue)
           (member (magnus-instance-id instance) magnus-attention-queue))
      1
    0))

(defun magnus-bridge-mobile--expertise (instance)
  "Return bounded expertise vector for INSTANCE."
  (let* ((directory (magnus-instance-directory instance))
         (name (magnus-instance-name instance))
         (tags (and (fboundp 'magnus--agents-index-get)
                    (ignore-errors
                      (magnus--agents-index-get directory name))))
         (items (cond
                 ((stringp tags)
                  (split-string tags "[,;]" t "[[:space:]]+"))
                 ((listp tags) tags)
                 (t nil))))
    (vconcat
     (mapcar (lambda (tag)
               (magnus-bridge-mobile--truncate tag 128))
             (seq-take items
                       magnus-bridge-mobile--max-expertise)))))

(defun magnus-bridge-mobile--safe-id (value fallback)
  "Return bounded Bridge-safe ID for VALUE, or FALLBACK when it is blank."
  (let* ((raw (magnus-bridge-mobile--truncate value 160))
         (safe (replace-regexp-in-string "[^A-Za-z0-9_.-]+" "-" raw))
         (safe (replace-regexp-in-string "\\`-+\\|-+\\'" "" safe)))
    (if (string-empty-p safe) fallback safe)))

(defun magnus-bridge-mobile--agent (instance contacts)
  "Return JSON-ready agent row for INSTANCE using CONTACTS."
  (let* ((id (magnus-instance-id instance))
         (directory (magnus-bridge-mobile--canonical-directory
                     (magnus-instance-directory instance)))
         (status (magnus-bridge-mobile--symbol-name
                  (magnus-instance-status instance) "stopped"))
         (health (and (fboundp 'magnus-health-get)
                      (ignore-errors (magnus-health-get instance)))))
    `((id . ,id)
      (bridge_contact_id . ,(magnus-bridge-mobile--json-null
                             (gethash id contacts)))
      (name . ,(magnus-bridge-mobile--truncate
                (magnus-instance-name instance) 256))
      (directory . ,(magnus-bridge-mobile--truncate directory 4096))
      (project_id . ,(magnus-bridge-mobile--project-id directory))
      (provider . ,(magnus-bridge-mobile--symbol-name
                    (magnus-instance-provider instance) "claude"))
      (model . :null)
      (kind . ,(magnus-bridge-mobile--symbol-name
                (if (fboundp 'magnus-instance-effective-kind)
                    (magnus-instance-effective-kind instance)
                  'interactive)
                "interactive"))
      (status . ,status)
      (health . ,(magnus-bridge-mobile--json-null
                  (and health (magnus-bridge-mobile--symbol-name health))))
      (expertise . ,(magnus-bridge-mobile--expertise instance))
      (attention_count . ,(magnus-bridge-mobile--attention-count instance))
      (busy . ,(magnus-bridge-mobile--json-bool
                (and (fboundp 'magnus-coord-agent-busy-p)
                     (ignore-errors
                       (magnus-coord-agent-busy-p instance)))))
      (created_at . ,(magnus-bridge-mobile--json-null
                      (magnus-bridge-mobile--timestamp
                       (magnus-instance-created-at instance))))
      (purged_at . ,(magnus-bridge-mobile--json-null
                     (magnus-bridge-mobile--timestamp
                      (magnus-instance-purged-at instance)))))))

(defun magnus-bridge-mobile--section-lines (text heading)
  "Return lines in TEXT under markdown HEADING until the next level-2 heading."
  (let ((lines (split-string text "\n")) collecting result)
    (dolist (line lines (nreverse result))
      (cond
       ((string= line (concat "## " heading)) (setq collecting t))
       ((and collecting (string-prefix-p "## " line)) (setq collecting nil))
       (collecting (push line result))))))

(defun magnus-bridge-mobile--coord-summary (directory)
  "Return compact coordination summary for DIRECTORY."
  (let ((file (expand-file-name ".magnus-coord.md" directory)))
    (if (not (file-readable-p file))
        '((available . :false) (updated_at . :null)
          (active_work_count . 0) (decision_count . 0)
          (discovery_count . 0))
      (condition-case nil
          (let* ((attrs (file-attributes file))
                 (text (with-temp-buffer
                         (insert-file-contents
                          file nil 0 magnus-bridge-mobile--max-coord-bytes)
                         (buffer-string)))
                 (active-lines
                  (magnus-bridge-mobile--section-lines text "Active Work"))
                 (active
                  (cl-count-if
                   (lambda (line)
                     (and (string-prefix-p "|" line)
                          (not (string-match-p
                                "^|[[:space:]-]*Agent[[:space:]]*|" line))
                          (not (string-match-p "^|[-: |]+$" line))))
                   active-lines))
                 (count-bullets
                  (lambda (heading)
                    (cl-count-if
                     (lambda (line) (string-match-p "^[[:space:]]*-[[:space:]]" line))
                     (magnus-bridge-mobile--section-lines text heading)))))
            `((available . t)
              (updated_at . ,(magnus-bridge-mobile--json-null
                              (magnus-bridge-mobile--timestamp
                               (file-attribute-modification-time attrs))))
              (active_work_count . ,active)
              (decision_count . ,(funcall count-bullets "Decisions"))
              (discovery_count . ,(funcall count-bullets "Discoveries"))))
        (error
         '((available . :false) (updated_at . :null)
           (active_work_count . 0) (decision_count . 0)
           (discovery_count . 0)))))))

(defun magnus-bridge-mobile--project (directory agents)
  "Return project row for DIRECTORY and AGENTS."
  (let* ((canonical (magnus-bridge-mobile--canonical-directory directory))
         (members
          (cl-remove-if-not
           (lambda (agent)
             (string= canonical (alist-get 'directory agent)))
           agents)))
    `((id . ,(magnus-bridge-mobile--project-id canonical))
      (name . ,(magnus-bridge-mobile--truncate
                (file-name-nondirectory canonical) 256))
      (directory . ,(magnus-bridge-mobile--truncate canonical 4096))
      (agent_count . ,(length members))
      (active_count . ,(cl-count-if
                        (lambda (agent)
                          (member (alist-get 'status agent)
                                  '("running" "suspended")))
                        members))
      (attention_count . ,(cl-loop for agent in members
                                   sum (alist-get 'attention_count agent)))
      (coord . ,(magnus-bridge-mobile--coord-summary canonical)))))

(defun magnus-bridge-mobile--reviewer-agent-id (review instances)
  "Best-effort durable reviewer ID for REVIEW from INSTANCES."
  (let ((name (magnus-review-reviewer-name review))
        (root (magnus-bridge-mobile--canonical-directory
               (magnus-review-project-root review))))
    (when (stringp name)
      (when-let* ((match
                   (cl-find-if
                    (lambda (instance)
                      (and (string= name (magnus-instance-name instance))
                           (string= root
                                    (magnus-bridge-mobile--canonical-directory
                                     (magnus-instance-directory instance)))))
                    instances)))
        (magnus-instance-id match)))))

(defun magnus-bridge-mobile--review-summary (review instances)
  "Return JSON-ready compact summary for REVIEW, resolving from INSTANCES."
  (let* ((rounds (magnus-review-rounds review))
         (latest (car (last rounds)))
         (author-name (magnus-review-author-name review))
         (task (magnus-review-task review))
         (state (if (eq (magnus-review-lifecycle review) 'archived)
                    "archived"
                  (magnus-bridge-mobile--symbol-name
                   (magnus-review-execution review) "idle"))))
    `((id . ,(magnus-review-id review))
      (project_id . ,(magnus-bridge-mobile--project-id
                      (magnus-review-project-root review)))
      (author_agent_id . ,(magnus-bridge-mobile--json-null
                           (magnus-review-author-instance-id review)))
      (author_name . ,(magnus-bridge-mobile--json-null author-name))
      (reviewer_agent_id . ,(magnus-bridge-mobile--json-null
                             (magnus-bridge-mobile--reviewer-agent-id
                              review instances)))
      (reviewer_name . ,(magnus-bridge-mobile--json-null
                         (magnus-review-reviewer-name review)))
      (reviewer_provider . ,(magnus-bridge-mobile--json-null
                             (magnus-bridge-mobile--symbol-name
                              (magnus-review-reviewer-provider review))))
      (title . ,(magnus-bridge-mobile--truncate
                 (or task
                     (and author-name (format "Review of %s" author-name))
                     (format "Review %s" (magnus-review-id review)))
                 512))
      (state . ,(magnus-bridge-mobile--truncate state 64))
      (unread . ,(magnus-bridge-mobile--json-bool
                  (eq (magnus-review-read-state review) 'unread)))
      (round_count . ,(length rounds))
      (latest_round . ,(if latest (magnus-review-scope-number latest) 0))
      (finding_count . ,(if latest
                            (magnus-review-round-finding-count latest)
                          0))
      (updated_at . ,(magnus-bridge-mobile--json-null
                      (magnus-bridge-mobile--timestamp
                       (magnus-review-updated-at review)))))))

(defun magnus-bridge-mobile--read-report (review round result)
  "Return bounded markdown for REVIEW ROUND, falling back to RESULT summary."
  (let ((path (and (fboundp 'magnus-review-round-report-path)
                   (ignore-errors
                     (magnus-review-round-report-path review round)))))
    (magnus-bridge-mobile--truncate
     (or (and path (file-readable-p path)
              (condition-case nil
                  (with-temp-buffer
                    (insert-file-contents
                     path nil 0 (1+ magnus-bridge-mobile--max-markdown-bytes))
                    (buffer-string))
                (error nil)))
         (alist-get 'summary result)
         "Review result unavailable")
     magnus-bridge-mobile--max-markdown-bytes)))

(defun magnus-bridge-mobile--finding (finding)
  "Return bounded Mobile Magnus row for canonical FINDING."
  `((id . ,(magnus-bridge-mobile--safe-id
            (alist-get 'id finding) "finding"))
    (severity . ,(magnus-bridge-mobile--truncate
                  (or (alist-get 'severity finding) "note") 32))
    (title . ,(magnus-bridge-mobile--truncate
               (or (alist-get 'title finding) "Untitled finding") 512))
    (body . ,(magnus-bridge-mobile--truncate
              (or (alist-get 'explanation finding) "")
              magnus-bridge-mobile--max-finding-body-bytes))
    (status . "open")))

(defun magnus-bridge-mobile--review-round (review round)
  "Return bounded detail row for REVIEW ROUND, or nil on invalid evidence."
  (let ((key (format "%s:%s" (magnus-review-id review)
                     (ignore-errors (magnus-review-scope-number round)))))
    (condition-case err
        (let* ((result (magnus-review-read-verified-result review round))
             (raw-findings (alist-get 'findings result))
             (findings (seq-take (append raw-findings nil)
                                 magnus-bridge-mobile--max-findings)))
          (remhash key magnus-bridge-mobile--review-errors)
          `((number . ,(magnus-review-scope-number round))
            (state . ,(magnus-bridge-mobile--truncate
                       (magnus-bridge-mobile--symbol-name
                        (magnus-review-round-verdict round) "unknown") 64))
            (created_at . ,(magnus-bridge-mobile--json-null
                            (magnus-bridge-mobile--timestamp
                             (or (magnus-review-round-completed-at round)
                                 (magnus-review-scope-created-at round)))))
            (markdown . ,(magnus-bridge-mobile--read-report review round result))
            (findings . ,(vconcat
                          (mapcar #'magnus-bridge-mobile--finding findings)))))
      (error
       (unless (gethash key magnus-bridge-mobile--review-errors)
         (puthash key t magnus-bridge-mobile--review-errors)
         (message "magnus-bridge: omitting unreadable review %s round %s: %s"
                  (magnus-review-id review)
                  (ignore-errors (magnus-review-scope-number round))
                  (error-message-string err)))
       nil))))

(defun magnus-bridge-mobile--review-detail (review)
  "Return bounded detail row for REVIEW."
  (let* ((all-rounds (magnus-review-rounds review))
         (selected-rounds
          (if (> (length all-rounds) magnus-bridge-mobile--max-rounds)
              (nthcdr (- (length all-rounds)
                         magnus-bridge-mobile--max-rounds)
                      all-rounds)
            all-rounds))
         (rounds
         (delq nil
               (mapcar
                (lambda (round)
                  (magnus-bridge-mobile--review-round review round))
                selected-rounds))))
    `((id . ,(magnus-review-id review))
      (rounds . ,(vconcat rounds)))))

(defun magnus-bridge-mobile-build-snapshot ()
  "Build bounded JSON-ready Mobile Magnus projection content."
  (let* ((all-instances (if (fboundp 'magnus-instances-list)
                            (seq-take (magnus-instances-list)
                                      magnus-bridge-mobile--max-agents)
                          nil))
         (candidate-reviews (if (fboundp 'magnus-review-list)
                                (seq-take (magnus-review-list)
                                          magnus-bridge-mobile--max-reviews)
                              nil))
         (active-directories
          (sort
           (delete-dups
            (append
             (mapcar (lambda (instance)
                       (magnus-bridge-mobile--canonical-directory
                        (magnus-instance-directory instance)))
                     all-instances)
             (mapcar (lambda (review)
                       (magnus-bridge-mobile--canonical-directory
                        (magnus-review-project-root review)))
                     candidate-reviews)))
           #'string<))
         (discovered-directories
          (magnus-bridge-mobile--discover-workspace-directories))
         (directories
          (seq-take
           (delete-dups (append active-directories discovered-directories))
           magnus-bridge-mobile--max-projects))
         (allowed (make-hash-table :test #'equal))
         (_ (dolist (directory directories)
              (puthash directory t allowed)))
         (instances
          (cl-remove-if-not
           (lambda (instance)
             (gethash (magnus-bridge-mobile--canonical-directory
                       (magnus-instance-directory instance))
                      allowed))
           all-instances))
         (all-reviews
          (cl-remove-if-not
           (lambda (review)
             (gethash (magnus-bridge-mobile--canonical-directory
                       (magnus-review-project-root review))
                      allowed))
           candidate-reviews))
         (contacts (magnus-bridge-mobile--contact-map))
         (agents (sort (mapcar (lambda (instance)
                                 (magnus-bridge-mobile--agent instance contacts))
                               instances)
                       (lambda (left right)
                         (string< (alist-get 'id left)
                                  (alist-get 'id right)))))
         (reviews (sort (mapcar (lambda (review)
                                  (magnus-bridge-mobile--review-summary
                                   review instances))
                                all-reviews)
                        (lambda (left right)
                          (string< (alist-get 'id left)
                                   (alist-get 'id right)))))
         (projects
          (sort (mapcar (lambda (directory)
                          (magnus-bridge-mobile--project directory agents))
                        directories)
                (lambda (left right)
                  (string< (alist-get 'id left) (alist-get 'id right)))))
         (details nil)
         (detail-bytes 0))
    ;; The daemon enforces one total off-SSE detail budget.  Keep exporter
    ;; output beneath it so one unusually large historical review cannot make
    ;; the entire otherwise-useful roster snapshot fail validation.
    (dolist (review all-reviews)
      (let* ((detail (magnus-bridge-mobile--review-detail review))
             (bytes (string-bytes (json-serialize detail))))
        (when (<= (+ detail-bytes bytes)
                  magnus-bridge-mobile--max-detail-bytes)
          (push detail details)
          (setq detail-bytes (+ detail-bytes bytes)))))
    `((schema_version . ,magnus-bridge-mobile--schema-version)
      (dnd . ,(magnus-bridge-mobile--json-bool
               (and (boundp 'magnus-coord--do-not-disturb)
                    magnus-coord--do-not-disturb)))
      (attention_count . ,(if (boundp 'magnus-attention-queue)
                              (length magnus-attention-queue)
                            0))
      (agents . ,(vconcat agents))
      (reviews . ,(vconcat reviews))
      (projects . ,(vconcat projects))
      (review_details . ,(vconcat (nreverse details))))))

(defun magnus-bridge-mobile--digest (content)
  "Return stable digest of JSON-ready CONTENT."
  (secure-hash 'sha256 (json-serialize content)))

(defun magnus-bridge-mobile--send (generation content digest)
  "Send CONTENT with DIGEST under GENERATION."
  (let* ((seq (1+ magnus-bridge-mobile--seq))
         (body (append `((lease . ,magnus-bridge--lease)
                         (seq . ,seq)
                         (generated_at . ,(format-time-string
                                           "%Y-%m-%dT%H:%M:%S.%3NZ" nil t)))
                       content)))
    (setq magnus-bridge-mobile--inflight
          (list :generation generation :seq seq :digest digest))
    (magnus-bridge--request
     "POST" "/local/transport/magnus/snapshot" body
     (lambda (code _response)
       (when (and (equal generation magnus-bridge-mobile--generation)
                  (= generation magnus-bridge--generation))
         (setq magnus-bridge-mobile--inflight nil)
         (cond
          ((eql code 200)
           (setq magnus-bridge-mobile--seq seq
                 magnus-bridge-mobile--sent-digest digest)
           (when-let* ((queued magnus-bridge-mobile--queued))
             (setq magnus-bridge-mobile--queued nil)
             (unless (equal (cdr queued) digest)
               (magnus-bridge-mobile--send
                generation (car queued) (cdr queued)))))
          ((memq code '(401 410))
           (setq magnus-bridge-mobile--queued nil)
           (magnus-bridge--fail-rehello))
          (t
           (message "magnus-bridge: Mobile Magnus snapshot rejected (HTTP %s)"
                    code))))))))

(defun magnus-bridge-mobile--publish (generation)
  "Publish a changed projection for GENERATION."
  (when (and (equal generation magnus-bridge-mobile--generation)
             (= generation magnus-bridge--generation)
             magnus-bridge--connected
             (stringp magnus-bridge--lease))
    (condition-case err
        (let* ((content (funcall magnus-bridge-mobile-snapshot-function))
               (digest (magnus-bridge-mobile--digest content)))
          (if magnus-bridge-mobile--inflight
              (if (equal digest
                         (plist-get magnus-bridge-mobile--inflight :digest))
                  ;; A state that changed while the request was in flight has
                  ;; returned to the exact in-flight replacement.  Drop the
                  ;; now-stale queued intermediate state.
                  (setq magnus-bridge-mobile--queued nil)
                (setq magnus-bridge-mobile--queued (cons content digest)))
            (unless (equal digest magnus-bridge-mobile--sent-digest)
              ;; A prior failed request may have left an obsolete queued
              ;; replacement.  This freshly rebuilt content is authoritative.
              (setq magnus-bridge-mobile--queued nil)
              (magnus-bridge-mobile--send generation content digest))))
      (error
       (message "magnus-bridge: Mobile Magnus snapshot failed: %s"
                (error-message-string err))))))

(defun magnus-bridge-mobile-start (generation)
  "Start projection publishing under transport GENERATION."
  (magnus-bridge-mobile-stop)
  (setq magnus-bridge-mobile--generation generation
        magnus-bridge-mobile--seq 0
        magnus-bridge-mobile--sent-digest nil
        magnus-bridge-mobile--inflight nil
        magnus-bridge-mobile--queued nil
        magnus-bridge-mobile--timer
        (run-at-time 0 magnus-bridge-mobile-publish-interval
                     #'magnus-bridge-mobile--publish generation)))
  (clrhash magnus-bridge-mobile--review-errors)

(defun magnus-bridge-mobile-stop ()
  "Stop projection publishing and invalidate pending callbacks."
  (when (timerp magnus-bridge-mobile--timer)
    (cancel-timer magnus-bridge-mobile--timer))
  (setq magnus-bridge-mobile--timer nil
        magnus-bridge-mobile--generation nil
        magnus-bridge-mobile--inflight nil
        magnus-bridge-mobile--queued nil))

(provide 'magnus-bridge-mobile)

;;; magnus-bridge-mobile.el ends here
