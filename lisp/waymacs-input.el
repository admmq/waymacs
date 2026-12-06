;;; waymacs-input.el --- Keys: line mode, char mode  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Global keys (`waymacs-input-global-keys') always go to Emacs.  In
;; line mode, the default, so do the prefix keys (`waymacs-input-prefix-keys'
;; and the keys of `waymacs-mode-map'), and `waymacs-input-simulation-keys'
;; are translated; in char mode the application gets every other key.
;; The compositor intercepts and translates keys as told here.

(require 'cl-lib)
(require 'subr-x)
(require 'waymacs-core)

(defvar waymacs-mode-map)               ; in waymacs-apps.el

;;; Customization

(defun waymacs--set-and-update-keys (symbol value)
  "Set SYMBOL to VALUE and tell the compositor about the new keys."
  (set-default-toplevel-value symbol value)
  (waymacs-input--update-keys))

(defcustom waymacs-input-prefix-keys
  '(?\C-x ?\C-u ?\C-h ?\M-x ?\M-` ?\M-& ?\M-:)
  "Keys that go to Emacs while an application window in line mode has focus.
Each element is an event (a character or a symbol such as `f1').
Keys bound in `waymacs-mode-map' are added automatically."
  :type '(repeat sexp)
  :initialize #'custom-initialize-default
  :set #'waymacs--set-and-update-keys
  :group 'waymacs)

(defcustom waymacs-input-global-keys
  `((,(kbd "s-r") . waymacs-reset)
    (,(kbd "s-i") . waymacs-input-toggle-keyboard)
    (,(kbd "s-d") . waymacs-launch)
    (,(kbd "s-f") . waymacs-toggle-fullscreen)
    (,(kbd "s-<left>") . windmove-left)
    (,(kbd "s-<right>") . windmove-right)
    (,(kbd "s-<up>") . windmove-up)
    (,(kbd "s-<down>") . windmove-down)
    ;; s-1 ... s-0: show workspace 1 ... 10
    ,@(mapcar (lambda (number)
                (cons (kbd (format "s-%d" (% number 10)))
                      (intern (format "waymacs-workspace-switch-%d" number))))
              (number-sequence 1 10))
    ;; Super+Shift+1 ... 0 on a US layout: move there
    ,@(cl-mapcar (lambda (number key)
                   (cons (kbd (concat "s-" key))
                         (intern (format "waymacs-workspace-move-%d" number))))
                 (number-sequence 1 10)
                 '("!" "@" "#" "$" "%" "^" "&" "*" "(" ")")))
  "Global key bindings that work everywhere, even in char mode.
An alist of (KEY . COMMAND).  The bindings are made in `global-map' by
`waymacs-enable'; change them later with `waymacs-input-set-key'.

The keys moving windows to workspaces are what Super+Shift+digit types
on a US keyboard layout (s-! for 1, s-@ for 2...); with another layout,
bind `waymacs-workspace-move-1' ... `waymacs-workspace-move-10' to the
characters that layout types."
  :type '(alist :key-type key-sequence :value-type function)
  :initialize #'custom-initialize-default
  :set (lambda (symbol value)
         (waymacs--set-and-update-keys symbol value)
         (when (bound-and-true-p waymacs--process)
           (dolist (binding value)
             (global-set-key (car binding) (cdr binding)))))
  :group 'waymacs)

(defcustom waymacs-input-simulation-keys nil
  "Keys translated into other keys for applications in line mode.
An alist of (KEY . TARGET), both key sequences; only the first event of
KEY matters.  The compositor does the translation, so key repeat works.
Example, for Emacs-like movement in browsers:
  \\=`(([?\\C-b] . [left]) ([?\\C-f] . [right]) ([?\\C-p] . [up])
    ([?\\C-n] . [down]) ([?\\C-a] . [home]) ([?\\C-e] . [end])
    ([?\\M-v] . [prior]) ([?\\C-v] . [next]) ([?\\C-d] . [delete])
    ([?\\C-k] . [S-end delete]) ([?\\M-w] . [?\\C-c]) ([?\\C-y] . [?\\C-v]))"
  :type '(alist :key-type key-sequence :value-type key-sequence)
  :initialize #'custom-initialize-default
  :set #'waymacs--set-and-update-keys
  :group 'waymacs)

(defcustom waymacs-input-char-mode-apps '("\\`[Ee]macs\\(-pgtk\\)?\\'")
  "Regexps matching app ids of applications that start in char mode.
The default matches Emacs: in line mode the prefix keys (`M-x', `C-x'...)
typed in another Emacs's window would go to the session's Emacs instead.
Terminals are good candidates too (app id \"foot\", \"kitty\"...)."
  :type '(repeat regexp)
  :group 'waymacs)

;;; Keys the compositor intercepts

(defun waymacs--key-vector (key)
  "KEY (a vector, a `kbd' string, a string of events or an event) as a vector."
  (cond ((vectorp key) key)
        ((stringp key) (if (key-valid-p key) (key-parse key) (vconcat key)))
        (t (vector key))))

(defun waymacs--keysym-name (symbol)
  "The XKB keysym name of the Emacs function key SYMBOL."
  (let ((name (symbol-name symbol)))
    (or (cdr (assq symbol '((deletechar . "Delete") (iso-lefttab . "ISO_Left_Tab")
                            (backtab . "ISO_Left_Tab"))))
        (if (string-prefix-p "kp-" name) (concat "KP_" (substring name 3)) name))))

(defun waymacs--key-spec (event)
  "The compositor's spelling of EVENT: MODS:cCODEPOINT or MODS:sKEYSYM."
  (let ((modifier-bits 0) base)
    (if (integerp event)
        (let ((char (logand event #x3fffff)))
          (dolist (modifier-bit '((25 . 1) (26 . 4) (27 . 8) (24 . 32) (23 . 64)))
            (unless (zerop (logand event (ash 1 (car modifier-bit))))
              (setq modifier-bits (logior modifier-bits (cdr modifier-bit)))))
          (setq base (pcase char
                       (9 "sTab") (13 "sReturn") (27 "sEscape") (127 "sBackSpace")
                       ((pred (> 32))
                        (setq modifier-bits (logior modifier-bits 4))
                        (format "c%d" (+ char 96)))
                       (_ (format "c%d" char)))))
      (let ((modifiers (event-modifiers event))
            (basic (event-basic-type event)))
        (dolist (modifier '((shift . 1) (control . 4) (meta . 8) (hyper . 32) (super . 64)))
          (when (memq (car modifier) modifiers)
            (setq modifier-bits (logior modifier-bits (cdr modifier)))))
        (setq base (cond ((integerp basic) (format "c%d" basic))
                         ((symbolp basic) (concat "s" (waymacs--keysym-name basic)))))))
    (and base (format "%d:%s" modifier-bits base))))

(defun waymacs--first-event (key)
  "The first event of KEY."
  (aref (waymacs--key-vector key) 0))

(defun waymacs--mode-map-events ()
  "First events of the bindings in `waymacs-mode-map' that go to Emacs."
  (let (events)
    (map-keymap
     (lambda (event binding)
       (cond ((memq binding '(waymacs-input-forward-key undefined ignore nil)))
             ((eq event 'remap))
             ;; M-x lives in the keymap as ESC x
             ((and (eq event meta-prefix-char) (keymapp binding))
              (map-keymap (lambda (key _binding) (push (event-apply-modifier key 'meta 27 "M-") events))
                          binding))
             (t (push event events))))
     waymacs-mode-map)
    events))

(defun waymacs-input--update-keys ()
  "Tell the compositor which keys to intercept and translate."
  (when (waymacs--connected-p)
    (waymacs--send "global-keys"
                   (delq nil (mapcar (lambda (binding) (waymacs--key-spec (waymacs--first-event (car binding))))
                                     waymacs-input-global-keys)))
    (waymacs--send "prefix-keys"
                   (delq nil (mapcar (lambda (key) (waymacs--key-spec (waymacs--first-event key)))
                                     (append waymacs-input-prefix-keys (waymacs--mode-map-events)))))
    (waymacs--send "simulation-keys"
                   (delq nil (mapcar (lambda (simulation)
                                       (let ((from (waymacs--key-spec (waymacs--first-event (car simulation))))
                                             (to (delq nil (mapcar #'waymacs--key-spec
                                                                   (waymacs--key-vector (cdr simulation))))))
                                         (and from to (concat from "=" (string-join to ",")))))
                                     waymacs-input-simulation-keys)))))

(defun waymacs-input-set-key (key command)
  "Bind KEY to COMMAND globally, including while applications have focus."
  (interactive "KSet key globally: \nCSet key %s to command: ")
  (setf (alist-get key waymacs-input-global-keys nil nil #'equal) command)
  (global-set-key key command)
  (waymacs-input--update-keys))

;;; Line mode and char mode

(defun waymacs-input--set-char-mode (on)
  "Put the current buffer's application in char mode if ON, else line mode."
  (setq waymacs--char-mode on)
  (waymacs--send "mode" waymacs--id (if on "char" "line"))
  (force-mode-line-update))

(defun waymacs-input-char-mode ()
  "Send all keys except global ones to the selected application."
  (interactive)
  (with-current-buffer (waymacs--buffer (waymacs--current-id))
    (waymacs-input--set-char-mode t)))

(defun waymacs-input-line-mode ()
  "Let prefix keys of the selected application go to Emacs."
  (interactive)
  (with-current-buffer (waymacs--buffer (waymacs--current-id))
    (waymacs-input--set-char-mode nil)))

(defun waymacs-input-toggle-keyboard ()
  "Toggle the selected application between line and char mode."
  (interactive)
  (with-current-buffer (waymacs--buffer (waymacs--current-id))
    (waymacs-input--set-char-mode (not waymacs--char-mode))
    (message "waymacs: %s mode" (if waymacs--char-mode "char" "line"))))

;;; Typing in applications

(defun waymacs-input-send-key (key &optional id)
  "Type KEY (a key sequence) in application window ID, by default the selected one."
  (let ((id (or id (waymacs--current-id)))
        (specs (delq nil (mapcar #'waymacs--key-spec (waymacs--key-vector key)))))
    (while specs
      (waymacs--send "key" id (seq-take specs 8))
      (setq specs (nthcdr 8 specs)))))

(defun waymacs-input-send-next-key (times)
  "Send the next key (or the next TIMES keys) to the selected application."
  (interactive "p")
  (let ((id (waymacs--current-id)))
    (dotimes (i times)
      (waymacs-input-send-key
       (vector (read-event (format "Send key to application (%d/%d): " (1+ i) times)))
       id))))

(defun waymacs-input-forward-key ()
  "Type the last key in the application that has the keyboard."
  (interactive)
  (when-let* ((buffer (waymacs--current-buffer)))
    (waymacs-input-send-key (vector last-input-event) (buffer-local-value 'waymacs--id buffer))))

(provide 'waymacs-input)
;;; waymacs-input.el ends here
