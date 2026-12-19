;;; people.el --- People met, what is owed, by when -*- lexical-binding: t -*-

;;; Commentary:
;; Everyone you know has an org-roam note, #+filetags: :person:.  What you
;; did together is a dated line under its "* Meetings", linked to the day.
;;
;; One way in: `people-list' (Home's People button, SPC o v P).  It says
;; who to reconnect with, who you met lately, everyone else, and has
;; "Met someone" and a search.  A name opens that person's page
;; (`people-page'): when you last met and what about, what is open between
;; you both ways (tap a task to settle it), add a task, send what is open
;; (the phone's share sheet: Telegram, mail), how often you mean to meet.
;;
;; Logging a meeting: right after, `people-met' (or say "met Ram about
;; the visa" to the island).  The evening review shows who is logged and
;; asks only "anyone else?".  Then, each a loop an empty answer ends:
;;
;;   Due today           Every open task in tasks.org due today or before:
;;                       done, tomorrow, another day, keep, or drop.  For a
;;                       delegated one: did they do it.
;;   To keep             New tasks and delegations: what, with whom, who
;;                       does it (you, or them: a delegation), and by when
;;                       (a DEADLINE: every task is dated).
;;
;; In tasks.org a task you do for someone is TODO with :FOR:, one they do
;; is WAITING with :DELEGATED_TO:, both a link to the person's note.
;;
;; Reconnecting: a person's note may say :REACH_EVERY: 3w (set once, on
;; their page).  When that long has passed since you last met, they show
;; under Reconnect: on the People screen, on Home, in the weekly review.
;;
;; SPC o v O   everything open, yours and delegated, by deadline
;; SPC o v S   what is open with one person, sent (phone) or copied (Mac)

;;; Code:

(require 'org)
(require 'org-id)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar org-tasks-file)
(defvar org-roam-directory)
(declare-function day-log--today "day-log")
(declare-function day-log-daily-buffer "day-log")

;;;; People

(defun people--dir ()
  (or (bound-and-true-p org-roam-directory) (expand-file-name "notes" org-directory)))

(defun people--today ()
  "Today, YYYY-MM-DD, turning when the daily review's day turns."
  (if (or (fboundp 'day-log--today) (require 'day-log nil t))
      (day-log--today)
    (format-time-string "%F")))

(defvar people--cache nil "(STAMP . PEOPLE), PEOPLE as from `people-all'.")

(defun people-all ()
  "Everyone with a note: a list of (TITLE FILE ID), by title.
From org-roam's database (20 ms) when it is there, else read from the
notes (1.3 s on the Mac)."
  (or (and (require 'org-roam nil t)
           (ignore-errors
             (sort (org-roam-db-query
                    [:select [nodes:title nodes:file nodes:id] :from nodes
                     :inner-join tags :on (= nodes:id tags:node-id)
                     :where (and (= tags:tag "person") (= nodes:level 0))])
                   (lambda (a b) (string-lessp (downcase (car a)) (downcase (car b)))))))
      (people--scan)))

(defun people--scan ()
  (let* ((dir (people--dir))
         (stamp (file-attribute-modification-time (file-attributes dir))))
    (if (equal stamp (car people--cache))
        (cdr people--cache)
      (let ((case-fold-search t) out)
        (with-temp-buffer
          (dolist (file (directory-files dir t "\\.org\\'"))
            (unless (string-match-p "sync-conflict" file)
              (erase-buffer)
              (ignore-errors (insert-file-contents file nil 0 700))
              (goto-char (point-min))
              (when (re-search-forward "^#\\+filetags:.*:person:" nil t)
                (goto-char (point-min))
                (let ((id (and (re-search-forward "^:ID:[ \t]+\\(\\S-+\\)" nil t) (match-string 1)))
                      (title (progn (goto-char (point-min))
                                    (and (re-search-forward "^#\\+title:[ \t]*\\(.+?\\)[ \t]*$" nil t)
                                         (match-string 1)))))
                  (when (and id title)
                    (push (list title file id) out)))))))
        (setq out (sort out (lambda (a b) (string-lessp (downcase (car a)) (downcase (car b))))))
        (setq people--cache (cons stamp out))
        out))))

(defun people-note (name)
  "NAME's (TITLE FILE ID), their note made if they have none."
  (let ((name (string-trim name)))
    (or (assoc-string name (people-all) t)
        (let* ((slug (replace-regexp-in-string "[^a-z0-9]+" "_" (downcase name)))
               (slug (string-trim slug "_+" "_+"))
               (file (expand-file-name (concat slug ".org") (people--dir)))
               (file (if (file-exists-p file)
                         (expand-file-name (concat "per_" slug ".org") (people--dir))
                       file))
               (id (org-id-uuid)))
          (with-temp-file file
            (insert ":PROPERTIES:\n:ID:       " id "\n"
                    ":CREATED:  " (format-time-string "[%F %a %H:%M]") "\n:END:\n"
                    "#+TITLE: " name "\n#+filetags: :person:\n\n* Meetings\n"))
          (when (fboundp 'org-id-add-location) (org-id-add-location id file))
          (when (fboundp 'org-roam-db-update-file) (ignore-errors (org-roam-db-update-file file)))
          (setq people--cache nil)
          (message "New note for %s" name)
          (list name file id)))))

(defun people-link (person)
  (format "[[id:%s][%s]]" (nth 2 person) (nth 0 person)))

;;;; What each note says: meetings, how often to meet

(defvar people--facts (make-hash-table :test #'equal)
  "FILE -> (MTIME . FACTS), FACTS as from `people-facts'.")

(defconst people--meeting-re
  (concat "^[ \t]*[-+] \\(?:\\[\\[[^]]*\\]\\[\\)?"
          "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)[^]\n]*\\(?:\\]\\]\\)?[ \t]*\\(.*\\)$")
  "A meeting line: the day (often a link to it), then what it was about.")

(defun people-facts (person)
  "PERSON's note, read: plist :meetings ((DATE . ABOUT) ...), oldest
first, and :every, the REACH_EVERY setting or nil.  Read again only
when the file changed."
  (let* ((file (nth 1 person))
         (mtime (file-attribute-modification-time (file-attributes file)))
         (hit (gethash file people--facts)))
    (if (and hit (equal (car hit) mtime))
        (cdr hit)
      (let (meetings every)
        (when mtime
          (with-temp-buffer
            (insert-file-contents file)
            (goto-char (point-min))
            (when (re-search-forward "^:REACH_EVERY:[ \t]*\\(\\S-+\\)"
                                     (save-excursion (or (re-search-forward "^\\* " nil t) (point-max))) t)
              (setq every (match-string 1)))
            (goto-char (point-min))
            (when (re-search-forward "^\\* Meetings\\b" nil t)
              (let ((end (save-excursion (if (re-search-forward "^\\* " nil t) (point) (point-max)))))
                (while (re-search-forward people--meeting-re end t)
                  (push (cons (match-string 1) (string-trim (match-string 2))) meetings))))))
        (let ((facts (list :meetings (sort (nreverse meetings) (lambda (a b) (string< (car a) (car b))))
                           :every every)))
          (puthash file (cons mtime facts) people--facts)
          facts)))))

(defun people-last-met (person)
  "(DATE . ABOUT) of the last time PERSON was met, or nil."
  (car (last (plist-get (people-facts person) :meetings))))

(defun people--days (every)
  "EVERY, as \"3w\" (d, w, m, y), in days; nil if it isn't one."
  (when (and every (string-match "\\`\\([0-9]+\\)\\([dwmy]\\)\\'" every))
    (* (string-to-number (match-string 1 every))
       (pcase (match-string 2 every) ("d" 1) ("w" 7) ("m" 30) ("y" 365)))))

(defun people--between (from to)
  "Days from FROM to TO, both YYYY-MM-DD."
  (round (/ (float-time (time-subtract (date-to-time (concat to " 12:00"))
                                       (date-to-time (concat from " 12:00"))))
            86400)))

(defun people--ago (date &optional today)
  "How long ago DATE was, in words."
  (let ((n (people--between date (or today (people--today)))))
    (cond ((<= n 0) "today") ((= n 1) "yesterday") ((< n 14) (format "%d days ago" n))
          ((< n 60) (format "%d weeks ago" (/ n 7))) (t (format "%d months ago" (/ n 30))))))

(defun people--every-words (every)
  (when-let* ((days (people--days every)))
    (let ((n (string-to-number every)))
      (format "every %s" (if (= n 1)
                             (pcase (substring every -1) ("d" "day") ("w" "week") ("m" "month") ("y" "year"))
                           (format "%d %s" n (pcase (substring every -1)
                                               ("d" "days") ("w" "weeks") ("m" "months") ("y" "years"))))))))

(defun people-overdue (&optional date)
  "Those due a reconnect on DATE (today): ((PERSON . DAYS-LATE) ...),
the latest first.  Someone never met is late since today."
  (let* ((date (or date (people--today))) out)
    (dolist (p (people-all))
      (when-let* ((days (people--days (plist-get (people-facts p) :every))))
        (let* ((last (car (people-last-met p)))
               (late (if last (- (people--between last date) days) 0)))
          (when (>= late 0) (push (cons p late) out)))))
    (sort out (lambda (a b) (> (cdr a) (cdr b))))))

(defun people-met-between (from to)
  "Who was met from FROM to TO, both YYYY-MM-DD: ((PERSON . TIMES) ...)."
  (let (out)
    (dolist (p (people-all))
      (let ((n (cl-count-if (lambda (m) (and (not (string< (car m) from)) (not (string< to (car m)))))
                            (plist-get (people-facts p) :meetings))))
        (when (> n 0) (push (cons p n) out))))
    (nreverse out)))

;;;; Picking someone

(defun people--by-recent ()
  "Everyone, the most lately met first, then the rest by name."
  (let* ((all (people-all))
         (met (seq-filter #'people-last-met all)))
    (append (sort met (lambda (a b) (string< (car (people-last-met b)) (car (people-last-met a)))))
            (seq-remove #'people-last-met all))))

(defun people-read (prompt &optional exclude)
  "A person picked or typed at PROMPT (their note made if new), or nil
for an empty answer.  Lately met come first.  EXCLUDE: titles not to offer."
  (let* ((names (seq-remove (lambda (n) (member n exclude)) (mapcar #'car (people--by-recent))))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      '(metadata (category . person) (display-sort-function . identity))
                    (complete-with-action action names string pred))))
         (name (string-trim (completing-read prompt table))))
    (unless (string-empty-p name)
      (people-note name))))

;;;; Meetings

(defun people--day-link (date)
  "A link to DATE's daily note (made if it isn't there), or DATE."
  (or (and (or (fboundp 'day-log-daily-buffer) (require 'day-log nil t))
           (let* ((new (not (day-log-daily-buffer date)))
                  (buf (day-log-daily-buffer date t)))
             (with-current-buffer buf
               (let ((id (org-with-wide-buffer (org-entry-get (point-min) "ID"))))
                 ;; A note made just now is saved, so the link has a file to go to.
                 (when new (save-buffer))
                 (and id (format "[[id:%s][%s]]" id date))))))
      date))

(defun people-add-meeting (person date about)
  "Under PERSON's \"* Meetings\": DATE (a link to its daily note) and
ABOUT, a line."
  (let ((line (concat "- " (people--day-link date) (if (string-empty-p about) "" (concat " " about)) "\n")))
    (with-current-buffer (find-file-noselect (nth 1 person))
      (org-with-wide-buffer
       (goto-char (point-min))
       (if (re-search-forward "^\\* Meetings\\b" nil t)
           (org-end-of-subtree t t)
         (goto-char (point-max))
         (unless (bolp) (insert "\n"))
         (insert "\n* Meetings\n"))
       (unless (bolp) (insert "\n"))
       ;; Before the blank lines that end the subtree.
       (skip-chars-backward "\n")
       (forward-line 1)
       (unless (bolp) (insert "\n"))
       (insert line))
      (save-buffer))))

(defun people-met-on (date)
  "Everyone met on DATE."
  (mapcar #'car (people-met-between date date)))

;;;###autoload
(defun people-met (&optional person about)
  "You met someone: PERSON (picked) and what ABOUT, a line, today."
  (interactive)
  (let* ((person (or person (people-read "Met: ") (user-error "No one picked")))
         (about (or about (string-trim (read-string (format "With %s, about: " (car person)))))))
    (people-add-meeting person (people--today) about)
    (when-let* ((buf (get-buffer "*People*"))) (with-current-buffer buf (people--redraw)))
    (message "Met %s%s" (car person) (if (string-empty-p about) "" (concat ": " about)))))

(defun people-ask-met (date)
  "Who was met on DATE, one by one, each with a line of what about.
Those already logged that day are said and not asked about again.
Returns the links to everyone met on DATE."
  (let* ((logged (people-met-on date))
         (asked nil) person)
    (when logged
      (message "Met today: %s" (mapconcat #'car logged ", ")))
    (while (setq person (people-read
                         (cond (asked "Met anyone else? (RET: no) ")
                               (logged (format "Met today: %s.  Anyone else? (RET: no) "
                                               (mapconcat #'car logged ", ")))
                               (t "Who did you meet today? (RET: no one) "))
                         (mapcar #'car (append logged asked))))
      (people-add-meeting person date
                          (string-trim (read-string (format "With %s, about: " (car person)))))
      (push person asked))
    (delete-dups (mapcar #'people-link (append logged (nreverse asked))))))

;;;; Tasks and delegations

(defun people--tasks-buffer () (find-file-noselect org-tasks-file))

(defun people-add-task (text person doer date)
  "TEXT, due DATE, into tasks.org: yours (TODO, :FOR: PERSON) when DOER
is \"me\", else theirs (WAITING, :DELEGATED_TO: PERSON)."
  (with-current-buffer (people--tasks-buffer)
    (org-with-wide-buffer
     (goto-char (point-max))
     (unless (bolp) (insert "\n"))
     (insert (format "* %s %s\nDEADLINE: <%s>\n:PROPERTIES:\n:CREATED:  %s\n"
                     (if (equal doer "me") "TODO" "WAITING") text
                     (format-time-string "%F %a" (org-time-string-to-time date))
                     (format-time-string "[%F %a %H:%M]")))
     (when person
       (insert (format ":%s: %s\n" (if (equal doer "me") "FOR" "DELEGATED_TO") (people-link person))))
     (insert ":END:\n"))
    (save-buffer)))

(defun people--ask-one-task (text person)
  "Who does TEXT (with PERSON, or nobody) and by when, then add it."
  (let* ((doer (if person
                   (completing-read (format "Who does it? ") (list "me" (car person)) nil t nil nil "me")
                 "me"))
         (date (org-read-date nil nil nil "By when? " nil "+1d")))
    (people-add-task text person doer date)))

(defun people-ask-tasks ()
  "New tasks and delegations, one by one; returns how many."
  (let ((n 0) text)
    (while (not (string-empty-p
                 (setq text (string-trim (read-string (if (> n 0) "Another task or delegation? (RET: no) "
                                                        "Anything to do or delegate? (RET: no) "))))))
      (people--ask-one-task text (people-read "With whom? (RET: no one) "))
      (cl-incf n))
    n))

(defun people--who (key)
  "The person in property KEY at point, by name, or nil."
  (when-let* ((v (org-entry-get nil key)))
    (if (string-match "\\[\\[[^]]+\\]\\[\\([^]]+\\)\\]\\]" v) (match-string 1 v) v)))

(defun people-open ()
  "Open tasks in tasks.org: plists :marker :heading :state :due (string or
nil) :deadline-p :for :delegated."
  (with-current-buffer (people--tasks-buffer)
    (org-with-wide-buffer
     (let (out)
       (org-map-entries
        (lambda ()
          (let* ((state (org-get-todo-state))
                 (deadline (org-entry-get nil "DEADLINE"))
                 (scheduled (org-entry-get nil "SCHEDULED"))
                 (due (or deadline scheduled)))
            (when (and state (not (member state org-done-keywords)))
              (push (list :marker (point-marker) :heading (substring-no-properties (org-get-heading t t t t)) :state state
                          :due (and due (substring (org-trim due) 1 11))
                          :deadline-p (and deadline t)
                          :for (people--who "FOR") :delegated (people--who "DELEGATED_TO"))
                    out)))))
       (sort (nreverse out)
             (lambda (a b) (string< (or (plist-get a :due) "9") (or (plist-get b :due) "9"))))))))

(defun people-open-with (name)
  "Open tasks with NAME: (MINE . THEIRS)."
  (let ((tasks (seq-filter (lambda (task) (or (equal (plist-get task :for) name)
                                              (equal (plist-get task :delegated) name)))
                           (people-open))))
    (cons (seq-remove (lambda (task) (plist-get task :delegated)) tasks)
          (seq-filter (lambda (task) (plist-get task :delegated)) tasks))))

(defun people--label (task)
  (concat (if-let* ((who (plist-get task :delegated))) (format "%s's: " who) "")
          (plist-get task :heading)
          (if-let* ((who (plist-get task :for))) (format " (for %s)" who) "")))

(defun people--move (task date)
  (org-with-point-at (plist-get task :marker)
    (let ((org-log-reschedule 'time) (org-log-redeadline 'time))
      (if (or (plist-get task :deadline-p) (not (org-entry-get nil "SCHEDULED")))
          (org-deadline nil date)
        (org-schedule nil date)))))

(defun people--set-state (task state)
  (org-with-point-at (plist-get task :marker)
    (let ((org-inhibit-logging 'note))
      (org-todo state))))

(defun people-settle (task &optional prompt)
  "Ask what became of TASK: done (they did it), tomorrow, another day,
keep or drop, and do it.  Returns done, moved, kept or dropped."
  (let ((answer (completing-read
                 (or prompt (format "%s: " (people--label task)))
                 (list (if (plist-get task :delegated) "they did it" "done")
                       "tomorrow" "another day" "keep" "drop")
                 nil t)))
    (prog1 (pcase answer
             ((or "done" "they did it") (people--set-state task "DONE") 'done)
             ("tomorrow" (people--move task "+1d") 'moved)
             ("another day" (people--move task (org-read-date nil nil nil "To when? ")) 'moved)
             ("drop" (people--set-state task "CANCELED") 'dropped)
             (_ 'kept))
      (with-current-buffer (people--tasks-buffer) (save-buffer)))))

(defun people-check-due (date)
  "Each open task due on DATE or before, asked about in turn.
Returns a line saying what became of them, or nil if there were none."
  (let ((due (seq-filter (lambda (task) (and (plist-get task :due) (not (string< date (plist-get task :due)))))
                         (people-open)))
        (counts nil))
    (dolist (task due)
      (let ((late (string< (plist-get task :due) date)))
        (push (people-settle task (format "%s%s: " (people--label task)
                                          (if late (format " (due %s)" (plist-get task :due)) "")))
              counts)))
    (when due
      (string-join (delq nil (mapcar (lambda (k) (let ((n (cl-count k counts)))
                                                   (and (> n 0) (format "%d %s" n k))))
                                     '(done moved kept dropped)))
                   ", "))))

(defun people-today-counts (date)
  "(MINE . THEIRS): open tasks due on DATE or before."
  (let ((mine 0) (theirs 0))
    (dolist (task (people-open))
      (when (and (plist-get task :due) (not (string< date (plist-get task :due))))
        (if (plist-get task :delegated) (cl-incf theirs) (cl-incf mine))))
    (cons mine theirs)))

;;;; Seeing and sharing

(defun people--agenda-due ()
  "The deadline (or scheduled day) of the entry at point, short, for the agenda."
  (if-let* ((d (or (org-entry-get nil "DEADLINE") (org-entry-get nil "SCHEDULED"))))
      (format-time-string "%a %e %b" (org-time-string-to-time d))
    ""))

(defun people--due-of (line)
  (or (org-with-point-at (get-text-property 0 'org-hd-marker line)
        (when-let* ((d (or (org-entry-get nil "DEADLINE") (org-entry-get nil "SCHEDULED"))))
          (substring (org-trim d) 1 11)))
      "9"))

(defun people--cmp-due (a b)
  "Agenda lines A and B by their day due, undated last."
  (let ((x (people--due-of a)) (y (people--due-of b)))
    (cond ((string< x y) -1) ((string< y x) 1))))

;;;###autoload
(defun people-owed ()
  "Everything open, yours and delegated, by deadline."
  (interactive)
  (let ((org-agenda-files (list org-tasks-file)))
    (org-agenda nil "O")))

(with-eval-after-load 'org-agenda
  (add-to-list 'org-agenda-custom-commands
               '("O" "Owed: mine and delegated"
                 ((tags-todo "TODO=\"WAITING\""
                             ((org-agenda-overriding-header "Delegated: waiting on them")
                              (org-agenda-prefix-format "  %-11(people--agenda-due) %-16(or (people--who \"DELEGATED_TO\") \"\") ")
                              (org-agenda-cmp-user-defined #'people--cmp-due)
                              (org-agenda-sorting-strategy '(user-defined-up))))
                  (tags-todo "-TODO=\"WAITING\""
                             ((org-agenda-overriding-header "Mine")
                              (org-agenda-prefix-format "  %-11(people--agenda-due) ")
                              (org-agenda-cmp-user-defined #'people--cmp-due)
                              (org-agenda-sorting-strategy '(user-defined-up))))
                  (tags-todo "-TODO=\"WAITING\"+FOR={.}"
                             ((org-agenda-overriding-header "Mine, for someone")
                              (org-agenda-prefix-format "  %-11(people--agenda-due) %-16(or (people--who \"FOR\") \"\") ")))))
               t))

(defun people-share-text (person)
  "What is open with PERSON, as plain text to send them."
  (pcase-let* ((name (car person))
               (`(,mine . ,theirs) (people-open-with name))
               (line (lambda (task) (format "- %s%s\n" (plist-get task :heading)
                                            (if-let* ((d (plist-get task :due)))
                                                (format-time-string " (by %a %e %b)" (org-time-string-to-time d))
                                              "")))))
    (concat (format "With %s, %s\n" name (string-trim (format-time-string "%e %b %Y")))
            (if mine (concat "\nI'm doing:\n" (mapconcat line mine "")) "")
            (if theirs (concat "\nWith you:\n" (mapconcat line theirs "")) "")
            (if (or mine theirs) "" "\nNothing open.\n"))))

(defun people--send (text)
  "TEXT to the phone's share sheet (Telegram, mail...); on the Mac, the
clipboard.  Returns how it went, a line."
  (kill-new text)
  (if (and (eq system-type 'android)
           (eq 0 (ignore-errors
                   (call-process "am" nil nil nil "start" "-a" "android.intent.action.SEND"
                                 "-t" "text/plain" "--es" "android.intent.extra.TEXT" text))))
      "Pick where to send it"
    "On the clipboard"))

;;;###autoload
(defun people-share (person)
  "What is open with PERSON, as plain text: sent (the phone's share
sheet) or on the clipboard, and shown."
  (interactive (list (or (people-read "Share with: ") (user-error "No one picked"))))
  (let* ((text (people-share-text person))
         (how (people--send text)))
    (unless (eq system-type 'android)
      (with-current-buffer (get-buffer-create (format "*With %s*" (car person)))
        (let ((inhibit-read-only t)) (erase-buffer) (insert text))
        (goto-char (point-min))
        (special-mode)
        (pop-to-buffer (current-buffer))))
    (message "%s: what's open with %s" how (car person))))

;;;; The People screen and a person's page

(defface people-heading '((t :inherit bold :height 1.15))
  "Section headings on the People screen."
  :group (quote org))

(defface people-name '((t :inherit link :underline nil :weight bold))
  "A person's name, a button."
  :group (quote org))

(defface people-action '((t :inherit link))
  "A thing to do, a button."
  :group (quote org))

(defvar-local people--draw nil "How to draw this buffer again: a function of no arguments.")

(define-derived-mode people-mode special-mode "People"
  "The People screen, a person's page, a search's results.  Everything is
a button: tap it, or RET on it."
  (setq truncate-lines nil)
  (visual-line-mode 1))

(defun people--redraw ()
  (when people--draw
    (let ((inhibit-read-only t) (line (line-number-at-pos)))
      (erase-buffer)
      (funcall people--draw)
      (goto-char (point-min))
      (forward-line (1- line)))))

(defun people-redraw ()
  "Draw this People buffer again."
  (interactive)
  (people--redraw))

(defun people--button (label face action)
  (insert-text-button label 'face face 'follow-link t
                      'action (lambda (_) (if (commandp action) (call-interactively action) (funcall action)))))

(defun people--show (name draw)
  "A `people-mode' buffer NAME drawn by DRAW, shown."
  (with-current-buffer (get-buffer-create name)
    (people-mode)
    (setq people--draw draw)
    (people--redraw)
    (goto-char (point-min))
    (pop-to-buffer-same-window (current-buffer))))

(defun people--person-line (p note)
  (insert "  ")
  (people--button (car p) 'people-name (lambda () (people-page p)))
  (when note (insert (propertize (concat "  " note) 'face 'shadow)))
  (insert "\n"))

(defun people--draw-list ()
  (let* ((today (people--today))
         (overdue (people-overdue today))
         (recent (seq-take (seq-filter #'people-last-met (people--by-recent)) 8))
         (all (people-all)))
    (insert (propertize "People" 'face '(:inherit people-heading :height 1.4)) "\n\n  ")
    (people--button "+ Met someone" 'people-action #'people-met)
    (insert "    ")
    (people--button "Find by what was said" 'people-action #'people-search)
    (insert "\n  ")
    (people--button "Everything open" 'people-action #'people-owed)
    (insert "\n")
    (when overdue
      (insert "\n" (propertize "Reconnect" 'face 'people-heading) "\n")
      (dolist (o overdue)
        (let ((last (people-last-met (car o))))
          (people--person-line (car o) (if last (format "last met %s" (people--ago (car last) today))
                                         "not met yet")))))
    (when recent
      (insert "\n" (propertize "Lately" 'face 'people-heading) "\n")
      (dolist (p recent)
        (let ((last (people-last-met p)))
          (people--person-line p (format "%s%s" (people--ago (car last) today)
                                         (if (string-empty-p (cdr last)) ""
                                           (concat ": " (people--plain (cdr last)))))))))
    (insert "\n" (propertize (format "Everyone (%d)" (length all)) 'face 'people-heading) "\n")
    (dolist (p all)
      (people--person-line p nil))))

;;;###autoload
(defun people-list ()
  "The People screen: reconnect, lately met, everyone; met someone, search."
  (interactive)
  (people--show "*People*" #'people--draw-list))

(defun people--plain (text)
  "TEXT with org links shown as their descriptions."
  (replace-regexp-in-string "\\[\\[[^]]+\\]\\[\\([^]]+\\)\\]\\]" "\\1"
                            (replace-regexp-in-string "\\[\\[\\([^]]+\\)\\]\\]" "\\1" text)))

(defun people--short-date (date)
  (string-trim (format-time-string "%e %b %Y" (date-to-time (concat date " 12:00")))))

(defun people--task-line (task)
  (insert "  ")
  (people--button (concat "☐ " (plist-get task :heading)) 'default
                   (lambda () (people-settle task) (people--redraw)))
  (when-let* ((d (plist-get task :due)))
    (insert (propertize (concat "  by " (people--short-date d)) 'face
                        (if (string< d (people--today)) 'error 'shadow))))
  (insert "\n"))

(defun people--set-every (person)
  "Ask how often PERSON is to be met, and keep it in their note."
  (let* ((choices '(("every week" . "1w") ("every 2 weeks" . "2w") ("every 3 weeks" . "3w")
                    ("every month" . "1m") ("every 2 months" . "2m") ("every 3 months" . "3m")
                    ("every 6 months" . "6m") ("every year" . "1y") ("no need" . nil)))
         (pick (cdr (assoc (completing-read (format "Meet %s how often? " (car person))
                                            (mapcar #'car choices) nil t)
                           choices))))
    (with-current-buffer (find-file-noselect (nth 1 person))
      (org-with-wide-buffer
       (goto-char (point-min))
       (if pick (org-entry-put (point) "REACH_EVERY" pick) (org-entry-delete (point) "REACH_EVERY")))
      (save-buffer))))

(defun people--draw-page (person)
  (let* ((today (people--today))
         (facts (people-facts person))
         (meetings (reverse (plist-get facts :meetings)))
         (every (plist-get facts :every))
         (open (people-open-with (car person))))
    (insert (propertize (car person) 'face '(:inherit people-heading :height 1.4)) "\n")
    (insert (propertize
             (concat (if meetings (format "Last met %s" (people--ago (car (car meetings)) today)) "Not met yet")
                     (if meetings (format " · %d time%s" (length meetings) (if (cdr meetings) "s" "")) ""))
             'face 'shadow)
            "\n  ")
    (people--button (if every (format "Meet %s ▾" (people--every-words every)) "How often to meet? ▾") 'people-action
                    (lambda () (people--set-every person) (people--redraw)))
    (insert "\n\n  ")
    (people--button "+ Met now" 'people-action (lambda () (people-met person) (people--redraw)))
    (insert "    ")
    (people--button "+ Task" 'people-action
                    (lambda ()
                      (let ((text (string-trim (read-string (format "With %s, what? " (car person))))))
                        (unless (string-empty-p text)
                          (people--ask-one-task text person)
                          (people--redraw)))))
    (insert "\n  ")
    (people--button "Send what's open" 'people-action (lambda () (people-share person)))
    (insert "    ")
    (people--button "Note" 'people-action (lambda () (find-file (nth 1 person))))
    (insert "\n")
    (when (car open)
      (insert "\n" (propertize "I'm doing" 'face 'people-heading) "\n")
      (mapc #'people--task-line (car open)))
    (when (cdr open)
      (insert "\n" (propertize "They're doing" 'face 'people-heading) "\n")
      (mapc #'people--task-line (cdr open)))
    (when meetings
      (insert "\n" (propertize "Met" 'face 'people-heading) "\n")
      (dolist (m meetings)
        (insert "  " (propertize (people--short-date (car m)) 'face 'shadow)
                (if (string-empty-p (cdr m)) "" (concat "  " (people--plain (cdr m)))) "\n")))
    (let ((notes (people--note-headings person)))
      (when notes
        (insert "\n" (propertize "In the note" 'face 'people-heading) "\n")
        (dolist (h notes)
          (insert "  ")
          (people--button h 'default (lambda () (people--goto-heading person h)))
          (insert "\n"))))))

(defun people--note-headings (person)
  "PERSON's note's top headings, but Meetings."
  (with-temp-buffer
    (insert-file-contents (nth 1 person))
    (let (out)
      (goto-char (point-min))
      (while (re-search-forward "^\\* \\(.+?\\)[ \t]*$" nil t)
        (unless (string-match-p "\\`Meetings\\b" (match-string 1))
          (push (match-string 1) out)))
      (nreverse out))))

(defun people--goto-heading (person heading)
  (find-file (nth 1 person))
  (widen)
  (goto-char (point-min))
  (when (re-search-forward (format "^\\* %s" (regexp-quote heading)) nil t)
    (org-back-to-heading t)
    (org-fold-show-subtree)))

;;;###autoload
(defun people-page (person)
  "PERSON's page: last met, what's open both ways, meetings, the note."
  (interactive (list (or (people-read "Person: ") (user-error "No one picked"))))
  (people--show (format "*Person: %s*" (car person))
                (lambda () (people--draw-page person))))

;;;; Find by what was said

(defun people--search-hits (query)
  "Lines of people's notes and tasks with every word of QUERY in them:
((PERSON DATE TEXT) ...), the newest first; DATE may be nil."
  (let ((words (split-string (downcase query) nil t))
        (case-fold-search t) hits)
    (dolist (p (people-all))
      (let ((name-hit (cl-every (lambda (w) (string-search w (downcase (car p)))) words)))
        (when name-hit (push (list p nil "(name)") hits))
        (with-temp-buffer
          (insert-file-contents (nth 1 p))
          (goto-char (point-min))
          (let ((heading nil))
            (while (not (eobp))
              (let ((line (buffer-substring-no-properties (line-beginning-position) (line-end-position))))
                (cond ((string-match "^\\*+ \\(.*\\)" line) (setq heading (match-string 1 line)))
                      ((string-match-p "^\\(:\\|#\\+\\)" line))
                      ((and (not name-hit) (not (string-blank-p line))
                            (cl-every (lambda (w) (string-search w (downcase line))) words))
                       (push (list p
                                   (and (string-match people--meeting-re line) (match-string 1 line))
                                   (people--plain
                                    (string-trim
                                     (if (string-match people--meeting-re line) (match-string 2 line)
                                       (concat (if (and heading (not (string-prefix-p "Meetings" heading)))
                                                   (concat heading ": ") "")
                                               (replace-regexp-in-string "^[ \t]*[-+] " "" line))))))
                             hits))))
              (forward-line 1))))))
    (dolist (task (people-open))
      (when-let* ((who (or (plist-get task :for) (plist-get task :delegated)))
                  (p (assoc-string who (people-all) t)))
        (when (cl-every (lambda (w) (string-search w (downcase (plist-get task :heading)))) words)
          (push (list p (plist-get task :due) (concat "☐ " (plist-get task :heading))) hits))))
    (sort hits (lambda (a b) (string< (or (nth 1 b) "") (or (nth 1 a) ""))))))

;;;###autoload
(defun people-search (query)
  "Who did you talk to about QUERY: their meetings, notes and tasks."
  (interactive (list (read-string "Who did I talk to about: ")))
  (when (string-blank-p query) (user-error "Nothing to look for"))
  (people--show
   "*People: found*"
   (lambda ()
     (let ((hits (people--search-hits query)) groups)
       ;; By person, whoever has the newest hit first.
       (dolist (h hits)
         (if-let* ((g (assoc (car h) groups))) (push h (cdr g)) (push (list (car h) h) groups)))
       (insert (propertize (format "About \"%s\"" query) 'face '(:inherit people-heading :height 1.3)) "\n")
       (unless hits (insert "\n  No one.\n"))
       (dolist (g (nreverse groups))
         (insert "\n")
         (people--person-line (car g) nil)
         (dolist (h (reverse (cdr g)))
           (insert "    " (if (nth 1 h) (concat (propertize (people--short-date (nth 1 h)) 'face 'shadow) "  ") "")
                   (nth 2 h) "\n")))))))

(provide 'people)
;;; people.el ends here
