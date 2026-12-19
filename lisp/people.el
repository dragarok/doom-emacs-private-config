;;; people.el --- People met, what is owed, by when -*- lexical-binding: t -*-

;;; Commentary:
;; The evening review asks three things here, each a loop that an empty
;; answer ends, so several come one by one:
;;
;;   Who did you meet?   Each person's note (org-roam, #+filetags: :person:)
;;                       gets a dated line under "* Meetings", linked to the
;;                       day; someone new gets a note.  The day's review
;;                       says "Met :: ..." with links to them.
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
;; SPC o v O   everything open, yours and delegated, by deadline
;; SPC o v S   what is open with one person, as plain text on the clipboard
;;             to send them (Telegram, mail)

;;; Code:

(require 'org)
(require 'org-id)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defvar org-tasks-file)
(defvar org-roam-directory)

;;;; People

(defun people--dir ()
  (or (bound-and-true-p org-roam-directory) (expand-file-name "notes" org-directory)))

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

(defun people-read (prompt &optional exclude)
  "A person picked or typed at PROMPT (their note made if new), or nil
for an empty answer.  EXCLUDE: titles not to offer."
  (let ((name (string-trim
               (completing-read prompt (seq-remove (lambda (n) (member n exclude))
                                                   (mapcar #'car (people-all)))))))
    (unless (string-empty-p name)
      (people-note name))))

;;;; Meetings

(defun people-add-meeting (person day-link about)
  "Under PERSON's \"* Meetings\": DAY-LINK and ABOUT, a line."
  (with-current-buffer (find-file-noselect (nth 1 person))
    (org-with-wide-buffer
     (goto-char (point-min))
     (if (re-search-forward "^\\* Meetings\\b" nil t)
         (org-end-of-subtree t t)
       (goto-char (point-max))
       (unless (bolp) (insert "\n"))
       (insert "\n* Meetings\n"))
     (unless (bolp) (insert "\n"))
     (insert "- " day-link (if (string-empty-p about) "" (concat " " about)) "\n"))
    (save-buffer)))

(defun people-ask-met (day-link)
  "Who was met today, one by one, each with a line of what about.
Returns the links to them."
  (let (met person)
    (while (setq person (people-read (if met "Met anyone else? (RET: no) " "Who did you meet today? (RET: no one) ")
                                     (mapcar #'car met)))
      (people-add-meeting person day-link
                          (string-trim (read-string (format "With %s, about: " (car person)))))
      (push person met))
    (mapcar #'people-link (nreverse met))))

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

(defun people-ask-tasks ()
  "New tasks and delegations, one by one; returns how many."
  (let ((n 0) text)
    (while (not (string-empty-p
                 (setq text (string-trim (read-string (if (> n 0) "Another task or delegation? (RET: no) "
                                                        "Anything to do or delegate? (RET: no) "))))))
      (let* ((person (people-read "With whom? (RET: no one) "))
             (doer (if person
                       (completing-read (format "Who does it? ") (list "me" (car person)) nil t nil nil "me")
                     "me"))
             (date (org-read-date nil nil nil "By when? " nil "+1d")))
        (people-add-task text person doer date)
        (cl-incf n)))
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
              (push (list :marker (point-marker) :heading (org-get-heading t t t t) :state state
                          :due (and due (substring (org-trim due) 1 11))
                          :deadline-p (and deadline t)
                          :for (people--who "FOR") :delegated (people--who "DELEGATED_TO"))
                    out)))))
       (sort (nreverse out)
             (lambda (a b) (string< (or (plist-get a :due) "9") (or (plist-get b :due) "9"))))))))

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

(defun people-check-due (date)
  "Each open task due on DATE or before, asked about in turn.
Returns a line saying what became of them, or nil if there were none."
  (let ((due (seq-filter (lambda (task) (and (plist-get task :due) (not (string< date (plist-get task :due)))))
                         (people-open)))
        (done 0) (moved 0) (kept 0) (dropped 0))
    (dolist (task due)
      (let* ((theirs (plist-get task :delegated))
             (late (string< (plist-get task :due) date))
             (answer (completing-read
                      (format "%s%s: " (people--label task) (if late (format " (due %s)" (plist-get task :due)) ""))
                      (list (if theirs "they did it" "done") "tomorrow" "another day" "keep" "drop")
                      nil t)))
        (pcase answer
          ((or "done" "they did it") (people--set-state task "DONE") (cl-incf done))
          ("tomorrow" (people--move task "+1d") (cl-incf moved))
          ("another day" (people--move task (org-read-date nil nil nil "To when? ")) (cl-incf moved))
          ("drop" (people--set-state task "CANCELED") (cl-incf dropped))
          (_ (cl-incf kept)))))
    (with-current-buffer (people--tasks-buffer) (save-buffer))
    (when due
      (string-join (delq nil (list (and (> done 0) (format "%d done" done))
                                   (and (> moved 0) (format "%d moved" moved))
                                   (and (> kept 0) (format "%d kept" kept))
                                   (and (> dropped 0) (format "%d dropped" dropped))))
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

;;;###autoload
(defun people-share (person)
  "What is open with PERSON, as plain text: shown, and on the clipboard."
  (interactive (list (or (people-read "Share with: ") (user-error "No one picked"))))
  (let* ((name (car person))
         (tasks (seq-filter (lambda (task) (or (equal (plist-get task :for) name)
                                               (equal (plist-get task :delegated) name)))
                            (people-open)))
         (line (lambda (task) (format "- %s%s\n" (plist-get task :heading)
                                      (if-let* ((d (plist-get task :due)))
                                          (format-time-string " (by %a %e %b)" (org-time-string-to-time d))
                                        ""))))
         (mine (seq-remove (lambda (task) (plist-get task :delegated)) tasks))
         (theirs (seq-filter (lambda (task) (plist-get task :delegated)) tasks))
         (text (concat (format "With %s, %s\n" name (format-time-string "%e %b %Y"))
                       (if mine (concat "\nI'm doing:\n" (mapconcat line mine "")) "")
                       (if theirs (concat "\nWith you:\n" (mapconcat line theirs "")) "")
                       (if tasks "" "\nNothing open.\n"))))
    (kill-new text)
    (with-current-buffer (get-buffer-create (format "*With %s*" name))
      (let ((inhibit-read-only t)) (erase-buffer) (insert text))
      (goto-char (point-min))
      (special-mode)
      (pop-to-buffer (current-buffer)))
    (message "On the clipboard: what's open with %s" name)))

(provide 'people)
;;; people.el ends here
