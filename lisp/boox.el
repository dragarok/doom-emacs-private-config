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
;;   The homepage's Books.  `boox-papers': the papers, likewise.  Above
;;   both, chips to narrow them (shelves, statuses, topics) and Search.
;;
;; Emacs runs su itself here: Magisk allows its user (shared with Termux and
;; Emacs Home) without asking or logging.

;;; Code:

(require 'subr-x)
(require 'cl-lib)

(declare-function reading-records "reading")
(declare-function reading-note "reading")
(declare-function reading-link-note "reading")
(declare-function reading-paired-note "reading")
(declare-function reading--hm "reading")
(declare-function org-roam-db-query "org-roam-db")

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
  "Sync the BOOX now, out of sight: Wi-Fi on, places sent, Syncthing run
in the background until every device has everything, then both off.
Boox Bridge does it; when it is done, the echo area says how it went."
  (interactive)
  (setq boox--sync-asked t)
  (boox--root (format "am start-foreground-service -a sync -n %s" boox--bridge-service))
  (message "Syncing in the background…"))

(defvar boox--sync-asked nil "Non-nil while a sync asked for here runs.")

(defun boox-sync-done (ok line)
  "Boox Bridge finished a sync session: OK if everything went across,
LINE what it said.  Emacs Home passes this on; it is shown only for a
sync asked for with `boox-sync-now' (the others happen unseen)."
  (when boox--sync-asked
    (setq boox--sync-asked nil)
    (message "%s %s" (if ok "Synced:" "Not synced:") line))
  nil)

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

(defconst boox--book-fields '("title" "authors" "nativeAbsolutePath" "progress" "lastAccess" "type"
                               "favorite" "readingStatus")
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
                          :type (funcall get "type")
                          ;; NeoReader's heart: when it was given, 0 if not.
                          :favourite (> (string-to-number (or (funcall get "favorite") "0")) 0)
                          ;; NeoReader's own: 1 reading, 2 finished.
                          :status (string-to-number (or (funcall get "readingStatus") "0")))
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
    (cond (book
           (message "Opening %s" (plist-get book :title))
           (boox-open-book (plist-get book :file) koreader))
          ((boox--chip-here))
          (t (user-error "No book on this line")))))

(defun boox-books-open-koreader ()
  "Open the book on this line in KOReader."
  (interactive)
  (boox-books-open t))

;;;; Finding one among many: chips and search, above Books and Papers

;; Above each list, rows of chips, one tap each, with how many each holds:
;; what you're reading, your favourites (NeoReader's heart), unread,
;; finished, with highlights, with your note; the shelves (the folders
;; under Books/, then the folders inside the one you're on); NeoReader's
;; collections; the papers' topics.  A tap on the chosen chip lets go of
;; it.  Search (or /) narrows the list as you type: every word must be
;; somewhere in the title, the author, the file's name or its folder
;; (papers: their topics, year and citekey too).  While searching, the
;; chips count what the search found, and those with none are left out.
;; The list keeps its shelf and search until you change them.

(defgroup boox nil "The BOOX, run from Emacs." :group 'applications)

(defface boox-chip '((t :box (:line-width (1 . 1))))
  "A chip above Books and Papers.")

(defface boox-chip-on '((t :inherit boox-chip :inverse-video t))
  "The chosen chip above Books and Papers.")

(defvar-local boox--items nil
  "All of this list's things, plists with :groups and :text (and :folder).")
(defvar-local boox--view nil
  "What the list shows: nil, all; (folder . F), the books in folder F and
the folders in it; else a member of the things' :groups, e.g. (is . reading).")
(defvar-local boox--query nil
  "The search: words, all of which must be found; nil for none.")
(defvar-local boox--load nil
  "A function: this list's things, read afresh.")
(defvar-local boox--entry nil
  "A function: a thing's `tabulated-list-entries' element.")
(defvar-local boox--chips nil
  "A function of the things the search leaves: rows of chips, each
\(LABEL VIEW...), a view (NAME . VIEW).  The first row has no label.")

(defun boox--fold (s)
  "S lowercased, accents gone, for search."
  (let ((s (downcase s)))
    (if (not (string-match-p "[^[:ascii:]]" s)) s
      (apply #'string (seq-remove (lambda (c) (eq (get-char-code-property c 'general-category) 'Mn))
                                  (string-glyph-decompose s))))))

(defun boox--words ()
  "The search's words, as regexps: each the start of a word (\"gita\"
finds Gita, not digital)."
  (mapcar (lambda (w) (concat "\\(?:\\`\\|[^[:alnum:]]\\)" (regexp-quote w)))
          (split-string (boox--fold (or boox--query "")) nil t)))

(defun boox--found-p (thing words)
  (let ((text (plist-get thing :text)) (case-fold-search nil))
    (seq-every-p (lambda (w) (string-match-p w text)) words)))

(defun boox--in-p (thing view)
  (cond ((null view) t)
        ((eq (car view) 'folder)
         (let ((f (plist-get thing :folder)))
           (and f (or (equal f (cdr view))
                      (string-prefix-p (concat (cdr view) "/") f)))))
        (t (member view (plist-get thing :groups)))))

(defvar boox-list-rows 200
  "At most this many rows are drawn at first (drawing them all is slow on
the BOOX); a button under them draws the rest.")

(defvar-local boox--hidden 0 "How many rows are not drawn.")
(defvar-local boox--all-rows nil "Non-nil: draw every row.")

(defun boox--entries ()
  "This list's entries: the things in view that the search finds."
  (let* ((words (boox--words))
         (shown (seq-filter (lambda (thing) (and (boox--in-p thing boox--view)
                                                 (boox--found-p thing words)))
                            boox--items))
         (n (length shown)))
    (setq boox--hidden (if (or boox--all-rows (<= n boox-list-rows)) 0 (- n boox-list-rows)))
    (setq tabulated-list-entries
          (mapcar boox--entry (if (> boox--hidden 0) (seq-take shown boox-list-rows) shown)))))

(defun boox-list-all-rows ()
  "Draw every row of this list."
  (interactive)
  (setq boox--all-rows t)
  (let ((pt (point)))
    (boox--entries)
    (tabulated-list-print)
    (goto-char (min pt (point-max)))))

(defun boox--reload ()
  "Read the things again (`tabulated-list-revert-hook')."
  (setq boox--items (funcall boox--load))
  (boox--entries))

(defun boox--show ()
  "Show what's in view now, from the top."
  (boox--entries)
  (tabulated-list-print)
  (goto-char (point-min))
  (dolist (w (get-buffer-window-list nil nil t))
    (set-window-start w (point-min))
    (set-window-point w (point-min))))

(defun boox--choose (view)
  "Show VIEW; VIEW again lets go of it (a folder: to the one it's in)."
  (setq boox--all-rows nil)
  (setq boox--view
        (cond ((not (equal view boox--view)) view)
              ((and (eq (car view) 'folder) (string-match "/[^/]*\\'" (cdr view)))
               (cons 'folder (substring (cdr view) 0 (match-beginning 0))))))
  (boox--show))

(defun boox-list-search ()
  "Narrow this list as you type: to what has every word somewhere.
Empty: everything again; C-g: the search as it was."
  (interactive)
  (let* ((buf (current-buffer))
         (old boox--query)
         timer
         (apply (lambda (q)
                  (when (buffer-live-p buf)
                    (with-current-buffer buf
                      (let ((q (and q (not (string-blank-p q)) (string-trim q))))
                        (unless (equal q boox--query)
                          (setq boox--query q boox--all-rows nil)
                          (boox--show)))))))
         (typed (lambda ()
                  (let ((q (minibuffer-contents-no-properties)))
                    (when timer (cancel-timer timer))
                    ;; After a pause, not on each key: the screen is e-ink.
                    (setq timer (run-with-idle-timer 0.4 nil apply q))))))
    (condition-case nil
        (let ((q (minibuffer-with-setup-hook
                     (lambda () (add-hook 'post-command-hook typed nil t))
                   (read-string "Search: " boox--query))))
          (when timer (cancel-timer timer))
          (funcall apply q))
      (quit (when timer (cancel-timer timer))
            (funcall apply old)))))

(defun boox-list-clear ()
  "Everything again: no search, no shelf."
  (interactive)
  (setq boox--query nil boox--view nil boox--all-rows nil)
  (boox--show))

(defun boox--chip (text on action)
  (insert-text-button (concat " " text " ")
                      'face (if on 'boox-chip-on 'boox-chip)
                      'action (lambda (_) (funcall action))
                      'boox-chip t 'follow-link t 'help-echo nil)
  (insert " "))

(defun boox--chip-rows ()
  "Put the chips above the list (after `tabulated-list-print')."
  (let* ((inhibit-read-only t)
         (words (boox--words))
         (found (if words (seq-filter (lambda (th) (boox--found-p th words)) boox--items)
                  boox--items))
         (width (- (window-body-width (get-buffer-window nil t)) 1))
         (counts (boox--counts found))
         col)
    (cl-flet ((room (w)                 ; a new line if W won't fit
                (when (> (+ col w) width) (insert "\n   ") (setq col 3))
                (setq col (+ col w))))
      (save-excursion
        (goto-char (point-min))
        (setq col 0)
        (room 10)
        (boox--chip (if boox--query (concat "Search: " boox--query) "Search") boox--query
                    #'boox-list-search)
        (when (or boox--query boox--view)
          (room 7) (boox--chip "Clear" nil #'boox-list-clear))
        (let ((first t))
          (dolist (row (funcall boox--chips found))
            (let ((chips (delq nil
                               (mapcar (lambda (c)
                                         (let ((n (if (cdr c) (gethash (cdr c) counts 0) (length found)))
                                               (on (or (equal (cdr c) boox--view)
                                                       (and (eq (car-safe (cdr c)) 'folder)
                                                            (eq (car-safe boox--view) 'folder)
                                                            (string-prefix-p (concat (cdr (cdr c)) "/")
                                                                             (cdr boox--view))))))
                                           (and (or on (> n 0)) (list (car c) n on (cdr c)))))
                                       (cdr row)))))
              (when chips
                (unless first
                  (insert "\n")
                  (setq col 0)
                  (when (car row)
                    (insert (propertize (concat (car row) " ") 'face 'shadow))
                    (setq col (1+ (string-width (car row))))))
                (setq first nil)
                (dolist (c chips)
                  (let ((text (format "%s %d" (nth 0 c) (nth 1 c))) (view (nth 3 c)))
                    (room (+ 3 (string-width text)))
                    (boox--chip text (nth 2 c) (lambda () (boox--choose view)))))))))
        (insert "\n\n")))))

(defun boox--chip-here ()
  "Press the chip at point, if there is one: RET on a chip is its tap."
  (when-let* ((b (button-at (point))) ((button-get b 'boox-chip)))
    (push-button)
    t))

(defun boox--counts (things)
  "How many of THINGS each view holds, counted in one pass: a hash table
from (KIND . VALUE) to the count; a folder counts what's in those inside."
  (let ((counts (make-hash-table :test #'equal)))
    (dolist (th things)
      (dolist (g (plist-get th :groups))
        (puthash g (1+ (gethash g counts 0)) counts))
      (when-let* ((f (plist-get th :folder)))
        (let ((parts (split-string f "/")) (path nil))
          (when (equal f "") (setq parts '("")))
          (dolist (p parts)
            (setq path (if path (concat path "/" p) p))
            (let ((v (cons 'folder path)))
              (puthash v (1+ (gethash v counts 0)) counts))))))
    counts))

(defun boox--chips-a (&rest _)
  (when boox--chips
    (boox--chip-rows)
    (when (> boox--hidden 0)
      (let ((inhibit-read-only t))
        (save-excursion
          (goto-char (point-max))
          (insert "\n  ")
          (boox--chip (format "%d more: show them all" boox--hidden) nil #'boox-list-all-rows))))))

(advice-add 'tabulated-list-print :after #'boox--chips-a)

(defun boox--status-chips (found extra)
  "The first row: All, then the statuses the things have (EXTRA after)."
  (cons nil
        (cons (cons "All" nil)
              (append (seq-filter
                       (lambda (c) (seq-some (lambda (th) (member (cdr c) (plist-get th :groups))) found))
                       '(("Reading" is . reading) ("Favourites" is . favourite) ("Unread" is . unread)
                         ("Finished" is . finished) ("Highlights" is . highlights) ("Your notes" is . noted)
                         ("New" is . new)))
                      extra))))

(defun boox--folder-chips (found)
  "Rows of shelves: the top folders, then those inside the one in view."
  (let* ((folders (delete-dups (delq nil (mapcar (lambda (th) (plist-get th :folder)) found))))
         (name (lambda (f) (pcase f ("" "Unsorted") ("~" "Elsewhere")
                             (_ (string-replace "_" " " (file-name-nondirectory f))))))
         (children (lambda (parent)
                     (sort (delete-dups
                            (delq nil (mapcar (lambda (f)
                                                (let ((pre (if (equal parent "") "" (concat parent "/"))))
                                                  (when (and (not (equal f "")) (string-prefix-p pre f)
                                                             (not (equal f parent)))
                                                    (let ((rest (substring f (length pre))))
                                                      (concat pre (car (split-string rest "/")))))))
                                              folders)))
                           (lambda (a b) (cond ((member a '("" "~")) nil) ((member b '("" "~")) t)
                                               (t (string-lessp (downcase a) (downcase b))))))))
         (top (funcall children ""))
         (view (and (eq (car-safe boox--view) 'folder) (cdr boox--view)))
         ;; Inside: the folders in the one in view, or beside it if it has none.
         (base (and view (not (equal view ""))
                    (if (funcall children view) view
                      (and (string-match "/[^/]*\\'" view) (substring view 0 (match-beginning 0))))))
         (chip (lambda (f) (cons (funcall name f) (cons 'folder f)))))
    (when (member "" folders) (setq top (append top '(""))))
    (delq nil
          (list (cons "Shelves" (mapcar chip top))
                (and base
                     (cons (concat "In " (string-replace "_" " " (file-name-nondirectory base)))
                           (append (and (string-match "/[^/]*\\'" base)
                                        (list (cons (concat "‹ " (file-name-nondirectory
                                                                  (substring base 0 (match-beginning 0))))
                                                    (cons 'folder (substring base 0 (match-beginning 0))))))
                                   (mapcar chip (funcall children base)))))))))

;;;; Books

(defvar-keymap boox-books-mode-map
  :parent tabulated-list-mode-map
  "RET" #'boox-books-open
  "K" #'boox-books-open-koreader
  "n" #'boox-books-note
  "/" #'boox-list-search
  "C" #'boox-list-clear
  "g" #'revert-buffer)

;; Evil's normal state comes first: its RET moved down a line, so nothing
;; opened.  j/k stay evil's.
(with-eval-after-load 'evil
  (evil-define-key* 'normal boox-books-mode-map
    (kbd "RET") #'boox-books-open
    "K" #'boox-books-open-koreader
    "n" #'boox-books-note
    "/" #'boox-list-search
    "C" #'boox-list-clear
    "gr" #'revert-buffer))

(defun boox--books-tap (button)
  "Open the book of BUTTON's line: a tap on its title."
  (goto-char (button-start button))
  (boox-books-open))

(define-derived-mode boox-books-mode tabulated-list-mode "Books"
  "NeoReader's books, last read first, with chips to narrow them."
  (setq tabulated-list-format [("Read" 5 nil :right-align t) ("Title" 48 t) ("By" 18 t) ("Last" 7 nil)
                               ("Time" 5 nil :right-align t) ("Note" 4 nil)]
        tabulated-list-padding 1
        boox--load #'boox--books-load
        boox--entry #'boox--book-entry
        boox--chips #'boox--books-chips)
  (add-hook 'tabulated-list-revert-hook #'boox--reload nil t)
  (tabulated-list-init-header))

(defun boox-books-note ()
  "Your note of the book on this line, linked to its reading record (made if none)."
  (interactive)
  (let ((r (plist-get (or (tabulated-list-get-id) (user-error "No book on this line")) :record)))
    (if r (reading-note r) (user-error "Not read long enough to have a record yet"))))

(defconst boox--books-root "/storage/emulated/0/Books/")

(defun boox--folder (file)
  "FILE's shelf: its folder under Books/ (\"\" there itself), else
\"~/\" and its folder in the storage."
  (let ((dir (directory-file-name (file-name-directory file))))
    (cond ((string-prefix-p boox--books-root file)
           (string-remove-prefix "/" (substring dir (1- (length boox--books-root)))))
          (t (concat "~" (string-remove-prefix "/storage/emulated/0" dir))))))

(defvar boox--collections nil
  "(TIME . TABLE): NeoReader's collections as last read, and when.")

(defun boox--collections-cached ()
  "NeoReader's collections, read again only after ten minutes, or when
you ask with g: they change seldom, and reading them takes a second."
  (when (or (null boox--collections)
            (> (- (float-time) (car boox--collections)) 600)
            (memq this-command '(revert-buffer evil-revert-buffer)))
    (setq boox--collections (cons (float-time) (boox--collections))))
  (cdr boox--collections))

(defun boox--collections ()
  "A hash table: a book's file to the names of NeoReader's collections it's
in (its own, not those of a cloud library)."
  (let ((out (boox--root-output
              (concat "content query --uri content://com.onyx.content.database.ContentProvider/Library"
                      " --projection idString:description:name; echo @@;"
                      " content query --uri content://com.onyx.content.database.ContentProvider/MetadataCollection"
                      " --projection libraryUniqueId:documentUniqueId")))
        (names (make-hash-table :test #'equal))
        (map (make-hash-table :test #'equal)))
    (dolist (line (split-string out "\n" t))
      (cond ((string-match "\\`Row: [0-9]+ idString=\\([^,]+\\), description=\\(.*\\), name=\\(.*\\)\\'" line)
             (unless (string-prefix-p "WEBDAV" (match-string 2 line))
               (puthash (match-string 1 line) (match-string 3 line) names)))
            ((string-match "\\`Row: [0-9]+ libraryUniqueId=\\([^,]+\\), documentUniqueId=\\(.*\\)\\'" line)
             (when-let* ((name (gethash (match-string 1 line) names)))
               (push name (gethash (match-string 2 line) map))))))
    map))

(defun boox--books-load ()
  "The books, for `boox--items': `boox--books' with their record, note,
shelf, collections and statuses."
  (require 'reading)
  (let ((records (make-hash-table :test #'equal))
        (noted (make-hash-table :test #'equal))
        (colls (boox--collections-cached))
        (seen (make-hash-table :test #'equal))
        books)
    (dolist (r (reading-records))
      (when (plist-get r :book) (puthash (file-name-nondirectory (plist-get r :book)) r records)))
    ;; Which records your notes link to: one query for all.
    (dolist (row (ignore-errors
                   (org-roam-db-query
                    [:select :distinct [links:dest] :from links
                     :inner-join tags :on (= tags:node-id links:source)
                     :where (and (= links:type "id") (in tags:tag ["paper" "bookreview"]))])))
      (puthash (car row) t noted))
    (dolist (b (boox--books))
      (let ((file (plist-get b :file)))
        (unless (gethash file seen)     ; its latest row only
          (puthash file t seen)
          (let* ((r (gethash (file-name-nondirectory file) records))
                 (p (plist-get b :progress))
                 (finished (or (= (plist-get b :status) 2) (and p (>= p 99)) (and r (plist-get r :finished) t)))
                 (started (or (> (plist-get b :last) 0) (and p (> p 0))))
                 (note (and r (gethash (plist-get r :id) noted)))
                 (folder (boox--folder file))
                 (in (gethash file colls)))
            (push (append b (list :record r :noted note :folder folder
                                  :groups (append
                                           (delq nil (list (cond (finished '(is . finished))
                                                                 (started '(is . reading))
                                                                 (t '(is . unread)))
                                                           (and (plist-get b :favourite) '(is . favourite))
                                                           (and r (> (or (plist-get r :highlights) 0) 0)
                                                                '(is . highlights))
                                                           (and note '(is . noted))))
                                           (mapcar (lambda (c) (cons 'in c)) in))
                                  :text (boox--fold (string-join (list (plist-get b :title) (or (plist-get b :authors) "")
                                                                       (file-name-base file) folder
                                                                       (string-join in " "))
                                                                 " "))))
                  books)))))
    (nreverse books)))

(defun boox--books-chips (found)
  (append (list (boox--status-chips found nil))
          (boox--folder-chips found)
          (let ((colls (sort (delete-dups (mapcan (lambda (th)
                                                    (mapcar #'cdr (seq-filter (lambda (g) (eq (car g) 'in))
                                                                              (plist-get th :groups))))
                                                  (copy-sequence found)))
                             #'string-lessp)))
            (and colls (list (cons "Collections" (mapcar (lambda (c) (cons c (cons 'in c))) colls)))))))

(defun boox--book-entry (b)
  (let ((r (plist-get b :record)))
    (list b (vector (if (plist-get b :progress) (format "%d%%" (plist-get b :progress)) "")
                    ;; A button, so a tap opens it (and RET on it, whatever
                    ;; evil's state).
                    (list (plist-get b :title)
                          'action #'boox--books-tap
                          'follow-link t 'face 'default
                          'help-echo nil)
                    (or (plist-get b :authors) "")
                    (if (> (plist-get b :last) 0)
                        (format-time-string "%b %d" (/ (plist-get b :last) 1000.0))
                      "")
                    (if r (reading--hm (plist-get r :minutes)) "")
                    (if r
                        (list (if (plist-get b :noted) "note" "+")
                              'action (lambda (button) (goto-char (button-start button)) (boox-books-note))
                              'follow-link t 'help-echo nil)
                      "")))))

(defun boox--list-open (name mode)
  "Show list buffer NAME in MODE: read afresh, as it was left (its shelf
and search)."
  (with-current-buffer (get-buffer-create name)
    (if (derived-mode-p mode)
        (revert-buffer)
      (funcall mode)
      (boox--reload)
      (tabulated-list-print)
      (goto-char (point-min)))
    (pop-to-buffer-same-window (current-buffer))))

;;;###autoload
(defun boox-books ()
  "The books on the BOOX, last read first, with chips above to narrow
them: shelves, statuses, collections, and Search.
A tap on a title or RET: NeoReader; K: KOReader."
  (interactive)
  (boox--list-open "*Books*" #'boox-books-mode))

;;;; Papers

;; `boox-papers' (the homepage's Papers): every paper in the library --
;; citar's, and loose PDFs beside it -- the last read first, then the
;; newest.  One tap does each thing, with no "Open with" in between:
;;
;;   the title  NeoReader, where it was left      RET
;;   KO         KOReader                          K
;;   note / +   its note (+: none yet, makes it)  n
;;   the count  its highlights note (the tablet's) h

(defvar org-roam-directory)
(declare-function citar-get-entries "citar")
(declare-function citar-get-entry "citar")
(declare-function citar-get-files "citar")
(declare-function citar-get-value "citar")
(declare-function citar-has-notes "citar")
(declare-function papers-note "papers")
(declare-function papers--note-with-ref "papers")
(declare-function papers--note-file "papers")
(declare-function papers-write-note "papers")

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
  "A hash table: a book's file name to (RECORD-FILE . HIGHLIGHTS), from the
reading records the tablet writes (reading.el)."
  (require 'reading)
  (let ((map (make-hash-table :test #'equal)))
    (dolist (r (reading-records))
      (when (plist-get r :book)
        (puthash (file-name-nondirectory (plist-get r :book))
                 (cons (plist-get r :file) (plist-get r :highlights)) map)))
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

;; The papers' topics are their arXiv subjects (the bibliography's
;; keywords), named short, the field left off: "Computer Science -
;; Computation and Language" is Language.
(defconst boox--topic-names
  '(("Computation and Language" . "Language") ("Artificial Intelligence" . "AI")
    ("Computer Vision and Pattern Recognition" . "Vision")
    ("Neural and Evolutionary Computing" . "Neural nets") ("Information Retrieval" . "Retrieval")
    ("Neurons and Cognition" . "Neuroscience") ("Software Engineering" . "Software")
    ("Human-Computer Interaction" . "HCI") ("Information Theory" . "Information theory")))

(defun boox--topics (keywords)
  "The topics in KEYWORDS (a bibliography's field)."
  (when keywords
    (delete-dups
     (delq nil (mapcar (lambda (k)
                         (when (string-match "\\` *[A-Z][A-Za-z ]+ - \\(.+?\\) *\\'" k)
                           (let ((name (match-string 1 k)))
                             (or (cdr (assoc name boox--topic-names)) name))))
                       (split-string (replace-regexp-in-string "[{}]" "" keywords) ","))))))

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
             (topics (and key (boox--topics (citar-get-value "keywords" entry))))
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
                    :authors (and key (replace-regexp-in-string "[{}]" "" (or (citar-get-value "author" entry) "")))
                    :year (or (and key (let ((y (or (citar-get-value "year" entry) (citar-get-value "date" entry))))
                                         (and y (string-match "[0-9]\\{4\\}" y) (match-string 0 y))))
                              "")
                    :progress (plist-get b :progress)
                    :last (or (plist-get b :last) 0)
                    :added (* 1000 (float-time (file-attribute-modification-time (file-attributes file))))
                    :note (or (and key (funcall has-note key) t)
                              (let ((hl (gethash (file-name-nondirectory file) hl)))
                                (and hl (reading-paired-note (boox--record (car hl))) t)))
                    :hl (gethash (file-name-nondirectory file) hl)
                    :topics topics)
              papers)))
    (dolist (p papers)                  ; what the chips and search go by
      (let* ((pr (plist-get p :progress)) (last (plist-get p :last))
             (hl (plist-get p :hl))
             (finished (and pr (>= pr 99))))
        (nconc p (list :groups (append (delq nil (list (cond (finished '(is . finished))
                                                             ((> last 0) '(is . reading))
                                                             (t '(is . unread)))
                                                       (and hl (> (cdr hl) 0) '(is . highlights))
                                                       (and (plist-get p :note) '(is . noted))
                                                       (and (< (- (float-time) (/ (plist-get p :added) 1000))
                                                               (* 30 86400))
                                                            '(is . new))))
                                       (mapcar (lambda (tp) (cons 'topic tp)) (plist-get p :topics)))
                       :text (boox--fold (string-join (list (plist-get p :title) (plist-get p :by)
                                                            (plist-get p :year) (or (plist-get p :key) "")
                                                            (or (plist-get p :authors) "")
                                                            (file-name-base (plist-get p :file))
                                                            (string-join (plist-get p :topics) " "))
                                                      " "))))))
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
  (let ((p (tabulated-list-get-id)))
    (cond (p
           (message "Opening %s" (plist-get p :title))
           (boox-open-book (plist-get p :file)))
          ((boox--chip-here))
          (t (boox--paper-here)))))

(defun boox-papers-open-koreader ()
  "Open the paper on this line in KOReader."
  (interactive)
  (let ((p (boox--paper-here)))
    (message "Opening %s in KOReader" (plist-get p :title))
    (boox-open-book (plist-get p :file) t)))

(defun boox--record (file)
  "The reading record (reading.el) in FILE."
  (seq-find (lambda (r) (equal (plist-get r :file) file)) (reading-records)))

(defun boox-papers-note ()
  "The note of the paper on this line, made (as papers.el makes them) if none,
and linked to the paper's reading record (time read, highlights) if it has one."
  (interactive)
  (let* ((p (boox--paper-here))
         (key (plist-get p :key))
         (r (and (plist-get p :hl) (boox--record (car (plist-get p :hl)))))
         (file (and key (or (papers--note-with-ref key)
                            (let ((f (papers--note-file key))) (and (file-exists-p f) f))))))
    (cond ((and key r)
           (find-file (reading-link-note
                       (or file (papers-write-note key (plist-get p :title) nil))
                       r)))
          (r (reading-note r))
          (file (find-file file))
          (key (papers-note key (citar-get-entry key)))
          (t (user-error "Not read yet, nor in the bibliography: SPC n r p adds it, with its note")))))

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
  "/" #'boox-list-search
  "C" #'boox-list-clear
  "g" #'revert-buffer)

(with-eval-after-load 'evil
  (evil-define-key* 'normal boox-papers-mode-map
    (kbd "RET") #'boox-papers-open
    "K" #'boox-papers-open-koreader
    "n" #'boox-papers-note
    "h" #'boox-papers-highlights
    "/" #'boox-list-search
    "C" #'boox-list-clear
    "gr" #'revert-buffer))

(define-derived-mode boox-papers-mode tabulated-list-mode "Papers"
  "The papers, last read first, with chips to narrow them.  Tap: the
title NeoReader, KO KOReader, note (or +, none yet) the note, the count
the highlights."
  (setq tabulated-list-format [("Read" 4 nil :right-align t) ("Title" 44 t) ("By" 14 t)
                               ("Year" 4 t) ("Last" 6 nil) ("Hl" 3 nil :right-align t)
                               ("" 2 nil) ("Note" 4 nil)]
        tabulated-list-padding 1
        boox--load #'boox--papers
        boox--entry #'boox--paper-entry
        boox--chips #'boox--papers-chips)
  (add-hook 'tabulated-list-revert-hook #'boox--reload nil t)
  (tabulated-list-init-header))

(defun boox--papers-chips (found)
  "The statuses; then the topics two papers or more share, most first."
  (let ((count (make-hash-table :test #'equal)))
    (dolist (p found)
      (dolist (tp (plist-get p :topics)) (puthash tp (1+ (gethash tp count 0)) count)))
    (let ((topics (seq-filter (lambda (tp) (or (>= (gethash tp count) 2)
                                               (equal boox--view (cons 'topic tp))))
                              (hash-table-keys count))))
      (list (boox--status-chips found nil)
            (cons "Topics" (mapcar (lambda (tp) (cons tp (cons 'topic tp)))
                                   (sort topics (lambda (a b) (> (gethash a count) (gethash b count))))))))))

(defun boox--paper-entry (p)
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
  (boox--list-open "*Papers*" #'boox-papers-mode)
  (message nil))

(provide 'boox)
;;; boox.el ends here
