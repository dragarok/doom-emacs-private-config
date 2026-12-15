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
;;   in; a tap on a title or RET opens one in NeoReader, K in KOReader.
;;   The homepage's Books.
;;
;; Emacs runs su itself here: Magisk allows its user (shared with Termux and
;; Emacs Home) without asking or logging.

;;; Code:

(defconst boox--bridge-service
  "local.boox.bridge/org.koreader.backgroundonyxsynckoreader.service.SyncService")

(defvar android-use-exec-loader)        ; special, so `let' reaches the C side
(declare-function evil-define-key* "evil-core")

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

;;;###autoload
(defun boox-keep-termux ()
  "Unfreeze Termux if the BOOX froze it.
Emacs opens files and links with termux-open, which asks the Termux app
to open them; frozen, it gets nothing, and nothing opens or says why."
  (boox--root "pm list packages -d | grep -qx package:com.termux && pm enable com.termux"))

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

(defun boox--books (&optional where)
  "NeoReader's books whose file is here, last read first: plists :title
:authors :file :progress (0-100, or nil) :last (ms) :type.  WHERE: an SQL
condition on its Metadata, to read fewer."
  (let* ((out (boox--root-output
               (concat "content query --uri content://com.onyx.content.database.ContentProvider/Metadata"
                       " --projection " (string-join boox--book-fields ":")
                       (if where (concat " --where " (shell-quote-argument where)) "")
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
    (when (and koreader (member ext '("azw3" "kfx")))
      (user-error "KOReader can't read .%s; RET opens it in NeoReader" ext))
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
    (message "Opening %s" (plist-get book :title))
    (boox-open-book (plist-get book :file) koreader)))

(defun boox-books-open-koreader ()
  "Open the book on this line in KOReader."
  (interactive)
  (boox-books-open t))

(defvar-keymap boox-books-mode-map
  :parent tabulated-list-mode-map
  "RET" #'boox-books-open
  "K" #'boox-books-open-koreader
  "g" #'revert-buffer)

;; Evil's normal state comes first: its RET moved down a line, so nothing
;; opened.  j/k stay evil's.
(with-eval-after-load 'evil
  (evil-define-key* 'normal boox-books-mode-map
    (kbd "RET") #'boox-books-open
    "K" #'boox-books-open-koreader
    "gr" #'revert-buffer))

(defun boox--books-tap (button)
  "Open the book of BUTTON's line: a tap on its title."
  (goto-char (button-start button))
  (boox-books-open))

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
                                  ;; A button, so a tap opens it (and
                                  ;; RET on it, whatever evil's state).
                                  (list (plist-get b :title)
                                        'action #'boox--books-tap
                                        'follow-link t 'face 'default
                                        'help-echo nil)
                                  (or (plist-get b :authors) "")
                                  (if (> (plist-get b :last) 0)
                                      (format-time-string "%b %d" (/ (plist-get b :last) 1000.0))
                                    ""))))
                (boox--books))))

;;;###autoload
(defun boox-books ()
  "The books on the BOOX, last read first.
A tap on a title or RET: NeoReader; K: KOReader."
  (interactive)
  (with-current-buffer (get-buffer-create "*Books*")
    (boox-books-mode)
    (boox--books-refresh)
    (tabulated-list-print)
    (goto-char (point-min))
    (pop-to-buffer-same-window (current-buffer))))

;;;; Papers

;; `boox-papers' (the homepage's Papers): every paper in the library --
;; citar's, and loose PDFs beside it -- the last read first, then the
;; newest.  One tap does each thing, with no "Open with" in between:
;;
;;   the title  NeoReader, where it was left      RET
;;   KO         KOReader                          K
;;   note / +   its note (+: none yet, makes it)  n
;;   the count  its highlights note (the tablet's) h

(require 'subr-x)
(defvar org-roam-directory)
(declare-function citar-get-entries "citar")
(declare-function citar-get-entry "citar")
(declare-function citar-get-files "citar")
(declare-function citar-get-value "citar")
(declare-function citar-has-notes "citar")
(declare-function papers-note "papers")
(declare-function papers--note-with-ref "papers")
(declare-function papers--note-file "papers")

(defvar boox-papers-directory "/sdcard/Books/Papers/"
  "Where the papers are: citar's library, and loose PDFs beside it.")

(defun boox--storage-path (file)
  "FILE as NeoReader names it: /storage/emulated/0/ for /sdcard/."
  (replace-regexp-in-string "\\`/sdcard/" "/storage/emulated/0/" (expand-file-name file)))

(defun boox--papers-bib ()
  "A hash table: each paper's file (as NeoReader names it) to its citekey."
  (let ((map (make-hash-table :test #'equal)))
    (maphash (lambda (key files)
               (dolist (f files) (puthash (boox--storage-path f) key map)))
             ;; Quietly: an entry whose only file is a Zotero snapshot on the
             ;; Mac would say so in the echo area every time.
             (let ((inhibit-message t) (message-log-max nil))
               (citar-get-files (hash-table-keys (citar-get-entries)))))
    map))

(defun boox--papers-highlights ()
  "A hash table: a book's file name to (NOTE . COUNT), from the highlight
notes the tablet writes (notes/highlights/hl_*.org)."
  (let ((map (make-hash-table :test #'equal))
        (dir (expand-file-name "highlights" org-roam-directory)))
    (dolist (note (and (file-directory-p dir) (directory-files dir t "\\`hl_.*\\.org\\'")))
      (with-temp-buffer
        (insert-file-contents note)
        (goto-char (point-min))
        (when (re-search-forward "\\[\\[file:\\([^]]+\\)\\]" nil t)
          (let ((name (file-name-nondirectory (match-string 1))) (n 0))
            (while (re-search-forward "^\\*\\* " nil t) (setq n (1+ n)))
            (puthash name (cons note n) map)))))
    map))

(defun boox--paper-by (entry)
  "ENTRY's first author's last name, \"et al.\" when there are more."
  (let* ((authors (split-string (replace-regexp-in-string "[{}]" "" (or (citar-get-value "author" entry) ""))
                                " and " t "[ \t\n]+"))
         (first (car authors))
         (last (cond ((null first) "")
                     ((string-match-p "," first) (car (split-string first ",")))
                     (t (car (last (split-string first " " t)))))))
    (if (cdr authors) (concat last " et al.") last)))

(defun boox--papers ()
  "The papers, last read (or newest) first: plists :file :key :title :by
:year :progress :last :added :note :hl."
  (require 'citar)
  (require 'org-roam nil t)
  (require 'papers)
  (let ((neo (make-hash-table :test #'equal))
        (neo-by-name (make-hash-table :test #'equal))
        (bib (boox--papers-bib))
        (entries (citar-get-entries))   ; once: citar-get-value on a key looks it up each time
        (hl (boox--papers-highlights))
        (has-note (citar-has-notes))
        papers)
    (dolist (b (boox--books "lastAccess > 0")) ; last read first: keep a path's latest row
      (let ((path (boox--storage-path (plist-get b :file))))
        (unless (gethash path neo) (puthash path b neo))
        (when (> (plist-get b :last) 0)
          (let ((name (file-name-nondirectory path)))
            (unless (gethash name neo-by-name) (puthash name b neo-by-name))))))
    (dolist (file (directory-files-recursively boox-papers-directory "\\.\\(pdf\\|epub\\|djvu\\)\\'"))
      (let* ((path (boox--storage-path file))
             (key (gethash path bib))
             (entry (and key (gethash key entries)))
             ;; A paper read from a copy elsewhere (Download/, often) is
             ;; that copy: its place, its highlights.  Same file name.
             (b (let ((here (gethash path neo)))
                  (if (and here (> (plist-get here :last) 0)) here
                    (or (gethash (file-name-nondirectory path) neo-by-name) here)))))
        (push (list :file (if b (boox--storage-path (plist-get b :file)) path) :key key
                    :title (if key
                               (replace-regexp-in-string "[{}]\\|[ \t\n]+\\'" "" (or (citar-get-value "title" entry) key))
                             (or (plist-get b :title) (boox--title nil file)))
                    :by (if key (boox--paper-by entry) (or (plist-get b :authors) ""))
                    :year (or (and key (let ((y (or (citar-get-value "year" entry) (citar-get-value "date" entry))))
                                         (and y (string-match "[0-9]\\{4\\}" y) (match-string 0 y))))
                              "")
                    :progress (plist-get b :progress)
                    :last (or (plist-get b :last) 0)
                    :added (* 1000 (float-time (file-attribute-modification-time (file-attributes file))))
                    :note (and key (funcall has-note key) t)
                    :hl (gethash (file-name-nondirectory file) hl))
              papers)))
    ;; Those opened first, the last read on top; then the rest, newest first.
    (sort papers (lambda (a b)
                   (let ((la (plist-get a :last)) (lb (plist-get b :last)))
                     (cond ((and (> la 0) (> lb 0)) (> la lb))
                           ((> la 0) t)
                           ((> lb 0) nil)
                           (t (> (plist-get a :added) (plist-get b :added)))))))))

(defun boox--paper-here ()
  (or (tabulated-list-get-id) (user-error "No paper on this line")))

(defun boox-papers-open ()
  "Open the paper on this line in NeoReader, where it was left."
  (interactive)
  (let ((p (boox--paper-here)))
    (message "Opening %s" (plist-get p :title))
    (boox-open-book (plist-get p :file))))

(defun boox-papers-open-koreader ()
  "Open the paper on this line in KOReader."
  (interactive)
  (let ((p (boox--paper-here)))
    (message "Opening %s in KOReader" (plist-get p :title))
    (boox-open-book (plist-get p :file) t)))

(defun boox-papers-note ()
  "The note of the paper on this line, made (as papers.el makes them) if none."
  (interactive)
  (let* ((p (boox--paper-here))
         (key (or (plist-get p :key)
                  (user-error "Not in the bibliography yet: SPC n r p adds it, with its note")))
         (file (or (papers--note-with-ref key)
                   (let ((f (papers--note-file key))) (and (file-exists-p f) f)))))
    (if file (find-file file) (papers-note key (citar-get-entry key)))))

(defun boox-papers-highlights ()
  "The tablet's highlights note of the paper on this line."
  (interactive)
  (find-file (car (or (plist-get (boox--paper-here) :hl)
                      (user-error "No highlights in this paper yet")))))

(defun boox--papers-button (command)
  "A button action that runs COMMAND on the button's line."
  (lambda (button) (goto-char (button-start button)) (funcall command)))

(defvar-keymap boox-papers-mode-map
  :parent tabulated-list-mode-map
  "RET" #'boox-papers-open
  "K" #'boox-papers-open-koreader
  "n" #'boox-papers-note
  "h" #'boox-papers-highlights
  "g" #'revert-buffer)

(with-eval-after-load 'evil
  (evil-define-key* 'normal boox-papers-mode-map
    (kbd "RET") #'boox-papers-open
    "K" #'boox-papers-open-koreader
    "n" #'boox-papers-note
    "h" #'boox-papers-highlights
    "gr" #'revert-buffer))

(define-derived-mode boox-papers-mode tabulated-list-mode "Papers"
  "The papers, last read first.  Tap: the title NeoReader, KO KOReader,
note (or +, none yet) the note, the count the highlights."
  (setq tabulated-list-format [("Read" 4 nil :right-align t) ("Title" 44 t) ("By" 14 t)
                               ("Year" 4 t) ("Last" 6 nil) ("Hl" 3 nil :right-align t)
                               ("" 2 nil) ("Note" 4 nil)]
        tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'boox--papers-refresh nil t)
  (tabulated-list-init-header))

(defun boox--papers-refresh ()
  (setq tabulated-list-entries
        (mapcar (lambda (p)
                  (let ((last (plist-get p :last)) (hl (plist-get p :hl)))
                    (list p (vector
                             (if (plist-get p :progress) (format "%d%%" (plist-get p :progress)) "")
                             (list (plist-get p :title) 'action (boox--papers-button #'boox-papers-open)
                                   'follow-link t 'face 'default 'help-echo nil)
                             (plist-get p :by)
                             (plist-get p :year)
                             (if (> last 0) (format-time-string "%b %d" (/ last 1000.0)) "")
                             (if hl
                                 (list (number-to-string (cdr hl)) 'action (boox--papers-button #'boox-papers-highlights)
                                       'follow-link t 'help-echo nil)
                               "")
                             (list "KO" 'action (boox--papers-button #'boox-papers-open-koreader)
                                   'follow-link t 'help-echo nil)
                             (list (if (plist-get p :note) "note" "+")
                                   'action (boox--papers-button #'boox-papers-note)
                                   'follow-link t 'help-echo nil)))))
                (boox--papers))))

;; Back from a reader the lists show what they had before it: NeoReader
;; writes its place as you leave.  So the lists on screen are read again
;; shortly after Emacs is in front again.
(defun boox--lists-refresh-soon ()
  (when (frame-focus-state)
    (run-with-timer
     2 nil
     (lambda ()
       (dolist (name '("*Papers*" "*Books*"))
         (when-let* ((buf (get-buffer name))
                     ((get-buffer-window buf t)))
           (with-current-buffer buf (revert-buffer))))))))

(add-function :after after-focus-change-function #'boox--lists-refresh-soon)

;;;###autoload
(defun boox-papers ()
  "The papers, last read first.  Tap the title for NeoReader, KO for
KOReader, note (+: none yet) for its note, the count for its highlights."
  (interactive)
  (message "Reading the papers…")
  (with-current-buffer (get-buffer-create "*Papers*")
    (boox-papers-mode)
    (boox--papers-refresh)
    (tabulated-list-print)
    (goto-char (point-min))
    (pop-to-buffer-same-window (current-buffer)))
  (message nil))

(provide 'boox)
;;; boox.el ends here
