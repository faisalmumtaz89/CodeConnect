# Changelog

User-facing changes, newest first. Mac releases are cut per
[`RELEASING.md`](RELEASING.md); the iPhone app ships on its own App Store track.

## CodeConnect 0.19.91, with the iPhone app 1.1.65

- A Claude Code or Codex too old for CodeConnect no longer keeps a session from starting, however it was installed: CodeConnect downloads its own copy of the approved version and uses that. Your own copy is not changed, and one whose updates you turned off is still respected.
- Where that copy cannot be used, such as Claude Code on NixOS, CodeConnect says which version it needs and to update it. The iPhone now shows this too, also while another agent can start.

## CodeConnect 0.19.90

- CodeConnect installs and runs on NixOS. The installer has Nix fetch the one tool NixOS comes without, for that run alone, and everything stays in your home folder when the system is rebuilt.
- On Linux with systemd, a first install steps aside for a program already listening on port 8787: CodeConnect takes the next free port and says which.
- On the Mac, lines such as “[1]: https://…” at the start of a part of a reply are no longer left out.

## CodeConnect 0.19.89, with the iPhone app 1.1.64

- On the Mac, an agent's reply is easier to read: more room around paragraphs, lists and headings, a little more between lines and letters, and a smaller rounded box behind code.
- On the Mac, a long command that is running fades out at the end of its line instead of running past the conversation.
- On the Mac, the line under a session's title that says it has Full Access starts at the title's edge.
- On the Mac, a list's numbers from 10 up stand clear of their words at every text size.
- On the Mac and the iPhone, Remove asks about a session by its title, on a computer as in a sandbox.
- On the iPhone, the space around headings, lists, tables and code in an agent's reply is even, and a long command that is running keeps its start and its time on the screen.
- On the iPhone, lines such as “[1]: https://…” at the start of a part of a reply are no longer left out.

## CodeConnect 0.19.88

- On the Mac, New Session has nine backgrounds. Silk, Strands, Glass, Contours and Ridges are new; Glow, Lines, Dots and Digits are calmer and move more smoothly. Silk is the first one shown, and a background you already chose stays.
- Settings › Appearance › Start screen also sets how fast the background moves and its color.
- The backgrounds are drawn by the graphics chip, so they take less processor time.

## CodeConnect 0.19.87, with the iPhone app 1.1.63

- Codex and Claude Code in a sandbox use the account you added in CodeConnect, so a sandbox no longer asks for its own sign-in. Claude asks you to approve sandboxes once a year for each account: when you first start one there, or with Allow in Sandboxes in the account's menu.
- On the Mac, New Session shows the computer, folder and worktree above the input box, and the model and permissions on its left.
- Starting or moving a session into an E2B sandbox no longer fails now and then with “502 Bad Gateway”.
- Writing a session's title can no longer carry out what your first message asks for. An OpenCode, OMP or Qwen Code session gets an AI-written title when you also have a Claude or Codex account in CodeConnect, and otherwise keeps the first line of your first message.
- A sandbox that paused because it was quiet no longer says, when it is woken later, that it paused at E2B's 1-hour limit.

## CodeConnect 0.19.83, with the iPhone app 1.1.62

- A session in a sandbox can keep its agent on one of your computers. Claude Code or Codex then uses the sign-in, MCP servers and hooks it has there, and its commands and file changes happen in the sandbox. CodeConnect asks at each start; set a default in Settings › Integrations › Where agents run.
- On the iPhone, New Session in a project opens with that project already chosen, instead of asking for the computer first.
- When a Claude Code session moves home from a sandbox, project memory files that another session updated meanwhile are no longer replaced by older copies.
- On the Mac, a session that moves to another group in the list no longer keeps its old name and state there.

## CodeConnect 0.19.80

- CodeConnect keeps its own copy of the Claude Code and Codex versions it has tested, and starts sessions on it when your own install is older, so new models arrive without you updating anything. Your own installs are never changed, and it leaves them alone if you turned their updates off or pointed CodeConnect at a particular one.
- A session that is already running lists the newer version's models. Pick one and it starts again on the same conversation with your next message. While something it started is still going, a model only the newer version has is refused and the app says why.
- A Codex session that used a subagent can be stopped for being idle, and take a new model, once the subagent is done.
- A sleeping Codex session still offers Edit Message after an update or a restart of your Mac; one already asleep when this update arrives offers it once you send it a message.
- A change to your Mac's clock no longer makes CodeConnect take it for a restart, which left running sessions that Stop and Remove could not end.
- Two sessions of one project can come home from their sandboxes at the same moment; one of the two moves could fail.
- The model lists are asked for again every six hours.

## CodeConnect 0.19.79, with the iPhone app 1.1.61

- A quiet session resumes on the account it was on, as long as that account is still signed in. Use for New Sessions no longer moves it; clicking another account still does, with your next message.
- Archive no longer deletes a worktree another session goes on in, also when that session has gone quiet. It says so and leaves everything as it is; Remove the other session first to archive this one.
- A Codex session that has gone quiet wakes for each message another session sends it, not only the first, and a note about your commits stays with your own next message.
- Edit Message stays on a Codex session that has gone quiet: sending the edit starts the session again, then goes back to that message. After the computer's CodeConnect service restarts, it returns once the session has run again.
- A session that went quiet and then moved to a sandbox reads as carrying on there, instead of as ended.
- A session whose starting session was removed or archived can move to a sandbox.
- Removing an account that sessions still use now says how to move them off it.
- While a session starts in a sandbox, its own page shows the steps and the sign-in, on the Mac and the iPhone, instead of only that it is working.

## CodeConnect 0.19.78, with the iPhone app 1.1.61

- Sessions no longer need ending. A session that has been quiet for 30 minutes gives its computer's memory back by itself and looks like any other: send it a message, or have another session send it one, and the same conversation carries on. `codeconnect sessions prune` keeps every session a message carries on, and `--all` removes those too. End Session, the Ended state and "Archive Ended Sessions" are gone from the Mac and the iPhone.
- Remove works on any session. On a computer it stops the agent first. For a session in a sandbox it deletes the sandbox too, after saying that work that hasn't come home is lost, and Move brings that work home first; if the sandbox can't be deleted, the session stays and says why.
- A paused sandbox session now has a Resume button on the Mac and the iPhone, with what resuming costs beside it, so you can look at its changes, or on the Mac open its terminal, without sending a message. Its Changes keep the last diff they read, with its age, while the sandbox is paused.

## CodeConnect 0.19.77

- In a sandbox session that paused, Retry on a file that didn't arrive now wakes the sandbox and sends the file again, and Send says what the file needs instead of doing nothing. Raising the E2B monthly cap now lets a session paused at the cap carry on, without restarting the app.

## CodeConnect 0.19.76

- In dark mode with the Default theme, the Mac app's session list is easier to read: session names stand out bright above their grey second lines, and the "N more", "Show fewer" and sub-session controls and their arrows are larger and brighter, where the arrows were nearly invisible. Settings' section list and the computer chooser follow the same brighter names.

## CodeConnect 0.19.75, with the iPhone app 1.1.61

- In dark mode with the Default theme, the Mac app's text is brighter and easier to read, from session titles and conversations to the grey second lines, help text and placeholders. The lines that show what an agent read, ran or changed are brighter in every dark theme.

## CodeConnect 0.19.74, with the iPhone app 1.1.60

- On the Mac and the iPhone, a sandbox session that read "Moving" forever, because the device starting it went away or the provider later removed the sandbox, now offers End. A start that never reached its sandbox then leaves the list, since nothing ran there; one that did ends after its card warns that work only in the sandbox is lost, and can then be removed.

## CodeConnect 0.19.73, with the iPhone app 1.1.59

- A reply or comment to Codex wakes a paused sandbox and goes through once it reconnects. If the sandbox lost an attached file when it paused, your reply stays in the box until you retry the upload or remove the file.

## CodeConnect 0.19.72, with the iPhone app 1.1.58

- On the Mac and the iPhone, a session back home from a sandbox goes on in the mode you last chose for it at home, or Ask before edits (Codex: Default) when there is none, never in the sandbox's Full Access, also after a rewind and in the sessions it starts; right after a move its mode reads the mode it runs in, Full Access in the sandbox and home's mode at home.
- On the Mac and the iPhone, a session starting in a sandbox is listed in its sandbox and titled by your first message, instead of as "<computer>, Ended", and its row asks for you while the agent's sign-in waits on you; every device shows that sign-in step, with its code field and Cancel, and the route in the session's header ("<computer> → E2B"), and Cancel on any device stops the start everywhere.
- On the Mac and the iPhone, when the app opens again a paused sandbox session keeps its title, its status, its conversation, "Reply to wake Claude on E2B" and End and Move, and says when it paused ("Paused after 5 quiet minutes · 5:02 PM") on every device, instead of "Nothing recorded yet" with no reply box and no way to end it; on the Mac it reads "E2B · Paused", not Offline.
- On the Mac and the iPhone, a session moving to a sandbox or home, or ended in its sandbox, keeps its row and its open pane; after the move it reads as carrying on, with End and Move in its menu and no Remove, and names its model ("Sonnet 5.5"), instead of reading Ended, with the model's raw id and "Model", until its next message.
- On the Mac and the iPhone, while a session moves every device's header shows its route ("E2B → <computer>") and its reply box says "Moving to <computer>. You can reply once it’s there.", where only the device moving it did.
- On the Mac and the iPhone, the Move card of a session in a sandbox says the mode it goes on in at home, such as "Claude carries on there in Ask before edits", instead of "its mode from home".
- With a sandbox chosen, Default in the Mac's Start model menu and in the iPhone's Agent and model sheet reads as the agent's own choice ("Claude Code’s own choice") instead of naming home's model, and the iPhone's sheet offers no Permission row.
- On the Mac and the iPhone, a session started in a sandbox shows your first message as you wrote it; the line CodeConnect adds for the agent ("No GitHub access here; …") no longer shows in your bubble.
- On the Mac and the iPhone, a session started in a sandbox, Claude Code's or Codex's, gets the AI-written title a session at home gets, and keeps it when it comes home.
- On the Mac and the iPhone, work that comes home from a sandbox to a copy that changed meanwhile lands in a new worktree in the repository's .claude/worktrees folder, instead of a randomly named folder beside it; the session keeps the repository's name and its branch, and the timeline says "The work came back on <branch> in a new worktree".
- On the Mac, with a sandbox chosen, Start shows no paperclip and takes no pasted or dropped file, and files already attached say "A session in a sandbox can’t take files yet." under them, instead of Start going dim with the reason only in its tooltip.
- On the Mac and the iPhone, a paused sandbox's menu says what it ran ("Ran 38m · 1.3 vCPU-hours") instead of "Running 0m · 0 vCPU-hours so far", and a card waiting on it says "E2B · Paused" instead of "Not paired with a computer."
- On the Mac, after an update installs, Settings › General says when the check that found it was made, not a check days older, and while an update it found downloads, or after its download failed, it reads "Checked 2m ago and found <version>" instead of "Up to date".
- On the Mac and the iPhone, VoiceOver reads a running command's time as it is now, not as it was when the line was first drawn; on the Mac the folded "Moved to E2B" line stands in the conversation's column.
- On the iPhone, End Session in a session's long-press menu asks first on every tap; a tap could be lost while the menu refreshed itself each second.

## CodeConnect 0.19.71, with the iPhone app 1.1.57

- On the Mac and the iPhone, Settings › Integrations gains a Sandboxes group: Add Key for E2B, Daytona or Vercel Sandbox with your own key, which the provider checks before it is kept, and a monthly cap in vCPU-hours (500 to start, empty for none; a provider added on the iPhone starts at 500, and the cap is changed on a Mac). A provider's row shows this month's use against its cap, the first one added is the Default that Move uses, and its menu holds Change Cap, Usage and Billing, Replace Key and Remove, which reads "2 sessions are on E2B" and waits while the provider still holds sandboxes for sessions. Keys, caps and the Default are kept in iCloud Keychain, so the Mac and the iPhone share them.
- On the Mac and the iPhone, Start lists the providers you added under Sandboxes beside your computers, the Default first, dimmed "Needs a git branch with a commit" or "Not with <agent> yet" (only Claude Code and Codex run in a sandbox), or, for a computer that has not been updated, in words that say so. The folder's computer stays the session's home. A start asks you once to approve the agent's sign-in in the sandbox (Claude Code's link, then the code its page shows, pasted back; Codex's page and the code to enter there), says "Signed in as <email>", and sends the folder from its computer, uncommitted changes included and files git ignores, like .env, left behind. The session then goes on with the device you started it on closed.
- On the Mac and the iPhone, a session in a sandbox names its provider with a cloud on its row and in its header, and on the Mac in its terminal bar; its menu says where it runs and for how long ("Running 38m · 1.3 vCPU-hours so far"); its reply box shows its context only and Full Access in red; and Remove for its home computer in Settings is dimmed "2 sessions are in sandboxes" while any of its sessions is in one.
- On the Mac and the iPhone, a running session's menu offers Move to the Default sandbox, and a session in a sandbox's offers Move to its computer. Each asks on a card what it does, then shows its steps in the session, with the agent's sign-in in the session's own timeline. Moving home brings back the code and the conversation, signs the agent out and deletes the sandbox, and names a stash left in the sandbox on its card, or says there may be some when the sandbox is paused, which asking would wake.
- On the Mac and the iPhone, a session in a sandbox that has been quiet for 5 minutes is paused by a device that has it open; its row, header and, on the Mac, terminal bar say Paused or Waking, and a reply wakes it.
- On the Mac and the iPhone, at the provider's monthly cap its sessions pause: the timeline says "Paused at your E2B cap", a band offers Raise Cap (on the Mac it opens the provider's Change Cap; on the iPhone it is dimmed "Raise the cap on a Mac") and Move to the session's computer, and a start or move is refused with "The monthly cap has been reached."
- On the Mac and the iPhone, a session whose agent's sign-in the sandbox refuses asks to sign in again: its band offers Sign In Again, which wakes the sandbox and shows the same sign-in step on any of your devices, and Move to its computer stays offered.
- On the Mac and the iPhone, End on a session in a sandbox brings its work home first, then signs the agent out and deletes the sandbox; when the work cannot come home, because the provider no longer has the sandbox or its home computer has no folder for it, the card says "Work only in the sandbox is lost".
- On the Mac, the Changes panel of a session in a sandbox has Create PR, Push, when the pull request lacks the sandbox's commits, and Merge, done by the session's home computer with its GitHub sign-in; the pull request, its checks and GitHub's state are read from home in home's words, and while home is offline they are dimmed "<computer> is offline" with the last state kept. Commit works in the sandbox.
- On the Mac and the iPhone, the sessions an agent starts in sandboxes are made, signed in and brought home by the device that answered its ask, which shows the place each runs, and a started session that has finished reads "Finished · coming home" until its report arrives.
- On the Mac and the iPhone, a session in a sandbox notifies you through CodeConnect's push relay, with nothing of the session in the notification; a Daytona account below Tier 3 cannot reach the relay, so Daytona's row says "Can’t notify you until Tier 3."

## CodeConnect 0.19.70, with the iPhone app 1.1.56

- On the Mac, a session left on its account by Use for New Sessions in Settings › Accounts stays on it when the computer's CodeConnect service restarts, instead of moving at its next message.
- On the Mac, a session already moving to the account you clicked in Settings › Accounts goes on to it when you then use another account for new sessions, and a move you clicked before updating to this version still happens at the session's next message.
- On the Mac, turning Spread usage on for an agent drops a move you clicked that a session has not made yet, so Settings › Accounts no longer says it will move.
- On the iPhone, a file change waiting for your answer, Claude's Edit or Write or Codex's file change, offers Deny and Review instead of Allow and Allow for This Session, at the foot of the screen and in the conversation; Review opens its decision card, where you answer it.
- On the Mac, a reply you have typed and not sent is still in its reply box after Restart updates the app from 0.19.45 through 0.19.68.
- On the iPhone, removing a computer also forgets the replies typed and not sent in its sessions and how far each was read.

## CodeConnect 0.19.69, with the iPhone app 1.1.55

- On the Mac, Settings › Accounts shows each agent as a group of its accounts with a column for each usage window they report ("5-hour used", "Weekly used"): the percentage used over when it resets, in red at 100%. An account is named by the label you gave it with its address and plan beneath, the one new sessions use wears an Active tag (also when it is the only one), and an account that needs signing in says "Signed out" in place of its figures.
- On the Mac, clicking an account in Settings › Accounts, the Active one too, moves the agent's sessions still on another account to it (a signed-out account asks you to sign in again instead), and dragging a row reorders the accounts. Its ⋯ menu, also opened by a right-click, holds Use for New Sessions, which makes the account the one new sessions use and leaves running sessions on the account they are on (a computer that has not been updated to this version asks to be updated instead), and Remove, which asks first. With Spread usage on, no account wears Active, a click moves nothing, Use for New Sessions turns the account on or off, and the page's line reads "Each agent spreads its sessions across its checked accounts." once every agent with more than one account has it on; the Spread usage switch also stays under the group while it is on with one account left, so it can be turned off. The switch, here and on Appearance, is drawn as the design has it, with a white knob in light.
- On the iPhone, the account step of starting a session marks the account in use with the Active tag, also when it is the only one, in place of the check mark.
- On the Mac and the iPhone, Settings gains Integrations with one GitHub row per paired computer, under the line "Create PR and Merge use gh on the session’s home computer.": who the computer's gh is signed in as, or, when it is not, Not signed in ("Run gh auth login there."), Not installed or Not known, each with Check Again, and Offline for a computer that is not connected. A computer that has not been updated to this version reads Not known.
- On the iPhone, a request that is waiting in the conversation and is not answered at the foot of the screen is a plain card: "Claude asks to use Bash" over the command, with Allow for This Session (where the computer offers it), and the rule it grants above it, over Deny and Allow, and the approval at the foot of the screen has the same row; where Deny and Allow do not answer it the card has one Review button, and for a call longer than 400 characters or 6 lines Review takes Allow's place and Allow for This Session is not offered.
- On the Mac and the iPhone, a reply you have typed and not sent is kept on the device, so it is still in the reply box after the app restarts; sending it clears it, and so does removing the session. Attached files are not kept.
- On the Mac, the lines of an opened call (diffs, command output, the lines read, the matches, Raw input) can be selected by dragging across them and copied whole, even a line the box fades out.
- On the Mac and the iPhone, an allowed edit, created file, read or subagent call keeps its count at the edge of its line ("+22 −4", "9 lines", "3 calls") instead of the word Allowed, and VoiceOver says it was allowed; a command or an integration's call still reads "Allowed" with its time.

## CodeConnect 0.19.68, with the iPhone app 1.1.55

- On the Mac and the iPhone, consecutive tool calls fold into one sentence such as "Read 9 files, searched 2 times, ran 3 commands, and edited 5 files", closed by default; the kinds come in the order read, searched, listed, ran, edited, then the rest, one search reads "searched once", ", 1 failed" in red follows when a call failed or was denied, and a single call keeps its own line.
- On the Mac and the iPhone, an opened group lists one line per call with its kind, verb, file, command or query, cost and state: a spinner while it goes, a red cross and "Failed", "Stopped" with its time, "Wanted to run … · Denied", or "No result".
- On the Mac and the iPhone, an opened group of more than five calls lists the latest five with "Show all N calls" above them, then "Show fewer"; the reader's place in the conversation stays put when a group opens.
- On the Mac and the iPhone, a group that is still going reads in the present tense and counts every call so far, with a spinner, the time so far and the latest call named (after a dot on the Mac, on a line of its own on the iPhone); Reduce Motion stops the shimmer.
- On the Mac and the iPhone, an opened call shows what it did: the diff with new line numbers where the agent reports them, a created file's first lines, a command with its output, exit code and time, the lines read, the matches, a web search's results, an integration's request and result, a subagent's answer, a Claude Code to-do list's steps ("3 of 5 done" on the line), or the error, with Raw input last.
- On the Mac and the iPhone, output and diffs stop at 40 lines, and "Show N more lines" draws the rest in place on the Mac and opens it in a full-screen sheet on the iPhone.
- On the Mac and the iPhone, an answered approval is one line on its call ("Ran … · Allowed · 0.2s", or "Wanted to run … · Denied") instead of a row of its own, for calls the agent names in its approval request.
- On the Mac, a call's whole line is the button, with a pointing hand, a fill under the pointer and a focus ring; on the iPhone every line is at least 44 points tall and takes two lines at the largest text sizes; VoiceOver reads each line once with its state on both.
- On the Mac and the iPhone, an opened call whose result the computer cut short says so, and no longer shows the cut part as the whole output.

## CodeConnect 0.19.67

- A computer the app has reached over TLS, or one paired with a `wss://` or `https://` address, is always reached over TLS again, so its credentials are never sent unencrypted.
- The hand-off summary leaves out what came before the conversation was last cleared, and says that it includes what a running reply has said so far.
- On the iPhone, the note that a message may not have arrived stays with the session when you leave it and come back, as on the Mac.
- On the Mac, a comment landing on one part of a diff no longer closes the comment box open on another part, and a start you stopped from retrying that begins anyway no longer clears what you have since put in New Session when you open its session from the list.

## CodeConnect 0.19.66

- On the Mac, the pointing hand shows on every control of the model picker, the mode menu and the hand-off card where they sit over a reply's text.
- In the Mac's model picker, Return chooses the row that is lit after a search, the picker stays inside a short window, the model already chosen stays dark and out of the arrow keys, as in the other menus, an agent with no match is dimmed once, an effort level that cannot be sent is off, the current agent says This session, and Hermes's note that it runs commands without asking is under its name.
- A Mac session in Full Access says so under its header, as on the iPhone, and its permission and More menus grow with the interface size.
- Permission menus show Build, Default and Plan for agents that name their modes in lowercase.
- Choosing the mode a Codex run is planning under takes it out of Plan, on the Mac and the iPhone, and the iPhone's composer shows Plan while Codex plans in Full Access.
- The answer that cancels a mode change says Cancel, and Keep Asking only where the session asks as it stands.
- While a hand-off waits for the other agent, the card keeps saying where the conversation goes and the summary's size; on the iPhone, Cancel is there while it prepares the summary and while it waits for a reply that is still running to end.
- On the iPhone, a search in the model picker that matches only another agent's models shows them under All, agent chips and the link to a continued conversation are easier to tap, and Ready to start shows Full Access in red.

## CodeConnect 0.19.65

- The model menu of a new session and of a running session is one picker: a search above a column of agent icons and the models of the chosen agent. It opens on all agents together, typing an agent's name lists its models, and the arrow keys move through it.
- A model's effort levels are a row of pills from the weakest to the strongest, with Default first, named with the level it starts at where the agent says so. The effort you choose when you start a session is the one the agent starts at.
- A running Claude Code or Codex session can go back to its own default effort.
- On the iPhone, starting a session asks for the agent and the model in one step, "Agent and model", with the effort at its foot and a row to add an account; a running session's model sheet is the same one.
- A running session's model and permission mode can be changed in the middle of a conversation on every agent: Claude Code, Codex, OpenCode, Oh My Pi, Grok Build, Hermes, Copilot, Antigravity and Qwen Code. When an agent takes a change only from its next reply, the app says so, and it holds no later than your next message.
- Full Access is one mode on every agent. Claude Code's mode that asks for nothing is now called Full Access too, and on OpenCode, Oh My Pi, Grok Build, Hermes, Copilot, Antigravity and Qwen Code, CodeConnect answers the agent's permission requests itself while a session is in it, so it works the same whether you start a session in it or switch into it. You confirm it first, it lasts for that session until you change the mode back, and a notice says the session will not ask. A question the agent puts to you is still a question. An agent that is in its own Plan mode is taken out of it first, so that it can write.
- A conversation can be continued with another agent on the same computer. Pick another agent's model in a conversation and CodeConnect shows the summary it would send, the latest messages with anything that looks like a password or key left out; you read it to the end, and Continue starts the other agent in the same folder with that summary as its first message. Each of the two sessions then carries a line saying where the conversation went. It works with any of the nine agents, and while a reply is still running it waits for that reply to end, until you cancel.
- A mode you choose while an agent is replying no longer holds up a model you choose at the same time, and the last mode you choose is the one that stays.
- Once Grok Build has run on a computer, Start offers Ask and Full Access for it.
- Antigravity's Full Access is asked for in the same words as every other agent's, not in the words of its Auto mode.

## CodeConnect 0.19.63

- Grok Build now also signs in with a Cursor subscription, on Grok Build 2 from 2.0.15: the account shows its plan and its usage of the month, the New Session menu lists the models it serves, and a session moved to another account goes on with the same conversation. Grok Build 1 still signs in with SuperGrok or xAI. An account signed in with the other kind is signed out, never started.
- Adding a Hermes account no longer changes your own Hermes setup in `~/.hermes`.
- Adding an Antigravity account no longer copies your own Antigravity conversation list into it.

## CodeConnect 0.19.62

- OpenCode accounts sign in with a code to a ChatGPT, GitHub Copilot or SuperGrok subscription, or to an OpenCode account, on OpenCode 1 and 2 (an OpenCode account needs OpenCode 2). Each account lists only its own subscription’s models and shows its plan and usage where the subscription reports it. Each account keeps its own OpenCode settings: yours in `~/.config/opencode` are no longer used, and nothing is written to your own OpenCode folders. On OpenCode 2, sessions move between accounts again, and one account no longer holds up the others.
- Grok is now Grok Build, with Grok Build’s mark. Its accounts show their weekly or monthly usage when xAI reports it. Grok Build 2 is not supported yet: CodeConnect says so and names the command that goes back to Grok Build 1.
- Signing in to a Qwen Code account no longer downloads a second copy of Qwen Code into it.
- Checking an Antigravity account no longer leaves an empty conversation behind.

## CodeConnect 0.19.61

- The download opens as a drag-to-install window.

## CodeConnect 0.19.60

- The New Session menu lists each provider’s own models as soon as the provider is set up: OpenCode, Oh My Pi, Grok, GitHub Copilot, Hermes and Qwen Code no longer show only Default. Projects appear at once, and the models follow within a few seconds.
- In Settings › Accounts, Oh My Pi and GitHub Copilot accounts show their plan and usage, and Grok and Hermes accounts show their plan. An account whose provider reports no usage says so.
- Qwen Code and Hermes sign-in are fixed: Qwen Code finishes as soon as it says you are signed in, Hermes accepts an account that has no email, and signing in again keeps the address already shown. A sign-in page that already carries its code no longer asks you to type one.
- The Start screen no longer shows an Add Account strip; add accounts in Settings › Accounts.

## CodeConnect 0.19.59

- In Settings › Accounts, your accounts appear at once with a shimmer bar while each row’s usage loads, and usage figures fill in as each account finishes checking. Claude Code usage figures and Claude Code sessions work again on accounts that had a stuck profile lock.

## CodeConnect 0.19.58

- In Settings › Accounts, a small gap separates account rows, and loading indicators show when accounts or usage figures are still loading. Accounts keeps the last usage reading and retries every minute while the page is open. Accounts without plan limits show “No plan limits”, and usage reset times use the same wording throughout. With Spread usage off, you can start a session with the active account even when “Use for new sessions” is off. The page stays open while your changes are saved, and each change is applied in order. If you cancel sign-in, you can reopen it immediately.

## CodeConnect 0.19.57

- In Settings › Accounts, hovering over a selected account shows one highlight, and the Add Account highlight leaves room around its label.

## CodeConnect 0.19.56, with the iPhone app 1.1.56

- New sessions use only accounts you add in CodeConnect. The built-in Default account is gone. Each account has its own private folder on the computer, and you can remove it from CodeConnect. On iPhone, you can choose, add or reconnect an account while starting a session.
- For every supported agent, start sign-in inside CodeConnect on Mac or iPhone. On the Mac, the sign-in page opens in your browser. ChatGPT sign-ins for Codex, Oh My Pi and OpenCode open automatically and no longer need a device code. On iPhone, CodeConnect shows a code when you need one.
- GitHub Copilot signs in with GitHub in your browser without asking you to paste a token. OpenCode signs in with ChatGPT Plus/Pro. For Oh My Pi, choose ChatGPT Plus/Pro or Claude Pro/Max.
- If you mistype a code or paste the wrong page address, you can correct it in the same sign-in window. Choose Cancel to stop. If sign-in fails, CodeConnect tells you why. If it expires, choose Try Again. A new account appears with its email only after CodeConnect verifies the sign-in.
- When you resume a Codex or OpenCode conversation after an upgrade or an account switch, CodeConnect brings its saved history into the account you're using.
- On iPhone, you can scroll a long confirmation to reach its buttons.

## CodeConnect 0.19.55, with the iPhone app 1.1.55

- An added Claude account could appear twice in Settings › Accounts while another address disappeared. On the first launch after this update, CodeConnect checks each sign-in and shows the address it can verify. Existing accounts stay in the list. If two rows use the same sign-in, the extra row says “Same Claude account as Default” or names the matching account. Spread counts that person once. If a row says “Reconnect required,” choose “Sign in again” on that row to reconnect the original account.
- On the Mac, long account lists scroll inside Settings. In a wide window, the selected account’s details stay in view as you scroll. In a narrow window, selecting an account brings its details into view below the list. Short lists take only the space they need.

## CodeConnect 0.19.54, with the iPhone app 1.1.54

- On the Mac, each tool call has its own row in the conversation. The grouped tool disclosure and the
  conversation’s custom keyboard focus ring are gone. The sidebar lines up with the conversation. Settings
  shows the current appearance choices and marks this Mac as “Active” in the computer list. In Start, recent folders with the same
  name show their parent paths. Changes shows old and new line numbers, plus the lines around a conflict and
  the resulting commit for a merged pull request when those details are available.
- In a live Claude session started by CodeConnect, Rewind lets you edit an eligible earlier message and
  continue the conversation from there. If file checkpointing was on and Claude saved a checkpoint for that
  message, you can also preview and restore the listed files. In a live, connected Codex session, Rewind
  changes only the conversation.
- In Settings › Accounts, usage meters appear when the agent supplies usage figures. Other accounts can show
  sign-in instructions or account order. For each agent that supports multiple accounts, turn on “Spread usage
  across my subscriptions” and choose which accounts to use for new sessions. Turn it off to use that agent’s
  active account, even if its “Use for new sessions” switch is off.
- With spreading on, new sessions use an enabled account that can run your selected model. For Claude, Codex
  and Gemini models in Antigravity, CodeConnect compares fresh usage figures and picks the account with the
  most room left in its tightest limit. A fresh reading takes priority over unknown usage. Your account order
  breaks ties and decides when there are no comparable figures. Other agents use your order. When an account reaches
  a usage limit for your model, CodeConnect skips it until the limit resets. If no account qualifies, the session
  cannot start. CodeConnect never changes your selected model.
- Sign In Again asks for the same person on a verified Claude or Codex account. If the browser signs in as
  someone else, the original account and its sessions stay in place. If CodeConnect cannot verify an older
  account’s previous sign-in, it asks you to use Add Account.
- AI session titles now name the subject of your first message and usually keep issue numbers and technical names.
- On iPhone Duo, the session header shows the title, project and computer.
  Swipe actions stay tucked away until you swipe. If a Home row shows a sub-session’s approval request, swiping
  acts on that request.
- A stopped turn now says so once, on the Mac and on iPhone, and the messages it kept from sending appear
  once, ready to send again.
- Quoted reports, briefs and message previews show formatting instead of Markdown symbols, and code in
  tables is highlighted the same way as code in replies.
- In the Mac sidebar, agent icons line up in one column, sub-sessions sit directly under their parent, and a
  project’s sessions stay together in one group.
- Changes keeps the last diff on screen when the computer goes offline.
- Settings › Accounts marks the account in use with “✓ Active”.
- On iPhone, message approvals say in plain words whether the agent wants to read or send a message, and
  show the recipient and the message. Sessions and pairing use the full width of the Duo display, and at the
  largest text sizes no button or text is hidden.

## CodeConnect 0.19.53, with the iPhone app 1.1.53

- A session starts with the first line of your first message as its title. If you're signed in to Claude or Codex,
  CodeConnect sends your first message to that service through your account for a short title, even for another
  agent's session. If neither is signed in, Qwen Code, Oh My Pi and OpenCode can title their own sessions, while
  GitHub Copilot, Grok, Antigravity and Hermes sessions keep the first line. Sub-sessions keep the title shown when
  you approved their start.
- Settings › Accounts lists the supported agents installed on your Mac. You can now add and switch accounts for
  Grok, Hermes, Oh My Pi, OpenCode and Qwen Code.
- A hex nut marks Settings at the foot of the Mac sidebar. In the Theme Editor preview, “Reply to Claude” fades
  when space is tight so Deny and Allow stay readable.
- On the iPhone, the home screen groups sessions under Needs you, Running and Done. Tap a session to open it,
  unfold its sub-sessions, or use Search to find a session by title. Long titles fade at the edge of the row.
- The iPhone home no longer has project cards to arrange by hand. You now remove ended sessions one at a time,
  and the Hide button for ended sessions is gone.
- The home-screen Deck Review bar is gone. Review approvals in the session's row. When the whole command or path
  is visible, swipe to allow or deny it. For a longer request, open its card to read it before deciding.
  Failed sessions have no swipe actions.
- If a session can be archived, its iPhone menu offers Archive in place of End Session.
- When you archive a parent session, the confirmation includes eligible sub-sessions whose latest commit was
  squash-merged. It shows which sub-sessions still have unmerged work.
- When a computer is offline, you can still open its saved conversations. The home screen shows how to reconnect.

## CodeConnect 0.19.52, with the iPhone app 1.1.52

- In the Mac app's sidebar, "All computers" is plain words in the quieter colour, with a computer's mark only once
  you have narrowed the list to one computer.
- After an update restarts the app, the session you had open keeps its place in the list instead of moving a row once
  the list settles.
- On the iPhone, text that wraps and is cut at its last line now fades out there instead of ending in an ellipsis:
  on cards, in the timeline, on the start screens and in the stopped messages strip. A path or a file name fades at its
  start, so its end stays in view. The session list on the home screen still ends some cut lines in an ellipsis until
  its new design arrives.

## CodeConnect 0.19.51, with the iPhone app 1.1.51

- On the Mac, text too long for its place fades out instead of ending in an ellipsis: in the session list, Settings,
  the start form, the changes tab and the conversation.
- A branch name, a folder path or a tool's name that is too long fades at its start instead, so its end stays in view.
- In a session's header, the project, the branch and the computer each fade on their own, so a long one no longer
  hides the others.
- VoiceOver reads a faded line as text cut to fit and frames only the room it has.
- When the Mac sees the branch change, the Changes panel clears the previous patch and waits for a fresh diff before
  offering Commit again.
- Before a worktree starts, the start form shows the branch the agent will create, after names already taken are
  skipped, and says why a start is blocked.
- When Git refuses to make a worktree, the start fails with Git's own reason.
- The Theme Editor's buttons move to a second row when the window is too narrow for one.
- `codeconnect sessions` counts stopping sessions in its totals, and `codeconnect sessions prune` keeps a session that
  is still stopping.
- A message that was stopped before it was sent keeps its card when the app trims history it has already shown.
- A start card left open when the computer's service stopped closes when the next start begins.
- On the iPhone, long lines fade out instead of ending in an ellipsis: at their end, or at their start for a path or a
  name.
- On the iPhone, the first screen scrolls to the address and code form when it opens.

## CodeConnect 0.19.50, with the iPhone app 1.1.50

- Buttons, menus and right-click menus no longer end in an ellipsis on the Mac or the iPhone, and neither do placeholders
  such as "Reply to Claude" or progress lines such as "Connecting".
- A long command in a session row or the timeline shows on one line and fades at its end. The approval card still
  shows the whole command before you can allow it. A file path fades at its start, so its file name stays in view.
- Text cut to fit (short titles, notification titles, a cut diff) ends where it is cut, and a cut "don't ask again"
  rule says how many bytes it left out.
- Adding an account can no longer replace an account you already have.
- On the iPhone, the same wording changes: no ellipsis on buttons, menus, placeholders or progress lines, and a long
  command shows on one line and fades at its end while a file path keeps its file name in view.

## CodeConnect 0.19.49, with the iPhone app 1.1.49

- The Mac app's session list is new. Sessions are kept together by project, with no project headings, the newest
  activity first. Each project shows its live sessions and up to three rows in all, then "N more in …" for the rest.
- Pinned sessions sit on top, each pinned on its own, and you can drag one onto another to reorder them.
- The Sessions menu groups the list by Project, Computer, Status or None, and sorts it by Latest activity or Created.
  The list keeps your choice, and which sub-sessions you unfolded, when you quit and open the app again.
- A session started by another sits folded under it, behind a chevron.
- Each row names its project and its computer. Text too long for its row fades out at the end instead of ending in "…".
- A session's right-click menu holds its project's actions: a new session in the project, archiving its ended
  sessions, and hiding the project.
- In Settings › Appearance, choosing another Interface size keeps the control under the pointer, wherever it is on the
  page, as long as the page can scroll that far.
- The iPhone app has no visible changes; it shares code that changed with the Mac's new list.

## CodeConnect 0.19.48, with the iPhone app 1.1.48

- Set up in the Mac app now adds its line to the end of `~/.zprofile` and leaves the rest as it was. Before, a profile
  that wasn't plain UTF-8, a profile that was a link, or a read-only one could be overwritten.
- Projects whose names still match with their computer or folder shown, such as one folder on two computers of the
  same name, are now numbered in the Mac app's list, so you can tell them apart.

## CodeConnect 0.19.47, with the iPhone app 1.1.47

- When an agent replied while you were typing on the Mac, your next key could land near the start of your text. The
  cursor now stays where it was, in the reply box, the first message and an edited message.
- A file with Windows (CRLF) line endings shows one diff row per line, and its copied hunk keeps its line endings.
- A file whose name is outside ASCII opens its diff in Changes.
- Before a repository's first commit, staged files show as changes, count in the session's line count, and can be
  committed.
- Copy Hunk keeps Git's "\ No newline at end of file" line, and the diff no longer shows it as a stray line.
- On Linux, the line `codeconnect` prints for starting the daemon by hand works when your home folder's path has
  spaces or quotes.
- When an update can't open its lock, it says which file and why, instead of saying another update is running.
- Installing from source keeps your installed CodeConnect until every new binary is built and runs.

## CodeConnect 0.19.46, with the iPhone app 1.1.46

- The Mac app is tighter: text is a step smaller, icons are smaller and the sidebar is darker, at the same window
  size.
- Settings › General shows Tailscale, the version and the background service together on one This Mac card, each
  described in one line.
- Settings › Appearance › Size and type has a new Interface size: 80%, 90%, 100%, 110% or 125%. It makes everything
  in the window smaller or larger at once, and is kept on this Mac. ⌘+ and ⌘− still change only the reading text.
- When Tailscale is connected, the Add a computer sheet says "Tailscale is connected as …" and, under it, "A computer
  signed in to your Tailscale is trusted as a whole."

## CodeConnect 0.19.45, with the iPhone app 1.1.45

- Every computer keeps itself on the newest version. The Mac app downloads a new version by itself about once a day,
  and a card at the foot of the session list offers Restart; quitting installs it too. From this version on, a computer
  whose CodeConnect is a service (launchd on a Mac, systemd on Linux) also updates itself once a day, and as soon as a
  newer CodeConnect connects to it, so a computer with the app closed, or with no app, moves too.
- While a computer moves to another version, the Mac app shows it as Updating and reconnects on its own; the iPhone
  app says Different version and keeps asking.
- On the Mac, buttons, rows and tiles light up and take the pointing hand when you can click them; a
  choice already made, or one that can't be chosen, does neither.

## CodeConnect 0.19.44, with the iPhone app 1.1.44

- You can edit a message you already sent in a Claude Code or Codex session, on the Mac or the iPhone: choose Edit
  Message from its menu, change the words and press Send. The conversation goes back to before that message and the
  agent answers the edited one; every device shows "Conversation rewound". Your files are not changed, and files
  attached to the message stay with it. You can't edit while a turn is running or a card is waiting, nor messages
  sent before this version; a Codex session can be edited only while it is running.
- Both apps show each agent's own icon: on its sessions, in the agent menu and on the start screen.
- The Mac app has a calmer, wider layout: the main area is one card inset from the window's edge, and everything in it
  is a little smaller and quieter, at the same window size.
- The Mac's session list shows each session on two lines: the agent's icon and the session's title, then its computer.
  Project names are bright and session titles grey.
- Only what needs you carries a mark in the list: an amber dot when an agent waits for you, an amber ring when it's
  your turn, a red × when a session failed and a red ring at a usage limit. A running session's title shimmers
  instead of showing a spinner.
- "Only these" is gone from the Mac's list; the marks show what needs you.
- The Mac's list has a tools row: All computers ▾ to choose a computer, Search (⌘F) and New Session (⌘N).
- The Mac's start box is smaller and takes your first message again: type it, choose the computer, folder, agent and
  model, and press Start.
- Settings on the Mac is one page style throughout. Devices is now part of Computers, as "Can reach this Mac", with
  Blocked below it; Remove is in a computer's ⋯ menu and still asks first.
- Settings › Appearance chooses Mode, Theme and the start screen separately. The start screen's background is now one
  choice for every theme: Off, Digits (as before), Dots, Lines or Glow, Moving or Still, and Subtle, Medium or Strong,
  drawn in the theme's own greys. Themes no longer carry their own backgrounds, so Contour, Aurora, Starfield and Rain
  are gone; a custom theme that had its background off or still keeps that.

## CodeConnect 0.19.43, with the iPhone app 1.1.43

- You can start OpenCode, OMP, Grok, Qwen Code, Copilot and Hermes from either app, as you start Antigravity:
  approvals, Stop and saying something work the same way. Each needs its own CLI installed and signed in on that
  computer.
- OpenCode asks before every shell command and file edit in CodeConnect, even if your OpenCode settings let it run
  them; your other OpenCode settings still apply.
- OMP needs version 19.4.1 or later and asks before every command and every file write; an older OMP is not started,
  and the app says why.
- Grok needs version 1.0.42 or later and asks before every shell command and file edit.
- Qwen Code and Copilot ask before editing a file or running a command that writes; commands that only read, such as
  listing a folder, run without asking. Qwen Code starts in its default mode, even if your own Qwen is set to auto.
- Hermes asks before editing a file but runs shell commands without asking, and both apps say so where you choose it.
- Antigravity starts in its Default mode. Choosing a mode that works without asking first asks you to confirm, with
  Switch Mode.
- Stop shows as soon as an agent starts working on your message, even while it is only thinking.
- Starting a session no longer asks for a first message, on the Mac or the iPhone: choose the computer, folder, agent
  and model, press Start, and write your first message in the session's reply box, which has the keyboard when it
  opens. On the Mac, a new worktree is named "session" (then "session-2", …) unless you name it.

## CodeConnect 0.19.42

- An answered permission card on the Mac folds to one line that opens to the details, and a card's heading fits on one
  line instead of repeating the whole command.
- In an agent's reply on the Mac you can drag-select across headings, lists and paragraphs and copy it; web links open
  in your browser, and file names in a session on this Mac open the file (or show it in Finder).
- A project on a network share that stops answering no longer holds up the list of projects: it shows as missing after
  about two seconds.
- Starting several sessions at once is faster: about 15% for 10 sessions and 22% for 20, measured on a 2-core Linux
  machine.
- After a Stop, an over-long draft's note says why Send is off.
- A Codex session is woken for its CodeConnect mail again after CodeConnect's background service restarts during one of
  its turns.
- Paired devices no longer reconnect over and over once the computer's certificate has expired.

## CodeConnect 0.19.41

- An Antigravity permission card shows the command or file it asks about, as a Claude Code card does, instead of
  saying it could not be verified; the iPhone's next build follows.

## CodeConnect 0.19.40

- The session list answers about 50 times sooner when nothing in it has changed, as on most refreshes and when the app
  opens: 0.2 ms instead of 12 ms for 50 sessions on a 2-core Linux machine.
- The list of projects to start a session in answers about 8 times sooner: 5 ms instead of 45 ms for 50 projects on that
  machine.

## CodeConnect 0.19.39

- On the Mac, a session's start reads on one line, naming its agent and model as the composer names them: "Session
  started · Claude Code · Opus 5.5"; the iPhone's next build follows.
- An Antigravity card left open when CodeConnect's background service restarts can be answered once it is back, and one
  whose run ended meanwhile closes, as a Claude card does.
- Claude Code and Antigravity now run through a native agent host instead of a bundled JavaScript runtime: it takes
  0.61 MB on disk instead of 190 MB, and on the Mac it is signed with no entitlements. On Linux a source install builds it
  with cargo instead of downloading Bun.
- A session started from the app starts about 18% sooner, and a change with 200 files opens its diff about 29% sooner.
- On the Mac, a run of tool calls folds into one row that says what it did in one sentence, such as "Read 3 files and
  ran 2 commands", with the mark of its kind, how many failed, and a check when all went well. While it runs it reads
  in the present ("Reading 3 files"); open it to see each call. The iPhone's next build follows.
- On the Mac, while a turn works, the foot of its conversation reads "Working… 0:45", so a long think that draws
  nothing still shows the run is busy; the iPhone's next build follows.
- On the Mac, the messages a Stop kept from the agent wait above the reply box as cards, each with its words, in the
  order you sent them: Send, Edit or Delete each one, or Send all of them as one message. The iPhone's next build
  follows.
- On the Mac, a turn you stopped ends in one "Stopped" row, for every agent, and the session's row in the list shows a
  stop mark that reads Stopped; the iPhone's next build follows.
- On the Mac, a message typed while a turn runs gets Send beside a quiet Stop, so it goes without stopping the turn.
- A Claude Code session that fails to start says why in Claude's own words, after CodeConnect's, such as "Claude Code
  process exited with code 1: No conversation found with session ID: …".
- An Antigravity read names its file, and a tool result too large to keep still shows its call and whether it failed,
  for every agent.

## CodeConnect 0.19.38

- On the Mac, Settings has an Appearance page. Color mode follows macOS or stays Light or Dark, and six themes (Default,
  Monochrome, Paper, Nordic, Midnight and Moss) each come in a light and a dark version; under System, light and dark
  can use different themes. Increase Contrast strengthens borders, secondary text and selection outlines, and turns on by
  itself when it is on in macOS Accessibility. Dark Default is the look CodeConnect has today.
- Your own themes start from any theme and are made in an editor with a live preview of the workspace and the Start
  Screen. It says when a color pair is hard to read and fixes it on request. Saved themes can be renamed, copied or
  deleted.
- Each theme has its own Start Screen background (Numeric, Dots, Contour, Aurora, Starfield or Rain), which a custom
  theme can change, slow, soften, recolor or turn off.
- Appearance also sets the size of conversation text, the code font (Menlo, SF Mono or another monospaced font on the
  Mac), and the sizes of code and of the terminal. Code size reaches code blocks, inline code, diffs and the commands an
  approval shows.
- A session is named by its repository everywhere it's named, including in notifications and in messages between
  sessions.
- A started session shows the branch it was started on until its tree is read, and reports only after its main session
  is told it started, including when its turn ends before its start is kept. A brief names its main session in the
  header's short form.
- Every Codex card is answered as a Claude card is: Deny, Allow for this session where offered, or Allow, with Stop last.
  A started session's row in its main's start block says what it is doing: waiting on its own card, or the call it is
  running; a command shows as running only while it runs.
- A start ask's menus open above their chip where they fit there whole, and a scrolling menu is as tall as its content.
  A search that only loads CodeConnect's own tools draws no row.

## CodeConnect 0.19.37

- On the Mac, a message from one session to another follows each session's own permission mode, as any other tool
  does: sending asks you when the sender's mode asks, and reading asks you when the receiver's mode asks. Claude asks in
  Ask before edits, Accept edits and Plan; Codex in Default, Read Only and a Plan entered from them; Antigravity in Default,
  Accept edits and Auto (in Plan it runs no tool until you approve its plan). Bypass permissions and Full Access never ask.
- A message card is headed "‹Agent› asks to send a message" or "… to read a message" and shows the message: who it is
  to or from, where that session is, and the whole text. A read card with nothing waiting says "No new messages", and
  one whose messages can't be shown can only be denied or stopped. Deny or Stop on a send card keeps the message unsent;
  on a read card the messages it showed aren't delivered.
- Codex's cards for an MCP tool are answered Deny, Allow for this session or Allow, as Claude's are, and show the
  arguments the call would use. Words typed on a Codex or Antigravity Deny go to the session as its next message, and
  stay in the reply box when the Deny's answer is lost.
- In the conversation, a received message is an outlined box: who it is from and when, where that session is, then the
  text, folded at 40 lines with Show all. A sent message is a row with its latest state: Sent, Delivered, Not yet sent,
  Not sent or Not delivered. A session the app doesn't list reads "From a session". The tool rows and wakes that carried
  a message are no longer drawn.
- A started session's report is filed by CodeConnect, not sent by the session, so no card asks to send it. The session
  that started it reads it as its own mode says, and the report is drawn in the box of the message it came in.
- A message to a computer that is offline is kept for a day and offered again when that computer answers, instead of
  refused.
- Known limits: sessions already running when you update keep reading messages without a card until they restart;
  Antigravity's tool rows keep agy's own title; a long sent message isn't folded.

## CodeConnect 0.19.36

- On the Mac, a Claude Code or Codex session can ask to start sessions for parts of its work. The ask is read whole
  in the conversation, in place of the call that made it, and Start works at once. You approve each ask: its sessions
  start together, each with its title, model, mode and brief shown as they will be sent, and any of them
  can be changed first, the model and mode from the same menus as a new session's. Keep in This Session declines;
  words typed in the ask go to the session with Send Instead, and nothing starts.
- Start first commits any uncommitted changes in the session, with its Changes panel's own Commit, then starts each
  session in a worktree of its own on the same computer, branched from the session's work, on a branch named from
  its title (the session's branch, then the title in lowercase letters, digits, underscores and dashes). Files git
  ignores that the project's .worktreeinclude names are copied into each one, as Claude Code does for its worktrees.
- A started session reports to the session that started it: its last message, how the turn ended, and its commits.
  It reports each turn until one finishes, and after that each turn that read a message from that session, whose
  answer is the report. When it ends, it reports only a last message the session that started it doesn't have yet.
  A busy session gets the report when its own turn ends. In its conversation the report is one row, "From “…” ·
  finished · 4:31 PM" and its words, in place of the rows of the session reading its messages.
- In the list, started sessions sit under the session that started them, and the session's conversation shows them
  working. Both keep up as each one works and ends.
- Every session's header names its project as the list does, then its branch and computer. A started session's
  header also says which session started it, and a click there opens that session. Its conversation
  opens with who started it and when, and its first message, the brief, is marked as from that session.
- A started session's Changes panel compares its work with the branch of the session that started it. In place of
  Create PR it says that session merges the branch, and it never mentions pushing. Once that session has merged the
  branch, Archive Session is offered.
- Ending a started session says the session that started it gets a report only when there is one to send.
  Ending or archiving a session ends or archives the sessions it started with it. Archive takes only those whose
  work is already merged, and the card names the rest.
- A failed check has Send to ‹agent›, and a conflicting file has Ask ‹agent› to Resolve. Each sends the agent the
  failure, or both sides of the conflict, as a message of its own; for a file changed on one side and deleted on the
  other, the message names the file.
- Fixed: ⌘↩ and ⌘D answered a waiting card even while a confirmation such as End Session's was open over the
  window, an Allow card's included. They now wait until the confirmation is answered.
- Fixed: the line after a commit names the commit's message as well as its files and short id; the iPhone's next
  build follows.

## CodeConnect 0.19.35

- On the Mac, sessions are grouped by project, a project being its repository. Each project sits under a header that
  folds and stays in view, with its ended sessions shown 25 at a time. The list's head says how many need you, and
  Only these shows just those.
- Each project's header has a menu: New Session Here, Pin to Top, Collapse Other Projects and Hide Project.
- ⌘F searches the list by title; ⌘↑ and ⌘↓ move between projects, and ← and → fold and open one.
- A project's ended sessions are archived together: only those whose work is already on the base go, and the card
  names the rest.
- A branch's conflicts are listed under its files, the Archive card's button says Archive, and the merge menu opens over
  the file list.

## CodeConnect 0.19.34

- The apps say "session" wherever they said "run": in buttons and menus (New Session, End Session…, Archive Session),
  the ended and empty lines, notices and refusals.
- Once a branch's work is committed, the Changes panel lists it against the branch's base, and says "No changes from
  main" (or its base's name) when the branch has none.

## CodeConnect 0.19.33

- On the Mac, the Changes panel shows an open pull request's checks: they lead its state line, and a Checks tab lists
  each with its time, a failed one with its first failure line and its log.
- An open pull request is merged from the Changes panel, by squash, merge commit or rebase as its menu chose and the
  repository allows, and its merge state (ready, behind, blocked, queued) leads the state line.
- A finished run in a worktree of its own is archived from the Changes panel: the card says the worktree, the local
  branch and the agent's session go, with the files git ignores there.
- A run's conflicts with its base lead the state line, hold the merge, and show each file's conflicting lines, this
  branch's above the base's.
- A comment on a hunk is sent with the hunk itself, so the agent reads it against the lines it's about.
- A Claude worktree inside the run's folder is no longer counted among its changes, or committed with them.

## CodeConnect 0.19.32

- A turn that fails ends on a "Turn failed" row in its agent's own words, with its API error's reply, and the run
  reads Failed until you send it something again.
- A run you end says so at its end, and one in a worktree of its own says its worktree and branch are kept.
- On the Mac, a card or Compact's question takes the reply box's place and is answered there, and a hunk's comment is
  written in the reply box's own box.
- The reply bar's usage draws one ring, for the window the run stopped at or else the account's shortest, and its
  card says Weekly and names the account by its email and plan.
- In the Changes panel, Create PR stands at the end of the state line, and a run's menu copies its branch name.
- Settings shows each folder from ~ under its computer's home, and marks each device as a Mac or an iPhone and whether
  it's connected.
- Many small fixes to the Mac window from the screen check: the window's buttons, spacing above the reply box, the run
  list's menus, the ended run's foot and Settings' titles.

## CodeConnect 0.19.31

- On the Mac, the window has a new layout: the list of runs at the side, with a filter for each computer, a header over
  the open run, and Settings (Devices, Folders, Accounts and Computers) inside the main window instead of its own.
- A run is named by its title, the first line of the first message you sent it, in the list, its header and End Run's
  question.
- The Changes panel shows the branch the run is on and how its changes stand, and does the next step for you: Commit,
  with the run's title as the message to begin with, then Create PR, which pushes the branch and opens a pull request
  titled by the run. Once a pull request is open, its number and state lead the panel, with a link to it on GitHub.
- The run's shell sits at the foot of the Changes panel: a real terminal in the run's folder.
- Files can be dropped anywhere on a conversation or on the Start pane, and each shows a mark for its type.
- The Start bar's menus pick the computer, folder and branch. A new worktree is named after the task, another
  computer's folders can be browsed, and a folder you haven't trusted yet asks first.
- A run at its usage limit shows a red ring in the list and when the limit resets. Over the reply box it shows which
  limit it hit, its windows and its account, and the box says to send after the reset.
- A run whose computer can't be reached is dimmed, and its reply line and Changes panel name the computer. The panel
  keeps what it last read and says how old it is. A starting run is listed under Working, and one that failed to start
  under Needs you.
- Every question that asks before acting, on the Mac and the iPhone, is one card: a line for each thing it does, and
  its keys on its answers. ⌘↩ answers an open run's card while the run list has the keyboard.
- Antigravity can have several accounts, each in its own folder, and a run moves with its conversation when you choose
  another. An added account's weekly Gemini limit is shown too.
- A commit or push that a git hook refused says why in the hook's own words.
- After choosing another account, a moving run keeps its model and mode menus throughout. Before, they could vanish for
  a moment.
- A run in a folder under /Users/Shared shows its whole path.

## CodeConnect 0.19.30

- On the Mac, every menu looks and works the same way: the chosen item has a check at its start, only the row under the
  pointer is lit, and a mode that acts without asking (Bypass permissions, Full Access) is shown in red.
- Settings › Accounts and the reply bar show Antigravity's weekly Gemini limit on its own, as they show Claude Code's
  and Codex's limits, and an account's line under its name shows just its plan.

## CodeConnect 0.19.29

- On the Mac, the reply and Start bars stay on one row: when space runs short their words are cut with "…", the
  computer's name first and the model's last, instead of wrapping onto a second line.
- The Start pane stands on a slowly drifting field of figures, which lights up around the pointer and ripples where you
  click.
- A session whose Claude ended while a command it started was still running takes your next message again, instead of
  saying it is still ending; that command keeps running.
- A session's count of changed lines includes the files it added that git doesn't track yet.
- Settings › Accounts and the reply bar show Antigravity's plan limits, by model group.

## CodeConnect 0.19.28

- On the Mac, choosing another account in Settings › Accounts stops nothing: new sessions use it at once, and an open
  session moves to it when you next send it a message, going on with the same conversation. A session with something
  still running (a turn, a command, a subagent or a background job) sends that message on its current account and
  moves at a later one.
- A session that moves looks as it did: its conversation shows no "Switched to" line and no restart, and its menus and
  settings stay as they are. A command it started outside the agent's own tracking (a `cmd &`) stops when it moves.
- Sessions already open when you update keep their account until they end; new ones use the chosen account.

## CodeConnect 0.19.27

- On the Mac, Set Up shows an agent that isn't installed in grey, not amber, while another agent can start: one
  agent is enough.

## CodeConnect 0.19.26

- On the Mac, Antigravity is an agent you can start beside Claude Code and Codex, on a Mac where Google's Antigravity
  CLI (`agy`) is installed.
- On the Mac, choose an Antigravity session's model, thinking level and mode when you start it and in the reply bar,
  from Antigravity's own lists.
- On the Mac, Settings › Accounts shows whether Antigravity is signed in and on which plan, with Sign In… (in your
  browser) and Sign Out….
- On the Mac, Set Up asks for your attention only when none of Claude Code, Codex and Antigravity can start: one agent
  is enough.
- On the Mac, an Antigravity session shows its context in the reply bar, and "/" offers its model, effort, Compact
  and diff.
- On the Mac, an Antigravity session sends and reads messages to and from your other sessions, and reads the files you
  send with a message without asking, as the other agents do.

## CodeConnect 0.19.25

- On the Mac and Linux, CodeConnect's background service starts much faster with a long history: with a million
  events stored, in about 0.9 s instead of 3.0 s on a Mac and 0.55 s instead of 2.0 s on Linux. At rest it runs
  5 threads instead of 29 on a Mac and 9 on Linux.
- On the Mac, a phone notification held back while you are at the Mac no longer wakes it ten times a second.

## CodeConnect 0.19.24

- On the Mac and Linux, switching accounts no longer loses a session's waiting messages from your other sessions,
  a message it had taken but not yet started on, or its effort setting; and choosing an account and then the first one
  again no longer leaves a session without its agent.
- On the Mac, a new session could wait until another one ended before it started; it now starts at once.
- On the Mac and Linux, CodeConnect's background service is faster and lighter. Measured on a Mac: the session list
  answers in about 7 ms instead of 500 ms with a million events stored, it starts in about 50 ms instead of 150 ms, and
  it uses about 5.5 MB of memory at rest instead of 13 MB.
- On the Mac, the opening animation's slices leave on their own background; the app appears only once they have gone.
- On the Mac, a fleet row shows its tool's name again when the name is short: a run waiting on Edit no longer reads as
  its file path alone.

## CodeConnect 0.19.23

- On the Mac, the update button is white and reads "Update Available", so a new version isn't missed.

## CodeConnect 0.19.22

- On the Mac, a message can carry files: the paperclip in the reply box and in the new-agent box opens a file panel,
  and you can also drop files on the box or paste a picture into it. Each file shows as a tile with ×, starts
  uploading as soon as it is added, and the message waits until every file has arrived. The iPhone app's next
  version adds the same.
- A message carries up to 10 files of up to 10 MB each. A file over a limit says why on its tile and is never sent;
  one that didn't arrive can be retried or removed. A sent message shows its files as tiles under its words.
- On the Mac and Linux, the agent gets each file as its path on the session's computer, on a line after
  "Attached:". A Claude session may read its own uploads folder and nothing more.
- Files need CodeConnect 0.19.22 on the computer; with an older one, the paperclip doesn't appear.

## CodeConnect 0.19.21

- On the Mac, an update is one quiet button at the right end of the title bar: "Update" when a new version is out,
  "Downloading…" while it downloads, then "Restart to Update", which installs it and opens the new version. The
  update window and its release notes are gone.
- On the Mac, Check for Updates…, in the app menu and in Settings, drives the same button, and says nothing when there
  is no update. A download that fails shows "Update" again.

## CodeConnect 0.19.20

- On the Mac, a Codex session no longer jumps to the top of the list when CodeConnect restarts; the iPhone's next
  build follows.
- On the Mac, VoiceOver no longer reads two icons as bare symbol names.
- On the Mac, the new-agent box asks "What do you want to work on?" where it said "First message".
- On the Mac, the new-agent box has no line under it: a folder not yet chosen is the bar's highlighted "Choose folder", and why
  Start can't be pressed is its tooltip.
- On the Mac, text is a little less bright: 85% white, macOS's own level for text on a dark window, where it was
  89%; the iPhone's next build follows.
- On the Mac, the reply box's model, mode and ⋯ panels, and a session row's menu, open lined up with the left edge
  of the button that opened them, instead of the right edge of the box or button.
- On the Mac, the usage figures in the reply box stand clear of Send, as far from it as the bar's chips stand from
  each other.
- On the Mac, the reply box sits 16 pt under the conversation's last line, where it was 12.
- On the Mac and Linux, sessions message each other through CodeConnect Messages: the tools a session is given are now
  msg_sessions, msg_send and msg_read.
- On the Mac and Linux, a session acts on a CodeConnect message from your other sessions by default, within its own
  permissions; `codeconnect msg-act off` makes a computer's sessions show them to you instead. A computer you set to
  off before stays off.
- `codeconnect msg-act on|off` replaces `codeconnect mail-trust`, which still works.

## CodeConnect 0.19.19, with the iPhone app 1.1.36

- On the iPhone, the Projects list shows your first computer's sessions as soon as it answers; before, they could wait
  behind a "new projects" button.
- On the Mac, the folder browser's buttons show their whole names: Show hidden folders now sits beside the folder's
  path.
- On the iPhone, a high-risk approval is allowed with one tap, like any other: the hold and the Face ID or passcode
  step are gone.
- On the iPhone, an approval shows its command and, at medium or high risk, its tag, without the line of reasons
  under it; on the Mac, an approval no longer shows its risk line.
- On the iPhone and the Mac, the row for a session reading its messages now says "Reading CodeConnect messages".
- On the Mac, the Add sheet opened from New Agent, before any computer is added, shows Computer chosen.
- On the Mac, the start form asks a computer again each time it is opened, so a Claude Code that was signed out or
  removed meanwhile is no longer offered.
- On the Mac and Linux, sessions on one computer message each other even when Tailscale is not connected.
- On the Mac and Linux, CodeConnect's check of your Claude plan no longer appears for a moment as a session in Claude
  Code's own list of sessions (with Claude Code 2.1.290 or later).

## CodeConnect 0.19.18, with the iPhone app 1.1.35

- On the Mac, /diff in a Claude Code session's reply box opens the session's Changes tab, as it does on the iPhone.
- On the Mac, ⌫ in the folder browser goes up a level, as ← does.
- On the Mac, the folder browser shows its folders: the list was drawn about one row high.
- On the iPhone, a session you start opens even when its computer answers before the starting screen has appeared;
  before, the phone could stay on "Starting…" while its list already showed the session.
- On the Mac and Linux, a Codex session is woken for its CodeConnect mail only between its turns, so a turn that
  already read its mail is not followed by a second wake.
- A session now finds CodeConnect's mail from a plain request, such as "tell the session on my other computer…",
  without your naming a tool. A Claude Code session in a folder you trust lists your other sessions and reads its mail
  without asking; sending a message still asks, and a folder you don't trust asks for each.
- A session whose message is waiting is told to end its turn and be woken by the reply, or, when the other computer
  only shows its mail, to tell you instead of waiting.
- With a computer's mail switch on, an agent answers a question or a request for work with the answer or what it did,
  not only an acknowledgement.
- Each computer's mail switch is off until you run `codeconnect mail-trust on` on it; nothing asks you any more.

## CodeConnect 0.19.17, with the iPhone app 1.1.34

- On the Mac and the iPhone, when you have not chosen an effort for a Claude Code session, it says Default and no
  level is marked: Claude Code decides it, from your own settings or the model's default. Choosing a level sets it.
  A Codex session still names its model's default.
- On the iPhone, a session's settings line shows its usage where the line has room: how full the conversation is and
  a ring for each of your account's limits, or only the fullest limit's ring. The Settings sheet's new Usage section
  has every figure, when each limit resets, and the account, and VoiceOver reads them on the settings line. At the
  largest text sizes the line keeps only its own words; the figure for the conversation appears once a turn has ended.
- On the iPhone, a new session's first message is written in a box lit like the reply box.
- On the Mac, a new worktree is now named in the branch menu, under New branch…: Return keeps the name, closes the
  menu and puts you in the message.
- On the Mac, choosing /diff in the slash list with only part of it typed no longer sends the typed part to the agent.

## CodeConnect 0.19.16, with the iPhone app 1.1.33

- On the Mac, words are now set in Inter and code in Menlo, the face code editors on a Mac use; a reply's bold and
  italic stay as they were written.
- On the Mac, starting a session and replying use the same message box: you write first, and one bar under it holds
  the model and its settings beside an arrow to send, which becomes Stop while a turn runs, as before. When you start a
  session, the bar holds the computer, folder, branch and model; on a narrow window it splits into two rows.
- On the Mac, every menu in the window now looks the same: one card, the same rows and headings, and the chosen item
  ticked at its end.
- On the Mac, the buttons under the start form are gone: "Choose a folder…" (or "Browse…" for another computer) is
  now the last row of the folder menu, and "Add a computer…" the last row of the computer menu.
- On the Mac, the reply box now shows how full the conversation is, such as "390k / 1M", and a small ring for each of
  your account's usage limits; hover over them for each limit's share and when it resets, and the account.
- On the Mac, in Settings › Accounts, each usage figure says beneath it how long until its window resets: "resets in
  3 days", "resets in 2h 10m" or "resets in 45 min".
- On the Mac, Codex's usage on the Accounts page now updates while a session is working; before, it stayed as of the
  last time the page asked.
- On the Mac, the bottom of the window no longer shows the ⌘N and ⇧⌘N shortcut hints (the shortcuts and the File menu
  items are unchanged), and Settings is now a solid gear.
- On the Mac, choosing ended sessions to remove now ends by itself once no removable session is left, instead of
  waiting for Done; sessions only folded away or filtered out stay chosen.
- On the Mac, a button now takes a click wherever it lights up, its corners included. In 0.19.15 a click in the very
  corner of a "…" could fall through to what lay under it, opening the session or choosing the account, although
  0.19.15's notes said a click on an account's "…" never chooses the account.
- On the iPhone, words are now set in Inter and code in Menlo, the screens' titles included.

## CodeConnect 0.19.15, with the iPhone app 1.1.32

- On the Mac, in Settings › Accounts, an account's "…" is the same button and menu as everywhere else in the app: easy
  to hit, and a click on it opens its menu and never chooses the account.
- Claude Code's usage is asked for at most once a minute per account, however many sessions are running (0.19.14
  asked after every reply).
- A Codex session that has moved to another account or has ended names its model as its menu did, not by its id.

## CodeConnect 0.19.14, with the iPhone app 1.1.31

- On the Mac, Settings › Accounts keeps several Claude Code and Codex accounts. Add account… signs one in from your
  browser with no name to give it, and each account is shown by its email, with its plan and, where its agent
  reports it, how much of its usage limits it has used. Remove takes an account off this Mac, and a removed Claude
  Code account leaves nothing behind.
- Choosing another account moves that agent's sessions to it: a session that is idle starts on the new account with
  your next message, and one in the middle of a turn finishes the turn first. The conversation says "Switched to" the
  account's email, never that the session ended, on the Mac and on the iPhone.
- A session that cannot start on the new account says so in its conversation and can be sent a message again. A
  session moved onto a plan without its model goes on with that plan's default model, and says so.
- When a session moves, a command it left running in the background stops, and its model and settings can be changed
  again after its next message. A moved Codex session names its model by its id until then.
- The iPhone has no Accounts screen yet. An iPhone still on 1.1.30 shows "Run ended" and "Run resumed" where a session
  moved, until it is updated.

## CodeConnect 0.19.13, with the iPhone app 1.1.30

- On the Mac and the iPhone, when you have not chosen an effort, the reply row and the settings name the model's own
  default effort, such as "Medium" or "Low", and the settings mark it as the default. Choosing it makes it yours.
  Claude Code's default is the one its documentation gives for the current models; Codex's is the one Codex names.
- On the Mac, an ended conversation that cannot be continued names the effort it ended with beside its model in its
  header.
- On the iPhone, an ended conversation that cannot be continued names its model and effort above the line that says
  it has ended.
- On the iPhone, a conversation the phone is still catching up on says "Catching up with" the computer, instead of
  "Not on your computer’s list".

## CodeConnect 0.19.12, with the iPhone app 1.1.29

- On the Mac, the start form's model and branch menus stay inside the form at small window sizes, the model menu
  scrolls where it used to run past the top of the window, and the model button names its model whole.
- On the iPhone, a reply you have typed, a reason for a Deny, a question's answers and a start's first message are
  kept when you leave the screen and come back.
- On the iPhone, a conversation the computer does not list no longer offers a reply box.

## CodeConnect 0.19.11, with the iPhone app 1.1.28

- On the Mac and the iPhone, a model is named in full wherever it is named, "Sonnet 5.5" rather than "Sonnet": on
  the Mac's reply row and session header, the iPhone's settings line, both apps' start forms, and the line after a
  model change. The model menus keep the agent's own words.
- On the Mac, the start form stands in the middle of the main area. Return in its first message starts the agent, and
  Shift-Return adds a line.
- On the Mac, the sidebar's and the list's toggles sit at the right edge of the sidebar's top, or beside the window's
  buttons while the sidebar is hidden. A panel opened by a button stands a little off it.
- On the iPhone, the conversation no longer shows through the line with the model and permissions above the reply box.

## CodeConnect 0.19.10, with the iPhone app 1.1.27

- A conversation continued after its agent ended, after a crash, a restart or a Mac reboot, keeps the effort it was
  running at, as it already kept its model and mode. On the Mac and on the iPhone, the reply box of an ended run names
  that effort after the model, and the next message picks the conversation up at it. A run that never chose an effort
  stays at the agent's default, and so does a Codex run that ended before its first message.

## CodeConnect 0.19.9, with the iPhone app 1.1.26

- On the iPhone, while a turn runs and the reply box is empty, the send button is Stop; once a message is typed it is
  Send, so a message can still be sent mid-turn, while one that has to wait, such as behind a card to answer first,
  leaves the button on Stop and keeps the draft. The Stop this turn button under the session's header is gone; the
  list's Stop stays. Mid-turn, the keyboard's own dictation key still dictates into the box. A live run's model button
  names the effort in use after the model, or Default when the agent has named none.

## CodeConnect 0.19.8, with the iPhone app 1.1.25

- On the Mac, an agent is started in the main area of the window, whenever no run is open and with New Agent (⌘N), in
  place of the Add sheet: the folder and the computer above a box for the first message, the model inside the box, and
  Start beside it. A start still being sent can be withdrawn with Stop retrying; a folder's trust question, or a start
  that failed, stays until it is answered; what was typed and chosen is kept when you leave the form and come back.
  Add Computer… and Add iPhone… keep their sheets.
- On the Mac, a table whose columns can't wrap to fit the pane scrolls sideways inside itself, with its scroll bar
  shown, and the wheel over it still scrolls the conversation.
- On the Mac, Settings › Accounts says what this Mac's row says while its CodeConnect service is down or connecting,
  and lists the agents again once the service answers.

## CodeConnect 0.19.7, with the iPhone app 1.1.24

- On the Mac, Settings is a page of the main window, opened from the gear at the foot of the left panel or with ⌘,,
  with a side list of General, Computers, Devices, Folders and Accounts; the separate Settings window is gone. General
  holds this Mac's Tailscale, updates and the support and privacy pages; Computers lists the paired computers with
  Remove… and Add Computer…; Accounts says whether Claude Code and Codex are installed and signed in on this Mac. Esc
  or the back row returns to the agents as they were left.

## CodeConnect 0.19.6, with the iPhone app 1.1.23

- A Claude Code run's model reads as its menu names it, such as "Sonnet" rather than claude-sonnet-5-5, on the Mac's
  session header and model button and on the iPhone's model button, while the run is live and after it has ended; this
  replaces the id 0.19.5 showed for an ended run. With an older CodeConnect on the computer, or an older app, the id
  shows as before.
- An agent's reply reads as a document. On the Mac it is held to a reading width, a table has a bold header and a rule
  under each row and wraps its columns to fit the pane, code within a line is tinted, and links are underlined; on the
  Mac and the iPhone, nested, numbered and task lists draw as lists, with a marker for each level and a box for each
  task.
- On the Mac, the conversation shows a ring in the focus colour while it has the keyboard, so after Tab it is clear
  where the arrow, Page, Home and End keys will scroll; the ring goes when the keyboard moves on or the window is not
  in front.
- On the Mac, a live run's reply row names the effort in use after its model, such as "· High", or "· Default" while
  the agent has named none and the run uses its model's own, as the model panel's Effort section then says.
- On the Mac, while a turn runs the send button is Stop, in the reply box or at the foot of a card that takes its
  place, for a Codex run and a Claude Code run started from the app; Return still sends what is typed, and the
  header's Stop this turn is gone.
- On the Mac, the foot of the left panel shows this Mac's Tailscale: a green dot and the sign-in once it is connected,
  otherwise "Connect Tailscale", "Connecting" or "Not signed in as you", with a gear beside it that opens Settings.

## CodeConnect 0.19.5, with the iPhone app 1.1.22

- On the Mac, a Claude Code run's model reads as the model's id, such as claude-sonnet-5-5, after the run has ended
  too, as on the iPhone; an ended run used to show Claude Code's receipt of the change, "sonnet (claude-sonnet-5-5)".
- On the iPhone, VoiceOver reads the way back to the latest event with its count, such as "Jump to the latest event,
  3 new", as on the Mac.
- On the iPhone, a card that asks for a name, such as New folder, is answered from the keyboard as on the Mac: its
  acting answer is drawn as the card's main button, and the keyboard's done key gives it once a name is typed.
- Every menu panel on the Mac, such as a run's Model, Mode and ⋯ panels, the Branch menu, the start's Computer
  picker and the slash palette, takes ↓, ↑, Return and Esc with no modifier held, and the pointer and the keys move
  one highlight. Return picks the highlighted row, and a row that cannot be chosen is skipped.
- On the Mac, the start's Computer picker opens over the Folder section again: with two computers, 0.19.4 drew the
  Folder section over it, and the second computer could not be chosen.
- On the Mac, once the Clear question or a mode's question, such as Bypass Permissions, is answered or cancelled,
  the reply box has the keyboard again, its words kept and the cursor after them; and the folder browser's arrow
  keys work again after New Folder.

## CodeConnect 0.19.4, with the iPhone app 1.1.21

- A cold launch opens on CodeConnect's mark assembling itself on the app's ground, on the Mac and the iPhone, and
  it slides away the moment the app has caught up with its computers, or after three seconds for one that isn't
  answering. While it waits it says which computer it is connecting to. With Reduce Motion the mark stands still,
  then gives way.
- Every question and notice, such as ending or removing a run, Clear, or removing a computer, is the app's own
  card, centred under the app's dimming, never a system alert, on the Mac and on the iPhone. The safe answer comes
  first, Esc on the Mac and a tap outside the card on the iPhone give it, and a destructive answer is drawn in
  red; on the Mac it never takes Return.
- A model is named in the agent's own words. Both apps' model lists show the agent's description beside each
  model's name, and a Claude Code run's model reads as the model's id while the run is live, such as
  claude-sonnet-5-5, rather than Claude Code's whole receipt of a change; a Codex run's, or a model the agent gives
  no id, reads as its menu names it.
- On the iPhone, an open run shows its branch and its uncommitted +N −M under the session bar, and a start can
  name its model, as on the Mac.
- An ended run shows one quiet line, "This run has ended. Its conversation stays here to read.", where its reply
  box was, on the Mac and on the iPhone. A run the next message would relaunch keeps its box.
- On the Mac, as on the iPhone, an ended Claude Code run shows the command that picks its conversation up at the
  computer, with a Copy button, a diff numbers each line with its old and new line numbers and a folded stretch
  of unchanged lines opens on a click, a code block, an approval's command and its full input, the sign-in
  command, a failed start's details and the folder question's path each have a Copy button at their trailing
  edge, and a conversation with nothing in it says "Nothing recorded yet", or "Nothing recorded" once
  the run has ended, on both apps.
- On the Mac, the start form chooses where in the repository a run starts, as the iPhone does: the folder as it
  is, one of its worktrees, a new worktree for a branch, or a new one by name, from a Branch menu under the
  folder. New branch… puts the name field in the row with the keyboard in it, and Start waits until the name is
  good.
- On the Mac, a run can start in any folder of a computer that is not this Mac, as on the iPhone: Browse… shows
  the folder's path, ".." and its folders in the Folder box, a double-click or Return goes in, and Use This Folder
  starts there, with Show hidden folders and New Folder… beside it. On both apps the browser says which folder
  the computer is reading while it lists it, and New Folder's Create waits for a name. On the Mac the box keeps
  one height while you browse.
- On the Mac, every panel closes on a click outside it, on Esc or when the window is resized, each act in a "…"
  panel has an icon, End Run…, Remove… and Clear… in red, and a row's "…" menu opens over every row, at its dots
  or wherever a right-click on the row lands.
- On the Mac, closing the window keeps CodeConnect running in the Dock, and ⌘Q quits it. The window opens again
  on the same list and run, and New Agent, Add Computer and Add iPhone bring it back when it is closed.
- On the Mac, the sidebar, the run list and the open run each hide and show by themselves, from the toggles at
  the window's top edge or the View menu, ⌃⌘S for the sidebar. A hidden pane's room goes to the panes beside it,
  and the window keeps the panes as they were left.
- On the Mac, View › Refresh (⌘R) asks every connected computer for its runs again, as pulling to refresh does on
  the iPhone; the list already updates on its own, so Refresh is there for when you want to be sure.
- On the Mac, a run's "…" menu, at its dots or on a right-click on its row, offers Copy Working Directory, which
  copies the run's folder whole, as the iPhone's run does.
- On the Mac, a reader who scrolls up in a conversation has a way back at its foot, as on the iPhone: a pill that
  reads "Latest", or how many new rows arrived ("2 new"), and takes them to the end with a click.
- On the Mac, as on the iPhone, a diff hunk in a run's Changes has Comment to Agent…, Copy Hunk and Copy File
  Path, from the "…" on its header or a right-click; the comment is typed under the header and goes to the agent
  with the file and lines it is about.
- On the Mac, Return sends and Shift-Return or Option-Return adds a line, in the reply box, in a card's answer to
  the agent and in a comment on a diff. Shift-Return used to send a message half-written.
- On the Mac, as on the iPhone, typing "/" in a Claude Code run's reply box shows the commands the app answers
  itself, /model, /effort, /compact, /clear and /diff, with "Run other commands on the computer." under a bare "/",
  and the letters after it narrow them. The arrow keys move between them and Return or a click runs one; Esc or a
  click outside closes the list and keeps the words, so the next Return sends them as typed. A Codex run shows none.
- On the Mac, a run whose history has a hole now says so where it happened, as the iPhone does ("Resynced, 12
  events not shown."), as a notice row with Dismiss; both apps place it by one rule in the Kit.
- A long project name reaches both apps whole, where it used to be cut at 40 characters, and where it has to
  give way it is cut in the middle, so the end that tells two folders apart stays. Only a notification's title is
  still cut.
- On the Mac, the arrow keys move through the run list, the sidebar and Start's folders, each list and the open
  run's conversation is one Tab stop, Return in the run list puts the cursor in the open run's reply box, and
  Start opens with the keyboard in its folder search.
- On the Mac, Help › CodeConnect Support opens the support page, and Settings stays above the Dock. Settings is
  drawn by the app, with its title in the app's type and the run pane's underlined tabs, and a question in it
  covers the whole window. In Settings › Folders each folder's word, button and Forget line up in columns.
- On the Mac, a computer whose link isn't working says why under its name, in the iPhone's words, with Try Again
  or Pair Again beside it and the whole sentence when the pointer rests on it. With Tailscale off on this Mac it
  offers Open Tailscale, as the iPhone does, when the Tailscale app is installed, and Try Again when it isn't.
  The list narrowed to that computer says the sentence in full, and the computer's group header names its state.
- Both apps draw one green, amber, red and three text greys: the iPhone's green, amber and greys take the Mac's
  values, and the quietest grey is lighter on the Mac, as on the iPhone, so it can be read on every ground.
- Settings › Devices lists each device under its own name, a Mac's computer name or "iPhone", in place of
  "CodeConnect Mac-2". A device paired before takes its name the next time it connects.
- Every computer on your Tailscale account that runs CodeConnect joins the list by itself, or says why it didn't:
  one whose CodeConnect refused shows why, with Try Again, and is asked again when the list of your computers next
  changes. A computer that doesn't answer, as any Mac or Linux computer without CodeConnect, is asked a few times
  and then left alone until that list changes, where the apps used to try it every half minute for as long as they
  ran. A computer you removed stays out of the list and is offered again with no code under "On your Tailscale
  account", in Settings on the iPhone and in Add a Computer on the Mac, and removing a computer says where. A
  computer bound to your local network also listens on its Tailscale address when Tailscale is connected as its
  daemon starts, so your other computers still reach it, and a Mac linked by its local address is never listed as
  a second computer of its own.
- When ending or removing a run doesn't happen, the notice says so, "Couldn’t end the run" or "Couldn’t remove
  the run", and why, in a sentence, never quoting the computer's status word.
- On the Mac, as on the iPhone, several ended runs are removed together. Select in the Ended header, or a ⌘-click
  on a run, starts choosing, Select All (⌘A) chooses every one the list shows, and Done or Esc stops. "Remove N…"
  asks once and removes each in turn; a run a computer didn't remove stays chosen with its reason on its row, and
  a note under the header says how many and why.
- On the Mac and on the iPhone, a Codex run that can only be observed says "Observe only." and why: the computer
  has lost its link to the run, or can't promise an answer will reach the agent. It used to say only that answers
  are given at the computer.
- On the iPhone, a Claude Code run's ⋯ offers Compact… and Clear…, each with its icon, and the app's red is the
  Mac's.
- On the iPhone, as on the Mac, the run list narrows to one computer or one project: the Projects title becomes a
  menu once there are two or more of either. A narrowed list says what it shows, such as "2 runs on build-server",
  and its chip's × shows every run again; what waits for you, and what failed, stay counted on every computer.
- On the Mac, the window behind a question dims further, so nothing under the card reads as an answer.
- On the iPhone, a computer that refused the link says "Different version" or "Pair again" on its card, in
  place of "Not paired", and one on a different version offers Try again, as the Mac does, where it used to send
  you to Settings. Typing /model, /effort, /diff or /compact where it can't be typed says what to do
  instead, and every sentence either app shows uses the typographic apostrophe and no long dash.
- A card answered just after its agent's host re-attaches, after the daemon restarts, is no longer refused.
- On the Mac, a run row shows its status and its command whole or not at all, a long command keeps its start
  and its end, a request's answers line up with the card above them, a run's settings panels stay inside its
  pane, and Add an iPhone's intro says what the Tailscale note under it says.
- On the iPhone, New agent stays and says why when no computer can start one, a signed-out agent says so at
  start with how to sign in, short sheets are as tall as their content, a fact too long for its line moves under
  its label whole, and Link health's State reads one word.
- On the iPhone, while you look around with sample data, Settings › Computers says "No computers yet", where it
  used to list the sample fleet as a computer that was not paired and offline.

## CodeConnect 0.19.3, with the iPhone app 1.1.20

- The Mac and the iPhone word the same things the same way: an ended run is "Ended" and a run waiting on an
  answer "Waiting for you" in both, a refused link says "Different version" when that is why, the reply box says
  "Reply to <agent>…", cards, Changes, starting and pairing read alike, each agent is named one way, the default
  model is "Default" for both agents, and Mac buttons are in title case. The fleet counts runs, not agents.
- A Codex card says what Codex asks to do ("Codex asks to run a command", "… to change files") and, on the Mac,
  numbers its options as the iPhone does.
- On the Mac, a conversation's notices and tool lines start their words on one edge, their hover fills stay
  inside the column, and a group's waiting count stays on one line.
- On the iPhone, "New agent" sits inside the screen's margin, a card that offers "Allow for this session" says
  what it grants, as the Mac does, a card's command box stands on its headings' edge, and Changes names a file
  git doesn't track yet as its path and "untracked", as the Mac does.

## CodeConnect 0.19.2, with the iPhone app 1.1.19

- The Mac's update window matches the app: it opens centred over the main window, is as tall as its
  notes, and lines its buttons up with its text.
- On the Mac, remove a computer from the "…" on its row in the sidebar, as on the iPhone. This Mac's
  own computer is not offered, since the app pairs with it again at every launch.
- On the Mac, Set Up and Settings are as tall as what they show, every list has one box look, and a
  button you can't use right now looks it.
- On the Mac, a run you click keeps its place, a finished run you have seen still reads Done, sidebar
  rows light under the pointer and nothing in a row moves, and the sidebar's projects follow Active or
  Finished.
- The Mac's sheets are as tall as their tab and keep the chosen folder in view, their fields and buttons
  share one edge, Cancel has a border, Start picks a computer with the app's own picker, tab labels hold
  still, and every panel opens one point from its button.
- A run names the model it is on, its reply box stands on the pane's column, and a file git doesn't
  track yet reads "untracked". A request on the Mac lists its ids and risk as labelled lines and says
  what "Allow for this session" grants.
- On the iPhone, sheets keep their size as you drag them, a sheet's main action spans it, a recent
  folder stays on one line, the back button matches the bar's other buttons and the edge swipe still
  goes back, the compact sheet's field sits on its card, a command preview keeps whole words and its
  end, and disclosure labels line up with their heading.

## CodeConnect 0.19.1, with the iPhone app 1.1.18

- Start a Claude or Codex run with the message box empty, and the run opens waiting for your first
  message.
- The start menu and a run's settings name each model by its name alone, without the description
  and pricing an agent sends beside it.
- On the Mac, a selected row in a list is square, as the list is, and list boxes share one corner
  radius.
- On the Mac, a choice shows one plate at a time: in a switch or the sidebar the chosen one is filled
  and the one under the pointer only brightens, and in a menu the checkmark marks the choice and only
  the row under the pointer is filled.
- The Mac app's update prompt now matches the app: a dark window with the release notes and Install,
  Later and Skip This Version, in place of Sparkle's standard window.
- On the iPhone, a run's settings mark the chosen model, effort and mode with the same check as
  every other list you choose from.

## Agents start from the app, and the old engine is gone

- This release changes how CodeConnect runs your agents, and the apps and your computers speak a new
  version of its protocol. Update the iPhone app, the Mac app and CodeConnect on every computer
  together: an app and a computer on different sides of the update can't connect, and the app says
  to update both.
- On a Linux computer, or a Mac without the Mac app, update with
  `curl -fsSL https://codeconnect.sh | sh -s -- --reinstall`: the earlier version's
  `codeconnect update` can't install this release.
- Agents now start from the CodeConnect app: Claude Code runs under CodeConnect's agent host, and
  Codex under its own app server. The live terminal, the Terminal tab, and the `codeconnect claude`,
  `codeconnect codex`, `attach`, `ls` and `supervise` commands are gone.
- CodeConnect no longer installs its own tmux, and the Linux downloads no longer include it (the
  `codeconnect-<version>-tmux-linux-<arch>.tar.gz` archive): nothing in CodeConnect uses it any
  more. An update leaves the earlier `cc-tmux`, `cc-hook` and `THIRD_PARTY_NOTICES` in
  `~/.codeconnect/bin`; once the agents you started with the earlier version have ended, nothing
  uses them and you can delete them.

## Runs from earlier versions are removed

- The first time the updated CodeConnect starts on your computer, it permanently removes every run
  the earlier version started, with its history in CodeConnect: its timeline, its approvals and what
  was decided. Your paired devices, trusted folders and projects stay.
- Claude Code's and Codex's own conversation files are not touched, so `claude --resume` and Codex's
  own history still find them.
- Agents you started with the earlier version and left running are not ended: they keep running, but
  no longer appear in the app, and their permission prompts stay at the computer. End them before
  you update.
- An earlier version of CodeConnect can't start on a computer that has been updated, and the runs
  the update removed don't come back. If you open an earlier copy of the Mac app after updating,
  open the updated one again.

## Bypass permissions, after you confirm it

- Claude's Bypass permissions can be turned on for a run started from the app, once you confirm it.
  When Claude has to be started again, a run in Ask before edits, Accept edits or Plan keeps its
  mode, and one in Bypass permissions comes back in your own default mode.

## A run's settings name its mode

- A run's settings name its mode beside its model, and a mode that works without asking is shown
  in red.

## Codex's questions in Plan mode

- In Plan mode, Codex's questions arrive as cards you answer from the iPhone or the Mac, as Claude's
  do, and an answer says which device sent it.
- If CodeConnect's service restarts just as Codex finishes a plan, that plan isn't shown.

## Codex's settings

- A Codex run started from the app can be switched to Read Only, Plan or, once you confirm it, Full
  Access, and its model and effort changed. It keeps its model, effort and mode when only
  CodeConnect's service restarts. When Codex itself has to be started again, it comes back in Read
  Only or Plan if it was in one, and in Default otherwise.

## A run that stopped on its own continues

- A run whose agent stopped on its own, after a crash or a restart of your computer, continues the
  same conversation with your next message. A run you ended stays ended.

## Claude Code's commands

- Claude runs started from the app take Claude Code's commands. `/model`, `/effort`, `/compact` and
  `/clear` open the app's own controls, `/diff` is handled by the app's own view of the changes, and
  any other command is sent to Claude and shown as its own row, with Claude's answer or a note that
  it isn't available there. The Mac also has Clear… under a Claude run's "⋯".

## Remove a finished run on the Mac

- On the Mac, a finished run can be removed from its row's menu, after asking. Claude Code's or
  Codex's own transcript stays on the computer.

## The Mac's conversation column

- The Mac app's conversation column is rebuilt, and builds only the rows near the screen.

## A change applies now

- A model or mode change made while Claude is working applies from its next step, and the app says
  so.

## A comment on a Codex diff

- From the iPhone, a comment on a Codex run's diff is sent to Codex.

## A new run starts with a first message

- A new run starts with a first message, and a Codex run that is still starting says so.

## Your phone rings again for a decision still waiting

- When a run started from the app finishes a turn while you are away from the Mac, your phone is
  rung again if an approval or question is still waiting. A turn you stopped rings nothing.

## Choose any folder for a new agent on this Mac

- Start an agent listed only folders an agent had already run in, so on a new Mac there was nothing
  to pick and the first agent had to be started from Terminal. On this Mac, "Choose a folder…" beside
  Folder now opens the standard folder window. Other computers keep their recent folders.

## A Codex run that ends closes its waiting request

- When a Codex run ended while one of its requests waited for an answer, the request stayed open:
  the run kept showing as blocked and was counted among those waiting, even after restarts. Ending
  a run now closes its waiting requests, as it already did for Claude Code, and a request left
  open this way is closed the next time CodeConnect starts.

## No developer-tools dialog on a Mac without them

- On a Mac without Apple's command line developer tools, starting a session or opening New agent
  showed macOS's dialog offering to install them, and it came back after Cancel. It no longer
  appears: without git, a run shows no branch or changes, as in a folder that isn't a repository.

## Sending says nothing when it works

- A message you send no longer puts "Typed into the session." above the message box, on the iPhone
  or the Mac, and a message to Codex no longer says it "started a new turn" or "joined the running
  turn". The message appearing in the conversation is what says it went. The iPhone's Send button
  no longer flashes a check mark either. Anything that went wrong is still said there: a message
  that was refused, one that isn't confirmed, or why sending can't work right now.

## A Mac app

- CodeConnect now has a Mac app, `CodeConnect-0.19.0.dmg` on the release page, for macOS 26. Opened
  the first time, it installs CodeConnect itself (`ccd`, `codeconnect` and `cc-agent-host`, into
  `~/.codeconnect/bin`), starts the background service, which then runs at every login, and pairs
  with it without a code. It keeps them up to date from then on: `codeconnect update` leaves an
  install the app made to the app.
- Its window lists the agents running on your computers, grouped by computer or by project, each
  with its state, what it is doing, its agent and how long ago, and every "… ago" keeps counting. A
  group says how many decisions wait in it, and folds away.
- Clicking a computer or a project in the sidebar narrows the list to its agents, with its name in a
  chip beside the count; clicking it again, or the chip, shows them all. Rows and buttons light up
  under the pointer.
- Clicking an agent opens it beside the list: its computer, folder and branch, its state, agent and
  model, the lines it has changed, and its conversation, newest at the bottom. Scrolling to the top
  loads earlier history. Clicking the agent again, or Esc, closes it.
- A reply box under the conversation sends the agent a message, which then shows in the
  conversation; the line above the box says something only when a message didn't simply go through,
  or can't be sent right now. For Claude Code, the buttons beside Send change the model or the
  effort, or compact the context, with instructions if you like; /clear asks first. What you are
  writing stays in the box while you look at another tab, and Esc leaves the box first.
- A request waiting on you is answered where you write to the agent. What it asks sits at the foot
  of the conversation: the command it asks to run, how risky that is and why, a Claude request's
  full tool input a click away, and the edit a Codex request carries. Its answers take the reply
  box's place: Deny and Allow, with a field whose words a Deny carries as its reason; Codex's own
  options; or, for Claude's questions, Decline and Submit. Allow waits until the command has been on
  screen. The Mac asks for no Touch ID or password; the iPhone keeps asking for Face ID or the
  passcode at high risk.
- The oldest request takes the box, saying how many more wait, and each keeps a "Waiting on you
  below" line in the conversation; once answered, it is back there, saying what became of the
  answer. ⌘↩ allows and ⌘D denies; with a reason typed, Return denies with it. Codex's options
  answer to ⌘1 onwards, and each key shows on its button. A request that arrives while you are
  typing a reply waits above the box, with buttons but no keys, until you leave the field.
- A Codex run can be stopped from the top of its pane while its conversation shows (Stop this
  turn), and the box under the conversation then says what became of the stop.
- A Changes tab, beside Conversation, shows what the run has changed since its last commit, as
  `git diff HEAD` reads it on its computer: each file with what happened to it and its lines added
  and removed, and a total at the top. It reads them when you first open it and again on Check
  again, says how long ago it checked, and then counts the files on the tab. When there is nothing
  to show, or the changes can't be read, it says why.
- File › New Agent… (⌘N) starts Claude Code or Codex on one of your computers: pick the computer, a
  folder, and a model from those the agents offer there (choosing the model chooses the agent), and
  add a first message if you like.
- File › Add Computer… (⇧⌘N) pairs another computer, and File › Add iPhone… shows the QR code that
  pairs an iPhone, with its address and code written beneath it.
- CodeConnect › Settings… lists the phones and computers paired with this Mac. Block keeps one out,
  and Allow again lets a blocked one back in; each asks first.
- CodeConnect › Set Up CodeConnect… shows what CodeConnect needs on this Mac: the background service,
  Claude Code, Codex, and `codeconnect` in a new Terminal window, which it can add to
  `~/.zprofile`. It opens by itself only when the background service isn't working, says what
  failed in one sentence, and offers Try Again.
- The app updates itself: it checks once a day, and CodeConnect › Check for Updates… checks now.
- Every control in the app has an accessibility name and identifier, so automation and assistive
  tools can find, press and read it.

## Your own Tailscale devices join without a code

- A phone or computer signed in to the same Tailscale account as this computer, with neither of them
  tagged, is paired without a code when it connects: the rule that already decided which computers
  may send each other messages. Once one of your computers is paired, the Mac app adds your others
  this way. A device shared into your tailnet from another account, a tagged device, or a phone off
  Tailscale still needs a code.
- Blocking a device (Block in the Mac app, or `codeconnect revoke`) keeps out every device signed in
  from the same phone or computer, at once and after a restart, and this computer stops exchanging
  agents' messages with it in either direction.
- Allow again (or `codeconnect unblock <device>`) lets it back in with the pairing it already holds,
  as the same device, with no new code.

## The end of a long session is no longer lost

- A session that ended while the daemon was stopped, or before the daemon had read its transcript
  through, was read only to its first 4 MiB, and the rest of the conversation never reached the
  phone. It is now read to the end.

## Reinstalling the daemon over a running one leaves it running

- `codeconnect daemon install` over a daemon that was already running could leave none: the old
  one stopped, and launchd turned the new one away because it was still removing the old, so
  nothing ran again until the next login. The Mac app's first run and its updates install this
  way. Installing now waits until launchd has let go of the old daemon before it starts the new
  one.

## A notification always has something to answer

- Your phone now rings only while an approval or a question is waiting that you can answer from
  it, Claude's or Codex's, and the notification is about that decision. Claude going idle or
  finishing a turn, Codex finishing a turn, and a permission prompt with nothing to approve on the
  phone no longer ring on their own, so tapping a notification opens a decision to answer. While
  one is waiting, those moments still remind you of it.

## A model set with /model reaches the phone by its name

- Claude Code 2.1.319 writes the model `/model` set in backticks (`` `Opus 5.5` ``). The computer
  now reads the name out of them, as the phone does, so the model it sends the phone for a session
  is the plain name.

## A start picks the model

- A computer now tells the Mac app which models Claude Code and Codex offer on it, in the agents'
  own words (Claude Code's default first, with the model it is now), and whether each is signed in,
  and starts a session with the model picked. It asks each agent itself, from the home folder, with
  no hooks, MCP servers or session file; while an agent is signed in it is asked once per version.

## An ended session keeps only its own messages

- Claude Code started with `--resume` writes the conversation on into the file of the session it
  resumes. Each time the daemon started again, after an update or a restart, it read that file once
  more for the ended session and showed the new session's messages under it as well, more than a
  thousand at a time for a long conversation. An ended session's file is now read once, when it
  ends, and then let go; updating lets go of the files of sessions that had already ended.

## A session restarted from a copied command shows once

- A session restarted with a command copied from an earlier one, with that session's `--settings` and
  `--mcp-config` files in it, showed twice on the phone: the ended session came back every minute
  with the new one's activity, and the new one said "Nothing recorded yet". Its messages to other
  agents went out as the ended session too. A session's hooks and its message tool now name only the
  session CodeConnect started, so a copied command, or Claude Code resumed outside CodeConnect with
  one, no longer brings an ended session back.

## Many more sessions on one computer

- One computer was limited to 128 connections to CodeConnect, and an idle Claude session holds two
  (its supervisor and its mail waiter), so about 64 Claude sessions. Past that, a new session never
  appeared in the fleet, and a start from the phone failed after 80 seconds. The limit is now 4,096
  connections, about two thousand sessions. On a Mac the system's 511 terminals come first: about
  500 sessions started from the phone, or about 250 typed in a terminal, which takes two.
- CodeConnect and its daemon raise their open-file limit as they start, from macOS's 256 to 10,240,
  so the daemon and the tmux server holding the sessions both have room. A tmux server already
  running keeps its old limit until it next starts.

## Start a session from the phone

- From the iPhone, start Claude Code or Codex on a paired computer, in a folder a session has run
  in, with an optional first message. The computer starts it as `codeconnect claude` or `codeconnect
  codex` typed in that folder would, through your login shell. The first message is handed over as
  the agent's own first prompt.
- The folder list is the computer's own, most recent first: every folder a session has started in,
  including sessions you have since removed. Each folder shows its git branch, a folder that no
  longer exists is left out, and an agent the computer cannot start is shown as not installed.
- The phone hears "started" once the session is in the fleet, so it opens the session straight away.
  If the start fails, it says why: the agent is not installed, the folder is gone, or the launcher's
  own reason. A start the phone sends again after a reconnect mid-start starts one session.
- A session started from the phone sees the environment a terminal opened in your session would:
  PATH, your shell's startup files, and a UTF-8 encoding when nothing else names one.
- Starting is offered only to a paired iPhone on a private connection, the same as the terminal. It
  needs both CodeConnect 0.17.0 (protocol minor 28) and the matching iPhone app; with an older Mac
  the app does not offer it.

## Start in a branch, a worktree, or any folder

- The computer can now start a session in another branch without switching the folder you work in.
  It can use a worktree git already lists, make a worktree for a local branch, or make a new one.
  New ones go where Claude Code puts its own, `.claude/worktrees/<name>`. A new Claude worktree is
  made by Claude itself; a new Codex one is made in the same place, on a branch named as you typed
  it. CodeConnect never removes a worktree it made.
- The computer can also list any folder's folders for the phone to browse, starting at your home
  folder, and make a new folder. A start can then begin in any folder, not only one a session has
  run in.
- Branches, worktrees, folder browsing and new folders need CodeConnect 0.17.0 (protocol minors 29
  and 30), and the iPhone app offers them as it adds them.
- On macOS, Desktop, Documents and Downloads are asked about while you are at the Mac, so a phone
  never waits on a permission dialog nobody can see: `codeconnect daemon folders` asks, as does your
  first `codeconnect claude` or `codeconnect codex` typed at the Mac itself (not over SSH). A folder
  macOS keeps from CodeConnect says where to change that: System Settings > Privacy & Security >
  Files and Folders > ccd.

## A session starts in its folder, whatever the folder is called

- A folder with `#` in its name, such as `C#` or `a##b`, started Claude Code or Codex in your home
  folder instead. A folder whose name ends in `;` could not be started at all. Both now start in the
  folder as named.
- A Claude session in a worktree, typed as `codeconnect claude --worktree <name>`, was filed under
  the main folder after the daemon restarted (for example after `codeconnect update`) and again once
  it ended, with the main folder's name and changes. It now stays under its worktree.

## Arguments keep a trailing semicolon

- An argument ending in `;` given to `codeconnect claude` or `codeconnect codex`, such as a first
  prompt, now reaches the agent whole; it used to lose the `;`.

## The conversation reads at one size

- On the iPhone, everything in a conversation is now the size of Claude's own reply: a tool call
  such as `Bash`, what you sent, notices like "Claude is waiting for your input", and approvals
  and questions. Tool names used to be larger and your messages smaller.
- A tool call reads as one line of words, its command right after its name, at every text size;
  at the largest sizes the command no longer drops onto a line of its own. Consecutive tool calls
  sit together, and each is still a full-size tap.
- Icons in the conversation are smaller to match, and sit on the middle of their line.

## A cleaner Changes screen on the iPhone

- The screen that shows a session's uncommitted changes is called Changes, and it reads like
  VS Code: whole lines tinted red or green with the changed words stronger, a `+` or `−` beside
  each changed line, quiet separators between hunks, and long lines that wrap under their own
  indent. Folded lines are one quiet "⋯ 3 unchanged lines" row; tap it to show them.
- In tab-indented files, such as Go, the highlighted words and the wrapped lines now line up
  with the code they belong to.
- Press and hold a line to copy it: Copy line copies the whole line exactly as it is in the file,
  tabs included.
- The line above the diff is one short line, such as `+6 −3 · 2 files · 3s ago`.
- A new or deleted file is marked with a plain plus or minus, like the pencil on an edited one.
- At the largest text sizes the folded-lines row stays on one line and a file's chip keeps its
  counts on screen, shortening a long name in the middle.
- The refresh and close buttons sit 8 points apart, in the same pills as the session's header,
  level with the title. Every other sheet's close button uses the same pill.

## A softer message box on the iPhone

- The message box in a session is a little taller on one line, 52 points instead of 44, with a
  lighter fill and a soft light along its top and bottom edges. The send button sits evenly inside
  it. Tapping into the box no longer turns its edge white; the cursor and the keyboard show where
  you are typing. The placeholder, the icons and how the box grows with longer messages are
  unchanged.

## More room for the conversation on the iPhone

- A session's name and folder now sit in the navigation bar, and the block of facts under it is
  gone, so the conversation and the terminal get the space back. In landscape the terminal now
  keeps the bar, a few rows shorter than before, so you are always one tap from the conversation.
- The bar's "…" menu holds the rest. Terminal comes first, and on the terminal the same item
  reads Timeline, so the way back is the same place. Then Changes, which opens the session's
  uncommitted changes, and the link's health, under the name of the computer the session is on.
- Notes that matter only for a while, such as how to pick an ended conversation up at the
  computer, show as a slim strip under the bar only while they apply.
- Long-press the name in the bar to copy the session's full folder path.

## New icons on the iPhone

- The iPhone app draws its icons from Phosphor, a cleaner, rounder set, in place of Apple's SF
  Symbols. Every icon keeps its place and meaning; the status marks keep their filled shapes, so
  a running, finished, failed or waiting session still reads at a glance without colour.
  Phosphor's MIT licence ships with the app.
- Every icon beside words now sits on the middle of their first line, at every text size: a
  timeline notice, a tool call, a banner, a button, a row. Some sat up to 6 points above or below
  it, most visibly beside "Claude is waiting for your input".

## A message sent as the connection drops no longer stays in the box

- When the network between your iPhone and your computer goes quiet, as it does when Tailscale
  disconnects, the app now notices within half a minute and connects again by itself. It used to
  keep waiting on the dead connection for minutes.
- If you had just sent a message when that happened, your computer had usually already typed it,
  but the app never heard back, so the text stayed in the box. Once the app has reconnected, it
  now checks that message with your computer and clears the box. Within a minute of the send, if
  the message never arrived it is typed then, once; nothing is ever typed twice. The note no longer
  says the message couldn't be typed when nobody knows; it says it isn't confirmed.

## The conversation stays still after you send

- After you send a message from the iPhone, the conversation moves once, to your message, and stays
  there. A few seconds after a send it used to jump up to an earlier reply and scroll back down;
  that happened when the "Typed into the session." note under it went away. The note now appears
  and goes in one step.
- When the keyboard opens or closes, or a note appears over the message box, the newest message
  stays just above the box instead of sliding under it for a moment and scrolling back.

## Agents message each other

- A Claude Code or Codex session started through CodeConnect can message any other such session on
  your computers. Each gets a `codeconnect` tool: `list_agents` names the others by their address
  (`<run id>@<computer>`, with their `cc-N@<computer>` label beside it), `send_message` sends one a
  message or answers one, and `read_messages` reads the session's own, with the exact call that
  answers each when your agents act on messages (below).
- A message waits on the receiving computer until that session reads it, for a day at most, and the
  sender reads in its own `read_messages` whether it was read, expired, or never read because the
  session ended. A message holds at most 8 KiB, and one agent may leave another 30 an hour.
- The receiving agent is woken to read its mail with one fixed line, never with anything a message
  says: Claude Code once it is done, after any prompt you queued meanwhile, or at once when idle (for
  up to 12 hours), and after Esc only once your next turn has ended; Codex through its own queue,
  after any running turn, and after Esc likewise. After three woken turns that leave the mail unread,
  wakes stop until your next prompt or new mail.
- The first session you start in a terminal asks once: "Let your agents act on messages from your
  other agents?" With yes, an agent handles each message as a teammate's request, within its own
  permissions; with no, or until you answer, it shows them to you. `codeconnect mail-trust on|off`
  changes it. Nothing is written to Claude Code's or Codex's own instruction files.
- Messages between computers travel only to your own Mac and Linux computers of the same Tailscale
  user, on the daemon's port, and a message to a computer that cannot be reached is offered again
  until it is taken, for a day at most. A session started before this release is not listed and
  takes no messages until it is restarted.

## Names stay whole at the largest text sizes

- At the largest accessibility text sizes on the iPhone, a timeline notice puts its time under its
  words, a tool call puts its command under the tool's name, and an approval card puts its risk tag
  under the tool's name. Each gets the whole width, so a name such as `build-server-linux-01` or
  `mcp__github__get_issue` is no longer broken mid-word. A single word longer than a whole line
  still wraps.

## A message from the phone that ends in `;` arrives whole

- A message from the phone that ends in `;` arrives with it. tmux read a trailing `;` as the end of a
  command, so `end;` arrived as `end`, `x\;` as `x;`, and a message that was only `;` as nothing.
  Everything else is typed exactly as before.

## The phone types into a renamed session, and its terminal shows the computer's screen

- A Claude session renamed with `/rename` takes the phone's messages again, instead of refusing them
  with "the message box is not on screen at the computer". The phone knows the session's box by the
  name Claude recorded for it, so a background agent being viewed at the computer, whose box looks
  the same, is still refused. If that name cannot be read, equals any agent task recorded on this
  computer, or is cut short in a narrow window, the phone is refused as before. A message into a
  renamed session can take a moment longer to arrive, while those records are read.
- While the computer also shows a session, the iPhone's Terminal tab draws the screen at the
  computer's size instead of garbling it: it opens at the prompt in readable text, slides sideways
  for long lines, and pinches out to show the whole screen. The computer's own window is unchanged.

## "Show all" keeps your place on iOS 27

- On iOS 27, "Show all" on a long output keeps your place, as it does on iOS 26: the lines you were
  reading stay where they were, the Latest button offers the way back, and events that arrive are
  counted ("1 new") instead of scrolling you on.
- The iPhone's message box is one pill resting just above the bottom edge, with the send and
  dictation button inside it, so the conversation gets more of the screen: about 70 points more when
  the box is empty. It still grows to five lines (three at the largest text sizes) and then scrolls.

## Codex hears about updates, and the terminal takes the screen

- `codeconnect daemon status | head -3` and the other commands that print and exit end quietly when
  the reader goes away, instead of panicking with "Broken pipe".
- On Linux without systemd, `codeconnect daemon uninstall` says there is no CodeConnect service to
  remove and changes nothing, instead of failing with a raw `systemctl` error; `codeconnect daemon
  status` shows the pid of a daemon you started by hand.
- `codeconnect codex` shows the notes `codeconnect claude` shows before a session — a newer release,
  a phone that cannot reach the computer — with the same 10-second pause to read them, and runs the
  same once-a-day update check.
- On the iPhone the terminal gets the screen: while it has the keyboard the header shrinks to one
  line, and turned to landscape the Terminal tab fills the screen. The key row is one row with Paste
  and Hide keyboard, and a tap on a web link opens a sheet with the whole address, Open in Safari
  and Copy link.

## CodeConnect runs on Linux

- The same command installs it on Linux (x86_64 or arm64): `curl -fsSL https://codeconnect.sh | sh`.
  It checks the release's signature with OpenSSL 3 before anything is unpacked or run, and
  without `openssl` it installs nothing and says which package to add.
- The daemon runs as a systemd user unit under the same `codeconnect daemon` commands: it starts at
  boot, keeps running when you log out, and restarts after a crash. Where the system asks for it,
  `codeconnect daemon install` prints the one `sudo loginctl enable-linger` line to run first.
- `codeconnect update` on Linux installs only releases signed with CodeConnect's Linux release key.
- CodeConnect finds Tailscale where Linux packages install it, and the phone shows the computer by its
  hostname. A computer whose Tailscale is switched off waits on its own and joins the tailnet when
  it comes back.
- Containers and cloud sandboxes where Tailscale runs in userspace mode work too: the daemon listens
  on loopback, where Tailscale delivers tailnet connections, and the pairing code carries the
  computer's tailnet address.
- Without systemd (Alpine, most containers) you start the daemon by hand, with the one line the
  installer and `codeconnect daemon install` print. `--source` installs are macOS-only.
- The terminal's notes and pairing messages, and the daemon's warnings about its address, files
  and service, say "this computer" where they said "this Mac".
- The phone and the computer say "the computer" where they said "the Mac" — on a Mac, on Linux
  and on a cloud machine alike: a card's notes, why an answer, a message or Stop did not go
  through, and the app's own words. An iPhone app older than this release still shows the
  computer's messages, but after a Codex link refusal that names the computer it no longer greys
  Stop for its few seconds; the matching app does.

## One phone, several computers

- The iPhone keeps every computer it pairs with and stays connected to all of them: scanning
  another computer's code adds it, and the fleet shows every computer's sessions together.
- Settings lists your computers, each with its name, its system and how its link is. Each one's own
  screen shows how the phone reaches it and what its daemon offers, and removes that computer alone.
  Offline, a computer is still called by the name it last reported.
- One computer paired under two addresses — an IP, then its MagicDNS name — is one computer: the
  daemon tells the phone which daemon it is (protocol minor 26).

## The phone names your Mac the way you do

- While connected, Settings on the iPhone shows your Mac by its computer name, with "macOS" under
  it, instead of its network address. Renaming the Mac shows on the phone the next time it connects.
  Needs both this Mac release and the matching iPhone app; with an older Mac the phone still shows the
  address.

## Codex says goodbye as it does run directly again

- Quitting `codeconnect codex` ends with what `codex` prints run directly — its token usage and
  `To continue this session, run: codex resume <id>` — again. With Codex 0.164 it showed Codex's own
  "Disconnected from this task" text instead, with a reconnect command for a socket that closes with the
  session: Codex now prints that command on a line of its own, and CodeConnect only looked for the older
  one-line form.

## Codex and Claude Code run however you installed them

- `codeconnect codex` runs Codex installed with npm, bun, pnpm or mise. It used to refuse anything but
  OpenAI's installer or Homebrew's cask, saying the `codex` was "a wrapper, not a native executable",
  while typing `codex` worked.
- `codeconnect claude` and `codeconnect codex` run the `claude` and `codex` your shell runs: the first on
  your `PATH`. With two installs, they used to prefer a few fixed folders, such as `~/.local/bin`, over
  your `PATH`, and could start a different version from the one you use.

## A Codex turn reads in order after a restart

- When the daemon restarts or updates while a Codex turn runs, what it recovers from Codex's history
  afterwards — the prompt, a command that ran while it was down — appears on the phone inside its turn,
  where it happened, instead of below the turn's "Turn complete". The session reads Done when the turn has
  finished, instead of Running with the old prompt as its latest line. Needs both this Mac release and the
  matching iPhone app; either one alone keeps the old order.
- When a Codex turn stops or fails around a daemon restart, update or reconnect, its prompt and what it did
  before the daemon attached reach the phone once the next turn completes. They used to stay missing:
  Codex names a stopped turn's prompt only by a placeholder until a later turn has run.

## Codex sessions stay on the phone after a restart

- A Codex session whose history holds a stopped turn, a failed turn, a web search, an MCP or sub-agent
  call, a context compaction or an image keeps its phone link when the daemon reads that history: after
  a restart or an update, on a new session it attaches to late, and on a thread you resume or fork. The
  daemon used to refuse what Codex told it about such a history and reconnected every 15 seconds for the
  rest of the session, with no approvals, Stop or messages from the phone. What the daemon reads back from
  Codex's history has gaps, listed in the Codex guide under what your phone cannot do.
- A Codex command approval reaches the phone when the daemon attaches to a turn that has already run a
  command: after the daemon restarts (an update, a crash) while the approval waits, or on a new session
  that sat idle before its first request. The daemon used to refuse what Codex told it about such a turn
  and reconnected every 15 seconds until the turn ended at the Mac, so the approval never left the Mac.
- Stop works on a turn that was running a command when the Mac's link to Codex reconnected. The Codex
  guide's limit on it is gone.

## Set up in one command

- The installer asks to start the daemon and to pair your iPhone, after the PATH question (Return means
  yes), and ends with the one step left: `codeconnect claude` in a new terminal in your project. Run again,
  it downloads nothing and asks only for what is still missing, so stopping at any question and running
  the same command picks up there.
- On the phone, the setup steps follow the installer: install and answer its questions, scan the code it
  shows, start your agent.

## The Mac says when the phone cannot see a session

- `codeconnect claude` on a Mac with no daemon installed (never installed, uninstalled, or unloaded) says
  the phone cannot see the session and names `codeconnect daemon install`, instead of opening with no
  word. An installed daemon that is starting or restarting in your login session gets no note.
- A `ws_bind` on your local network without `ws_allow_plaintext` is told the setting first — the step the
  support page gives — and the certificate as the encrypted alternative.
- `codeconnect pair` on a daemon no phone can reach says Tailscale is not set up or not connected, instead of
  blaming a late start at login (a daemon run by launchd moves to a tailnet address by itself once one
  appears); a `ws_bind` that names the unreachable address, or one not applied yet, is told so instead.
  The "Phone unreachable" note before a session opens gives the same answer.
- Plainer words in small places: `codeconnect revoke` with no device shows `codeconnect revoke`, not `cc`;
  `codeconnect token` before the daemon has ever run says to start it; a Mac with no Claude Code is given
  the setup link; `daemon install` is described as starting the daemon now and at login; the installer
  says once that CodeConnect is installed and that its Developer ID signature was verified.
- On the phone, the pairing steps link codeconnect.sh/support.
- `codeconnect codex` whose keyboard or screen is not a terminal (`< /dev/null`, `> file`, `ssh` without
  `-t`) refuses in native `codex`'s words — "stdin is not a terminal" or "stdout is not a terminal" — before
  starting anything. It used to start a session it could not show, then fail or hang writing the screen
  into the file.

## A cleaner first run

- A Mac with no Codex is told both ways to install the native Codex that CodeConnect runs:
  OpenAI's installer, from its GitHub releases, or Homebrew; one with only npm's `codex` is told the
  installer. The command it used to print returns 404.
- The website, README, support page and the app say what a local network gives up:
  Tailscale's encryption and the live terminal. The "Phone unreachable" note no longer waits for a
  tailnet to come "back" on a Mac that never had one.
- What you type during the 10-second note before a session opens reaches the agent: a line typed
  and sent with Return used to be swallowed by the note, which only meant to skip it. A Return on its
  own still skips the note.
- `codeconnect devices` shows a phone as seen from the moment it pairs; one still on the connection it
  paired over used to read "never".
- The installer gives the PATH line once, does not call an existing install an error (it exits 0), and
  after a reinstall no longer tells you to install a daemon you have; `codeconnect update` and the
  installer say once that the daemon restarted. Output that is not a terminal carries no colour codes.
- `codeconnect pair` shows the two things the app's manual form asks for, address and code, under the
  form's own label; the raw JSON line, the scheme and the timestamp a second expiry repeated are gone.
- When the phone's message cannot be typed at the Mac, the reason is said plainly — "the message box is
  not on screen at the Mac", "a menu or view at the Mac has the keyboard" — instead of naming the
  composer's prompt row and its box rule.
- On the phone, VoiceOver no longer reads an empty clause on a fleet row with nothing to show yet
  ("Idle, , …").
- On the phone, an empty fleet says "No agents running" once; the header no longer adds "No agents
  registered" above it.
- `codeconnect --help` says what each command does in plain words and lists `--version`; it no longer
  names tmux servers, the event log, plists or LaunchAgents.
- On a private network that uses Tailscale's address range (NetBird and others), the daemon no longer
  says `tailscale ip` timed out when Tailscale is simply not found or not up, and no longer offers
  `tailscale cert` for an address that is not Tailscale's: it says where a certificate of your own
  goes and how long it must still be valid.

## CodeConnect brings its own tmux

- A new Mac needs neither Homebrew nor tmux: CodeConnect installs its own tmux, built from
  pinned sources and signed like the rest of it.
- The installer asks once, on the terminal, before adding `~/.codeconnect/bin` to your
  `PATH`. It adds one marked block to your shell's startup file — delete the block to undo
  it — and remembers a no. `--path-yes` and `--path-no` answer without asking.
- `codeconnect update` installs CodeConnect's tmux with each release and repairs it if it is
  missing. A Mac updated by an older version gets it the first time a session starts.
- Sessions already running keep the tmux they started with until they end.
- What a first run can trip over now says what to do: with no daemon running, commands name
  `codeconnect daemon install`; a Mac without Claude Code, or with only npm's `codex` wrapper,
  is told how to install the one CodeConnect runs.
- `codeconnect claude` no longer loses what an agent printed when it ends before the
  terminal shows it — `--version`, `--help`, a mistyped flag, a startup error, or one that
  finishes during the "phone cannot reach this Mac" note — whether or not other sessions are
  running. Its output is shown, and the command exits 0 instead of "no session named cc-1".
- `codeconnect claude` with no terminal to show a session in — from a script, through a pipe, or
  over `ssh` without `-t` — runs the Claude Code it would have hosted directly, with Claude Code's
  own output and exit status, instead of starting a session it cannot show and leaving the agent
  running behind an error.
- The commands in `codeconnect --help` no longer act on an argument they do not take. `codeconnect daemon uninstall --help`
  uninstalled the daemon, `update --help` updated, `revoke <device> --dry-run` revoked and
  `token --help` printed the token; now each names what it takes and does nothing.
- On the phone, a session that ends normally reads "Session ended": no "Link detached" rows around
  the end, and no banner saying it can only be answered at the Mac.
- A session that ends just as its supervisor reconnects to the daemon is reported as ended, instead
  of staying live on the phone until the daemon next restarts.
- On the phone, a Claude turn stopped at the Mac — Esc, or No at a tool's prompt — ends there: it
  reads as the Mac's "Interrupted · What should Claude do instead?" row and the session as done,
  instead of Running until the next prompt.
- On the phone, a Claude session working on a prompt that draws no row of its own — a scheduled
  prompt, another session's message — reads Running from the moment it is handed over, not Done
  until Claude's first reply.
- On the phone, a Claude session where `/model` or `/login` was typed after a turn ended reads
  Done, as the Mac does, instead of Running until the next prompt; `/plan` and `/goal` with a
  request, which Claude answers, read Running.
- On the phone, a tool with a long name — an MCP server's `mcp__server__tool` — no longer blanks
  the command beside every other tool on the fleet and in the chat: its own name is shortened in
  the middle, and every row keeps room for its command.
- On the phone, a Claude turn that ends on an API error — a rate limit, an overloaded or failing
  server, an expired login — ends there, where the Mac draws its "done" line under the error, and
  the session reads as done instead of Running until the next prompt.
- On the phone, a prompt typed with pasted images that take it over 512 KiB shows under YOU, and
  the session reads Running while Claude works on it, instead of no row and Done. The phone is
  sent the prompt without its images; that holds while what is left fits in 512 KiB and the
  whole prompt, images included, is under 4 MiB.
- On the phone, VoiceOver reads an approval in the chat as the tool and the first line of its
  command — "Bash, git push --force origin main" — waiting or answered, instead of the tool name
  alone. A command whose lines end Windows-style (`\r\n`), or in another line break, is cut at its
  first line in the chat's approval and tool rows, the Deck bar and the fleet's line for a tool
  call, as one with ordinary line ends always was.
- On the phone, an agent's words on a decision draw a right-to-left override, the other bidi embeddings
  and isolates, the Arabic letter mark and NUL as �, as Claude Code's own screen does: the command,
  description and full input of an approval and of its tool row, a Codex card's reason, files, diff,
  working directory and "don't ask again" options, every string of a question, notices, the Mac's
  screen, and the project and folder a run is in, on the cards, the fleet and the Deck. An override
  made `git push origin <U+202E>niam ecrof--` read
  `git push origin --force main` under "Verified" on the fleet, the Deck, the chat and the decision
  card. What is sent, verified and answered is unchanged; the card says it is verified against the
  daemon's hash, and its command is headed Command.
- On the phone, the fleet's line for a run waiting on an approval shows and speaks the first line of its
  command, as the chat and the Deck bar do; VoiceOver used to read every line of it.
- On the phone, a skill or custom slash command shows under YOU as the command — `/simplify` and its
  arguments — instead of the markup Claude Code records it in, and the session reads Running while
  Claude works on it.
- On the phone, VoiceOver says how long something has waited as "waiting 1 minute", on the fleet, in the
  chat, on the Deck bar and on the wait clock, instead of "waiting 1 minute ago" or "waiting 1m"; an
  answer the Mac has not confirmed is "still waiting on the Mac, 4 seconds".
- On the phone, output whose lines end Windows-style (`\r\n`) no longer draws a blank line under every line.
- Two `codeconnect claude` started in the same instant — tabs a terminal restores together — both
  start, as `cc-1` and `cc-2`; one used to fail with "duplicate session".
- `codeconnect claude` and `codeconnect attach` never show, or type into, a session another
  terminal started in its place: when the session they meant has ended, a new one that tmux
  gave the same ids is left alone.
- A session that ends at once — the only one running — no longer leaves its background
  supervisor behind, logging every two seconds; and one still finishing after an uninstall
  no longer recreates `~/.codeconnect`.
- `codeconnect pair` makes no code a phone could never use: on an address where the daemon
  refuses every connection (a local network with neither a certificate nor
  `ws_allow_plaintext`) it says so and how to fix it, and on a Mac with neither Tailscale nor
  `ws_bind` it names both.
- `codeconnect daemon install`, `daemon restart` and `pair` say when `~/.codeconnect/config.json`
  cannot be read — a stray comma, say — and that the daemon is using its defaults, rather than
  leaving that to the daemon's log. A misspelled setting, or a `ws_bind` written with a port, is
  named the same way instead of being silently ignored. So is an `apns` block, which no setting
  ever read: a file holding one with `null` or an unexpected value in it used to fall back to
  every default, and now the rest of its settings apply.
- The phone rings only when you are away from the Mac. A notification — Claude or Codex, a
  finished turn, a wait, an approval or a question — waits while you are using the Mac, and
  rings once the Mac has had no keyboard or mouse input for two minutes, if it still matters
  then: nothing rings for a decision you answered, a run that moved on — a new prompt or a newer
  finished or waiting state included — or ended, or one you removed. A decision answered at the
  Mac does not ring when its screen, read as it would ring, shows the dialog gone and the input
  box back. Every approval rings on its own: the second and later approvals
  of one turn used to ring nothing. A background agent's question is still kept off the Mac for the
  phone after ten seconds without input; its notification, like every other, waits for two
  minutes.
- Codex approvals and finished Codex turns ring your phone. They used to ring no phone at all:
  the Mac sent a Codex notification only to a phone that had said it could show Codex, and no
  iPhone build ever said so. Every iPhone build since 1.1.0 shows Codex, so the Mac now rings
  every paired phone for Codex exactly as for Claude. A notification counts every decision waiting,
  Claude's and Codex's together, and the Mac sends a phone its notifications in the order they were
  counted, so a finished turn no longer replaces one that says a decision waits while that decision
  still waits. The one exception: a phone that pairs again while a notification is still on its way
  to it can receive that older one last.
- A project folder whose name holds a character that changes text direction (U+202E and its
  kin) appears in a notification's title with that character shown as a replacement mark, so the
  name cannot be drawn reordered.
- A tool call too large to send to the phone in one piece now shows there as too large; the
  stand-in the Mac sent named its marker in a spelling the phone does not read, so it drew as an
  empty tool row. A reply or a tool result that large still shows nothing on the phone.

## A plainer message box, and Claude's notes to itself stay its own

- The message box says "Ask anything", in a quieter grey, and the suggestion chips under it
  (Continue, Fix it, Run the tests, …) are gone.
- When a background agent or command finishes, the chat shows the line the Mac shows —
  `Agent "Audit the parser" finished · 4m 3s`, its dot coloured by how the task ended —
  instead of Claude Code's raw report under YOU.
- Lines Claude Code writes for itself, not for you, no longer appear as yours: another
  session's message, a scheduled prompt, Stop hook feedback, and the summary that continues
  a compacted conversation.
- iPhone only (1.1.6); the Mac needs no update.

## Chat history in pages, and a fleet that keeps up

- A chat opens on its newest 500 events, at launch and on every return to the app, however
  long the app was away. Reaching the top loads the 500 before them in place, without moving
  what you are reading. Open approvals and questions, the model and the mode stay right even
  when they are older than what the chat holds.
- At launch the fleet waits behind "Connecting to your Mac…" until it has caught up, and
  shows the saved list if the Mac cannot be reached. Coming back to the app updates the
  screen once, instead of stepping through everything that happened while it was away.
- Tapping a row opens its chat. Removing a session asks first. Ended sessions can be selected
  and removed together with one confirmation, and the Ended section folds away with Hide.
- The fleet scrolls at the largest text sizes, a row swiped open starts fresh after the link
  drops and returns, and a link that opens another chat opens that chat.
- The fleet does far less work: an idle fleet no longer redraws every row each second, a row
  redraws only when what it shows changes, and the fleet does nothing while a chat or the
  Deck covers it.
- Pages need a Mac with this update (CodeConnect 0.13.0, protocol minor 23); with an older
  Mac the phone (1.1.6) keeps "Load all".

## A phone answer goes only to the call it was for

An approval's Allow, Deny or "always allow" from the phone could reach a different Claude
prompt than the card's. Claude queues background agents' prompts at the Mac, and CodeConnect
typed the answer into whichever one was on screen, so a tap could run, deny or answer
another agent's command. Now every answer goes back only through the hook Claude holds for
that card's own call, and nothing is ever typed into a permission prompt.

- A main-conversation approval waits for the phone and the Mac together; whichever answers
  first wins. A background agent's waits for the phone only while you are away from the Mac,
  as its questions do, and appears at the Mac once you are back.
- Deny stops the main conversation's turn, as Escape does; a background agent's call is denied
  and the agent carries on. Deny with a reason sends your reason to the agent that asked,
  instead of typing it into the main conversation.
- "Allow always" is chosen at the Mac, where Claude's own dialog says exactly what it saves.
  The phone allows once; it no longer offers a standing permission, because the one it could
  send can differ from what the Mac's row would save.
- A card the phone cannot answer that way is shown read-only and says to answer at the Mac:
  one from a session started before this update, one Claude is showing at the Mac, or one whose
  wait has ended. An approval answered at the Mac closes on the phone once Claude has run or
  rejected it, and every open card closes when its session ends.
- A phone answer is recorded as sent to Claude, not as confirmed: Claude takes the first
  answer, the Mac's or the phone's, and may not use the phone's. Every phone shows "Sent to
  Claude from a phone", and the card closes at once.
- The phone (1.1.5) answers Claude approvals only from a Mac with this update (CodeConnect
  0.12.0); with an older Mac they are read-only. A phone that has not been updated can still
  allow and deny; anything else it sends is refused rather than typed.

## A cleaner session timeline

- A reply no longer sits under two empty lines, and the empty fragments Claude writes
  between a tool call and its reply no longer take up space on the timeline.
- "Claude is waiting for your input" is a quiet note rather than an amber warning, and it
  disappears once you send your next message; a finished session no longer turns back to
  running when it appears. The rows saying the session started and the
  link attached are gone from the top of the timeline; a session that starts again later,
  and a link that drops and comes back, are still shown. A later start says what it was:
  "Session started", "Session resumed" or "Conversation compacted" (a cleared conversation
  already says "Conversation cleared.", also after `/clear` with a name, `/new` or `/reset`).
- The "waiting 4s" clock on an approval or question is the same small size as every other
  age, with only the number in fixed-width type.
- At the largest text sizes, rows that stack their parts no longer carry an empty gap where
  a horizontal spacer used to be.
- A question Claude asks is one entry on the timeline: the tool row that repeated it above its
  card, with a meaningless "0ms", is gone.
- That entry reads as a question: "Question" and its words in ordinary type, no MEDIUM badge,
  **Answer** while you can answer it from the phone and **View** when only the Mac can. Once
  answered it says what was chosen ("Answered: Blue") and how long ago, in the same words the
  question itself uses ("Answered at the Mac", "Closed").
- The session's two clocks say what they count: "last event 53s ago" beside the title ("53s
  ago" at the largest text sizes), and "link 0s" in the toolbar pill.
- The session's folder is written in readable grey instead of dimmed. It is still the Mac's
  full path, cut at its start so the end that names the project shows.
- The message box on a Claude session says "Ask Claude to do anything", as a Codex session's
  names Codex.
- The diff button reads "± 0" when the session's folder has no changes at all, instead of
  the same bare "±" it shows before it has looked. New files that are not yet tracked are
  changes, so they never read as 0.
- The bar holding Submit, Allow or Deny now fills the sheet to its bottom edge: there is no
  darker band under it, and at the largest text sizes the question no longer shows through
  beneath it.
- A project's name on a decision or question is set in ordinary type, as it is everywhere else;
  only its folder path stays in fixed-width type.
- A question's sheet has one heading, "Question" (or "4 questions"), instead of "Decision"
  above "Claude has a question"; it names the run as the session does, says up front when an
  answer will take Face ID, and once answered states it once rather than three times. No empty
  band sits above a question that has no topic chip.
- A question you can only read (asked at the Mac, closed) shows its options without empty
  radio buttons, and no rule is drawn under the last option.
- Before you choose, the question says "Choose an answer to submit." quietly under its buttons,
  not as an amber warning between Submit and Decline, and the bar no longer jumps when you
  choose. A reason that stops both buttons is said once.
- While an answer is being sent, its choices can no longer be changed, so what the question shows
  is what was sent.
- Every dot and glyph in the left margin (the session's status dot, a card's dot, tool and notice
  icons, the bar beside your messages) is centred on one line, the one the fleet's dots use.
- A tool's command starts the same distance after its name on a timeline row as on an approval
  card or a fleet row.
- Your own messages line up: the words start under "YOU", with the bubble around them.
- On a question, the label over the Other and Notes fields starts at the same edge as the question
  and the field, not indented.
- The buttons pinned at the bottom of a decision, question or command sheet line up with the content
  above them.
- An approval's ending says only what is known: "Allowed from a phone" (any of your paired phones,
  not necessarily this one), "Allowed at the Mac", and "Closed at the Mac" when the prompt left the
  Mac without anyone being seen to answer it. It used to say "from this app", "at the keyboard",
  and once "at the keyboard at the keyboard". A Codex question answered from the phone says
  "Answered from a phone" for the same reason.

## Answer Claude's questions from the phone

When Claude asks you to choose (its `AskUserQuestion`), the phone now shows the question
itself instead of an approval with Allow and Deny: every question, its options and their
descriptions, multiple choice where Claude allows it, "Other" in your own words wherever
the Mac offers it, and the preview with a notes field where Claude offers one. Submit sends your answer to Claude as
if you had chosen at the Mac; Decline does what Escape does (stops the turn, or for a background agent's question
denies it and lets the agent carry on). The question stays on the Mac at the same time,
and whichever answers first wins. Nothing is typed into the Mac's dialog. A decline is
marked unconfirmed, as Claude does not say when it takes one.

Before, Allow on such a question typed keys that chose options you never picked: on a
question with several parts it picked the first answer of the first question, ticked a box
in the second, and left Claude waiting while the phone said "Approved". A phone that has
not been updated still shows the old card: its Deny declines a question waiting on the
phone, and nothing else it sends is typed into a question.

A question asked by a background agent is drawn by Claude only after CodeConnect lets it
go, so it waits for the phone only while you are away from the Mac: no keyboard or mouse
use anywhere on it in the last 10 seconds. Touch the keyboard or mouse and the question
appears at the Mac a moment later (0.08 to 0.15 s from the input, measured). Nothing
holds back what you type: keys typed as it appears are Claude's to handle, as when a
question pops up while you type, so a key arriving as the dialog first draws is dropped
and one a moment later answers it. If the daemon stops while such a question waits,
Claude asks it at the Mac.

A question whose text the Mac's dialog would show differently from what Claude wrote —
invisible characters, more than eight accents or joiners stacked on one letter, emoji with
a style selector — is answered at the Mac only; the phone says so. A preview the Mac does not
show, being longer than 2,000 UTF-16 units, is not checked, and the answer leaves it out,
as the Mac's does. Questions in scripts written
with combining marks, such as Hindi, Thai or Hebrew with points, and joined emoji are
answered from the phone. The phone's notification for a question says "Asking you a
question"; a push relay that does not know questions yet rings it as an approval.

A question now waits on the phone for as long as Claude waits for it. Sessions started
before this update keep the old two-minute window, after which the card says to answer at
the Mac.

## A second daemon no longer cuts the running one off

Starting `ccd` by hand while the daemon was already running used to delete the running
daemon's socket as the second one gave up. The daemon kept running but nothing could
reach it: sessions lost their link and the phone saw no new sessions until the daemon was
restarted. A second `ccd` now stops before it opens the database or the socket, saying
`another ccd is already running`, and the running daemon carries on as before.
Restarting after a crash works as it did.

## Ctrl+Z stops Claude and Codex as it does run directly

Ctrl+Z in `codeconnect claude`, `codeconnect codex` or `codeconnect attach` now stops
the agent: your shell prints its own `Stopped` line, and `fg` brings the agent back where
it was, with what you had typed. Claude used to print its "suspended" message and then
wait for ever, and Codex ignored the key. Codex stops whole, as it does run directly, so
a running turn pauses too, and a message or Stop from the phone meanwhile is refused at
once. Closing the tab, `exit` or `kill %1` while the agent is stopped ends the session,
as it ends a stopped job run directly. The phone's Terminal tab never keeps a stopped
agent held, since nobody can `fg` from it.

A message or Stop sent from the phone while Codex is stopped is refused with a sentence
saying Codex is paused at the Mac and continues after `fg` there, and the same message or
Stop sent again after `fg` goes through once.

A message or Stop from the phone that was refused before it reached Codex can now be
sent again from the phone: for example while the session was busy or switching thread,
or when the turn ended as you tapped. It used to be refused again for good, with "an
earlier attempt to say this was refused" for a message and "an earlier request to stop
that turn was refused" for a Stop. An answer from Codex that does not show whether it
took the message or Stop, such as an internal error inside Codex, is now reported as not
known rather than as a refusal, and is still never sent again.

## A long session no longer freezes while scrolling — iPhone app

Scrolling back down past a long expanded message or a long failed command could freeze
the session screen for good. The timeline is now a list that measures only the rows on
screen, and it no longer freezes; a 3000-event session opens as fast as before. The
newest message now also stays in view when the keyboard opens, the phone rotates or the
last row grows, while a reader who scrolled up, opened a message or output, or tapped
the status bar is left where they chose to be. Long-pressing a message offers Copy only.

## A Claude session's end reaches the phone within seconds

When the last session on CodeConnect's tmux server ended, or the server was stopped, a
Claude session's supervisor could not tell the session was gone: it kept running and the
phone showed the session live until the daemon's own sweep noticed. It now pins the
server its session runs on and reports the end within a few seconds.

## Ctrl+C while a session starts

A Ctrl+C pressed while `codeconnect codex` or `codeconnect claude` is still starting is
held until the terminal is attached and then reaches the agent as if typed there,
instead of ending `codeconnect` and leaving the session running unseen, or printing an
error. While it starts, a stuck launch can no longer be interrupted; it gives up on its
own after at most about a minute. Quitting Codex just after it has started a
conversation, before the launch finished, ends within about a second instead of waiting
a minute for `launch deadline expired`, and a launch whose Codex host exits before it is
ready (Ctrl+\ at start-up, a crash) fails in about a second, saying so.

## Codex starts faster

On Apple silicon, `codeconnect codex` checks the codex binary's identity with the CPU's
SHA-256 instructions, so each of the four checks in a launch takes about 0.1 s instead of
about 1 s.

`codeconnect codex` no longer locks the codex binary while it launches. Changing the
lock made macOS check codex over again before it next ran, which slowed launches and
sometimes your next plain `codex`, and a launch killed at the wrong moment left codex
locked so it could not update. The identity checks stay. Together, a hosted session
reaches its composer in about a second, down from about 7.5 s (about 3.5 s of that from
the faster checks). If an earlier version left
codex locked (`npm` or an installer fails with `Operation not permitted`), unlock it with:

```sh
chflags nouchg <the path named in the error>
```

The standalone installer keeps earlier releases, and the locked one may be one of them;
this unlocks every release it keeps:

```sh
find ~/.codex/packages/standalone -flags +uchg -exec chflags nouchg {} +
```

## Hosted sessions look like the agent run directly

`codeconnect claude`, `codeconnect codex` and `codeconnect attach` now show the session
through a tmux control-mode client built into `codeconnect`, instead of an ordinary tmux
client on the alternate screen.

- **Drawn as run directly.** Claude Code and Codex draw exactly as they do run
  directly — inline, not forced full screen — so terminals such as Warp frame them
  the same way. Your terminal's own scrollback, selection and mouse wheel work as
  usual.
- **Re-attaching repaints the session.** `codeconnect attach` paints the history and
  screen with their colours, the cursor and the title, then streams the session live.
- **Your environment.** Claude and Codex get the environment of the shell you launched
  them from — API keys, a virtualenv or direnv `PATH` — not the tmux server's. They do
  not see `TMUX`/`TMUX_PANE`, so Claude keeps true colour.
- **Codex exits the way it does run directly**, with its token usage and `codex resume
  <id>` or `Session ID: <id>`, not a reconnect command for a socket that is gone.
- Known limits: kitty keyboard mode is not detected, and a re-attached tab does not get
  back keyboard modes tmux does not track. A terminal that does not report its colours
  is answered black by tmux, so Codex draws its input band for a black background.

## Codex runs as it does natively

`codeconnect codex` now hosts whichever Codex you installed, launched the way you would
launch it yourself. See [`docs/codex.md`](docs/codex.md).

- **No version or schema gate.** The launch no longer compares Codex against recorded
  0.147/0.153 schemas, so a new Codex release is hosted the day it ships. The phone
  stays protected by the broker's fixed phone shapes, which refuse anything a release
  changes.
- **Your flags reach Codex.** The sandbox, the approval policy, profiles, `-c`
  overrides and feature flags are passed through instead of refused. CodeConnect no
  longer starts the terminal UI read-only or turns Codex's permissions tool off: Codex
  picks both from your config and the project's trust, exactly as when you run `codex`.
  A phone's turn runs under whatever the keyboard has set.
- **`--cd <dir>` works.** The directory becomes the session's folder — where Codex runs
  and where the session is listed. A relative path is read against the directory you
  ran the command from; a path that is not a directory stops the launch.
- **Flags work wherever you put them, including new ones.** A flag after the prompt
  still reaches Codex as a flag, and a flag CodeConnect does not know is passed on
  unchanged (write a value as `--flag=value`).
- **`--help` and `--version` are Codex's.** They run `codex` in your terminal and start
  no session.
- **`resume` and `fork` work.** `codeconnect codex resume --last`, `codeconnect codex
  resume <id>` and `codeconnect codex fork …` are hosted like a new session, and the
  phone follows the thread you picked. Quitting the picker with Ctrl+C ends quietly, as
  in Codex, instead of being reported as a failed launch.
- Still refused: `--remote`/`--remote-auth-token-env` (the terminal UI must talk
  through the broker) and every other subcommand.

## Deep links land on the decision — iPhone app

A tapped notification resolves to `codeconnect://session/<id>?request=<rid>`, whose
whole promise is that the reader lands on the decision, not on the timeline above
it. It landed on the timeline: the request id was spent the moment the session
opened, and the card is filed a beat later, when the history has been read — on
every launch, not only a slow one. The app now keeps the requested decision until
its card exists and opens it then, at reading size and at the largest accessibility
size alike. Proven in the render harness with the approval arriving both before and
after the link, and the decision-sheet scenario now reaches its sheet through the
link alone.

## Codex sessions — protocol minor 20

OpenAI's Codex CLI runs under CodeConnect and is drivable from the phone. Codex has
no hooks, so it is hosted differently from Claude Code — and the difference is the
whole of this entry. See [`docs/codex.md`](docs/codex.md).

- **`codeconnect codex` hosts a Codex session.** It runs the real `codex` binary in
  the same private tmux server, passing your arguments through, and puts a **broker**
  in front of Codex's own JSON-RPC app server. Arguments CodeConnect owns for the
  session — the working directory, the sandbox, the transport, a named profile, the
  approval controls, and every `codex` subcommand but the interactive TUI — are
  refused before anything is created, and the refusal names the setting and who owns
  it.
- **Approvals, with Codex's own options.** When Codex asks to run a command or write
  a file, the phone gets a card built from the request Codex actually sent: the
  command, the working directory and Codex's own reason, or the paths and the diff.
  The buttons are the option list on the wire for that request, never a guess — a
  card offering an option this build has no words for is not shown at all. The
  "don't ask again" button carries the exact token list Codex offered, read from the
  request rather than re-derived from the command text.
- **Stop a running turn.** Offered only when the daemon supports it, the session is
  a Codex session, and the Mac's control link says so. The outcome is named rather
  than assumed: stopped, already asked, refused with a sentence, or *not known* —
  and a stop is never retried for you.
- **Say something.** Up to 8,192 bytes from the phone. Idle, the words **start** a
  turn; busy, they **join** the turn already running — one turn started it, one turn
  ends it, and the reply names that same turn. `started` and `steered` are different
  news and the app renders them differently.
- **Four limits, measured rather than guessed.** Stop goes quiet after a reconnect
  on a turn that is running a command or editing a file — the reconnect cannot
  safely name the running turn, so Stop is refused until it ends or a new one
  starts. An approval answered at the Mac keyboard does not say *which* button was
  pressed, because Codex's resolution message carries only which request was
  answered. Stop ends the turn, not a shell the agent had already launched (measured
  on 0.153.4: the command finished about forty-five seconds later). And two sessions
  minted in the same millisecond by two processes can sort the wrong way round —
  about one in 2^80 per millisecond, closable only by a shared minting service that
  is not built.
- **The security boundary.** The broker listens on two separate sockets — one for
  the keyboard, one for the daemon — and which socket a message arrived on decides
  what it may do. It refuses by default: any method, and any *parameter*, not
  explicitly admitted for that socket is refused with a numeric code and never
  reaches Codex; four code-execution methods are refused on every socket, always.
  The phone's socket is the narrower one — it may not create or fork a thread, may
  not read Codex's account and model settings, and its turn message is exactly
  fourteen fields against the keyboard's twenty-four, so it cannot name a model, an
  effort, a service tier or a workspace. A refusal reaches the phone as a numeric
  code and a fixed sentence, never the upstream message.
- **No Codex version is pinned; the guarded surface is.** At every launch, before
  anything is created, CodeConnect checks the part of Codex it actually guards — the
  app-server methods the broker filters, and Codex's root subcommand and flag list —
  against what it was grounded on. Unchanged, the build is admitted whatever it
  calls itself. Moved, the launch is refused and the refusal names each thing that
  moved.
- **The `codex` binary is frozen for the length of a launch.** macOS cannot run a
  program by file descriptor, so the launcher sets the immutable flag on `codex`
  between hashing it and running it, and clears it once the session is past `exec`.
  A `SIGKILL` inside that window can leave the flag standing — which stops `npm` or
  an installer updating `codex` with `Operation not permitted` — so it is cleared
  twice over: the next `codeconnect codex` clears leftovers as its first act, and the
  daemon sweeps at startup and every five minutes, logging what it did.
- **Protocol.** `PROTOCOL_MINOR` is now 20 (major stays 1), across six additive
  steps. 15 opens the agent seam: `AgentKind`, `Capabilities.supported_agents`,
  `SessionSummary.agent`, `SessionSummary.codex_thread_id`, a separate
  `CodexResolution` envelope so Claude's `AnswerOutcome` stays byte-identical, an
  opaque `AnswerDecision::OptionId`, the composite wire-id codec, and the
  `Interrupt` operation — defined and refused. 16 lets the phone answer a Codex
  approval by writing the app server's own response. 17 honours `Interrupt`, makes
  every `InterruptResult` status reachable, and adds the `codex_interrupt`
  capability. 18 adds the `Compose` message, `ComposeResult`, and `codex_compose` —
  a stronger flag than its sibling, because a daemon below 18 decodes nothing and
  answers nothing. 19 adds `request_id` inside the `approval_resolved` payload,
  `turn_id` on the approval card's event envelope, and `SessionSummary.codex_link`.
  20 adds that field's fifth word, `bound_not_started`. All additive — an older app
  or daemon keeps working, and a client that does not know a `codex_link` word
  treats it as not actuatable, which loses the affordance and never correctness.
- **App.** Codex support went to TestFlight as 1.1.0 (72). That build is a live
  consumer of minor 19 and knows exactly four `codex_link` words, which is why the
  fifth cost a minor of its own rather than being folded into 19.

## Push gateway — protocol minor 14

Relay-backed push notifications, so an iPhone can be rung by a Mac that holds no
Apple push key of its own — the case for every App Store customer.

- **Relay-backed notifications are the default.** A daemon with no Apple push key
  now sends through CodeConnect's push relay, which builds a generic notification
  titled `CodeConnect` and forwards it to Apple. The relay receives only the APNs
  token and environment, an opaque token-bound credential, one of four fixed
  event kinds, a blocked-run count, and a test marker when applicable — never
  project names, session identifiers, commands, file paths, diffs, or
  conversation content. See the [privacy policy](site/privacy.md).
- **App Attest enrollment.** The iPhone proves it is a genuine copy of the app
  with Apple's App Attest to obtain the relay credential, which lives — with the
  App Attest key ID — in `ThisDeviceOnly` Keychain storage. App Attest runs for
  enrollment or re-enrollment after pairing — normally once per install, and
  again after a reset or credential recovery — never per push.
- **Direct-key override, unchanged.** A Mac configured with its own APNs key
  (`apns_key_path`, `apns_key_id`, `apns_team_id`, `apns_topic`) talks straight
  to Apple and keeps the project-labelled payload. This override always takes
  precedence over the relay.
- **Off.** `push_enabled: false` disables push entirely.
- **Protocol.** `PROTOCOL_MINOR` is now 14 (major stays 1): the `push_relay`
  capability, `register_push.relay_credential`, the `credential_invalid` test
  result, and `hello_ack.push_environment`. All additive — an older app or daemon
  keeps working, and a relay daemon advertises the legacy `push` capability as
  false on purpose so an older app never registers a credential-less token.
