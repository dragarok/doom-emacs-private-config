;;; reading.el --- Every book and paper read, with its notes, in one place -*- lexical-binding: t; -*-

;;; Commentary:
;; Reading on the BOOX keeps itself: Boox Bridge writes each book's
;; *reading record*, notes/highlights/hl_BOOK.org -- the time read (one CLOCK
;; line a sitting, from NeoReader's own statistics), how far in, when it was
;; started, last read and finished, and every highlight with its own ID.
;; The tablet is that file's only writer.
;;
;; Your thoughts stay in your own note for the book: a paper's note
;; (papers.el, ROAM_REFS @KEY) or a book's note (BR ..., :bookreview:).  This
;; file ties the two together, so one note leads to everything:
;;
;; - `reading-note': the note of a book, found or made, with a "Reading" line
;;   linking its record (and a "Pen notes" line linking its pen notes, when
;;   there are any).  Found by those links, else by the paper's file in the
;;   bibliography, else by title; asked once only when unsure.
;; - `reading-quote' (SPC n r q): in your note, one of the book's highlights
;;   as a quote, with a link to that very highlight.
;; - `reading-list' (SPC n r R): every book and paper read, the last read
;;   first: how far, time read, highlights, pen notes, and your note.
;; - `reading-day': what was read on a day, for the day's facts (day-log.el).

;;; Code:

(require 'subr-x)
(require 'seq)
(defvar org-roam-directory)
(declare-function org-roam-db-query "org-roam-db")
(declare-function org-roam-db-update-file "org-roam-db")
(declare-function org-id-new "org-id")
(declare-function papers--bib-files "papers")
(declare-function papers--note-with-ref "papers")
(declare-function papers-write-note "papers")
(declare-function papers--plain "papers")
(declare-function citar-get-entries "citar")
(declare-function citar-get-files "citar")
(declare-function citar-get-value "citar")
(declare-function boox-open-book "boox")

(defun reading--dir ()
  (expand-file-name "highlights" org-roam-directory))

;;;; The records (the tablet's)

(defvar reading--cache (make-hash-table :test #'equal)
  "A record file to (MTIME . RECORD).")

(defun reading--prop (name)
  "The value of property NAME in the drawer at point's heading, read with a regexp."
  (save-excursion
    (let ((end (save-excursion (if (re-search-forward "^:END:" nil t) (point) (point-max)))))
      (and (re-search-forward (format "^:%s:[ \t]+\\(.*\\)$" (regexp-quote name)) end t)
           (string-trim (match-string 1))))))

(defun reading--time (stamp)
  "An org timestamp's inside (\"2026-12-15 Tue 21:02\") as a time."
  (and stamp (string-match "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)\\(?: [^] >]+\\)?\\(?: \\([0-9]+:[0-9]+\\)\\)?" stamp)
       (date-to-time (concat (match-string 1 stamp) " " (or (match-string 2 stamp) "00:00") ":00"))))

(defun reading--parse (file)
  "The record in FILE: a plist :file :id :title :book :progress :started
:last :finished :minutes :highlights :clocks ((START . END) ...)."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let* ((id (reading--prop "ID"))
           (book (reading--prop "BOOK_FILE"))
           (title (progn (goto-char (point-min))
                         (and (re-search-forward "^#\\+TITLE:[ \t]*\\(?:Reading\\|Highlights\\):[ \t]*\\(.*\\)$" nil t)
                              (string-trim (match-string 1)))))
           ;; Old records (before BOOK_FILE): the book is the first link's.
           (book (or book
                     (progn (goto-char (point-min))
                            (and (re-search-forward "\\[\\[file:\\(?:\\.\\./\\)*\\([^]]+\\)\\]" nil t)
                                 (match-string 1)))))
           (reading (progn (goto-char (point-min)) (re-search-forward "^\\* Reading$" nil t)))
           (prop (lambda (name) (and reading (save-excursion (goto-char reading) (reading--prop name)))))
           (clocks nil))
      (when reading
        (goto-char reading)
        (let ((end (save-excursion (if (re-search-forward "^\\* " nil t) (point) (point-max)))))
          (while (re-search-forward "^CLOCK: \\[\\([^]]+\\)\\]--\\[\\([^]]+\\)\\]" end t)
            (let ((from (match-string 1)) (to (match-string 2))) ; reading--time uses the match data
              (push (cons (reading--time from) (reading--time to)) clocks)))))
      (list :file file :id id :title (or title (and book (file-name-base book)) (file-name-base file))
            :book book
            :progress (funcall prop "PROGRESS")
            :started (reading--time (funcall prop "STARTED"))
            :last (reading--time (funcall prop "LAST_READ"))
            :finished (reading--time (funcall prop "FINISHED"))
            :minutes (apply #'+ (mapcar (lambda (c) (/ (round (float-time (time-subtract (cdr c) (car c)))) 60))
                                        clocks))
            :highlights (or (let ((n (funcall prop "HIGHLIGHTS"))) (and n (string-to-number n)))
                            (progn (goto-char (point-min))
                                   (let ((n 0)) (while (re-search-forward "^\\*\\* " nil t) (setq n (1+ n))) n)))
            :clocks (nreverse clocks)))))

(defun reading-records ()
  "Every reading record, read again only when its file changed."
  (let ((dir (reading--dir)) out)
    (dolist (file (and (file-directory-p dir) (directory-files dir t "\\`hl_.*\\.org\\'")))
      (let ((mtime (file-attribute-modification-time (file-attributes file)))
            (hit (gethash file reading--cache)))
        (unless (and hit (equal (car hit) mtime))
          (setq hit (cons mtime (ignore-errors (reading--parse file))))
          (puthash file hit reading--cache))
        (when (cdr hit) (push (cdr hit) out))))
    out))

(defun reading-record-for-file (book-file)
  "The record of the book whose file is named like BOOK-FILE, or nil."
  (let ((name (file-name-nondirectory book-file)))
    (seq-find (lambda (r) (equal (file-name-nondirectory (or (plist-get r :book) "")) name))
              (reading-records))))

(defun reading--title (r)
  (plist-get r :title))

;;;; Your notes, and which one is a book's

(defun reading--names (s)
  "The ways the title or file name S may be written: lists of lower-case
words -- as it is, without an author before \" - \", and the part before a
subtitle."
  (let* ((s (downcase (or s "")))
         (s (replace-regexp-in-string "\\`\\(?:br\\|paper page\\|reading\\|highlights\\)[ \t]*[-:]?[ \t]+" "" s))
         ;; Zotero's file names: "Author et al. - 2024 - Title"
         (s (replace-regexp-in-string "\\`.*? - [0-9]\\{4\\} - " "" s))
         (s (replace-regexp-in-string "([^)]*)\\|\\[[^]]*\\]\\| - libgen\\.[a-z]+\\|z-library\\|\\.\\(?:pdf\\|epub\\)\\'" " " s))
         (words (lambda (x) (split-string x "[^[:alnum:]]+" t)))
         (no-author (and (string-match " - \\(.*\\)" s) (match-string 1 s)))
         (out nil))
    (dolist (v (list s no-author))
      (when v
        (push (funcall words v) out)
        (push (funcall words (car (split-string v ":\\|_ \\|  \\| - " t))) out)))
    (seq-uniq (delq nil out))))

(defun reading--same-title-p (a b)
  "Whether word lists A and B name the same book: one begins the other, and
the shorter has at least two words, or one long word."
  (let* ((short (if (<= (length a) (length b)) a b))
         (long (if (eq short a) b a)))
    (and (or (cdr short) (>= (length (car short)) 8))
         (equal short (seq-take long (length short))))))

(defun reading--titles-match-p (names title)
  "Whether any of NAMES (from `reading--names') is TITLE's."
  (let ((theirs (reading--names title)))
    (seq-some (lambda (a) (seq-some (lambda (b) (reading--same-title-p a b)) theirs)) names)))

(defun reading--your-notes ()
  "Your notes about books and papers: ((FILE TITLE ID) ...), from org-roam."
  (ignore-errors
    (require 'org-roam)
    (org-roam-db-query
     [:select :distinct [nodes:file nodes:title nodes:id] :from nodes
      :inner-join tags :on (= tags:node-id nodes:id)
      :where (and (= nodes:level 0) (in tags:tag ["paper" "bookreview"]))])))

(defun reading--linking-notes (id)
  "Your notes (paper or book notes) that link to ID."
  (ignore-errors
    (require 'org-roam)
    (mapcar #'car
            (org-roam-db-query
             [:select :distinct [nodes:file] :from links
              :inner-join nodes :on (= links:source nodes:id)
              :inner-join tags :on (= tags:node-id nodes:id)
              :where (and (= links:dest $s1) (= links:type "id")
                          (in tags:tag ["paper" "bookreview"]))]
             id))))

(defvar reading--bib-index nil "(BIB-MTIMES . HASH): a PDF's file name to its citekey.")

(defun reading--bib-key (book)
  "The citekey whose PDF is named like BOOK's file, or nil.  The
bibliography is read again only when one of its files changed."
  (when (and book (require 'citar nil t) (require 'papers nil t))
    (let ((stamp (mapcar (lambda (f) (file-attribute-modification-time (file-attributes f)))
                         (papers--bib-files))))
      (unless (equal (car reading--bib-index) stamp)
        (let ((map (make-hash-table :test #'equal)))
          (ignore-errors
            (let ((inhibit-message t) (message-log-max nil))
              (maphash (lambda (key files)
                         (dolist (f files) (puthash (file-name-nondirectory f) key map)))
                       (citar-get-files (hash-table-keys (citar-get-entries))))))
          (setq reading--bib-index (cons stamp map))))
      (gethash (file-name-nondirectory book) (cdr reading--bib-index)))))

(defun reading--guesses (r)
  "Your notes that may be R's, the likeliest first: ((FILE . WHY) ...).
WHY is `linked', `bib' (its file is that paper's) or `title'."
  (let* ((linked (mapcar (lambda (f) (cons f 'linked)) (reading--linking-notes (plist-get r :id))))
         (key (and (null linked) (reading--bib-key (plist-get r :book))))
         (bib (let ((f (and key (papers--note-with-ref key)))) (and f (list (cons f 'bib)))))
         (names (append (reading--names (reading--title r))
                        (reading--names (file-name-base (or (plist-get r :book) "")))))
         (titled (and (null linked) (null bib)
                      (delq nil (mapcar (lambda (n)
                                          (and (reading--titles-match-p names (nth 1 n))
                                               (cons (nth 0 n) 'title)))
                                        (reading--your-notes))))))
    (or linked bib (seq-uniq titled (lambda (a b) (equal (car a) (car b)))))))

(defun reading-paired-note (r)
  "R's note when it is certain which one it is (linked, the paper's, or the
only one with its title), else nil."
  (let ((gs (reading--guesses r)))
    (and gs (or (memq (cdar gs) '(linked bib)) (null (cdr gs))) (caar gs))))

;;;; Linking a note to its record

(defvar reading--pen-index nil "(DIRECTORY-MTIME . HASH): book file name to (FILE . ID).")

(defun reading--pen-index ()
  "The pen-notes files (notes/hw_*.org, written on the Mac) by the name of
the book they were written in."
  (let ((mtime (file-attribute-modification-time (file-attributes org-roam-directory))))
    (unless (equal (car reading--pen-index) mtime)
      (let ((map (make-hash-table :test #'equal)))
        (dolist (f (directory-files org-roam-directory t "\\`hw_.*\\.org\\'"))
          (with-temp-buffer
            (insert-file-contents f nil 0 3000)
            (let ((id (and (re-search-forward "^:ID:[ \t]+\\(\\S-+\\)" nil t) (match-string 1))))
              (goto-char (point-min))
              (while (and id (re-search-forward "\\[\\[file:\\([^]]+\\)\\]" nil t))
                (puthash (file-name-nondirectory (match-string 1)) (cons f id) map)))))
        (setq reading--pen-index (cons mtime map))))
    (cdr reading--pen-index)))

(defun reading--pen-note (r)
  "The pen notes written in R's book: (FILE . ID), or nil."
  (let ((name (file-name-nondirectory (or (plist-get r :book) ""))))
    (and (not (string-empty-p name)) (gethash name (reading--pen-index)))))

(defun reading--header-end ()
  "Point after a note's top drawer and #+ lines."
  (goto-char (point-min))
  (when (looking-at-p "[ \t]*:PROPERTIES:") (re-search-forward "^[ \t]*:END:[ \t]*\n" nil t))
  (while (looking-at-p "#\\+") (forward-line 1))
  (point))

(defun reading-link-note (note r)
  "Give NOTE (a file) the lines linking R's record and pen notes, if it
hasn't them yet; save it.  The lines go first in the note's list under its
title, so the note leads to everything."
  (let* ((pen (reading--pen-note r))
         (lines (with-current-buffer (find-file-noselect note)
                  (delq nil
                        (list (unless (save-excursion (goto-char (point-min))
                                                      (search-forward (concat "id:" (plist-get r :id)) nil t))
                                (format "- Reading :: [[id:%s][Reading: %s]]\n" (plist-get r :id) (reading--title r)))
                              (when (and pen (not (save-excursion (goto-char (point-min))
                                                                  (search-forward (concat "id:" (cdr pen)) nil t))))
                                (format "- Pen notes :: [[id:%s][the pen notes in it]]\n" (cdr pen))))))))
    (when lines
      (with-current-buffer (find-file-noselect note)
        (save-excursion
          (reading--header-end)
          (if (looking-at "\n- ") (forward-line 1) (insert "\n"))
          (apply #'insert lines)
          (unless (or (eobp) (looking-at-p "\n\\|- ")) (insert "\n")))
        (save-buffer)
        (when (fboundp 'org-roam-db-update-file)
          (ignore-errors (org-roam-db-update-file note)))))
    note))

(defun reading--new-note (r)
  "Make R's note: a paper's (papers.el) when its file is in the
bibliography, else a book's, BR TITLE with :bookreview: (as the others)."
  (let ((key (reading--bib-key (plist-get r :book))))
    (if key
        (papers-write-note key (papers--plain (or (citar-get-value "title" key) key)) nil)
      (let* ((title (reading--title r))
             (paper (string-match-p "/Papers/" (or (plist-get r :book) "")))
             (slug (replace-regexp-in-string "_+\\'" "" (truncate-string-to-width
                                                     (replace-regexp-in-string "[^a-z0-9]+" "_" (downcase title))
                                                     60)))
             (file (expand-file-name (concat (if paper "" "br_") slug ".org") org-roam-directory)))
        (unless (file-exists-p file)
          (require 'org-id)
          (with-temp-file file
            (insert ":PROPERTIES:\n"
                    (format ":ID:       %s\n" (org-id-new))
                    (format ":CREATED:  %s\n" (format-time-string "[%Y-%m-%d %a %H:%M]"))
                    ":END:\n"
                    (format "#+TITLE: %s%s\n" (if paper "" "BR ") title)
                    (format "#+FILETAGS: :%s:\n" (if paper "paper" "bookreview")))))
        file))))

;;;###autoload
(defun reading-note (r)
  "Open R's note (R: a record), linked to its record; made if there is none.
Asks which note only when that isn't certain, and once: after that the link
says."
  (interactive (list (reading--read-record)))
  (let* ((gs (reading--guesses r))
         (note (or (reading-paired-note r)
                   (let* ((new (format "A new note: %s" (reading--title r)))
                          (choices (append (mapcar (lambda (g) (cons (reading--note-title (car g)) (car g))) gs)
                                           (list (cons new 'new))
                                           (mapcar (lambda (n) (cons (nth 1 n) (nth 0 n))) (reading--your-notes))))
                          (pick (completing-read (format "The note for \"%s\": " (reading--title r))
                                                 (mapcar #'car choices) nil t nil nil
                                                 (if gs (caar choices) new)))
                          (it (cdr (assoc pick choices))))
                     (if (eq it 'new) (reading--new-note r) it)))))
    (find-file (reading-link-note note r))))

(defun reading--note-title (file)
  (with-temp-buffer
    (insert-file-contents file nil 0 2000)
    (if (re-search-forward "^#\\+title:[ \t]*\\(.*\\)$" nil t) (match-string 1) (file-name-base file))))

(defun reading--read-record ()
  (let* ((rs (sort (reading-records) #'reading--newer-p))
         (names (mapcar (lambda (r) (cons (reading--title r) r)) rs)))
    (cdr (assoc (completing-read "Book: " (mapcar #'car names) nil t) names))))

(defun reading--newer-p (a b)
  (time-less-p (or (plist-get b :last) (plist-get b :started) 0)
               (or (plist-get a :last) (plist-get a :started) 0)))

;;;; A highlight into your note

(defun reading--highlights (r)
  "R's highlights: plists :id :quote :page :tag :chapter."
  (with-temp-buffer
    (insert-file-contents (plist-get r :file))
    (goto-char (point-min))
    (let (out chapter)
      (while (re-search-forward "^\\(\\*\\*?\\) \\(.*\\)$" nil t)
        (if (equal (match-string 1) "*")
            (setq chapter (match-string 2))
          (let* ((head (match-string 2))
                 (tag (and (string-match ":\\([^: ]+\\):[ \t]*\\'" head) (match-string 1 head)))
                 (id (reading--prop "ID"))
                 (page (reading--prop "PAGE"))
                 (text (save-excursion
                         (let ((end (save-excursion (if (re-search-forward "^\\*" nil t) (point) (point-max)))))
                           (and (re-search-forward "^#\\+begin_quote\n\\(\\(?:.\\|\n\\)*?\\)\n#\\+end_quote" end t)
                                (match-string 1))))))
            (when id
              (push (list :id id :quote (or text head) :page page :tag tag :chapter chapter) out)))))
      (nreverse out))))

(defun reading--note-records ()
  "The records the note in this buffer links to."
  (let ((ids (save-excursion
               (goto-char (point-min))
               (let (ids) (while (re-search-forward "\\[\\[id:\\([^]]+\\)\\]" nil t) (push (match-string 1) ids)) ids))))
    (seq-filter (lambda (r) (member (plist-get r :id) ids)) (reading-records))))

;;;###autoload
(defun reading-quote ()
  "Put one of this book's highlights here as a quote, with a link to it.
This note's book is the record it links to; a note not linked yet is linked
first (asked which book)."
  (interactive)
  (let* ((rs (or (reading--note-records)
                 (let ((r (reading--read-record)))
                   (save-buffer)
                   (reading-link-note buffer-file-name r)
                   (revert-buffer t t t)
                   (list r))))
         (hs (apply #'append (mapcar #'reading--highlights rs)))
         (hs (or hs (user-error "No highlights in %s yet" (reading--title (car rs)))))
         (names (mapcar (lambda (h)
                          (cons (format "%s%s%s"
                                        (if (plist-get h :page) (format "p. %s  " (plist-get h :page)) "")
                                        (if (plist-get h :tag) (format "[%s]  " (plist-get h :tag)) "")
                                        (replace-regexp-in-string "\\s-+" " " (plist-get h :quote)))
                                h))
                        hs))
         (h (cdr (assoc (completing-read "Highlight: " (mapcar #'car names) nil t) names))))
    (unless (bolp) (insert "\n"))
    (insert "#+begin_quote\n" (plist-get h :quote) "\n#+end_quote\n"
            (format "[[id:%s][%s]]\n" (plist-get h :id)
                    (if (plist-get h :page) (format "p. %s" (plist-get h :page)) "the highlight")))))

;;;; Time read

(defun reading-day (date)
  "What was read on DATE (\"YYYY-MM-DD\"): ((TITLE . SECONDS) ...), most first."
  (let* ((start (date-to-time (concat date " 00:00:00")))
         (end (time-add start (* 24 3600)))
         out)
    (dolist (r (reading-records))
      (let ((secs 0))
        (dolist (c (plist-get r :clocks))
          (let ((s (if (time-less-p (car c) start) start (car c)))
                (e (if (time-less-p end (cdr c)) end (cdr c))))
            (when (time-less-p s e)
              (setq secs (+ secs (float-time (time-subtract e s)))))))
        (when (> secs 0) (push (cons (reading--title r) secs) out))))
    (sort out (lambda (a b) (> (cdr a) (cdr b))))))

(defun reading--minutes-since (r since)
  (/ (apply #'+ (mapcar (lambda (c) (if (time-less-p (car c) since) 0
                                       (float-time (time-subtract (cdr c) (car c)))))
                        (plist-get r :clocks)))
     60))

(defun reading--hm (minutes)
  (let ((m (round minutes)))
    (cond ((<= m 0) "")
          ((< m 60) (format "%dm" m))
          (t (format "%d:%02d" (/ m 60) (% m 60))))))

;;;; The list

(defvar-keymap reading-list-mode-map
  :parent tabulated-list-mode-map
  "RET" #'reading-list-note
  "h" #'reading-list-record
  "p" #'reading-list-pen
  "o" #'reading-list-open
  "g" #'revert-buffer)

(with-eval-after-load 'evil
  (evil-define-key* 'normal reading-list-mode-map
    (kbd "RET") #'reading-list-note
    "h" #'reading-list-record
    "p" #'reading-list-pen
    "o" #'reading-list-open
    "gr" #'revert-buffer))

(defun reading--here ()
  (or (tabulated-list-get-id) (user-error "No book on this line")))

(defun reading-list-note ()
  "Your note of the book on this line (made, and linked, if none)."
  (interactive)
  (reading-note (reading--here)))

(defun reading-list-record ()
  "The book's reading record: its time, its highlights."
  (interactive)
  (find-file (plist-get (reading--here) :file)))

(defun reading-list-pen ()
  "The pen notes written in the book."
  (interactive)
  (find-file (car (or (reading--pen-note (reading--here)) (user-error "No pen notes in this book")))))

(defun reading-list-open ()
  "Open the book: in NeoReader on the BOOX, where it was left."
  (interactive)
  (let ((book (plist-get (reading--here) :book)))
    (cond ((and (bound-and-true-p IS-ONYX) book)
           (require 'boox)
           (boox-open-book (expand-file-name book "/sdcard/")))
          ((and book (file-exists-p (expand-file-name book "~/"))) (find-file (expand-file-name book "~/")))
          (t (user-error "The book isn't on this device")))))

(defun reading--button (command)
  (lambda (button) (goto-char (button-start button)) (funcall command)))

(define-derived-mode reading-list-mode tabulated-list-mode "Reading"
  "Every book and paper read, the last read first.  Tap the title: your
note (made and linked if none); the highlights count: the record; pen: the
pen notes; o: open the book."
  (setq tabulated-list-format [("Read" 4 nil :right-align t) ("Title" 46 t) ("Time" 6 nil :right-align t)
                               ("Last" 6 nil) ("Hl" 4 nil :right-align t) ("Pen" 3 nil) ("Note" 4 nil)]
        tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'reading--list-refresh nil t)
  (tabulated-list-init-header))

(defun reading--list-refresh ()
  (let* ((rs (sort (reading-records) #'reading--newer-p))
         (now (decode-time))
         (week (time-subtract (current-time) (* 7 24 3600)))
         (month (encode-time (list 0 0 0 1 (decoded-time-month now) (decoded-time-year now))))
         (sum (lambda (since) (apply #'+ (mapcar (lambda (r) (reading--minutes-since r since)) rs))))
         (notes (make-hash-table :test #'equal)))
    (setq header-line-format
          (format " Read in the last 7 days %s · this month %s · in all %s · %d books"
                  (reading--hm (funcall sum week)) (reading--hm (funcall sum month))
                  (reading--hm (apply #'+ (mapcar (lambda (r) (plist-get r :minutes)) rs)))
                  (length rs)))
    ;; Which have a note: one query for all of them.
    (dolist (row (ignore-errors
                   (org-roam-db-query
                    [:select :distinct [links:dest] :from links
                     :inner-join tags :on (= tags:node-id links:source)
                     :where (and (= links:type "id") (in tags:tag ["paper" "bookreview"]))])))
      (puthash (car row) t notes))
    (setq tabulated-list-entries
          (mapcar (lambda (r)
                    (let ((last (or (plist-get r :last) (plist-get r :started))))
                      (list r (vector
                               (cond ((plist-get r :finished) "done")
                                     ((plist-get r :progress)) (t ""))
                               (list (reading--title r) 'action (reading--button #'reading-list-note)
                                     'follow-link t 'face 'default 'help-echo nil)
                               (reading--hm (plist-get r :minutes))
                               (if last (format-time-string "%b %d" last) "")
                               (if (> (or (plist-get r :highlights) 0) 0)
                                   (list (number-to-string (plist-get r :highlights))
                                         'action (reading--button #'reading-list-record)
                                         'follow-link t 'help-echo nil)
                                 (list "·" 'action (reading--button #'reading-list-record)
                                       'follow-link t 'help-echo nil))
                               (if (reading--pen-note r)
                                   (list "pen" 'action (reading--button #'reading-list-pen)
                                         'follow-link t 'help-echo nil)
                                 "")
                               (list (if (gethash (plist-get r :id) notes) "note" "+")
                                     'action (reading--button #'reading-list-note)
                                     'follow-link t 'help-echo nil)))))
                  rs))))

;;;###autoload
(defun reading-list ()
  "Every book and paper read, the last read first, with your notes."
  (interactive)
  (with-current-buffer (get-buffer-create "*Reading*")
    (reading-list-mode)
    (reading--list-refresh)
    (tabulated-list-print)
    (goto-char (point-min))
    (pop-to-buffer-same-window (current-buffer))))

(provide 'reading)
;;; reading.el ends here
