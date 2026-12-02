;;; dat401-stage.el --- Typed-looking terminal demos for DAT403 (re:Invent 2026)  -*- lexical-binding: t; -*-

;; The runtime for the talk's demo-it script (dat401-talk.el, generated from
;; TALK.md by generate.py). The aim is a demo that looks live, not a
;; slideshow: no titles, no banners, just terminals and files. It provides:
;;
;;   - panes: vterm buffers for psql A, psql B, a shell, the events viewer and
;;     the load generator, all started in the repo root;
;;   - layouts: one pane, two side by side, or one over another;
;;   - typing at a person's pace and rhythm: an uneven tempo, quick bursts and
;;     slower words, gaps between words and after punctuation, reaching for
;;     shifted keys, the odd pause to think;
;;   - copying, acted out: an id a command needs (<cluster-id>, <job_id>) is
;;     copied from the output above in vterm's copy mode (up, along a word at
;;     a time, select, copy) and pasted, never typed; whole blocks can be
;;     pasted too;
;;   - highlights on terminal output (a JSON field's value) that survive the
;;     terminal redrawing, until cleared;
;;   - files on screen: code narrowed to an excerpt from TALK.md, with the
;;     excerpt's lines highlighted, and the step 4 prompt.
;;
;; Keys while the demo runs: F12 or PgDn (clickers send PgDn) runs the next
;; step; C-u N F12 jumps to step N; M-x dat401-goto jumps to a talk step by
;; name. Any key while typing finishes the current command instantly.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'demo-it)
(require 'ghostel nil t)
(require 'vterm nil t)

(defgroup dat401 nil
  "DAT403 stage demo."
  :group 'tools)

(defcustom dat401-repo
  (file-name-directory (directory-file-name
                        (file-name-directory (or load-file-name buffer-file-name default-directory))))
  "The riv26-codetalk checkout; panes start here."
  :type 'directory)

(defcustom dat401-terminal (if (featurep 'ghostel) 'ghostel 'vterm)
  "The terminal the panes run in: `ghostel' (libghostty, Ghostty's VT engine)
or `vterm' (libvterm)."
  :type '(choice (const ghostel) (const vterm)))

(defcustom dat401-aws-profile "bowes" "AWS_PROFILE for every pane." :type 'string)
(defcustom dat401-aws-region "us-west-2" "AWS_REGION for every pane." :type 'string)
(defcustom dat401-text-scale 2
  "Text scale for files on screen. Terminal panes are never text-scaled: a
scaled vterm can be told the wrong size, which mangles full-screen programs
(the load generator) and can crash Emacs on resize. They get big through
`dat401-big-font' instead."
  :type 'integer)

(defcustom dat401-big-font t
  "Make the whole frame's font big while the demo runs (Doom's
`doom-big-font-mode', or the default face scaled by 1.5)."
  :type 'boolean)

(defvar dat401--saved-height nil "The default face height before the demo, if we changed it.")

(defun dat401--big-font (on)
  (when dat401-big-font
    (cond
     ((fboundp 'doom-big-font-mode) (doom-big-font-mode (if on 1 -1)))
     (on (setq dat401--saved-height (face-attribute 'default :height))
         (set-face-attribute 'default nil :height (round (* 1.5 dat401--saved-height))))
     (dat401--saved-height (set-face-attribute 'default nil :height dat401--saved-height)
                           (setq dat401--saved-height nil)))))

(defcustom dat401-typing-speed 1.0
  "Multiplier on typing delays: 1.0 is a quick typist (about 90-100 words a
minute over a line, unevenly), 0.5 twice as fast, 0 instant."
  :type 'number)

(defcustom dat401-agent-command "claude"
  "What step 4 types to start the AI agent in its frame."
  :type 'string)

(defcustom dat401-agent-ready "shift\\+tab to cycle\\|for shortcuts"
  "Seen in the agent's frame once it's ready for a prompt."
  :type 'regexp)

(defcustom dat401-regions '(us-west-2 us-east-1)
  "The finished app's two Regions, left to right. A pane named after a
Region (`us-west-2') is a terminal set up for that Region."
  :type '(repeat symbol))

(defcustom dat401-wait-timeout 180
  "Seconds to wait for psql to come back before typing the next statement."
  :type 'integer)

(defvar dat401--vars (make-hash-table :test 'equal)
  "Placeholder values, e.g. \"cluster-endpoint\".")

(defvar dat401--section "" "The current talk step (for `dat401-goto').")
(defvar dat401--hurry nil "Non-nil: finish the current command instantly.")
(defvar dat401--fast nil
  "Non-nil while fast-forwarding (`dat401-goto'): commands run for real, at
once, without the show: no highlights, code views, agent or copy animation.")
(defvar dat401--layout nil "The panes on screen, e.g. (a b), or (view) for a file.")
(defvar dat401--steps-index nil "Alist of (TITLE . demo-it step number), from dat401-talk.el.")

;;;; Terminal backend (ghostel or vterm)

(declare-function ghostel-create "ghostel" (&optional name display identity))
(declare-function ghostel-send-string "ghostel" (string))
(declare-function ghostel-paste-string "ghostel" (string))
(declare-function ghostel-send-key "ghostel" (key-name &optional mods))
(declare-function ghostel-clear "ghostel" ())
(declare-function ghostel-copy-mode "ghostel" (&optional sticky))
(declare-function ghostel-readonly-exit "ghostel" ())
(declare-function vterm "vterm" (&optional arg))
(declare-function vterm-send-string "vterm" (string &optional paste-p))
(declare-function vterm-send-return "vterm" ())
(declare-function vterm-send-key "vterm" (key &optional shift meta ctrl accept-proc-output))
(declare-function vterm-clear "vterm" (&optional arg))
(declare-function vterm-copy-mode "vterm" (&optional arg))

(defun dat401--ghostel-p () (eq dat401-terminal 'ghostel))

(defun dat401--term-new (name)
  "A new terminal buffer called NAME running the shell, not yet displayed."
  (if (dat401--ghostel-p)
      (ghostel-create name)
    (save-window-excursion (vterm name))))

(defun dat401--term-send (string &optional paste)
  "Send STRING to the current buffer's terminal; PASTE: as a bracketed paste."
  (if (dat401--ghostel-p)
      (if paste (ghostel-paste-string string) (ghostel-send-string string))
    (vterm-send-string string paste)))

(defun dat401--term-return ()
  (if (dat401--ghostel-p) (ghostel-send-key "return") (vterm-send-return)))

(defun dat401--term-ctrl (key)
  "Send Ctrl-KEY (a one-letter string)."
  (if (dat401--ghostel-p) (ghostel-send-key key "ctrl") (vterm-send-key key nil nil t)))

(defun dat401--term-clear ()
  (if (dat401--ghostel-p) (ghostel-clear) (vterm-clear)))

(defun dat401--term-copy-mode (on)
  "Enter (ON) or leave the terminal's copy mode, without a word in the echo
area: the audience shouldn't see \"Copy mode\" go by."
  (let ((inhibit-message t))
    (if (dat401--ghostel-p)
        (if on
            (unless (eq (bound-and-true-p ghostel--input-mode) 'copy) (ghostel-copy-mode))
          (when (eq (bound-and-true-p ghostel--input-mode) 'copy) (ghostel-readonly-exit)))
      (vterm-copy-mode (if on 1 -1)))))

(defun dat401--wrap-property ()
  "The text property the terminal puts on newlines it added to wrap a line."
  (if (dat401--ghostel-p) 'ghostel-wrap 'vterm-line-wrap))

(defun dat401--kill-terminal (buf)
  "Kill terminal buffer BUF and its processes, never asking (a question in the
minibuffer stops the demo). Ghostel adds a buffer-local kill check, so the
checks are cleared in BUF itself, and every process it owns is told not to
ask. If killing still fails, BUF is just buried: it's off screen anyway."
  (when (buffer-live-p buf)
    (dolist (proc (process-list))
      (when (eq (process-buffer proc) buf)
        (set-process-query-on-exit-flag proc nil)))
    (with-current-buffer buf
      (setq-local kill-buffer-query-functions nil))
    (condition-case nil
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buf))
      (error (bury-buffer buf)))))

;;;; Panes

(defconst dat401--pane-titles
  '((a . "psql A") (b . "psql B") (shell . "shell") (events . "events") (load . "load")
    (claude . "claude")))

(defun dat401--region-pane-p (pane)
  "Is PANE one of the finished app's Regions (a terminal for that Region)?"
  (and pane (symbolp pane)
       (string-match-p "\\`[a-z][a-z]-[a-z]+-[0-9]\\'" (symbol-name pane))))

(defun dat401--buffer-name (pane)
  (format "*%s*" (or (alist-get pane dat401--pane-titles) (symbol-name pane))))

(defun dat401--env (&optional pane)
  "Environment for a new PANE.
AWS settings always; psql settings once the cluster's endpoint is known.
A Region's pane gets that Region and no PGHOST: it pastes its own."
  (append
   (list (concat "AWS_PROFILE=" dat401-aws-profile)
         (concat "AWS_REGION=" (if (dat401--region-pane-p pane) (symbol-name pane) dat401-aws-region))
         ;; No pager: EXPLAIN plans should just print.
         "PSQL_PAGER=cat" "PAGER=cat"
         ;; No zsh "%" partial-line marker when vterm resizes a new pane.
         "PROMPT_EOL_MARK=")
   (when-let* (((not (dat401--region-pane-p pane)))
               (endpoint (gethash "cluster-endpoint" dat401--vars)))
     (list (concat "PGHOST=" endpoint)
           "PGUSER=admin" "PGDATABASE=postgres" "PGSSLMODE=require"))
   ;; Not "inside" another Claude Code session, even if Emacs was started from one.
   (cl-remove-if (lambda (e) (string-match-p "\\`CLAUDE\\(CODE\\|_CODE_ENTRYPOINT\\)=" e))
                 process-environment)))

(defvar-local dat401--this-pane nil "Which pane this buffer is.")
(defvar-local dat401--fresh nil "Non-nil until a new pane's shell has drawn its first prompt.")

(defun dat401--pane (pane)
  "PANE's vterm buffer, created (in the repo root) on first use."
  (let ((name (dat401--buffer-name pane)))
    (or (get-buffer name)
        (let ((default-directory (file-name-as-directory dat401-repo))
              (process-environment (dat401--env pane)))
          (let ((buf (dat401--term-new name)))
            (with-current-buffer buf
              (setq dat401--this-pane pane
                    dat401--fresh t)
              ;; Nothing but the terminal: no header, no mode line naming the pane.
              (setq-local header-line-format nil mode-line-format nil))
            buf)))))

;;;; Layout

(defun dat401--normalize (panes)
  "The layout that shows PANES. The first is the one just asked for: a shell
asked for beside the events viewer replaces it."
  (let ((want (car panes)))
    (cond ((and (null (cdr panes)) (dat401--agent-pane-p (car panes))) panes)
          ((memq 'load panes) (if (memq 'shell panes) '(load shell) '(load)))
          ((cl-some #'dat401--region-pane-p panes)
           (append dat401-regions (when (memq 'shell panes) '(shell))))
          ((memq 'b panes) '(a b))
          ((memq 'claude panes) '(a claude))
          ((and (eq want 'shell) (memq 'shell panes)) '(a shell))
          ((memq 'events panes) '(a events))
          ((memq 'shell panes) '(a shell))
          (t '(a)))))

(defun dat401--strip-lines ()
  "Height of a shell strip along the bottom: a fifth of the frame."
  (max 6 (floor (* 0.2 (window-total-height)))))

(defun dat401-layout (&rest panes)
  "Show PANES: one of (a), (a b), (a shell), (a events), (a claude), (claude),
(load), (load shell), or the two Regions side by side, with or without a
shell along the bottom."
  (let ((panes (dat401--normalize panes)))
    (delete-other-windows)
    (switch-to-buffer (dat401--pane (car panes)))
    (pcase panes
      (`(a b) (set-window-buffer (split-window-right) (dat401--pane 'b)))
      (`(a claude) (set-window-buffer (split-window-right) (dat401--pane 'claude)))
      (`(a events) (set-window-buffer (split-window-right) (dat401--pane 'events)))
      (`(a shell) (set-window-buffer (split-window-below (- (floor (window-total-height) 3)))
                                     (dat401--pane 'shell)))
      (`(load shell) (set-window-buffer (split-window-below (- (dat401--strip-lines)))
                                        (dat401--pane 'shell)))
      ((guard (dat401--region-pane-p (car panes)))
       (when (memq 'shell panes)
         (set-window-buffer (split-window-below (- (dat401--strip-lines))) (dat401--pane 'shell)))
       (set-window-buffer (split-window-right) (dat401--pane (cadr panes)))))
    (setq dat401--layout panes)
    (dat401--tidy panes)))

(defun dat401--tidy (panes)
  "Clear the new PANES once their shell has drawn its first prompt at the size
they're shown at. A pane is created at one size and shown at another, and
the shell's redraw leaves stray lines. Panes with history are left alone."
  (let ((fresh (cl-remove-if-not
                (lambda (p) (buffer-local-value 'dat401--fresh (dat401--pane p))) panes)))
    (when fresh
      (redisplay t)
      (dolist (p fresh)
        (dat401--wait-for (lambda () (dat401--shell-prompt-p p)) 5))
      (dat401--pause-for 0.4)
      (dolist (p fresh)
        (with-current-buffer (dat401--pane p)
          (setq dat401--fresh nil)
          (dat401--term-clear)))
      (dat401--pause-for 0.2))))

(defun dat401--show (pane)
  "Make sure PANE is on screen, switching layout if needed. If the layout's
windows went away (a window closed by a stray key, Doom's Esc, a workspace
switch), put the layout back rather than trust it: a step for a pane with no
window would stop with \"window not live\"."
  (cond ((not (memq pane dat401--layout))
         (apply #'dat401-layout (cons pane (remq 'view dat401--layout))))
        ((not (window-live-p (get-buffer-window (dat401--pane pane))))
         (apply #'dat401-layout dat401--layout))))

(defun dat401-open (pane)
  "Open PANE next to what's on screen (e.g. pane B beside A)."
  (dat401--show pane)
  (select-window (get-buffer-window (dat401--pane pane))))

(defun dat401-close (pane)
  "Take PANE off screen (its session keeps running), e.g. the shell after
the loader, so what's left gets the whole screen."
  (when (memq pane dat401--layout)
    (apply #'dat401-layout (or (remq pane dat401--layout) '(a)))))

(defun dat401-section (title)
  "Note the current talk step (nothing on screen: it should look live)."
  (setq dat401--section title))

;;;; Files on screen

(defface dat401-code-mark
  '((((background dark)) :extend t :background "#2e3b52")
    (t :extend t :background "#fff1c2"))
  "The excerpt's lines.")

(defface dat401-code-dim '((t :inherit shadow))
  "Lines of the file between the excerpt's.")

(defvar dat401--views nil "Buffers made to show files, killed when replaced.")

(defun dat401--mode-for (path)
  "Set the major mode for PATH without its hooks: no LSP, no linters on stage."
  (let* ((m (assoc-default path auto-mode-alist #'string-match))
         (m (if (consp m) (car m) m))
         (modes (delq nil (list (and (functionp m) m)
                                (and (string-match-p "\\.[jt]sx?\\'" path) #'js-mode)
                                #'text-mode))))
    (cl-loop for mode in modes
             until (ignore-errors (delay-mode-hooks (funcall mode)) t))
    (font-lock-mode 1)
    (font-lock-ensure)))

(defun dat401--view (name fill)
  "Show a buffer called NAME full screen, like a file just opened. FILL is
called in it to insert and decorate the contents."
  (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) dat401--views)
  (dat401-unhighlight)
  (let ((buf (generate-new-buffer name)))
    (setq dat401--views (list buf))
    (with-current-buffer buf
      (funcall fill)
      (setq-local cursor-type nil header-line-format nil)
      (text-scale-set dat401-text-scale)
      (set-buffer-modified-p nil)
      (read-only-mode 1)
      (goto-char (point-min)))
    (delete-other-windows)
    (switch-to-buffer buf)
    (set-window-start nil (point-min))
    (setq dat401--layout '(view))))

(defun dat401--line-pos (n)
  "Position of the start of line N (1-based) in the current (widened) buffer."
  (save-excursion (goto-char (point-min)) (forward-line (1- n)) (point)))

(defun dat401-code (file ranges)
  "Open FILE (relative to the repo) full screen, narrowed to RANGES' span.
RANGES are (FIRST . LAST) line numbers: the excerpt TALK.md shows. Those
lines are highlighted; the lines between them are dimmed."
  (unless dat401--fast
   (let ((path (expand-file-name file dat401-repo)))
    (dat401--view
     (file-name-nondirectory file)
     (lambda ()
       (insert-file-contents path)
       (dat401--mode-for path)
       (cl-loop for (a . b) in ranges
                for prev = nil then last
                for last = b
                do (overlay-put (make-overlay (dat401--line-pos a) (dat401--line-pos (1+ b)))
                                'face 'dat401-code-mark)
                when (and prev (> a (1+ prev)))
                do (overlay-put (make-overlay (dat401--line-pos (1+ prev)) (dat401--line-pos a))
                                'face 'dat401-code-dim))
       (narrow-to-region (dat401--line-pos (caar ranges))
                         (dat401--line-pos (1+ (cdar (last ranges)))))
       (setq-local display-line-numbers-widen t)
       (display-line-numbers-mode 1))))))

;;;; The AI agent (step 4)

(defvar dat401--before-agent nil "The layout to put back when the agent closes.")

(defvar dat401--prompts nil
  "The talk's prompts, in order (dat401-talk.el sets it). Each gets its own
agent pane, `claude-1', `claude-2'..., started by `dat401-start'.")

(defvar dat401--current-agent nil "The agent pane on screen, if any.")

(defvar-local dat401--agent-prompt nil "In an agent pane: the prompt pasted into it.")

(defun dat401--agent-pane-p (pane)
  (and pane (symbolp pane) (string-prefix-p "claude" (symbol-name pane))))

(defun dat401--one-line (text)
  "TEXT as one line: an agent prompt must hold no newline (it would submit)."
  (replace-regexp-in-string "[ \t]*\n[ \t\n]*" " " (string-trim text)))

(defun dat401--agent-pane-for (text)
  "The agent pane for prompt TEXT: `claude-N' for the talk's Nth prompt."
  (let ((i (cl-position (dat401--one-line text) (mapcar #'dat401--one-line dat401--prompts)
                        :test #'equal)))
    (if i (intern (format "claude-%d" (1+ i))) 'claude)))

(defun dat401--agent-ready-p (pane text)
  "Is PANE's agent running with TEXT already in its prompt?"
  (let ((buf (get-buffer (dat401--buffer-name pane))))
    (and buf (equal (buffer-local-value 'dat401--agent-prompt buf) (dat401--one-line text)))))

(defun dat401--start-agent (pane text)
  "Show PANE full screen, start the agent in it, and paste TEXT into its
prompt in one go. Nothing is submitted: no Enter, no newline."
  (dat401-layout pane)
  (dat401--ready pane)
  (dat401--type-line pane dat401-agent-command)
  (dat401--wait-for (lambda () (string-match-p dat401-agent-ready (dat401--pane-text pane))) 30)
  (dat401--pause-for 0.6)
  (dat401--send pane (dat401--one-line text) t)
  (dat401--pause-for 0.5)
  (with-current-buffer (dat401--pane pane)
    (setq dat401--agent-prompt (dat401--one-line text))))

(defun dat401--prepare-agents ()
  "Start an agent pane for each of the talk's prompts, its prompt already in
it, then put back what was on screen. `dat401-start' does this before the
talk, so no agent has to start (or update) on stage. Each is shown while it
starts: the terminal only draws what's on screen."
  (let ((layout dat401--layout)
        (dat401-typing-speed 0))
    (cl-loop for text in dat401--prompts
             for i from 1
             for pane = (intern (format "claude-%d" i))
             unless (dat401--agent-ready-p pane text)
             do (dat401--start-agent pane text))
    (apply #'dat401-layout (or layout '(a)))))

(defun dat401-agent (text)
  "Show the agent (Claude Code) full screen with prompt TEXT already in it,
so you can narrate it. `dat401-start' started it; if it isn't running, it's
started now. It's never submitted, and `dat401-quit-agent' closes it."
  (unless dat401--fast
    (dat401-unhighlight)
    (let ((pane (dat401--agent-pane-for text)))
      (setq dat401--hurry nil
            dat401--before-agent (or (cl-remove-if (lambda (p) (or (eq p 'view) (dat401--agent-pane-p p)))
                                                   dat401--layout)
                                     '(a))
            dat401--current-agent pane)
      (if (dat401--agent-ready-p pane text)
          (progn
            (dat401-layout pane)
            ;; The terminal drew it last while it was on screen; draw it now.
            (when (and (dat401--ghostel-p) (fboundp 'ghostel--redraw-now))
              (ghostel--redraw-now (dat401--pane pane) t)))
        (dat401--start-agent pane text)))
    (setq dat401--hurry nil)))

(defun dat401-quit-agent ()
  "Close the agent without submitting anything: put back what was on screen
first, then end the agent, quietly."
  (let ((pane (or dat401--current-agent 'claude)))
    (when (memq pane dat401--layout)
      (apply #'dat401-layout (or dat401--before-agent (remq pane dat401--layout) '(a))))
    (setq dat401--before-agent nil dat401--current-agent nil)
    (when-let* ((buf (get-buffer (dat401--buffer-name pane))))
      (ignore-errors (dat401--kill-terminal buf)))))

(defun dat401-send-keys (pane keys)
  "Press KEYS in the program running in PANE, as you would at its keyboard
(the load generator's f, for \"hit the target\"). The keyboard itself stays
where it is."
  (unless dat401--fast
    (dat401--show pane)
    (dat401--sleep (dat401--pause 300 0.3))
    (dat401--send pane keys)))

(defun dat401-cue (what)
  "Remind the presenter of a move only they can make (WHAT: \"browser\", a
switch to the browser): a quiet note in the echo area, once the command
before it is done. The clicker can't follow focus out of Emacs."
  (unless dat401--fast
    (let ((message-log-max nil)
          (what (dat401--resolve what 'shell)))     ; <blog-url>, from outputs.json
      (message "%s" (propertize (concat "\u2192 " what) 'face 'shadow)))))

;;;; Placeholders

(defun dat401--placeholders (text)
  "The <names> in TEXT, in order."
  (let ((pos 0) out)
    (while (string-match "<\\([A-Za-z][A-Za-z0-9_-]*\\)>" text pos)
      (push (match-string 1 text) out)
      (setq pos (match-end 0)))
    (nreverse out)))

(defun dat401--segments (line)
  "LINE as a list of (TEXT . nil) to type and (NAME . t) placeholders to paste."
  (let ((pos 0) out)
    (while (string-match "<\\([A-Za-z][A-Za-z0-9_-]*\\)>" line pos)
      (when (> (match-beginning 0) pos)
        (push (cons (substring line pos (match-beginning 0)) nil) out))
      (push (cons (match-string 1 line) t) out)
      (setq pos (match-end 0)))
    (when (< pos (length line))
      (push (cons (substring line pos) nil) out))
    (nreverse out)))

(defun dat401--last-job-id (text)
  "The most recent job id in psql output TEXT (the row under a job_id header)."
  (let ((pos 0) found)
    (while (string-match "job_id[ \t]*\n[-+ \t]+\n[ \t]*\\([a-z0-9]\\{26\\}\\)\\b" text pos)
      (setq found (match-string 1 text) pos (match-end 0)))
    found))

(defun dat401--endpoints (text)
  "Every cluster endpoint in `create-cluster' output TEXT, oldest first."
  (let ((pos 0) out)
    (while (string-match "\"endpoint\": \"\\([a-z0-9]+\\.dsql\\.[a-z0-9-]+\\.on\\.aws\\)\"" text pos)
      (push (match-string 1 text) out)
      (setq pos (match-end 0)))
    (nreverse out)))

(defvar dat401--stale-endpoints nil
  "Endpoints on screen before the latest `create-cluster': not the new cluster's.")

(defun dat401--new-endpoint ()
  "The endpoint the latest `create-cluster' printed, if it has yet."
  (cl-some (lambda (p)
             (when (get-buffer (dat401--buffer-name p))
               (car (last (cl-set-difference (dat401--endpoints (dat401--pane-text p))
                                             dat401--stale-endpoints :test #'equal)))))
           '(a b shell)))

(defconst dat401--preloaded-file "stage/.preloaded-endpoint"
  "Where stage/preload.sh writes the preloaded cluster's endpoint once it's ready.")

(defun dat401--start-preload ()
  "Get step 4's preloaded cluster ready in the background (stage/preload.sh:
the real schema and a million rows, loaded before the talk because a venue's
Wi-Fi makes a live load take minutes). Its progress is in stage/.preload.log."
  (unless (process-live-p (get-process "dat401-preload"))
    (let ((default-directory (file-name-as-directory dat401-repo))
          (process-environment (dat401--env 'shell)))
      (make-process :name "dat401-preload" :buffer (get-buffer-create " *dat401-preload*")
                    :command '("bash" "-c" "stage/preload.sh > stage/.preload.log 2>&1")
                    :noquery t
                    ;; Say when it's done, so you know you're good to go.
                    :sentinel (lambda (proc _event)
                                (unless (process-live-p proc)
                                  (let ((file (expand-file-name dat401--preloaded-file dat401-repo)))
                                    (if (and (zerop (process-exit-status proc)) (file-exists-p file))
                                        (message "DAT403: the preloaded cluster is ready (%s). Good to go."
                                                 (string-trim (with-temp-buffer (insert-file-contents file)
                                                                                (buffer-string))))
                                      (message "DAT403: the preload FAILED: see stage/.preload.log")))))))))

(defun dat401--preloaded-endpoint ()
  "The preloaded cluster's endpoint, waiting (up to 5 minutes) for stage/preload.sh
if it isn't ready yet."
  (let ((file (expand-file-name dat401--preloaded-file dat401-repo)))
    (unless (file-exists-p file)
      (message "DAT403: waiting for the preloaded cluster (stage/.preload.log)..."))
    (or (dat401--wait-for (lambda () (and (file-exists-p file)
                                          (with-temp-buffer
                                            (insert-file-contents file)
                                            (let ((s (string-trim (buffer-string))))
                                              (and (string-suffix-p ".on.aws" s) s)))))
                          300)
        (string-trim (read-string "preloaded cluster endpoint: ")))))

(defun dat401--outputs ()
  "The finished app's demo/outputs.json (written by demo/deploy.sh), or nil."
  (let ((file (expand-file-name "demo/outputs.json" dat401-repo)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (json-parse-buffer :object-type 'alist :array-type 'list)))))

(defun dat401--output-value (name)
  "<NAME>'s value from the finished app's outputs, or nil: <blog-url>,
<fis-template-id>, and <REGION-endpoint> (that Region's cluster endpoint)."
  (let ((o (dat401--outputs)))
    (cond
     ((null o) nil)
     ((equal name "blog-url") (alist-get 'webUrl o))
     ((equal name "fis-template-id") (alist-get 'templateId (alist-get 'fis o)))
     ((string-match "\\`\\([a-z][a-z]-[a-z]+-[0-9]\\)-endpoint\\'" name)
      (let ((region (match-string 1 name)))
        (alist-get 'clusterEndpoint
                   (cl-find-if (lambda (r) (equal (alist-get 'region r) region))
                               (alist-get 'regions o))))))))

(defconst dat401--scraped
  '(("fis-experiment-id" . "\\b\\(EXP[A-Za-z0-9]\\{8,\\}\\)\\b")
    ("post-id" . "\\b\\([0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{12\\}\\)\\b")
    ("kinesis-stream-arn" . "\"StreamARN\": \"\\([^\"\n]+\\)\"")
    ("cdc-role-arn" . "\"\\(arn:aws:iam::[0-9]+:role/[^\"\n]+\\)\"")
    ("cdc-stream-id" . "\"streamIdentifier\": \"\\([a-z0-9]\\{26\\}\\)\""))
  "Placeholders read from the latest output in the pane being typed into.")

(defun dat401--last-match (regexp text)
  "Group 1 of the last match of REGEXP in TEXT."
  (let ((pos 0) found)
    (while (string-match regexp text pos)
      (setq found (match-string 1 text) pos (match-end 0)))
    found))

(defun dat401--value (name pane)
  "Value for <NAME>, typing into PANE."
  (cond
   ((assoc name dat401--scraped)
    (or (dat401--wait-for (lambda () (dat401--last-match (cdr (assoc name dat401--scraped))
                                                         (dat401--pane-text pane)))
                          15)
        (string-trim (read-string (format "%s: " name)))))
   ((equal name "job_id")
    (or (dat401--wait-for (lambda () (dat401--last-job-id (dat401--pane-text pane))) 30)
        (read-string "job_id: ")))
   ((equal name "cluster-endpoint")
    (or (gethash name dat401--vars)
        (puthash name (or (dat401--wait-for #'dat401--new-endpoint 30)
                          (string-trim (read-string "cluster endpoint: ")))
                 dat401--vars)))
   ((equal name "cluster-id")
    (car (split-string (dat401--value "cluster-endpoint" pane) "\\.")))
   ((equal name "preloaded-endpoint")
    (or (gethash name dat401--vars)
        (let ((endpoint (dat401--preloaded-endpoint)))
          ;; From here on the talk is on this cluster: panes opened later
          ;; (step 9's events) get it as PGHOST.
          (puthash "cluster-endpoint" endpoint dat401--vars)
          (puthash name endpoint dat401--vars))))
   ((dat401--output-value name))
   (t
    (or (gethash name dat401--vars)
        (puthash name (string-trim (read-string (format "%s: " name))) dat401--vars)))))

(defun dat401--resolve (text pane)
  (dolist (name (dat401--placeholders text) text)
    (setq text (replace-regexp-in-string (regexp-quote (format "<%s>" name))
                                         (dat401--value name pane) text t t))))

(defun dat401--resolve-static (text)
  "Fill in placeholders we already know (for display only)."
  (dolist (name (dat401--placeholders text) text)
    (let ((v (if (equal name "cluster-id")
                 (when-let* ((endpoint (gethash "cluster-endpoint" dat401--vars)))
                   (car (split-string endpoint "\\.")))
               (gethash name dat401--vars))))
      (when v (setq text (replace-regexp-in-string (regexp-quote (format "<%s>" name)) v text t t))))))

;;;; Highlights on terminal output

(defface dat401-mark '((t :background "#ffd75f" :foreground "black" :weight bold))
  "Highlighted text in a pane.")

(defvar dat401--marks nil
  "Highlights on screen: (PANE REGEXP). Each highlights group 1 of the last
match of REGEXP in PANE, and is re-applied whenever the terminal redraws.")

(defvar-local dat401--mark-overlays nil)

(defconst dat401--mark-window 40000
  "Highlights are looked for in this many characters at the end of a pane.")

(defun dat401--unwrapped (beg end)
  "The text from BEG to END without the newlines the terminal added to wrap
long lines, and those newlines' positions (ascending)."
  (let ((wraps '()) (pos beg))
    (while (setq pos (text-property-any pos end (dat401--wrap-property) t))
      (push pos wraps)
      (setq pos (1+ pos)))
    (setq wraps (nreverse wraps))
    (let ((text (buffer-substring-no-properties beg end)))
      (dolist (w (reverse wraps))
        (setq text (concat (substring text 0 (- w beg)) (substring text (1+ (- w beg))))))
      (cons text wraps))))

(defun dat401--to-pos (beg wraps i)
  "Buffer position of index I in the unwrapped text that starts at BEG."
  (let ((pos (+ beg i)))
    (dolist (w wraps pos)
      (when (<= w pos) (setq pos (1+ pos))))))

(defun dat401--apply-marks (pane)
  "(Re)draw the highlights in PANE: every group of the last match of each
mark's regexp, matched as if the terminal hadn't wrapped long lines."
  (when-let* ((buf (get-buffer (dat401--buffer-name pane))))
    (with-current-buffer buf
      (mapc #'delete-overlay dat401--mark-overlays)
      (setq dat401--mark-overlays nil)
      (save-match-data
        (let* ((beg (max (point-min) (- (point-max) dat401--mark-window)))
               (u (dat401--unwrapped beg (point-max)))
               (text (car u)) (wraps (cdr u)))
          (dolist (m dat401--marks)
            (when (eq (car m) pane)
              (let ((pos 0) last)
                (while (string-match (cadr m) text pos)
                  (setq last (match-data) pos (max (1+ (match-beginning 0)) (match-end 0))))
                (when last
                  (set-match-data last)
                  (cl-loop for g from 1 while (match-beginning g)
                           do (let ((ov (make-overlay (dat401--to-pos beg wraps (match-beginning g))
                                                      (dat401--to-pos beg wraps (match-end g)))))
                                (overlay-put ov 'face 'dat401-mark)
                                (overlay-put ov 'priority 100)
                                (push ov dat401--mark-overlays))))))))))))

(defun dat401--after-redraw (&rest _)
  "Terminals redraw by replacing lines, which takes overlays with them."
  (when (and dat401--marks dat401--this-pane)
    (dat401--apply-marks dat401--this-pane)))

(defun dat401--after-ghostel-redraw (buffer &rest _)
  (when (and dat401--marks (buffer-live-p buffer))
    (with-current-buffer buffer (dat401--after-redraw))))

(with-eval-after-load 'vterm
  (advice-add 'vterm--redraw :after #'dat401--after-redraw))
(with-eval-after-load 'ghostel
  (advice-add 'ghostel--redraw-now :after #'dat401--after-ghostel-redraw))

(defun dat401--mark (pane regexp)
  (push (list pane regexp) dat401--marks)
  (dat401--apply-marks pane))

(defconst dat401--scan-regexp
  (concat "\\(\\(?:Index\\(?: Only\\)? \\|Seq \\)Scan\\(?: Backward\\)? using [a-z0-9_]+\\)"
          "[^\n]*(actual time=[0-9.]+ \\(rows=[0-9]+\\)")
  "A plan's scan node and the rows it actually read.")

(defconst dat401--named-marks
  `(("scan" . ,dat401--scan-regexp)
    ("index" . ,dat401--scan-regexp)
    ("sort" . "\\(Sort Key: [^\n]+\\)\n *\\(Sort Method: [^\n]*?\\)  ")
    ("filter" . "\\(Filter: [^\n]+\\)\n *\\(Rows Removed by Filter: [0-9]+\\)")
    ("cond" . "\\(Index Cond: [^\n]+\\)")
    ("time" . "\\(Execution Time: [0-9.]+ ms\\)")
    ("region" . "PGHOST=[a-z0-9]+\\.dsql\\.\\([a-z]+-[a-z]+-[0-9]\\)\\.on\\.aws")
    ("notvalid" . "\\(\"[a-z_]+\" FOREIGN KEY[^\n]*NOT VALID\\)")
    ("dpu" . "\\(Total: [0-9.]+ DPU\\)"))
  "Parts of an EXPLAIN ANALYZE plan to highlight by name. Anything else is a
JSON field.")

(defun dat401-highlight (pane &rest whats)
  "Highlight WHATS in PANE's latest output: parts of an EXPLAIN plan (scan,
sort, filter, cond, time, dpu), or the values of JSON fields (identifier)."
  (dolist (what (unless dat401--fast whats))
    (dat401--mark pane (or (cdr (assoc what dat401--named-marks))
                           (format "\"%s\": \"\\([^\"\n]+\\)\"" (regexp-quote what))))))

(defun dat401--highlighted ()
  "The strings highlighted on screen right now."
  (let (out)
    (dolist (m dat401--marks out)
      (when-let* ((buf (get-buffer (dat401--buffer-name (car m)))))
        (with-current-buffer buf
          (dolist (o dat401--mark-overlays)
            (when (overlay-buffer o)
              (push (replace-regexp-in-string
                     "\n" "" (buffer-substring-no-properties (overlay-start o) (overlay-end o)))
                    out))))))))

(defun dat401--peek-value (name pane)
  "<NAME>'s value if it can be known now, without waiting or asking."
  (pcase name
    ("cluster-endpoint" (or (gethash name dat401--vars) (dat401--new-endpoint)))
    ("cluster-id" (when-let* ((e (dat401--peek-value "cluster-endpoint" pane)))
                    (car (split-string e "\\."))))
    ("job_id" (dat401--last-job-id (dat401--pane-text pane)))
    ((guard (assoc name dat401--scraped))
     (dat401--last-match (cdr (assoc name dat401--scraped)) (dat401--pane-text pane)))
    (_ (gethash name dat401--vars))))

(defun dat401--keeps-highlights-p (text pane)
  "Does TEXT paste something that's highlighted right now? Then the
highlights stay, and the pasted value is highlighted too (step 1's endpoint,
step 10's stream ARN). Any other command clears them first."
  (when dat401--marks
    (let ((lit (dat401--highlighted)))
      (cl-some (lambda (name)
                 (let ((v (dat401--peek-value name pane)))
                   (and v (member v lit))))
               (dat401--placeholders text)))))

(defun dat401-unhighlight ()
  "Clear every highlight."
  (let ((panes (delete-dups (mapcar #'car dat401--marks))))
    (setq dat401--marks nil)
    (mapc #'dat401--apply-marks panes)))

;;;; Typing

(defun dat401--rand (lo hi) (+ lo (random (1+ (- hi lo)))))

(defun dat401--gauss ()
  "Roughly a standard normal sample (the sum of 12 uniforms, minus 6)."
  (let ((s 0.0))
    (dotimes (_ 12) (cl-incf s (/ (random 10000) 10000.0)))
    (- s 6.0)))

(defun dat401--jitter (ms spread)
  "MS, scaled by a log-normal factor: usually within a factor of e^SPREAD."
  (* ms (exp (* spread (dat401--gauss)))))

(defun dat401--pause (ms spread)
  "A pause of about MS milliseconds, in seconds, at the typing speed."
  (* (/ (dat401--jitter ms spread) 1000.0) dat401-typing-speed))

(defconst dat401--shifted (string-to-list "_()\"'<>{}*$:|&!?%+~^@#")
  "Characters that need Shift (on a US keyboard), or a reach.")

(defun dat401--delays (line)
  "A list of (STRING . SECONDS): LINE typed by a person. The line has its own
tempo; each word is either a quick burst or typed steadily; there's a gap
between words and a longer one after punctuation; Shift costs a moment;
now and then there's a pause to think before a word, or a hiccup mid-word."
  (let ((tempo (dat401--jitter 1.0 0.18))
        (out '()) (prev nil) (burst nil))
    (dolist (ch (string-to-list line))
      (when (or (null prev) (memq prev '(?\s ?\( ?. ?, ?= ?\;)))
        (setq burst (< (random 100) 20)))
      (let ((ms (if burst (dat401--jitter 45 0.25) (dat401--jitter 78 0.4))))
        (when (eq prev ?\s)
          (cl-incf ms (dat401--jitter 125 0.45))
          (when (< (random 100) 8)                       ; thinking about the next word
            (cl-incf ms (dat401--jitter 650 0.45))))
        (when (memq prev '(?, ?\; ?\( ?\) ?. ?= ?:))
          (cl-incf ms (dat401--jitter 135 0.5)))
        (when (or (memq ch dat401--shifted)              ; Shift, or a reach
                  (and (<= ?A ch ?Z) (not (and prev (<= ?A prev ?Z)))))
          (cl-incf ms (dat401--jitter 60 0.4)))
        (when (< (random 1000) 15)                       ; a hiccup
          (cl-incf ms (dat401--jitter 300 0.4)))
        (push (cons (char-to-string ch) (* (/ (* ms tempo) 1000.0) dat401-typing-speed)) out)
        (setq prev ch)))
    (nreverse out)))


(defun dat401--swallow-input ()
  "Eat keys pressed while a step runs. They hurry the step along (finish the
typing), and must never be left pending: once the step ends, a pending F12
would run the next one."
  (when (input-pending-p)
    (setq dat401--hurry t)
    (while (input-pending-p)
      (read-event nil nil 0.01))))

(defun dat401--pause-for (secs)
  "Wait SECS reading terminal output and redisplaying. Unlike `sit-for', a
key press doesn't cut it short (it's swallowed), so nothing spins."
  (let ((deadline (+ (float-time) secs)))
    (while (< (float-time) deadline)
      (dat401--swallow-input)
      (accept-process-output nil (min 0.05 (max 0.001 (- deadline (float-time)))))
      (redisplay))))

(defun dat401--sleep (secs)
  "A typing delay of SECS, redisplaying. A key press sets `dat401--hurry' (and
is swallowed), after which the rest goes in at once."
  (dat401--swallow-input)
  (if (or dat401--hurry (<= secs 0))
      (redisplay)
    (unless (sit-for secs)
      (dat401--swallow-input))))

(defun dat401--pane-text (pane)
  "PANE's text, with lines the terminal wrapped joined back up."
  (with-current-buffer (dat401--pane pane)
    (substring-no-properties (filter-buffer-substring (point-min) (point-max)))))

(defun dat401--wait-for (pred timeout)
  "Poll PRED until it returns non-nil or TIMEOUT seconds pass, reading the
terminals' output as it goes. A key pressed meanwhile is swallowed. (With
`sit-for' a pending key made this spin without reading any output, so it
never saw psql come back: Emacs looked hung until the timeout.)"
  (let ((deadline (+ (float-time) timeout)) v)
    (while (and (not (setq v (funcall pred))) (< (float-time) deadline))
      (dat401--swallow-input)
      (accept-process-output nil 0.05)
      (redisplay))
    v))

(defun dat401--at-prompt-p (pane)
  "Is PANE showing a fresh psql or shell prompt?"
  (let ((tail (string-trim-right (dat401--pane-text pane))))
    (string-match-p "\\(=[*!]?[>#]\\|[$%#>❯]\\)\\'" tail)))

(defun dat401--shell-prompt-p (pane)
  "Is PANE at a shell prompt (as opposed to psql)?"
  (let ((tail (string-trim-right (dat401--pane-text pane))))
    (string-match-p "[$%❯]\\'" tail)))

(defun dat401--send (pane string &optional paste)
  (with-current-buffer (dat401--pane pane) (dat401--term-send string paste)))

(defun dat401--paste-value (pane before value)
  "Paste VALUE into PANE. While highlights are on, highlight it too (found by
BEFORE, the text typed ahead of it on this line)."
  (dat401--send pane value)
  (when dat401--marks
    (let ((tail (substring before (max 0 (- (length before) 24)))))
      (dat401--mark pane (concat (regexp-quote tail) "\\(" (regexp-quote value) "\\)"))))
  (dat401--sleep (dat401--pause 250 0.35)))

;;;; Copying from the screen (acted out)

(defconst dat401--copy-context
  '(("cluster-id" . "\"identifier\": \"")
    ("cluster-endpoint" . "\"endpoint\": \"")
    ("kinesis-stream-arn" . "\"StreamARN\": \"")
    ("cdc-role-arn" . "\"")
    ("cdc-stream-id" . "\"streamIdentifier\": \""))
  "Where on screen a value is copied from: the text just before it. A value
with no entry is copied from wherever it last appears.")

(defvar dat401--copies 0 "How many copies have been acted out (for tests).")
(defvar dat401--copy-misses nil
  "(VALUE . SELECTED) for each copy whose selection wasn't VALUE (for tests).")
(defvar dat401--recalls (cons 0 0) "(FOUND . TYPED-INSTEAD) Ctrl-R re-runs (for tests).")

(defun dat401--id-like-p (value)
  "Is VALUE something nobody types by hand: a job or cluster id, an FIS
template or experiment id, a URL?"
  (let ((case-fold-search nil))
    (or (string-match-p "\\`[a-z0-9]\\{20,\\}\\'" value)
        (string-match-p "\\`EX[PT][A-Za-z0-9]\\{8,\\}\\'" value)
        (string-match-p "\\`[0-9a-f]\\{8\\}-[0-9a-f-]\\{27\\}\\'" value)
        (string-match-p "\\`https?://" value))))

(defun dat401--wrap-tolerant (s)
  "A regexp for S that still matches where the terminal wrapped it."
  (mapconcat (lambda (c) (regexp-quote (char-to-string c))) s "\n?"))

(defun dat401--find-on-screen (buf value context)
  "(START . END) of the last VALUE in BUF's output above the current input
line (after CONTEXT, if given), or nil."
  (with-current-buffer buf
    (save-excursion
      (goto-char (point-max))
      (skip-chars-backward " \t\n")
      (forward-line 0)
      (when (re-search-backward (concat (regexp-quote (or context ""))
                                        "\\(" (dat401--wrap-tolerant value) "\\)")
                                nil t)
        (cons (match-beginning 1) (match-end 1))))))

(defun dat401--word-starts (from to)
  "Where `w' (forward to word start) would stop between FROM and TO."
  (save-excursion
    (goto-char from)
    (let (out)
      (while (re-search-forward "\\(\\w\\|\\s_\\)+" to t)
        (when (< (match-beginning 0) to) (push (match-beginning 0) out)))
      (nreverse out))))

(defun dat401--settle-buffer (buf secs)
  "Wait until BUF has gone SECS without changing (at most 3 s): a pane that
was just resized is still being rewrapped by its terminal."
  (let ((tick (buffer-modified-tick buf))
        (since (float-time))
        (deadline (+ (float-time) 3)))
    (while (and (< (- (float-time) since) secs) (< (float-time) deadline))
      (accept-process-output nil 0.05)
      (redisplay)
      (let ((now (buffer-modified-tick buf)))
        (unless (= now tick) (setq tick now since (float-time)))))))

(defun dat401--copy-from-screen (pane value &optional context)
  "Act out copying VALUE from PANE's earlier output, the way you would in
vterm's copy mode: up to its line (a couple of taps, then key repeat), along
it a word at a time, set the mark, select it, a beat to check, copy, and back
to the prompt. Nothing touches the clipboard: the caller pastes VALUE from a
variable. Returns non-nil if VALUE was on screen to copy.

VALUE is found again once copy mode is on: a pane that was just narrowed
(pane B opening beside A) is rewrapped by its terminal after the layout
changes, and positions found before that select the wrong text."
  (let* ((buf (dat401--pane pane))
         (win (get-buffer-window buf))
         (found (and win (not dat401--hurry) (not dat401--fast)
                     (progn (dat401--settle-buffer buf 0.3)
                            (dat401--find-on-screen buf value context))))
         (start (car found)))
    (when found
      (cl-incf dat401--copies)
      (with-selected-window win
        (with-current-buffer buf
          (dat401--sleep (dat401--pause 400 0.3))
          (dat401--term-copy-mode t)
          (when-let* ((again (dat401--find-on-screen buf value context)))
            (setq found again start (car again)))
          (unwind-protect
              (let ((target (line-number-at-pos start)) (taps 0))
                (dat401--sleep (dat401--pause 250 0.3))
                (while (and (> (line-number-at-pos) target) (not dat401--hurry))
                  (forward-line -1)
                  (cl-incf taps)
                  (dat401--sleep (if (< taps 3) (dat401--pause 160 0.3) (dat401--pause 45 0.2))))
                (forward-line 0)
                (dat401--sleep (dat401--pause 200 0.3))
                (dolist (p (append (dat401--word-starts (point) start) (list start)))
                  (unless (or dat401--hurry (= p (point)))
                    (goto-char p)
                    (dat401--sleep (dat401--pause 170 0.35))))
                (goto-char start)
                (push-mark start t t)
                (dat401--sleep (dat401--pause 280 0.3))
                (goto-char (cdr found))
                ;; What's selected should be what gets pasted (tests count misses).
                (unless (equal (replace-regexp-in-string "\n" "" (car (dat401--unwrapped start (cdr found))))
                               (replace-regexp-in-string "\n" "" value))
                  (push (cons value (buffer-substring-no-properties start (cdr found))) dat401--copy-misses))
                (dat401--sleep (dat401--pause 550 0.3))
                (deactivate-mark))
            (dat401--term-copy-mode nil))))
      (dat401--sleep (dat401--pause 300 0.3))
      t)))

(defun dat401--insert-value (pane name before value)
  "Put placeholder NAME's VALUE into PANE's command line, as a person would:
copied from the screen if it's there, pasted if it's an id, otherwise typed."
  (cond
   ((dat401--copy-from-screen pane value (cdr (assoc name dat401--copy-context)))
    (dat401--paste-value pane before value))
   ((dat401--id-like-p value)
    (dat401--sleep (dat401--pause 450 0.35))
    (dat401--paste-value pane before value))
   (t
    (dolist (cd (dat401--delays value))
      (dat401--send pane (car cd))
      (dat401--sleep (cdr cd))))))

(defun dat401--type-line (pane line)
  "Type LINE into PANE like a person, copying in its placeholders, then Enter."
  (let ((typed ""))
    (dat401--sleep (dat401--pause 420 0.35))
    (dolist (seg (dat401--segments line))
      (if (cdr seg)
          (let ((v (dat401--value (car seg) pane)))
            (dat401--insert-value pane (car seg) typed v)
            (setq typed (concat typed v)))
        (dolist (cd (dat401--delays (car seg)))
          (dat401--send pane (car cd))
          (dat401--sleep (cdr cd)))
        (setq typed (concat typed (car seg)))))
    (dat401--sleep (dat401--pause 300 0.4))
    (with-current-buffer (dat401--pane pane) (dat401--term-return))))

(defun dat401--statement-end-p (line)
  "Does LINE finish something psql will run (a ;, or a backslash command)?"
  (let ((l (string-trim line)))
    (or (string-suffix-p ";" l) (string-prefix-p "\\" l) (string-match-p "\\\\gset\\'" l))))

(defun dat401--new-cluster-coming ()
  "A `create-cluster' is about to run: its endpoint is whichever one appears next."
  (setq dat401--stale-endpoints
        (apply #'append (mapcar (lambda (p)
                                  (when (get-buffer (dat401--buffer-name p))
                                    (dat401--endpoints (dat401--pane-text p))))
                                '(a b shell))))
  (remhash "cluster-endpoint" dat401--vars))

(defun dat401--wait-settled (pane &optional timeout settle)
  "Wait until PANE has finished what it was given. Right after Enter the
screen can still show the old prompt (the terminal hasn't echoed yet), so
give it a moment (SETTLE seconds, default 0.3), then wait for a prompt that
stays put: no new output for a beat. Up to TIMEOUT seconds (default
`dat401-wait-timeout')."
  (let ((deadline (+ (float-time) (or timeout dat401-wait-timeout)))
        (done nil))
    (dat401--pause-for (or settle 0.3))
    (while (and (not done) (< (float-time) deadline))
      (dat401--wait-for (lambda () (dat401--at-prompt-p pane))
                        (max 0.1 (- deadline (float-time))))
      (let ((before (dat401--pane-text pane)))
        (dat401--pause-for 0.25)
        (setq done (and (dat401--at-prompt-p pane)
                        (equal before (dat401--pane-text pane))))))
    done))

(defun dat401--wait-prompt (pane)
  (dat401--wait-settled pane))

(defun dat401--ready (pane)
  "Wait for PANE to be idle before typing into it: a command an early F12
typed ahead of would run too soon (step 10: the viewer before the CDC
stream is active)."
  (dat401--wait-settled pane dat401-wait-timeout 0.05))

(defun dat401--type (pane text)
  "Type TEXT into PANE line by line. Between lines, wait for a shell command
or a psql statement to finish, so nothing is typed over its output. Never
wait after the last line: it may start something that keeps running."
  (dat401--ready pane)
  (let ((lines (split-string text "\n" t)))
    (while lines
      (let* ((line (pop lines))
             (shell (dat401--shell-prompt-p pane)))
        (when (string-match-p "aws dsql create-cluster" line)
          (dat401--new-cluster-coming))
        (dat401--type-line pane line)
        (when (and lines (or shell (dat401--statement-end-p line)))
          (dat401--wait-prompt pane))))))

(defun dat401--start (panes)
  (setq dat401--hurry nil)
  ;; Every target pane on screen first, so the layout doesn't change halfway.
  (dolist (p panes) (dat401--show p)))

(defun dat401-run (panes text)
  "Type TEXT into each of PANES (a pane symbol or a list), one after the other.
Highlights clear first, unless TEXT pastes a value that's highlighted (step
1's PGHOST export pastes the highlighted endpoint, highlighted there too)."
  (let ((panes (if (listp panes) panes (list panes))))
    (unless (dat401--keeps-highlights-p text (car panes))
      (dat401-unhighlight))
    (dat401--start panes)
    (dolist (p panes)
      (select-window (get-buffer-window (dat401--pane p)))
      (dat401--type p text)
      (setq dat401--hurry nil))))

(defun dat401-recall (pane text search)
  "Run TEXT again in PANE from psql's history, as you would: Ctrl-R, a few
characters of it (SEARCH), a look at what it found, Enter. If the search
fails, or the presenter hurries it (a key press), the search is dropped
(Ctrl-G) and TEXT is typed instead, at once if hurried. Enter is never sent
on a search that hasn't shown its match: that runs the wrong thing."
  (dat401-unhighlight)
  (dat401--start (list pane))
  (select-window (get-buffer-window (dat401--pane pane)))
  (let ((buf (dat401--pane pane))
        (searching nil)
        (found nil))
    (dat401--ready pane)
    (dat401--sleep (dat401--pause 600 0.3))
    (unless dat401--hurry
      (with-current-buffer buf (dat401--term-ctrl "r"))
      (setq searching t)
      (dat401--sleep (dat401--pause 400 0.3))
      (dolist (cd (dat401--delays search))
        (unless dat401--hurry
          (dat401--send pane (car cd))
          (dat401--sleep (cdr cd))))
      ;; Look at what it found (not cut short by a hurry: the terminal must
      ;; have drawn the match).
      (unless dat401--hurry
        (setq found
              (dat401--wait-for
               (lambda ()
                 (let* ((all (dat401--pane-text pane))
                        (tail (substring all (max 0 (- (length all) 400)))))
                   (cond ((string-match-p "failed reverse-i-search" tail) nil)
                         ((string-match-p "reverse-i-search" tail) t))))
               1.5))
        (when found (dat401--pause-for 0.5))))
    (if (and found (not dat401--hurry))
        (progn
          (cl-incf (car dat401--recalls))
          (with-current-buffer buf (dat401--term-return))
          (dat401--wait-prompt pane))
      (when searching
        (with-current-buffer buf (dat401--term-ctrl "g"))
        (dat401--pause-for 0.3))
      (cl-incf (cdr dat401--recalls))
      (dat401--type pane text)))
  (setq dat401--hurry nil))

(defun dat401-copy-into (from to text)
  "Run TEXT in pane TO the way you would right after running it in FROM: put
TO on screen, then, for each line, copy it from FROM's screen (copy mode: up
to it, select it, copy), paste it into TO, and Enter. A line that isn't on
FROM's screen is typed."
  (unless (dat401--keeps-highlights-p text from)
    (dat401-unhighlight))
  (setq dat401--hurry nil)
  (dat401--show to)
  (dolist (line (split-string text "\n" t))
    (let ((copied (dat401--copy-from-screen from line)))
      (select-window (get-buffer-window (dat401--pane to)))
      (if (not copied)
          (dat401--type-line to line)
        (dat401--sleep (dat401--pause 300 0.3))
        (dat401--send to line)
        (dat401--sleep (dat401--pause 450 0.35))
        (with-current-buffer (dat401--pane to) (dat401--term-return)))
      (when (dat401--statement-end-p line)
        (dat401--wait-prompt to))))
  (setq dat401--hurry nil))

(defun dat401-paste (pane text)
  "Paste TEXT (placeholders filled in) into PANE in one go, then Enter, the
way you'd paste a block of exports. At a shell prompt it's a bracketed
paste, so the shell shows it as pasted and runs it on Enter."
  (unless (dat401--keeps-highlights-p text pane)
    (dat401-unhighlight))
  (dat401--start (list pane))
  (select-window (get-buffer-window (dat401--pane pane)))
  (dat401--ready pane)
  (let ((text (string-trim-right (dat401--resolve text pane))))
    (dat401--sleep (dat401--pause 600 0.3))
    (if (dat401--shell-prompt-p pane)
        (dat401--send pane text t)
      (dat401--send pane text))
    (dat401--sleep (dat401--pause 500 0.3))
    (with-current-buffer (dat401--pane pane) (dat401--term-return))
    (dat401--wait-prompt pane)))

;;;; Starting, jumping, keys

(defvar dat401-stage-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "<next>") #'demo-it-step)
    (define-key map (kbd "<f12>") #'demo-it-step)
    (define-key map (kbd "C-<f12>") #'dat401-goto)
    map)
  "Keys that win over evil and vterm while the demo runs.")

(define-minor-mode dat401-stage-mode
  "DAT403 demo keys: F12 / PgDn next step, C-F12 jump to a talk step."
  :global t :lighter " DAT403")

(add-to-list 'emulation-mode-map-alists `((dat401-stage-mode . ,dat401-stage-map)))

(defun dat401--fast-forward (from to)
  "Run demo-it steps FROM..TO (1-based) for real, at once and without the
show (`dat401--fast'), so the state is what those steps leave: the cluster,
psql sessions, data, indexes. After each step, wait for psql A, B and the
shell to be back at a prompt (the loader, index jobs). Stops at the first
error, leaving the next F12 on the step that failed. Returns non-nil if it
got all the way."
  (let ((dat401--fast t)
        (dat401-typing-speed 0)
        (ok t))
    (catch 'stop
      (cl-loop for n from from to to
               do (let ((step (nth (1- n) demo-it--steps)))
                    (message "Fast-forward: step %d of %d" n to)
                    (condition-case err
                        (eval step t)
                      (error (message "Fast-forward stopped at step %d: %S" n err)
                             (setq demo-it--step (1- n) ok nil)
                             (throw 'stop nil)))
                    ;; Each pane done (the loader, index jobs) before the next step.
                    (dolist (p (append '(a b shell) dat401-regions))
                      (when (get-buffer (dat401--buffer-name p))
                        (dat401--wait-settled p 300)))
                    (setq demo-it--step n))))
    (dat401-unhighlight)
    (setq dat401--hurry nil)
    ok))

(defun dat401-goto (title)
  "Jump to the first step of talk step TITLE (the next F12 runs it).
Going forward, it offers to run the steps in between for real, fast, so
the step starts from the state it expects (a cluster, psql, data...)."
  (interactive (list (completing-read "Talk step: " (mapcar #'car dat401--steps-index) nil t)))
  (let ((n (alist-get title dat401--steps-index nil nil #'equal))
        (done demo-it--step))
    (if (and (> n (1+ done))
             (y-or-n-p (format "Run steps %d-%d for real (fast) to get there? " (1+ done) (1- n))))
        (when (dat401--fast-forward (1+ done) (1- n))
          (message "Next F12 runs: %s" title))
      (setq demo-it--step (1- n))
      (message "Next F12 runs: %s" title))
    (dat401-section title)))

;;;###autoload
(defun dat401-start ()
  "Load the talk's steps and start: psql A on screen, F12 / PgDn to go."
  (interactive)
  (load (expand-file-name "stage/dat401-talk.el" dat401-repo) nil t)
  (dat401-stage-mode 1)
  (dat401--big-font t)
  (setq demo-it--start-single-window nil)
  (dat401-layout 'a)
  (dat401--start-preload)
  (message "DAT403: starting Claude Code for the talk's %d prompts..." (length dat401--prompts))
  (dat401--prepare-agents)
  (demo-it-start nil t)
  (message "DAT403: F12 / PgDn runs the next step, C-F12 jumps, any key finishes typing"))

(defun dat401-stop ()
  "Leave the demo (panes stay)."
  (interactive)
  (dat401-stage-mode -1)
  (dat401--big-font nil)
  (demo-it-disable-mode))

(defun dat401-reset ()
  "Leave the demo, close every pane (ending their psql sessions) and forget
placeholder values like the cluster endpoint. The next `dat401-start' starts
clean."
  (interactive)
  (ignore-errors (dat401-stop))
  (dolist (pane (append (mapcar #'car dat401--pane-titles) dat401-regions
                        (mapcar (lambda (i) (intern (format "claude-%d" i)))
                                (number-sequence 1 (max 1 (length dat401--prompts))))))
    (dat401--kill-terminal (get-buffer (dat401--buffer-name pane))))
  (mapc (lambda (b) (when (buffer-live-p b) (kill-buffer b))) dat401--views)
  (clrhash dat401--vars)
  (setq dat401--views nil dat401--marks nil dat401--layout nil dat401--section ""
        dat401--stale-endpoints nil dat401--before-agent nil dat401--current-agent nil)
  (message "DAT403: reset. M-x dat401-start to begin again"))

(provide 'dat401-stage)
;;; dat401-stage.el ends here
