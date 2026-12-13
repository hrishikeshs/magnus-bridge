;;; magnus-bridge-intents-test.el --- Mobile Magnus intent tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: MIT

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magnus-bridge-intents)

(defmacro mbit--with-state (&rest body)
  "Run BODY with isolated Mobile Magnus intent state."
  (declare (indent 0) (debug t))
  `(let ((magnus-bridge-intents--timer nil)
         (magnus-bridge-intents--generation 7)
         (magnus-bridge-intents--polling nil)
         (magnus-bridge-intents--posting (make-hash-table :test #'equal))
         (magnus-bridge-intents--outcomes (make-hash-table :test #'equal))
         (magnus-bridge-intents--refresh-needed nil)
         (magnus-bridge--generation 7)
         (magnus-bridge--connected t)
         (magnus-bridge--lease "lease-1"))
     ,@body))

(defun mbit--instance (id provider status)
  "Return a lightweight test instance with ID, PROVIDER, and STATUS."
  (list :id id :provider provider :status status))

(defmacro mbit--with-instance-accessors (&rest body)
  "Run BODY with plist-backed Magnus instance accessors."
  (declare (indent 0) (debug t))
  `(cl-letf (((symbol-function 'magnus-instance-id)
              (lambda (instance) (plist-get instance :id)))
             ((symbol-function 'magnus-instance-provider)
              (lambda (instance) (plist-get instance :provider)))
             ((symbol-function 'magnus-instance-status)
              (lambda (instance) (plist-get instance :status))))
     ,@body))

(ert-deftest magnus-bridge-intents-create-resolves-exported-project ()
  (mbit--with-state
    (mbit--with-instance-accessors
      (let (called created)
        (cl-letf (((symbol-function 'magnus-bridge-mobile-build-snapshot)
                   (lambda ()
                     '((projects . [((id . "project-1")
                                     (directory . "/tmp/known-project"))]))))
                  ((symbol-function 'magnus-process-create)
                   (lambda (directory name provider initial)
                     (setq called (list directory name provider initial)
                           created (mbit--instance "new-agent" provider 'running))))
                  ((symbol-function 'magnus-instances-get)
                   (lambda (id) (and created (equal id "new-agent") created))))
          (let ((result
                 (magnus-bridge-intents--execute
                  '((action . "create_agent")
                    (args . ((project_id . "project-1")
                             (provider . "codex")
                             (name . "keen-lynx")
                             (initial_message . "Audit it")))))))
            (should (equal (plist-get result :status) "applied"))
            (should (equal (plist-get result :agent-id) "new-agent"))
            (should (equal called
                           '("/tmp/known-project" "keen-lynx" codex "Audit it")))))))))

(ert-deftest magnus-bridge-intents-create-rejects-unknown-project-and-extra-key ()
  (mbit--with-state
    (cl-letf (((symbol-function 'magnus-bridge-mobile-build-snapshot)
               (lambda () '((projects . [])))))
      (let ((unknown
             (magnus-bridge-intents--execute
              '((action . "create_agent")
                (args . ((project_id . "missing") (provider . "claude"))))))
            (extra
             (magnus-bridge-intents--execute
              '((action . "create_agent")
                (args . ((project_id . "missing") (provider . "claude")
                         (directory . "/tmp/injected")))))))
        (should (equal (plist-get unknown :status) "rejected"))
        (should (equal (plist-get extra :status) "rejected"))))))

(ert-deftest magnus-bridge-intents-lifecycle-is-idempotent-and-claude-only ()
  (mbit--with-state
    (mbit--with-instance-accessors
      (let* ((claude (mbit--instance "claude-1" 'claude 'purged))
             (codex (mbit--instance "codex-1" 'codex 'running))
             (instances (list claude codex))
             (resurrects 0))
        (cl-letf (((symbol-function 'magnus-instances-get)
                   (lambda (id)
                     (seq-find (lambda (instance)
                                 (equal id (plist-get instance :id)))
                               instances)))
                  ((symbol-function 'magnus-process-resurrect-purged)
                   (lambda (instance)
                     (cl-incf resurrects)
                     (setf (plist-get instance :status) 'running))))
          (let ((first (magnus-bridge-intents--execute
                        '((action . "resurrect_agent")
                          (args . ((agent_id . "claude-1"))))))
                (second (magnus-bridge-intents--execute
                         '((action . "resurrect_agent")
                           (args . ((agent_id . "claude-1"))))))
                (unsupported (magnus-bridge-intents--execute
                              '((action . "suspend_agent")
                                (args . ((agent_id . "codex-1")))))))
            (should (equal (plist-get first :status) "applied"))
            (should (equal (plist-get second :status) "applied"))
            (should (= resurrects 1))
            (should (equal (plist-get unsupported :status) "rejected"))
            (should (string-match-p "Claude-only"
                                    (plist-get unsupported :error)))))))))

(ert-deftest magnus-bridge-intents-dnd-applies-explicit-desired-state ()
  (mbit--with-state
    (let ((magnus-coord--do-not-disturb nil) (toggles 0))
      (cl-letf (((symbol-function 'magnus-coord-toggle-dnd)
                 (lambda ()
                   (cl-incf toggles)
                   (setq magnus-coord--do-not-disturb
                         (not magnus-coord--do-not-disturb)))))
        (should (equal
                 (plist-get
                  (magnus-bridge-intents--execute
                   '((action . "toggle_dnd") (args . ((dnd . t)))))
                  :status)
                 "applied"))
        (should (equal
                 (plist-get
                  (magnus-bridge-intents--execute
                   '((action . "toggle_dnd") (args . ((dnd . t)))))
                  :status)
                 "applied"))
        (should (= toggles 1))
        (should (equal
                 (plist-get
                  (magnus-bridge-intents--execute
                   '((action . "toggle_dnd") (args . ((dnd . :false)))))
                  :status)
                 "applied"))
        (should (= toggles 2))))))

(ert-deftest magnus-bridge-intents-ambiguous-receipt-never-reexecutes-create ()
  (mbit--with-state
    (let ((executions 0) (posts 0) published)
      (cl-letf (((symbol-function 'magnus-bridge-intents--execute)
                 (lambda (_intent)
                   (cl-incf executions)
                   (magnus-bridge-intents--result "applied" "new-agent")))
                ((symbol-function 'magnus-bridge--request)
                 (lambda (method path _body callback)
                   (should (equal method "POST"))
                   (should (equal path "/local/transport/magnus/receipt"))
                   (cl-incf posts)
                   (funcall callback (and (= posts 2) 200) nil)))
                ((symbol-function 'magnus-bridge-mobile--publish)
                 (lambda (generation) (setq published generation)))
                ((symbol-function 'magnus-bridge--live-signatures) #'list)
                ((symbol-function 'magnus-bridge--hosted-signatures) #'list))
        (let ((batch
               '(((intent_id . "intent-1")
                  (action . "create_agent")
                  (args . ((project_id . "project-1")
                           (provider . "codex")))))))
          (magnus-bridge-intents--accept-batch 7 batch)
          (should (= executions 1))
          (should (= posts 1))
          (should (= (hash-table-count magnus-bridge-intents--outcomes) 1))
          ;; The timer retries the cached receipt, not the process creation.
          (magnus-bridge-intents--flush-outcomes 7)
          (should (= executions 1))
          (should (= posts 2))
          (should (= (hash-table-count magnus-bridge-intents--outcomes) 0))
          (should (= published 7)))))))

(ert-deftest magnus-bridge-intents-poll-is-generation-and-lease-fenced ()
  (mbit--with-state
    (let (requested rehello)
      (cl-letf (((symbol-function 'magnus-bridge--request)
                 (lambda (method path body callback)
                   (setq requested (list method path body))
                   (funcall callback 410 nil)))
                ((symbol-function 'magnus-bridge--fail-rehello)
                 (lambda () (setq rehello t))))
        (magnus-bridge-intents--poll 6)
        (should-not requested)
        (magnus-bridge-intents--poll 7)
        (should (equal (car requested) "GET"))
        (should (string-match-p "lease=lease-1" (cadr requested)))
        (should rehello)))))

(provide 'magnus-bridge-intents-test)

;;; magnus-bridge-intents-test.el ends here
