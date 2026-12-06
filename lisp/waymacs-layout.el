;;; waymacs-layout.el --- Layout and focus  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; An application is shown where an Emacs window shows its buffer.
;; `waymacs--sync' sends the compositor what changed: where applications
;; are, the workspaces, the minibuffer, which window has the keyboard.

(require 'cl-lib)
(require 'subr-x)
(require 'waymacs-core)
(require 'waymacs-workspace)

;;; State

(defvar waymacs--last-layout nil
  "The last layout command sent.")

(defvar waymacs--last-focus nil
  "The last focus request sent, as (ID . FRAME-P).")

(defvar waymacs--last-window nil
  "The selected window when the focus was last computed.")

(defvar waymacs--floating-keys nil
  "Non-nil while a floating window has the keyboard.")

(defvar waymacs--pending-display nil
  "New application buffers waiting for the minibuffer to exit.")

(defvar waymacs--last-minibuffer nil
  "The last minibuffer position sent, as (FRAME-ID . TOP).")

(defvar waymacs--last-workspaces nil
  "The last workspace numbers sent, as a list of FRAME-ID NUMBER ...")

(defvar waymacs--shown-windows nil
  "Windows that showed an application at the last sync.")

(defvar waymacs--sync-timer nil
  "Timer for a focus update postponed by pending input.")

;;; Layout

(defun waymacs--frame-offset (frame)
  "Offset (DX . DY) of FRAME's native area inside its window."
  (let ((outer (frame-edges frame 'outer-edges))
        (native (frame-edges frame 'native-edges)))
    (cons (- (nth 0 native) (nth 0 outer))
          (- (nth 1 native) (nth 1 outer)))))

(defun waymacs--window-rect (window offset)
  "List (X Y W H): WINDOW's text area, OFFSET being its frame's offset."
  (pcase-let* ((`(,left ,top ,right ,bottom) (window-inside-pixel-edges window))
               ;; Before Emacs 31 the body edges ignore the tab line.
               (tab-line (if (< emacs-major-version 31)
                             (window-tab-line-height window)
                           0)))
    (list (+ (car offset) left) (+ (cdr offset) top tab-line)
          (- right left) (- bottom top tab-line))))

(defun waymacs--layout ()
  "The layout command describing where applications are shown.
Selected windows come first: when a buffer is shown in several windows,
the compositor uses the first one it can."
  (let ((frames (cons (selected-frame) (delq (selected-frame) (frame-list))))
        entries)
    (dolist (frame frames)
      (when-let* ((frame-id (and (frame-visible-p frame)
                                 (frame-parameter frame 'waymacs-id))))
        (let ((offset nil))
          (dolist (window (window-list frame 'never))
            (when-let* ((id (waymacs--window-id window)))
              ;; A window shown in an Emacs window is tiled, not floating.
              (with-current-buffer (window-buffer window)
                (setq waymacs--floating nil))
              (unless offset
                (setq offset (waymacs--frame-offset frame)))
              (push (cons frame-id (cons id (waymacs--window-rect window offset)))
                    entries))))))
    (cons "layout" (nreverse entries))))

(defun waymacs--replace-in-window (window buffer)
  "Show something other than the application BUFFER in WINDOW."
  (let ((switch-to-prev-buffer-skip
         ;; not BUFFER, nor an application shown somewhere else
         (lambda (_window candidate _bury-or-kill)
           (or (eq candidate buffer)
               (and (buffer-local-value 'waymacs--id candidate)
                    (get-buffer-window candidate t))))))
    (switch-to-prev-buffer window))
  (when (eq (window-buffer window) buffer)
    (set-window-buffer window (funcall waymacs-workspace-initial-buffer))))

(defun waymacs--show-applications-once ()
  "Show every application in one window only, as EXWM does.
A Wayland window has one size and position, so it can only be drawn in
one Emacs window; other windows showing its buffer (after `C-x 3', for
example) switch to another buffer.  The selected window keeps it, or
else the window that showed it first."
  (let (windows-of)
    ;; (BUFFER . WINDOWS) for each application shown, in one pass over
    ;; the windows rather than one per application
    (dolist (window (nreverse (window-list-1 nil 'never t)))
      (when (waymacs--window-id window)
        (push window (alist-get (window-buffer window) windows-of))))
    (maphash
     (lambda (_id buffer)
       (let ((windows (alist-get buffer windows-of)))
         (when (cdr windows)
           (let ((keep (if (memq (selected-window) windows)
                           (selected-window)
                         (or (cl-find-if (lambda (window) (memq window windows))
                                         waymacs--shown-windows)
                             (car windows)))))
             (dolist (window windows)
               (unless (eq window keep)
                 (waymacs--replace-in-window window buffer)))))))
     waymacs--buffers))
  (setq waymacs--shown-windows
        (cl-remove-if-not #'waymacs--window-id (window-list-1 nil 'never t))))

(defun waymacs--display-new (buffer)
  "Show and select BUFFER, a new application window.
It takes the selected window, as in EXWM, unless that window shows
another window of the same program (another Emacs's new frame, say):
that one stays in view and BUFFER goes in another window."
  (let ((pid (buffer-local-value 'waymacs-pid buffer))
        (shown (window-buffer)))
    (if (and pid (> pid 0)
             (buffer-local-value 'waymacs--id shown)
             (eql pid (buffer-local-value 'waymacs-pid shown)))
        (pop-to-buffer buffer '((display-buffer-pop-up-window display-buffer-use-some-window)
                                (inhibit-same-window . t)))
      (pop-to-buffer-same-window buffer))
    ;; no other window to be had: the selected one, then
    (unless (get-buffer-window buffer t)
      (pop-to-buffer-same-window buffer))))

;;; Focus

(defun waymacs--emacs-input-p ()
  "Non-nil if Emacs is reading keys for itself."
  (or (minibufferp (window-buffer (selected-window)))
      overriding-terminal-local-map
      overriding-local-map
      prefix-arg))

(defun waymacs--focus-target ()
  "Where the keyboard should be, as (ID . FRAME-P), or nil."
  (let* ((window (selected-window))
         (frame-id (frame-parameter (window-frame window) 'waymacs-id))
         (id (waymacs--window-id window)))
    ;; Selecting another window takes the focus from a floating window;
    ;; a prompt (M-x...) gives it back when done.
    (unless (or (eq window waymacs--last-window) (window-minibuffer-p window))
      (setq waymacs--last-window window
            waymacs--floating-focus nil))
    (cond ((waymacs--emacs-input-p) (and frame-id (cons frame-id t)))
          ((waymacs--buffer waymacs--floating-focus) (cons waymacs--floating-focus nil))
          (id (cons id nil))
          (frame-id (cons frame-id t)))))

(defun waymacs--after-select-frame (frame &rest _)
  "Show FRAME, after `select-frame-set-input-focus' selected it."
  (when-let* ((id (frame-parameter frame 'waymacs-id)))
    (setq waymacs--floating-focus nil
          waymacs--last-focus (cons id t))
    (waymacs--send "focus" id)))

;;; Telling the compositor

(defun waymacs--sync (&optional force-focus)
  "Send the layout and the focus to the compositor if they changed.
With FORCE-FOCUS, send the focus even if it did not change."
  (when (waymacs--connected-p)
    (waymacs--show-applications-once)
    (let ((layout (waymacs--layout)))
      (unless (equal layout waymacs--last-layout)
        (setq waymacs--last-layout layout)
        (waymacs--send layout)))
    ;; workspace numbers, for status bars
    ;; (a workspace never shown has no id yet: 0)
    (let ((workspaces (cl-loop for frame in (waymacs-workspace-frames)
                               append (list (or (frame-parameter frame 'waymacs-id) 0)
                                            (frame-parameter frame 'waymacs-workspace)))))
      (unless (equal workspaces waymacs--last-workspaces)
        (setq waymacs--last-workspaces workspaces)
        (waymacs--send "workspaces" workspaces)))
    ;; where the minibuffer starts: a fullscreen window leaves it visible
    ;; while Emacs prompts
    (when-let* ((frame (selected-frame))
                (frame-id (frame-parameter frame 'waymacs-id))
                (minibuffer (minibuffer-window frame))
                ((eq (window-frame minibuffer) frame))
                (position (cons frame-id
                                (+ (cdr (waymacs--frame-offset frame))
                                   (nth 1 (window-pixel-edges minibuffer))))))
      (unless (equal position waymacs--last-minibuffer)
        (setq waymacs--last-minibuffer position)
        (waymacs--send "minibuffer" (car position) (cdr position))))
    (let ((target (waymacs--focus-target)))
      (setq waymacs--floating-keys (and target (not (cdr target))
                                        (eql (car target) waymacs--floating-focus)))
      (when (and target (or force-focus (not (equal target waymacs--last-focus))))
        (setq waymacs--last-focus target)
        (waymacs--send "focus" (car target))))))

(defun waymacs--post-command ()
  "Hand the keyboard back to an application once a command is done."
  (when (and waymacs--pending-display (not (active-minibuffer-window)))
    (dolist (buffer (nreverse (prog1 waymacs--pending-display
                                (setq waymacs--pending-display nil))))
      (when (and (buffer-live-p buffer) (not (get-buffer-window buffer 'visible)))
        (waymacs--display-new buffer))))
  (if (input-pending-p)
      ;; More keys are on their way to Emacs; keep the keyboard until
      ;; they are handled, then send the focus.
      (unless waymacs--sync-timer
        (setq waymacs--sync-timer
              (run-with-idle-timer 0 nil (lambda ()
                                           (setq waymacs--sync-timer nil)
                                           (waymacs--sync t)))))
    (waymacs--sync t)))

(provide 'waymacs-layout)
;;; waymacs-layout.el ends here
