# AGENTS.md — khaalidrafi/whatsapp-org

Local law for agents working in this repo. Global owner rules apply
on top (khaalidrafi/agent-team-ci AGENTS.md is the binding law).

## Identity & commits (HARD LAW)

- Author every commit as your model identity: `MODEL <model@provider>`
  (e.g. `GLM 5.3 <glm-5.3@z.ai>`).
- End every commit message with BOTH trailers:

        Co-authored-by: <agent/harness> <agent@harness>
        Co-authored-by: Khalid Rafi <khaalidrafi@gmail.com>

- Never commit directly to `main`. Branch `ai/main` is the working
  default; feature work on `ai/<topic>`.
- One model per commit. Descriptive subjects; body holds what
  comments cannot.

## This package

- whatsapp-org — WhatsApp Messenger chats as Org buffers,
  ORG-CHAT-STANDARD v1.1 conforming (the telega-org/lark-org kit).
- Backend: a STOCK wuzapi daemon (JSON-RPC 2.0 over stdio, the wasabi
  architecture choice — see README * Backend).  The backend never
  appears in Package-Requires.  Do not vendor or fork wuzapi.
- One RPC seam only (`whatsapp-org-rpc-function'): tests stub it;
  no test spawns a process or touches the network (standard 9.9).
- No secret, token, QR payload or phone number of a real person ever
  enters a buffer, log, message or test fixture.
- Gate before any push: `make compile` (error-on-warn) and
  `make test` (ERT, all green).  Tests live in `test.el`; add tests
  BEFORE the fix/feature they cover.
- Keep code simple and short; comment the WHY, not the what.  Record
  anything the Owner should personally review in AI-REVIEW.org.
