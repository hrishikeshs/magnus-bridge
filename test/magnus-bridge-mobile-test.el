;;; magnus-bridge-mobile-test.el --- Mobile Magnus exporter tests -*- lexical-binding: t; -*-

;;; Commentary:

;; Deterministic tests for the read-model builder and lease-scoped publisher.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magnus-bridge)
(require 'magnus-bridge-mobile)

(defvar mbmt--requests nil)
(defvar mbmt--content nil)
(defvar magnus-coord--do-not-disturb nil)

(defun mbmt--request (method path body callback)
  "Capture METHOD PATH BODY CALLBACK in `mbmt--requests'."
  (setq mbmt--requests
        (append mbmt--requests (list (list method path body callback)))))

(defun mbmt--snapshot ()
  "Return test projection content."
  mbmt--content)

(defun mbmt--respond (code &optional body)
  "Respond to the oldest captured request with CODE and BODY."
  (let ((request (pop mbmt--requests)))
    (should request)
    (funcall (nth 3 request) code body)))

(defmacro mbmt--with-publisher (&rest body)
  "Run BODY with isolated publisher and transport state."
  (declare (indent 0) (debug t))
  `(let ((magnus-bridge--request-function #'mbmt--request)
         (magnus-bridge-mobile-snapshot-function #'mbmt--snapshot)
         (magnus-bridge--connected t)
         (magnus-bridge--lease "lease-mobile")
         (magnus-bridge--generation 7)
         (magnus-bridge-mobile--generation 7)
         (magnus-bridge-mobile--seq 0)
         (magnus-bridge-mobile--sent-digest nil)
         (magnus-bridge-mobile--inflight nil)
         (magnus-bridge-mobile--queued nil)
         (magnus-bridge-mobile--timer nil)
         (mbmt--requests nil)
         (mbmt--content
          '((schema_version . 1) (dnd . :false) (attention_count . 0)
            (agents . []) (reviews . []) (projects . [])
            (review_details . []))))
     (unwind-protect
         (progn ,@body)
       (magnus-bridge-mobile-stop))))

(ert-deftest magnus-bridge-mobile-publisher-orders-deduplicates-and-coalesces ()
  (mbmt--with-publisher
    (magnus-bridge-mobile--publish 7)
    (should (= (length mbmt--requests) 1))
    (let ((body (nth 2 (car mbmt--requests))))
      (should (equal (alist-get 'lease body) "lease-mobile"))
      (should (= (alist-get 'seq body) 1))
      (should (stringp (alist-get 'generated_at body))))

    ;; An identical tick while the request is in flight neither duplicates nor
    ;; queues it.  A newer state is retained as the one full replacement.
    (magnus-bridge-mobile--publish 7)
    (should (= (length mbmt--requests) 1))
    (setf (alist-get 'dnd mbmt--content) t)
    (magnus-bridge-mobile--publish 7)
    (should magnus-bridge-mobile--queued)
    ;; Returning to the in-flight state drops the obsolete queued intermediate.
    (setf (alist-get 'dnd mbmt--content) :false)
    (magnus-bridge-mobile--publish 7)
    (should-not magnus-bridge-mobile--queued)
    (setf (alist-get 'dnd mbmt--content) t)
    (magnus-bridge-mobile--publish 7)
    (mbmt--respond 200 '((ok . t) (applied . t)))
    (should (= (length mbmt--requests) 1))
    (let ((body (nth 2 (car mbmt--requests))))
      (should (= (alist-get 'seq body) 2))
      (should (eq (alist-get 'dnd body) t)))
    (mbmt--respond 200 '((ok . t) (applied . t)))

    ;; The acknowledged replacement is content-deduplicated on later ticks.
    (magnus-bridge-mobile--publish 7)
    (should-not mbmt--requests)
    (should (= magnus-bridge-mobile--seq 2))))

(ert-deftest magnus-bridge-mobile-publisher-fences-stale-callbacks ()
  (mbmt--with-publisher
    (magnus-bridge-mobile--publish 7)
    (setq magnus-bridge-mobile--generation 8
          magnus-bridge--generation 8)
    (mbmt--respond 200 '((ok . t)))
    (should (= magnus-bridge-mobile--seq 0))
    (should-not magnus-bridge-mobile--sent-digest)))

(ert-deftest magnus-bridge-mobile-publisher-rehellos-on-dead-lease ()
  (mbmt--with-publisher
    (let ((rehello 0))
      (cl-letf (((symbol-function 'magnus-bridge--fail-rehello)
                 (lambda () (cl-incf rehello))))
        (magnus-bridge-mobile--publish 7)
        (mbmt--respond 410 '((error . "lease-expired")))
        (should (= rehello 1))))))

(ert-deftest magnus-bridge-mobile-builds-all-agent-review-and-project-state ()
  (let* ((project (make-temp-file "mbmt-project-" t))
         (coord (expand-file-name ".magnus-coord.md" project))
         (running (list :id "agent-running" :name "wise-deer"
                        :directory project :provider 'codex :status 'running
                        :created-at (seconds-to-time 100) :purged-at nil
                        :kind 'interactive :health 'ok :busy t
                        :expertise '(review security)))
         (purged (list :id "agent-purged" :name "old-friend"
                       :directory project :provider 'claude :status 'purged
                       :created-at (seconds-to-time 50)
                       :purged-at (seconds-to-time 200)
                       :kind 'interactive :health nil :busy nil
                       :expertise nil))
         (round (list :number 1 :completed-at "2026-12-12T23:00:00Z"
                      :created-at "2026-12-12T22:00:00Z"
                      :verdict 'changes-requested :finding-count 1))
         (review (list :id "review-one" :project project
                       :author-id "agent-running" :author "wise-deer"
                       :reviewer "old-friend" :provider 'claude
                       :task "Review the bridge" :lifecycle 'open
                       :updated-at "2026-12-12T23:00:00Z"
                       :rounds (list round) :execution 'complete
                       :read-state 'unread))
         (magnus-bridge--contacts
          '((:id "contact-running" :instance-id "agent-running")))
         (magnus-bridge-mobile-workspace-roots nil)
         ;; Real Magnus stores instance ID strings in the attention queue.
         (magnus-attention-queue '("agent-running")))
    (unwind-protect
        (progn
          (with-temp-file coord
            (insert "# Agent Coordination\n\n"
                    "## Active Work\n\n"
                    "| Agent | Area | Status | Files |\n"
                    "|---|---|---|---|\n"
                    "| wise-deer | mobile | active | x |\n\n"
                    "## Discoveries\n\n- one\n- two\n\n"
                    "## Decisions\n\n- locked\n"))
          (cl-letf
              (((symbol-value 'magnus-coord--do-not-disturb) t)
               ((symbol-function 'magnus-instances-list)
                (lambda () (list purged running)))
               ((symbol-function 'magnus-instance-id)
                (lambda (i) (plist-get i :id)))
               ((symbol-function 'magnus-instance-name)
                (lambda (i) (plist-get i :name)))
               ((symbol-function 'magnus-instance-directory)
                (lambda (i) (plist-get i :directory)))
               ((symbol-function 'magnus-instance-provider)
                (lambda (i) (plist-get i :provider)))
               ((symbol-function 'magnus-instance-status)
                (lambda (i) (plist-get i :status)))
               ((symbol-function 'magnus-instance-created-at)
                (lambda (i) (plist-get i :created-at)))
               ((symbol-function 'magnus-instance-purged-at)
                (lambda (i) (plist-get i :purged-at)))
               ((symbol-function 'magnus-instance-effective-kind)
                (lambda (i) (plist-get i :kind)))
               ((symbol-function 'magnus-health-get)
                (lambda (i) (plist-get i :health)))
               ((symbol-function 'magnus-coord-agent-busy-p)
                (lambda (i) (plist-get i :busy)))
               ((symbol-function 'magnus--agents-index-get)
                (lambda (_directory name)
                  (when (string= name "wise-deer")
                    "review, security; mobile")))
               ((symbol-function 'magnus-review-list) (lambda () (list review)))
               ((symbol-function 'magnus-review-id)
                (lambda (r) (plist-get r :id)))
               ((symbol-function 'magnus-review-project-root)
                (lambda (r) (plist-get r :project)))
               ((symbol-function 'magnus-review-author-instance-id)
                (lambda (r) (plist-get r :author-id)))
               ((symbol-function 'magnus-review-author-name)
                (lambda (r) (plist-get r :author)))
               ((symbol-function 'magnus-review-reviewer-name)
                (lambda (r) (plist-get r :reviewer)))
               ((symbol-function 'magnus-review-reviewer-provider)
                (lambda (r) (plist-get r :provider)))
               ((symbol-function 'magnus-review-task)
                (lambda (r) (plist-get r :task)))
               ((symbol-function 'magnus-review-lifecycle)
                (lambda (r) (plist-get r :lifecycle)))
               ((symbol-function 'magnus-review-updated-at)
                (lambda (r) (plist-get r :updated-at)))
               ((symbol-function 'magnus-review-rounds)
                (lambda (r) (plist-get r :rounds)))
               ((symbol-function 'magnus-review-execution)
                (lambda (r) (plist-get r :execution)))
               ((symbol-function 'magnus-review-read-state)
                (lambda (r) (plist-get r :read-state)))
               ((symbol-function 'magnus-review-scope-number)
                (lambda (r) (plist-get r :number)))
               ((symbol-function 'magnus-review-round-completed-at)
                (lambda (r) (plist-get r :completed-at)))
               ((symbol-function 'magnus-review-scope-created-at)
                (lambda (r) (plist-get r :created-at)))
               ((symbol-function 'magnus-review-round-verdict)
                (lambda (r) (plist-get r :verdict)))
               ((symbol-function 'magnus-review-round-finding-count)
                (lambda (r) (plist-get r :finding-count)))
               ((symbol-function 'magnus-review-round-report-path)
                (lambda (_review _round) nil))
               ((symbol-function 'magnus-review-read-verified-result)
                (lambda (_review _round)
                  '((summary . "Please fix the issue")
                    (findings . [((id . "B1") (severity . "major")
                                  (title . "Unsafe branch")
                                  (explanation . "The branch is unsafe"))])))))
            (let* ((snapshot (magnus-bridge-mobile-build-snapshot))
                   (agents (append (alist-get 'agents snapshot) nil))
                   (reviews (append (alist-get 'reviews snapshot) nil))
                   (projects (append (alist-get 'projects snapshot) nil))
                   (details (append (alist-get 'review_details snapshot) nil)))
              (should (= (length agents) 2))
              (should (equal (alist-get 'id (car agents)) "agent-purged"))
              (should (equal (alist-get 'bridge_contact_id (cadr agents))
                             "contact-running"))
              (should (equal (append (alist-get 'expertise (cadr agents)) nil)
                             '("review" "security" "mobile")))
              (should (eq (alist-get 'dnd snapshot) t))
              (should (= (alist-get 'attention_count snapshot) 1))
              (should (= (length reviews) 1))
              (should (equal (alist-get 'reviewer_agent_id (car reviews))
                             "agent-purged"))
              (should (= (length projects) 1))
              (let ((coord-summary (alist-get 'coord (car projects))))
                (should (eq (alist-get 'available coord-summary) t))
                (should (= (alist-get 'active_work_count coord-summary) 1))
                (should (= (alist-get 'decision_count coord-summary) 1))
                (should (= (alist-get 'discovery_count coord-summary) 2)))
              (should (= (length details) 1))
              (let* ((rounds (append (alist-get 'rounds (car details)) nil))
                     (findings (append (alist-get 'findings (car rounds)) nil)))
                (should (equal (alist-get 'markdown (car rounds))
                               "Please fix the issue"))
                (should (equal (alist-get 'id (car findings)) "B1")))
              ;; Nullable fields must serialize as JSON null, never `{}`
              ;; (Emacs `json-serialize' encodes Lisp nil as `{}`).
              (let ((wire (json-serialize snapshot)))
                (should-not (string-match-p ":{}" wire))
                (should (string-match-p "\"model\":null" wire))
                (should (string-match-p "\"bridge_contact_id\":null" wire))
                (should (string-match-p "\"health\":null" wire))
                (should (string-match-p "\"purged_at\":null" wire))))))
      (delete-directory project t))))

(ert-deftest magnus-bridge-mobile-sanitizes-finding-identities ()
  (should (equal (alist-get 'id
                            (magnus-bridge-mobile--finding
                             '((id . "  B 1/<unsafe>  "))))
                 "B-1-unsafe"))
  (should (equal (alist-get 'id
                            (magnus-bridge-mobile--finding
                             '((id . "   "))))
                 "finding"))
  (should (equal (alist-get 'id
                            (magnus-bridge-mobile--finding nil))
                 "finding")))

(ert-deftest magnus-bridge-mobile-discovers-zero-agent-workspace-repos-safely ()
  (let* ((root (make-temp-file "mbmt-ws-" t))
         (outside (make-temp-file "mbmt-outside-" t))
         (git-repo (expand-file-name "options-whisper" root))
         (worktree-repo (expand-file-name "magnus-wt" root))
         (plain-dir (expand-file-name "scratch-notes" root))
         (hidden-dir (expand-file-name ".hidden-secret" root))
         (regular-file (expand-file-name "README.md" root))
         (symlink-dir (expand-file-name "escaped-link" root))
         (magnus-bridge--contacts nil)
         (magnus-attention-queue nil)
         (magnus-bridge-mobile-workspace-roots
          (list root (expand-file-name "nonexistent-root" root))))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" git-repo) t)
          (make-directory worktree-repo t)
          (with-temp-file (expand-file-name ".git" worktree-repo)
            (insert "gitdir: /tmp/fake\n"))
          (make-directory plain-dir t)
          (make-directory hidden-dir t)
          (with-temp-file regular-file
            (insert "not a dir\n"))
          (make-symbolic-link outside symlink-dir)
          (cl-letf (((symbol-function 'magnus-instances-list) (lambda () nil))
                    ((symbol-function 'magnus-review-list) (lambda () nil)))
            (let* ((snapshot (magnus-bridge-mobile-build-snapshot))
                   (projects (append (alist-get 'projects snapshot) nil))
                   (names (sort (mapcar (lambda (p) (alist-get 'name p))
                                        projects)
                                #'string<)))
              (should (= (length projects) 3))
              (should (equal names
                             '("magnus-wt" "options-whisper" "scratch-notes")))
              (dolist (p projects)
                (should (= (alist-get 'agent_count p) 0))
                (should (= (alist-get 'active_count p) 0))))))
      (delete-directory root t)
      (delete-directory outside t))))

(ert-deftest magnus-bridge-mobile-prioritizes-active-and-git-projects-under-cap ()
  (let* ((root (make-temp-file "mbmt-cap-" t))
         (live-dir (make-temp-file "mbmt-z-live-" t))
         (git-dir (expand-file-name "z-git-repo" root))
         (plain-a (expand-file-name "a-plain" root))
         (plain-b (expand-file-name "b-plain" root))
         (running (list :id "agent-z" :name "calm-wolf"
                        :directory live-dir :provider 'agy :status 'running
                        :created-at (seconds-to-time 100) :purged-at nil))
         (magnus-bridge--contacts nil)
         (magnus-attention-queue nil)
         (magnus-bridge-mobile-workspace-roots (list root)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" git-dir) t)
          (make-directory plain-a t)
          (make-directory plain-b t)
          ;; Under a tight cap of 2 projects, the active Magnus project MUST
          ;; come first, followed by the .git repo ahead of alphabetically
          ;; earlier plain folders.
          (cl-letf (((symbol-value 'magnus-bridge-mobile--max-projects) 2)
                    ((symbol-function 'magnus-instances-list)
                     (lambda () (list running)))
                    ((symbol-function 'magnus-instance-id)
                     (lambda (i) (plist-get i :id)))
                    ((symbol-function 'magnus-instance-name)
                     (lambda (i) (plist-get i :name)))
                    ((symbol-function 'magnus-instance-directory)
                     (lambda (i) (plist-get i :directory)))
                    ((symbol-function 'magnus-instance-provider)
                     (lambda (i) (plist-get i :provider)))
                    ((symbol-function 'magnus-instance-status)
                     (lambda (i) (plist-get i :status)))
                    ((symbol-function 'magnus-instance-created-at)
                     (lambda (i) (plist-get i :created-at)))
                    ((symbol-function 'magnus-instance-purged-at)
                     (lambda (i) (plist-get i :purged-at)))
                    ((symbol-function 'magnus-review-list) (lambda () nil)))
            (let* ((snapshot (magnus-bridge-mobile-build-snapshot))
                   (agents (append (alist-get 'agents snapshot) nil))
                   (projects (append (alist-get 'projects snapshot) nil))
                   (dirs (mapcar (lambda (p) (alist-get 'directory p))
                                 projects)))
              (should (= (length agents) 1))
              (should (= (length projects) 2))
              (should (member (magnus-bridge-mobile--canonical-directory
                               live-dir)
                              dirs))
              (should (member (magnus-bridge-mobile--canonical-directory
                               git-dir)
                              dirs)))))
      (delete-directory root t)
      (delete-directory live-dir t))))

(provide 'magnus-bridge-mobile-test)

;;; magnus-bridge-mobile-test.el ends here
