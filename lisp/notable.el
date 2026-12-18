;;; notable.el --- Handwritten Notable pages in org notes -*- lexical-binding: t; -*-

;;; Commentary:
;; Notable (com.ethran.notable, upstream 0.2.8) on the BOOX keeps its pages in
;; a SQLite database, which Syncthing brings to the Mac (~/Notes/notabledb).
;; Emacs reads a private copy of it, never the file Notable or Syncthing writes.
;;
;; SPC n h h  `notable-handwrite'
;;   On the BOOX: Notable opens; write, come back to Emacs, and the pages
;;   you wrote go where point was, each showing its ink (drawn from
;;   Notable's strokes; tap it to open the page).  Elsewhere: as SPC n h l.
;;   Notable does the pen, so writing works as it does there: Emacs never
;;   sees a pen event.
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

(defvar notable--db nil
  "(STAMP DIR DB): the private copy of the database now open, and when
Notable had last written it.")

(defun notable--db-close ()
  (when notable--db
    (ignore-errors (sqlite-close (nth 2 notable--db)))
    (ignore-errors (delete-directory (nth 1 notable--db) t))
    (setq notable--db nil)))

(add-hook 'kill-emacs-hook #'notable--db-close)

(defun notable--with-copy (fn)
  "Call FN with a private copy of Notable's database open.
The copy is kept, and made again only once Notable has written since."
  (unless (and (fboundp 'sqlite-available-p) (sqlite-available-p))
    (user-error "This Emacs has no SQLite"))
  (unless (file-exists-p notable-database)
    (user-error "No Notable database at %s" notable-database))
  (let ((stamp (notable--stamp)))
    (unless (equal stamp (car notable--db))
      (notable--db-close)
      (let* ((dir (make-temp-file "notable-" t))
             (copy (expand-file-name "app_database" dir)))
        (copy-file notable-database copy t)
        (when (file-exists-p (concat notable-database "-wal"))   ; the latest writes
          (copy-file (concat notable-database "-wal") (concat copy "-wal") t))
        (setq notable--db (list stamp dir (sqlite-open copy)))))
    (funcall fn (nth 2 notable--db))))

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

;;;; A page's ink, drawn in the note
;;
;; A link to a page with no description, [[notable://page/ID]], shows the
;; page's ink in its place: Org's link previews (as for pictures) call
;; `notable--preview'.  The ink is drawn from Notable's own strokes, as
;; notable-twins.py draws them, cropped to the writing.  Wherever there is
;; no database the link stays a link.

(defcustom notable-pictures t
  "Whether a page linked from the BOOX shows its ink in the note."
  :type 'boolean)

(defconst notable--margin 30 "White kept around the writing, in page pixels.")

(defun notable--int (s i)
  "The little-endian 32-bit integer at I in the unibyte string S."
  (logior (aref s i) (ash (aref s (+ i 1)) 8) (ash (aref s (+ i 2)) 16) (ash (aref s (+ i 3)) 24)))

(defun notable--lz4 (src i size)
  "The SIZE bytes of the raw LZ4 block in SRC from I."
  (let ((out (make-string size 0)) (o 0) (n (length src)))
    (while (< i n)
      (let* ((token (aref src i)) (lit (ash token -4)) b)
        (setq i (1+ i))
        (when (= lit 15)
          (while (progn (setq b (aref src i) i (1+ i) lit (+ lit b)) (= b 255))))
        (dotimes (k lit) (aset out (+ o k) (aref src (+ i k))))
        (setq o (+ o lit) i (+ i lit))
        (when (< i n)
          (let ((from (- o (logior (aref src i) (ash (aref src (1+ i)) 8))))
                (len (logand token 15)))
            (setq i (+ i 2))
            (when (= len 15)
              (while (progn (setq b (aref src i) i (1+ i) len (+ len b)) (= b 255))))
            (setq len (+ len 4))
            (dotimes (k len) (aset out (+ o k) (aref out (+ from k))))   ; may overlap itself
            (setq o (+ o len))))))
    (unless (= o size) (error "LZ4: %d bytes, expected %d" o size))
    out))

(defun notable--polyline (s from to)
  "The numbers S holds between FROM and TO, as Notable's EncodePolyline.kt
writes them (Google's polyline encoding, two decimals)."
  (let ((cur 0) (acc 0) (shift 0) out)
    (while (< from to)
      (let ((v (- (aref s from) 63)))
        (setq acc (logior acc (ash (logand v 31) shift)) shift (+ shift 5) from (1+ from))
        (when (zerop (logand v 32))
          (setq cur (+ cur (if (zerop (logand acc 1)) (ash acc -1) (lognot (ash acc -1)))))
          (push (/ cur 100.0) out)
          (setq acc 0 shift 0))))
    (nreverse out)))

(defun notable--points (blob)
  "The points of one stroke, ((X . Y) ...), from its BLOB.
Format: Notable's StrokePointConverter.kt, versions 1 and 2 (2 only
stores pressure differently, which isn't drawn)."
  (unless (and (> (length blob) 9) (= (aref blob 0) ?S) (= (aref blob 1) ?B) (<= (aref blob 2) 2))
    (error "Not a stroke Emacs can read"))
  (let* ((body (pcase (aref blob 8)
                 (0 (substring blob 9))
                 (1 (notable--lz4 blob 13 (notable--int blob 9)))
                 (c (error "Unknown compression %d" c))))
         (nx (notable--int body 0))
         (ny (notable--int body (+ 4 nx))))
    (cl-mapcar #'cons
               (notable--polyline body 4 (+ 4 nx))
               (notable--polyline body (+ 8 nx) (+ 8 nx ny)))))

(defun notable--colour (argb)
  (format "#%06x" (logand argb #xffffff)))

(defun notable--draw (strokes)
  "STROKES, each (PEN SIZE COLOUR POINTS), cropped to them: (BOX . BODY),
BOX the page area drawn (X Y W H) and BODY the SVG inside <svg>."
  (let ((x0 most-positive-fixnum) (y0 most-positive-fixnum) (x1 0) (y1 0))
    (dolist (s strokes)
      (dolist (p (nth 3 s))
        (setq x0 (min x0 (car p)) y0 (min y0 (cdr p)) x1 (max x1 (car p)) y1 (max y1 (cdr p)))))
    (setq x0 (- x0 notable--margin) y0 (- y0 notable--margin)
          x1 (+ x1 notable--margin) y1 (+ y1 notable--margin))
    (with-temp-buffer
      (insert (format "<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"white\"/>"
                      x0 y0 (- x1 x0) (- y1 y0))
              "<g fill=\"none\" stroke-linecap=\"round\" stroke-linejoin=\"round\">")
      ;; Highlighter first and see-through, the pens over it.
      (dolist (marker '(t nil))
        (dolist (s strokes)
          (pcase-let ((`(,pen ,size ,colour ,points) s))
            (when (eq marker (equal pen "MARKER"))
              (insert (format "<polyline stroke=\"%s\" stroke-width=\"%.1f\"%s points=\""
                              (notable--colour colour) (* size (if marker 1.0 0.6))
                              (if marker " stroke-opacity=\"0.35\"" "")))
              ;; Whole pixels, each once: the pen reports many points per pixel.
              (let (lx ly (n 0))
                (dolist (p points)
                  (let ((x (round (car p))) (y (round (cdr p))))
                    (unless (and (eql x lx) (eql y ly))
                      (insert (number-to-string x) "," (number-to-string y) " ")
                      (setq lx x ly y n (1+ n)))))
                (when (= n 1) (insert (number-to-string lx) "," (number-to-string ly))))
              (insert "\"/>")))))
      (insert "</g>")
      (cons (list x0 y0 (- x1 x0) (- y1 y0)) (buffer-string)))))

(defun notable--svg (drawing width)
  "DRAWING from `notable--draw' as SVG text, WIDTH pixels wide at most."
  (pcase-let* ((`((,x ,y ,w ,h) . ,body) drawing)
               (k (min 1.0 (/ (float width) w))))
    (concat (format "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"%d\" height=\"%d\" viewBox=\"%.1f %.1f %.1f %.1f\">"
                    (round (* k w)) (round (* k h)) x y w h)
            body "</svg>")))

;; A page is drawn once and kept, in memory and on disk, until its strokes
;; change: decoding them is the slow part (a dense page holds 60,000 points,
;; seconds of Elisp on the BOOX).

(defvar notable--drawings (make-hash-table :test #'equal)
  "Page id -> (KEY . DRAWING), DRAWING nil for a page with no ink.")

(defun notable--drawings-dir ()
  (expand-file-name "notable-ink/" (if (boundp 'doom-cache-dir) doom-cache-dir user-emacs-directory)))

(defun notable--page-key (db id)
  "What changes when page ID's strokes do: their count and last change."
  (mapconcat (lambda (v) (format "%s" v))
             (car (sqlite-select db "SELECT count(*), max(updatedAt) FROM Stroke WHERE pageId = ?" (list id)))
             "-"))

(defun notable--drawing (id)
  "Page ID's ink from `notable--draw', or nil if it has none."
  (notable--with-copy
   (lambda (db)
     (let ((key (notable--page-key db id))
           (file (expand-file-name (concat id ".svgpart") (notable--drawings-dir))))
       (cdr
        (or (let ((old (gethash id notable--drawings))) (and (equal key (car old)) old))
            (puthash id (cons key (or (notable--drawing-read file key)
                                      (notable--drawing-make db id key file)))
                     notable--drawings)))))))

(defun notable--drawing-read (file key)
  "The drawing kept in FILE if it was made for KEY."
  (when (file-exists-p file)
    (with-temp-buffer
      (insert-file-contents file)
      (let ((head (split-string (buffer-substring 1 (line-end-position)))))
        (when (equal (car head) key)
          (cons (mapcar #'string-to-number (cdr head))
                (buffer-substring (min (point-max) (1+ (line-end-position))) (point-max))))))))

(defun notable--drawing-make (db id key file)
  "Draw page ID from its strokes in DB; kept in FILE under KEY."
  (let* ((strokes (delq nil
                        (mapcar (lambda (row)
                                  (when-let* ((points (ignore-errors (notable--points (nth 3 row)))))
                                    (list (nth 0 row) (nth 1 row) (nth 2 row) points)))
                                (sqlite-select db "SELECT pen, size, color, points FROM Stroke
                                                   WHERE pageId = ? ORDER BY createdAt"
                                               (list id)))))
         (drawing (and strokes (notable--draw strokes))))
    (when drawing
      (make-directory (file-name-directory file) t)
      (with-temp-file file
        (insert key " " (mapconcat (lambda (v) (format "%.1f" v)) (car drawing) " ") "\n"
                (cdr drawing))))
    drawing))

(defun notable--image (id width)
  "Page ID's ink as an image WIDTH pixels wide at most; nil if it has none."
  (when-let* ((drawing (notable--drawing id)))
    ;; At 1:1: Emacs would otherwise scale it up (by 1.5 on the BOOX).
    (create-image (notable--svg drawing width) 'svg t :scale 1.0 :ascent 'center)))

(defun notable--preview (ov path _link)
  "Show the ink of the page PATH names on OV; nil if it can't be shown here."
  (when (and (display-graphic-p)
             (string-match (concat "\\`/*page[-/]\\(" notable--uuid "\\)") path))
    (let* ((id (match-string 1 path))
           (win (get-buffer-window (current-buffer) t))
           (width (- (if win (window-body-width win t) (frame-text-width)) 40))
           (image (ignore-errors (notable--image id width))))
      (when image
        (overlay-put ov 'display image)
        (overlay-put ov 'face 'default)
        (overlay-put ov 'notable-page id)
        t))))

(defun notable--redraw-pictures ()
  "Draw again the pages shown in visible buffers: Notable may have changed them."
  (dolist (buf (seq-uniq (mapcar #'window-buffer (window-list-1 nil nil t))))
    (with-current-buffer buf
      (dolist (ov (overlays-in (point-min) (point-max)))
        (when-let* ((id (overlay-get ov 'notable-page))
                    (win (get-buffer-window buf t))
                    (image (ignore-errors (notable--image id (- (window-body-width win t) 40)))))
          (overlay-put ov 'display image))))))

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
With `notable-pictures' (and no excerpts) each page's ink, on a line
each; else one page without excerpts goes inline, more a line each."
  (if (and notable-pictures (not notable-excerpts))
      (let ((start (point)))
        (dolist (p pages)
          (unless (bolp) (insert "\n"))
          (insert (format "[[notable://page/%s]]\n" (plist-get p :id))))
        (when (derived-mode-p 'org-mode)
          (org-link-preview-region nil t start (point))))
    (notable--insert-labelled pages)))

(defun notable--insert-labelled (pages)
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

(defvar notable--away nil
  "While Notable is in front, opened from Emacs: plist :away (Emacs has
lost focus since), and when writing from `notable-handwrite' :marker and
:since.")

(defun notable--open (&optional url writing)
  "Bring Notable up, at URL (a notable:// link) if given.
Back in Emacs, the pages shown are drawn again, and with WRITING (plist
:marker :since) the pages written meanwhile are linked at its marker."
  (setq notable--away (append (list :away nil) writing))
  (add-function :after after-focus-change-function #'notable--focus-changed)
  (if url
      (android-browse-url url)
    (call-process "am" nil 0 nil "start" "-a" "android.intent.action.MAIN"
                  "-c" "android.intent.category.LAUNCHER" "-n" (concat notable--package "/.MainActivity"))))

;;;###autoload
(defun notable-handwrite ()
  "On the BOOX, write in Notable; the pages you wrote show up here.
They are linked once you are back in Emacs, each showing its ink.
Started from somewhere that isn't a note you can write in (the home
screen, Books, the agenda), they go under Logs in today's daily note.
Elsewhere, link pages already written (`notable-insert-link')."
  (interactive)
  (if (not IS-ONYX)
      (call-interactively #'notable-insert-link)
    (notable--open nil (list :marker (point-marker) :since (- (notable--now-ms) 2000)))))

(defun notable--focus-changed ()
  (when notable--away
    (if (not (frame-focus-state))
        (setq notable--away (plist-put notable--away :away t))
      (when (plist-get notable--away :away)
        (let ((w notable--away))
          (setq notable--away nil)
          (remove-function after-focus-change-function #'notable--focus-changed)
          ;; Notable may still be saving.
          (run-at-time 1 nil (lambda ()
                               (notable--redraw-pictures)
                               (when (plist-get w :marker) (notable--link-written w)))))))))

(defun notable--note-p (marker)
  "Non-nil if MARKER is in a note pages can be linked in: a live org
buffer visiting a file, not read-only (the home screen and lists are)."
  (let ((buf (marker-buffer marker)))
    (and (buffer-live-p buf)
         (with-current-buffer buf
           (and (derived-mode-p 'org-mode) (buffer-file-name) (not buffer-read-only))))))

(defun notable--link-in-daily (pages)
  "Link PAGES on a new line under Logs in today's daily note, and save it."
  (require 'day-log)
  (let ((at (day-log-log-item "Written by hand")))
    (with-current-buffer (marker-buffer at)
      (save-excursion
        (goto-char at)
        (let ((start (point)))
          (dolist (p pages)
            (insert "\n  " (if notable-pictures
                               (format "[[notable://page/%s]]" (plist-get p :id))
                             (format "[[notable://page/%s][%s]]" (plist-get p :id) (notable--label p)))))
          (when notable-pictures
            (org-link-preview-region nil t start (point)))))
      (save-buffer))
    (set-marker at nil)))

(defun notable--link-written (w &optional again)
  "Link the pages written since W was started, where it was started;
in today's daily note if that wasn't a note (see `notable--note-p')."
  (let* ((since (plist-get w :since))
         (marker (plist-get w :marker))
         (pages (seq-filter (lambda (p) (>= (plist-get p :last) since)) (notable--pages))))
    (cond ((and pages (notable--note-p marker))
           (with-current-buffer (marker-buffer marker)
             (goto-char marker)
             (notable--insert (notable--in-order pages)))
           (message "Linked %d page(s) from Notable" (length pages)))
          (pages
           (notable--link-in-daily (notable--in-order pages))
           (message "Linked %d page(s) from Notable in today's note" (length pages)))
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

(org-link-set-parameters "notable" :follow #'notable--follow :preview #'notable--preview)

(provide 'notable)
;;; notable.el ends here
