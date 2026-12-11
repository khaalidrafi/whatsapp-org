;;; whatsapp-org-tests.el --- ERT suite for whatsapp-org  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 whatsapp-org authors
;; SPDX-License-Identifier: GPL-3.0-or-later

;; Every test runs against the demo fixtures or a stubbed RPC seam
;; (standard section 9.9): no test spawns a process, touches the
;; network, or reads a real WhatsApp account.  No secret, token or QR
;; payload appears anywhere in this file.

;;; Code:

(require 'ert)
(require 'whatsapp-org)

(defun whatsapp-org-tests--reset-state ()
  "Reset every piece of package state between tests."
  (setq whatsapp-org--chats nil
        whatsapp-org--read-state nil
        whatsapp-org--read-state-loaded nil
        whatsapp-org--self-jid "me@s.whatsapp.net")
  (clrhash whatsapp-org--locations)
  (dolist (buf (buffer-list))
    (when (or (string-match-p "\\`\\*WhatsApp Org"
                              (buffer-name buf))
              (string-prefix-p "*whatsapp-org-qr*" (buffer-name buf)))
      (let ((kill-buffer-query-functions nil))
        (kill-buffer buf)))))

(defmacro whatsapp-org-tests--with-fresh-list (&rest body)
  "Run BODY with a rendered demo list buffer and a temp state file."
  (declare (indent 0))
  `(let ((whatsapp-org-demo t)
         (whatsapp-org-read-state-file
          (expand-file-name "read-state"
                            (make-temp-file "whatsapp-org-tests" t)))
         (whatsapp-org-groups '(("Family" . "Amma\\|Abbu")))
         (whatsapp-org-fallback-group "Chats"))
     (whatsapp-org-tests--reset-state)
     (unwind-protect
         (progn ,@body)
       (whatsapp-org-tests--reset-state))))

(defmacro whatsapp-org-tests--with-rpc-stub (stub &rest body)
  "Run BODY with `whatsapp-org-rpc-function' bound to STUB."
  (declare (indent 1))
  `(let ((whatsapp-org-rpc-function ,stub))
     ,@body))

;;;; The list grammar (section 3)

(ert-deftest whatsapp-org-tests-list-grammar ()
  "Level-1 groups, level-2 chats, exactly two lines per chat."
  (whatsapp-org-tests--with-fresh-list
    (whatsapp-org)
    (with-current-buffer whatsapp-org-buffer-name
      (goto-char (point-min))
      ;; level-1 group headings exist
      (should (re-search-forward "^\\* Family$" nil t))
      (should (re-search-forward "^\\* Chats$" nil t))
      ;; every chat is a level-2 heading followed by ONE preview line
      (goto-char (point-min))
      (let ((chats 0))
        (while (re-search-forward "^\\*\\* " nil t)
          (setq chats (1+ chats))
          (forward-line 1)
          (should (looking-at-p "[^*]"))
          (forward-line 1))
        (should (= chats 3))))))

(ert-deftest whatsapp-org-tests-list-group-match-first-wins ()
  "First matching group wins; nothing matches lands in the fallback."
  (whatsapp-org-tests--with-fresh-list
    (let ((chat (seq-find (lambda (c)
                            (equal (plist-get c :id) "8801@s.whatsapp.net"))
                          (whatsapp-org--fixture-index))))
      (should (equal (whatsapp-org--group-of chat) "Family"))
      (should (equal (whatsapp-org--group-of
                      (plist-put (copy-sequence chat) :name "stranger"))
                     "Chats")))))

(ert-deftest whatsapp-org-tests-list-preview-grammar ()
  "Preview = relative time + arrow + one line of plain text or kind word."
  (whatsapp-org-tests--with-fresh-list
    (whatsapp-org)
    (with-current-buffer whatsapp-org-buffer-name
      (goto-char (point-min))
      ;; incoming text chat (its :unread:1: pair comes first, section 5)
      (should (re-search-forward
               "^\\*\\* Amma :unread:1:\n[a-z0-9]+  v call me tonight$" nil t))
      ;; outgoing chat uses the up arrow (two spaces, like every preview)
      (should (re-search-forward
               "^\\*\\* khalidmacs hq :group:\n[a-z0-9]+  \\^ on it" nil t))
      ;; a media message renders the kind word, never raw markup
      ;; (Abbu renders BEFORE hq -- back to the top first)
      (goto-char (point-min))
      (should (re-search-forward
               "^\\*\\* Abbu :unread:1:\n[a-z0-9]+  v photo$" nil t)))))

(ert-deftest whatsapp-org-tests-list-unread-tag-pair ()
  "Unread chats render the :unread:N: tag pair (section 5)."
  (whatsapp-org-tests--with-fresh-list
    ;; no read markers yet: the two incoming chats count as unread
    (whatsapp-org)
    (with-current-buffer whatsapp-org-buffer-name
      (goto-char (point-min))
      (should (re-search-forward "^\\*\\* Amma :unread:1:" nil t))
      ;; our own last message reads as seen
      (should (re-search-forward "^\\*\\* khalidmacs hq :group:" nil t)))))

;;;; The view grammar (section 4)

(ert-deftest whatsapp-org-tests-view-grammar ()
  "One level-1 conversation with CHAT-ID/KIND, one level-2 message per
message, inactive timestamps, MSG-ID/AUTHOR drawers."
  (whatsapp-org-tests--with-fresh-list
    (whatsapp-org--view "8801@s.whatsapp.net" "Amma" 'im)
    (with-current-buffer "*WhatsApp Org: Amma*"
      (goto-char (point-min))
      (should (re-search-forward "^\\* Amma$" nil t))
      (should (re-search-forward "^:CHAT-ID:  8801@s.whatsapp.net$" nil t))
      (should (re-search-forward "^:KIND:     im$" nil t))
      ;; message headings: inactive timestamp + author (the never-opened
      ;; chat's first incoming message carries the section 5 :unread:)
      (should (re-search-forward
               "^\\*\\* \\[....-..-.. ... ..:..\\] them :unread:$" nil t))
      (should (re-search-forward
               "^\\*\\* \\[....-..-.. ... ..:..\\] me :out:$" nil t))
      ;; per-message drawers (section 4, rule 4) -- back to the top:
      ;; the previous searches left point past m1's drawer
      (goto-char (point-min))
      (should (re-search-forward "^   :MSG-ID:  m1$" nil t))
      (should (re-search-forward "^   :MSG-ID:  m2$" nil t)))))

(ert-deftest whatsapp-org-tests-view-unread-and-marker ()
  "First sight: the never-opened chat IS unread (the list's no-marker
rule), the view tags the first incoming message :unread:, and the
view itself stamps the read marker so the list stops counting."
  (whatsapp-org-tests--with-fresh-list
    (let ((messages (whatsapp-org--fixture-messages "8801@s.whatsapp.net")))
      (should (equal (whatsapp-org--unread-id "8801@s.whatsapp.net"
                                              messages)
                     "m1")))
    (whatsapp-org--view "8801@s.whatsapp.net" "Amma" 'im)
    (with-current-buffer "*WhatsApp Org: Amma*"
      (goto-char (point-min))
      (should (re-search-forward ":unread:" nil t)))
    ;; the marker is now stamped at the newest time: nothing unread
    (should (equal (whatsapp-org--unread
                    (seq-find (lambda (c)
                                (equal (plist-get c :id)
                                       "8801@s.whatsapp.net"))
                              (whatsapp-org--fixture-index)))
                   0))))

;;;; Drafts and sending (section 4, rule 8)

(defun whatsapp-org-tests--open-demo-view ()
  "Open the demo Amma view and return its buffer."
  (whatsapp-org-tests--with-rpc-stub
      (lambda (_method _params) nil)
    (whatsapp-org--view "8801@s.whatsapp.net" "Amma" 'im))
  (get-buffer "*WhatsApp Org: Amma*"))

(ert-deftest whatsapp-org-tests-send-draft ()
  "C-c C-c on a draft sends, retags :draft: to :out: and stamps
the backend message id (section 4, rule 8)."
  (whatsapp-org-tests--with-fresh-list
    (with-current-buffer (whatsapp-org-tests--open-demo-view)
      (whatsapp-org-new-draft)
      (should (whatsapp-org--on-draft-heading-p))
      (insert "hello from the Org buffer")
      (whatsapp-org-tests--with-rpc-stub
          (lambda (_method _params)
            '((code . 200)
              (data . ((Details . "Sent")
                       (Id . "SENTPACKET1")
                       (Timestamp . "2026-12-11T12:00:00Z")))))
        (whatsapp-org-send-draft))
      (save-excursion
        (goto-char (point-min))
        (should-not (search-forward ":draft:" nil t))
        (should (re-search-forward
                 "^\\*\\* \\[....-..-.. ... ..:..\\] me :out:$" nil t))
        ;; org-set-property aligns its own padding -- match loosely
        (should (re-search-forward "^   :MSG-ID: +SENTPACKET1$" nil t))))))

(ert-deftest whatsapp-org-tests-failed-send-retags-err ()
  "A failed send retags :draft: to :err: and re-signals -- the write
path never degrades silently."
  (whatsapp-org-tests--with-fresh-list
    (with-current-buffer (whatsapp-org-tests--open-demo-view)
      (whatsapp-org-new-draft)
      (insert "this one will not leave")
      (whatsapp-org-tests--with-rpc-stub
          (lambda (_method _params)
            (signal 'whatsapp-org-rpc-error '("stub failure")))
        (should-error (whatsapp-org-send-draft)
                      :type 'whatsapp-org-rpc-error))
      (save-excursion
        (goto-char (point-min))
        (should (re-search-forward ":err:" nil t))
        (should-not (search-forward ":draft:" nil t))))))

;;;; The RPC seam (standard section 9.9)

(ert-deftest whatsapp-org-tests-rpc-unwraps-envelope ()
  "The wuzapi envelope {code,data} is unwrapped once in the seam."
  (whatsapp-org-tests--with-rpc-stub
      (lambda (_method _params)
        '((code . 200)
          (data . ((Details . "Connected!") (jid . "8801999@s.whatsapp.net")))))
    (should (equal (whatsapp-org--rpc "session.connect" nil)
                   '((Details . "Connected!")
                     (jid . "8801999@s.whatsapp.net"))))))

(ert-deftest whatsapp-org-tests-rpc-signals-on-bad-code ()
  "A non-zero wuzapi code signals `whatsapp-org-rpc-error'."
  (whatsapp-org-tests--with-rpc-stub
      (lambda (_method _params)
        '((code . 401)
          (data . ((Details . "Unauthorized")))))
    (should-error (whatsapp-org--rpc "user.contacts" nil)
                  :type 'whatsapp-org-rpc-error)))

;;;; Data adapters

(ert-deftest whatsapp-org-tests-kind-of-and-kind-word ()
  "JIDs map to the section 4 KIND vocabulary; media types map to the
section 3 kind words."
  (should (eq (whatsapp-org--kind-of "120363@g.us") 'group))
  (should (eq (whatsapp-org--kind-of "8801@s.whatsapp.net") 'im))
  (should (eq (whatsapp-org--kind-of "123@newsletter") 'channel))
  (should (equal (whatsapp-org--kind-word "image") "photo"))
  (should (equal (whatsapp-org--kind-word "ptt") "voice"))
  (should (equal (whatsapp-org--kind-word "document") "file"))
  (should (eq (whatsapp-org--kind-word "text") nil)))

(ert-deftest whatsapp-org-tests-parse-time ()
  "Unix seconds and RFC3339 strings both become unix floats."
  (should (equal (whatsapp-org--parse-time 1700000000) 1700000000.0))
  (should (equal (whatsapp-org--parse-time "1700000000") 1700000000.0))
  (should (> (whatsapp-org--parse-time "2026-12-11T12:00:00Z") 0))
  (should (equal (whatsapp-org--parse-time nil) 0.0)))

(ert-deftest whatsapp-org-tests-out-classification ()
  "The account's own JID is an :out: message; anything else is not."
  (let ((whatsapp-org--self-jid "8801@s.whatsapp.net"))
    (let ((row '((sender_jid . "8801@s.whatsapp.net")
                 (message_id . "a")
                 (timestamp . 1700000000)
                 (text_content . "mine"))))
      (should (plist-get (whatsapp-org--message-from-row
                         row (lambda (_) "x"))
                         :out)))
    (let ((row '((sender_jid . "8802@s.whatsapp.net")
                 (message_id . "b")
                 (timestamp . 1700000000)
                 (text_content . "theirs"))))
      (should-not (plist-get (whatsapp-org--message-from-row
                             row (lambda (_) "x"))
                            :out)))))

;;;; Read markers

(ert-deftest whatsapp-org-tests-read-state-roundtrip ()
  "Markers persist and reload; a corrupt file reads as none."
  (let ((whatsapp-org-read-state-file
         (expand-file-name "read-state"
                           (make-temp-file "whatsapp-org-tests" t))))
    (whatsapp-org--mark-read "c@x" 100.0)
    (should (equal (cdr (assoc "c@x" whatsapp-org--read-state)) 100.0))
    ;; newer stamps win, older stamps do not regress the marker
    (whatsapp-org--mark-read "c@x" 50.0)
    (should (equal (cdr (assoc "c@x" whatsapp-org--read-state)) 100.0))
    ;; reload from disk
    (setq whatsapp-org--read-state nil
          whatsapp-org--read-state-loaded nil)
    (whatsapp-org--read-state-ensure)
    (should (equal (cdr (assoc "c@x" whatsapp-org--read-state)) 100.0))
    ;; a corrupt file never errors
    (with-temp-file whatsapp-org-read-state-file
      (insert "((broken"))
    (setq whatsapp-org--read-state nil
          whatsapp-org--read-state-loaded nil)
    (whatsapp-org--read-state-ensure)
    (should (null whatsapp-org--read-state))))

;;;; Live updates (section 4, rule 6)

(ert-deftest whatsapp-org-tests-append-message-to-open-view ()
  "A Message notification appends at point-max of the matching view
and advances the read marker."
  (whatsapp-org-tests--with-fresh-list
    (with-current-buffer (whatsapp-org-tests--open-demo-view)
      (let ((before (point-max)))
        (whatsapp-org--handle-notification
         'Message
         `((data . ((chat_jid . "8801@s.whatsapp.net")
                    (sender_jid . "8801@s.whatsapp.net")
                    (message_id . "LIVE1")
                    (timestamp . ,(truncate (float-time)))
                    (text_content . "live from the phone")))))
        (goto-char (point-min))
        (should (re-search-forward "^\\*\\* \\[....-..-.. ... ..:..\\] 8801$"
                                   nil t))
        (should (re-search-forward "^   :MSG-ID:  LIVE1$" nil t))
        (should (re-search-forward "live from the phone$" nil t))
        ;; the marker advanced past the live message
        (should (> (cdr (assoc "8801@s.whatsapp.net"
                               whatsapp-org--read-state))
                   (- (float-time) 10)))))))

(ert-deftest whatsapp-org-tests-append-ignores-other-chats ()
  "A Message for another chat appends nothing."
  (whatsapp-org-tests--with-fresh-list
    (with-current-buffer (whatsapp-org-tests--open-demo-view)
      (let ((before (point-max)))
        (whatsapp-org--handle-notification
         'Message
         `((data . ((chat_jid . "999@s.whatsapp.net")
                    (message_id . "OTHER")
                    (text_content . "not this chat")))))
        (should (equal (point-max) before))))))

(provide 'whatsapp-org-tests)
;;; whatsapp-org-tests.el ends here
