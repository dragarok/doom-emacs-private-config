;;; crew.el --- One screen for every agent, and the Manager to talk to -*- lexical-binding: t -*-

;;; Commentary:
;; The agents run in Herdr, of any kind (Claude, OpenCode, Antigravity, Pi,
;; Hermes).  `crew' (~/.doom.d/crew/crew) is the one command that lists,
;; reads, tells and starts them, and a watcher started at login tells the
;; Manager (an agent itself) whenever one finishes or needs you.  See
;; ~/.doom.d/crew/README.org.
;;
;; This file is the Emacs side:
;;   `crew-board'   (SPC j j) every agent, the ones that need you first, what
;;                  each is doing, and what was said on your behalf;
;;   `crew-ask'     talk to the Manager (voice uses it too);
;;   `crew-status'  one sentence: who needs you, how many are working.
;;
;; Every call to crew runs as a subprocess: nothing here blocks Emacs, and a
;; frozen Emacs stops nothing, since the agents and the watcher live outside
;; it.  On the phone the same commands run crew on the Mac over ssh.

;;; Code:

(require 'json)
(require 'subr-x)

(defvar claude-remote-machines)
(defvar claude-remote-ssh-key)
(declare-function claude-remote--host "claude-remote")
(declare-function claude-remote-mac "claude-remote")
(declare-function herdr-workspace-open "herdr-workspace")
(declare-function magit-status "magit")
(declare-function project-root "project")
(declare-function evil-set-initial-state "evil")

(defgroup crew nil "Agents in Herdr, through crew." :group 'tools)

(defcustom crew-program (expand-file-name "~/.doom.d/crew/crew")
  "The crew command on this machine."
  :type 'file)

(defcustom crew-remote-command
  '("/opt/homebrew/bin/python3" "/Users/alokregmi/.doom.d/crew/crew")
  "How the phone runs crew on the Mac over ssh: interpreter and script.
Absolute, because ssh runs it outside a login shell."
  :type '(repeat string))

(defcustom crew-refresh-seconds 3
  "How often the board refreshes while it is on screen."
  :type 'number)

(defconst crew-kinds '("claude" "opencode" "agy" "pi" "hermes")
  "Agent kinds offered when starting one.")

;;;; Running crew

(defun crew--remote-p ()
  "Non-nil on the phone, where crew runs on the Mac."
  (and (boundp 'IS-ANDROID) IS-ANDROID))

(defun crew--command (args)
  "The argv that runs crew with ARGS, here or on the Mac."
  (if (not (crew--remote-p))
      (cons crew-program args)
    (require 'claude-remote)
    (let* ((machine (assq 'mac claude-remote-machines))
           (p (cdr machine))
           (key (expand-file-name (or (plist-get p :ssh-key) claude-remote-ssh-key))))
      (list "ssh" "-i" key "-o" "BatchMode=yes" "-o" "ConnectTimeout=8"
            (format "%s@%s" (plist-get p :user) (claude-remote--host machine))
            (mapconcat #'shell-quote-argument (append crew-remote-command args) " ")))))

(defun crew--run (args &optional callback)
  "Run crew with ARGS in the background; CALLBACK gets (OK OUTPUT)."
  (let ((out (generate-new-buffer " *crew*")))
    (make-process
     :name "crew" :buffer out :noquery t :connection-type 'pipe
     :command (crew--command args)
     :sentinel
     (lambda (proc _event)
       (unless (process-live-p proc)
         (let ((ok (and (eq (process-status proc) 'exit) (zerop (process-exit-status proc))))
               (text (with-current-buffer out (string-trim (buffer-string)))))
           (kill-buffer out)
           (if callback
               (funcall callback ok text)
             (message "%s" (if ok text (concat "crew: " (string-remove-prefix "crew: " text)))))))))))

(defun crew--json (text)
  (json-parse-string text :object-type 'plist :array-type 'list :null-object nil :false-object nil))

;;;; Talking to the Manager

;;;###autoload
(defun crew-ask (text &optional device)
  "Tell the Manager TEXT.  DEVICE (\"phone\"/\"mac\"): where it was said, so
the answer is spoken there; voice passes it, typing does not."
  (interactive (list (read-string "Manager: ")))
  (crew--run (append (list "ask") (and device (list "--device" device)) (list text)))
  "Told the Manager")

;;;###autoload
(defun crew-voice-ask (text)
  "Tell the Manager TEXT, said aloud on this device: the answer comes back here."
  (crew-ask text (if (crew--remote-p) "phone" "mac")))

;;;###autoload
(defun crew-pause ()
  "Stop telling the Manager about agents until `crew-resume'."
  (interactive)
  (crew--run '("pause"))
  "Manager paused")

;;;###autoload
(defun crew-resume ()
  "Tell the Manager about agents again."
  (interactive)
  (crew--run '("resume"))
  "Manager resumed")

;;;###autoload
(defun crew-voice-status ()
  "Say aloud, on this device, who needs you and how many agents are working."
  (crew--run (list "status" "--speak" "--device" (if (crew--remote-p) "phone" "mac")))
  "Checking the agents")

;;;###autoload
(defun crew-status ()
  "Say in one sentence who needs you and how many agents are working."
  (interactive)
  (crew--run '("board")
             (lambda (ok text)
               (message "%s" (if ok (crew--summary (crew--json text)) (concat "crew: " text))))))

(defun crew--summary (board)
  "One sentence about BOARD, for a glance or for voice."
  (let* ((agents (seq-remove (lambda (a) (equal (plist-get a :name) "manager"))
                             (plist-get board :agents)))
         (need (seq-filter (lambda (a) (equal (plist-get a :status) "blocked")) agents))
         (working (seq-count (lambda (a) (equal (plist-get a :status) "working")) agents)))
    (concat
     (if need
         (format "%s need%s you: %s. "
                 (length need) (if (= (length need) 1) "s" "")
                 (mapconcat #'crew--spoken-name need ", "))
       "Nothing needs you. ")
     (format "%d working, %d in all." working (length agents)))))

(defun crew--spoken-name (a)
  (let ((title (plist-get a :title)))
    (if (string-empty-p title)
        (format "a new %s agent in %s" (plist-get a :kind) (plist-get a :project))
      title)))

;;;; The board

(defvar-local crew--board nil "The last board read, a plist.")
(defvar crew--timer nil)

(defface crew-needs-you '((t :inherit error :weight bold)) "An agent waiting on you.")
(defface crew-finished '((t :inherit success :weight bold)) "Finished, not looked at yet.")
(defface crew-working '((t :inherit warning)) "Working.")
(defface crew-idle '((t :inherit shadow)) "Idle.")
(defface crew-title '((t :weight bold)) "What an agent is doing.")

(defconst crew--status
  '(("blocked" "● NEEDS YOU" crew-needs-you)
    ("done"    "✓ finished " crew-finished)
    ("working" "◐ working  " crew-working)
    ("idle"    "○ idle     " crew-idle)
    ("unknown" "? unknown  " crew-idle)))

(defvar crew-board-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "RET") #'crew-board-open)
    (define-key m "o" #'crew-board-open)
    (define-key m "t" #'crew-board-read)
    (define-key m "s" #'crew-board-tell)
    (define-key m "a" #'crew-ask)
    (define-key m "M" #'crew-board-open-manager)
    (define-key m "n" #'crew-board-new)
    (define-key m "d" #'crew-board-dired)
    (define-key m "G" #'crew-board-magit)
    (define-key m "f" #'crew-board-find-file)
    (define-key m "p" #'crew-board-toggle-pause)
    (define-key m "l" #'crew-board-log)
    (define-key m "g" #'crew-board-refresh)
    (define-key m "j" #'next-line)
    (define-key m "k" #'previous-line)
    (define-key m "q" #'quit-window)
    (define-key m "?" #'crew-board-help)
    m)
  "Keys of the Agents board.")

(define-derived-mode crew-board-mode special-mode "Agents"
  "Every agent in Herdr, the ones that need you first.
\\{crew-board-mode-map}"
  (setq truncate-lines t)
  (setq-local revert-buffer-function (lambda (&rest _) (crew-board-refresh))))

(with-eval-after-load 'evil
  ;; Its own single-letter keys, not evil's.
  (evil-set-initial-state 'crew-board-mode 'emacs))

;;;###autoload
(defun crew-board ()
  "Show every agent: what needs you first, what each is doing."
  (interactive)
  (let ((buf (get-buffer-create "*Agents*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'crew-board-mode) (crew-board-mode)))
    (pop-to-buffer-same-window buf)
    (crew-board-refresh)
    (unless crew--timer
      (setq crew--timer (run-with-timer crew-refresh-seconds crew-refresh-seconds #'crew--tick)))))

(defun crew--tick ()
  "Refresh the board while it is on screen; stop once it is gone."
  (let ((buf (get-buffer "*Agents*")))
    (cond ((not buf) (cancel-timer crew--timer) (setq crew--timer nil))
          ((get-buffer-window buf 'visible) (with-current-buffer buf (crew-board-refresh t))))))

(defvar-local crew--refreshing nil)

(defun crew-board-refresh (&optional quiet)
  "Read the agents again.  QUIET: no message on failure (the timer)."
  (interactive)
  (let ((buf (get-buffer "*Agents*")))
    (when (and buf (not (buffer-local-value 'crew--refreshing buf)))
      (with-current-buffer buf (setq crew--refreshing t))
      (crew--run '("board")
                 (lambda (ok text)
                   (when (buffer-live-p buf)
                     (with-current-buffer buf
                       (setq crew--refreshing nil)
                       (if ok
                           (progn (setq crew--board (crew--json text)) (crew--render))
                         (unless quiet (message "crew: %s" text))))))))))

(defun crew--ago (since now)
  (if (not since) ""
    (let ((s (truncate (- now since))))
      (cond ((< s 60) (format "%ds" s))
            ((< s 3600) (format "%dm" (/ s 60)))
            ((< s 86400) (format "%dh%02d" (/ s 3600) (/ (% s 3600) 60)))
            (t (format "%dd" (/ s 86400)))))))

(defun crew--render ()
  "Draw `crew--board', keeping point on the same agent."
  (let* ((inhibit-read-only t)
         (here (plist-get (get-text-property (point) 'crew-agent) :pane))
         (line (line-number-at-pos))
         (now (plist-get crew--board :now))
         (agents (plist-get crew--board :agents))
         (manager (seq-find (lambda (a) (equal (plist-get a :name) "manager")) agents))
         (others (remove manager agents)))
    (erase-buffer)
    (insert (propertize "Agents" 'face 'bold)
            (propertize (format "   %s · RET open · t read · s tell · a ask Manager · n new · ? keys\n"
                                (crew--summary crew--board))
                        'face 'shadow))
    (insert (propertize
             (concat "Manager: "
                     (if manager
                         (cadr (assoc (plist-get manager :status) crew--status))
                       "not running (a: ask starts it)")
                     (if (plist-get crew--board :paused) " · PAUSED (p resumes)" "")
                     (if (plist-get crew--board :watching) "" " · watcher not running!")
                     "\n\n")
             'face 'shadow))
    (dolist (a others)
      (let* ((st (or (assoc (plist-get a :status) crew--status) (assoc "unknown" crew--status)))
             (title (plist-get a :title))
             (start (point)))
        (insert (propertize (cadr st) 'face (caddr st)) "  "
                (format "%-18.18s " (plist-get a :project))
                (propertize (if (string-empty-p title)
                                (format "(new %s session)" (plist-get a :kind))
                              title)
                            'face 'crew-title)
                (propertize (format "  %s%s"
                                    (crew--ago (plist-get a :since) now)
                                    (if (equal (plist-get a :kind) "claude") ""
                                      (concat " · " (plist-get a :kind))))
                            'face 'shadow)
                "\n")
        (put-text-property start (point) 'crew-agent a)))
    (unless others (insert (propertize "No agents running.  n starts one.\n" 'face 'shadow)))
    (when-let* ((log (plist-get crew--board :log)))
      (insert "\n" (propertize "Said on your behalf\n" 'face 'shadow))
      (dolist (e log)
        (insert (propertize (format "  %s %s → %s: %s\n"
                                    (substring (plist-get e :ts) 11 16)
                                    (plist-get e :from) (plist-get e :to)
                                    (truncate-string-to-width
                                     (replace-regexp-in-string "\n" " " (or (plist-get e :text) ""))
                                     100 nil nil "…"))
                            'face 'shadow))))
    ;; Back to the same agent, else the same line.
    (goto-char (point-min))
    (if-let* ((m (and here (text-property-search-forward
                           'crew-agent here (lambda (pane a) (equal pane (plist-get a :pane)))))))
        (goto-char (prop-match-beginning m))
      (forward-line (1- line)))))

(defun crew--at-point ()
  (or (get-text-property (point) 'crew-agent)
      (user-error "No agent on this line")))

(defun crew--where (a)
  "A's project directory, on this machine."
  (when (crew--remote-p) (user-error "That is on the Mac; open it there"))
  (let ((cwd (plist-get a :cwd)))
    (or (and (fboundp 'project-current)
             (when-let* ((p (project-current nil cwd))) (project-root p)))
        cwd)))

(defun crew-board-open ()
  "Go to the agent's terminal in Herdr."
  (interactive)
  (let ((pane (plist-get (crew--at-point) :pane)))
    (crew--run (list "focus" pane)
               (lambda (ok text)
                 (if (not ok) (message "crew: %s" text)
                   (if (crew--remote-p) (claude-remote-mac) (herdr-workspace-open)))))))

(defun crew-board-open-manager ()
  "Go to the Manager's terminal."
  (interactive)
  (crew--run (list "focus" "manager")
             (lambda (ok text)
               (if (not ok) (message "crew: %s" text)
                 (if (crew--remote-p) (claude-remote-mac) (herdr-workspace-open))))))

(defun crew-board-read ()
  "What the agent has been doing: its last exchanges, or its screen."
  (interactive)
  (let* ((a (crew--at-point))
         (buf (get-buffer-create (format "*agent: %s*" (crew--spoken-name a)))))
    (crew--run (list "read" (plist-get a :pane) "--turns" "6" "--lines" "150")
               (lambda (_ok text)
                 (with-current-buffer buf
                   (let ((inhibit-read-only t))
                     (erase-buffer)
                     (insert text)
                     (goto-char (point-max))
                     (if (fboundp 'markdown-view-mode) (markdown-view-mode) (view-mode))))
                 (pop-to-buffer buf)))))

(defun crew-board-tell ()
  "Type a message into the agent and send it."
  (interactive)
  (let* ((a (crew--at-point))
         (text (read-string (format "Tell %s: " (crew--spoken-name a)))))
    (crew--run (list "tell" (plist-get a :pane) text)
               (lambda (_ok text) (message "%s" text) (crew-board-refresh t)))))

(defun crew-board-new (dir kind prompt)
  "Start an agent of KIND in DIR, with PROMPT as its first message."
  (interactive
   (list (if (fboundp 'project-prompt-project-dir)
             (project-prompt-project-dir)
           (read-directory-name "Project: "))
         (completing-read "Kind: " crew-kinds nil t nil nil "claude")
         (read-string "First message (empty: none): ")))
  (crew--run (append (list "start" (expand-file-name dir) "--kind" kind)
                     (unless (string-empty-p prompt) (list "--prompt" prompt)))
             (lambda (_ok text) (message "%s" text) (crew-board-refresh t))))

(defun crew-board-dired ()
  "Dired at the agent's project."
  (interactive)
  (dired (crew--where (crew--at-point))))

(defun crew-board-magit ()
  "Magit for the agent's project."
  (interactive)
  (magit-status (crew--where (crew--at-point))))

(defun crew-board-find-file ()
  "Find a file in the agent's project."
  (interactive)
  (let ((default-directory (crew--where (crew--at-point))))
    (if (fboundp 'project-find-file) (project-find-file) (call-interactively #'find-file))))

(defun crew-board-toggle-pause ()
  "Pause or resume telling the Manager about agents."
  (interactive)
  (crew--run (list (if (plist-get crew--board :paused) "resume" "pause"))
             (lambda (_ok text) (message "%s" text) (crew-board-refresh t))))

(defun crew-board-log ()
  "Everything said on your behalf lately."
  (interactive)
  (let ((buf (get-buffer-create "*crew log*")))
    (crew--run '("log" "-n" "200")
               (lambda (_ok text)
                 (with-current-buffer buf
                   (let ((inhibit-read-only t)) (erase-buffer) (insert text) (view-mode)))
                 (pop-to-buffer buf)))))

(defun crew-board-help ()
  "Show the board's keys."
  (interactive)
  (message "RET open · t read · s tell it · a ask Manager · M Manager · n new agent · d dired · G magit · f find file · p pause · l log · g refresh"))

(provide 'crew)
;;; crew.el ends here
