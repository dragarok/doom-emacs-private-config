;;; island.el --- The clock island: start anything from any app, in a tap -*- lexical-binding: t -*-

;;; Commentary:
;; The island (Emacs Home's FloatService) is the way in from every app.
;; Tapped open, its card offers, each in one tap and without leaving the
;; app you are in:
;;
;;   Now        a few tasks to clock into: today's time blocks, the last
;;              ones you clocked, what is due, each active project's next
;;              step.  Tap one: clocked in (out of whatever ran before).
;;   With       your latest people.  Tap one: you're with them, on top of
;;              whatever task runs, until you tap them again or the clock
;;              stops.  Their note gets "14:05-15:00 on <tasks>".  With no
;;              task running, it clocks the meeting itself (meetings.org).
;;   Came up    the task pauses and the clock runs on "Came up 14:05" in
;;              the inbox; Back ends it and resumes the task.  The evening
;;              review asks what came up, for those you didn't name.
;;
;; Emacs writes what the card shows to island.tsv; the app writes each tap,
;; with the moment it happened, to island-queue.tsv and asks Emacs to drain
;; it.  A tap made while Emacs is busy or not running waits in the queue
;; and is done at the time it was made.

;;; Code:

(require 'org)
(require 'org-clock)
(require 'org-id)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'people)
(require 'meetings)

(defvar org-tasks-file)
(defvar org-projects-file)
(defvar org-inbox-file)
(defvar org-logs-directory)

(defvar island-dir (if (boundp 'emacs-home-dir) emacs-home-dir
                     "/data/data/com.termux/files/home/.emacs-home/")
  "Where the app and Emacs share island.tsv and island-queue.tsv.")

(defvar island-now-count 5 "How many tasks the card offers.")

(defvar island-state-file
  (expand-file-name "island-state.eld" (if (boundp 'doom-data-dir) doom-data-dir user-emacs-directory))
  "What survives a restart: who you're with, what to go back to, recent tasks.")

(defvar island-skip-states '("WAITING" "PROJ" "SOMEDAY" "TONOTDO")
  "States never offered as something to clock into now.")

;;;; State

(defvar island--state nil
  "Plist: :with (ID NAME START-TIME), :with-tasks (TITLE ...), :back ID,
:came ID (the Came up entry running), :recent (ID ...).")

(defun island--load ()
  (setq island--state
        (or (ignore-errors
              (with-temp-buffer
                (insert-file-contents island-state-file)
                (read (current-buffer))))
            nil)))

(defun island--save ()
  (ignore-errors
    (make-directory (file-name-directory island-state-file) t)
    (with-temp-file island-state-file
      (prin1 island--state (current-buffer)))))

(defun island--get (key) (plist-get island--state key))
(defun island--put (key value)
  (setq island--state (plist-put island--state key value))
  (island--save))

(defun island--log (fmt &rest args)
  (let ((line (apply #'format fmt args)))
    (ignore-errors
      (let ((inhibit-message t))
        (write-region (concat (format-time-string "%F %T  ") line "\n") nil
                      (expand-file-name (format "island_%s.txt" (system-name))
                                        (or (bound-and-true-p org-logs-directory) "~/org/logs/"))
                      'append 'silent)))
    line))

;;;; What the card offers

(defun island--files ()
  (seq-filter #'file-exists-p
              (delq nil (list (bound-and-true-p org-tasks-file)
                              (bound-and-true-p org-projects-file)
                              (bound-and-true-p org-inbox-file)))))

(defun island--clean (s)
  (string-trim (replace-regexp-in-string "[\t\n\r]+" " " (substring-no-properties (or s "")))))

(defun island--today () (format-time-string "%F"))

(defun island--open-p ()
  "Whether the entry at point is something to do now."
  (let ((state (org-get-todo-state)))
    (and state
         (not (member state org-done-keywords))
         (not (member state island-skip-states))
         (not (org-entry-get nil "AGENT_PROJECT")))))

(defun island--candidates ()
  "Markers worth offering, in order, with a hint each: ((MARKER . HINT) ...)."
  (let* ((today (island--today))
         (lately (format-time-string "%F" (time-subtract nil (days-to-time 3))))
         timed due stale steps)
    (dolist (file (island--files))
      (with-current-buffer (find-file-noselect file)
        (org-with-wide-buffer
         (org-map-entries
          (lambda ()
            (let ((state (org-get-todo-state)))
              (cond
               ;; An active project: its NEXT child, else its first open one.
               ((and (equal state "PROJ")
                     (member "active" (mapcar #'downcase (org-get-tags nil t))))
                (let ((project (org-get-heading t t t t))
                      (end (save-excursion (org-end-of-subtree t t)))
                      first next)
                  (save-excursion
                    (while (and (not next) (outline-next-heading) (< (point) end))
                      (when (island--open-p)
                        (unless (string-match-p "\\`REVIEW\\'" (org-get-heading t t t t))
                          (unless first (setq first (point-marker)))
                          (when (equal (org-get-todo-state) "NEXT") (setq next (point-marker)))))))
                  (when (or next first)
                    (push (cons (or next first) project) steps))))
               ((island--open-p)
                (let* ((sched (org-entry-get nil "SCHEDULED"))
                       (dead (org-entry-get nil "DEADLINE"))
                       (sday (and sched (substring sched 1 11)))
                       (dday (and dead (substring dead 1 11))))
                  (cond
                   ((and sday (equal sday today)
                         (string-match "\\([0-9][0-9]:[0-9][0-9]\\)" sched))
                    (push (list (point-marker) (match-string 1 sched)) timed))
                   ((or (and sday (not (string< today sday))) (and dday (not (string< today dday))))
                    ;; Due today or lately; long overdue waits behind the projects.
                    (let ((d (car (sort (delq nil (list sday dday)) #'string<))))
                      (if (string< d lately)
                          (push (cons (point-marker) "late") stale)
                        (push (cons (point-marker) (if (string< d today) "late" "today")) due))))))))))))))
    ;; Time blocks: the next ones first, those already past after.
    (setq timed (sort timed (lambda (a b) (string< (cadr a) (cadr b)))))
    (let ((ahead (seq-filter (lambda (x) (not (string< (cadr x) (format-time-string "%H:%M" (time-subtract nil 3600))))) timed))
          (past (seq-filter (lambda (x) (string< (cadr x) (format-time-string "%H:%M" (time-subtract nil 3600)))) timed)))
      (append (mapcar (lambda (x) (cons (car x) (cadr x))) ahead)
              (mapcar (lambda (id) (when-let* ((m (ignore-errors (org-id-find id 'marker))))
                                     (cons m "again")))
                      (seq-take (island--get :recent) 2))
              (nreverse due)
              (nreverse steps)
              (nreverse stale)
              (mapcar (lambda (x) (cons (car x) (cadr x))) past)
              (mapcar (lambda (id) (when-let* ((m (ignore-errors (org-id-find id 'marker))))
                                     (cons m "again")))
                      (nthcdr 2 (island--get :recent)))))))

(defun island-now ()
  "What the card offers: ((ID TITLE HINT) ...), at most `island-now-count'."
  (let ((current (and (org-clocking-p) (org-with-point-at org-clock-marker (org-id-get))))
        (clean (seq-remove #'buffer-modified-p (mapcar #'find-file-noselect (island--files))))
        seen out)
    (dolist (c (delq nil (island--candidates)))
      (when (< (length out) island-now-count)
        (org-with-point-at (car c)
          (when (island--open-p)
            (let ((title (island--clean (org-get-heading t t t t))))
              (unless (or (member title seen)
                          (and current (equal current (org-id-get))))
                (push title seen)
                (push (list (org-id-get-create) title (cdr c)) out)))))))
    ;; An ID made just now is saved, so a tap still finds it after a restart.
    (dolist (buf clean)
      (when (buffer-modified-p buf) (with-current-buffer buf (save-buffer))))
    (nreverse out)))

(defun island-write ()
  "Write island.tsv for the card."
  (when (file-directory-p island-dir)
    (let ((now (ignore-errors (island-now)))
          (people (ignore-errors (seq-take (people--by-recent) 3)))
          (with (island--get :with))
          (back (island--get :back)))
      (with-temp-file (expand-file-name "island.tsv" island-dir)
        (dolist (n now) (insert (format "now\t%s\t%s\t%s\n" (nth 0 n) (nth 1 n) (or (nth 2 n) ""))))
        (dolist (p people)
          (unless (equal (nth 2 p) (car with))
            (insert (format "person\t%s\t%s\n" (nth 2 p) (island--clean (car p))))))
        (when with (insert (format "with\t%s\t%s\n" (nth 0 with) (nth 1 with))))
        (when-let* ((back)
                    (m (ignore-errors (org-id-find back 'marker))))
          (insert (format "back\t%s\t%s\n" back
                          (org-with-point-at m (island--clean (org-get-heading t t t t))))))))))

(defvar island--timer nil)

(defun island-update ()
  "Write island.tsv soon, once things have settled."
  (when (timerp island--timer) (cancel-timer island--timer))
  (setq island--timer (run-with-idle-timer 1 nil (lambda () (with-local-quit (island-write))))))

;;;; Doing it

(defun island--recent (id)
  (island--put :recent (seq-take (cons id (delete id (copy-sequence (island--get :recent)))) 6)))

(defun island--clock-in (marker time)
  "Clock in at MARKER from TIME, out of whatever ran, at TIME."
  (when (org-clocking-p)
    (if (and (eq (marker-buffer marker) (marker-buffer org-clock-marker))
             (= (marker-position marker) (marker-position org-clock-marker)))
        (setq marker nil)
      (org-clock-out nil t time)))
  (when marker
    (org-with-point-at marker
      (org-clock-in nil time)
      (let ((id (org-id-get-create)))
        (unless (meetings-file-p (buffer-file-name (buffer-base-buffer)))
          (island--recent id))
        (when (and (island--get :with)
                   (not (meetings-file-p (buffer-file-name (buffer-base-buffer)))))
          (island--put :with-tasks
                       (append (island--get :with-tasks)
                               (list (format "[[id:%s][%s]]" id (island--clean (org-get-heading t t t t))))))))))
  (org-save-all-org-buffers))

(defun island-go (id time)
  "Clock into the task ID from TIME."
  (let ((marker (or (ignore-errors (org-id-find id 'marker))
                    (user-error "No task with ID %s" id))))
    (island--clock-in marker time)))

(defun island--hm (time) (format-time-string "%H:%M" time))

(defun island-alone (time)
  "No longer with whoever you were with: their note gets the meeting."
  (when-let* ((with (island--get :with)))
    (pcase-let* ((`(,id ,name ,start) with)
                 (person (or (seq-find (lambda (p) (equal (nth 2 p) id)) (people-all))
                             (people-note name)))
                 (tasks (delete-dups (copy-sequence (island--get :with-tasks))))
                 (about (concat (island--hm start) "–" (island--hm time)
                                (if tasks (concat " on " (string-join tasks ", ")) ""))))
      (people-add-meeting person (format-time-string "%F" start) about)
      (island--put :with nil)
      (island--put :with-tasks nil)
      ;; A meeting with no task was clocked on them: that clock ends too.
      (when (and (org-clocking-p)
                 (meetings-file-p (buffer-file-name (marker-buffer org-clock-marker))))
        (org-clock-out nil t time)
        (org-save-all-org-buffers))
      (island--log "with %s %s" name about))))

(defun island-with (id time)
  "With the person ID from TIME: tapping them again ends it."
  (let ((was (car (island--get :with))))
    (when was (island-alone time))
    (unless (equal was id)
      (let ((person (or (seq-find (lambda (p) (equal (nth 2 p) id)) (people-all))
                        (user-error "No person with ID %s" id))))
        (island--put :with (list id (car person) time))
        (island--put :with-tasks
                     (when (and (org-clocking-p)
                                (not (meetings-file-p (buffer-file-name (marker-buffer org-clock-marker)))))
                       (org-with-point-at org-clock-marker
                         (list (format "[[id:%s][%s]]" (org-id-get-create)
                                       (island--clean (org-get-heading t t t t)))))))
        (unless (org-clocking-p)
          (island--clock-in (meetings-person (car person)) time))))))

(defun island-came-up (time)
  "Something came up at TIME: the task pauses, the clock runs on it."
  (let ((back (and (org-clocking-p)
                   (not (island--get :came))
                   (org-with-point-at org-clock-marker (org-id-get-create))))
        marker)
    (with-current-buffer (find-file-noselect org-inbox-file)
      (org-with-wide-buffer
       (goto-char (point-max))
       (unless (bolp) (insert "\n"))
       (insert (format "* TODO Came up %s\n" (island--hm time)))
       (forward-line -1)
       (org-entry-put nil "CREATED" (format-time-string "[%F %a %H:%M]" time))
       (org-entry-put nil "CAME_UP" "unnamed")
       (setq marker (point-marker))))
    (when back (island--put :back back))
    (island--put :came (org-with-point-at marker (org-id-get-create)))
    (island--clock-in marker time)))

(defun island-back (time)
  "What came up is over at TIME: done, and back to the task it paused."
  (let ((came (island--get :came)) (back (island--get :back)))
    (when-let* ((m (and came (ignore-errors (org-id-find came 'marker)))))
      (when (and (org-clocking-p) (equal (org-with-point-at org-clock-marker (org-id-get)) came))
        (org-clock-out nil t time))
      (org-with-point-at m
        (let ((org-inhibit-logging t)) (org-todo "DONE"))))
    (island--put :came nil)
    (island--put :back nil)
    (if-let* ((m (and back (ignore-errors (org-id-find back 'marker)))))
        (island--clock-in m time)
      (org-save-all-org-buffers))))

(defun island--after-clock-out ()
  "The clock stopped for good (not a switch): you're no longer with anyone."
  (run-at-time 2 nil
               (lambda ()
                 (unless (org-clocking-p)
                   (when (island--get :with) (island-alone (or org-clock-out-time (current-time))))
                   (when (island--get :came) (island--put :came nil) (island--put :back nil)))
                 (island-update))))

;;;; The queue

(defun island--queue () (expand-file-name "island-queue.tsv" island-dir))

;;;###autoload
(defun island-drain ()
  "Do each tap waiting in the queue, in order, at the time it was made."
  (let ((queue (island--queue)) (work (concat (island--queue) ".work")))
    (when (or (file-exists-p queue) (file-exists-p work))
      ;; The app appends to the queue's name; once moved, new taps start a new one.
      (unless (file-exists-p work) (rename-file queue work))
      (let ((lines (with-temp-buffer (insert-file-contents work) (split-string (buffer-string) "\n" t))))
        (delete-file work)
        (dolist (line lines)
          (pcase-let* ((`(,ms ,action ,arg) (split-string line "\t"))
                       (time (seconds-to-time (/ (string-to-number (or ms "0")) 1000.0))))
            (condition-case err
                (pcase action
                  ("go" (island-go arg time))
                  ("with" (island-with arg time))
                  ("alone" (island-alone time))
                  ("cameup" (island-came-up time))
                  ("back" (island-back time))
                  (_ (island--log "unknown tap %S" line)))
              (error (island--log "FAILED %s: %S" line err)))))))
    (island-write))
  nil)

;;;###autoload
(defun island-drain-soon ()
  "For the app: drain once the client has gone (taps never prompt)."
  (run-at-time 0 nil (lambda () (with-local-quit (island-drain))))
  nil)

;;;; Came up, named in the evening

(defun island-unnamed-came-ups (date)
  "Markers of DATE's Came up entries not named yet."
  (with-current-buffer (find-file-noselect org-inbox-file)
    (org-with-wide-buffer
     (let (out)
       (org-map-entries
        (lambda ()
          (when (and (equal (org-entry-get nil "CAME_UP") "unnamed")
                     (string-prefix-p (concat "[" date) (or (org-entry-get nil "CREATED") "")))
            (push (point-marker) out))))
       (nreverse out)))))

(defun island-name-came-ups (date)
  "Ask what each of DATE's unnamed Came up entries was; RET leaves it."
  (dolist (m (island-unnamed-came-ups date))
    (org-with-point-at m
      (let* ((mins (org-clock-sum-current-item))
             (what (string-trim (read-string (format "%s (%d min): what was it? (RET: skip) "
                                                     (org-get-heading t t t t) mins)))))
        (unless (string-empty-p what)
          (org-edit-headline (format "%s (came up %s)" what
                                     (replace-regexp-in-string "\\`Came up " "" (org-get-heading t t t t))))
          (org-entry-put nil "CAME_UP" "named")))))
  (with-current-buffer (find-file-noselect org-inbox-file) (save-buffer)))

;;;; Wiring

(island--load)
(add-hook 'org-clock-in-hook #'island-update)
(add-hook 'org-clock-out-hook #'island--after-clock-out)
(add-hook 'org-after-todo-state-change-hook #'island-update)
(add-hook 'after-save-hook
          (lambda () (when (and buffer-file-name (member (file-truename buffer-file-name)
                                                         (mapcar #'file-truename (island--files))))
                       (island-update))))
;; Taps made while Emacs was not running.
(run-with-idle-timer 5 nil (lambda () (with-local-quit (island-drain))))

(provide 'island)
;;; island.el ends here
