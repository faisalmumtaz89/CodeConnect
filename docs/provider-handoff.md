# Continue with another provider

Use **Switch provider** in a Claude Code or Codex session to continue in the same working folder with the other agent. Choose a specific model offered by the computer, review the brief, edit or remove anything you do not want the other provider to receive, then confirm. Nothing in the brief is sent to the other provider by previewing it.

This is different from selecting another model of the same agent, changing accounts, starting a child in another worktree, or starting an unrelated session. The new agent gets its own native session. CodeConnect links the two runs in order, so you can return to the original timeline without pretending that a Claude tool invocation or approval also happened in Codex. A switch back creates another segment; it does not resume a stale native conversation and silently lose the intervening work.

## What is shared

The default brief is assembled on the computer without a model call. It is a bounded selection of visible conversation evidence, not an exhaustive summary. Review the actual text: plain conversation can itself contain confidential information. An omission notice means there is context the new agent will not have. You can search visible evidence for a missing fact and choose what to include. The brief must fit in 8 KiB of UTF-8 text, not 8,192 tokens.

Looking up earlier evidence is a local read for the paired client, not a filesystem search or a model tool. Recorded command output is left out of the default brief. Lookup can show an excerpt marked as untrusted; the destination receives it only if you add it and confirm the edited brief, or later send it in a reply. Adding it to a draft does not send it. Rewound or cleared material is unavailable. CodeConnect does not copy raw transcripts, hidden reasoning, attachments, credentials or permission grants into the new run. The new agent still opens the same folder, so review the workspace itself before switching providers.

## Availability and recovery

Both the updated app and daemon are needed. The daemon advertises the feature only to paired clients over a private connection. The destination must be installed, authenticated and offer the chosen model; a floating “Default” choice is not enough. The new run starts in Claude Plan or Codex Read Only, not the old agent’s permission mode. Other agents, including ACP agents, still have the ordinary Start flow; choosing another provider in that flow does not transfer conversation history.

Switch only when the source is quiet. Finish open turns, decisions and tracked work first. An outstanding send, unread agent mail, an open run terminal or unverifiable state can block the switch. Started-session families are not transferred. In a Git checkout the daemon verifies the worktree, named branch and HEAD; a detached or unborn HEAD is not eligible. This checks checkout identity, not a byte-by-byte snapshot of uncommitted files. Files are not copied, reset, committed or branched. Other programs using the same folder are not controlled by CodeConnect.

If the preview becomes stale, make a new one and review it again. If a connection drops during confirmation, reconnect and inspect the linked runs before attempting another start. **Switch pending** means a destination has been reserved but receipt of the brief has not been confirmed. Do not resend the brief. If the attempt needs to be stopped, end the pending destination, not the predecessor. CodeConnect will not release the source while a destination process may still be running. A failed attempt does not mean the provider never saw the text.

After an unsuccessful switch, once CodeConnect has verified the destination is gone, send a message to the original run to resume its native session. The original stays paused until then: it cannot receive agent mail or start other sessions, and pruning cannot delete its recovery record. Those temporary protections clear when the original run is live again. Nothing resends the handoff brief.

After a confirmed switch, the predecessor is for reading; its old send, rewind or relaunch controls must not operate the successor. Open the successor to continue. An existing draft is not authorisation to send it. Deleting or pruning an old segment is refused while a successor still depends on its history.
