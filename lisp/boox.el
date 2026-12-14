;;; boox.el --- The BOOX Tab Ultra C, run from Emacs -*- lexical-binding: t; -*-

;;; Commentary:
;; Emacs is the BOOX's home screen (emacs-home/ app, as on the phone).  What
;; the tablet's own apps do in the background is started from here:
;;
;; - `boox-sync-now': Boox Bridge's sync session -- Wi-Fi on, places sent,
;;   Syncthing until every device has everything, Wi-Fi off -- as its
;;   "Sync now" button does.  The homepage's Sync button.
;;
;; - `boox-books': the books NeoReader knows, last read first, with how far
;;   in; RET opens one in NeoReader, k in KOReader.  The homepage's Books.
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

;;;; Books

(require 'tabulated-list)

(defun boox--root-output (command)
  "COMMAND's output, run as root (see `boox--root')."
  (let ((android-use-exec-loader nil))
    (with-temp-buffer
      (call-process "/system/bin/su" nil t nil "-c"
                    (concat "export PATH=/system/bin:/system/xbin:/product/bin; " command))
      (buffer-string))))

(defconst boox--book-fields '("title" "authors" "nativeAbsolutePath" "progress" "lastAccess" "type")
  "What is read of each book from NeoReader's Metadata, in this order.")

(defun boox--books ()
  "NeoReader's books whose file is here, last read first: plists :title
:authors :file :progress (0-100, or nil) :last (ms) :type."
  (let* ((out (boox--root-output
               (concat "content query --uri content://com.onyx.content.database.ContentProvider/Metadata"
                       " --projection " (string-join boox--book-fields ":")
                       " --sort 'lastAccess DESC'")))
         ;; Values hold commas (authors), so split on the known field names.
         (split (concat ", \\(" (regexp-opt boox--book-fields) "\\)="))
         books)
    (dolist (line (split-string out "\n" t))
      (when (string-match "\\`Row: [0-9]+ title=" line)
        (let ((rest (substring line (match-end 0))) (row (list "title")) (start 0))
          (while (string-match split rest start)
            (push (substring rest start (match-beginning 0)) row)
            (push (match-string 1 rest) row)
            (setq start (match-end 0)))
          (push (substring rest start) row)
          (let* ((row (nreverse row))
                 (get (lambda (k) (let ((v (cadr (member k row)))) (unless (equal v "NULL") v))))
                 (file (funcall get "nativeAbsolutePath"))
                 (progress (funcall get "progress")))
            (when (and file (not (string-match-p "/note/" file)) (file-exists-p file))
              (push (list :title (boox--title (funcall get "title") file)
                          :authors (funcall get "authors")
                          :file file
                          :progress (and progress (string-match "\\`\\([0-9]+\\)/\\([0-9]+\\)\\'" progress)
                                         (/ (* 100.0 (string-to-number (match-string 1 progress)))
                                            (max 1 (string-to-number (match-string 2 progress)))))
                          :last (string-to-number (or (funcall get "lastAccess") "0"))
                          :type (funcall get "type"))
                    books))))))
    (nreverse books)))

(defun boox--title (title file)
  "TITLE, unless it's missing or junk (a number, the file's own name):
then FILE's name, tidied."
  (if (and title
           (not (string-match-p "\\`[0-9]+\\( (.*)\\)?\\'" title))
           (not (string-match-p "\\.\\(pdf\\|epub\\|azw3?\\|mobi\\|djvu\\|cbz\\|txt\\)\\'" title)))
      title
    (string-trim (replace-regexp-in-string "[_ ]+" " " (file-name-base file)))))

(defun boox--file-uri (file)
  (concat "file://" (mapconcat #'url-hexify-string (split-string file "/") "/")))

(defun boox-open-book (file &optional koreader)
  "Open FILE in NeoReader (in KOReader with KOREADER), where it was left."
  (let ((ext (downcase (or (file-name-extension file) ""))))
    (when koreader                      ; frozen by the BOOX, as it often is
      (boox--root-output "pm enable org.koreader.launcher.fdroid"))
    (boox--root
     (format "am start -a android.intent.action.VIEW -d %s %s -n %s"
             (shell-quote-argument (boox--file-uri file))
             (pcase ext
               ("pdf" "-t application/pdf")
               ("epub" "-t application/epub+zip")
               (_ ""))
             (if koreader "org.koreader.launcher.fdroid/org.koreader.launcher.MainActivity"
               "com.onyx.kreader/.ui.ReaderHomeActivity")))))

(defun boox-books-open (&optional koreader)
  "Open the book on this line in NeoReader; with KOREADER, in KOReader."
  (interactive "P")
  (let ((book (tabulated-list-get-id)))
    (unless book (user-error "No book on this line"))
    (boox-open-book (plist-get book :file) koreader)))

(defun boox-books-open-koreader ()
  "Open the book on this line in KOReader."
  (interactive)
  (boox-books-open t))

(defvar-keymap boox-books-mode-map
  :parent tabulated-list-mode-map
  "RET" #'boox-books-open
  "k" #'boox-books-open-koreader
  "g" #'revert-buffer)

(define-derived-mode boox-books-mode tabulated-list-mode "Books"
  "NeoReader's books, last read first."
  (setq tabulated-list-format [("Read" 5 nil :right-align t) ("Title" 52 t) ("By" 22 t) ("Last" 7 nil)]
        tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'boox--books-refresh nil t)
  (tabulated-list-init-header))

(defun boox--books-refresh ()
  (setq tabulated-list-entries
        (mapcar (lambda (b)
                  (list b (vector (if (plist-get b :progress) (format "%d%%" (plist-get b :progress)) "")
                                  (plist-get b :title)
                                  (or (plist-get b :authors) "")
                                  (if (> (plist-get b :last) 0)
                                      (format-time-string "%b %d" (/ (plist-get b :last) 1000.0))
                                    ""))))
                (boox--books))))

;;;###autoload
(defun boox-books ()
  "The books on the BOOX, last read first.  RET: NeoReader, k: KOReader."
  (interactive)
  (with-current-buffer (get-buffer-create "*Books*")
    (boox-books-mode)
    (boox--books-refresh)
    (tabulated-list-print)
    (goto-char (point-min))
    (pop-to-buffer-same-window (current-buffer))))

(provide 'boox)
;;; boox.el ends here
