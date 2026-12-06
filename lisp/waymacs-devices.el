;;; waymacs-devices.el --- Monitors and input devices  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Keyboard, monitor and pointer settings, sent to the compositor; the
;; monitors it reports; a laptop screen turned off while the lid is closed.

(require 'cl-lib)
(require 'subr-x)
(require 'waymacs-core)

;;; Customization

(defun waymacs--set-and-send-settings (symbol value)
  "Set SYMBOL to VALUE and send the new settings to the compositor."
  (set-default-toplevel-value symbol value)
  (waymacs--send-settings))

(defcustom waymacs-xkb-layout nil
  "XKB layout(s) for keyboards, such as \"us,ru\".  nil keeps the default."
  :type '(choice (const nil) string)
  :group 'waymacs)

(defcustom waymacs-xkb-variant nil
  "XKB variant(s) for keyboards, such as \"dvorak\".  nil keeps the default."
  :type '(choice (const nil) string)
  :group 'waymacs)

(defcustom waymacs-xkb-options nil
  "XKB options, such as \"ctrl:nocaps,grp:alt_shift_toggle\"."
  :type '(choice (const nil) string)
  :group 'waymacs)

(defcustom waymacs-keyboard-repeat nil
  "Key repeat as (RATE . DELAY): keys per second and milliseconds.
nil keeps the compositor default (25 . 600)."
  :type '(choice (const nil) (cons integer integer))
  :group 'waymacs)

(defcustom waymacs-output-settings nil
  "How monitors are set up, as an alist (OUTPUT . SETTINGS).
OUTPUT is a monitor name such as \"eDP-1\", `internal' for the built-in
screen of a laptop, `external' for the other monitors (as in
`waymacs-workspace-outputs') or t for any monitor; the first entry that
matches a monitor applies.  SETTINGS is a plist:

  :mode       \"WIDTHxHEIGHT\" or \"WIDTHxHEIGHT@RATE\", such as
              \"2560x1440@144\"; by default the monitor's preferred mode
  :scale      a number such as 1.5; by default $WAYMACS_SCALE, else 1
  :position   (X . Y), its top left corner in the layout, where a
              monitor takes its size divided by its scale; by default
              the monitors are placed left to right
  :transform  `normal', 90, 180, 270, `flipped', `flipped-90',
              `flipped-180' or `flipped-270', as wlr-randr spells them

For example, a laptop screen at twice the usual scale below a monitor:

  \\='((internal :scale 2 :position (0 . 1440))
    (\"DP-1\" :position (0 . 0)))"
  :type '(alist :key-type (choice (const :tag "Built-in screen" internal)
                                  (const :tag "Other monitors" external)
                                  (const :tag "Any monitor" t)
                                  (string :tag "Monitor name"))
                :value-type (plist :key-type symbol :value-type sexp))
  :initialize #'custom-initialize-default
  :set #'waymacs--set-and-send-settings
  :group 'waymacs)

(defcustom waymacs-pointer-settings nil
  "How touchpads and mice behave, as an alist (DEVICE . SETTINGS).
DEVICE is `touchpad', `mouse' (any other pointing device) or t for
both; the first entry that matches a device applies.  SETTINGS is a
plist:

  :tap                   tapping the touchpad clicks
  :natural-scroll        the content moves the way the fingers do
  :disable-while-typing  the touchpad does nothing while typing
  :left-handed           the buttons are swapped
  :middle-emulation      both buttons at once are a middle click
  :accel-speed           the pointer speed, from -1.0 to 1.0
  :accel-profile         `adaptive', or `flat' for no acceleration
  :click-method          `button-areas' or `clickfinger'
  :scroll-method         `two-finger', `edge', `on-button-down' or `none'

The first five are turned on with t and off with nil.  Settings left
out are libinput's defaults, except that tapping is on.  For example:

  \\='((touchpad :natural-scroll t :accel-speed 0.3)
    (mouse :accel-profile flat))"
  :type '(alist :key-type (choice (const touchpad) (const mouse)
                                  (const :tag "Both" t))
                :value-type (plist :key-type symbol :value-type sexp))
  :initialize #'custom-initialize-default
  :set #'waymacs--set-and-send-settings
  :group 'waymacs)

(defcustom waymacs-internal-output-regexp "\\`\\(eDP\\|LVDS\\|DSI\\)"
  "Regexp matching the names of built-in screens, for `waymacs-workspace-outputs'."
  :type 'regexp
  :group 'waymacs)

(defcustom waymacs-lid-turns-off-screen t
  "Non-nil means closing a laptop's lid turns its screen off.
Only while another monitor is connected: the workspaces of the laptop
screen move to the other monitor.  Opening the lid turns the screen on
again, and the workspaces that belong there (`waymacs-workspace-outputs')
go back.  The screen is the one `waymacs-internal-output-regexp' matches."
  :type 'boolean
  :group 'waymacs)

;;; State

(defvar waymacs--outputs nil
  "Alist of (NAME . PLIST) describing the outputs.")

(defvar waymacs--outputs-off nil
  "Names of the monitors turned off, with the lid closed.")

(defvar waymacs--lid-closed nil
  "Non-nil while the laptop lid is closed.")

(defvar waymacs--sent-settings nil
  "Settings sent to the compositor, an alist ((COMMAND TARGET) . WORDS).")

;;; Monitors

(defun waymacs--internal-output-p (name)
  "Non-nil if monitor NAME is a laptop's own screen."
  (string-match-p waymacs-internal-output-regexp name))

(defun waymacs--output-matches-p (output name)
  "Non-nil if OUTPUT, a key of `waymacs-workspace-outputs', means monitor NAME."
  (pcase output
    ('internal (string-match-p waymacs-internal-output-regexp name))
    ('external (not (string-match-p waymacs-internal-output-regexp name)))
    (_ (equal output name))))

(defun waymacs--update-lid ()
  "Turn the laptop screen off or on as `waymacs-lid-turns-off-screen' says.
Off while the lid is closed and another monitor is on; on otherwise."
  (let* ((names (mapcar #'car waymacs--outputs))
         (external (cl-remove-if #'waymacs--internal-output-p names)))
    (if (and waymacs-lid-turns-off-screen waymacs--lid-closed external)
        (dolist (name (cl-remove-if-not #'waymacs--internal-output-p names))
          (waymacs--send "output-enable" name 0))
      (dolist (name waymacs--outputs-off)
        (waymacs--send "output-enable" name 1))
      (setq waymacs--outputs-off nil))))

;;; Sending the settings

(defun waymacs--configure-keyboard ()
  "Send the keyboard options to the compositor."
  (when (or waymacs-xkb-layout waymacs-xkb-variant waymacs-xkb-options)
    (waymacs--send "xkb" (or waymacs-xkb-layout "-") (or waymacs-xkb-variant "-")
                   (or waymacs-xkb-options "-")))
  (when waymacs-keyboard-repeat
    (waymacs--send "repeat" (car waymacs-keyboard-repeat) (cdr waymacs-keyboard-repeat))))

(defun waymacs--settings-words (settings)
  "SETTINGS, a plist, as the compositor's NAME=VALUE words."
  (cl-loop for (key value) on settings by #'cddr
           collect (format "%s=%s" (string-remove-prefix ":" (symbol-name key))
                           (pcase value
                             ('t 1)
                             ('nil 0)
                             (`(,x . ,y) (format "%s,%s" x y))
                             (_ value)))))

(defun waymacs--send-settings-of (command target settings)
  "Send COMMAND for TARGET with SETTINGS, a plist, unless sent already."
  (let ((key (list command target))
        (words (waymacs--settings-words settings)))
    (unless (equal words (alist-get key waymacs--sent-settings 'unsent nil #'equal))
      (setf (alist-get key waymacs--sent-settings nil nil #'equal) words)
      (waymacs--send command target words))))

(defun waymacs--send-settings ()
  "Send `waymacs-output-settings' and `waymacs-pointer-settings' that changed."
  (dolist (output waymacs--outputs)
    (let ((name (car output)))
      (waymacs--send-settings-of
       "output-settings" name
       (cdr (cl-find-if (lambda (entry)
                          (or (eq (car entry) t)
                              (waymacs--output-matches-p (car entry) name)))
                        waymacs-output-settings)))))
  (dolist (device '(touchpad mouse))
    (waymacs--send-settings-of
     "pointer-settings" device
     (cdr (cl-find-if (lambda (entry) (memq (car entry) (list t device)))
                      waymacs-pointer-settings)))))

(provide 'waymacs-devices)
;;; waymacs-devices.el ends here
