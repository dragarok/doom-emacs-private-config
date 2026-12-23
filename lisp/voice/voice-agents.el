;;; voice-agents.el --- Voice domain: agents in Herdr and on other machines -*- lexical-binding: t -*-

;;; Commentary:
;; See voice-command.el for how the parts fit.

;;; Code:

(require 'voice-core)

(defun voice-type-to-agent (text)
  "Type TEXT into the agent's chat, without sending it."
  (claude-remote--send text)
  (format "Typed: %s" text))

(defun voice-send-to-agent ()
  "Send what is typed in the agent's chat."
  (claude-remote--send "\r")
  "Sent")

(voice-action '("open herdr" "open mac" "herdr" "mac agents") #'claude-remote-mac
              :when 'android :name "open herdr")

(voice-action '("open kai" "kai agents") #'claude-remote-kai :when 'android :name "open kai")

(voice-action '("next" "next agent" "switch to next") #'claude-remote-next-session
              :when 'remote :quiet t :name "next agent")

(voice-action '("previous" "previous agent" "back" "switch to previous") #'claude-remote-prev-session
              :when 'remote :quiet t :name "previous agent")

;; In an agent's chat, and on a photo
(voice-action '("type …" "tell claude …" "dictate …" "tell it …") #'voice-type-to-agent :slot 'text
              :when 'remote :quiet t :name "type to agent")

(voice-action '("send" "send it" "submit" "press enter" "enter") #'voice-send-to-agent
              :when 'remote :quiet t :name "send to agent")

;; The Manager and the Agents board (crew.el): the same on the Mac and the
;; phone.  Anything said to the Manager is answered aloud where it was said.
;; Autoloaded here as well as in config.el: "update voice" reloads only
;; the voice files, so a phone that just pulled crew.el must find it here.
(dolist (cmd '(crew-board crew-voice-ask crew-voice-status crew-pause crew-resume))
  (autoload cmd "crew" nil t))
(voice-action '("manager …" "ask manager …" "ask the manager …" "tell manager …" "tell the manager …")
              #'crew-voice-ask :slot 'text :quiet t :name "ask the manager")
(voice-action '("what needs me" "what needs me now" "agent status" "how are the agents")
              #'crew-voice-status :quiet t :name "what needs me")
(voice-action '("show agents" "open agents" "agent board") #'crew-board :name "show agents")
(voice-action '("pause manager" "stop manager" "quiet manager") #'crew-pause :quiet t
              :name "pause the manager")
(voice-action '("resume manager" "wake manager" "wake up manager") #'crew-resume :quiet t
              :name "resume the manager")

(voice-define-domain 'agents
  :doc "Agents in Herdr and on other machines: open, flip, type, send."
  :context (lambda (_source) (and (bound-and-true-p claude-remote--machine-name) '(remote))))

(provide 'voice-agents)
;;; voice-agents.el ends here
