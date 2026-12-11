;;; whatsapp-org.el --- Org chat UI for WhatsApp Messenger  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 whatsapp-org authors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: whatsapp-org authors
;; Package-Requires: ((emacs "28.1"))
;; Keywords: comm, org
;; Version: 0.1.0

;; This file is not part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation; either version 3, or (at your option)
;; any later version.
;;
;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Render WhatsApp Messenger chats as Org buffers, per ORG-CHAT-STANDARD
;; v1.1 (sections 2-8): the same grammar, faces, verbs and hygiene kit as
;; telega-org and lark-org.
;;
;;   * WhatsApp Org            the chat list (section 3 grammar)
;;   * WhatsApp Org: <chat>    one conversation (section 4 grammar)
;;
;; BACKEND ARCHITECTURE (the wasabi line, not the purple line).  Two
;; candidate backends were weighed before writing this package:
;;
;;   1. xenodium/wasabi's route: a STOCK wuzapi daemon (Go, MIT) that
;;      embeds whatsmeow -- the WhatsApp multi-device protocol library
;;      behind Beeper/mautrix -- spoken to over newline-delimited
;;      JSON-RPC 2.0 on the daemon's stdin/stdout.  No ports, no web
;;      service, no browser: Emacs owns the process.  whatsmeow is the
;;      best-maintained WhatsApp implementation anywhere (8k+ stars,
;;      weekly commits), wuzapi is pure Go (a static linux-arm64 binary,
;;      no cgo -- runs on Android/Termux), and the RPC surface has
;;      everything an Org UI needs: session.connect (QR pairing),
;;      chat.conversations, chat.messages (paged history),
;;      chat.send.text, and Message notifications.
;;
;;   2. The purple route this account's emacs-purple takes for Discord:
;;      libpurple embedded in a C daemon, an elisp client, a
;;      purple-gowhatsapp plugin.  For WhatsApp in 2026 this is the
;;      wrong line: every surviving Emacs libpurple front-end is dead
;;      (elim 2017, epurple 2021), purple-gowhatsapp itself IS whatsmeow
;;      (a Go cgo shared lib) on a slower release treadmill, there is
;;      no chat-history API to render an Org view from, and libpurple +
;;      glib + pixbuf shared libraries have no Android packaging path.
;;
;; whatsapp-org therefore talks to a stock `wuzapi -mode=stdio' and
;; depends on nothing else; the backend never appears in
;; Package-Requires (standard section 1).  Get wuzapi with
;; `go install github.com/asternic/wuzapi@latest' (or
;; `brew install asternic/wuzapi/wuzapi'), then
;;
;;   M-x whatsapp-org-start        connect + pair (QR)
;;   M-x whatsapp-org              the chat list
;;
;; The RPC layer is ONE seam (`whatsapp-org-rpc-function'); the ERT
;; suite stubs it, so no test spawns a process or touches the network.
;; `whatsapp-org-demo' serves fixture chats for trying the UI without a
;; backend at all.  No secret, token or QR payload ever enters a
;; buffer, log or test fixture.

;;; Code:

(require 'json)
(require 'cl-lib)
(require 'subr-x)
(require 'parse-time)
(require 'org)

;;;; Faces (standard section 6: role parity, package prefix)

(defface whatsapp-org-unread-face
  '((t :inherit font-lock-warning-face :weight bold))
  "Unread chats and messages."
  :group 'whatsapp-org)

(defface whatsapp-org-mention-face
  '((t :inherit error :weight bold))
  "Unread mentions."
  :group 'whatsapp-org)

(defface whatsapp-org-preview-face
  '((t :inherit font-lock-comment-face))
  "Chat preview lines."
  :group 'whatsapp-org)

(defface whatsapp-org-time-face
  '((t :inherit font-lock-doc-face))
  "Relative and absolute message times."
  :group 'whatsapp-org)

(defface whatsapp-org-current-face
  '((t :inherit highlight))
  "The last opened chat in the list."
  :group 'whatsapp-org)

;;;; Customs

(defgroup whatsapp-org nil
  "WhatsApp Messenger chats as Org buffers."
  :group 'comm)

(defcustom whatsapp-org-program "wuzapi"
  "The wuzapi daemon binary `whatsapp-org-start' spawns.
Get it with `go install github.com/asternic/wuzapi@latest'."
  :type 'string
  :group 'whatsapp-org)

(defcustom whatsapp-org-program-args '("-mode=stdio" "-datadir"
                                       "~/.emacs.d/whatsapp-org")
  "Arguments passed to the wuzapi daemon.
Keep `-mode=stdio': whatsapp-org speaks JSON-RPC on the daemon's
stdin/stdout, the wasabi choice -- no ports, no second service."
  :type '(repeat string)
  :group 'whatsapp-org)

(defcustom whatsapp-org-rpc-timeout 15
  "Seconds to wait for a JSON-RPC answer before signaling."
  :type 'number
  :group 'whatsapp-org)

(defcustom whatsapp-org-groups nil
  "Alist of (GROUP-NAME . MATCH-REGEXP) for the chat list.
First match wins; a chat matching nothing goes to
`whatsapp-org-fallback-group' (standard section 3, rule 1: the group
set is data, never hard-coded)."
  :type '(alist :key-type string :value-type regexp)
  :group 'whatsapp-org)

(defcustom whatsapp-org-fallback-group "Chats"
  "The group chats land in when nothing in `whatsapp-org-groups' matches."
  :type 'string
  :group 'whatsapp-org)

(defcustom whatsapp-org-history-limit 100
  "How many stored messages one view render asks for."
  :type 'number
  :group 'whatsapp-org)

(defcustom whatsapp-org-buffer-name "*WhatsApp Org*"
  "Name of the chat list buffer (standard section 2)."
  :type 'string
  :group 'whatsapp-org)

(defcustom whatsapp-org-read-only t
  "Keep both Org buffers read-only (standard section 3)."
  :type 'boolean
  :group 'whatsapp-org)

(defcustom whatsapp-org-adapt-for-touch t
  "Make taps act as RET on touch displays (standard section 7)."
  :type 'boolean
  :group 'whatsapp-org)

(defcustom whatsapp-org-demo nil
  "When non-nil, serve the fixture chats instead of the daemon.
For trying the UI without a backend (renders, verbs and the send
path's error branch all stay exercisable)."
  :type 'boolean
  :group 'whatsapp-org)

(defcustom whatsapp-org-read-state-file
  (expand-file-name "whatsapp-org-read-state" user-emacs-directory)
  "Where the per-chat read markers persist."
  :type 'file
  :group 'whatsapp-org)

;;;; The RPC seam (standard section 9.9: one stubbable seam)

(defvar whatsapp-org--process nil
  "The wuzapi daemon process, when one is running.")

(defvar whatsapp-org--rpc-id 0
  "Last JSON-RPC request id used.")

(defvar whatsapp-org--pending nil
  "Alist of (ID . (SENT-TIME . CALLBACK)) for in-flight RPC calls.")

(defvar whatsapp-org-rpc-function nil
  "Function (METHOD PARAMS) performing one JSON-RPC call, or nil.
nil (the default) means the live daemon over stdio; the ERT suite
binds this to a stub so no test spawns a process.")

(defvar whatsapp-org-notify-function #'whatsapp-org--handle-notification
  "Function (METHOD PARAMS) for daemon notifications.
The default dispatches QR / PairSuccess / PairError / Message events;
tests may rebind it.")

(define-error 'whatsapp-org-rpc-error
  "whatsapp-org: the wuzapi daemon did not answer the call")

(defun whatsapp-org--s (v)
  "Return V as a property-stripped string, or \"\"."
  (substring-no-properties
   (cond ((stringp v) v)
         ((numberp v) (number-to-string v))
         (t ""))))

(defun whatsapp-org--truthy (v)
  "Return V unless it is nil or :json-false (the json.el trap)."
  (and (not (eq v :json-false)) v))

(defun whatsapp-org--alive-p ()
  "Non-nil when the daemon process is running."
  (and whatsapp-org--process
       (process-live-p whatsapp-org--process)))

(defun whatsapp-org--send-line (obj)
  "Write the JSON object OBJ to the daemon as one line."
  (when (whatsapp-org--alive-p)
    (process-send-string whatsapp-org--process
                         (concat (json-encode obj) "\n"))))

(defun whatsapp-org--filter (_proc string)
  "Split daemon output STRING into lines and dispatch each message."
  (let ((lines (split-string string "[\n\r]+" t "[[:space:]]*")))
    (dolist (line lines)
      (let ((obj (ignore-errors
                   (json-parse-string line
                                      :object-type 'alist
                                      :array-type 'list
                                      :false-object :json-false
                                      :null-object nil))))
        (when obj
          (let ((id (cdr (assq 'id obj)))
                (method (cdr (assq 'method obj)))
                (error (cdr (assq 'error obj)))
                (result (cdr (assq 'result obj))))
            (cond (method
                   (funcall whatsapp-org-notify-function
                            (intern (whatsapp-org--s method))
                            (cdr (assq 'params obj))))
                  (id
                   (let* ((key (if (stringp id) id
                                 (number-to-string id)))
                          (slot (assoc key whatsapp-org--pending)))
                     (when slot
                       (setq whatsapp-org--pending
                             (assoc-delete-all key whatsapp-org--pending))
                       (funcall (cddr slot) error result)))))))))))

(defun whatsapp-org--unwrap (method res)
  "Unwrap one wuzapi envelope; signal on a non-zero code.
wuzapi wraps every answer as {\"code\":N,\"data\":...,
\"success\":bool} (the REST envelope its stdio bridge reuses); an
answer without a data key passes through as-is.  Applied to BOTH the
stub and the live path, so the seam stays honest."
  (let ((code (cdr (assq 'code res)))
        (data (cdr (assq 'data res))))
    ;; wuzapi codes are HTTP-style: 2xx is success (401 signals).
    (when (and (numberp code) (not (<= 200 code 299)))
      (signal 'whatsapp-org-rpc-error
              (list (format "%s: wuzapi code %s" method code))))
    (if (assq 'data res) data res)))

(defun whatsapp-org--rpc (method &optional params)
  "Call METHOD with PARAMS on the daemon; return its result.
The one seam: `whatsapp-org-rpc-function' (a test stub) wins over the
live process.  A JSON-RPC error object signals
`whatsapp-org-rpc-error'; so does a timeout."
  (whatsapp-org--unwrap
   method
   (if whatsapp-org-rpc-function
       (funcall whatsapp-org-rpc-function method params)
     (unless (whatsapp-org--alive-p)
       (user-error "whatsapp-org: wuzapi is not running (M-x whatsapp-org-start)"))
     (let* ((id (cl-incf whatsapp-org--rpc-id))
            (key (number-to-string id))
            (result nil)
            (done nil)
            (callback (lambda (err res)
                        (setq result (cons err res) done t)))
            (sent (current-time)))
       (push (cons key (cons sent callback)) whatsapp-org--pending)
       (whatsapp-org--send-line
        `((jsonrpc . "2.0")
          (id . ,id)
          (method . ,(whatsapp-org--s method))
          ,@(when params `((params . ,params)))))
       (while (not done)
         (accept-process-output whatsapp-org--process 0.1)
         (when (> (float-time (time-subtract (current-time) sent))
                  whatsapp-org-rpc-timeout)
           (setq whatsapp-org--pending
                 (assoc-delete-all key whatsapp-org--pending))
           (signal 'whatsapp-org-rpc-error
                   (list "timeout waiting for" method))))
       (let ((err (car result))
             (res (cdr result)))
         (when err
           (signal 'whatsapp-org-rpc-error
                   (list (format "%s: %s" method
                                 (whatsapp-org--s
                                  (cdr (assq 'message err)))))))
         res)))))

;;;; Session

(defvar whatsapp-org--self-jid nil
  "The account's own JID, cached from the session connect answer.  It
feeds the :out: classification of chats and messages.")

(defun whatsapp-org-start ()
  "Spawn the wuzapi daemon and connect the session.
Subscribes to Message events; an unpaired datadir gets its QR
notification rendered by `whatsapp-org--handle-notification'."
  (interactive)
  (when (whatsapp-org--alive-p)
    (user-error "whatsapp-org: wuzapi is already running"))
  (let ((binary (executable-find whatsapp-org-program)))
    (unless binary
      (user-error "whatsapp-org: %s not found (go install github.com/asternic/wuzapi@latest)"
                  whatsapp-org-program))
    (setq whatsapp-org--pending nil)
    (setq whatsapp-org--process
          (make-process
           :name "whatsapp-org-wuzapi"
           :buffer " *whatsapp-org-wuzapi*"
           :command (cons binary
                          (mapcar #'expand-file-name
                                  whatsapp-org-program-args))
           :connection-type 'pipe
           :filter #'whatsapp-org--filter
           :noquery t
           :coding 'utf-8))
    (let ((answer (whatsapp-org--rpc "session.connect"
                                     '((Subscribe . ["Message"])))))
      ;; The connect answer carries the account JID once paired;
      ;; --self-jid feeds the :out: classification.
      (let ((jid (cdr (assq 'jid answer))))
        (when (whatsapp-org--truthy jid)
          (setq whatsapp-org--self-jid (whatsapp-org--s jid))))
      (message "whatsapp-org: connected"))))

(defun whatsapp-org-stop ()
  "Disconnect the session and stop the daemon."
  (interactive)
  (when (whatsapp-org--alive-p)
    (ignore-errors (whatsapp-org--rpc "session.logout"))
    (delete-process whatsapp-org--process))
  (setq whatsapp-org--process nil))

(defun whatsapp-org-status ()
  "Show the daemon session status in the echo area."
  (interactive)
  (message "whatsapp-org: %s"
           (if (whatsapp-org--alive-p)
               (let ((data (whatsapp-org--rpc "session.status")))
                 (format "connected=%s loggedIn=%s"
                         (if (whatsapp-org--truthy
                              (cdr (assq 'connected data)))
                             "yes" "no")
                         (if (whatsapp-org--truthy
                              (cdr (assq 'loggedIn data)))
                             "yes" "no")))
             "wuzapi not running")))

(defun whatsapp-org--qr-buffer (data-uri)
  "Show the QR DATA-URI in a `*whatsapp-org-qr*' buffer for scanning."
  (let ((b64 (and (stringp data-uri)
                  (string-match "base64,\\(.+\\)" data-uri)
                  (match-string 1 data-uri))))
    (unless b64
      (user-error "whatsapp-org: no QR payload in the answer"))
    (with-current-buffer (get-buffer-create "*whatsapp-org-qr*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (fundamental-mode)
        (insert "Scan this with WhatsApp -> Linked devices:\n\n")
        (when (and (display-graphic-p) (image-type-available-p 'png))
          (insert-image
           (create-image (base64-decode-string b64) 'png)))
        (insert "\n(The QR also lives in the daemon's datadir.)"))
      (goto-char (point-min))
      (display-buffer (current-buffer)))))

;;;; Data model: the canonical plist form

;; The daemon's field spellings vary by endpoint (Go caps on session
;; answers, snake_case on history rows).  Every adapter funnels into
;; ONE internal form so the Org renderers below never see raw JSON:
;;
;;   chat    (:id :name :kind :last-time :out :type-word :last-text)
;;   message (:id :author :author-name :time :out :type-word :text)
;;
;; :kind is im/group/channel (standard section 4 vocabulary); :time is
;; a unix float; :out is boolean; :type-word is the section 3 rule 4
;; kind word for media (photo/sticker/file/voice) or nil for text.

;; The account's own JID lives in `whatsapp-org--self-jid', declared
;; with the session section above.

(defun whatsapp-org--kind-of (jid)
  "Map a chat JID to the section 4 :KIND: vocabulary."
  (cond ((string-suffix-p "@g.us" jid) 'group)
        ((string-suffix-p "@newsletter" jid) 'channel)
        (t 'im)))

(defun whatsapp-org--kind-word (type)
  "The section 3 rule 4 kind word for a message TYPE string."
  (cdr (assoc type '(("image" . "photo")
                     ("sticker" . "sticker")
                     ("document" . "file")
                     ("audio" . "voice")
                     ("ptt" . "voice")
                     ("video" . "video")
                     ("location" . "location")
                     ("contact" . "contact")
                     ("poll" . "poll")))))

(defun whatsapp-org--parse-time (v)
  "Return V (unix seconds or RFC3339 string) as a float, or 0.0."
  (cond ((numberp v) (float v))
        ((stringp v)
         (if (string-match-p "\\`[0-9]+\\(\\.[0-9]*\\)?\\'" v)
             (float (string-to-number v))
           (float (or (ignore-errors
                        (time-convert (parse-iso8601-time-string v)
                                      'integer))
                      0))))
        (t 0.0)))

(defun whatsapp-org--self-sender-p (sender)
  "Non-nil when SENDER is the account itself."
  (and whatsapp-org--self-jid
       (not (string-empty-p sender))
       (string= (whatsapp-org--s sender) whatsapp-org--self-jid)))

(defun whatsapp-org--chat-from-conversation (row name-fn)
  "Build one internal chat plist from a `chat.conversations' ROW.
NAME-FN (jid -> display name) resolves group and contact names."
  (let* ((jid (whatsapp-org--s (or (cdr (assq 'chat_jid row))
                                   (cdr (assq 'ChatJID row)))))
         (type (whatsapp-org--s (or (cdr (assq 'message_type row)) "")))
         (sender (whatsapp-org--s (or (cdr (assq 'sender_jid row))
                                      (cdr (assq 'SenderJID row)) ""))))
    `(:id ,jid
          :name ,(funcall name-fn jid)
          :kind ,(whatsapp-org--kind-of jid)
          :last-time ,(whatsapp-org--parse-time
                       (or (cdr (assq 'timestamp row))
                           (cdr (assq 'Timestamp row))))
          :out ,(whatsapp-org--self-sender-p sender)
          :type-word ,(unless (string-empty-p type)
                        (whatsapp-org--kind-word type))
          :last-text ,(whatsapp-org--s
                       (or (cdr (assq 'text_content row))
                           (cdr (assq 'TextContent row)))))))

(defun whatsapp-org--names-function ()
  "Return a closure resolving chat JIDs to display names.
Group names come from `group.list' and contact names from
`user.contacts', both fetched once per call; an unresolved JID
degrades to its local part -- a renamed upstream may degrade a
preview, never break a render (standard section 1)."
  (let ((names (make-hash-table :test #'equal)))
    (dolist (group (cdr (assq 'Groups (whatsapp-org--rpc "group.list"))))
      (puthash (whatsapp-org--s (cdr (assq 'JID group)))
               (whatsapp-org--s (cdr (assq 'Name group)))
               names))
    (let ((contacts (whatsapp-org--rpc "user.contacts")))
      (when (whatsapp-org--truthy contacts)
        (pcase-dolist (`(,jid . ,info) contacts)
          (let ((name (or (cdr (assq 'FullName info))
                          (cdr (assq 'PushName info))
                          (cdr (assq 'BusinessName info)))))
            (when (and (whatsapp-org--truthy name)
                       (not (string-empty-p (whatsapp-org--s name))))
              (puthash (whatsapp-org--s jid)
                       (whatsapp-org--s name) names))))))
    (lambda (jid)
      (or (gethash jid names)
          (and (string-match "\\`\\([^@]+\\)@" jid)
               (match-string 1 jid))
          jid))))

(defun whatsapp-org--message-from-row (row name-fn)
  "Build one internal message plist from a history ROW or event."
  (let* ((sender (whatsapp-org--s (or (cdr (assq 'sender_jid row))
                                      (cdr (assq 'SenderJID row))
                                      (cdr (assq 'sender row))
                                      (cdr (assq 'From row)) "")))
         (type (whatsapp-org--s (or (cdr (assq 'message_type row)) "")))
         (out (whatsapp-org--self-sender-p sender)))
    `(:id ,(whatsapp-org--s (or (cdr (assq 'message_id row))
                                (cdr (assq 'MessageID row))
                                (cdr (assq 'Id row))))
          :author ,sender
          :author-name ,(if out "me" (funcall name-fn sender))
          :time ,(whatsapp-org--parse-time
                  (or (cdr (assq 'timestamp row))
                      (cdr (assq 'Timestamp row))))
          :out ,out
          :type-word ,(unless (string-empty-p type)
                        (whatsapp-org--kind-word type))
          :text ,(whatsapp-org--s
                  (or (cdr (assq 'text_content row))
                      (cdr (assq 'TextContent row))
                      (cdr (assq 'text row))
                      (cdr (assq 'Body row)))))))

;;;; Fixtures (demo mode)

(defun whatsapp-org--fixture-index ()
  "The demo chat list: `whatsapp-org-demo' serves this."
  (list `(:id "8801@s.whatsapp.net" :name "Amma" :kind im
              :last-time ,(- (float-time) 240)
              :out nil :type-word nil :last-text "call me tonight")
        `(:id "120363@g.us" :name "khalidmacs hq" :kind group
              :last-time ,(- (float-time) 90)
              :out t :type-word nil :last-text "on it -- standard first")
        `(:id "8802@s.whatsapp.net" :name "Abbu" :kind im
              :last-time ,(- (float-time) 7200)
              :out nil :type-word "photo" :last-text "")))

(defun whatsapp-org--fixture-messages (_chat-id)
  "Two demo messages (oldest first)."
  (list `(:id "m1" :author "8801@s.whatsapp.net" :author-name "them"
              :time ,(- (float-time) 200)
              :out nil :type-word nil :text "new project for you")
        `(:id "m2" :author "" :author-name "me"
              :time ,(- (float-time) 100)
              :out t :type-word nil
              :text "sending from the Org buffer")))

;;;; The chat list (standard section 3)

;; The read-marker state is declared here, before both of its
;; readers (the list's --unread and the view's --unread-id): the
;; read-markers section further down only defines the accessors.
(defvar whatsapp-org--read-state nil
  "Alist of (CHAT-ID . UNIX-SECONDS) last seen by the user.")

(defvar whatsapp-org--read-state-loaded nil
  "Non-nil once the markers were read from disk this session.")

(defvar whatsapp-org-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'whatsapp-org-open-chat)
    (define-key map [mouse-1] #'whatsapp-org-open-chat)
    (define-key map (kbd "g") #'whatsapp-org-refresh)
    (define-key map (kbd "j") #'whatsapp-org-jump-unread)
    (define-key map (kbd "n") #'whatsapp-org-next-chat)
    (define-key map (kbd "p") #'whatsapp-org-prev-chat)
    (define-key map (kbd "q") #'bury-buffer)
    map)
  "Keymap for the WhatsApp Org chat list (standard section 7 verbs).
`mouse-1' is bound to the open verb for touch displays (section 7:
a single tap is RET there).")

(define-derived-mode whatsapp-org-mode org-mode "WhatsApp Org"
  "The WhatsApp chat list buffer (ORG-CHAT-STANDARD section 3)."
  (when whatsapp-org-read-only
    (read-only-mode 1))
  (buffer-disable-undo))

(defvar whatsapp-org--locations (make-hash-table :test #'equal)
  "Hash table CHAT-ID -> (BEG . END) of its two list lines.")

(defvar whatsapp-org--chats nil
  "The chats of the last list render, in render order.")

(defun whatsapp-org--group-of (chat)
  "The list group CHAT lands in (section 3, rule 1)."
  ;; `whatsapp-org-groups' is (GROUP-NAME . MATCH-REGEXP): the NAME
  ;; is the car; the first matching entry wins.
  (or (car (seq-find (lambda (pair)
                       (string-match-p (cdr pair) (plist-get chat :name)))
                     whatsapp-org-groups))
      whatsapp-org-fallback-group))

(defun whatsapp-org--relative-time (unix)
  "Section 3 rule 4 relative time for UNIX seconds."
  (let ((delta (max 0 (- (float-time) unix))))
    (cond ((< delta 60) "now")
          ((< delta 3600) (format "%dm" (truncate (/ delta 60))))
          ((< delta 86400) (format "%dh" (truncate (/ delta 3600))))
          (t (format-time-string "%b %e" unix)))))

(defun whatsapp-org--chat-lines (chat unread)
  "Return CHAT as exactly two list lines (section 3, rule 2).
UNREAD is the rendered unread count for its tag pair."
  (let* ((tags (concat (when (> unread 0)
                         (format ":unread:%d:" unread))
                       (when (eq (plist-get chat :kind) 'group)
                         ":group:")))
         (name (propertize (plist-get chat :name)
                           'face (if (> unread 0)
                                     'whatsapp-org-unread-face
                                   'whatsapp-org-preview-face)))
         (preview (concat
                   (propertize (whatsapp-org--relative-time
                                (plist-get chat :last-time))
                               'face 'whatsapp-org-time-face)
                   "  "
                   (if (plist-get chat :out) "^" "v")
                   " "
                   (propertize (or (plist-get chat :type-word)
                                   (plist-get chat :last-text)
                                   "")
                               'face 'whatsapp-org-preview-face))))
    (concat "** " name
            (unless (string-empty-p tags) (concat " " tags))
            "\n"
            preview)))

(defun whatsapp-org--chats ()
  "The canonical chat list: daemon answers or fixtures."
  (if whatsapp-org-demo
      (whatsapp-org--fixture-index)
    (let* ((name-fn (whatsapp-org--names-function))
           (data (whatsapp-org--rpc "chat.conversations"
                                    `((limit . 100))))
           (rows (delq nil (cdr (assq 'chats data)))))
      (mapcar (lambda (row)
                (whatsapp-org--chat-from-conversation row name-fn))
              rows))))

(defun whatsapp-org--unread (chat)
  "CHAT's unread count from the local read markers.
1 when its newest message is incoming and past the marker -- a chat
never opened (no marker) counts as unread, unlike lark-org's
first-sight baselining: a fresh install starts at unread."
  (whatsapp-org--read-state-ensure)
  (let ((marker (cdr (assoc (plist-get chat :id)
                            whatsapp-org--read-state))))
    (if (and (or (not marker)
                 (> (plist-get chat :last-time) marker))
             (not (plist-get chat :out)))
        1 0)))

(defun whatsapp-org--render-list ()
  "Erase and redraw the whole chat list (the `g' verb)."
  (let* ((inhibit-read-only t)
         (current (whatsapp-org--chat-at-point))
         (chats (whatsapp-org--chats)))
    (erase-buffer)
    (clrhash whatsapp-org--locations)
    (setq whatsapp-org--chats chats)
    ;; Group chats under their level-1 headings: FIRST-SEEN group
    ;; order, one bucket per group.  assoc/remove compare with
    ;; `equal' -- group names are strings, and eq-tested alist
    ;; deletions leaked duplicate buckets.
    (let ((order nil)
          (buckets nil))
      (dolist (chat chats)
        (let ((group (whatsapp-org--group-of chat)))
          (unless (member group order)
            (setq order (append order (list group))))
          (let ((existing (cdr (assoc group buckets))))
            (setq buckets
                  (cons (cons group (append existing (list chat)))
                        (remove (assoc group buckets) buckets))))))
      (dolist (group order)
        (insert "* " group "\n")
        (dolist (chat (cdr (assoc group buckets)))
          (let* ((beg (point))
                 (lines (whatsapp-org--chat-lines
                         chat (whatsapp-org--unread chat))))
            (insert lines "\n")
            (put-text-property beg (+ beg (length lines))
                               'whatsapp-org-chat (plist-get chat :id))
            (puthash (plist-get chat :id) (cons beg (point))
                     whatsapp-org--locations)))))
    (goto-char (or (and current
                        (car (gethash (plist-get current :id)
                                      whatsapp-org--locations)))
                   (whatsapp-org--first-unread)
                   (point-min)))))

;;;###autoload
(defun whatsapp-org-refresh ()
  "Redraw the WhatsApp chat list."
  (interactive)
  (unless (derived-mode-p 'whatsapp-org-mode)
    (user-error "Not in a `whatsapp-org-mode' buffer"))
  (whatsapp-org--render-list))

(defun whatsapp-org--chat-at-point ()
  "The chat plist at point, or nil."
  (let ((id (get-text-property (point) 'whatsapp-org-chat)))
    (and id (seq-find (lambda (chat)
                        (equal (plist-get chat :id) id))
                      whatsapp-org--chats))))

(defun whatsapp-org--first-unread ()
  "Point on the first chat with unread messages, or nil."
  (save-excursion
    (goto-char (point-min))
    (let ((found nil))
      (while (and (not found) (not (eobp)))
        (let ((chat (whatsapp-org--chat-at-point)))
          (when (and chat (> (whatsapp-org--unread chat) 0))
            (setq found (point))))
        (forward-line 1))
      found)))

;;;###autoload
(defun whatsapp-org ()
  "Open the WhatsApp chat list, ORG-CHAT-STANDARD section 3 grammar."
  (interactive)
  (with-current-buffer (get-buffer-create whatsapp-org-buffer-name)
    (unless (derived-mode-p 'whatsapp-org-mode)
      (whatsapp-org-mode))
    (whatsapp-org--render-list)
    (pop-to-buffer (current-buffer))))

(defun whatsapp-org--chat-at-point-or-error ()
  "The chat at point, or a `user-error'."
  (or (whatsapp-org--chat-at-point)
      (user-error "Point is not on a chat")))

;;;###autoload
(defun whatsapp-org-open-chat (chat)
  "Open CHAT (the chat at point, interactively) in a section 4 view."
  (interactive (list (whatsapp-org--chat-at-point-or-error)))
  (whatsapp-org--view (plist-get chat :id) (plist-get chat :name)
                      (plist-get chat :kind)))

;;;###autoload
(defun whatsapp-org-next-chat (&optional arg)
  "Move to the ARGth next chat heading."
  (interactive "p")
  (whatsapp-org--move-chat (or arg 1)))

;;;###autoload
(defun whatsapp-org-prev-chat (&optional arg)
  "Move to the ARGth previous chat heading."
  (interactive "p")
  (whatsapp-org--move-chat (- (or arg 1))))

(defun whatsapp-org--move-chat (delta)
  "Move DELTA chat headings over in the list."
  (dotimes (_ (abs delta))
    (org-forward-heading-same-level (cl-signum delta))))

;;;###autoload
(defun whatsapp-org-jump-unread ()
  "Put point on the first chat with unread messages."
  (interactive)
  (let ((pos (whatsapp-org--first-unread)))
    (if pos
        (goto-char pos)
      (message "whatsapp-org: no unread chats"))))

;;;; Read markers (the local unread model, lark-org style)

;; The conversations endpoint carries no unread model, so -- exactly
;; like lark-org -- this package keeps its own: a per-chat last-seen
;; unix time, stamped when a view renders, persisted between sessions.
;; The state variables themselves are declared with the chat list
;; section above (their first readers live there).

(defun whatsapp-org--read-state-ensure ()
  "Load the read markers once; a missing file reads as none."
  (unless whatsapp-org--read-state-loaded
    (setq whatsapp-org--read-state-loaded t)
    (setq whatsapp-org--read-state
          (ignore-errors
            (with-temp-buffer
              (insert-file-contents whatsapp-org-read-state-file)
              (goto-char (point-min))
              (read (current-buffer)))))))

(defun whatsapp-org--read-state-save ()
  "Persist the read markers."
  (ignore-errors
    (with-temp-file whatsapp-org-read-state-file
      (print whatsapp-org--read-state (current-buffer)))))

(defun whatsapp-org--mark-read (chat-id unix)
  "Stamp CHAT-ID as seen up to UNIX and persist.
No setf/alist-get: CHAT-IDs are strings, and the eq-tested alist
places would silently shadow; assoc + setcdr keeps ONE entry."
  (whatsapp-org--read-state-ensure)
  (let ((slot (assoc chat-id whatsapp-org--read-state)))
    (if slot
        (when (> unix (cdr slot))
          (setcdr slot unix))
      (push (cons chat-id unix) whatsapp-org--read-state)))
  (whatsapp-org--read-state-save))

;;;; The chat view (standard section 4)

(defvar whatsapp-org-view-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "g") #'whatsapp-org-view-refresh)
    (define-key map (kbd "j") #'whatsapp-org-view-jump-unread)
    (define-key map (kbd "C-c C-c") #'whatsapp-org-send-draft)
    (define-key map (kbd "q") #'bury-buffer)
    map)
  "Keymap for a WhatsApp Org conversation view (section 7 verbs).")

(define-derived-mode whatsapp-org-view-mode org-mode "WhatsApp Org"
  "The WhatsApp conversation view (ORG-CHAT-STANDARD section 4)."
  (when whatsapp-org-read-only
    (read-only-mode 1))
  (buffer-disable-undo))

(defvar-local whatsapp-org--view-chat-id nil
  "The JID of the conversation shown in this view buffer.")

(defvar-local whatsapp-org--view-name nil
  "The display name of the conversation shown in this view buffer.")

(defvar-local whatsapp-org--view-kind nil
  "The KIND of the conversation shown in this view buffer.")

(defun whatsapp-org--messages (chat-id)
  "CHAT-ID's stored messages, oldest first (internal plist form)."
  (if whatsapp-org-demo
      (whatsapp-org--fixture-messages chat-id)
    (let* ((name-fn (whatsapp-org--names-function))
           (data (whatsapp-org--rpc
                  "chat.messages"
                  `((chat_jid . ,chat-id)
                    (limit . ,whatsapp-org-history-limit))))
           (rows (reverse (cdr (assq 'messages data)))))
      (mapcar (lambda (row)
                (whatsapp-org--message-from-row row name-fn))
              (delq nil rows)))))

(defun whatsapp-org--format-time (unix)
  "INACTIVE timestamp for a view message heading (section 4, rule 2)."
  (format-time-string "[%Y-%m-%d %a %H:%M]" unix))

(defun whatsapp-org--message-lines (msg)
  "MSG as the two to four view lines of section 4 rules 2-4.
Returns (HEADING-LINE . BODY-LINE); the PROPERTIES drawer lines are
rendered by the caller between the two."
  (cons (concat "** "
                (whatsapp-org--format-time (plist-get msg :time))
                " "
                (plist-get msg :author-name)
                (when (plist-get msg :out) " :out:"))
        (concat "   "
                (or (plist-get msg :type-word)
                    (plist-get msg :text)
                    ""))))

(defun whatsapp-org--render-view (chat-id name kind messages unread-id)
  "Erase and redraw the whole conversation view.
CHAT-ID/NAME/KIND head the section 4 level-1 heading; MESSAGES is the
internal plist list, oldest first; UNREAD-ID is the first unread
message id, or nil."
  (let ((inhibit-read-only t))
    (erase-buffer)
    (insert "#+STARTUP: overview\n")
    (insert "* " name "\n")
    (insert ":PROPERTIES:\n"
            ":CHAT-ID:  " chat-id "\n"
            ":KIND:     " (symbol-name kind) "\n"
            ":END:\n")
    (dolist (msg messages)
      (let ((lines (whatsapp-org--message-lines msg)))
        ;; `insert' takes no nil argument: concat the optional tag
        ;; onto the heading string first.
        (insert (concat (car lines)
                        (when (equal (plist-get msg :id) unread-id)
                          " :unread:"))
                "\n")
        (insert "   :PROPERTIES:\n"
                "   :MSG-ID:  " (plist-get msg :id) "\n"
                "   :AUTHOR: " (plist-get msg :author) "\n"
                "   :END:\n")
        (insert (cdr lines) "\n")))
    (goto-char (point-max))))

(defun whatsapp-org--view (chat-id name kind)
  "Open the section 4 view for CHAT-ID named NAME of KIND."
  (let* ((messages (whatsapp-org--messages chat-id))
         (newest (and messages
                      (plist-get (car (last messages)) :time)))
         (unread-id (whatsapp-org--unread-id chat-id messages)))
    (pop-to-buffer
     (with-current-buffer (get-buffer-create
                           (format "*WhatsApp Org: %s*" name))
       (unless (derived-mode-p 'whatsapp-org-view-mode)
         (whatsapp-org-view-mode))
       (setq whatsapp-org--view-chat-id chat-id
             whatsapp-org--view-name name
             whatsapp-org--view-kind kind)
       (current-buffer)))
    (whatsapp-org--render-view chat-id name kind messages unread-id)
    (when (and newest (> newest 0))
      (whatsapp-org--mark-read chat-id newest))))

(defun whatsapp-org--unread-id (chat-id messages)
  "The MSG-ID of the first message past CHAT-ID's read marker.
No marker yet (never opened): the first INCOMING message is the
unread one, matching the list's no-marker unread rule."
  (whatsapp-org--read-state-ensure)
  (let ((marker (cdr (assoc chat-id whatsapp-org--read-state))))
    (plist-get
     (seq-find (lambda (msg)
                 (and (not (plist-get msg :out))
                      (or (not marker)
                          (> (plist-get msg :time) marker))))
               messages)
     :id)))

;;;###autoload
(defun whatsapp-org-view-refresh ()
  "Redraw the conversation view (the `g' verb)."
  (interactive)
  (unless (derived-mode-p 'whatsapp-org-view-mode)
    (user-error "Not in a `whatsapp-org-view-mode' buffer"))
  (whatsapp-org--view whatsapp-org--view-chat-id
                     whatsapp-org--view-name
                     whatsapp-org--view-kind))

;;;###autoload
(defun whatsapp-org-view-jump-unread ()
  "Put point on the first unread message of this view."
  (interactive)
  (goto-char (point-min))
  (if (re-search-forward ":unread:" nil t)
      (goto-char (match-beginning 0))
    (message "whatsapp-org: nothing unread in this chat")))

;;;; Sending (section 4, rule 8)

(defun whatsapp-org--send-text (chat-id text)
  "Send TEXT to CHAT-ID; return the backend message id on success.
The seam rule applies: the live path calls `chat.send.text'; a stub
answers without any process."
  (let* ((answer (whatsapp-org--rpc
                  "chat.send.text"
                  `((Phone . ,chat-id)
                    (Body . ,text))))
         (id (whatsapp-org--s (or (cdr (assq 'Id answer))
                                   (cdr (assq 'id answer))))))
    (when (string-empty-p id)
      (signal 'whatsapp-org-rpc-error
               (list "chat.send.text answered without an id")))
    id))

(defun whatsapp-org--on-draft-heading-p ()
  "Non-nil when point is on a draft heading."
  (save-excursion
    (org-back-to-heading t)
    (member "draft" (org-get-tags nil 'local))))

(defun whatsapp-org--draft-body ()
  "The body text of the draft heading at point."
  (save-excursion
    (org-back-to-heading t)
    (forward-line 1)
    (when (looking-at "[ \t]*:PROPERTIES:")
      (re-search-forward ":END:" nil t)
      (forward-line 1))
    (skip-chars-forward " \t")
    (buffer-substring (point) (line-end-position))))

(defun whatsapp-org--retag-heading (from to)
  "Retag the heading at point FROM to TO (both tag strings)."
  (save-excursion
    (org-back-to-heading t)
    (let ((end (line-end-position)))
      (when (re-search-forward (concat " :" from ":") end t)
        (replace-match (concat " :" to ":") t t nil)))))

(defun whatsapp-org--insert-draft ()
  "Insert a new draft heading at the end of the view."
  (let ((inhibit-read-only t))
    (goto-char (point-max))
    (insert "** " (whatsapp-org--format-time (float-time))
            " me :draft:\n"
            "   :PROPERTIES:\n"
            "   :MSG-ID:  draft\n"
            "   :AUTHOR: \n"
            "   :END:\n"
            "   \n")
    (goto-char (point-max))
    (forward-line -1)
    (end-of-line))
  (when whatsapp-org-read-only
    (read-only-mode -1)))

;;;###autoload
(defun whatsapp-org-new-draft ()
  "Start composing a message at the end of the view (rule 8)."
  (interactive)
  (unless (derived-mode-p 'whatsapp-org-view-mode)
    (user-error "Not in a `whatsapp-org-view-mode' buffer"))
  (whatsapp-org--insert-draft))

;;;###autoload
(defun whatsapp-org-send-draft ()
  "Send the draft heading at point (C-c C-c, section 4 rule 8).
On success the heading retags :draft: to :out: and stamps the backend
message id; on failure it retags to :err: and re-signals -- the write
path never degrades silently."
  (interactive)
  (unless (whatsapp-org--on-draft-heading-p)
    (user-error "Point is not on a draft heading (M-x whatsapp-org-new-draft)"))
  (let ((text (string-trim (whatsapp-org--draft-body))))
    (when (string-empty-p text)
      (user-error "The draft is empty"))
    (condition-case err
        (let ((id (whatsapp-org--send-text whatsapp-org--view-chat-id
                                           text)))
          (let ((inhibit-read-only t))
            (whatsapp-org--retag-heading "draft" "out")
            (org-set-property "MSG-ID" id))
          (message "whatsapp-org: sent (%s)" id))
      (error
       (let ((inhibit-read-only t))
         (whatsapp-org--retag-heading "draft" "err"))
       (signal (car err) (cdr err))))))

;;;; Live updates (section 4, rule 6)

(defun whatsapp-org--handle-notification (method params)
  "Dispatch one daemon notification (METHOD PARAMS)."
  (let ((data (cdr (assq 'data params))))
    (pcase method
      ('QR
       (let ((qr (whatsapp-org--s (or (cdr (assq 'QRCode data))
                                       (cdr (assq 'qr data))))))
         (unless (string-empty-p qr)
           (whatsapp-org--qr-buffer qr))))
      ('PairSuccess
       (let ((jid (whatsapp-org--s (or (cdr (assq 'jid data))
                                        (cdr (assq 'JID data))))))
         (unless (string-empty-p jid)
           (setq whatsapp-org--self-jid jid)))
       (message "whatsapp-org: paired"))
      ('PairError
       (message "whatsapp-org: pairing failed -- see the QR buffer"))
      ('Message
       (whatsapp-org--append-message (or data params)))
      (_ nil))))

(defun whatsapp-org--append-message (row)
  "Append a Message notification ROW to the open view, if it matches.
Folding and point state survive: the insert goes to point-max inside
`save-excursion', and the read marker advances so the chat stops
counting as unread (section 4, rule 6)."
  (let* ((chat-jid (whatsapp-org--s (or (cdr (assq 'chat_jid row))
                                        (cdr (assq 'ChatJID row))
                                        (cdr (assq 'chat row)))))
         (buf (and (not (string-empty-p chat-jid))
                   (seq-find
                    (lambda (b)
                      (and (buffer-live-p b)
                           (equal (buffer-local-value
                                   'whatsapp-org--view-chat-id b)
                                  chat-jid)))
                    (buffer-list)))))
    (when buf
      (let* ((name-fn (lambda (jid)
                        (if (string-empty-p jid)
                            "them"
                          (string-match "\\`\\([^@]+\\)" jid)
                          (match-string 1 jid))))
             (msg (whatsapp-org--message-from-row row name-fn)))
        (with-current-buffer buf
          (let ((inhibit-read-only t))
            (save-excursion
              (goto-char (point-max))
              (let ((lines (whatsapp-org--message-lines msg)))
                (insert (car lines) "\n")
                (insert "   :PROPERTIES:\n"
                        "   :MSG-ID:  " (plist-get msg :id) "\n"
                        "   :AUTHOR: " (plist-get msg :author) "\n"
                        "   :END:\n")
                (insert (cdr lines) "\n"))
              (whatsapp-org--mark-read chat-jid
                                       (plist-get msg :time)))))))))

;;;; Leader-key entry points (the khalidmacs kit binds these itself)

;;;###autoload
(defun whatsapp-org-list ()
  "Open the WhatsApp chat list (the `ww' leader verb)."
  (interactive)
  (whatsapp-org))

;;;###autoload
(defun whatsapp-org-open-unread ()
  "Jump to the first unread chat and open its view (`wn')."
  (interactive)
  (whatsapp-org-jump-unread)
  (whatsapp-org-open-chat (whatsapp-org--chat-at-point-or-error)))

(provide 'whatsapp-org)
;;; whatsapp-org.el ends here
