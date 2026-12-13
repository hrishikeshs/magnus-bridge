;;; magnus-bridge-intents.el --- Apply allowlisted Mobile Magnus intents -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Hrishikesh S
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; This module is the mutation boundary for Mobile Magnus.  It pulls only the
;; daemon's versioned, lease-scoped intent records and maps a fixed action enum
;; onto Magnus APIs.  No Elisp, filesystem path, or terminal key supplied by a
;; remote caller is evaluated here.
;;
;; An executed outcome is cached until Bridge acknowledges its receipt.  This
;; distinction is load-bearing for `create_agent': an ambiguous HTTP response
;; retries only the receipt, never the process creation.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'url-util)

;; Bridge transport and projection seams.  Late binding keeps this module
;; independently testable under `emacs -Q'.
(declare-function magnus-bridge--request "magnus-bridge"
                  (method path body callback))
(declare-function magnus-bridge--fail-rehello "magnus-bridge" ())
(declare-function magnus-bridge--hello "magnus-bridge" ())
(declare-function magnus-bridge-schedule-roster-sync "magnus-bridge"
                  (&optional gen))
(declare-function magnus-bridge--live-signatures "magnus-bridge" ())
(declare-function magnus-bridge--hosted-signatures "magnus-bridge" ())
(declare-function magnus-bridge-mobile--publish "magnus-bridge-mobile"
                  (generation))
(declare-function magnus-bridge-mobile-build-snapshot "magnus-bridge-mobile" ())
(defvar magnus-bridge--connected)
(defvar magnus-bridge--generation)
(defvar magnus-bridge--lease)

;; Magnus registry and mutation APIs.
(declare-function magnus-instances-list "magnus-instances" ())
(declare-function magnus-instances-get "magnus-instances" (id))
(declare-function magnus-instance-id "magnus-instances" (instance))
(declare-function magnus-instance-provider "magnus-instances" (instance))
(declare-function magnus-instance-status "magnus-instances" (instance))
(declare-function magnus-process-create "magnus-process"
                  (&optional directory name provider initial-message))
(declare-function magnus-process-archive "magnus-process" (instance))
(declare-function magnus-process-resurrect-purged "magnus-process" (instance))
(declare-function magnus-process-suspend "magnus-process" (instance))
(declare-function magnus-process-resume "magnus-process" (instance))
(declare-function magnus-coord-toggle-dnd "magnus-coord" ())
(defvar magnus-coord--do-not-disturb)

(defgroup magnus-bridge-intents nil
  "Allowlisted Mobile Magnus actions delivered by Bridge."
  :group 'magnus-bridge
  :prefix "magnus-bridge-intents-")

(defcustom magnus-bridge-intents-poll-interval 2
  "Seconds between Mobile Magnus intent polls."
  :type 'number
  :group 'magnus-bridge-intents)

(defconst magnus-bridge-intents--schema-version 1)
(defconst magnus-bridge-intents--max-batch 10)
(defconst magnus-bridge-intents--max-error-bytes 512)
(defconst magnus-bridge-intents--actions
  '("create_agent" "archive_agent" "resurrect_agent"
    "suspend_agent" "resume_agent" "toggle_dnd"))

(defvar magnus-bridge-intents--timer nil)
(defvar magnus-bridge-intents--generation nil)
(defvar magnus-bridge-intents--polling nil)
(defvar magnus-bridge-intents--posting (make-hash-table :test #'equal))
(defvar magnus-bridge-intents--outcomes (make-hash-table :test #'equal))
(defvar magnus-bridge-intents--refresh-needed nil)

(defun magnus-bridge-intents--safe-id-p (value)
  "Return non-nil when VALUE is a bounded Bridge-safe identifier."
  (and (stringp value)
       (<= 1 (length value) 160)
       (string-match-p "\\`[A-Za-z0-9_.-]+\\'" value)))

(defun magnus-bridge-intents--exact-keys-p (alist required optional)
  "Return non-nil when ALIST has exactly REQUIRED and OPTIONAL keys."
  (and (listp alist)
       (cl-every (lambda (entry) (and (consp entry) (symbolp (car entry)))) alist)
       (let ((keys (delete-dups (mapcar #'car alist))))
         (and (= (length keys) (length alist))
              (cl-every (lambda (key) (memq key keys)) required)
              (cl-every (lambda (key) (memq key (append required optional))) keys)))))

(defun magnus-bridge-intents--truncate-bytes (value limit)
  "Return VALUE shortened to at most LIMIT UTF-8 bytes."
  (let ((text (if (stringp value) value (format "%s" value))))
    (while (> (string-bytes text) limit)
      (setq text (substring text 0 -1)))
    text))

(defun magnus-bridge-intents--error (err)
  "Return a bounded user-facing description of ERR."
  (magnus-bridge-intents--truncate-bytes
   (replace-regexp-in-string "[\n\r\0]+" " " (error-message-string err))
   magnus-bridge-intents--max-error-bytes))

(defun magnus-bridge-intents--result (status &optional agent-id error)
  "Build an internal outcome with STATUS, AGENT-ID, and ERROR."
  (list :status status :agent-id agent-id :error error))

(defun magnus-bridge-intents--instance (id)
  "Return the current Magnus instance named by durable ID."
  (and (magnus-bridge-intents--safe-id-p id)
       (fboundp 'magnus-instances-get)
       (magnus-instances-get id)))

(defun magnus-bridge-intents--project-directory (project-id)
  "Resolve PROJECT-ID from the current exported project allowlist."
  (when (magnus-bridge-intents--safe-id-p project-id)
    (let* ((snapshot (magnus-bridge-mobile-build-snapshot))
           (projects (alist-get 'projects snapshot))
           (row (seq-find (lambda (project)
                            (equal project-id (alist-get 'id project)))
                          projects)))
      (and row (alist-get 'directory row)))))

(defun magnus-bridge-intents--create (args)
  "Apply a validated `create_agent' ARGS object."
  (unless (magnus-bridge-intents--exact-keys-p
           args '(project_id provider) '(name initial_message))
    (error "Invalid create_agent arguments"))
  (let* ((project-id (alist-get 'project_id args))
         (provider-text (alist-get 'provider args))
         (name (alist-get 'name args))
         (initial (alist-get 'initial_message args))
         (directory (magnus-bridge-intents--project-directory project-id))
         (provider (pcase provider-text
                     ("claude" 'claude)
                     ("codex" 'codex)
                     ("agy" 'agy)
                     (_ nil))))
    (unless (and directory provider
                 (or (null name)
                     (and (stringp name)
                          (<= 1 (length name) 64)
                          (string-match-p "\\`[A-Za-z0-9][A-Za-z0-9-]*\\'" name)))
                 (or (null initial)
                     (and (stringp initial)
                          (<= (string-bytes initial) (* 8 1024))
                          (not (string-match-p "\0" initial)))))
      (error "Invalid create_agent arguments"))
    (let* ((created (magnus-process-create
                     directory name provider
                     (and (stringp initial) (not (string-empty-p initial)) initial)))
           (id (and created (magnus-instance-id created)))
           (current (and id (magnus-bridge-intents--instance id))))
      (unless (and current (eq (magnus-instance-status current) 'running))
        (error "Magnus did not publish the created agent as running"))
      (magnus-bridge-intents--result "applied" id))))

(defun magnus-bridge-intents--transition (action args)
  "Apply lifecycle ACTION to the instance selected by ARGS."
  (unless (magnus-bridge-intents--exact-keys-p args '(agent_id) nil)
    (error "Invalid agent arguments"))
  (let* ((id (alist-get 'agent_id args))
         (instance (magnus-bridge-intents--instance id)))
    (unless instance (error "Unknown agent"))
    (pcase action
      ("archive_agent"
       (unless (eq (magnus-instance-status instance) 'purged)
         (magnus-process-archive instance))
       (unless (eq (magnus-instance-status
                    (or (magnus-bridge-intents--instance id) instance)) 'purged)
         (error "Magnus did not archive the agent")))
      ("resurrect_agent"
       (unless (eq (magnus-instance-status instance) 'running)
         (unless (eq (magnus-instance-status instance) 'purged)
           (error "Agent is not archived"))
         (magnus-process-resurrect-purged instance))
       (unless (eq (magnus-instance-status
                    (or (magnus-bridge-intents--instance id) instance)) 'running)
         (error "Magnus did not resurrect the agent")))
      ("suspend_agent"
       (unless (eq (magnus-instance-provider instance) 'claude)
         (error "Suspend and resume are Claude-only"))
       (unless (eq (magnus-instance-status instance) 'suspended)
         (unless (eq (magnus-instance-status instance) 'running)
           (error "Agent is not running"))
         (magnus-process-suspend instance))
       (unless (eq (magnus-instance-status
                    (or (magnus-bridge-intents--instance id) instance)) 'suspended)
         (error "Magnus did not suspend the agent")))
      ("resume_agent"
       (unless (eq (magnus-instance-provider instance) 'claude)
         (error "Suspend and resume are Claude-only"))
       (unless (eq (magnus-instance-status instance) 'running)
         (unless (eq (magnus-instance-status instance) 'suspended)
           (error "Agent is not suspended"))
         (magnus-process-resume instance))
       (unless (eq (magnus-instance-status
                    (or (magnus-bridge-intents--instance id) instance)) 'running)
         (error "Magnus did not resume the agent")))
      (_ (error "Unknown lifecycle action")))
    (magnus-bridge-intents--result "applied" id)))

(defun magnus-bridge-intents--toggle-dnd (args)
  "Apply the explicit DND value in ARGS."
  (unless (magnus-bridge-intents--exact-keys-p args '(dnd) nil)
    (error "Invalid toggle_dnd arguments"))
  (let ((desired (alist-get 'dnd args 'missing)))
    (unless (memq desired '(t :false))
      (error "Invalid toggle_dnd value"))
    (let ((wanted (eq desired t))
          (current (and (boundp 'magnus-coord--do-not-disturb)
                        magnus-coord--do-not-disturb)))
      (unless (eq wanted (and current t))
        (magnus-coord-toggle-dnd))
      (unless (eq wanted
                  (and (boundp 'magnus-coord--do-not-disturb)
                       magnus-coord--do-not-disturb t))
        (error "Magnus did not apply Do Not Disturb"))
      (magnus-bridge-intents--result "applied"))))

(defun magnus-bridge-intents--execute (intent)
  "Execute one validated allowlisted INTENT and return an outcome plist."
  (condition-case err
      (let ((action (alist-get 'action intent))
            (args (alist-get 'args intent)))
        (unless (and (member action magnus-bridge-intents--actions)
                     (listp args))
          (error "Invalid intent"))
        (pcase action
          ("create_agent" (magnus-bridge-intents--create args))
          ((or "archive_agent" "resurrect_agent" "suspend_agent" "resume_agent")
           (magnus-bridge-intents--transition action args))
          ("toggle_dnd" (magnus-bridge-intents--toggle-dnd args))
          (_ (error "Unknown action"))))
    (error (magnus-bridge-intents--result
            "rejected" nil (magnus-bridge-intents--error err)))))

(defun magnus-bridge-intents--receipt-body (intent-id outcome)
  "Return a receipt body for INTENT-ID and OUTCOME."
  `((lease . ,magnus-bridge--lease)
    (intent_id . ,intent-id)
    (status . ,(plist-get outcome :status))
    (agent_id . ,(or (plist-get outcome :agent-id) :null))
    (error . ,(or (plist-get outcome :error) :null))))

(defun magnus-bridge-intents--maybe-refresh (generation)
  "Publish state after accepted outcomes under GENERATION."
  (when (and magnus-bridge-intents--refresh-needed
             (= (hash-table-count magnus-bridge-intents--outcomes) 0)
             (equal generation magnus-bridge-intents--generation)
             (= generation magnus-bridge--generation))
    (setq magnus-bridge-intents--refresh-needed nil)
    (magnus-bridge-mobile--publish generation)
    (if (not (equal (magnus-bridge--live-signatures)
                    (magnus-bridge--hosted-signatures)))
        (magnus-bridge--hello)
      (when (fboundp 'magnus-bridge-schedule-roster-sync)
        (magnus-bridge-schedule-roster-sync generation)))))

(defun magnus-bridge-intents--post-outcome (generation intent-id outcome)
  "Post cached OUTCOME for INTENT-ID under GENERATION."
  (unless (gethash intent-id magnus-bridge-intents--posting)
    (puthash intent-id t magnus-bridge-intents--posting)
    (magnus-bridge--request
     "POST" "/local/transport/magnus/receipt"
     (magnus-bridge-intents--receipt-body intent-id outcome)
     (lambda (code _body)
       (when (equal generation magnus-bridge-intents--generation)
         (remhash intent-id magnus-bridge-intents--posting)
         (cond
          ((eql code 200)
           (remhash intent-id magnus-bridge-intents--outcomes)
           (setq magnus-bridge-intents--refresh-needed t)
           (magnus-bridge-intents--maybe-refresh generation))
          ((memq code '(401 410))
           (magnus-bridge--fail-rehello))
          (t
           ;; Keep the outcome.  The next timer tick retries only this receipt,
           ;; never the already-executed mutation.
           nil)))))))

(defun magnus-bridge-intents--flush-outcomes (generation)
  "Retry all cached outcome receipts under GENERATION."
  (maphash
   (lambda (intent-id outcome)
     (magnus-bridge-intents--post-outcome generation intent-id outcome))
   magnus-bridge-intents--outcomes))

(defun magnus-bridge-intents--accept-batch (generation intents)
  "Execute bounded INTENTS once and post their outcomes under GENERATION."
  (dolist (intent (seq-take intents magnus-bridge-intents--max-batch))
    (let ((id (alist-get 'intent_id intent)))
      (when (magnus-bridge-intents--safe-id-p id)
        (unless (gethash id magnus-bridge-intents--outcomes)
          (puthash id (magnus-bridge-intents--execute intent)
                   magnus-bridge-intents--outcomes)))))
  (magnus-bridge-intents--flush-outcomes generation))

(defun magnus-bridge-intents--poll (generation)
  "Poll Bridge for intents under transport GENERATION."
  (when (and (equal generation magnus-bridge-intents--generation)
             (= generation magnus-bridge--generation)
             magnus-bridge--connected
             (stringp magnus-bridge--lease))
    (magnus-bridge-intents--flush-outcomes generation)
    (unless magnus-bridge-intents--polling
      (setq magnus-bridge-intents--polling t)
      (magnus-bridge--request
       "GET"
       (format "/local/transport/magnus/intents?lease=%s"
               (url-hexify-string magnus-bridge--lease))
       nil
       (lambda (code body)
         (when (equal generation magnus-bridge-intents--generation)
           (setq magnus-bridge-intents--polling nil)
           (cond
            ((eql code 200)
             (let ((intents (alist-get 'intents body)))
               (when (listp intents)
                 (magnus-bridge-intents--accept-batch generation intents))))
            ((memq code '(401 410))
             (magnus-bridge--fail-rehello))
            (t nil))))))))

(defun magnus-bridge-intents-start (generation)
  "Start Mobile Magnus intent polling under transport GENERATION."
  (magnus-bridge-intents-stop)
  (setq magnus-bridge-intents--generation generation
        magnus-bridge-intents--polling nil
        magnus-bridge-intents--refresh-needed nil
        magnus-bridge-intents--timer
        (run-at-time 0 magnus-bridge-intents-poll-interval
                     #'magnus-bridge-intents--poll generation)))

(defun magnus-bridge-intents-stop ()
  "Stop intent polling and discard lease-scoped transient state."
  (when (timerp magnus-bridge-intents--timer)
    (cancel-timer magnus-bridge-intents--timer))
  (setq magnus-bridge-intents--timer nil
        magnus-bridge-intents--generation nil
        magnus-bridge-intents--polling nil
        magnus-bridge-intents--refresh-needed nil)
  (clrhash magnus-bridge-intents--posting)
  (clrhash magnus-bridge-intents--outcomes))

(provide 'magnus-bridge-intents)

;;; magnus-bridge-intents.el ends here
