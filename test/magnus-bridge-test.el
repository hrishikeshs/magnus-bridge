;;; magnus-bridge-test.el --- Tests for the bridge thin client -*- lexical-binding: t; -*-

;;; Commentary:
;; Batch-runnable ert tests for magnus-bridge.el.  The single HTTP
;; primitive is stubbed (`magnus-bridge--request-function'), so no
;; network, no daemon and no vterm are needed: requests are captured and
;; the test drives their callbacks by hand, exercising the protocol logic
;; (dedup, key whitelist, text self-guard, 410 re-hello + backoff reset,
;; the generation guard, lifecycle re-hello, provider filtering,
;; index-based id mapping, and missing/old-daemon failures) deterministically.
;;
;; Run:  emacs -Q --batch -L . -l test/magnus-bridge-test.el \
;;         -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magnus-bridge)

;; Bound so the self-guard tests can toggle it; the client reads it via `boundp'.
(defvar magnus-attention-queue nil)

;;; Stub plumbing -----------------------------------------------------------

(defvar mbct--requests nil
  "Captured (METHOD PATH BODY CALLBACK) requests, oldest first.")
(defvar mbct--typed nil
  "Captured (BUFFER STRING KIND) type calls, newest first.")
(defvar mbct--roster nil
  "Roster the stub roster-function returns.")
(defvar mbct--buffers nil
  "Buffers created for a test, killed on teardown.")
(defvar mbct--daemon-file nil
  "Temp lockfile path for a test.")
(defvar mbct--trace-files nil
  "Instance-id to scratch Codex rollout mapping for a test.")
(defvar mbct--files nil
  "Scratch rollout files created for a test.")

(defun mbct--stub-request (method path body callback)
  "Capture METHOD PATH BODY CALLBACK instead of performing a request."
  (setq mbct--requests
        (append mbct--requests (list (list method path body callback)))))

(defun mbct--stub-roster ()
  "Return the roster the test set in `mbct--roster'."
  mbct--roster)

(defun mbct--stub-type (buffer string kind)
  "Record a type call of STRING as KIND into BUFFER."
  (push (list buffer string kind) mbct--typed))

(defun mbct--stub-trace-file (contact)
  "Return CONTACT's scratch rollout from `mbct--trace-files'."
  (gethash (plist-get contact :instance-id) mbct--trace-files))

(defun mbct--trace-file (&optional contents)
  "Create and return a scratch rollout initialized with CONTENTS."
  (let ((file (make-temp-file "mbct-rollout" nil ".jsonl" contents)))
    (push file mbct--files)
    file))

(defun mbct--append (file text)
  "Append TEXT literally to rollout FILE."
  (write-region text nil file t 'silent))

(defun mbct--completion-line (turn-id text &optional newline timestamp)
  "Return one task-complete JSONL record for TURN-ID and TEXT.
Append a newline unless NEWLINE is explicitly `no-newline'.  TIMESTAMP
defaults to the current UTC time."
  (concat
   (json-serialize
    (list :timestamp (or timestamp
                         (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" nil t))
          :type "event_msg"
          :payload (list :type "task_complete"
                         :turn_id turn-id
                         :last_agent_message text)))
   (if (eq newline 'no-newline) "" "\n")))

(defun mbct--activity-line (kind turn-id &optional timestamp)
  "Return one Codex lifecycle record for KIND and TURN-ID."
  (concat
   (json-serialize
    (list :timestamp (or timestamp
                         (format-time-string "%Y-%m-%dT%H:%M:%S.%3NZ" nil t))
          :type "event_msg"
          :payload (list :type kind :turn_id turn-id)))
   "\n"))

(defun mbct--agy-response-line
    (step-index text &optional newline status timestamp)
  "Return one Antigravity PLANNER_RESPONSE JSONL record.
STEP-INDEX is the integer step number and TEXT is the visible reply content.
Append a newline unless NEWLINE is `no-newline'.  STATUS defaults to \"DONE\"
and TIMESTAMP defaults to the current UTC time."
  (concat
   (json-serialize
    (append (list :step_index step-index
                  :source "MODEL"
                  :type "PLANNER_RESPONSE"
                  :status (or status "DONE")
                  :created_at
                  (or timestamp
                      (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)))
            (when text (list :content text))))
   (if (eq newline 'no-newline) "" "\n")))

(defun mbct--find (path-substring)
  "Return the oldest pending request whose path contain PATH-SUBSTRING."
  (cl-find path-substring mbct--requests
           :key (lambda (r) (nth 1 r))
           :test (lambda (sub p) (string-match-p (regexp-quote sub) p))))

(defun mbct--respond (path-substring code body)
  "Pop the oldest request matching PATH-SUBSTRING; run its callback CODE BODY."
  (let* ((req (mbct--find path-substring)))
    (should req)
    (setq mbct--requests (delq req mbct--requests))
    (funcall (nth 3 req) code body)))

(defun mbct--hello-ok (contacts-spec &optional lease ttl)
  "Answer a pending hello 200 with LEASE and TTL.
CONTACTS-SPEC is a list of (ID . NAME) the daemon returns in order."
  (mbct--respond
   "hello" 200
   (list (cons 'agents (mapcar (lambda (c)
                                 (list (cons 'id (car c)) (cons 'name (cdr c))))
                               contacts-spec))
         (cons 'lease (or lease "L1"))
         (cons 'ttl_s (or ttl 30)))))

(defun mbct--agent (id name &optional provider session-id)
  "Return a hostable ID/NAME agent for PROVIDER with a fresh buffer."
  (let ((buf (generate-new-buffer (generate-new-buffer-name
                                   (concat "mbct-" id)))))
    (push buf mbct--buffers)
    (list :instance-id id :name name :directory "/tmp"
          :session-id (or session-id (concat "sess-" id))
          :provider (or provider 'claude) :buffer buf)))

(defun mbct--deliv (id contact text key)
  "Build a delivery alist (ID CONTACT TEXT KEY) in the client's parsed shape."
  (append (list (cons 'id id) (cons 'contact contact))
          (and text (list (cons 'text text)))
          (and key (list (cons 'key key)))))

(defun mbct--reset ()
  "Return the client and the test plumbing to a clean slate."
  (when magnus-bridge--attest-timer
    (cancel-timer magnus-bridge--attest-timer))
  (when magnus-bridge--trace-timer
    (cancel-timer magnus-bridge--trace-timer))
  (when magnus-bridge--sync-timer
    (cancel-timer magnus-bridge--sync-timer))
  (setq magnus-bridge--connected nil
        magnus-bridge-mode nil
        magnus-bridge--attest-timer nil
        magnus-bridge--trace-timer nil
        magnus-bridge--sync-timer nil
        magnus-bridge--lease nil
        magnus-bridge--contacts nil
        magnus-bridge--seen nil
        magnus-bridge--skip-warned nil
        magnus-bridge--typed-count 0
        magnus-bridge--codex-sent-count 0
        magnus-bridge--agy-sent-count 0
        magnus-bridge--backoff magnus-bridge--backoff-min
        ;; Bump the generation so any stray timer/callback from a prior test
        ;; self-discards even if it somehow fires.
        magnus-bridge--generation (1+ magnus-bridge--generation)
        mbct--requests nil
        mbct--typed nil
        mbct--roster nil
        mbct--trace-files (make-hash-table :test #'equal)
        magnus-attention-queue nil)
  (clrhash magnus-bridge--codex-states)
  (clrhash magnus-bridge--agy-states)
  (dolist (b mbct--buffers) (when (buffer-live-p b) (kill-buffer b)))
  (setq mbct--buffers nil)
  (dolist (file mbct--files)
    (when (file-exists-p file) (delete-file file)))
  (setq mbct--files nil))

(defmacro mbct-deftest (name &rest body)
  "Define ert test NAME with stubs bound and a clean slate around BODY."
  (declare (indent 1))
  `(ert-deftest ,name ()
     (mbct--reset)
     (setq mbct--daemon-file (make-temp-file "mbct-daemon" nil ".json"))
     (with-temp-file mbct--daemon-file
       (insert "{\"port\": 12345, \"token\": \"deadbeeftoken\"}"))
     (let ((magnus-bridge-daemon-file mbct--daemon-file)
           (magnus-bridge--request-function #'mbct--stub-request)
           (magnus-bridge-roster-function #'mbct--stub-roster)
           (magnus-bridge-type-function #'mbct--stub-type)
           (magnus-bridge-codex-trace-file-function
            #'mbct--stub-trace-file)
           (magnus-bridge-agy-trace-file-function
            #'mbct--stub-trace-file))
       (unwind-protect (progn ,@body)
         (when (and mbct--daemon-file (file-exists-p mbct--daemon-file))
           (delete-file mbct--daemon-file))
         (mbct--reset)))))

;;; Tests -------------------------------------------------------------------

(mbct-deftest magnus-bridge-test-default-roster-carries-provider
  ;; Provider identity must survive the Magnus adapter boundary; otherwise a
  ;; Codex TUI could be mistaken for a Claude terminal before filtering.
  (cl-letf (((symbol-function 'magnus-instances-active-list)
             (lambda () '(fake-instance)))
            ((symbol-function 'magnus-instance-id) (lambda (_instance) "i1"))
            ((symbol-function 'magnus-instance-name) (lambda (_instance) "deer"))
            ((symbol-function 'magnus-instance-directory)
             (lambda (_instance) "/tmp"))
            ((symbol-function 'magnus-instance-session-id)
             (lambda (_instance) "session"))
            ((symbol-function 'magnus-instance-provider)
             (lambda (_instance) 'codex))
            ((symbol-function 'magnus-instance-buffer)
             (lambda (_instance) nil)))
    (should (eq 'codex
                (plist-get (car (magnus-bridge--default-roster)) :provider)))))

(mbct-deftest magnus-bridge-test-id-dedup
  ;; Same id twice -> typed once; a fresh id (a redelivery after a daemon-side
  ;; timeout) -> typed again.
  (let ((agent (mbct--agent "i1" "wolf")))
    (setq magnus-bridge--contacts
          (list (list :id "c1" :name "wolf" :instance-id "i1"
                      :buffer (plist-get agent :buffer)))))
  (should (equal '("d1")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "d1" "c1" "hello" nil)))))
  (should (= 1 (length mbct--typed)))
  (should (null (magnus-bridge--process-deliveries
                 (list (mbct--deliv "d1" "c1" "hello" nil)))))
  (should (= 1 (length mbct--typed)))
  (should (equal '("d2")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "d2" "c1" "hello" nil)))))
  (should (= 2 (length mbct--typed))))

(mbct-deftest magnus-bridge-test-key-whitelist
  ;; A whitelisted key is typed and acked; a bad key is never typed nor acked.
  ;; (Defense in depth: remote.go's SendKey refuses non-whitelisted keys before
  ;; ever parking one, so a compliant daemon cannot even send "q" — the client
  ;; guards anyway.)
  (let ((agent (mbct--agent "i1" "wolf")))
    (setq magnus-bridge--contacts
          (list (list :id "c1" :instance-id "i1"
                      :buffer (plist-get agent :buffer)))))
  (should (equal '("k1")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "k1" "c1" nil "1")))))
  (should (string= "1" (nth 1 (car mbct--typed))))
  (should (eq 'key (nth 2 (car mbct--typed))))
  (should (null (magnus-bridge--process-deliveries
                 (list (mbct--deliv "k2" "c1" nil "q")))))
  (should (= 1 (length mbct--typed)))
  (should (equal '("k3")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "k3" "c1" nil "esc")))))
  (should (eq 'escape (nth 2 (car mbct--typed))))
  (should (equal '("k4")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "k4" "c1" nil "4")))))
  (should (string= "4" (nth 1 (car mbct--typed))))
  (should (eq 'key (nth 2 (car mbct--typed)))))

(mbct-deftest magnus-bridge-test-text-self-guard
  ;; Attention-flagged NOW -> no type, no ack; unflagged -> typed + acked.
  (let ((agent (mbct--agent "i1" "wolf")))
    (setq magnus-bridge--contacts
          (list (list :id "c1" :instance-id "i1"
                      :buffer (plist-get agent :buffer)))))
  (setq magnus-attention-queue '("i1"))
  (should (null (magnus-bridge--process-deliveries
                 (list (mbct--deliv "t1" "c1" "hello" nil)))))
  (should (= 0 (length mbct--typed)))
  (setq magnus-attention-queue nil)
  (should (equal '("t2")
                 (magnus-bridge--process-deliveries
                  (list (mbct--deliv "t2" "c1" "hello" nil)))))
  (should (= 1 (length mbct--typed))))

(mbct-deftest magnus-bridge-test-410-rehello-backoff
  ;; 410 anywhere -> drop lease, re-hello with growing backoff; a successful
  ;; hello resets the backoff to the minimum.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (should (mbct--find "hello"))
  (mbct--hello-ok '(("c1" . "wolf")))
  (should (string= "L1" magnus-bridge--lease))
  (should (= magnus-bridge--backoff-min magnus-bridge--backoff))
  (should (mbct--find "mail"))
  (mbct--respond "mail" 410 nil)
  (should (null magnus-bridge--lease))
  (should (= 4 magnus-bridge--backoff))
  ;; simulate the scheduled retry firing
  (magnus-bridge--hello)
  (should (mbct--find "hello"))
  (mbct--hello-ok '(("c1" . "wolf")) "L2")
  (should (string= "L2" magnus-bridge--lease))
  (should (= magnus-bridge--backoff-min magnus-bridge--backoff)))

(mbct-deftest magnus-bridge-test-generation-guard
  ;; A callback captured before a disconnect is stale and must be a no-op.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (let ((mail-req (mbct--find "mail")))
    (should mail-req)
    (magnus-bridge-mode -1)
    (funcall (nth 3 mail-req) 200
             (list (cons 'deliveries (list (mbct--deliv "d1" "c1" "hi" nil)))))
    (should (= 0 (length mbct--typed)))
    (should (null (mbct--find "ack")))))

(mbct-deftest magnus-bridge-test-roster-change-rehello
  ;; When the live instance set diverges from what we hold a lease for, re-hello.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (let ((gen magnus-bridge--generation))
    (setq mbct--roster (list (mbct--agent "i2" "fox")))
    (magnus-bridge--attest-tick gen)
    (let ((hello (mbct--find "hello")))
      (should hello)
      (let ((agents (plist-get (nth 2 hello) :agents)))
        (should (= 1 (length agents)))
        (should (string= "fox" (plist-get (aref agents 0) :name)))))))

(mbct-deftest magnus-bridge-test-buffer-replacement-rehello
  ;; Archive/resurrection preserves the Magnus UUID but replaces its buffer.
  ;; The client must re-hello rather than attest the dead original forever.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (let ((gen magnus-bridge--generation))
    (setq mbct--roster (list (mbct--agent "i1" "wolf")))
    (magnus-bridge--attest-tick gen)
    (should (mbct--find "hello"))))

(mbct-deftest magnus-bridge-test-session-change-rehello
  ;; A resumed Claude process may rotate its session ID under the same UUID.
  ;; Bridge tails the session named at hello, so the changed ID must re-register.
  (setq mbct--roster (list (mbct--agent "i1" "wolf" 'claude "session-1")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (let* ((gen magnus-bridge--generation)
         (same-buffer (plist-get (car mbct--roster) :buffer)))
    (setq mbct--roster
          (list (list :instance-id "i1" :name "wolf" :directory "/tmp"
                      :session-id "session-2" :provider 'claude
                      :buffer same-buffer)))
    (magnus-bridge--attest-tick gen)
    (let ((hello (mbct--find "hello")))
      (should hello)
      (should (equal "session-2"
                     (plist-get (aref (plist-get (nth 2 hello) :agents) 0)
                                :session_id))))))

(mbct-deftest magnus-bridge-test-codex-and-claude-are-both-hosted
  ;; Magnus remains the sole owner of both native TUIs.  Bridge's v1 terminal
  ;; lane carries inbound text; the adapter separately tails final Codex turns.
  (setq mbct--roster (list (mbct--agent "c1" "wise-deer" 'codex)
                           (mbct--agent "a1" "quick-wolf" 'claude)))
  (magnus-bridge-mode 1)
  (let* ((hello (mbct--find "hello"))
         (agents (plist-get (nth 2 hello) :agents)))
    (should (= 2 (length agents)))
    (should (equal '("wise-deer" "quick-wolf")
                   (mapcar (lambda (agent) (plist-get agent :name))
                           (append agents nil))))))

(mbct-deftest magnus-bridge-test-agy-codex-and-claude-are-all-hosted
  ;; Antigravity sessions join Claude and Codex on the same remote transport.
  (setq mbct--roster (list (mbct--agent "g1" "bold-lynx" 'agy)
                           (mbct--agent "c1" "wise-deer" 'codex)
                           (mbct--agent "a1" "quick-wolf" 'claude)))
  (magnus-bridge-mode 1)
  (let* ((hello (mbct--find "hello"))
         (agents (plist-get (nth 2 hello) :agents)))
    (should (= 3 (length agents)))
    (should (equal '("bold-lynx" "wise-deer" "quick-wolf")
                   (mapcar (lambda (agent) (plist-get agent :name))
                           (append agents nil))))
    (should (equal '("agy" "codex" "claude")
                   (mapcar (lambda (agent) (plist-get agent :provider))
                           (append agents nil))))))

(mbct-deftest magnus-bridge-test-unknown-provider-is-skipped
  (setq mbct--roster (list (mbct--agent "x1" "unknown" 'other)
                           (mbct--agent "a1" "quick-wolf" 'claude)))
  (magnus-bridge-mode 1)
  (let* ((hello (mbct--find "hello"))
         (agents (plist-get (nth 2 hello) :agents)))
    (should (= 1 (length agents)))
    (should (equal "quick-wolf" (plist-get (aref agents 0) :name)))))

(mbct-deftest magnus-bridge-test-codex-existing-history-is-not-replayed
  (let* ((file (mbct--trace-file (mbct--completion-line "old-turn" "old reply")))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-codex-forwards-only-final-completion-once
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append
     file
     (concat
      (json-serialize
       (list :type "event_msg"
             :payload (list :type "agent_message" :message "commentary")))
      "\n"
      (mbct--completion-line "turn-1" "final reply")))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "contact-1" (plist-get (nth 2 send) :contact)))
      (should (equal "final reply" (plist-get (nth 2 send) :text))))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (should (= 1 magnus-bridge--codex-sent-count))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-codex-forwards-authoritative-activity
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file (mbct--activity-line "task_started" "turn-1"))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (let ((activity (mbct--find "/local/transport/activity")))
      (should activity)
      (should (eq t (plist-get (nth 2 activity) :active)))
      (should (equal "turn-1" (plist-get (nth 2 activity) :turn_id)))
      (should (= 1 (plist-get (nth 2 activity) :seq))))
    (mbct--respond "/local/transport/activity" 200 '((ok . t)))

    (mbct--append file (mbct--completion-line "turn-1" "final reply"))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (let ((activity (mbct--find "/local/transport/activity")))
      (should activity)
      (should (eq :false (plist-get (nth 2 activity) :active)))
      (should (= 2 (plist-get (nth 2 activity) :seq))))
    (should (equal "final reply"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-codex-abort-stops-activity-and-retries
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file
                  (concat (mbct--activity-line "task_started" "turn-1")
                          (mbct--activity-line "turn_aborted" "turn-1")))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    ;; Only the latest desired state is posted; the phone never needs to flash a
    ;; start for a turn that both began and ended between transcript polls.
    (let ((activity (mbct--find "/local/transport/activity")))
      (should activity)
      (should (eq :false (plist-get (nth 2 activity) :active)))
      (should (= 2 (plist-get (nth 2 activity) :seq))))
    (mbct--respond "/local/transport/activity" 503 nil)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (mbct--find "/local/transport/activity"))))

(mbct-deftest magnus-bridge-test-codex-partial-line-waits-for-newline
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1"))
         (line (mbct--completion-line "turn-1" "split reply")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file (substring line 0 (- (length line) 7)))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))
    (mbct--append file (substring line (- (length line) 7)))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (equal "split reply"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-codex-new-continuation-starts-at-zero
  (let* ((first (mbct--trace-file
                 (mbct--completion-line "old-turn" "old reply")))
         (second (mbct--trace-file
                  (mbct--completion-line "new-turn" "continued reply")))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" first mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (puthash "c1" second mbct--trace-files)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (equal "continued reply"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-codex-truncation-drops-old-partial-line
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    ;; Leave a long, unterminated fragment in the carry buffer, then replace
    ;; the same path with a shorter valid rollout as a rotation would.
    (mbct--append file (make-string 512 ?x))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (write-region (mbct--completion-line "turn-1" "after truncation")
                  nil file nil 'silent)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (equal "after truncation"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-codex-completions-send-in-rollout-order
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file
                  (concat (mbct--completion-line "turn-1" "first")
                          (mbct--completion-line "turn-2" "second")))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (= 1 (cl-count-if
                  (lambda (request)
                    (string-match-p "/local/send" (nth 1 request)))
                  mbct--requests)))
    (should (equal "first"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (equal "second"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-codex-send-failure-retries-queued-turn
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file (mbct--completion-line "turn-1" "retry me"))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (mbct--respond "/local/send" 503 nil)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-codex-late-restored-history-is-not-replayed
  (let* ((file (mbct--trace-file
                (mbct--completion-line
                 "old-turn" "old reply" nil "2026-01-01T00:00:00Z")))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (puthash "c1" file mbct--trace-files)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-codex-replacement-skips-history-sends-new
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "c1" "wise-deer" 'codex "thread-1")))
    (puthash "c1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-1" . "wise-deer")))
    (mbct--append file (make-string 512 ?x))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (write-region
     (concat
      (mbct--completion-line
       "old-turn" "old reply" nil "2026-01-01T00:00:00Z")
      (mbct--completion-line "new-turn" "fresh reply"))
     nil file nil 'silent)
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "fresh reply" (plist-get (nth 2 send) :text))))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (magnus-bridge--poll-codex-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-agy-existing-history-is-not-replayed
  (let* ((file (mbct--trace-file
                (mbct--agy-response-line 1 "old agy reply")))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-agy-late-restored-history-is-not-replayed
  (let* ((file (mbct--trace-file
                (mbct--agy-response-line
                 1 "old agy reply" nil "DONE" "2026-01-01T00:00:00Z")))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (puthash "g1" file mbct--trace-files)
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-agy-forwards-done-planner-response-once
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append
     file
     (concat
      (json-serialize
       (list :step_index 0 :type "USER_INPUT" :status "DONE"
             :created_at (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)
             :content "hello"))
      "\n"
      (json-serialize
       (list :step_index 1 :type "PLANNER_RESPONSE" :status "DONE"
             :created_at (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)
             :thinking "internal thought only"))
      "\n"
      (json-serialize
       (list :step_index 2 :type "GENERIC" :status "DONE"
             :created_at (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)
             :content "tool result output"))
      "\n"
      (mbct--agy-response-line 3 "still streaming" nil "RUNNING")
      (mbct--agy-response-line 4 "final agy reply")
      (mbct--agy-response-line 4 "final agy reply")))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "contact-g1" (plist-get (nth 2 send) :contact)))
      (should (equal "final agy reply" (plist-get (nth 2 send) :text))))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (should (= 1 magnus-bridge--agy-sent-count))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-agy-in-flight-turn-before-connect-sends
  ;; Antigravity records `created_at' when a step starts; a long response
  ;; appended to the already-tracked file after connect must not be dropped.
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1"))
         (earlier (format-time-string
                   "%Y-%m-%dT%H:%M:%SZ"
                   (seconds-to-time (- (float-time) 30.0)) t)))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file (mbct--agy-response-line 7 "long reply" nil "DONE" earlier))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "long reply" (plist-get (nth 2 send) :text))))))

(mbct-deftest magnus-bridge-test-agy-partial-line-waits-for-newline
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1"))
         (line (mbct--agy-response-line 2 "split agy reply")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file (substring line 0 (- (length line) 8)))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))
    (mbct--append file (substring line (- (length line) 8)))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should (equal "split agy reply"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-agy-replacement-skips-history-sends-new
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file (make-string 512 ?x))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (write-region
     (concat
      (mbct--agy-response-line
       1 "old agy reply" nil "DONE" "2026-01-01T00:00:00Z")
      (mbct--agy-response-line 2 "fresh agy reply"))
     nil file nil 'silent)
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "fresh agy reply" (plist-get (nth 2 send) :text))))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should-not (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-agy-completions-send-in-transcript-order
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file
                  (concat (mbct--agy-response-line 1 "first agy")
                          (mbct--agy-response-line 2 "second agy")))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should (= 1 (cl-count-if
                  (lambda (request)
                    (string-match-p "/local/send" (nth 1 request)))
                  mbct--requests)))
    (should (equal "first agy"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))
    (mbct--respond "/local/send" 200 '((ok . t)))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should (equal "second agy"
                   (plist-get (nth 2 (mbct--find "/local/send")) :text)))))

(mbct-deftest magnus-bridge-test-agy-send-failure-retries-queued-turn
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file (mbct--agy-response-line 5 "retry agy"))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (mbct--respond "/local/send" 503 nil)
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (should (mbct--find "/local/send"))))

(mbct-deftest magnus-bridge-test-attest-tick-polls-agy-completions
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "bold-lynx" 'agy "conv-1")))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "bold-lynx")))
    (mbct--append file (mbct--agy-response-line 9 "via attest"))
    (magnus-bridge--attest-tick magnus-bridge--generation)
    (let ((send (mbct--find "/local/send")))
      (should send)
      (should (equal "via attest" (plist-get (nth 2 send) :text))))))

(mbct-deftest magnus-bridge-test-old-daemon-disables-mode
  ;; A 404 is a deterministic capability mismatch, not a transient outage.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--respond "hello" 404 nil)
  (should-not magnus-bridge-mode)
  (should-not magnus-bridge--connected)
  (should-not magnus-bridge--lease))

(mbct-deftest magnus-bridge-test-index-mapping-suffixed
  ;; Two agents ask for the same name; the daemon suffixes the second.  The
  ;; client must map returned agents to instances BY INDEX, never by name.
  (setq mbct--roster (list (mbct--agent "i1" "marvin") (mbct--agent "i2" "marvin")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("cA" . "marvin") ("cB" . "marvin-2")))
  (should (string= "i1" (plist-get (magnus-bridge--contact-agent "cA")
                                   :instance-id)))
  (should (string= "i2" (plist-get (magnus-bridge--contact-agent "cB")
                                   :instance-id))))

(mbct-deftest magnus-bridge-test-deliver-ack-repoll
  ;; An unflagged text delivery is typed, acked with exactly its id, and the
  ;; client immediately re-polls.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (mbct--respond
   "mail" 200
   (list (cons 'deliveries (list (mbct--deliv "d1" "c1" "[From Hrishi]: hi" nil)))))
  (should (= 1 (length mbct--typed)))
  (should (string= "[From Hrishi]: hi" (nth 1 (car mbct--typed))))
  (let ((ack (mbct--find "ack")))
    (should ack)
    (should (equal ["d1"] (plist-get (nth 2 ack) :ids))))
  (should (mbct--find "mail")))

(mbct-deftest magnus-bridge-test-daemon-file-missing
  ;; A missing lockfile is a clean user-error, not a backtrace.
  (let ((magnus-bridge-daemon-file
         (expand-file-name "mbct-nonexistent-xyz.json" temporary-file-directory)))
    (when (file-exists-p magnus-bridge-daemon-file)
      (delete-file magnus-bridge-daemon-file))
    (should-error (magnus-bridge-mode 1) :type 'user-error)
    (should-not magnus-bridge-mode)))

(mbct-deftest magnus-bridge-test-unibyte-request-parts
  ;; Every string handed to url.el must come out unibyte: a multibyte part
  ;; anywhere in the assembled request re-poisons the encoded body and url-http
  ;; rejects it ("Multibyte text in HTTP request") — found live when the first
  ;; attested screen tail carrying a real dialog's ❯ killed the heartbeat.
  (let ((coerced (magnus-bridge--unibyte "a❯b")))
    (should-not (multibyte-string-p coerced))
    (should (= 5 (string-bytes coerced))))   ; a + 3-byte ❯ + b
  (let ((ascii (magnus-bridge--unibyte
                (encode-coding-string "plain" 'utf-8))))
    (should-not (multibyte-string-p ascii))
    (should (string= "plain" ascii))))

(mbct-deftest magnus-bridge-test-mail-401-rehello
  ;; A restarted daemon mints a fresh lockfile token, so every request 401s.
  ;; The mail loop must treat that like a dead lease — drop it and re-hello
  ;; with backoff — never hot-loop the long-poll on an instant refusal.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (should (string= "L1" magnus-bridge--lease))
  (mbct--respond "mail" 401 nil)
  (should (null magnus-bridge--lease))
  (should (= 4 magnus-bridge--backoff)))

(mbct-deftest magnus-bridge-test-lockfile-rotation-heals
  ;; Each hello re-reads the lockfile, so a re-hello after a daemon restart
  ;; knocks with the NEW token and port — the client self-heals without the
  ;; user touching Emacs.
  (setq mbct--roster (list (mbct--agent "i1" "wolf")))
  (magnus-bridge-mode 1)
  (mbct--hello-ok '(("c1" . "wolf")))
  (should (= 12345 magnus-bridge--port))
  (with-temp-file mbct--daemon-file
    (insert "{\"port\": 23456, \"token\": \"freshtoken\"}"))
  ;; Simulate the scheduled retry firing after a failure.
  (magnus-bridge--hello)
  (should (= 23456 magnus-bridge--port))
  (should (string= "freshtoken" magnus-bridge--token))
  (should (mbct--find "hello")))

(mbct-deftest magnus-bridge-test-default-typist-settles-before-return
  ;; The submitting return must arrive as its OWN keypress, after the text
  ;; burst settles.  Glued together, Claude Code's paste detection eats the
  ;; return as a composer newline: the message sits typed-but-unsent until
  ;; the NEXT delivery flushes both (found live, 2026-07-28).  The stub
  ;; typist used everywhere else in this suite can never catch this — the
  ;; default typist's timing IS the behavior under test.
  (let ((calls nil))
    (cl-letf (((symbol-function 'vterm-send-string)
               (lambda (s &optional _paste) (push (list 'string (float-time)) calls) s))
              ((symbol-function 'vterm-send-return)
               (lambda () (push (list 'return (float-time)) calls)))
              ((symbol-function 'vterm-send-escape)
               (lambda () (push (list 'escape (float-time)) calls))))
      (with-temp-buffer
        (magnus-bridge--default-type (current-buffer) "hello wolf" 'text))
      (setq calls (nreverse calls))
      (should (equal (mapcar #'car calls) '(string return)))
      (should (>= (- (cadr (nth 1 calls)) (cadr (nth 0 calls)))
                  (* 0.9 magnus-bridge-submit-settle)))
      ;; Escape stays a lone keypress: no trailing return to mis-submit.
      (setq calls nil)
      (with-temp-buffer
        (magnus-bridge--default-type (current-buffer) "" 'escape))
      (should (equal (mapcar #'car calls) '(escape))))))

(mbct-deftest magnus-bridge-test-text-routes-through-magnus-terminal-fifo
  ;; One typist per terminal: when Magnus exposes its FIFO boundary, TEXT
  ;; deliveries go through it — no raw vterm writes, no settle — ending the
  ;; two-writer race (magnus PR #7 review, terminal-FIFO × settle window).
  ;; submitted/queued both transfer custody; nil = undelivered marker.
  (let ((calls nil) (vterm-calls nil))
    (cl-letf (((symbol-function 'magnus-terminal-try-submit)
               (lambda (instance text &rest keys)
                 (push (list instance text keys) calls) 'submitted))
              ((symbol-function 'magnus-instances-active-list)
               (lambda () '(fake-inst)))
              ((symbol-function 'magnus-instance-buffer)
               (lambda (_i) (current-buffer)))
              ((symbol-function 'vterm-send-string)
               (lambda (&rest a) (push a vterm-calls)))
              ((symbol-function 'vterm-send-return)
               (lambda () (push 'return vterm-calls)))
              ((symbol-function 'vterm-send-escape)
               (lambda () (push 'escape vterm-calls))))
      (with-temp-buffer
        (should (eq t (magnus-bridge--default-type (current-buffer) "hello" 'text)))
        (should (equal calls
                       '((fake-inst "hello" (:allow-focused t)))))
        (should-not vterm-calls)
        ;; The boundary refusing (nil) becomes the dispatcher's no-ack marker.
        (cl-letf (((symbol-function 'magnus-terminal-try-submit)
                   (lambda (&rest _) nil)))
          (should (eq 'magnus-bridge-undelivered
                      (magnus-bridge--default-type (current-buffer) "again" 'text))))
        ;; KEY deliveries stay on the direct vterm path even with the FIFO
        ;; present — single whitelisted keys answer open dialogs.
        (magnus-bridge--default-type (current-buffer) "1" 'key)
        (should (member 'return vterm-calls))))))

(mbct-deftest magnus-bridge-test-dispatch-honors-undelivered-marker
  ;; 'magnus-bridge-undelivered from the typist = do not ack (daemon
  ;; redelivers).  A stub returning nil keeps the old typed-and-ack meaning,
  ;; so every pre-existing type-function stub stays valid.
  (cl-letf (((symbol-function 'magnus-bridge--flagged-p) (lambda (_) nil)))
    (with-temp-buffer
      (let ((magnus-bridge-type-function
             (lambda (&rest _) 'magnus-bridge-undelivered)))
        (should-not (magnus-bridge--dispatch
                     (list :buffer (current-buffer) :instance-id "i1")
                     "hello" nil)))
      (let ((magnus-bridge-type-function (lambda (&rest _) nil)))
        (should (magnus-bridge--dispatch
                 (list :buffer (current-buffer) :instance-id "i1")
                 "hello" nil))))))

(mbct-deftest magnus-bridge-test-agy-activity-lifecycle
  ;; Antigravity USER_INPUT / tool-calling steps emit active=t; a completed
  ;; PLANNER_RESPONSE with visible content and no tool_calls emits active=false.
  (let* ((file (mbct--trace-file ""))
         (agent (mbct--agent "g1" "Neon" 'agy "conv-act-1"))
         (now (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t)))
    (puthash "g1" file mbct--trace-files)
    (setq mbct--roster (list agent))
    (magnus-bridge-mode 1)
    (mbct--hello-ok '(("contact-g1" . "Neon")))
    ;; Turn starts on USER_INPUT.
    (mbct--append
     file
     (concat (json-serialize
              (list :step_index 0 :type "USER_INPUT" :status "DONE"
                    :created_at now :content "check tests"))
             "\n"))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((act (mbct--find "/local/transport/activity")))
      (should act)
      (should (eq t (plist-get (nth 2 act) :active))))
    (mbct--respond "/local/transport/activity" 200 '((ok . t)))
    ;; Tool-calling PLANNER_RESPONSE keeps active=t even with progress text.
    (mbct--append
     file
     (concat (json-serialize
              (list :step_index 1 :type "PLANNER_RESPONSE" :status "DONE"
                    :created_at now :content "Running tests..."
                    :tool_calls [(:name "run_command")]))
             "\n"))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((act (mbct--find "/local/transport/activity")))
      (should act)
      (should (eq t (plist-get (nth 2 act) :active))))
    (mbct--respond "/local/transport/activity" 200 '((ok . t)))
    ;; Final PLANNER_RESPONSE without tool_calls clears activity to :false.
    (mbct--append file (mbct--agy-response-line 2 "All green!"))
    (magnus-bridge--poll-agy-completions magnus-bridge--generation)
    (let ((act (mbct--find "/local/transport/activity")))
      (should act)
      (should (eq :false (plist-get (nth 2 act) :active))))))

(mbct-deftest magnus-bridge-test-empty-roster-obtains-mobile-magnus-lease
  ;; When 0 hostable agents are running (e.g. all archived), Emacs still
  ;; obtains an idle lease so Mobile Magnus (+ New / Resurrect / DND) stays up,
  ;; without starting an empty mail long-poll.
  (setq mbct--roster nil)
  (magnus-bridge-mode 1)
  (let ((hello (mbct--find "hello")))
    (should hello)
    (should (= 0 (length (plist-get (nth 2 hello) :agents)))))
  (mbct--hello-ok nil "idle-lease")
  (should (equal "idle-lease" magnus-bridge--lease))
  (should (null magnus-bridge--contacts))
  (should-not (mbct--find "mail"))
  ;; Empty attest keeps the 0-agent lease fresh.
  (magnus-bridge--post-attest magnus-bridge--generation)
  (let ((attest (mbct--find "attest")))
    (should attest)
    (should (= 0 (length (plist-get (nth 2 attest) :states))))))

(mbct-deftest magnus-bridge-test-pending-session-sync-accelerates-join
  ;; A newly spawned agent starts without a session ID; the fast session-sync
  ;; watch detects session capture and triggers re-hello immediately.
  (let* ((pending (plist-put (mbct--agent "i-new" "calm-wolf" 'agy)
                             :session-id nil)))
    (setq mbct--roster (list pending))
    (magnus-bridge-mode 1)
    (mbct--hello-ok nil "lease-before-sid")
    (should (timerp magnus-bridge--sync-timer))
    ;; Simulate Magnus capturing the session ID 1.5s later.
    (setq mbct--roster
          (list (plist-put (copy-sequence pending) :session-id "sid-123")))
    (setq mbct--requests nil)
    (magnus-bridge--session-sync-tick magnus-bridge--generation)
    (let ((hello (mbct--find "hello")))
      (should hello)
      (should (= 1 (length (plist-get (nth 2 hello) :agents))))
      (should (equal "sid-123"
                     (plist-get (aref (plist-get (nth 2 hello) :agents) 0)
                                :session_id))))))

(provide 'magnus-bridge-test)

;;; magnus-bridge-test.el ends here
