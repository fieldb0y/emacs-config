;;; init_opencode.el --- OpenCode in Ghostel side windows -*- lexical-binding: t; -*-

;;; Commentary:
;; One Ghostel terminal per OpenCode instance.  C-c c opens the command menu.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'project)
(require 'subr-x)
(require 'url-util)

(use-package ghostel
  :defer t
  :custom
  (ghostel-keymap-exceptions '("C-c" "C-x" "C-u" "C-h" "M-x" "M-:" "C-\\" "M-o"))
  :hook (ghostel-mode . (lambda () (display-line-numbers-mode -1))))

(declare-function ghostel-exec "ghostel" (buffer program &optional args))
(declare-function ghostel-mode "ghostel" ())
(declare-function ghostel-paste-string "ghostel" (string))
(declare-function ghostel-send-key "ghostel" (key-name &optional mods))
(declare-function ghostel-send-string "ghostel" (string))
(defvar ghostel-query-before-killing)

(defvar-local my/opencode--directory nil
  "Project directory of the OpenCode instance in this buffer.")
(defvar-local my/opencode--process nil
  "Ghostel lifecycle process of the OpenCode instance in this buffer.")
(defvar-local my/opencode--state-file nil
  "Private file in which this OpenCode TUI reports its current route.")
(defvar-local my/opencode--initial-id nil)
(defvar-local my/opencode--used 0)
(defvar-local my/opencode--hidden 0)
(defvar-local my/opencode--clipboard-files nil)

(defconst my/opencode--bridge
  (expand-file-name "../opencode_bridge"
                    (file-name-directory (file-truename (or load-file-name buffer-file-name)))))

(cl-defstruct my/opencode--session
  key id title model directory (recent 0) buffers group)

(defun my/opencode--group (visible live busy)
  "Classify a session by visibility and agent activity."
  (cond (visible (if busy 'visible-busy 'visible))
        (live (if busy 'hidden-busy 'hidden))
        (t 'saved)))

(defun my/opencode--program ()
  "Find OpenCode in PATH or in the official installer's directory."
  (or (executable-find "opencode")
      (let ((path (expand-file-name "~/.opencode/bin/opencode")))
        (and (file-executable-p path) path))
      (user-error "OpenCode not found in PATH or ~/.opencode/bin")))

(defun my/opencode--project-directory ()
  "Return the local project root, or the current directory outside projects."
  (or my/opencode--directory
      (progn
        (when (file-remote-p default-directory)
          (user-error "OpenCode integration requires a local directory"))
        (file-name-as-directory
         (file-truename (if-let* ((project (project-current)))
                            (project-root project)
                          default-directory))))))

(defun my/opencode--live-p (buffer)
  "Return non-nil if BUFFER runs an OpenCode instance managed here."
  (and (buffer-live-p buffer)
       (process-live-p (buffer-local-value 'my/opencode--process buffer))))

(defun my/opencode--buffers ()
  "Return the live OpenCode buffers owned by this Emacs."
  (cl-remove-if-not #'my/opencode--live-p (buffer-list)))

(defun my/opencode--note-window (frame)
  "Record when an OpenCode buffer was selected in FRAME."
  (let ((buffer (window-buffer (frame-selected-window frame))))
    (when (my/opencode--live-p buffer)
      (with-current-buffer buffer (setq my/opencode--used (float-time))))))

(add-hook 'window-selection-change-functions #'my/opencode--note-window)

(defun my/opencode--windows (buffers)
  "Return windows on the current frame and tab showing BUFFERS."
  (cl-remove-if-not (lambda (window) (memq (window-buffer window) buffers))
                    (window-list)))

(defun my/opencode--display (buffer &optional side size requested-slot)
  "Show BUFFER in a dedicated SIDE window of SIZE, optionally at REQUESTED-SLOT."
  (let* ((side (or side 'right))
         (windows (window-list))
         (siblings (cl-remove-if-not
                    (lambda (win) (eq (window-parameter win 'window-side) side))
                    windows)))
    (or (cl-find buffer siblings :key #'window-buffer)
        (let ((slots (mapcar (lambda (win) (window-parameter win 'window-slot)) siblings))
              (slot (or requested-slot 0))
              (layout (current-window-configuration)))
          (while (memq slot slots)
            (cl-incf slot))
          (let ((window
                 (display-buffer-in-side-window
                  buffer `((side . ,side)
                           (slot . ,slot)
                           ,(if (memq side '(left right))
                                (cons 'window-width (or size 0.45))
                              ;; On a small frame with stacked right windows,
                              ;; leave the initial split if the height won't fit.
                              (cons 'window-height
                                    (lambda (win)
                                      (window-resize-no-error
                                       win (- (or size 12) (window-total-height win)) nil 'safe))))
                           (dedicated . t)
                           (window-parameters . ((no-delete-other-windows . t)))))))
            ;; Emacs can reuse a different slot if it cannot split the side.
            (when (or (not window) (memq window windows))
              (set-window-configuration layout)
              (user-error "Not enough room for another OpenCode side window"))
             window)))))

(defun my/opencode--display-terminal (buffer)
  "Reuse BUFFER's window, even if it was moved out of its side slot."
  (or (get-buffer-window buffer)
      (get-buffer-window buffer t)
      (my/opencode--display buffer)))

(defun my/opencode--newline ()
  "Send an explicit Shift+Enter to the OpenCode composer."
  (interactive)
  ;; Ghostel can encode Shift+Enter as plain Enter without keyboard
  ;; protocol negotiation.  OpenCode recognizes this CSI-u sequence.
  (ghostel-send-string "\e[13;2u"))

(defun my/opencode-terminal-paste ()
  "Paste the GUI clipboard into OpenCode, attaching an image when present."
  (interactive)
  (let* ((image
          (when (display-graphic-p)
            (cl-loop for (mime . extension) in '((image/png . ".png") (image/jpeg . ".jpg")
                                                  (image/webp . ".webp") (image/gif . ".gif"))
                     for bytes = (ignore-errors (gui-get-selection 'CLIPBOARD mime))
                     when (and (stringp bytes) (not (string-empty-p bytes)))
                     return (cons extension bytes))))
         (text (and (not image) (display-graphic-p)
                    (ignore-errors (gui-get-selection 'CLIPBOARD 'UTF8_STRING)))))
    (cond
     (image
      (unless my/opencode--state-file (user-error "No live OpenCode terminal"))
      (let* ((coding-system-for-write 'no-conversion)
             (file (make-temp-file
                    (expand-file-name "clipboard_" (file-name-directory my/opencode--state-file))
                    nil (car image) (cdr image))))
        (push file my/opencode--clipboard-files)
        ;; A bracketed paste containing just an image path attaches it in the TUI.
        (ghostel-paste-string file)))
     ((and (stringp text) (not (string-empty-p text))) (ghostel-paste-string text))
     (t (ghostel-send-key "v" "ctrl")))))

(defvar-keymap my/opencode-terminal-mode-map
  "S-<return>" #'my/opencode--newline
  "S-RET" #'my/opencode--newline
  "S-<kp-enter>" #'my/opencode--newline
  "C-v" #'my/opencode-terminal-paste
  "S-<insert>" #'my/opencode-terminal-paste)

(define-minor-mode my/opencode-terminal-mode
  "Use OpenCode's key sequences in this Ghostel buffer only."
  :keymap nil)

;; CUA installs its own emulation map; a regular minor-mode map loses to it.
(defvar my/opencode--terminal-emulation
  `((my/opencode-terminal-mode . ,my/opencode-terminal-mode-map)))
(add-to-ordered-list 'emulation-mode-map-alists 'my/opencode--terminal-emulation 390)

(defun my/opencode--json-file (file &optional object-type)
  "Read FILE as JSON, using OBJECT-TYPE for objects (default: alist)."
  (with-temp-buffer
    (insert-file-contents file)
    (json-parse-buffer :object-type (or object-type 'alist) :null-object nil)))

(defun my/opencode--cli-config ()
  "Keep CLI overrides, disable tabs and load the Emacs-only bridge."
  (let* ((inline (getenv "OPENCODE_CLI_CONFIG_CONTENT"))
         (config (if (and inline (not (string-blank-p inline)))
                     (json-parse-string inline)
                   (make-hash-table :test #'equal)))
         (tabs (gethash "tabs" config))
         (cli-file (expand-file-name "opencode/cli.json"
                                     (or (getenv "XDG_CONFIG_HOME") "~/.config")))
         (plugins (gethash "plugins" config 'inherit)))
    ;; Without this override a plain `opencode' can restore the previous tab.
    (unless (hash-table-p tabs)
      (setq tabs (make-hash-table :test #'equal))
      (puthash "tabs" tabs config))
    (puthash "mode" "off" tabs)
    ;; Inline arrays replace the global value rather than extending it.
    (when (eq plugins 'inherit)
      (setq plugins (and (file-readable-p cli-file)
                         (gethash "plugins" (my/opencode--json-file cli-file 'hash-table)))))
    (puthash "plugins" (vconcat plugins (vector my/opencode--bridge)) config)
    (json-serialize config)))

(defun my/opencode--cleanup-state ()
  "Remove the bridge files belonging to the current terminal."
  (when my/opencode--state-file
    (dolist (file (append my/opencode--clipboard-files
                          (list my/opencode--state-file (concat my/opencode--state-file ".tmp"))))
      (ignore-errors (delete-file file)))
    (ignore-errors (delete-directory (file-name-directory my/opencode--state-file)))))

(defun my/opencode--start (directory id)
  "Start an OpenCode terminal in DIRECTORY for ID and return its window."
  (unless (and (stringp directory) (not (file-remote-p directory))
               (file-directory-p directory))
    (user-error "Session directory no longer exists: %s" (or directory "unknown")))
  (let ((program (my/opencode--program))
        (directory (file-name-as-directory directory))
        (process-environment (copy-sequence process-environment)))
    (setenv "OPENCODE_CLI_CONFIG_CONTENT" (my/opencode--cli-config))
    (require 'ghostel)
    (let ((buffer (generate-new-buffer
                   (format "*opencode[%s]*"
                           (file-name-nondirectory (directory-file-name directory))))))
      (condition-case err
          (let ((window (my/opencode--display buffer)))
            ;; Display before starting Ghostel so the PTY gets the right size.
            (with-current-buffer buffer
              (setq default-directory directory)
              (ghostel-mode)
              (setq-local my/opencode--state-file
                          (expand-file-name "state.json" (make-temp-file "emacs_opencode_" t)))
              (add-hook 'kill-buffer-hook #'my/opencode--cleanup-state nil t)
              (setenv "EMACS_OPENCODE_STATE" my/opencode--state-file)
              (setq my/opencode--process (ghostel-exec buffer program (list "--session" id))
                    my/opencode--directory directory
                    my/opencode--initial-id id
                    my/opencode--used (float-time))
              (my/opencode-terminal-mode 1))
            window)
        ((error quit)
         (kill-buffer buffer)
         (signal (car err) (cdr err)))))))

(defun my/opencode-new (&optional directory)
  "Start a new OpenCode session in DIRECTORY, defaulting to the current project."
  (interactive)
  (let ((directory (or directory (my/opencode--project-directory))))
    (unless (file-directory-p directory)
      (user-error "Project directory no longer exists: %s" directory))
    (let* ((data (alist-get 'data (my/opencode--api
                                  "post" "/api/session" "--data"
                                  (json-serialize `((location . ((directory . ,directory))))))))
           (id (alist-get 'id data)))
      (unless (stringp id)
        (user-error "OpenCode did not return a session ID"))
      (select-window (my/opencode--start directory id)))))

(defun my/opencode--api (method path &rest args)
  "Call OpenCode's METHOD PATH with ARGS using the CLI's service discovery."
  (let ((default-directory (expand-file-name "~"))
        (coding-system-for-read 'utf-8)
        (coding-system-for-write 'utf-8))
    (with-temp-buffer
      (let ((status (apply #'call-process (my/opencode--program) nil '(t nil) nil
                           "api" method path args)))
        (unless (eq status 0)
          (user-error "OpenCode %s %s failed (%s)" (upcase method) path status)))
      (goto-char (point-min))
      (unless (eobp)
        (json-parse-buffer :array-type 'list :object-type 'alist :null-object nil)))))

(defun my/opencode--session-api (method id &optional action &rest args)
  "Call METHOD for session ID, optionally at subresource ACTION."
  (apply #'my/opencode--api method
         (concat "/api/session/" (url-hexify-string id) (when action (concat "/" action)))
         args))

(defun my/opencode--saved-sessions ()
  "Return top-level saved sessions across projects, following the API cursor."
  (let ((args '("--param" "parentID=null" "--param" "limit=100"))
        (seen (make-hash-table :test #'equal))
        sessions next)
    (while args
      (let* ((page (apply #'my/opencode--api "get" "/api/session" args))
             (rows (alist-get 'data page)))
        (dolist (row rows)
          (let ((id (alist-get 'id row)))
            (when (and (stringp id) (not (gethash id seen)))
              (puthash id t seen)
              (push row sessions))))
        (setq next (alist-get 'next (alist-get 'cursor page))
              args (and (>= (length rows) 100) (stringp next)
                        (not (equal args (list "--param" (concat "cursor=" next))))
                        (list "--param" (concat "cursor=" next))))))
    (nreverse sessions)))

(defun my/opencode--buffer-state (buffer)
  "Return BUFFER's last report from its TUI bridge, or nil while it starts."
  (when-let* ((file (buffer-local-value 'my/opencode--state-file buffer)))
    (condition-case nil (my/opencode--json-file file)
      (file-error nil)
      (json-parse-error nil))))

(defun my/opencode--buffer-key (buffer state)
  "Return BUFFER's current session ID, or BUFFER itself on a non-session route."
  (if state
      (or (alist-get 'id state) buffer)
    (or (buffer-local-value 'my/opencode--initial-id buffer) buffer)))

(defun my/opencode--busy-p (key states busy-ids)
  "Return whether KEY is running, preferring the bridge's live server status."
  (let ((reports (cl-remove-if-not (lambda (state) (assq 'running state)) states)))
    (if reports
        (cl-some (lambda (state) (eq (alist-get 'running state) t)) reports)
      (or (and (stringp key) (assoc-string key busy-ids))
          (cl-some (lambda (state) (eq (alist-get 'busy state) t)) states)))))

(defun my/opencode--session-live-buffers (session)
  "Return buffers still showing SESSION, excluding terminals that switched route."
  (let ((key (my/opencode--session-key session)))
    (cl-remove-if-not (lambda (buffer)
                        (equal key (my/opencode--buffer-key buffer (my/opencode--buffer-state buffer))))
                      (my/opencode--buffers))))

(defun my/opencode--session-rows (saved origin &optional busy-ids)
  "Merge SAVED sessions with the live terminals, ranked from ORIGIN."
  (let ((by-key (make-hash-table :test #'equal))
        (states (make-hash-table :test #'equal))
        origin-row)
    (dolist (data saved)
      (let* ((id (alist-get 'id data))
             (time (alist-get 'time data)))
        (puthash id (make-my/opencode--session
                      :key id :id id :title (alist-get 'title data) :model (alist-get 'model data)
                     :directory (alist-get 'directory (alist-get 'location data))
                     :recent (/ (max (or (alist-get 'updated time) 0)
                                     (or (alist-get 'viewed time) 0)) 1000.0))
                 by-key)))
    (dolist (buffer (my/opencode--buffers))
      (let* ((state (my/opencode--buffer-state buffer))
             (key (my/opencode--buffer-key buffer state))
             (row (or (gethash key by-key)
                      (make-my/opencode--session
                       :key key :id (and (stringp key) key)
                       :directory (buffer-local-value 'my/opencode--directory buffer)))))
        (setf (my/opencode--session-title row)
              (or (alist-get 'title state) (my/opencode--session-title row) (buffer-name buffer))
              (my/opencode--session-recent row)
              (max (my/opencode--session-recent row) (buffer-local-value 'my/opencode--used buffer)))
        (when (eq buffer origin) (setq origin-row row))
        (push state (gethash key states))
        (push buffer (my/opencode--session-buffers row))
        (puthash key row by-key)))
    (let ((rows (hash-table-values by-key)))
      (dolist (row rows)
        (let ((buffers (my/opencode--session-buffers row))
              (key (my/opencode--session-key row)))
          (setf (my/opencode--session-group row)
                (my/opencode--group (cl-some (lambda (buffer) (get-buffer-window buffer 'visible)) buffers)
                                    buffers (my/opencode--busy-p key (gethash key states) busy-ids)))))
      (let ((groups (if (and origin-row (eq (my/opencode--session-group origin-row) 'visible))
                        '(visible visible-busy hidden-busy hidden saved)
                      '(visible-busy visible hidden-busy hidden saved))))
        (sort rows
              (lambda (a b)
                (let ((ra (cl-position (my/opencode--session-group a) groups))
                      (rb (cl-position (my/opencode--session-group b) groups)))
                  (cond ((eq a b) nil)
                        ((/= ra rb) (< ra rb))
                        ((eq a origin-row) t)
                        ((eq b origin-row) nil)
                        (t (> (my/opencode--session-recent a) (my/opencode--session-recent b)))))))))))

(defun my/opencode--paste (buffer text)
  "Paste TEXT into BUFFER's OpenCode composer without submitting."
  (unless (my/opencode--live-p buffer)
    (user-error "OpenCode instance is no longer running"))
  (with-current-buffer buffer
    (ghostel-paste-string text)))

(defun my/opencode--stop (buffer)
  "Stop the managed OpenCode terminal in BUFFER, not the OpenCode service."
  (when (my/opencode--live-p buffer)
    (with-current-buffer buffer
      (let ((ghostel-query-before-killing nil))
        (kill-buffer buffer)))))

(autoload 'my/opencode-menu "opencode_menu" "Open the OpenCode session menu." t)
(keymap-global-set "C-c c" #'my/opencode-menu)

(provide 'init_opencode)
;;; init_opencode.el ends here
