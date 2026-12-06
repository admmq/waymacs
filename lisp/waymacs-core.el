;;; waymacs-core.el --- Connection and shared state  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; The customization group, the connection to the compositor, and what
;; an application buffer knows about its window.

(defgroup waymacs nil
  "Emacs as a Wayland window manager."
  :group 'environment
  :prefix "waymacs-")

;;; State

(defvar waymacs--process nil
  "The connection to the compositor.")

(defvar waymacs--buffers (make-hash-table)
  "Application window id -> buffer.")

(defvar waymacs--floating-focus nil
  "Id of the floating window that has the focus, if any.")

(defvar-local waymacs--id nil
  "Id of the application window of this buffer.")

(defvar-local waymacs-app-id nil
  "The application id (Wayland app_id) of this buffer's window.")

(defvar-local waymacs-title nil
  "The title of this buffer's application window.")

(defvar-local waymacs-pid nil
  "The process id of this buffer's application.")

(defvar-local waymacs--floating nil
  "Non-nil if this buffer's window floats.")

(defvar-local waymacs--fullscreen nil
  "Non-nil if this buffer's window is fullscreen.")

(defvar-local waymacs--char-mode nil
  "Non-nil if this buffer's window is in char mode.")

(defvar-local waymacs--close-requested nil
  "Non-nil once the application was asked to close.")

;;; Connection

(defun waymacs--connected-p ()
  "Return non-nil if connected to the compositor."
  (process-live-p waymacs--process))

(defun waymacs--send (&rest args)
  "Send a command made of ARGS (atoms or lists of atoms) to the compositor."
  (when (waymacs--connected-p)
    (process-send-string
     waymacs--process
     (concat (mapconcat (lambda (arg) (format "%s" arg)) (flatten-tree args) " ")
             "\n"))))

;;; Application buffers

(defun waymacs--buffer (id)
  "Return the live buffer of application window ID, or nil."
  (let ((buffer (and id (gethash id waymacs--buffers))))
    (and (buffer-live-p buffer) buffer)))

(defun waymacs--window-id (&optional window)
  "Id of the application shown in WINDOW, or nil."
  (buffer-local-value 'waymacs--id (window-buffer window)))

(defun waymacs--current-buffer ()
  "Buffer of the application that commands act on, or nil.
That is the focused floating window, else the one in the selected window."
  (or (waymacs--buffer waymacs--floating-focus)
      (and (waymacs--window-id) (window-buffer))))

(defun waymacs--current-id ()
  "Id of the application that commands act on, or signal an error."
  (let ((buffer (or (waymacs--current-buffer) (user-error "Not an application window"))))
    (buffer-local-value 'waymacs--id buffer)))

(provide 'waymacs-core)
;;; waymacs-core.el ends here
