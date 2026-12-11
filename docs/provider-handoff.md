# Continuing a conversation with another agent

Picking a model of another agent while a conversation is open continues that conversation with it. A model of the
session's own agent changes in place, as before; nothing here applies to it.

## What is sent

CodeConnect builds a brief from the conversation's own messages in its log: who said each (User or Assistant) and the
text, nothing else. Thinking, tool calls, tool results and a local command's output are not carried. A message that
looks like a credential (a private key, a known service's token, a password or key given a value, a bearer or basic
credential) is replaced by a line saying it was withheld. No agent is asked and no model is called.

The brief is at most 8 KiB. The newest messages are kept, each cut to 1200 bytes; when older ones do not fit, the brief
says so. It opens with a line naming the agent the conversation was with, says it is background and not a request, and
ends by asking for one word, so the new session's first turn is short. When the conversation is itself the continuation
of an earlier one, the earlier brief's messages are carried whole, and its note that older ones are not shown with them,
so what was said keeps travelling for as long as it is among the newest that fit.

The person sees exactly that text before anything starts, and only that text is sent. The preview's token names it:
it belongs to the connection that asked, lasts five minutes, and is refused for another agent, model or text, and once
the conversation has moved on. Confirming twice starts one session.

## What the apps show

The picker says "Continues this conversation" under another agent's models while the conversation has a message to
carry and the computer can make the summary; otherwise it says "Starts a new session" and a pick starts one, as before.
Picking a model opens "Continue with <agent>": one sentence naming the agent, the model and the mode it starts in, and
that only the summary below is sent, then the summary itself, whole, in code type, with its size. Continue can be
pressed once the end of the summary has been on screen; Cancel and Esc send nothing. While the new session answers the
card says so; when it has, the new session opens. A refusal is shown in the computer's words, and an answer that did
not come in time says that nothing is sent again and offers the new session. Each session then carries one quiet line,
"Continued in <agent>" in the old one and "Continued from <agent>" in the new, which opens the other.

## When it is offered

The conversation must be between turns with no card waiting (a running turn answers "Available when this reply is
finished"). The other agent must be signed in, installed, and offer the model by its own name (never its default). The
folder must already have a trust answer, as the old session's does. The brief is the conversation's own text, so the
computer answers only a paired device on a private connection (`provider_handoff`).

## What happens

The new session starts in the same folder with the brief as its first message, in the asking mode the preview names:
Claude Code `default`, and the mode an ACP agent is put in when none is chosen (Antigravity `default`, Hermes `ask`,
Oh My Pi `always-ask`, Qwen Code `default`). Codex starts as its own default does, which asks outside its sandbox only.
Copilot, Grok and OpenCode have no asking mode to name and start in their own default.

The new session has taken the brief when its first turn ends with no error: an agent's first row says nothing about
that (Hermes files its billing error as an assistant message before the error). Then each session's history gets one
`provider_handoff` notice naming the other, and the old session is stopped like any session; a message wakes it again.
A new session that fails, or whose first turn ends in error, leaves the old session as it was and nothing is sent again.
One that has not answered within 80 s is reported as uncertain, never resent.

## Not built

Editing the brief, adding earlier excerpts to it, queueing a pick made during a running turn, and an old session made
read-only after the switch.
