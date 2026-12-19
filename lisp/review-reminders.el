;;; review-reminders.el --- Daily and weekly review reminder system -*- lexical-binding: t; -*-

;;; Commentary:
;; Automatic reminder system for daily and weekly reviews.
;; Prompts at 8 PM for daily reviews and Mondays for weekly reviews.
;; Supports snoozing and timeout handling.
;;
;; On the phone Emacs is rarely on screen, so a minibuffer prompt goes
;; unseen: from 8 PM until the day turns, a notification comes back every
;; `daily-review-nag-minutes' until the review is written, and the next
;; time Emacs comes to the front the review starts by itself.
;;
;; The weekly review is asked for only after a week of written daily
;; reviews (`weekly-review-needs-days'): it is built from them.

;;; Code:

(require 'org)
(require 'cl-lib)

(defvar daily-review-reminder-timer nil "Timer for daily review reminders")
(defvar weekly-review-reminder-timer nil "Timer for weekly review reminders")

(defun daily-review-exists-p ()
  "Non-nil if today's review has something of yours in it.
The day log drafts and closes every review by itself; this asks whether
you added to it."
  (day-log-written-p))

(defun weekly-review-exists-p ()
  "Check if this week's weekly review exists."
  (let* ((week-string (format-time-string "%Y-W%V")))
    (condition-case nil
        (with-current-buffer (find-file-noselect org-weeklyreview-file)
          (goto-char (point-min))
          (search-forward week-string nil t))
      (error nil))))

(defvar weekly-review-needs-days 5
  "Daily reviews written in the past 7 days before the weekly is asked for.")

(defun weekly-review-days-written ()
  "How many of the past 7 days' reviews were written."
  (require 'day-log)
  (let ((today (day-log--today)))
    (cl-count-if (lambda (n) (ignore-errors (day-log-written-p (day-log--shift today (- n)))))
                 (number-sequence 0 6))))

(defun schedule-next-daily-prompt ()
  "Schedule the next daily review prompt for tomorrow at 8 PM."
  (let* ((now (decode-time))
         (hour (nth 2 now))
         (min (nth 1 now))
         (sec (nth 0 now))
         (current-secs (+ (* hour 3600) (* min 60) sec))
         (secs-to-midnight (- 86400 current-secs))
         (target-secs-from-midnight (* 20 3600)))
    (setq daily-review-reminder-timer
          (run-at-time (+ secs-to-midnight target-secs-from-midnight) nil 'prompt-daily-review))))

(defun schedule-next-weekly-prompt ()
  "Schedule the next weekly review prompt for next Monday at 8 PM."
  (let* ((now (decode-time))
         (dow (nth 6 now))
         (hour (nth 2 now))
         (min (nth 1 now))
         (sec (nth 0 now))
         (days-to-next-monday (mod (+ (- 1 dow) 7) 7))
         (current-secs (+ (* hour 3600) (* min 60) sec))
         (target-secs (* 20 3600))
         (delta (- target-secs current-secs)))
    (setq weekly-review-reminder-timer
          (run-at-time (+ (* days-to-next-monday 86400.0) delta) nil 'prompt-weekly-review))))

(defun prompt-daily-review ()
  "Prompt for daily review with timeout and auto-reschedule."
  (interactive)
  (if (daily-review-exists-p)
      (schedule-next-daily-prompt)
    (let* ((choices '("Today" "Yesterday" "Skip"))
           (timeout-timer (run-with-timer 30 nil (lambda () (throw 'exit :timeout))))
           (choice))
      (unwind-protect
          (condition-case err
              (setq choice (catch 'exit (consult--read choices
                                                       :prompt "Today's log is drafted. Add a line for: "
                                                       :require-match t)))
            (quit
             (message "Daily review reminder aborted. Snoozed for 1 hour.")
             (setq daily-review-reminder-timer (run-at-time "1 hour" nil 'prompt-daily-review))))
        (when (timerp timeout-timer)
          (cancel-timer timeout-timer)))
      (cond
       ((eq choice :timeout)
        (message "Daily review reminder timed out. Snoozed for 1 hour.")
        (setq daily-review-reminder-timer (run-at-time "1 hour" nil 'prompt-daily-review)))
       (choice
        (cond
         ((string= choice "Today")
          (day-log-review))
         ((string= choice "Yesterday")
          (let ((current-prefix-arg '(4))) (call-interactively #'day-log-review)))
         ((string= choice "Skip")
          (message "Daily review skipped for today")))
        (schedule-next-daily-prompt))))))

(defun prompt-weekly-review ()
  "Prompt for weekly review with timeout and auto-reschedule."
  (interactive)
  (if (< (weekly-review-days-written) weekly-review-needs-days)
      (progn
        (message "Weekly review waits for a week of daily reviews (%d of %d written)"
                 (weekly-review-days-written) weekly-review-needs-days)
        (schedule-next-weekly-prompt))
  (unless (weekly-review-exists-p)
    (let* ((choices '("This Week" "Last Week" "Skip"))
           (timeout-timer (run-with-timer 30 nil (lambda () (throw 'exit :timeout))))
           (choice))
      (unwind-protect
          (condition-case err
              (setq choice (catch 'exit (consult--read choices
                                                       :prompt "Weekly review missing. Create for: "
                                                       :require-match t)))
            (quit
             (message "Weekly review reminder aborted. Snoozed for 5 hours.")
             (setq weekly-review-reminder-timer (run-at-time "5 hours" nil 'prompt-weekly-review))))
        (when (timerp timeout-timer)
          (cancel-timer timeout-timer)))
      (cond
       ((eq choice :timeout)
        (message "Weekly review reminder timed out. Snoozed for 5 hours.")
        (setq weekly-review-reminder-timer (run-at-time "5 hours" nil 'prompt-weekly-review)))
       (choice
        (cond
         ((string= choice "This Week")
          (org-capture nil "rw"))
         ((string= choice "Last Week")
          (org-capture nil "rl"))
         ((string= choice "Skip")
          (message "Weekly review skipped for this week")))
        (schedule-next-weekly-prompt)))))))

;;;###autoload
(defun start-daily-review-reminders ()
  "Start daily review reminder system."
  (interactive)
  ;; Cancel existing timer if any
  (when daily-review-reminder-timer
    (cancel-timer daily-review-reminder-timer)
    (setq daily-review-reminder-timer nil))
  ;; The phone has the nag instead (below).
  (unless (eq system-type 'android)

  ;; Check if we should start reminding today
  (let* ((now (decode-time))
         (hour (nth 2 now)))
    (if (>= hour 20)
        ;; After 8 PM, schedule for tomorrow
        (schedule-next-daily-prompt)
      ;; Before 8 PM, schedule for today 8 PM
      (let* ((min (nth 1 now))
             (sec (nth 0 now))
             (current-secs (+ (* hour 3600) (* min 60) sec))
             (target-secs (* 20 3600))
             (secs-to-8pm (- target-secs current-secs)))
        (setq daily-review-reminder-timer (run-at-time secs-to-8pm nil 'prompt-daily-review)))))))

;;;###autoload
(defun start-weekly-review-reminders ()
  "Start weekly review reminder system."
  (interactive)
  ;; Cancel existing timer if any
  (when weekly-review-reminder-timer
    (cancel-timer weekly-review-reminder-timer)
    (setq weekly-review-reminder-timer nil))

  ;; Off: the weekly review comes inside Saturday's daily review now
  ;; (week-review.el), so it needs no reminder of its own.
  nil)

;;; The phone: a notification every so often until the review is written

(defvar daily-review-nag-minutes 20
  "Minutes between the evening's review notifications on the phone.")

(defvar daily-review-nag-from 20
  "Hour the evening's notifications start; they stop when the day turns.")

(defvar daily-review--nag-id nil "The notification shown, replaced by the next.")
(defvar daily-review--nag-pending nil "Non-nil: start the review when Emacs is next in front.")

(declare-function android-notifications-notify "androidselect.c")

(defun daily-review--evening-p ()
  "From `daily-review-nag-from' until the day turns (`day-log-day-starts')."
  (let ((hour (decoded-time-hour (decode-time))))
    (or (>= hour daily-review-nag-from)
        ;; The day log loads on first use; until then, its default.
        (< hour (or (bound-and-true-p day-log-day-starts) 4)))))

(defun daily-review-nag ()
  "In the evening, notify while today's review is unwritten."
  (when (daily-review--evening-p)
    (require 'day-log)
    (if (day-log-written-p)
        (setq daily-review--nag-pending nil)
      (setq daily-review--nag-pending t
            daily-review--nag-id
            (android-notifications-notify
             :title "Close the day"
             :body "Three lines: the day, energy, first thing tomorrow."
             :replaces-id daily-review--nag-id
             :urgency 'normal
             :actions '("review" "Write it")
             :on-action (lambda (_id _key) (run-at-time 0 nil #'daily-review--start)))))))

(defun daily-review--start ()
  "Start the review if a notification asked for it."
  (when (and daily-review--nag-pending (not (active-minibuffer-window)))
    (setq daily-review--nag-pending nil)
    (day-log-review)))

(defun daily-review--on-focus ()
  (when (and daily-review--nag-pending (frame-focus-state))
    (run-at-time 1 nil #'daily-review--start)))

;; Not on the BOOX: its copy of the notes is only as fresh as its last
;; sync, so it reminds only after one (`emacs-home-synced').
(when (and (eq system-type 'android) (not (bound-and-true-p IS-ONYX)))
  (run-at-time 60 (* 60 daily-review-nag-minutes)
               (lambda () (with-demoted-errors "daily-review-nag: %S" (daily-review-nag))))
  (add-function :after after-focus-change-function #'daily-review--on-focus))

;; Auto-start the reminder systems (on the BOOX, see above).
(unless (bound-and-true-p IS-ONYX)
  (add-hook 'emacs-startup-hook 'start-daily-review-reminders)
  (add-hook 'emacs-startup-hook 'start-weekly-review-reminders))

;; Also check periodically in case timers get lost
(unless (bound-and-true-p IS-ONYX)
  (run-with-idle-timer 3600 t  ; Check every hour when idle
                       (lambda ()
                         (unless daily-review-reminder-timer
                           (start-daily-review-reminders))
                         (unless weekly-review-reminder-timer
                           (start-weekly-review-reminders)))))

(provide 'review-reminders)
;;; review-reminders.el ends here
