;;; week-review.el --- The weekly review, made from the week's dailies -*- lexical-binding: t -*-

;;; Commentary:
;; The week's review is part of the evening review on the day the week ends
;; (`week-review-day', Saturday), or the first evening after if that one was
;; missed: no reminder of its own, no week of dailies needed first.
;;
;; It goes in that day's daily note as "* Weekly Review": the week as it was
;; written (each day's line, energy, whether the first thing happened), who
;; was met, what is open and late, then three lines of yours.  SPC o v w
;; makes it now, whatever the day.

;;; Code:

(require 'day-log)
(require 'people)
(require 'cl-lib)
(require 'subr-x)

(defvar week-review-day 6 "The day the week ends and its review comes: 0 Sunday .. 6 Saturday.")

(defvar week-review-prompts
  '("The week in one line" "What to change" "The one thing next week")
  "Your lines in the weekly review.")

(defun week-review--weekday (date)
  (decoded-time-weekday (decode-time (org-time-string-to-time date))))

(defun week-review--has (date)
  "Non-nil if DATE's daily note has a weekly review."
  (when-let* ((buf (day-log-daily-buffer date)))
    (with-current-buffer buf
      (org-with-wide-buffer
       (goto-char (point-min))
       (re-search-forward "^\\* Weekly Review\\b" nil t)))))

(defun week-review-due-p (date)
  "Non-nil when no weekly review was made since the week last ended, on
or before DATE."
  (let* ((back (mod (- (week-review--weekday date) week-review-day) 7)))
    (cl-loop for n from 0 to back
             never (week-review--has (day-log--shift date (- n))))))

(defun week-review--line (date prompt)
  (or (day-log--at date (day-log--line prompt)) ""))

(defun week-review--names (links)
  "The names in LINKS, a \"Met\" line."
  (let (names (start 0))
    (while (string-match "\\[\\[[^]]+\\]\\[\\([^]]+\\)\\]\\]" links start)
      (push (match-string 1 links) names)
      (setq start (match-end 0)))
    names))

(defun week-review--facts (date)
  "The week up to DATE, as org text."
  (let ((written 0) (energy nil) (met (make-hash-table :test #'equal)) days)
    (dotimes (i 7)
      (let* ((d (day-log--shift date (- i 6)))
             (one (week-review--line d "One line about today"))
             (e (string-to-number (week-review--line d "Energy, 1-10")))
             (first (week-review--line d "First thing, done?")))
        (unless (string-empty-p one) (cl-incf written))
        (when (> e 0) (push e energy))
        (dolist (name (week-review--names (week-review--line d "Met")))
          (puthash name (1+ (gethash name met 0)) met))
        (push (format "- %s%s  %s%s\n"
                      (format-time-string "%a %e" (org-time-string-to-time d))
                      (if (> e 0) (format "  %d" e) "   ")
                      (if (string-empty-p one) "(not written)" one)
                      (if (string-empty-p first) "" (format "  · first thing: %s" first)))
              days)))
    (let* ((open (people-open))
           (late (lambda (tasks) (cl-count-if (lambda (task) (and (plist-get task :due)
                                                                  (string< (plist-get task :due) date)))
                                              tasks)))
           (mine (seq-remove (lambda (task) (plist-get task :delegated)) open))
           (theirs (seq-filter (lambda (task) (plist-get task :delegated)) open))
           (people (let (l) (maphash (lambda (k v) (push (format "%s%s" k (if (> v 1) (format " ×%d" v) "")) l)) met)
                           (sort l #'string<))))
      (concat
       (format "Written %d of 7%s\n" written
               (if energy (format " · energy %.1f" (/ (apply #'+ energy) (float (length energy)))) ""))
       (apply #'concat (nreverse days))
       (if people (format "Met: %s\n" (string-join people " · ")) "")
       (format "Open: %d mine (%d late) · %d delegated (%d late)\n"
               (length mine) (funcall late mine) (length theirs) (funcall late theirs))))))

;;;###autoload
(defun week-review (&optional date)
  "The weekly review in DATE's (today's) daily note: the week, then your lines."
  (interactive)
  (let* ((date (or date (day-log--today)))
         (buf (day-log-daily-buffer date t))
         pos)
    (with-current-buffer buf
      (org-with-wide-buffer
       (goto-char (point-min))
       (if (re-search-forward "^\\* Weekly Review\\b" nil t)
           (setq pos (line-beginning-position))
         (goto-char (point-max))
         (unless (bolp) (insert "\n"))
         (setq pos (point))
         (insert "* Weekly Review :weekly:\n" (week-review--facts date)
                 (mapconcat (lambda (p) (format "- %s :: \n" p)) week-review-prompts "")))))
    (pop-to-buffer-same-window buf)
    (widen)
    (goto-char pos)
    (org-fold-show-subtree)
    (recenter 0)
    (dolist (prompt week-review-prompts)
      (goto-char pos)
      (let ((answer (string-trim (read-string (format "Week: %s: " prompt) (day-log--line prompt)))))
        (goto-char pos)
        (day-log--set-line prompt answer)))
    (save-buffer)
    (goto-char pos)))

(provide 'week-review)
;;; week-review.el ends here
