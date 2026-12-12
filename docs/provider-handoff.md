# Continuing a conversation with another agent

Picking a model of another agent while a conversation is open continues that conversation with it. A model of the
session's own agent changes in place, as before; nothing here applies to it.

## What is sent

CodeConnect builds a brief from the messages logged since the last conversation clear, or from the beginning if
there has been no clear. It includes who said each (User or Assistant) and the
text, nothing else. Thinking, tool calls, tool results and a local command's output are not carried. A message that
looks like a credential (a private key, a known service's token, a password or key given a value, a bearer or basic
credential) is replaced by a line saying it was withheld. No agent is asked and no model is called.

The brief is at most 8 KiB. The newest messages are kept, each cut to 1200 bytes; when older ones do not fit, the brief
says so. It opens with a line naming the agent the conversation was with, says it is background and not a request, and
ends by asking for one word, so the new session's first turn is short. When the conversation is itself the continuation
of an earlier one, the earlier brief's messages are carried whole, and its note that older ones are not shown with them,
so what was said keeps travelling for as long as it is among the newest that fit.

The person sees exactly that text before anything starts, and only that text is sent. The preview's token names it:
it belongs to the connection that asked, lasts five minutes, and is refused for another agent, model or text. A summary
made between turns is also refused once anything has been filed to the conversation since (a message was sent, so a
reply started). A summary made while a reply runs is not made out of date by what the conversation files after it: the
reply's own messages, the interruption line Claude Code files when the person presses Stop, a command's output, a mail
nudge, or a message the person sends. Confirming twice starts one session.

## What the apps show

The picker says "Continues this conversation" under another agent's models while the conversation has a message to
carry and the computer can make the summary; otherwise it says "Starts a new session" and a pick starts one, as before.
Where the conversation continues, another agent's Default row is not offered: a hand-off names the model the new session
starts with.
Picking a model opens "Continue with <agent>": one sentence naming the agent, the model and the mode it starts in, and
that only the summary below is sent, then the summary itself, whole, in code type, with its size. Continue can be
pressed once the end of the summary has been on screen; Cancel and Esc send nothing. While the new session answers the
card says so; when it has, the new session opens. A refusal is shown in the computer's words, and an answer that did
not come in time, or a connection that is lost while the answer is awaited, says that it is not known whether the new
session took the summary and that nothing is sent again, and offers the new session if there is one. Each session then
carries one quiet line, "Continued in <agent>" in the old one and "Continued from <agent>" in the new, which opens the
other.

While the conversation's reply runs, the page opens all the same and says above the summary: "The reply that is running
is not in this summary, which is sent when that reply ends." Continue is accepted and the page waits as it does for the
new session, with Cancel enabled; the app does not time that wait out, it ends with the computer's answer or with the
connection. Cancel sends `cancel_handoff` and closes the page (the picker on the iPhone, the card on the Mac); when the
computer says it is too late the wait goes on and nothing is shown as an error. The sentence goes when the reply ends.

## When it is offered

No card may be waiting for an answer ("Answer the card that is waiting first."). A reply that is running does not
hold the switch back: see "While a reply runs". The other agent must be signed in, installed, and offer the model by
its own name (never its default). The folder must already have a trust answer, as the old session's does. The brief is
the conversation's own text, so the computer answers only a paired device on a private connection
(`provider_handoff`).

## While a reply runs

The summary is the conversation so far; the running reply is not in it. A confirmation sent while the reply runs is
held on the computer, not in the app, with no answer yet, and the handoff runs when the reply has ended, as the apps
read it: the turn's end (Claude Code's `turn_complete`, and each other agent's own turn marker), or the run's end. The
reply may finish, fail or be stopped: the handoff runs in each case, because the person confirmed that text for that
agent, the text does not depend on how the reply ended, and the old session is ended only after the new one has
answered, so nothing is lost if it does not. A shell or a scheduled prompt the reply started does not keep it running
once its turn has ended, as the apps show it done; the old session's end then ends that work with it. A card that
appears meanwhile keeps the turn from ending, and the wait goes on, and a host link that is lost while the turn is
open does not end it. There is no limit to the wait other than the computer staying up.

The old session's control gate is not held while waiting, so its Stop and its card's answer still work; it is taken,
without waiting for it, once the reply has ended, so a cancel is seen even while a message in flight holds it. A
message the person sends to the old session during the wait is not in the summary and does not stop the handoff: that
message goes to the old session, which the handoff then ends. If the computer stops during the wait nothing was
started and the answer never comes.

The person can cancel the wait (`cancel_handoff {request_id, token}`, which is answered at once and does not queue
behind the waiting confirmation). The waiting confirmation is then answered "Cancelled. This conversation is
unchanged." and so is the cancel; nothing is started. Once the new session's start has begun a cancel cannot stop it,
and says "Too late to cancel: the new session has started."; a token the connection does not hold is answered as an
out-of-date summary. A confirmed summary stays cancellable for as long as it waits, past the five minutes a summary
lasts before it is confirmed. If the app's connection closes during the wait,
the handoff still runs and its answer is lost: the new session is in the list.

## What happens

The new session starts in the same folder with the brief as its first message, in the asking mode the preview names:
Claude Code `default`, and the mode an ACP agent is put in when none is chosen (Antigravity `default`, Hermes `ask`,
Qwen Code `default`). Codex starts as its own default does, which asks outside its sandbox only. Copilot, Grok, Oh My Pi
and OpenCode have no asking mode to name and start in their own default, which asks.

The new session has taken the brief when its first turn ends with no error: an agent's first row says nothing about
that (Hermes files its billing error as an assistant message before the error). Then each session's history gets one
`provider_handoff` notice naming the other, and the old session is stopped like any session; a message wakes it again.
A new session that fails, or whose first turn ends in error, leaves the old session as it was and nothing is sent again.
One that has not answered within 80 s is reported as uncertain, never resent.

## Not built

Editing the brief, adding earlier excerpts to it, and an old session made read-only after the switch.
