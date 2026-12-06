;;; waymacs-workspace.el --- Frames as workspaces  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Quandour
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Every Emacs frame is a workspace with a number (the frame parameter
;; `waymacs-workspace').  A monitor shows one workspace at a time; the
;; compositor shows a frame when it gets the focus.  Workspaces made in
;; the background (to move a window there) are invisible frames until
;; they are first shown.

(require 'cl-lib)
(require 'subr-x)
(require 'waymacs-core)
(require 'waymacs-devices)

;;; Customization

(defcustom waymacs-workspace-initial-buffer #'get-scratch-buffer-create
  "Function returning the buffer a new workspace shows."
  :type 'function
  :group 'waymacs)

(defcustom waymacs-workspace-back-and-forth nil
  "Non-nil means switching to the shown workspace goes to the previous one."
  :type 'boolean
  :group 'waymacs)

(defcustom waymacs-workspace-move-deletes-window t
  "Non-nil means moving a buffer to another workspace deletes its window.
The other windows then take its place, as in tiling window managers.
The window stays when it is the only one of its frame."
  :type 'boolean
  :group 'waymacs)

(defcustom waymacs-workspace-outputs
  '((internal 1 2 3 4 5) (external 6 7 8 9 10))
  "The monitors workspaces belong on, as an alist (OUTPUT . NUMBERS).
OUTPUT is a monitor name such as \"eDP-1\" or \"HDMI-A-1\" (see
`waymacs-workspace-move-to-output'), `internal' for the built-in screen
of a laptop (see `waymacs-internal-output-regexp') or `external' for the
other monitors.  A workspace is made on its monitor, and moves there
when that monitor is connected; while it is not, the workspace lives on
another one.  Workspace 10 is the one on s-0.  Workspaces not listed
are made on the focused monitor; nil assigns none.

The default puts 1 to 5 on a laptop's own screen and 6 to 0 on a
monitor plugged into it; with a single monitor, all are on it."
  :type '(alist :key-type (choice (const :tag "Built-in screen" internal)
                                  (const :tag "Other monitors" external)
                                  (string :tag "Monitor name"))
                :value-type (repeat (integer :tag "Workspace")))
  :group 'waymacs)

(defcustom waymacs-workspace-show-in-mode-line 'auto
  "Whether the mode line lists the workspaces, the shown one in brackets.
`auto' shows them unless a status bar (waybar) does."
  :type '(choice (const :tag "Unless a status bar shows them" auto)
                 (const :tag "Always" t)
                 (const :tag "Never" nil))
  :group 'waymacs)

;;; State

(defvar waymacs--frame-counter 0
  "Counter used to make frame tags.")

(defvar waymacs--making-background-frame nil
  "Non-nil while making a frame that should not be selected.")

(defvar waymacs--bar-shows-workspaces nil
  "Non-nil while a status bar shows the workspaces.")

(defvar waymacs-workspace--previous nil
  "Number of the workspace shown before the current one.")

;;; Frames

(defun waymacs--frame-p (frame)
  "Non-nil if FRAME is a top-level frame on the Wayland display."
  (and (eq (framep frame) 'pgtk)
       (not (frame-parameter frame 'parent-frame))))

(defun waymacs--tag-frame (frame)
  "Title FRAME with a unique tag so the compositor can name it.
Frames made by `waymacs--make-frame' have theirs from the start."
  (when (and (waymacs--frame-p frame)
             (not (frame-parameter frame 'waymacs-tag)))
    (set-frame-parameter frame 'waymacs-tag
                         (format "waymacs-frame-%d" (cl-incf waymacs--frame-counter)))
    (set-frame-parameter frame 'undecorated t)
    ;; Every frame is a workspace.
    (unless (frame-parameter frame 'waymacs-workspace)
      (set-frame-parameter frame 'waymacs-workspace (waymacs-workspace--free-number)))
    (waymacs--title-frame frame)
    ;; Frames made interactively are where the user wants to be, as
    ;; under any window manager.
    (unless waymacs--making-background-frame
      (select-frame frame))))

(defun waymacs--frame-title (tag number output)
  "The title of a new frame tagged TAG, for workspace NUMBER.
It is \"TAG@MONITOR\", and the compositor shows the frame on MONITOR from
the start: OUTPUT if non-nil, else the monitor workspace NUMBER belongs
on (`waymacs-workspace-outputs'), else the focused one."
  (let ((output (or output (waymacs-workspace--output number)
                    (frame-parameter (selected-frame) 'waymacs-output))))
    (concat tag (and output (concat "@" output)))))

(defun waymacs--title-frame (frame)
  "Title FRAME, not yet known to the compositor, with its tag.
See `waymacs--frame-title'."
  (set-frame-parameter frame 'title
                       (waymacs--frame-title (frame-parameter frame 'waymacs-tag)
                                             (frame-parameter frame 'waymacs-workspace)
                                             (frame-parameter frame 'waymacs-output))))

(defun waymacs--on-frame (event)
  "Remember the compositor id of the frame tagged as said in EVENT."
  (dolist (frame (frame-list))
    (when (equal (frame-parameter frame 'waymacs-tag) (plist-get event :tag))
      (let ((id (plist-get event :id)))
        (set-frame-parameter frame 'waymacs-id id)
        (set-frame-parameter frame 'waymacs-output (plist-get event :output))
        (set-frame-parameter frame 'title nil)
        (waymacs-workspace--place frame)
        ;; floating windows moved here before the frame was ever shown
        (dolist (app-id (frame-parameter frame 'waymacs-pending-floating))
          (waymacs--send "assign" app-id id))
        (set-frame-parameter frame 'waymacs-pending-floating nil)))))

(defun waymacs--on-frame-placed (event)
  "Record the monitor that the frame in EVENT is on now."
  (when-let* ((frame (cl-find (plist-get event :id) (frame-list)
                              :key (lambda (frame) (frame-parameter frame 'waymacs-id)))))
    (set-frame-parameter frame 'waymacs-output (plist-get event :output))))

(defun waymacs--make-frame (parameters)
  "Make a frame with PARAMETERS showing `waymacs-workspace-initial-buffer'.
It is not selected.  It is titled with its tag from the start (see
`waymacs--frame-title'), so that it appears on the right monitor."
  (let* ((graphical-frame (if (waymacs--frame-p (selected-frame))
                              (selected-frame)
                            (cl-find-if #'waymacs--frame-p (frame-list))))
         (tag (format "waymacs-frame-%d" (cl-incf waymacs--frame-counter)))
         (parameters `((waymacs-tag . ,tag)
                       (title . ,(waymacs--frame-title
                                  tag (alist-get 'waymacs-workspace parameters)
                                  (alist-get 'waymacs-output parameters)))
                       ,@parameters)))
    (if graphical-frame
        (with-selected-frame graphical-frame
          ;; A new frame shows the current buffer, which must not be an
          ;; application: the application would move to the new frame.
          ;; (Selecting a frame changes the current buffer, so this
          ;; comes after it.)
          (with-current-buffer (funcall waymacs-workspace-initial-buffer)
            (make-frame parameters)))
      (with-current-buffer (funcall waymacs-workspace-initial-buffer)
        (make-frame-on-display (getenv "WAYLAND_DISPLAY") parameters)))))

(defun waymacs--make-output-frame (output)
  "Give OUTPUT, a monitor showing no workspace, a workspace.
The workspaces that belong there (`waymacs-workspace-outputs') move
there, or the first of them is made; else a new workspace is made with
a number that belongs on no monitor."
  (let* ((numbers (waymacs-workspace--numbers-on output))
         (frames (delq nil (mapcar #'waymacs-workspace--frame numbers))))
    (cond (frames (mapc #'waymacs-workspace--place frames))
          (numbers (waymacs--make-frame `((waymacs-workspace . ,(car numbers))
                                          (waymacs-output . ,output))))
          (t (waymacs--make-frame
              `((waymacs-workspace . ,(waymacs-workspace--free-number t))
                (waymacs-output . ,output)))))))

;;; Workspaces

(defun waymacs-workspace-current ()
  "Number of the selected frame's workspace."
  (frame-parameter (selected-frame) 'waymacs-workspace))

(defun waymacs-workspace--frame (number)
  "The frame of workspace NUMBER, or nil."
  (cl-find number (frame-list)
           :key (lambda (frame) (frame-parameter frame 'waymacs-workspace))))

(defun waymacs-workspace-frames ()
  "Frames that are workspaces, by number."
  (sort (cl-remove-if-not (lambda (frame) (frame-parameter frame 'waymacs-workspace))
                          (frame-list))
        (lambda (first second)
          (< (frame-parameter first 'waymacs-workspace)
             (frame-parameter second 'waymacs-workspace)))))

(defun waymacs-workspace--free-number (&optional unassigned)
  "The smallest number no workspace has.
With UNASSIGNED, also one that belongs on no connected monitor."
  (let ((number 1))
    (while (or (waymacs-workspace--frame number)
               (and unassigned (waymacs-workspace--output number)))
      (cl-incf number))
    number))

(defun waymacs-workspace--output (number)
  "The connected monitor workspace NUMBER belongs on, or nil."
  (let ((names (sort (mapcar #'car waymacs--outputs) #'string<)))
    (cl-loop for (output . numbers) in waymacs-workspace-outputs
             when (memq number numbers)
             thereis (cl-find-if (lambda (name) (waymacs--output-matches-p output name))
                                 names))))

(defun waymacs-workspace--numbers-on (name)
  "The workspace numbers that belong on monitor NAME, in order."
  (sort (cl-remove-if-not (lambda (number) (equal (waymacs-workspace--output number) name))
                          (delete-dups (apply #'append
                                              (mapcar #'cdr waymacs-workspace-outputs))))
        #'<))

(defun waymacs-workspace--place (frame)
  "Put FRAME's workspace on the monitor it belongs on, if any.
A frame the compositor does not know yet is placed when it learns about
it (the `frame' event)."
  (when-let* ((id (frame-parameter frame 'waymacs-id))
              (number (frame-parameter frame 'waymacs-workspace))
              (output (waymacs-workspace--output number))
              ((not (equal output (frame-parameter frame 'waymacs-output)))))
    (waymacs--send "frame-place" id output)))

(defun waymacs-workspace--make (number &optional background)
  "Make workspace NUMBER; with BACKGROUND, make it without showing it."
  (waymacs--make-frame `((waymacs-workspace . ,number)
                         ,@(and background '((visibility . nil))))))

(defun waymacs-workspace-switch (number)
  "Show workspace NUMBER, making it on the focused monitor if needed.
A workspace that belongs on a monitor (`waymacs-workspace-outputs') is
made there.
A workspace on another monitor is shown there and gets the focus."
  (interactive "nWorkspace: ")
  (let ((current (waymacs-workspace-current)))
    (when (and (eql number current) waymacs-workspace-back-and-forth
               waymacs-workspace--previous)
      (setq number waymacs-workspace--previous))
    (unless (eql number current)
      (let ((frame (or (waymacs-workspace--frame number)
                       (waymacs-workspace--make number))))
        ;; a workspace made in the background is shown for the first
        ;; time: monitors may have come or gone since it was made
        (unless (frame-parameter frame 'waymacs-id)
          (waymacs--title-frame frame))
        (setq waymacs-workspace--previous current)
        (make-frame-visible frame)
        (select-frame-set-input-focus frame)))))

(defun waymacs-workspace--window-for (frame)
  "The window of FRAME that should receive a moved buffer.
Its selected window, or a new window split from it when that window
shows an application already, so that both stay visible."
  (let ((window (frame-selected-window frame)))
    (if (waymacs--window-id window)
        (or (split-window-sensibly window) (split-window window nil 'right))
      window)))

(defun waymacs--assign-floating (buffer frame)
  "Put the floating window of BUFFER on FRAME's workspace."
  (let ((id (buffer-local-value 'waymacs--id buffer))
        (frame-id (frame-parameter frame 'waymacs-id)))
    (if frame-id
        (waymacs--send "assign" id frame-id)
      ;; the compositor learns about the frame when it is first shown
      (push id (frame-parameter frame 'waymacs-pending-floating))
      (waymacs--send "assign" id 0))))

(defun waymacs-workspace-move (number)
  "Move the selected buffer, or the focused floating window, to workspace NUMBER.
The workspace is made if needed, without showing it.  See also
`waymacs-workspace-move-deletes-window'."
  (interactive "nMove to workspace: ")
  (unless (eql number (waymacs-workspace-current))
    (let ((target (or (waymacs-workspace--frame number)
                      (waymacs-workspace--make number t)))
          (floating (waymacs--buffer waymacs--floating-focus)))
      (if floating
          (progn
            (setq waymacs--floating-focus nil)
            (waymacs--assign-floating floating target))
        (let ((window (selected-window))
              (buffer (window-buffer)))
          (when (minibufferp buffer)
            (user-error "Cannot move the minibuffer"))
          (set-window-buffer (waymacs-workspace--window-for target) buffer)
          (if (and waymacs-workspace-move-deletes-window (not (one-window-p t)))
              (delete-window window)
            (switch-to-prev-buffer window)))))))

(defun waymacs-workspace-move-to-output (output)
  "Move the shown workspace to monitor OUTPUT and show it there."
  (interactive (list (completing-read "Move workspace to monitor: "
                                      (mapcar #'car waymacs--outputs) nil t)))
  (when-let* ((id (frame-parameter (selected-frame) 'waymacs-id)))
    (waymacs--send "frame-output" id output)))

(defun waymacs-workspace-delete ()
  "Delete the shown workspace.  Its applications keep running, hidden."
  (interactive)
  (unless (cdr (waymacs-workspace-frames))
    (user-error "This is the only workspace"))
  (delete-frame))

(dotimes (index 10)
  (let ((number (1+ index)))
    (defalias (intern (format "waymacs-workspace-switch-%d" number))
      (lambda () (interactive) (waymacs-workspace-switch number))
      (format "Show workspace %d." number))
    (defalias (intern (format "waymacs-workspace-move-%d" number))
      (lambda () (interactive) (waymacs-workspace-move number))
      (format "Move the selected buffer or floating window to workspace %d." number))))

;;; Monitors coming and going

(defun waymacs--on-output (event)
  "Remember the monitor described in EVENT.
A monitor just connected gets the workspaces that belong there."
  (let* ((name (plist-get event :name))
         (new (not (assoc name waymacs--outputs))))
    (setf (alist-get name waymacs--outputs nil nil #'equal) event)
    (waymacs--send-settings)
    (when (and new waymacs-workspace-outputs)
      (mapc #'waymacs-workspace--place (waymacs-workspace-frames)))))

(defun waymacs--on-output-removed (event)
  "Forget the monitor in EVENT, unplugged or turned off.
The compositor moved its workspaces to another monitor; those that
belong on a monitor still there (`waymacs-workspace-outputs') go to it."
  (setq waymacs--outputs (assoc-delete-all (plist-get event :name) waymacs--outputs))
  (waymacs--update-lid)
  (mapc #'waymacs-workspace--place (waymacs-workspace-frames)))

;;; The mode line

(defun waymacs-workspace-mode-line ()
  "The workspace list for the mode line, the frame's own in brackets."
  ;; while a mode line is computed its window is the selected one
  (let ((shown (window-frame (selected-window))))
    (mapconcat (lambda (frame)
                 (format (if (eq frame shown) "[%d]" "%d")
                         (frame-parameter frame 'waymacs-workspace)))
               (waymacs-workspace-frames) " ")))

(defun waymacs--mode-line-workspaces ()
  "The workspace list, if `waymacs-workspace-show-in-mode-line' says so."
  (when (if (eq waymacs-workspace-show-in-mode-line 'auto)
            (not waymacs--bar-shows-workspaces)
          waymacs-workspace-show-in-mode-line)
    (waymacs-workspace-mode-line)))

(defconst waymacs--mode-line-construct '(:eval (waymacs--mode-line-workspaces))
  "What `waymacs-workspace-show-in-mode-line' adds to `global-mode-string'.")

(provide 'waymacs-workspace)
;;; waymacs-workspace.el ends here
