;;; boox.el --- The BOOX Tab Ultra C, run from Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; Emacs is the BOOX's home screen (emacs-home/ app, as on the phone).  What
;; the tablet's own apps do in the background is started from here:
;;
;; - `boox-sync-now': Boox Bridge's sync session -- Wi-Fi on, places sent,
;;   Syncthing until every device has everything, Wi-Fi off -- as its
;;   "Sync now" button does.  The homepage's Sync button.
;;
;; Emacs runs su itself here: Magisk allows its user (shared with Termux and
;; Emacs Home) without asking or logging.

;;; Code:

(defconst boox--bridge-service
  "local.boox.bridge/org.koreader.backgroundonyxsynckoreader.service.SyncService")

(defvar android-use-exec-loader)        ; special, so `let' reaches the C side

(defun boox--root (command)
  "Run shell COMMAND as root, without waiting.
Magisk's own su: Termux's su on the PATH, or Emacs's exec loader, get
\"Access denied\" or a broken pipe."
  (let ((android-use-exec-loader nil))
    ;; The system's PATH: Emacs's puts Termux's own `am' (no services) first.
    (call-process "/system/bin/su" nil 0 nil "-c"
                  (concat "export PATH=/system/bin:/system/xbin:/product/bin; " command))))

;;;###autoload
(defun boox-sync-now ()
  "Sync the BOOX now: Wi-Fi on, places sent, Syncthing until in sync, Wi-Fi off."
  (interactive)
  (boox--root (format "am start-foreground-service -a sync -n %s" boox--bridge-service))
  (message "Syncing: Wi-Fi on, Syncthing until every device has everything, then off"))

(provide 'boox)
;;; boox.el ends here
