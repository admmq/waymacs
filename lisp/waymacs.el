;;; waymacs.el --- Emacs as a Wayland window manager  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Adam Quandour

;; Author: Adam Quandour <adam.quandour@gmail.com>
;; Version: 0.1
;; Package-Requires: ((emacs "29.1"))
;; Keywords: unix, frames

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; waymacs makes Emacs the window manager of a Wayland session, in the
;; spirit of EXWM.  The `waymacs' program is a small wlroots compositor
;; that starts Emacs (a pgtk build) and lets this package decide
;; everything else:
;;
;; - every application window gets a buffer in `waymacs-mode';
;; - displaying that buffer in an Emacs window places the application
;;   there, so `split-window', `display-buffer-alist', tab-bar
;;   workspaces etc. are the window manager;
;; - the application gets the keyboard while its window is selected,
;;   except for prefix keys (C-x, M-x, ...) and global keys, which go
;;   to Emacs ("line mode").  In "char mode" only global keys do.
;;
;; Put this in your init file and start the `waymacs' program:
;;
;;   (require 'waymacs)
;;   (waymacs-enable)
;;
;; This file connects to the compositor and sets everything up; the
;; rest is in the waymacs-*.el files it loads.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

;; Load the other files from this one's directory (the `waymacs' program
;; loads this file by name), from source if newer than the .elc.
(eval-and-compile
  (let ((load-path (cons (file-name-directory (macroexp-file-name)) load-path))
        (load-prefer-newer t))
    (mapc #'require '(waymacs-core waymacs-input waymacs-devices
                      waymacs-workspace waymacs-layout waymacs-apps))))

(defcustom waymacs-init-hook nil
  "Hook run once waymacs is connected to the compositor."
  :type 'hook
  :group 'waymacs)

;;; Connection

(defvar waymacs--partial ""
  "Input from the compositor not yet terminated by a newline.")

(defun waymacs--filter (_process string)
  "Handle STRING, output of the compositor connection."
  (setq waymacs--partial (concat waymacs--partial string))
  (let (newline)
    (while (setq newline (string-search "\n" waymacs--partial))
      (let ((line (substring waymacs--partial 0 newline)))
        (setq waymacs--partial (substring waymacs--partial (1+ newline)))
        (condition-case-unless-debug err
            (waymacs--dispatch (car (read-from-string line)))
          (error (message "waymacs: %S while handling %s" err line))))))
  (waymacs--sync))

(defun waymacs--sentinel (_process event)
  "Report EVENT, a change in the compositor connection."
  (message "waymacs: connection %s" (string-trim event)))

(defvar waymacs--socket nil
  "The compositor's socket, taken from $WAYMACS_SOCKET at start.")

(defun waymacs--take-socket ()
  "Take the compositor socket out of the environment.
Programs started from Emacs must not see it: another Emacs started
there would otherwise connect and take over the window management."
  (let ((socket (getenv "WAYMACS_SOCKET")))
    (when socket
      (setq waymacs--socket socket)
      (setenv "WAYMACS_SOCKET" nil))
    waymacs--socket))

(defun waymacs--connect ()
  "Connect to the compositor at `waymacs--socket'."
  (when (waymacs--connected-p)
    (delete-process waymacs--process))
  (setq waymacs--partial ""
        waymacs--outputs nil
        waymacs--outputs-off nil
        waymacs--lid-closed nil
        waymacs--last-minibuffer nil
        waymacs--last-workspaces nil
        waymacs--last-layout nil
        waymacs--last-focus nil
        waymacs--sent-settings nil)
  (setq waymacs--process
        (make-network-process :name "waymacs" :family 'local
                              :service waymacs--socket
                              :coding 'utf-8-unix :noquery t
                              :filter #'waymacs--filter
                              :sentinel #'waymacs--sentinel))
  (waymacs--send "hello" (emacs-pid)))

;;; Events from the compositor

(defun waymacs--dispatch (event)
  "Handle EVENT, a list (NAME . PLIST) sent by the compositor."
  (let ((properties (cdr event)))
    (pcase (car event)
      ('new (waymacs--on-new properties))
      ('update (waymacs--on-update properties))
      ('close (waymacs--on-close properties))
      ('activate (waymacs--on-activate properties))
      ('fullscreen (waymacs--on-fullscreen properties))
      ('request-activate
       (when-let* ((buffer (waymacs--buffer (plist-get properties :id))))
         (funcall waymacs-activate-function buffer)))
      ('frame (waymacs--on-frame properties))
      ('frame-placed (waymacs--on-frame-placed properties))
      ('need-frame (waymacs--make-output-frame (plist-get properties :output)))
      ;; clicks in a status bar
      ('workspace-switch (waymacs-workspace-switch (plist-get properties :number)))
      ('workspace-move (waymacs-workspace-move (plist-get properties :number)))
      ('bar (setq waymacs--bar-shows-workspaces (plist-get properties :workspaces))
            (force-mode-line-update t))
      ('output (waymacs--on-output properties)
               (waymacs--update-lid))
      ('output-removed (waymacs--on-output-removed properties))
      ('output-off (cl-pushnew (plist-get properties :name) waymacs--outputs-off
                               :test #'equal))
      ('lid (setq waymacs--lid-closed (plist-get properties :closed))
            (waymacs--update-lid)))))

;;; Commands

(defun waymacs-launch (command)
  "Run the shell COMMAND, typically a graphical application."
  (interactive (list (read-shell-command "$ ")))
  (start-process-shell-command command nil command))

(defun waymacs-reset ()
  "Reset the selected application: line mode, not fullscreen; resync everything."
  (interactive)
  (when-let* ((id (waymacs--window-id)))
    (with-current-buffer (window-buffer)
      (waymacs-input--set-char-mode nil))
    (waymacs--send "fullscreen" id 0))
  (setq waymacs--last-layout nil
        waymacs--floating-focus nil)
  (waymacs-input--update-keys)
  (waymacs--sync t))

(defun waymacs-exit ()
  "End the session: quit the compositor (and with it Emacs)."
  (interactive)
  (when (yes-or-no-p "Quit the waymacs session? ")
    (save-some-buffers)
    (waymacs--send "quit")))

;;; Setup

(defun waymacs--init ()
  "Connect to the compositor and start managing windows."
  (cond
   ((not (waymacs--take-socket))
    (message "waymacs: not started by the waymacs compositor ($WAYMACS_SOCKET unset)"))
   ((not (featurep 'pgtk))
    (display-warning 'waymacs "waymacs needs an Emacs built with --with-pgtk"))
   (t
    (add-to-list 'default-frame-alist '(undecorated . t))
    (dolist (binding waymacs-input-global-keys)
      (global-set-key (car binding) (cdr binding)))
    (waymacs--connect)
    (waymacs-input--update-keys)
    (waymacs--configure-keyboard)
    ;; the pointer settings; a monitor's go once it is announced
    (waymacs--send-settings)
    (add-hook 'post-command-hook #'waymacs--post-command)
    (add-hook 'window-state-change-hook #'waymacs--sync)
    (add-hook 'minibuffer-setup-hook #'waymacs--sync)
    (add-hook 'after-make-frame-functions #'waymacs--tag-frame)
    (advice-add 'select-frame-set-input-focus :after #'waymacs--after-select-frame)
    (add-to-list 'emulation-mode-map-alists 'waymacs--floating-map-alist)
    (let ((waymacs--making-background-frame t))
      (mapc #'waymacs--tag-frame (frame-list)))
    (add-to-list 'global-mode-string waymacs--mode-line-construct t)
    (waymacs--sync t)
    (run-hooks 'waymacs-init-hook))))

;;;###autoload
(defun waymacs-enable ()
  "Make Emacs the window manager of the waymacs session it runs in.
Call this from your init file; it does nothing outside waymacs."
  (waymacs--take-socket)
  (if after-init-time
      (waymacs--init)
    (add-hook 'emacs-startup-hook #'waymacs--init)))

(defun waymacs-disable ()
  "Stop managing windows and disconnect from the compositor."
  (interactive)
  (remove-hook 'emacs-startup-hook #'waymacs--init)
  (remove-hook 'post-command-hook #'waymacs--post-command)
  (remove-hook 'window-state-change-hook #'waymacs--sync)
  (remove-hook 'minibuffer-setup-hook #'waymacs--sync)
  (remove-hook 'after-make-frame-functions #'waymacs--tag-frame)
  (advice-remove 'select-frame-set-input-focus #'waymacs--after-select-frame)
  (setq emulation-mode-map-alists (delq 'waymacs--floating-map-alist emulation-mode-map-alists)
        waymacs--floating-keys nil)
  (setq global-mode-string (delete waymacs--mode-line-construct global-mode-string))
  (when (waymacs--connected-p)
    (delete-process waymacs--process))
  (setq waymacs--process nil))

(provide 'waymacs)
;;; waymacs.el ends here
