;;; waymacs-apps.el --- Application buffers  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Every application window gets a buffer in `waymacs-mode', killed when
;; the window goes away; killing the buffer asks the application to close.

(require 'cl-lib)
(require 'subr-x)
(require 'waymacs-core)
(require 'waymacs-input)
(require 'waymacs-layout)

;;; Customization

(defcustom waymacs-buffer-name-function #'waymacs-buffer-name-default
  "Function returning the name of an application buffer.
It is called in the buffer, where `waymacs-title' and `waymacs-app-id'
are set.  nil means never rename the buffer."
  :type '(choice (const nil) function)
  :group 'waymacs)

(defcustom waymacs-activate-function #'waymacs-activate-default
  "Function called with a buffer whose application asks to be activated.
Applications do that through xdg-activation, e.g. a browser asked to
open a link by another program."
  :type 'function
  :group 'waymacs)

(defcustom waymacs-floating-function #'waymacs-floating-default
  "Function deciding whether a new application window floats.
It is called in the window's buffer, where `waymacs-app-id' and
`waymacs-title' are set, with a plist describing the window:

  :parent      non-nil if it is a dialog of another window
  :modal       non-nil if it is a modal dialog (X11 windows only)
  :fixed-size  non-nil if it cannot be resized
  :type        its X11 window type if that is one of `dialog',
               `utility', `toolbar' and `splash', else nil

A non-nil value makes the window float; nil gives it an Emacs window.
For example, to float pavucontrol as well:

  (setq waymacs-floating-function
        (lambda (properties)
          (or (equal waymacs-app-id \"pavucontrol\")
              (waymacs-floating-default properties))))"
  :type 'function
  :group 'waymacs)

(defcustom waymacs-manage-finish-hook nil
  "Hook run in the buffer of a new application window.
The window is not yet displayed when this runs."
  :type 'hook
  :group 'waymacs)

(defcustom waymacs-update-title-hook nil
  "Hook run in an application buffer after its title changed."
  :type 'hook
  :group 'waymacs)

(defcustom waymacs-update-app-id-hook nil
  "Hook run in an application buffer after its app id changed."
  :type 'hook
  :group 'waymacs)

;;; Application buffers

(defvar-keymap waymacs-mode-map
  :doc "Keymap of `waymacs-mode'.
In line mode the first key of every binding here goes to Emacs,
except keys bound to `waymacs-input-forward-key'."
  "C-c C-k" #'waymacs-input-char-mode
  "C-c C-q" #'waymacs-input-send-next-key
  "C-c C-f" #'waymacs-toggle-fullscreen
  "C-c C-t C-f" #'waymacs-floating-toggle
  ;; Keys that reach Emacs by accident (typed while focus was moving)
  ;; are passed on to the application.
  "<remap> <self-insert-command>" #'waymacs-input-forward-key
  "RET" #'waymacs-input-forward-key "<return>" #'waymacs-input-forward-key
  "TAB" #'waymacs-input-forward-key "<tab>" #'waymacs-input-forward-key
  "DEL" #'waymacs-input-forward-key "<backspace>" #'waymacs-input-forward-key
  "<delete>" #'waymacs-input-forward-key "<escape>" #'waymacs-input-forward-key
  "<left>" #'waymacs-input-forward-key "<right>" #'waymacs-input-forward-key
  "<up>" #'waymacs-input-forward-key "<down>" #'waymacs-input-forward-key
  "<home>" #'waymacs-input-forward-key "<end>" #'waymacs-input-forward-key
  "<prior>" #'waymacs-input-forward-key "<next>" #'waymacs-input-forward-key)

(defvar waymacs--floating-map-alist `((waymacs--floating-keys . ,waymacs-mode-map))
  "Makes `waymacs-mode-map' active while a floating window has the keyboard.
Its buffer is shown in no window, so its own keymap is not.")

(define-derived-mode waymacs-mode nil "Waymacs"
  "Major mode of buffers standing for Wayland application windows.
Displaying the buffer in a window shows the application there.

\\{waymacs-mode-map}"
  (buffer-disable-undo)
  (setq-local buffer-read-only t
              cursor-type nil
              left-fringe-width 0
              right-fringe-width 0
              left-margin-width 0
              right-margin-width 0
              show-trailing-whitespace nil
              mode-line-process '(:eval (waymacs--mode-line-process)))
  (add-hook 'kill-buffer-query-functions #'waymacs--kill-buffer-query nil t))

(defun waymacs--mode-line-process ()
  "Mode line indicator for an application buffer."
  (concat (if waymacs--char-mode " [char]" " [line]")
          (and waymacs--floating " [float]")
          (and waymacs--fullscreen " [full]")))

(defun waymacs-buffer-name-default ()
  "Name an application buffer after its title, or else its app id."
  (cond ((and waymacs-title (not (string-empty-p waymacs-title))) waymacs-title)
        ((and waymacs-app-id (not (string-empty-p waymacs-app-id))) waymacs-app-id)
        (t "*waymacs*")))

(defun waymacs--rename-buffer ()
  "Rename the current application buffer with `waymacs-buffer-name-function'."
  (when waymacs-buffer-name-function
    (rename-buffer (funcall waymacs-buffer-name-function) t)))

(defun waymacs--kill-buffer-query ()
  "Close the application instead of killing its buffer right away.
The buffer goes away once the window does."
  (cond ((not (and waymacs--id (waymacs--connected-p))) t)
        ((and waymacs--close-requested
              (yes-or-no-p "The application did not close; kill it? "))
         (waymacs--send "kill" waymacs--id)
         nil)
        (t (setq waymacs--close-requested t)
           (waymacs--send "close" waymacs--id)
           nil)))

(defun waymacs-activate-default (buffer)
  "Show and select BUFFER, or focus it if it floats.
A buffer shown on another workspace is selected there, which shows that
workspace, as a taskbar click does in other window managers."
  (cond ((buffer-local-value 'waymacs--floating buffer)
         (setq waymacs--floating-focus (buffer-local-value 'waymacs--id buffer)
               waymacs--last-window (selected-window)))
        ((when-let* ((window (get-buffer-window buffer t)))
           (make-frame-visible (window-frame window))
           (select-frame-set-input-focus (window-frame window))
           (select-window window)))
        (t (pop-to-buffer buffer))))

(defun waymacs-floating-default (properties)
  "Float dialogs and windows that cannot be resized.
PROPERTIES describes the window, see `waymacs-floating-function'."
  (or (plist-get properties :parent) (plist-get properties :modal)
      (plist-get properties :fixed-size) (plist-get properties :type)))

;;; Events from the compositor

(defun waymacs--on-new (event)
  "Make a buffer for the application window described by EVENT, a plist."
  (let* ((id (plist-get event :id))
         (old (waymacs--buffer id))
         (buffer (or old (generate-new-buffer "*waymacs*"))))
    (puthash id buffer waymacs--buffers)
    (with-current-buffer buffer
      (unless old
        (waymacs-mode))
      (setq waymacs--id id
            waymacs-app-id (plist-get event :app)
            waymacs-title (plist-get event :title)
            waymacs-pid (plist-get event :pid)
            waymacs--floating (plist-get event :floating))
      (unless old
        (waymacs--rename-buffer)
        (run-hooks 'waymacs-update-app-id-hook 'waymacs-update-title-hook)
        (when (cl-some (lambda (regexp) (string-match-p regexp (or waymacs-app-id "")))
                       waymacs-input-char-mode-apps)
          (waymacs-input--set-char-mode t))
        (waymacs--decide-floating event)
        (run-hooks 'waymacs-manage-finish-hook)))
    (unless (or old (buffer-local-value 'waymacs--floating buffer))
      (if (active-minibuffer-window)
          (push buffer waymacs--pending-display)
        (waymacs--display-new buffer)))))

(defun waymacs--decide-floating (event)
  "Decide with `waymacs-floating-function' whether the new window floats.
EVENT is the compositor's description of the current buffer's window,
which already floats if it appeared while no Emacs was connected.  A
window made to float gets the focus, as new windows do."
  (let ((floating (and (with-demoted-errors "waymacs-floating-function: %S"
                         (funcall waymacs-floating-function event))
                       t)))
    (unless (eq floating (and waymacs--floating t))
      (setq waymacs--floating floating)
      (waymacs--send "float" waymacs--id (if floating 1 0))
      (when floating
        (setq waymacs--floating-focus waymacs--id
              waymacs--last-window (selected-window))))))

(defun waymacs--on-update (event)
  "Record the new app id and title in EVENT."
  (when-let* ((buffer (waymacs--buffer (plist-get event :id))))
    (with-current-buffer buffer
      (let* ((app (plist-get event :app))
             (title (plist-get event :title))
             (app-changed (not (equal app waymacs-app-id)))
             (title-changed (not (equal title waymacs-title))))
        (when (or app-changed title-changed)
          (setq waymacs-app-id app
                waymacs-title title)
          (waymacs--rename-buffer)
          (when app-changed (run-hooks 'waymacs-update-app-id-hook))
          (when title-changed (run-hooks 'waymacs-update-title-hook)))))))

(defun waymacs--on-close (event)
  "Kill the buffer of the window that EVENT says is gone."
  (let* ((id (plist-get event :id))
         (buffer (waymacs--buffer id)))
    (remhash id waymacs--buffers)
    (when (eql waymacs--floating-focus id)
      (setq waymacs--floating-focus nil))
    (when buffer
      (with-current-buffer buffer
        (setq waymacs--id nil))
      ;; Replace it ourselves: `kill-buffer' would put back any previous
      ;; buffer, even an application shown in another window, which would
      ;; then move here.
      (dolist (window (get-buffer-window-list buffer 'never t))
        (waymacs--replace-in-window window buffer))
      (kill-buffer buffer))))

(defun waymacs--on-activate (event)
  "Follow the compositor focusing the window in EVENT (e.g. after a click)."
  (let* ((id (plist-get event :id))
         (buffer (waymacs--buffer id)))
    (setq waymacs--floating-focus nil)
    (cond ((null buffer))
          ((buffer-local-value 'waymacs--floating buffer)
           (setq waymacs--floating-focus id
                 waymacs--last-window (selected-window)))
          ((when-let* ((window (get-buffer-window buffer 'visible)))
             (select-frame (window-frame window))
             (select-window window))))))

(defun waymacs--on-fullscreen (event)
  "Record the fullscreen state in EVENT."
  (when-let* ((buffer (waymacs--buffer (plist-get event :id))))
    (with-current-buffer buffer
      (setq waymacs--fullscreen (plist-get event :state)))
    (force-mode-line-update t)))

;;; Commands

(defun waymacs-toggle-fullscreen ()
  "Toggle fullscreen for the application in the selected window."
  (interactive)
  (with-current-buffer (waymacs--buffer (waymacs--current-id))
    (waymacs--send "fullscreen" waymacs--id (if waymacs--fullscreen 0 1))))

(defun waymacs-floating-toggle ()
  "Float the application in the selected window, or tile the focused floating one."
  (interactive)
  (let* ((id (waymacs--current-id))
         (buffer (waymacs--buffer id)))
    (if (buffer-local-value 'waymacs--floating buffer)
        (progn
          (setq waymacs--floating-focus nil)
          (with-current-buffer buffer (setq waymacs--floating nil))
          (waymacs--send "float" id 0)
          (switch-to-buffer buffer))
      (with-current-buffer buffer (setq waymacs--floating t))
      (waymacs--send "float" id 1)
      (replace-buffer-in-windows buffer)
      (setq waymacs--floating-focus id
            waymacs--last-window (selected-window)))))

(provide 'waymacs-apps)
;;; waymacs-apps.el ends here
