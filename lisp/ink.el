;;; ink.el --- Write by hand right in a note -*- lexical-binding: t; -*-

;;; Commentary:
;; On the BOOX: `ink-pad' (SPC n h d) puts a writing pad in the note at
;; point.  Write in it with the pen; Done keeps it as an SVG in
;; ~/org/ink/, shown where you wrote it, cropped to the ink.  Under the pad:
;; Undo, Redo, Erase (the pen then takes away whole strokes it crosses), the
;; colours, and Cancel.  No other app, no notebook, no link.  On the BOOX
;; a stroke made with the pen's side button held, or with its eraser end,
;; erases too: Emacs isn't told about pen buttons, so while a pad is open
;; a root `getevent' watches the pen's own input node for them.
;;
;; Emacs gets the pen as touchscreen events (bound on the pad, so the touch
;; screen layer doesn't turn them into scrolling) and draws a stroke when
;; the pen lifts.  Instant ink (BooxUltimatum) can show the line the moment
;; the pen moves.

;;; Code:

(require 'svg)
(require 'cl-lib)
(require 'subr-x)

(defvar org-directory)
(defvar android-use-exec-loader)

(defgroup ink nil "Write by hand in a note." :group 'org)

(defcustom ink-directory nil
  "Where pads are kept as SVG; nil: ink/ in `org-directory'."
  :type '(choice (const nil) directory))

(defcustom ink-pad-height 0.4
  "The pad's height: a fraction of the window's, or pixels."
  :type 'number)

(defcustom ink-stroke-width 3
  "Line width, in screen pixels."
  :type 'number)

(defcustom ink-colours '("black" "#1f4fd8" "#d0312d" "#1e8f4e")
  "The pen's colours, first the one each pad starts with."
  :type '(repeat string))

(defcustom ink-pen-device (and (bound-and-true-p IS-ONYX) "/dev/input/event3")
  "The pen's input node, watched for its buttons while a pad is open; nil: don't."
  :type '(choice (const nil) file))

(defvar ink--pen-held nil
  "Whether the pen's side button or eraser end is down now.")

(defvar ink--pen-watch nil
  "The root process reporting the pen's buttons.")

(defun ink--watch-pen ()
  "Start watching the pen's buttons, unless already watching."
  (when (and ink-pen-device (not (process-live-p ink--pen-watch)))
    (setq ink--pen-held nil)
    (let ((android-use-exec-loader nil)) ; Magisk's su won't run under the loader
      (setq ink--pen-watch
            (make-process
             :name "ink-pen" :noquery t :connection-type 'pipe
             :command (list "/system/bin/su" "-c"
                            (format "getevent -l %s | grep --line-buffered -E 'BTN_(STYLUS|TOOL_RUBBER)'"
                                    (shell-quote-argument ink-pen-device)))
             :filter (lambda (_ out)
                       (dolist (line (split-string out "\n" t))
                         (cond ((string-match-p "DOWN" line) (setq ink--pen-held t))
                               ((string-match-p "UP" line) (setq ink--pen-held nil))))))))))

(defun ink--unwatch-pen ()
  (when (process-live-p ink--pen-watch)
    (let ((android-use-exec-loader nil))
      ;; getevent runs as root: ending su leaves it, so end it by name.
      (call-process "/system/bin/su" nil 0 nil "-c" "pkill -f 'getevent -l /dev/input'"))
    (delete-process ink--pen-watch))
  (setq ink--pen-watch nil ink--pen-held nil))

(defun ink--pen-erasing-p ()
  "Whether the pen's button or eraser end is held (reads the watcher first)."
  (when (process-live-p ink--pen-watch)
    (accept-process-output ink--pen-watch 0.01))
  ink--pen-held)

(defconst ink--erase-reach 18
  "How near the eraser has to pass a stroke, in pixels, to take it away.")

(defvar-local ink--pad nil
  "The open pad in this buffer: plist :start :end (markers) :overlay (the
pad's picture, an overlay: Org's highlighting strips display properties
off text) :width :height
:bar (marker: where the buttons start)
:strokes (newest first, each (COLOUR . POINTS), POINTS (X . Y) newest first)
:undo :redo (earlier and undone :strokes lists) :colour :erasing
:live (touch id -> points being drawn) :origin (the pad's window x . y).")

(defun ink--dir ()
  (or ink-directory (expand-file-name "ink" org-directory)))

;;;; Drawing

(defun ink--svg (strokes width height &optional frame)
  "An SVG of STROKES on WIDTH x HEIGHT; FRAME draws the pad's edge: dashed
for writing, solid and black for erasing."
  (let ((svg (svg-create width height)))
    (pcase frame
      ('erase (svg-rectangle svg 3 3 (- width 6) (- height 6)
                             :fill "white" :stroke "black" :stroke-width 6 :rx 10))
      ('nil nil)
      (_ (svg-rectangle svg 1 1 (- width 2) (- height 2)
                        :fill "white" :stroke "#999999" :stroke-width 2
                        :stroke-dasharray "8 8" :rx 10)))
    (dolist (s (reverse strokes))
      (let ((colour (car s)) (pts (cdr s)))
        (if (cdr pts)
            (svg-polyline svg (reverse pts) :fill "none" :stroke colour
                          :stroke-width ink-stroke-width
                          :stroke-linecap "round" :stroke-linejoin "round")
          (svg-circle svg (caar pts) (cdar pts) (/ ink-stroke-width 1.5) :fill colour))))
    svg))

(defun ink--redraw ()
  "Show the pad's strokes."
  (let* ((p ink--pad)
         (inhibit-read-only t)
         (svg (ink--svg (plist-get p :strokes) (plist-get p :width) (plist-get p :height)
                        (if (plist-get p :erasing) 'erase t))))
    ;; At 1:1: the pen's points are screen pixels, and Emacs would otherwise
    ;; scale the picture (by 1.5 on the BOOX), moving the ink off the pen.
    (overlay-put (plist-get p :overlay) 'display (svg-image svg :ascent 'center :scale 1.0))))

;;;; The pen

(defvar-keymap ink--stroke-map
  :doc "While a stroke is drawn: its moves and its lift."
  "<touchscreen-update>" #'ink--update
  "<touchscreen-end>" #'ink--end)

(defun ink--xy (posn)
  "POSN as a point on the pad."
  (let ((xy (posn-x-y posn)) (o (plist-get ink--pad :origin)))
    (cons (max 0 (min (plist-get ink--pad :width) (- (car xy) (car o))))
          (max 0 (min (plist-get ink--pad :height) (- (cdr xy) (cdr o)))))))

(defun ink--begin (event)
  "The pen (or a finger) touches the pad."
  (interactive "e")
  (when ink--pad
    (pcase-let* ((`(,id . ,posn) (cadr event))
                 (obj (posn-object-x-y posn))
                 (xy (posn-x-y posn)))
      ;; Where the pad is in the window, from the first touch on it.
      (when (and obj (posn-image posn))
        (plist-put ink--pad :origin (cons (- (car xy) (car obj)) (- (cdr xy) (cdr obj)))))
      (when (plist-get ink--pad :origin)
        (push (cons id (list (ink--xy posn))) (plist-get ink--pad :live))
        (when (ink--pen-erasing-p)
          (plist-put ink--pad :rubbing (cons id (plist-get ink--pad :rubbing))))
        ;; A move carries its touch points, not one position, so no keymap
        ;; at a place can catch it: hold the moves and the lift until the
        ;; pen is up, wherever it goes.
        (let ((buf (current-buffer)))
          (set-transient-map ink--stroke-map
                             (lambda () (and (buffer-live-p buf)
                                             (buffer-local-value 'ink--pad buf)
                                             (plist-get (buffer-local-value 'ink--pad buf) :live)))))))))

(defun ink--update (event)
  "The pen moves: points onto its stroke, drawn when it lifts."
  (interactive "e")
  (when ink--pad
    (dolist (touch (cadr event))
      (let ((live (assq (car touch) (plist-get ink--pad :live))))
        (when live
          (let ((xy (ink--xy (cdr touch))))
            (unless (equal xy (cadr live))
              (setcdr live (cons xy (cdr live))))))))))

(defun ink--end (event)
  "The pen lifts: its stroke is drawn."
  (interactive "e")
  (when ink--pad
    (let* ((id (car (cadr event)))
           (live (assq id (plist-get ink--pad :live))))
      (when live
        (let* ((rub (or (memq id (plist-get ink--pad :rubbing)) (ink--pen-erasing-p)))
               (old (plist-get ink--pad :strokes))
               (new (if (or rub (plist-get ink--pad :erasing))
                        (ink--erase old (cdr live))
                      (cons (cons (plist-get ink--pad :colour) (cdr live)) old))))
          (plist-put ink--pad :live (assq-delete-all id (plist-get ink--pad :live)))
          (plist-put ink--pad :rubbing (delq id (plist-get ink--pad :rubbing)))
          (unless (eq new old) (ink--change new)))))))

(defun ink--erase (strokes path)
  "STROKES without those PATH passes near; STROKES itself if none."
  (let* ((r2 (* ink--erase-reach ink--erase-reach))
         (near (lambda (s)
                 (let ((pts (cdr s)))
                   (cl-some (lambda (q)
                              (cl-loop for (a b) on (if (cdr pts) pts (list (car pts) (car pts)))
                                       while b thereis (<= (ink--dist2 q a b) r2)))
                            path))))
         (kept (cl-remove-if near strokes)))
    (if (= (length kept) (length strokes)) strokes kept)))

(defun ink--dist2 (q a b)
  "Squared distance from point Q to the segment A-B."
  (let* ((dx (- (car b) (car a))) (dy (- (cdr b) (cdr a)))
         (len2 (+ (* dx dx) (* dy dy)))
         (u (if (zerop len2) 0
              (max 0.0 (min 1.0 (/ (float (+ (* (- (car q) (car a)) dx) (* (- (cdr q) (cdr a)) dy))) len2)))))
         (x (+ (car a) (* u dx))) (y (+ (cdr a) (* u dy))))
    (+ (expt (- (car q) x) 2) (expt (- (cdr q) y) 2))))

(defun ink--change (strokes)
  "Make STROKES the pad's, as one step Undo can take back."
  (plist-put ink--pad :undo (cons (plist-get ink--pad :strokes) (plist-get ink--pad :undo)))
  (plist-put ink--pad :redo nil)
  (plist-put ink--pad :strokes strokes)
  (ink--redraw))

(defvar-keymap ink-pad-map
  :doc "On the pad: the pen starts a stroke."
  "<touchscreen-begin>" #'ink--begin
  "<touchscreen-end>" #'ink--end)

;;;; The pad

;;;###autoload
(defun ink-pad ()
  "Write by hand here: a pad at point; Done keeps it in the note."
  (interactive)
  (barf-if-buffer-read-only)
  (when ink--pad (user-error "A pad is open already: Done or Cancel it first"))
  (let* ((width (- (window-body-width nil t) (line-number-display-width t) 40))
         (height (round (if (< ink-pad-height 1) (* ink-pad-height (window-body-height nil t)) ink-pad-height))))
    (unless (bolp) (insert "\n"))
    (let ((start (point-marker)))
      (insert "*\n")
      (let ((ov (make-overlay start (1+ start) nil t)))
        (overlay-put ov 'keymap ink-pad-map)
        (overlay-put ov 'ink-pad t)
        (setq ink--pad (list :start start :bar (point-marker) :end (point-marker) :overlay ov
                             :width width :height height :strokes nil :undo nil :redo nil
                             :colour (car ink-colours) :erasing nil :live nil :origin nil)))
      (set-marker-insertion-type (plist-get ink--pad :end) t)
      (ink--watch-pen)
      (add-hook 'kill-buffer-hook #'ink--unwatch-pen nil t)
      (ink--bar)
      (ink--redraw)
      (goto-char start)
      (recenter 0))))

(defun ink--button (label action &optional face image)
  ;; Face and IMAGE on an overlay: Org's highlighting takes them off text.
  (let ((start (point)))
    (insert-text-button label 'action (lambda (_) (funcall action)) 'follow-link t)
    (let ((ov (make-overlay start (point))))
      (overlay-put ov 'ink-bar t)
      (overlay-put ov 'face (append face '(:height 1.5 :inherit button)))
      (when image (overlay-put ov 'display image))))
  (insert "  "))

(defun ink--swatch (colour chosen)
  "A dot of COLOUR to tap, ringed when CHOSEN; a picture, so no theme recolours it."
  (let ((svg (svg-create 64 64)))
    (when chosen (svg-circle svg 32 32 29 :fill "none" :stroke "black" :stroke-width 4))
    (svg-circle svg 32 32 18 :fill colour)
    (svg-image svg :ascent 'center)))

(defun ink--bar ()
  "The buttons under the pad, showing the colour and whether it erases."
  (let ((inhibit-read-only t) (p ink--pad))
    (save-excursion
      (remove-overlays (plist-get p :bar) (plist-get p :end) 'ink-bar t)
      (delete-region (plist-get p :bar) (plist-get p :end))
      (goto-char (plist-get p :bar))
      (ink--button " ✓ Done " #'ink-done)
      (ink--button " ↶ " #'ink-undo)
      (ink--button " ↷ " #'ink-redo)
      (ink--button (if (plist-get p :erasing) " ERASING " " Erase ") #'ink-erase
                   (and (plist-get p :erasing) '(:inverse-video t)))
      (dolist (c ink-colours)
        (ink--button " " (lambda () (ink-colour c)) nil
                     (ink--swatch c (and (equal c (plist-get p :colour)) (not (plist-get p :erasing))))))
      (ink--button " ✕ " #'ink-cancel)
      (insert "\n"))))

(defun ink-undo ()
  "Take the pad's last step back: a stroke, or an erasing."
  (interactive)
  (when-let* ((p ink--pad) (undo (plist-get p :undo)))
    (plist-put p :redo (cons (plist-get p :strokes) (plist-get p :redo)))
    (plist-put p :strokes (car undo))
    (plist-put p :undo (cdr undo))
    (ink--redraw)))

(defun ink-redo ()
  "Put back the step Undo took."
  (interactive)
  (when-let* ((p ink--pad) (redo (plist-get p :redo)))
    (plist-put p :undo (cons (plist-get p :strokes) (plist-get p :undo)))
    (plist-put p :strokes (car redo))
    (plist-put p :redo (cdr redo))
    (ink--redraw)))

(defun ink-erase ()
  "The pen erases (takes away whole strokes it crosses), or writes again."
  (interactive)
  (when ink--pad
    (plist-put ink--pad :erasing (not (plist-get ink--pad :erasing)))
    (ink--bar)
    (ink--redraw)
    (message (if (plist-get ink--pad :erasing)
                 "Erasing: draw across a stroke to take it away; tap a colour to write"
               "Writing"))))

(defun ink-colour (colour)
  "Write in COLOUR."
  (when ink--pad
    (plist-put ink--pad :colour colour)
    (let ((was (plist-get ink--pad :erasing)))
      (plist-put ink--pad :erasing nil)
      (ink--bar)
      (when was (ink--redraw)))))

(defun ink--close ()
  (let ((inhibit-read-only t) (start (marker-position (plist-get ink--pad :start))))
    (delete-overlay (plist-get ink--pad :overlay))
    (remove-overlays (plist-get ink--pad :bar) (plist-get ink--pad :end) 'ink-bar t)
    (delete-region start (plist-get ink--pad :end))
    (setq ink--pad nil)
    (ink--unwatch-pen)
    (goto-char start)))

(defun ink-cancel ()
  "Drop the pad and what's on it."
  (interactive)
  (when ink--pad (ink--close)))

(defun ink-done ()
  "Keep what's on the pad: an SVG in `ink-directory', linked and shown here."
  (interactive)
  (when ink--pad
    (let ((strokes (plist-get ink--pad :strokes)))
      (if (null strokes)
          (ink-cancel)
        (let* ((pts (apply #'append (mapcar #'cdr strokes)))
               (m 12)
               (x0 (max 0 (- (apply #'min (mapcar #'car pts)) m)))
               (y0 (max 0 (- (apply #'min (mapcar #'cdr pts)) m)))
               (x1 (+ (apply #'max (mapcar #'car pts)) m))
               (y1 (+ (apply #'max (mapcar #'cdr pts)) m))
               (moved (mapcar (lambda (s) (cons (car s) (mapcar (lambda (p) (cons (- (car p) x0) (- (cdr p) y0))) (cdr s))))
                              strokes))
               (svg (ink--svg moved (- x1 x0) (- y1 y0)))
               ;; Shown in the note at the size it was written: Emacs scales
               ;; pictures up, so the file asks for that much less.
               (k (image-compute-scaling-factor image-scaling-factor))
               (file (expand-file-name (format-time-string "%Y%m%d-%H%M%S.svg") (ink--dir))))
          (make-directory (file-name-directory file) t)
          (dom-set-attribute svg 'viewBox (format "0 0 %d %d" (- x1 x0) (- y1 y0)))
          (dom-set-attribute svg 'width (round (/ (- x1 x0) k)))
          (dom-set-attribute svg 'height (round (/ (- y1 y0) k)))
          (with-temp-file file (svg-print svg))
          (ink--close)
          (let ((start (point)))
            (insert (format "[[file:%s]]\n"
                            (if (and buffer-file-name (file-in-directory-p buffer-file-name org-directory))
                                (file-relative-name file)
                              (abbreviate-file-name file))))
            (when (derived-mode-p 'org-mode)
              (if (fboundp 'org-link-preview-region)
                  (org-link-preview-region t t start (point))
                (with-no-warnings (org-display-inline-images nil t start (point))))))
          (message "Kept: %s" (file-name-nondirectory file)))))))

(provide 'ink)
;;; ink.el ends here
