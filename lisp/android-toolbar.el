;;; android-toolbar.el --- Simplified River Flow Toolbar -*- lexical-binding: t -*-

;;; Commentary:
;; Minimal, focused toolbar for the River Flow productivity system.
;; Icon sizes are device-dependent: POCO uses 64x64, ONYX uses 80x80.
;;
;; The clock is not here: the floating clock and the homepage have it.
;;   micro-experiments-pick - one 5-minute task
;;   rts-flow-add           - Add task/beancount/clock time
;;
;; Requires: productivity_flow.el, kairoam.el

;;; Code:

(require 'productivity_flow)
(require 'micro-experiments)

(defun rts-flow-setup-toolbar ()
  "Set up the simplified River Flow toolbar with device-appropriate icon sizes.
POCO devices use 64x64, ONYX e-readers use 80x80."
  (interactive)
  (when (display-graphic-p)
    ;; NOT `setopt'.  It type-checks by running the value through the
    ;; variable's custom widget, and `tool-bar-style' is a C variable whose
    ;; `custom-type' lives in cus-start.el and is simply absent here -- so
    ;; the check converts a nil type into the widget `(nil)', asks it to
    ;; :match, and applies its nil :match property.  Calling nil is exactly
    ;; the (void-function nil) that took the whole file, and with it Emacs
    ;; startup, down on Android: Emacs 31 skipped the check when the type
    ;; was missing, Emacs 32 does not.  Neither variable needs `setopt'
    ;; anyway -- below is precisely what their setters do.
    (setq-default tool-bar-style 'image)
    (setq-default tool-bar-position 'bottom)
    ;; `tool-bar-position' only takes effect as a frame parameter; this is
    ;; the body of its own :set, and it seeds `default-frame-alist' too, so
    ;; frames made later come up with the bar at the bottom as well.
    (modify-all-frames-parameters '((tool-bar-position . bottom)))

    ;; Determine icon size based on device
    (let ((icon-size (cond
                      ((bound-and-true-p IS-POCO) 64)
                      ((bound-and-true-p IS-ONYX) 80)
                      (t 64))))

      ;; ===================================================================
      ;; MICRO EXPERIMENT - One tap, one task, go do it
      ;; ===================================================================

      ;; (keymap-set-after (default-value 'tool-bar-map) "<separator-micro-1>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<micro-experiments-pick>"
        `(menu-item "Micro" micro-experiments-pick
          :help "Pick a random 5-min task. Just do it."
          :image (image :type svg :file "~/.doom.d/toolbar-assets/lightning-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; (keymap-set-after (default-value 'tool-bar-map) "<micro-experiments-log>"
      ;;   `(menu-item "Log" micro-experiments-log
      ;;     :help "Log what you're working on to daily note"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/blog-blogger-blogging-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; The clock lives on the floating clock (Pause, Done, Cancel; Resume,
      ;; Flow) and the dashboard's clock line (tap: go to the task); Flow,
      ;; Continue, Cancel, Manual Clock, Clock Out and Goto Task are gone
      ;; from here, so nothing on the bar can throw away clocked time.

      ;; ===================================================================
      ;; ADD THINGS
      ;; ===================================================================

      ;; (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-3>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<rts-flow-add>"
        `(menu-item "Add" rts-flow-add
          :help "Add task, beancount entry, or clock time"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/add-circle2-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; Write by hand in Notable, the ink shown here (notable.el): the BOOX has the pen.
      (when (bound-and-true-p IS-ONYX)
        (keymap-set-after (default-value 'tool-bar-map) "<notable-handwrite>"
          `(menu-item "Write" notable-handwrite
            :help "Write by hand in Notable; back here, the pages show in the note (on the home screen: in today's note)"
            :image (image :type svg :file "~/.doom.d/toolbar-assets/ink-pen.svg"
                          :height ,icon-size :width ,icon-size)))
        ;; Sync now (boox.el): Boox Bridge runs Syncthing in the background, then stops it.
        (keymap-set-after (default-value 'tool-bar-map) "<boox-sync-now>"
          `(menu-item "Sync" boox-sync-now
            :help "Sync now: Syncthing in the background until every device has everything, then off"
            :image (image :type svg :file "~/.doom.d/toolbar-assets/sync.svg"
                          :height ,icon-size :width ,icon-size))))

      ;; ===================================================================
      ;; STATE - Single button for context + energy (moved to homepage)
      ;; ===================================================================

      ;; (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-4>" menu-bar-separator)
      ;; (keymap-set-after (default-value 'tool-bar-map) "<rts-flow-set-state>"
      ;;   `(menu-item "State" rts-flow-set-state
      ;;     :help "Set context AND energy in one go"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/winter-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; NAVIGATION (Agenda and Find Node moved to homepage)
      ;; ===================================================================

      ;; (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-5>" menu-bar-separator)
      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-agenda>"
      ;;   `(menu-item "Agenda" my-org-agenda
      ;;     :help "Open org agenda"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/agenda-book-business-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-roam-node-find>"
      ;;   `(menu-item "Find Node" org-roam-node-find
      ;;     :help "Find org-roam node"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/node-0-connections-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; ARROW KEYS - Cursor navigation
      ;; ===================================================================

      (keymap-set-after (default-value 'tool-bar-map) "<separator-arrows>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<arrow-left>"
        `(menu-item "Left" ,(lambda () (interactive) (execute-kbd-macro (kbd "<left>")))
          :help "Move left"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/left-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<arrow-down>"
        `(menu-item "Down" ,(lambda () (interactive) (execute-kbd-macro (kbd "<down>")))
          :help "Move down"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/down-arrow-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<arrow-up>"
        `(menu-item "Up" ,(lambda () (interactive) (execute-kbd-macro (kbd "<up>")))
          :help "Move up"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/up-arrow-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<arrow-right>"
        `(menu-item "Right" ,(lambda () (interactive) (execute-kbd-macro (kbd "<right>")))
          :help "Move right"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/right-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-8>" menu-bar-separator)

      (keymap-set-after (default-value 'tool-bar-map) "<home>"
        `(menu-item "Home" android-homepage-toggle
          :help "Toggle homepage / last buffer"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/bank-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; The one way to every app: a picker in the minibuffer, so whatever
      ;; is open stays put and is still there on coming back.
      (keymap-set-after (default-value 'tool-bar-map) "<emacs-home-launch>"
        `(menu-item "Apps" emacs-home-launch
          :help "Launch any installed app"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/apps-grid.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; Say it, and Emacs does the closest thing (voice-command.el): clock
      ;; in, add a task, answer the question open.  A long press on the
      ;; clock island listens the same way from any app.
      (keymap-set-after (default-value 'tool-bar-map) "<voice-listen>"
        `(menu-item "Voice" voice-listen
          :help "Say what to do: clock in, add a task, answer the question"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/microphone-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; The one habit the rest stands on: three lines, every task dated,
      ;; tomorrow planned.  Same as SPC o v t and the 8 PM prompt.
      (keymap-set-after (default-value 'tool-bar-map) "<day-log-review>"
        `(menu-item "Review" day-log-review
          :help "Daily review: three lines, date every task, plan tomorrow"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/daily-calendar-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; ORG-ROAM EXTRAS (moved to homepage)
      ;; ===================================================================

      ;; (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-6>" menu-bar-separator)
      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-roam-dailies-today>"
      ;;   `(menu-item "Dailies Switch" my/org-roam-dailies-cycle-focus
      ;;     :help "Cycle: Today -> Prev Monday -> Next Monday"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/sun-weather-sunny-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-node-random-large>"
      ;;   `(menu-item "Random Large Note" org-roam-open-large-note-randomly
      ;;     :help "Open a random large org-roam note"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/random-1dice-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-node-random>"
      ;;   `(menu-item "Random Note" org-roam-node-random
      ;;     :help "Open a random org-roam note"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/shuffle-random-mix-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; (keymap-set-after (default-value 'tool-bar-map) "<org-roam-ui>"
      ;;   `(menu-item "Graph UI" org-roam-ui-open
      ;;     :help "Open org-roam graph UI"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/graph-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; UTILITIES
      ;; ===================================================================

      (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-7>" menu-bar-separator)
      ;; (keymap-set-after (default-value 'tool-bar-map) "<ibuffer>"
      ;;   `(menu-item "Ibuffer" ibuffer
      ;;     :help "Buffer list"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/buffer-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<zen-workspace>"
        `(menu-item "Zen" global-writeroom-mode
          :help "Toggle zen/writeroom mode"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/zen-brush-symbol-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; SAVE
      ;; ===================================================================

      (keymap-set-after (default-value 'tool-bar-map) "<separator-save>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<save-file>"
        `(menu-item "Save" save-buffer
          :help "Save current file"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/save-floppy-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<separator-flow-9>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<keyboard>"
        `(menu-item "Keyboard" my/toggle-touch-keyboard
          :help "Toggle touch keyboard"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/keyboard-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<evil-quit>"
        `(menu-item "Quit" evil-quit
          :help "Close window/buffer"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/close-circle-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))


      (keymap-set-after (default-value 'tool-bar-map) "<org-attach-media>"
        `(menu-item "Attach Media" my/org-attach-media
          :help "Attach photo or screenshot to current Org node"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/instant-camera-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      ;; ===================================================================
      ;; REMOTE EMACS (claude-remote: one window per machine, all at once)
      ;; ===================================================================
      ;; Two machine buttons, always there, and the ones that drive the
      ;; machine -- shown only inside its remote view, as the Kairoam ones
      ;; are only in org.  Mac and Kai each keep their own connection, workspace and
      ;; keyboard state, so tapping between them never tears one down: tap
      ;; the machine you are already driving to hand the keyboard back to
      ;; Android, tap the other to land straight in it.

      (keymap-set-after (default-value 'tool-bar-map) "<separator-claude>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-mac>"
        `(menu-item "Mac" claude-remote-mac
          :help "Mac: jump in (grabs keyboard), or tap again to release it"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/terminal-alt-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-kai>"
        `(menu-item "Kai" claude-remote-kai
          :help "Kai: jump in (grabs keyboard), or tap again to release it"
          :image (image :type svg :file "~/.doom.d/toolbar-assets/3d-collection-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-prev>"
        `(menu-item "Prev" claude-remote-prev-session
          :help "Previous agent in the remote Herdr"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/backward-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-next>"
        `(menu-item "Next" claude-remote-next-session
          :help "Next agent in the remote Herdr"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/forward-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      ;; (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-talk>"
      ;;   `(menu-item "Talk" claude-remote-talk
      ;;     :help "Dictate into the remote Claude session (keyboard mic key)"
      ;;     :image (image :type svg :file "~/.doom.d/toolbar-assets/microphone-svgrepo-com.svg"
      ;;                   :height ,icon-size :width ,icon-size)))

      ;; The three agent actions worth a thumb: interrupt, spawn, repair.
      ;; They drive the machine you are connected to -- its Herdr, or its
      ;; old grid if it has no Herdr -- sent as an eval, so they land even
      ;; while the focus sits inside an agent.
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-escape>"
        `(menu-item "Esc" claude-remote-escape
          :help "Send ESC to the focused agent: interrupt it, or back out of a prompt"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/logout-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-add>"
        `(menu-item "Add" claude-remote-add-session
          :help "Add an agent in Herdr (asks which project)"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/add-circle-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-refresh>"
        `(menu-item "Refresh" claude-remote-refresh-session
          :help "Start the Herdr view afresh (fixes a garbled display; agents keep running)"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/continue-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))
      ;; The phone's clipboard has no other road to the remote: a link or an
      ;; error copied in another Android app cannot be pasted into a session
      ;; you are only watching.  This carries it over as one bracketed paste
      ;; and leaves RET to you.
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-paste>"
        `(menu-item "Paste" claude-remote-paste
          :help "Paste the Android clipboard into the focused agent"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/paste-clipboard.svg"
                        :height ,icon-size :width ,icon-size)))
      ;; The one thing the Paste button cannot carry.  Android has no image
      ;; clipboard to read and an image cannot travel as keystrokes anyway,
      ;; so this takes the newest screenshot in the phone's screenshot
      ;; folders, scp's it to the machine you are driving and names its path
      ;; in the Claude prompt -- which is how Claude Code takes a picture.
      ;; Take the screenshot, come back, tap this.
      (keymap-set-after (default-value 'tool-bar-map) "<claude-remote-image>"
        `(menu-item "Image" claude-remote-paste-image
          :help "Send the newest screenshot to the focused agent"
          :visible (bound-and-true-p claude-remote--machine-name)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/camera-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))


      ;; ===================================================================
      ;; KAIROAM - Window Management (org-mode only)
      ;; ===================================================================

      (keymap-set-after (default-value 'tool-bar-map) "<separator-kai-1>" menu-bar-separator)
      (keymap-set-after (default-value 'tool-bar-map) "<kairoam-toggle-size>"
        `(menu-item "Toggle Size" kairoam-toggle-size
          :help "Smart toggle: expand if folded, fold if expanded"
          :visible (derived-mode-p 'org-mode)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/expand-alt-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<kairoam-balance>"
        `(menu-item "Balance" kairoam-balance
          :help "Balance Kairoam windows"
          :visible (derived-mode-p 'org-mode)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/balance-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<kairoam-toggle>"
        `(menu-item "Kairoam Toggle" kairoam-toggle
          :help "Toggle Kairoam mode on/off"
          :visible (derived-mode-p 'org-mode)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/toggle-on-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (keymap-set-after (default-value 'tool-bar-map) "<kairoam-open-right>"
        `(menu-item "Open Right" kairoam-open-note-to-right
          :help "Open note to right"
          :visible (derived-mode-p 'org-mode)
          :image (image :type svg :file "~/.doom.d/toolbar-assets/fold-svgrepo-com.svg"
                        :height ,icon-size :width ,icon-size)))

      (message "River Flow toolbar configured with %dx%d icons" icon-size icon-size))))

;; Auto-setup when loaded
(with-eval-after-load 'productivity_flow
  (rts-flow-setup-toolbar))

(provide 'android-toolbar)
;;; android-toolbar.el ends here
