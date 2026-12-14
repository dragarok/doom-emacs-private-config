;;; notable.el --- Handwritten Notable pages in org notes -*- lexical-binding: t; -*-

;;; Commentary:
;; Notable (com.ethran.notable, upstream 0.2.8) on the BOOX keeps its pages in
;; a SQLite database, which Syncthing brings to the Mac (~/Notes/notabledb).
;; Emacs reads a private copy of it, never the file Notable or Syncthing writes.
;;
;; SPC n h h  `notable-handwrite'
;;   On the BOOX: Notable opens; write, come back to Emacs, and links to the
;;   pages you wrote go where point was.  Elsewhere: as SPC n h l.
;; SPC n h l  `notable-insert-link'
;;   Link a page, a sitting (pages of one notebook written one after another,
;;   say in a meeting) or a whole notebook, newest first.  On the Mac each page
;;   comes with its picture and first lines; a page not read yet is read in
;;   the background (notable-twins.py, that notebook only) and they follow.
;;
;; Links are Notable's own, as its "Copy link" makes them: notable://page/ID
;; and notable://book/ID.  On the BOOX they open Notable there; elsewhere they
;; go to the page's heading in notes/hw_*.org, whose ID is the page's.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ol)

(defvar IS-ANDROID (eq system-type 'android))
(defvar IS-ONYX (and IS-ANDROID (boundp 'android-build-fingerprint)
                     (string-prefix-p "ONYX" android-build-fingerprint)))

(defgroup notable nil "Notable's handwritten pages in org notes." :group 'org)

(defcustom notable-database
  (if IS-ANDROID "/sdcard/Documents/notabledb/app_database"
    (expand-file-name "~/Notes/notabledb/app_database"))
  "Notable's database: on the BOOX its own, on the Mac Syncthing's copy."
  :type 'file)

(defcustom notable-excerpts (not IS-ANDROID)
  "Whether a linked page brings its picture and first lines."
  :type 'boolean)

(defcustom notable-excerpt-lines 4
  "Lines of a page's text shown under its link."
  :type 'integer)

(defcustom notable-sitting-gap 30
  "Minutes between two pages of one sitting, at most."
  :type 'integer)

(defcustom notable-twins-script
  (expand-file-name "~/.doom.d/handwriting/notable-twins.py")
  "Reads pages into notes/hw_*.org (on the Mac)."
  :type 'file)

(defvar org-directory)
(declare-function android-browse-url "androidfns.c")

(defconst notable--package "com.ethran.notable")
(defconst notable--uuid "[0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{12\\}")

(defun notable--now-ms () (truncate (* 1000 (float-time))))

;;;; The database

(defvar notable--cache nil "(STAMP . PAGES) from the last read of the database.")

(defun notable--stamp ()
  (mapcar (lambda (suffix)
            (let ((f (concat notable-database suffix)))
              (and (file-exists-p f) (file-attribute-modification-time (file-attributes f)))))
          '("" "-wal")))

(defun notable--with-copy (fn)
  "Call FN with a private copy of Notable's database open."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (user-error "This Emacs has no SQLite"))
  (unless (file-exists-p notable-database)
    (user-error "No Notable database at %s" notable-database))
  (let ((dir (make-temp-file "notable-" t)))
    (unwind-protect
        (let ((copy (expand-file-name "app_database" dir)))
          (copy-file notable-database copy t)
          (when (file-exists-p (concat notable-database "-wal"))   ; the latest writes
            (copy-file (concat notable-database "-wal") (concat copy "-wal") t))
          (let ((db (sqlite-open copy)))
            (unwind-protect (funcall fn db) (sqlite-close db))))
      (delete-directory dir t))))

(defun notable--pages ()
  "Pages with ink, newest first.  Each a plist: :id, :book (its id), :title
(the notebook's, nil for a quick page), :n (page number), :first and :last
\(when it was first and last written in, ms)."
  (let ((stamp (notable--stamp)))
    (if (equal stamp (car notable--cache))
        (cdr notable--cache)
      (let ((pages
             (notable--with-copy
              (lambda (db)
                (let ((books (make-hash-table :test #'equal)))
                  (dolist (row (sqlite-select db "SELECT id, title, pageIds FROM Notebook"))
                    (puthash (nth 0 row)
                             (cons (nth 1 row)
                                   (append (ignore-errors (json-parse-string (nth 2 row))) nil))
                             books))
                  (mapcar
                   (lambda (row)
                     (pcase-let* ((`(,id ,book ,first ,last) row)
                                  (`(,title . ,ids) (and book (gethash book books))))
                       (list :id id :book book :title title
                             :n (let ((i (cl-position id ids :test #'equal))) (and i (1+ i)))
                             :first first :last last)))
                   (sqlite-select db "SELECT p.id, p.notebookId, min(s.createdAt), max(s.updatedAt)
                                      FROM Page p JOIN Stroke s ON s.pageId = p.id
                                      GROUP BY p.id ORDER BY max(s.updatedAt) DESC")))))))
        (setq notable--cache (cons stamp pages))
        pages))))

(defun notable--label (page)
  "What Notable's own \"Copy link\" calls PAGE."
  (if (plist-get page :title)
      (format "%s, p. %s" (plist-get page :title) (or (plist-get page :n) "?"))
    (format "Quick page of %s" (format-time-string "%b %-d" (/ (plist-get page :first) 1000.0)))))

(defun notable--in-order (pages)
  (sort (copy-sequence pages)
        (lambda (a b)
          (let ((ta (or (plist-get a :title) "")) (tb (or (plist-get b :title) "")))
            (if (equal ta tb)
                (< (or (plist-get a :n) (plist-get a :first)) (or (plist-get b :n) (plist-get b :first)))
              (string< ta tb))))))

(defun notable--sittings (pages)
  "Runs of two or more pages of one notebook written one after another,
no more than `notable-sitting-gap' minutes apart."
  (let ((gap (* 60000 notable-sitting-gap)) out)
    (dolist (group (seq-group-by (lambda (p) (plist-get p :book)) pages))
      (when (car group)
        (let (run end)
          (dolist (p (sort (copy-sequence (cdr group))
                           (lambda (a b) (< (plist-get a :first) (plist-get b :first)))))
            (if (and run (<= (plist-get p :first) (+ end gap)))
                (progn (push p run) (setq end (max end (plist-get p :last))))
              (when (cdr run) (push (nreverse run) out))
              (setq run (list p) end (plist-get p :last))))
          (when (cdr run) (push (nreverse run) out)))))
    out))

;;;; The pages' twins in org (written by notable-twins.py)

(defun notable--notes-dir ()
  (or (bound-and-true-p org-roam-directory) (expand-file-name "notes" org-directory)))

(defun notable--twins ()
  "Page and notebook id -> plist :file :pos :title :picture :text.
Read from notes/hw_*.org."
  (let ((twins (make-hash-table :test #'equal)))
    (dolist (file (directory-files (notable--notes-dir) t "\\`hw_.*\\.org\\'"))
      (unless (string-match-p "sync-conflict" file)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (while (re-search-forward (concat "^:ID:[ \t]+\\(" notable--uuid "\\)[ \t]*$") nil t)
            (let* ((id (match-string 1))
                   (heading (save-excursion
                              (and (re-search-backward "^\\*+ \\(.*?\\)\\(?:[ \t]+:[[:alnum:]_@#%:]+:\\)?[ \t]*$" nil t)
                                   (cons (point) (match-string 1)))))
                   (start (if heading (car heading) (point-min)))
                   (end (save-excursion (if (re-search-forward "^\\* " nil t) (match-beginning 0) (point-max))))
                   (title (or (cdr heading)
                              (save-excursion (goto-char (point-min))
                                              (and (re-search-forward "^#\\+title:[ \t]*\\(.*\\)$" nil t)
                                                   (match-string 1))))))
              (save-excursion
                (puthash id
                         (list :file file :pos start :title title
                               :picture (and heading
                                             (re-search-forward "\\[\\[file:\\([^]]+\\.\\(?:png\\|jpe?g\\)\\)\\]\\]" end t)
                                             (expand-file-name (match-string 1) (file-name-directory file)))
                               :text (progn (goto-char start)
                                            (and heading
                                                 (re-search-forward "^#\\+begin_transcript\n\\(\\(?:.*\n\\)*?\\)#\\+end_transcript" end t)
                                                 (string-trim (match-string 1)))))
                         twins)))))))
    twins))

;;;; Inserting links

(defvar notable--awaiting nil "(PAGE MARKER) whose pages are being read, to get their excerpt.")
(defvar notable--reading nil "The notable-twins process, while one runs.")

(defun notable--excerpt (twin)
  "TWIN's picture and first lines, as org, relative to this buffer's file."
  (let* ((lines (seq-take (seq-remove #'string-blank-p (split-string (or (plist-get twin :text) "") "\n"))
                          notable-excerpt-lines))
         (picture (plist-get twin :picture)))
    (concat (and picture (file-exists-p picture) (format "[[file:%s]]\n" (file-relative-name picture)))
            (and lines (format "#+begin_quote\n%s\n#+end_quote\n" (string-join lines "\n"))))))

(defun notable--insert (pages)
  "Links to PAGES at point.
One page without excerpts goes inline; else a line each."
  (let ((twins (and notable-excerpts (notable--twins)))
        (inline (and (null (cdr pages)) (not notable-excerpts))))
    (dolist (p pages)
      (unless (or inline (bolp)) (insert "\n"))
      (insert (format "[[notable://page/%s][%s]]" (plist-get p :id) (notable--label p)))
      (unless inline (insert "\n"))
      (when notable-excerpts
        (if-let* ((twin (gethash (plist-get p :id) twins)))
            (insert (notable--excerpt twin))
          (notable--read-later p (copy-marker (point))))))))

(defun notable--candidates ()
  "Choices for `notable-insert-link': (LABEL . PAGES-OR-NOTEBOOK)."
  (let* ((pages (notable--pages))
         (twins (notable--twins))
         (stamp (lambda (ms) (format-time-string "%b %d %H:%M" (/ ms 1000.0))))
         (items
          (append
           (mapcar (lambda (p)
                     (let ((twin (gethash (plist-get p :id) twins)))
                       (list (plist-get p :last)
                             (format "%s  %s%s" (funcall stamp (plist-get p :last)) (notable--label p)
                                     (if twin (format "  · %s" (plist-get twin :title)) ""))
                             (list p))))
                   pages)
           (mapcar (lambda (run)
                     (let ((last (apply #'max (mapcar (lambda (p) (plist-get p :last)) run))))
                       (let ((ns (delq nil (mapcar (lambda (p) (plist-get p :n)) run))))
                         (list last
                               (format "%s  %s, pp. %s–%s: %d pages written together from %s"
                                       (funcall stamp last) (plist-get (car run) :title)
                                       (if ns (apply #'min ns) "?") (if ns (apply #'max ns) "?") (length run)
                                       (format-time-string "%H:%M" (/ (plist-get (car run) :first) 1000.0)))
                               run))))
                   (notable--sittings pages))))
         (books (seq-uniq (delq nil (mapcar (lambda (p) (and (plist-get p :book)
                                                             (cons (plist-get p :book) (plist-get p :title))))
                                            pages)))))
    (append (mapcar #'cdr (sort items (lambda (a b) (> (car a) (car b)))))
            (mapcar (lambda (b) (list (format "Notebook  %s" (cdr b)) b)) books))))

;;;###autoload
(defun notable-insert-link ()
  "Link a Notable page, a sitting's pages or a notebook here, newest first."
  (interactive)
  (let* ((choices (notable--candidates))
         (pick (completing-read
                "Link to Notable: "
                (lambda (s pred action)
                  (if (eq action 'metadata)
                      '(metadata (display-sort-function . identity))
                    (complete-with-action action choices s pred)))
                nil t))
         (what (cadr (assoc pick choices))))
    (cond ((and (consp what) (stringp (car what)))       ; a notebook
           (insert (format "[[notable://book/%s][%s]]" (car what) (cdr what))))
          (what (notable--insert (notable--in-order what))))))

;;;; Excerpts that come once a page is read (Mac)

(defun notable--read-later (page marker)
  (push (list page marker) notable--awaiting)
  (notable--read-next))

(defun notable--read-next ()
  (unless (process-live-p notable--reading)
    (when-let* ((page (car (car (last notable--awaiting)))))
      (let ((book (or (plist-get page :title) "Quick pages")))
        (setq notable--reading
              (make-process :name "notable-twins" :buffer " *notable-twins*"
                            :command (list notable-twins-script "--only" book "--no-books")
                            :sentinel #'notable--read-done))
        (process-put notable--reading 'book book)
        (process-put notable--reading 'pages (mapcar (lambda (w) (plist-get (car w) :id)) notable--awaiting))
        (message "Reading the new pages of %s, about 50 s each; their text follows the links" book)))))

(defun notable--read-done (proc _event)
  (unless (process-live-p proc)
    (let ((twins (notable--twins))
          (book (process-get proc 'book))
          (asked (process-get proc 'pages))
          (missed 0))
      (setq notable--awaiting
            (cl-remove-if
             (lambda (w)
               (pcase-let ((`(,page ,marker) w))
                 (let ((twin (gethash (plist-get page :id) twins)))
                   (cond (twin
                          (when (buffer-live-p (marker-buffer marker))
                            (with-current-buffer (marker-buffer marker)
                              (save-excursion (goto-char marker) (insert (notable--excerpt twin)))))
                          t)
                         ((and (member (plist-get page :id) asked)
                               (equal (or (plist-get page :title) "Quick pages") book))
                          (cl-incf missed) t)))))
             notable--awaiting))
      (when (> missed 0)
        (message "notable: %d page(s) of %s could not be read now; see buffer \" *notable-twins*\"" missed book))
      (notable--read-next))))

;;;; Writing by hand from Emacs (BOOX)

(defvar notable--writing nil "Plist :marker :since :away while Notable is open from `notable-handwrite'.")

(defun notable--open (&optional url)
  "Bring Notable up, at URL (a notable:// link) if given."
  (if url
      (android-browse-url url)
    (call-process "am" nil 0 nil "start" "-a" "android.intent.action.MAIN"
                  "-c" "android.intent.category.LAUNCHER" "-n" (concat notable--package "/.MainActivity"))))

;;;###autoload
(defun notable-handwrite ()
  "On the BOOX, write in Notable; the pages you wrote get linked here.
They are linked once you are back in Emacs.
Elsewhere, link pages already written (`notable-insert-link')."
  (interactive)
  (if (not IS-ONYX)
      (call-interactively #'notable-insert-link)
    (setq notable--writing (list :marker (point-marker) :since (- (notable--now-ms) 2000)))
    (add-function :after after-focus-change-function #'notable--focus-changed)
    (notable--open)))

(defun notable--focus-changed ()
  (when notable--writing
    (if (not (frame-focus-state))
        (setq notable--writing (plist-put notable--writing :away t))
      (when (plist-get notable--writing :away)
        (let ((w notable--writing))
          (setq notable--writing nil)
          (remove-function after-focus-change-function #'notable--focus-changed)
          (run-at-time 1 nil #'notable--link-written w))))))

(defun notable--link-written (w &optional again)
  "Link the pages written since W was started, where it was started."
  (let* ((since (plist-get w :since))
         (marker (plist-get w :marker))
         (pages (seq-filter (lambda (p) (>= (plist-get p :last) since)) (notable--pages))))
    (cond ((not (buffer-live-p (marker-buffer marker))))
          (pages
           (with-current-buffer (marker-buffer marker)
             (goto-char marker)
             (notable--insert (notable--in-order pages)))
           (message "Linked %d page(s) from Notable" (length pages)))
          ((not again) (run-at-time 3 nil #'notable--link-written w t))   ; Notable may still be saving
          (t (message "Nothing new written in Notable")))))

;;;; Following links

(defun notable--follow (path _arg)
  "Open notable:PATH: in Notable on the BOOX, elsewhere at its heading in org."
  (unless (string-match (concat "\\`/*\\(page\\|book\\)[-/]\\(" notable--uuid "\\)") path)
    (user-error "Not a Notable link: notable:%s" path))
  (let ((kind (match-string 1 path)) (id (match-string 2 path)))
    (if IS-ONYX
        (notable--open (format "notable://%s/%s" kind id))
      (let ((twin (gethash id (notable--twins))))
        (unless twin
          (user-error "That %s hasn't been read into your notes yet" kind))
        (find-file (plist-get twin :file))
        (goto-char (plist-get twin :pos))
        (when (derived-mode-p 'org-mode)
          (if (fboundp 'org-fold-show-context) (org-fold-show-context) (org-show-context)))))))

(org-link-set-parameters "notable" :follow #'notable--follow)

(provide 'notable)
;;; notable.el ends here
