;;; ehp-desks.el --- EHP live desk dashboards from every machine, one key apart -*- lexical-binding: t; -*-

;;; Commentary:
;; Each live desk's dashboard runs in its own ghostel buffer, drawn here on the
;; Mac from a streamed mirror of the desk's files:
;;
;;   python -m utils.live.mirror dash HOST --desk-name DESK [--windows]
;;
;; so keys and tab switches inside a dashboard are instant even across the
;; ~430 ms relay.  All desks start together in their own Doom workspace,
;; "desks", and stay running; a hidden one costs almost nothing (ghostel only
;; renders a displayed buffer, and a dashboard redraws once a second).
;;
;;   SPC o l          open the desks workspace (starts any desk not running)
;;   s-}   C-c ]      next desk        (Cmd-Shift-]; never sent to the dashboard)
;;   s-{   C-c [      previous desk
;;   C-c '            pick a desk by name
;;   C-c r            restart this desk's dashboard
;;
;; Every other key (0-9 tabs, q, f, ...) goes to the dashboard as usual.  The
;; desks themselves run on their machines and never depend on Emacs: closing a
;; buffer or Emacs only closes the view.

;;; Code:

(require 'ghostel)
(require 'subr-x)

(declare-function +workspace-switch "ext:workspaces" (name &optional auto-create-p))

(defgroup ehp-desks nil
  "EHP live desk dashboards."
  :group 'tools)

(defcustom ehp-desks-repo (expand-file-name "~/workspace/EHP/EHP-viewers")
  "EHP checkout whose .venv runs `utils.live.mirror'.
The Mac's viewers' checkout: a worktree on the boxes' own branch
\(feat/nt8-replacement-quasar-playback), never a development checkout --
one line of code for the desks and every viewer (doc 28).  Update it with
  git -C ~/workspace/EHP/EHP-viewers pull --ff-only
then C-c r in a desk buffer (its .venv links to ~/workspace/EHP/EHP/.venv)."
  :type 'directory)

(defcustom ehp-desks
  '(("gypsydanger" "main")
    ("gypsydanger" "msearchA")
    ("gypsydanger" "msdrcB")
    ("lincoln" "main")
    ("lincoln" "msearchA")
    ("lincoln" "msdrcB")
    ("war-machine" "main" windows)
    ("war-machine" "msearchA" windows)
    ("war-machine" "msdrcB" windows))
  "Desks, in cycling order: (SSH-HOST DESK-NAME [windows]).
SSH-HOST is a ~/.ssh/config alias.  `windows' marks a Windows box (its
mirror code lives in C:\\EHP-mirror)."
  :type '(repeat (list string string (choice (const nil) (const windows)))))

(defcustom ehp-desks-workspace "desks"
  "Doom workspace holding the desk dashboards."
  :type 'string)

(defvar-local ehp-desks--desk nil
  "The (HOST DESK ...) entry this buffer shows.")

(defvar ehp-desks-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "s-}") #'ehp-desks-next)
    (define-key m (kbd "s-{") #'ehp-desks-previous)
    (define-key m (kbd "C-c ]") #'ehp-desks-next)
    (define-key m (kbd "C-c [") #'ehp-desks-previous)
    (define-key m (kbd "C-c '") #'ehp-desks-pick)
    (define-key m (kbd "C-c r") #'ehp-desks-restart)
    m)
  "Keys a desk buffer keeps for Emacs instead of sending to the dashboard.")

(define-minor-mode ehp-desks-mode
  "Desk dashboard buffer: next/previous desk keys."
  :keymap ehp-desks-mode-map)

;; evil's state maps outrank plain minor-mode maps; bind the same keys per state.
(with-eval-after-load 'evil
  (map-keymap (lambda (key cmd)
                (evil-define-minor-mode-key '(normal insert emacs motion visual)
                  'ehp-desks-mode (vector key) cmd))
              ehp-desks-mode-map))

(defun ehp-desks--label (desk)
  (format "%s/%s" (nth 0 desk) (nth 1 desk)))

(defun ehp-desks--buffer-name (desk)
  (format "*desk %s*" (ehp-desks--label desk)))

(defun ehp-desks--live-p (buf)
  (and (buffer-live-p buf)
       (with-current-buffer buf
         (and (boundp 'ghostel--process) (process-live-p ghostel--process)))))

(defun ehp-desks--header (desk)
  (let ((n (1+ (or (seq-position ehp-desks desk) 0))))
    (concat " " (propertize (nth 0 desk) 'face 'bold) " ▸ "
            (propertize (nth 1 desk) 'face 'success)
            (format "   [%d/%d]   s-} next  s-{ prev  C-c ' pick  C-c r restart"
                    n (length ehp-desks)))))

(defun ehp-desks--start (desk)
  "Return DESK's buffer, starting its dashboard if it is not running."
  (let ((buf (get-buffer-create (ehp-desks--buffer-name desk))))
    (unless (ehp-desks--live-p buf)
      (with-current-buffer buf
        (let ((inhibit-read-only t)) (erase-buffer))
        ;; ghostel spawns in the buffer's own directory: `python -m utils...' needs the repo
        (setq default-directory (file-name-as-directory ehp-desks-repo)))
      (ghostel-exec buf (expand-file-name ".venv/bin/python" ehp-desks-repo)
                    (append (list "-m" "utils.live.mirror" "dash" (nth 0 desk)
                                  "--desk-name" (nth 1 desk))
                            (when (eq (nth 2 desk) 'windows) '("--windows"))))
      (with-current-buffer buf               ; after ghostel-exec: a major mode resets locals
        (setq ehp-desks--desk desk)
        (setq-local ghostel-kill-buffer-on-exit nil)   ; keep the reason on screen
        (setq header-line-format (ehp-desks--header desk))
        (ehp-desks-mode 1)))
    buf))

(defun ehp-desks--show (desk)
  (switch-to-buffer (ehp-desks--start desk)))

(defun ehp-desks--current-index ()
  (or (and ehp-desks--desk (seq-position ehp-desks ehp-desks--desk)) -1))

;;;###autoload
(defun ehp-desks-open ()
  "Switch to the desks workspace, starting every desk's dashboard."
  (interactive)
  (when (fboundp '+workspace-switch)
    (+workspace-switch ehp-desks-workspace t))
  (let ((here (and ehp-desks--desk (current-buffer))))
    (delete-other-windows)
    ;; show the first desk before starting the rest so it gets the real window size
    (unless here (ehp-desks--show (car ehp-desks)))
    (mapc #'ehp-desks--start ehp-desks)))

(defun ehp-desks--step (n)
  (let* ((len (length ehp-desks))
         (i (ehp-desks--current-index))
         (j (mod (+ (if (< i 0) (if (> n 0) -1 0) i) n) len)))
    (ehp-desks--show (nth j ehp-desks))))

(defun ehp-desks-next ()
  "Show the next desk."
  (interactive)
  (ehp-desks--step 1))

(defun ehp-desks-previous ()
  "Show the previous desk."
  (interactive)
  (ehp-desks--step -1))

(defun ehp-desks-pick ()
  "Show a desk chosen by name."
  (interactive)
  (let* ((labels (mapcar (lambda (d) (cons (ehp-desks--label d) d)) ehp-desks))
         (choice (completing-read "Desk: " labels nil t)))
    (ehp-desks--show (cdr (assoc choice labels)))))

(defun ehp-desks-restart ()
  "Restart this buffer's dashboard (the desk itself is not touched)."
  (interactive)
  (when-let* ((desk ehp-desks--desk))
    (let ((buf (current-buffer)))
      (when (ehp-desks--live-p buf)
        (with-current-buffer buf
          (set-process-sentinel ghostel--process #'ignore)
          (delete-process ghostel--process)))
      (kill-buffer buf)
      (ehp-desks--show desk))))

(provide 'ehp-desks)
;;; ehp-desks.el ends here
