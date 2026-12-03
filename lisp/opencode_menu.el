;;; opencode_menu.el --- OpenCode session panel -*- lexical-binding: t; -*-

;;; Code:

(require 'init_opencode)
(require 'my-ace-window)       ; same key hints and dimming face as M-o
(require 'hl-line)

(defgroup my/opencode-menu nil "OpenCode session panel." :group 'tools)

(defface my/opencode-menu-live '((t :foreground "#eeeeee"))
  "Live session without a visible side window." :group 'my/opencode-menu)
(defface my/opencode-menu-visible '((t :foreground "#e0be80"))
  "Session shown in a side window." :group 'my/opencode-menu)
(defface my/opencode-menu-marked '((t :foreground "#d3a7fa" :weight bold))
  "Selected live session." :group 'my/opencode-menu)
(defface my/opencode-menu-marked-inactive '((t :foreground "#9679ab"))
  "Selected saved session without a live terminal." :group 'my/opencode-menu)

(defconst my/opencode-menu--hints
  '(("Selection" ("↑/↓" "move") ("S-↑/↓" "range") ("C-S-↑/↓" "block")
     ("m/u" "mark/unmark") ("M/U" "all/none"))
    ("Windows" ("w/W" "hide/all") ("s/RET/S" "show/all"))
    ("Sessions" ("n" "new") ("q/Q" "quit/all") ("R" "rename") ("D" "delete"))
    ("Prompt" ("p/i" "send/insert") ("M-key" "stay") ("ESC/C-g" "exit"))))

(defconst my/opencode-menu--compact-hints
  '(("Keys" ("↑/↓ S-↑/↓" "move/range") ("C-S-↑/↓" "block") ("m/u M/U" "mark/clear")
     ("w/W s/RET/S" "hide/show") ("n q/Q" "new/quit") ("R/D" "rename/delete")
     ("p/i M-key ESC" "prompt/stay/exit"))))

(defvar-local my/opencode-menu--rows nil)
(defvar-local my/opencode-menu--marks nil)
(defvar-local my/opencode-menu--pending nil)
(defvar-local my/opencode-menu--directory nil)
(defvar-local my/opencode-menu--region nil)
(defvar-local my/opencode-menu--dims nil)
(defvar-local my/opencode-menu--timer nil)
(defvar-local my/opencode-menu--suspended nil)
(defvar-local my/opencode-menu--notice nil)
(defvar-local my/opencode-menu--question nil)
(defvar-local my/opencode-menu--echoed nil)
(defvar-local my/opencode-menu--render-state nil)
(defvar-local my/opencode-menu--row-end nil)
(defvar-local my/opencode-menu--hints-buffer nil)
(defvar-local my/opencode-menu--border-faces nil)
(defvar-local my/opencode-menu--saved nil)
(defvar-local my/opencode-menu--origin nil)
(defvar-local my/opencode-menu--busy-ids nil)
(defvar-local my/opencode-menu--classifications nil)
(defvar my/opencode-menu--stay nil)
(defconst my/opencode-menu--max-rows 10)

(defun my/opencode-menu--current ()
  (get-text-property (line-beginning-position) 'my/opencode-row))

(defun my/opencode-menu--region-rows ()
  "Return the session rows touched by the active Emacs region."
  (when (use-region-p)
    (let ((end (region-end))
          rows)
      (save-excursion
        (goto-char (region-beginning))
        (while (< (point) end)
          (when-let* ((row (my/opencode-menu--current)))
            (push row rows))
          (forward-line 1)))
      (nreverse rows))))

(defun my/opencode-menu--selected ()
  "Return the union of persistent marks and the region, or the row at point."
  (let ((region (my/opencode-menu--region-rows)))
    (or (cl-loop for row in my/opencode-menu--rows
                 when (or (member (my/opencode--session-key row) my/opencode-menu--marks)
                          (memq row region))
                 collect row)
        (when-let* ((row (my/opencode-menu--current))) (list row)))))

(defun my/opencode-menu--next-line (step)
  "Move STEP session rows without going past the list."
  (interactive "^p")
  (when my/opencode-menu--row-end
    (forward-line step)
    (when (> (point) my/opencode-menu--row-end)
      (goto-char my/opencode-menu--row-end))))

(defun my/opencode-menu--previous-line (step)
  "Move backward STEP session rows."
  (interactive "^p")
  (my/opencode-menu--next-line (- step)))

(defun my/opencode-menu--first ()
  "Go to the first session."
  (interactive "^")
  (goto-char (point-min)))

(defun my/opencode-menu--last ()
  "Go to the end of the last session."
  (interactive "^")
  (when my/opencode-menu--row-end (goto-char my/opencode-menu--row-end)))

(defun my/opencode-menu--forward-block (count)
  "Move across COUNT consecutive session blocks, keeping native Shift selection."
  (interactive "^p")
  (when my/opencode-menu--row-end
    (let* ((forward (> count 0))
           (step (if forward 1 -1)))
      ;; A newly started linewise region includes the starting row in both
      ;; directions. Do not move an anchor from an existing selection.
      (when (and mark-active (eql (mark t) (point)) (/= count 0))
        (set-marker (mark-marker) (if forward (line-beginning-position)
                                    (line-end-position))))
      (dotimes (_ (abs count))
        (when-let* ((row (my/opencode-menu--current)))
          (let ((group (my/opencode--session-group row))
                (edge (point)))
            ;; From a block boundary, continue into the adjacent block even
            ;; with an active mark. Up from the first row always goes up.
            (when (and (or (not forward) (eolp))
                       (= (forward-line step) 0)
                       (when-let* ((next (my/opencode-menu--current)))
                         (not (eq group (my/opencode--session-group next)))))
              (setq group (my/opencode--session-group (my/opencode-menu--current))
                    edge (point)))
            (goto-char edge)
            (while (and (= (forward-line step) 0)
                        (not (eobp))
                        (when-let* ((next (my/opencode-menu--current)))
                          (eq group (my/opencode--session-group next))))
              (setq edge (point)))
            (goto-char edge)
            (goto-char (if forward (line-end-position) (line-beginning-position)))))))))

(defun my/opencode-menu--backward-block (count)
  "Move backward across COUNT session blocks."
  (interactive "^p")
  (my/opencode-menu--forward-block (- count)))

(defun my/opencode-menu--mark (mark)
  "Apply MARK to every region row, or the current row."
  (let* ((region (my/opencode-menu--region-rows))
         (rows (or region (when-let* ((row (my/opencode-menu--current))) (list row)))))
    (dolist (row rows)
      (let ((key (my/opencode--session-key row)))
        (if mark
            (cl-pushnew key my/opencode-menu--marks :test #'equal)
          (setq my/opencode-menu--marks (remove key my/opencode-menu--marks)))))
    (if region (deactivate-mark)
      (my/opencode-menu--next-line 1))))

(defun my/opencode-menu--undim ()
  (mapc #'delete-overlay my/opencode-menu--dims)
  (setq my/opencode-menu--dims nil))

(defun my/opencode-menu--dim (windows)
  "Dim only WINDOWS, even when one terminal is displayed in several places."
  (unless (equal windows (mapcar (lambda (ov) (overlay-get ov 'window)) my/opencode-menu--dims))
    (my/opencode-menu--undim)
    (setq my/opencode-menu--dims
          (mapcar (lambda (window)
                    (with-current-buffer (window-buffer window)
                      (let ((ov (make-overlay (point-min) (point-max) nil nil t)))
                        (overlay-put ov 'window window)
                        (overlay-put ov 'face 'aw-background-face)
                        (overlay-put ov 'priority '(nil . 20))
                        ov)))
                  windows))))

(defun my/opencode-menu--clean-text (text)
  (string-trim (replace-regexp-in-string "[[:cntrl:]]+" " " text)))

(defun my/opencode-menu--row-fields (row windows states)
  "Return ROW's status badges, project, title and model as display strings."
  (let* ((key (my/opencode--session-key row))
         (live (cl-loop for (buffer . state) in states
                        when (equal key (my/opencode--buffer-key buffer state))
                        collect buffer))
         (states (cl-loop for buffer in live for state = (alist-get buffer states)
                          when (and state (equal key (or (alist-get 'id state) buffer)))
                          collect state))
         (visible (or (cl-some (lambda (window) (memq (window-buffer window) live)) windows)
                      (cl-some (lambda (buffer) (get-buffer-window buffer 'visible)) live)))
         (busy (and live (my/opencode--busy-p key states my/opencode-menu--busy-ids)))
         (marked (member key my/opencode-menu--marks))
         (deleting (memq row my/opencode-menu--pending))
         (mark-face (if live 'my/opencode-menu-marked 'my/opencode-menu-marked-inactive))
         (face (cond (deleting '(bold error))
                     (busy 'success)
                     (marked mark-face)
                     (visible 'my/opencode-menu-visible)
                     (live 'my/opencode-menu-live)
                     (t 'shadow)))
         (name (or (cl-some (lambda (state) (alist-get 'title state)) states)
                   (my/opencode--session-title row) "Untitled"))
         (directory (my/opencode--session-directory row))
         (project (when directory (file-name-nondirectory (directory-file-name directory))))
         (model (or (cl-some (lambda (state) (alist-get 'model state)) states)
                    (my/opencode--session-model row)))
         (model-id (if (stringp model) model
                     (or (alist-get 'id model) (alist-get 'modelID model)))))
    (list (concat " "
                  (propertize (if visible "●" " ") 'face (if deleting 'error 'my/opencode-menu-visible))
                  " " (propertize (if busy "●" " ") 'face (if deleting 'error 'success))
                  " " (propertize (if marked "*" " ") 'face (if deleting 'error mark-face))
                  "  ")
          (propertize (my/opencode-menu--clean-text (or project "")) 'face face)
          (propertize (my/opencode-menu--clean-text name) 'face face)
          (propertize (my/opencode-menu--clean-text (or model-id ""))
                      'face (if deleting 'error 'shadow)))))

(defun my/opencode-menu--column-widths (rows width)
  "Allocate WIDTH display columns to the project, title and model in ROWS."
  (let ((project 0) (title 0) (model 0))
    (pcase-dolist (`(,_ ,project-text ,title-text ,model-text) rows)
      (setq project (max project (string-width project-text))
            title (max title (string-width title-text))
            model (max model (string-width model-text))))
    ;; Eight columns for badges, three for each separator, two for brackets.
    (let* ((available (max 1 (- width 8)))
           (project-width (if (>= available 14) (min project (/ available 4)) 0))
           (remaining (- available project-width (if (> project-width 0) 3 0)))
           (model-width (if (>= remaining 12)
                            (min model (max (/ (- remaining 5) 2) (- remaining 5 title)))
                          0)))
       (list project-width
            (max 1 (min title (- remaining model-width (if (> model-width 0) 5 0))))
            model-width))))

(defun my/opencode-menu--format-row (fields widths)
  "Format FIELDS with the shared column WIDTHS."
  (pcase-let* ((`(,badges ,project ,title ,model) fields)
               (`(,project-width ,title-width ,model-width) widths)
               (separator (propertize " · " 'face 'shadow))
               (name (truncate-string-to-width title title-width nil nil "…")))
    (concat badges
            (when (> project-width 0)
              (concat (truncate-string-to-width project project-width nil ?\s "…") separator))
            name
            (when (> model-width 0)
              (concat (make-string (max 0 (- title-width (string-width name))) ?\s)
                      separator
                      (if (string-empty-p model)
                          (propertize "—" 'face 'shadow)
                        (propertize
                         (concat "[" (truncate-string-to-width model model-width nil nil "…") "]")
                         'face (get-text-property 0 'face model))))))))

(defun my/opencode-menu--hint-lines (width height)
  (let ((lines (split-string (my/aw-hints-text my/opencode-menu--hints width) "\n")))
    (if (<= (length lines) height)
        lines
      (split-string (my/aw-hints-text my/opencode-menu--compact-hints width) "\n"))))

(defun my/opencode-menu--draw-hints (window)
  "Fill the separate, non-selectable hints pane."
  (when window
    (let* ((right (max 1 (- (window-body-width window) 3)))
           (height (max 1 (window-body-height window))))
      (with-current-buffer (window-buffer window)
        (unless (equal my/opencode-menu--render-state (list right height))
          (setq my/opencode-menu--render-state (list right height))
          (let ((inhibit-read-only t)
                (hints (my/opencode-menu--hint-lines right height)))
            (erase-buffer)
            (insert (mapconcat (lambda (line)
                                 (concat "  " (truncate-string-to-width line right)))
                               (seq-take hints height) "\n"))
            (goto-char (point-min))))))))

(defun my/opencode-menu--location (position)
  "Return POSITION as a zero-based line and a character offset or `end'."
  (save-excursion
    (goto-char position)
    (cons (1- (line-number-at-pos))
          (if (and (eolp) (not (bolp))) 'end
            (- (point) (line-beginning-position))))))

(defun my/opencode-menu--goto (location)
  "Go to LOCATION as returned by `my/opencode-menu--location'."
  (goto-char (point-min))
  (forward-line (car location))
  (goto-char (if (eq (cdr location) 'end) (line-end-position)
               (min (line-end-position) (+ (point) (cdr location))))))

(defun my/opencode-menu--replace-rows (window rendered)
  "Replace the session text, retaining WINDOW's point, mark and scroll position."
  (let ((position (my/opencode-menu--location (window-point window)))
        (anchor (and (mark t) (my/opencode-menu--location (mark t))))
        (start (my/opencode-menu--location (window-start window)))
        (inhibit-read-only t)
        ;; Repainting status/mark faces shouldn't deactivate the real region.
        (deactivate-mark nil))
    (erase-buffer)
    (insert (string-join rendered "\n"))
    (setq my/opencode-menu--row-end (and my/opencode-menu--rows (point-max)))
    (when anchor (my/opencode-menu--goto anchor) (set-marker (mark-marker) (point)))
    (my/opencode-menu--goto start)
    (set-window-start window (point) t)
    (my/opencode-menu--goto position)
    (set-window-point window (point))))

(defun my/opencode-menu--header ()
  "Show whether there are more sessions below the visible list."
  (let ((end (window-end (selected-window) t)))
    (concat (propertize " Sessions" 'face '(bold which-key-note-face))
            (when (and end (< end (point-max)))
              (propertize "  ↓ more" 'face 'shadow)))))

(defun my/opencode-menu--classification (entry)
  "Return the key and current group of a terminal from ENTRY."
  (pcase-let* ((`(,buffer . ,state) entry)
               (key (my/opencode--buffer-key buffer state)))
    (cons key (my/opencode--group (get-buffer-window buffer 'visible) t
                                  (my/opencode--busy-p key (list state)
                                                      my/opencode-menu--busy-ids)))))

(defun my/opencode-menu--paint ()
  "Refresh session faces and dim the unselected OpenCode windows."
  (when-let* ((window (get-buffer-window (current-buffer) t)))
    (let* ((states (mapcar (lambda (buffer) (cons buffer (my/opencode--buffer-state buffer)))
                          (my/opencode--buffers)))
           (groups (mapcar #'my/opencode-menu--classification states))
           (reorder (and (not (or (use-region-p) my/opencode-menu--pending))
                         (not (equal groups my/opencode-menu--classifications))))
           (current (and reorder (my/opencode-menu--current)))
           (location (and current (my/opencode-menu--location (point)))))
      (when reorder
        (setq my/opencode-menu--classifications groups
              my/opencode-menu--rows (my/opencode--session-rows
                                     my/opencode-menu--saved my/opencode-menu--origin
                                     my/opencode-menu--busy-ids)))
       (pcase-let* ((hints (and (buffer-live-p my/opencode-menu--hints-buffer)
                               (get-buffer-window my/opencode-menu--hints-buffer (window-frame window))))
                    (left (max 1 (1- (window-body-width window))))
                   (rows my/opencode-menu--rows)
                   (windows (with-selected-window window
                              (my/opencode--windows (mapcar #'car states))))
                   (selected (or my/opencode-menu--pending
                                 (and current (not my/opencode-menu--marks) (list current))
                                 (my/opencode-menu--selected)))
                   (render-state (list left rows states groups (mapcar #'window-buffer windows)
                                        my/opencode-menu--marks my/opencode-menu--pending
                                        my/opencode-menu--busy-ids)))
         (when (or (not (equal render-state my/opencode-menu--render-state))
                   (> (window-total-height window) (1+ my/opencode-menu--max-rows)))
           (let ((delta (- (my/opencode-menu--height rows hints) (window-total-height window))))
             (unless (zerop delta) (window-resize-no-error window delta nil 'safe))))
         (my/opencode-menu--dim
         (cl-remove-if
          (lambda (win)
            (let ((buffer (window-buffer win)))
              (cl-find (my/opencode--buffer-key buffer (alist-get buffer states))
                       selected :key #'my/opencode--session-key :test #'equal)))
          windows))
        (unless (equal render-state my/opencode-menu--render-state)
           (let* ((fields (mapcar (lambda (row) (my/opencode-menu--row-fields row windows states))
                                  rows))
                  (widths (my/opencode-menu--column-widths fields left))
                  (rendered (or (cl-mapcar (lambda (row columns)
                                             (propertize (my/opencode-menu--format-row columns widths)
                                                         'my/opencode-row row))
                                           rows fields)
                                (list (propertize "  No sessions" 'face 'shadow)))))
            (my/opencode-menu--replace-rows window rendered)
            (when-let* ((current current)
                        (index (cl-position (my/opencode--session-key current) rows
                                            :key #'my/opencode--session-key :test #'equal)))
              (my/opencode-menu--goto (cons index (cdr location)))
              (set-window-point window (point)))
            (setq my/opencode-menu--render-state render-state)))
         (my/opencode-menu--draw-hints hints)))))

(defun my/opencode-menu--echo (&optional force)
  "Draw the single OpenCode status line like `my/ace-window'."
  (when (and my/opencode-menu--notice (>= (float-time) (cdr my/opencode-menu--notice)))
    (setq my/opencode-menu--notice nil))
  (when (and (eq (current-buffer) (window-buffer (selected-window)))
             (not (active-minibuffer-window))
             (or force (member (current-message) (list nil my/opencode-menu--echoed))))
    (let* ((separator (propertize "  · " 'face 'shadow))
           (line (concat (propertize "C-c c ›" 'face 'shadow) " "
                         (propertize "OpenCode" 'face '(bold font-lock-keyword-face))
                         (when my/opencode-menu--question
                           (concat separator (propertize my/opencode-menu--question 'face 'warning)))
                         (when my/opencode-menu--notice
                           (concat separator (car my/opencode-menu--notice)))))
           (width (max 1 (1- (window-max-chars-per-line (minibuffer-window)))))
           (text (truncate-string-to-width line width nil nil "…")))
      (unless (equal-including-properties text (current-message))
        (setq my/opencode-menu--echoed (my/aw-say text))))))

(defun my/opencode-menu--notice (text)
  "Show TEXT next to the action for two seconds, without leaving the menu."
  (setq my/opencode-menu--notice (cons (my/opencode-menu--clean-text text) (+ (float-time) 2)))
  (my/opencode-menu--echo t))

(defun my/opencode-menu--confirm (prompt)
  "Read y/n on the status line, without opening a separate prompt."
  (setq my/opencode-menu--question (concat prompt " (y/n)")
        my/opencode-menu--notice nil)
  (unwind-protect
      (condition-case nil
          (let ((inhibit-message t)
                (resize-mini-windows t))
            (catch 'answer
              (while t
                (my/opencode-menu--echo t)
                (pcase (read-key)
                  ((or ?y ?Y ?н ?Н) (throw 'answer t))
                  ((or ?n ?N ?т ?Т ?\C-g ?\e 'escape) (throw 'answer nil))
                  (key (my/opencode-menu--notice
                        (format "%s does nothing here" (key-description (vector key)))))))))
        (quit nil))
    (setq my/opencode-menu--question nil my/opencode-menu--notice nil)))

(defun my/opencode-menu--delete (rows)
  (unless rows (user-error "No selected sessions"))
  (when (cl-some (lambda (row) (not (my/opencode--session-id row))) rows)
    (user-error "A selected terminal has no saved session; use q to close it"))
  (deactivate-mark)
  (setq my/opencode-menu--pending rows)
  (my/opencode-menu--paint)
  (unwind-protect
      (if (my/opencode-menu--confirm
           (if (cdr rows) (format "Delete %d sessions?" (length rows))
             "Delete this session?"))
          (progn
            (dolist (row rows)
              (let ((buffers (my/opencode--session-live-buffers row)))
                (my/opencode--session-api "delete" (my/opencode--session-id row))
                (mapc #'my/opencode--stop buffers)))
            t)
        (my/opencode-menu--notice "Deletion cancelled")
        nil)
    (setq my/opencode-menu--pending nil)))

(defun my/opencode-menu--rename (rows)
  "Read new titles for ROWS before updating any session."
  (unless rows (user-error "No selected sessions"))
  (when (cl-some (lambda (row) (not (my/opencode--session-id row))) rows)
    (user-error "A selected terminal has no saved session to rename"))
  (let ((updates
         (cl-loop for row in rows
                  for old = (or (my/opencode--session-title row) "")
                  for title = (string-trim
                               (read-string (format "Rename «%s»: "
                                                    (my/opencode-menu--clean-text old))
                                            old))
                  do (when (string-empty-p title) (user-error "A session title cannot be blank"))
                  unless (equal old title)
                  collect (cons (my/opencode--session-id row) title))))
    (dolist (update updates)
      (my/opencode--session-api "patch" (car update) nil "--data"
                                (json-serialize `((title . ,(cdr update))))))
    updates))

(defun my/opencode-menu--active (rows)
  (let ((by-key (make-hash-table :test #'equal)))
    (dolist (buffer (reverse (my/opencode--buffers)))
      (let ((key (my/opencode--buffer-key buffer (my/opencode--buffer-state buffer))))
        (push buffer (gethash key by-key))))
    (cl-loop for row in rows for buffers = (gethash (my/opencode--session-key row) by-key)
             when buffers collect (cons row buffers))))

(defun my/opencode-menu--quit-sessions (rows)
  (let* ((active (or (my/opencode-menu--active rows)
                     (user-error "No running OpenCode sessions selected")))
         (status (condition-case nil (my/opencode--api "get" "/api/session/active")
                   (error nil)))
         (busy (alist-get 'data status))
         (running
          (cl-loop for (row . buffers) in active for id = (my/opencode--session-id row)
                   when (or (and id (assoc-string id busy))
                            (cl-some (lambda (buffer)
                                       (eq (alist-get 'busy (my/opencode--buffer-state buffer)) t))
                                     buffers))
                   collect id)))
    (when (or (and status (not running))
              (my/opencode-menu--confirm
               (if running "Interrupt and quit?"
                 "Agent status unknown. Quit?")))
      (dolist (id (delq nil running))
        (my/opencode--session-api "post" id "interrupt"))
      (dolist (entry active)
        (mapc #'my/opencode--stop (my/opencode--session-live-buffers (car entry))))
      t)))

(defun my/opencode-menu--hide (rows)
  (let ((windows (my/opencode--windows (apply #'append (mapcar #'cdr
                                                               (my/opencode-menu--active rows))))))
    (unless windows (user-error "No open side windows selected"))
    (dolist (window windows)
      (with-current-buffer (window-buffer window)
        (setq my/opencode--hidden (float-time)))
      (if (window-parameter window 'window-side)
          (delete-window window)
        ;; An ace-window swap can move the terminal into the only main window.
        (set-window-dedicated-p window nil)
        (switch-to-prev-buffer window 'bury)
        (when (memq window (my/opencode--windows (my/opencode--buffers)))
          (set-window-buffer window (get-scratch-buffer-create)))))
    t))

(defun my/opencode-menu--hidden-recent (rows)
  (let (best (last-hide 0) (last-use 0))
    (pcase-dolist (`(,row . ,buffers) (my/opencode-menu--active rows))
      (unless (cl-some (lambda (buffer) (get-buffer-window buffer t)) buffers)
        (let ((hidden (apply #'max (mapcar (lambda (buffer)
                                            (buffer-local-value 'my/opencode--hidden buffer))
                                          buffers)))
              (recent (my/opencode--session-recent row)))
          (when (or (not best) (> hidden last-hide)
                    (and (= hidden last-hide) (> recent last-use)))
            (setq best row last-hide hidden last-use recent)))))
    best))

(defun my/opencode-menu--restore-border ()
  "Restore this frame's normal window border colors."
  (pcase my/opencode-menu--border-faces
    (`(,frame . ,faces)
     (when (frame-live-p frame)
       (dolist (face faces)
         (set-face-attribute (car face) frame :foreground (cdr face))))))
  (setq my/opencode-menu--border-faces nil))

(defun my/opencode-menu--tint-border (window)
  "Use the old hint separator color for WINDOW's native border."
  ;; Window borders are frame faces, not buffer text. Restore them whenever
  ;; the panel is removed, including while it makes room for another window.
  (let* ((frame (window-frame window))
         (gray (face-foreground 'shadow frame t))
         (faces (if (> (window-right-divider-width window) 0)
                    '(window-divider window-divider-first-pixel window-divider-last-pixel)
                  '(vertical-border))))
    (when gray
      (setq my/opencode-menu--border-faces
            (cons frame (mapcar (lambda (face)
                                  (cons face (face-attribute face :foreground frame)))
                                faces)))
      (dolist (face faces)
        (set-face-attribute face frame :foreground gray)))))

(defun my/opencode-menu--close-windows ()
  "Temporarily remove both panes without killing the menu buffers."
  (my/opencode-menu--undim)
  (my/opencode-menu--restore-border)
  (when-let* ((hints (and (buffer-live-p my/opencode-menu--hints-buffer)
                         (get-buffer-window my/opencode-menu--hints-buffer))))
    (delete-window hints))
  (when-let* ((window (get-buffer-window (current-buffer))))
    (delete-window window)))

(defun my/opencode-menu--display (menu height)
  "Display MENU and its separate hints at the bottom of the frame."
  (with-current-buffer menu
    (unless (buffer-live-p my/opencode-menu--hints-buffer)
      (setq my/opencode-menu--hints-buffer (generate-new-buffer " *OpenCode keys*"))
      (with-current-buffer my/opencode-menu--hints-buffer
        (special-mode)
         ;; Match the list's header without adding a selectable text row.
         (setq-local mode-line-format nil header-line-format " "
                     truncate-lines t cursor-type nil)
        (display-line-numbers-mode -1)))
    ;; Use adjacent slots after any pre-existing compilation/grep windows.
    (let* ((slots (mapcar (lambda (win) (or (window-parameter win 'window-slot) 0))
                          (cl-remove-if-not (lambda (win) (eq (window-parameter win 'window-side) 'bottom))
                                            (window-list))))
           (slot (if slots (1+ (apply #'max slots)) 0))
           (layout (current-window-configuration))
           (list-window (my/opencode--display menu 'bottom height slot))
           (hints-window (condition-case err
                             (my/opencode--display my/opencode-menu--hints-buffer 'bottom height (1+ slot))
                           (error
                            (set-window-configuration layout)
                            (signal (car err) (cdr err)))))
           (total (+ (window-total-width list-window) (window-total-width hints-window)))
           (delta (- (round (* 0.52 total)) (window-total-width list-window))))
      (ignore-errors (window-resize-no-error list-window delta t))
       (set-window-parameter hints-window 'no-other-window t)
       (set-window-parameter hints-window 'no-mode-line t)
       (my/opencode-menu--tint-border list-window)
      list-window)))

(defun my/opencode-menu--with-space (function)
  "Run FUNCTION without the panel taking space, restoring it if needed."
  (let* ((menu (current-buffer))
         (window (get-buffer-window menu))
         (height (window-total-height window))
         (frame (selected-frame)))
    (setq my/opencode-menu--suspended t)
    (unwind-protect
        (progn
          (my/opencode-menu--close-windows)
          (let (success)
            (unwind-protect
                (progn (funcall function) (setq success t))
              (when (or my/opencode-menu--stay (not success))
                (select-frame frame)
                (select-window (my/opencode-menu--display menu height))))))
      (with-current-buffer menu (setq my/opencode-menu--suspended nil)))))

(defun my/opencode-menu--show (rows all)
  (unless rows (user-error "No sessions selected"))
  (let ((targets (cl-remove-if
                  (lambda (row)
                    (cl-some (lambda (buffer) (get-buffer-window buffer t))
                             (my/opencode--session-live-buffers row)))
                  rows))
        (existing (cl-loop for row in rows
                           thereis (cl-some (lambda (buffer) (get-buffer-window buffer t))
                                           (my/opencode--session-live-buffers row)))))
    (unless (or targets all)
      (setq targets (when-let* ((row (my/opencode-menu--hidden-recent my/opencode-menu--rows)))
                      (list row))))
    (unless (or targets (and existing (not all)))
      (user-error (if all "All running sessions already have windows" "No hidden sessions to show")))
    (my/opencode-menu--with-space
     (lambda ()
       (let (first)
         (dolist (row targets)
           (let ((window
                  (if-let* ((buffer (car (my/opencode--session-live-buffers row))))
                      (my/opencode--display-terminal buffer)
                    (unless all
                      (my/opencode--start (my/opencode--session-directory row)
                                          (my/opencode--session-id row))))))
             (setq first (or first window))))
         (when-let* ((window (or first existing)))
           (unless (eq (selected-frame) (window-frame window))
             (select-frame-set-input-focus (window-frame window)))
           (select-window window)))))))

(defun my/opencode-menu--prompt (rows insert-only)
  (let* ((active (or (my/opencode-menu--active rows)
                     (user-error "No running OpenCode sessions selected")))
         (text (if insert-only
                   (or my/opencode-menu--region (user-error "No editor text selected"))
                 (read-string (format "OpenCode prompt for %d session(s): " (length active))
                              nil t nil t))))
    (unless (string-blank-p text)
      (dolist (entry active)
        (let* ((row (car entry))
               (buffer (car (my/opencode--session-live-buffers row)))
               (id (my/opencode--session-id row)))
          (unless buffer (user-error "A selected session is no longer open"))
          (if insert-only
              (my/opencode--paste buffer text)
            (unless id (user-error "A selected terminal has no session; use n to start one"))
            (my/opencode--session-api "post" id "prompt" "--data" (json-serialize `((text . ,text)))))))
      t)))

(defun my/opencode-menu--busy-sessions ()
  "Get the running agents from the same OpenCode server as the terminals."
  (when (my/opencode--buffers)
    (ignore-errors (alist-get 'data (my/opencode--api "get" "/api/session/active")))))

(defun my/opencode-menu--refresh ()
  "Refresh sessions after an action while retaining the selected session by ID."
  (let ((key (when-let* ((row (my/opencode-menu--current))) (my/opencode--session-key row)))
        (old-line (1- (line-number-at-pos))))
    (setq my/opencode-menu--saved (my/opencode--saved-sessions)
          my/opencode-menu--busy-ids (my/opencode-menu--busy-sessions)
          my/opencode-menu--rows (my/opencode--session-rows
                                 my/opencode-menu--saved my/opencode-menu--origin
                                 my/opencode-menu--busy-ids)
          my/opencode-menu--marks
          (cl-intersection my/opencode-menu--marks
                           (mapcar #'my/opencode--session-key my/opencode-menu--rows)
                           :test #'equal))
    (deactivate-mark)
    (my/opencode-menu--paint)
    (goto-char (point-min))
    (forward-line (or (cl-position key my/opencode-menu--rows
                                  :key #'my/opencode--session-key :test #'equal)
                      (min old-line (max 0 (1- (length my/opencode-menu--rows))))))))

(defun my/opencode-menu--action (command &rest args)
  "Call COMMAND with ARGS and close on success, unless invoked with Meta."
  (let ((menu (current-buffer))
        (my/opencode-menu--stay (memq 'meta (event-modifiers last-command-event))))
    (condition-case err
        (when (apply command args)
          (if my/opencode-menu--stay
              (with-current-buffer menu (my/opencode-menu--refresh))
            (kill-buffer menu)))
      (quit nil)
      (error (when (buffer-live-p menu)
               (with-current-buffer menu (my/opencode-menu--notice (error-message-string err))))))))

(defun my/opencode-menu-mark ()
  "Mark the region or the current OpenCode session."
  (interactive)
  (my/opencode-menu--mark t))
(defun my/opencode-menu-unmark ()
  "Unmark the region or the current OpenCode session."
  (interactive)
  (my/opencode-menu--mark nil))
(defun my/opencode-menu-mark-all ()
  "Mark every OpenCode session in the menu."
  (interactive)
  (setq my/opencode-menu--marks (mapcar #'my/opencode--session-key my/opencode-menu--rows))
  (deactivate-mark))
(defun my/opencode-menu-unmark-all ()
  "Clear all marks and the active region."
  (interactive)
  (setq my/opencode-menu--marks nil)
  (deactivate-mark))
(defun my/opencode-menu-delete ()
  "Delete the selected OpenCode sessions after confirmation."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--delete (my/opencode-menu--selected)))
(defun my/opencode-menu-rename ()
  "Rename the selected OpenCode sessions."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--rename (my/opencode-menu--selected)))
(defun my/opencode-menu-quit ()
  "Quit the selected OpenCode sessions without deleting them."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--quit-sessions (my/opencode-menu--selected)))
(defun my/opencode-menu-quit-all ()
  "Quit all live OpenCode sessions."
  (interactive)
  (my/opencode-menu--action #'my/opencode-menu--quit-sessions (my/opencode--session-rows nil nil)))
(defun my/opencode-menu-hide ()
  "Hide the selected OpenCode windows."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--hide (my/opencode-menu--selected)))
(defun my/opencode-menu-hide-all ()
  "Hide all OpenCode windows on this tab."
  (interactive)
  (my/opencode-menu--action #'my/opencode-menu--hide (my/opencode--session-rows nil nil)))
(defun my/opencode-menu-show ()
  "Show or resume the selected OpenCode sessions."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--show (my/opencode-menu--selected) nil))
(defun my/opencode-menu-show-all ()
  "Show all live OpenCode sessions."
  (interactive)
  (my/opencode-menu--action #'my/opencode-menu--show (my/opencode--session-rows nil nil) t))
(defun my/opencode-menu-new ()
  "Start a new OpenCode session in the origin project."
  (interactive)
  (let ((directory my/opencode-menu--directory))
    (my/opencode-menu--action #'my/opencode-menu--with-space (lambda () (my/opencode-new directory)))))
(defun my/opencode-menu-send ()
  "Send a prompt to the selected OpenCode sessions."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--prompt (my/opencode-menu--selected) nil))
(defun my/opencode-menu-insert ()
  "Insert the captured editor region into selected OpenCode terminals."
  (interactive) (my/opencode-menu--action #'my/opencode-menu--prompt (my/opencode-menu--selected) t))
(defun my/opencode-menu-close ()
  "Close the OpenCode session panel."
  (interactive)
  (kill-buffer))
(defun my/opencode-menu--unknown-key ()
  (interactive)
  (my/opencode-menu--notice (format "%s does nothing here" (key-description (this-command-keys-vector)))))

(defun my/opencode-menu--after-command ()
  (my/opencode-menu--paint)
  (force-mode-line-update)
  (my/opencode-menu--echo t))

(defun my/opencode-menu--cleanup ()
  (my/opencode-menu--undim)
  (my/opencode-menu--restore-border)
  (when (buffer-live-p my/opencode-menu--hints-buffer)
    (kill-buffer my/opencode-menu--hints-buffer))
  (when (and my/opencode-menu--echoed
             (equal my/opencode-menu--echoed (current-message)))
    (my/aw-say nil))
  (when my/opencode-menu--timer (cancel-timer my/opencode-menu--timer)))

(define-derived-mode my/opencode-menu-mode special-mode "OpenCode Menu"
  "Select and manage OpenCode sessions."
  (setq-local mode-line-format nil
              header-line-format '(:eval (my/opencode-menu--header))
              truncate-lines t
              transient-mark-mode t
              shift-select-mode t)
  (buffer-disable-undo)
  (display-line-numbers-mode -1)
  ;; Emacs 31's global mode skips hidden buffers (names beginning with space).
  (hl-line-mode 1)
  (add-hook 'post-command-hook #'my/opencode-menu--after-command nil t)
  (add-hook 'kill-buffer-hook #'my/opencode-menu--cleanup nil t))

;; Remap motions, not their keys. C-Down and M-} are both forward-paragraph
;; by default; Shift and an explicit active mark work through the command loop.
;; Clear old title-only motions when reloading this file in a running Emacs.
(dolist (key '("<remap> <move-end-of-line>" "<remap> <end-of-line>"))
  (keymap-unset my/opencode-menu-mode-map key t))
(dolist (binding '(("<remap> <previous-line>" . my/opencode-menu--previous-line)
                   ("<remap> <next-line>" . my/opencode-menu--next-line)
                   ("<remap> <forward-paragraph>" . my/opencode-menu--forward-block)
                   ("<remap> <backward-paragraph>" . my/opencode-menu--backward-block)
                   ("<remap> <beginning-of-buffer>" . my/opencode-menu--first)
                   ("<remap> <end-of-buffer>" . my/opencode-menu--last)
                   ("<remap> <self-insert-command>" . my/opencode-menu--unknown-key)))
  (keymap-set my/opencode-menu-mode-map (car binding) (cdr binding)))
(dolist (binding '((my/opencode-menu-mark "m" "ь") (my/opencode-menu-unmark "u" "г")
                   (my/opencode-menu-mark-all "M" "Ь") (my/opencode-menu-unmark-all "U" "Г")
                    (my/opencode-menu-rename "R" "К") (my/opencode-menu-delete "D" "В")
                   (my/opencode-menu-quit "q" "й") (my/opencode-menu-quit-all "Q" "Й")
                   (my/opencode-menu-hide "w" "ц") (my/opencode-menu-hide-all "W" "Ц")
                   (my/opencode-menu-show "s" "ы" "RET" "<return>")
                   (my/opencode-menu-show-all "S" "Ы")
                   (my/opencode-menu-new "n" "т") (my/opencode-menu-send "p" "з")
                   (my/opencode-menu-insert "i" "ш") (my/opencode-menu-close "C-g" "<escape>")))
  (dolist (key (cdr binding))
    (keymap-set my/opencode-menu-mode-map key (car binding))
    (unless (memq (car binding) '(my/opencode-menu-mark my/opencode-menu-unmark
                                 my/opencode-menu-mark-all my/opencode-menu-unmark-all
                                 my/opencode-menu-close))
      (keymap-set my/opencode-menu-mode-map (concat "M-" key) (car binding)))))

(defun my/opencode-menu--height (rows &optional hints-window)
  "Fit ROWS and key hints, leaving no more than ten session rows visible."
  (let* ((frame (and hints-window (window-frame hints-window)))
         (limit (min my/opencode-menu--max-rows (max 4 (- (frame-height frame) 11))))
         (right (max 1 (- (if hints-window (window-body-width hints-window)
                            (floor (* 0.48 (frame-width frame)))) 3)))
         (hints (my/opencode-menu--hint-lines right limit)))
    (1+ (min limit (max (length rows) (length hints))))))

(defun my/opencode-menu--decode-escape (fallback)
  "Decode a lone terminal ESC without swallowing Meta key sequences."
  (if (and (derived-mode-p 'my/opencode-menu-mode) (sit-for 0.04))
      [escape]
    fallback))

(defun my/opencode-menu--install-escape ()
  "Enable lone ESC in the panel on the current text terminal."
  (unless (display-graphic-p)
    (let* ((cell (assq ?\e (cdr input-decode-map)))
           (original (if cell (cdr cell) (lookup-key input-decode-map [?\e]))))
      (unless (and (consp original) (memq #'my/opencode-menu--decode-escape original))
        (define-key input-decode-map [?\e]
                    `(menu-item "" ,original :filter my/opencode-menu--decode-escape))))))

;;;###autoload
(defun my/opencode-menu ()
  "Open the OpenCode session panel starting at the first session."
  (interactive)
  (dolist (window (window-list))
    (let ((buffer (window-buffer window)))
      (when (eq (buffer-local-value 'major-mode buffer) 'my/opencode-menu-mode)
        (kill-buffer buffer))))
  (let* ((origin (current-buffer))
         (directory (my/opencode--project-directory))
         (region (and (use-region-p)
                      (buffer-substring-no-properties (region-beginning) (region-end))))
         (saved (my/opencode--saved-sessions))
         (busy (my/opencode-menu--busy-sessions))
         (rows (my/opencode--session-rows saved origin busy))
         (menu (generate-new-buffer " *OpenCode menu*")))
    (condition-case err
        (progn
          (with-current-buffer menu
            (my/opencode-menu-mode)
            (setq my/opencode-menu--directory directory
                  my/opencode-menu--region region
                  my/opencode-menu--saved saved
                  my/opencode-menu--origin origin
                  my/opencode-menu--busy-ids busy
                  my/opencode-menu--rows rows))
          (select-window (my/opencode-menu--display menu (my/opencode-menu--height rows)))
          (my/opencode-menu--install-escape)
          (my/opencode-menu--paint)
          (hl-line-highlight)
          (my/opencode-menu--echo t)
          (setq my/opencode-menu--timer
                (run-with-timer
                 0.4 0.4
                 (lambda ()
                   (when (buffer-live-p menu)
                     (with-current-buffer menu
                       (cond (my/opencode-menu--suspended nil)
                             ((not (get-buffer-window menu t)) (kill-buffer menu))
                             ((not (active-minibuffer-window))
                              (my/opencode-menu--paint)
                              (my/opencode-menu--echo)))))))))
      ((error quit)
       (kill-buffer menu)
       (signal (car err) (cdr err))))))

(provide 'opencode_menu)
;;; opencode_menu.el ends here
