# CodeConnect Support

CodeConnect lets you monitor and control the coding agents running on your own computer from your iPhone: approve permission prompts, watch live sessions and review diffs. Your sessions travel between the app and the daemon on your computer without passing through any server CodeConnect runs, and CodeConnect never sends them anywhere else, though the app’s cache of them is part of your iPhone’s backups; the one CodeConnect-operated service besides its website is a content-free push relay, described in the privacy policy. Your coding agents themselves send your conversation to the AI providers they use, such as Anthropic or OpenAI, as the privacy policy explains.

## Requirements

- For the iPhone app: iOS 17 or later. With the Mac app, an iPhone is optional.
- A Mac running macOS 26 or later for the Mac app, or macOS 13 or later to install from the terminal (Apple silicon or Intel; the released binaries are universal), or a Linux computer, x86_64 or arm64, with OpenSSL 3 (see “On Linux” below), with at least one supported agent already working in a terminal: [Claude Code](https://code.claude.com/docs/en/setup), Codex, Antigravity, OpenCode (1.18.31 or later, or 2.0.14 or later on 2.x), Oh My Pi (19.4.1 or later), Qwen Code (0.16.0 or later), Grok Build (1.0.42 or later, or 2.0.15 or later on 2.x), GitHub Copilot (1.0.88 or later) or Hermes (0.23.0 or later). However you installed them — their own installers, Homebrew, npm, bun, pnpm or mise — CodeConnect runs the ones your shell runs.
- A way for your iPhone to reach your computer. [Tailscale](https://tailscale.com/download) is one way, privately and from anywhere, and the one CodeConnect uses by default: install it on your iPhone and your computers, and sign in with the same account. Your local network works too, with a setting on the computer, but without Tailscale's encryption (see “Is Tailscale required?” below).

## Installing

On a Mac with macOS 26 or later, download the Mac app from [codeconnect.sh](https://codeconnect.sh) and open it. It installs CodeConnect and starts its background service. Its window lists the agents on your computers: click one to read its conversation, answer what it asks, reply to it and see what it has changed. To use your iPhone too, choose File › Add iPhone… in the app and scan the code it shows with the CodeConnect app on your iPhone.

### On Linux, and on a Mac older than macOS 26

Run this in a terminal:

```
curl -fsSL https://codeconnect.sh | sh
```

The installer downloads the latest release, verifies its signature before installing anything — the Developer ID signature on a Mac, CodeConnect's release key on Linux — and installs to `~/.codeconnect/bin`. It asks once before adding `~/.codeconnect/bin` to your `PATH`, as a marked block in your shell's startup file (two files for bash), which you can delete to undo. Then it asks “Set up CodeConnect now?” — Return means yes — and does, in order, whatever is still missing:

1. Connecting Tailscale. If Tailscale is not installed, it says how to install it and waits. On a Mac you then log in from Tailscale's icon in the menu bar; on Linux it runs `sudo tailscale up --qr`, whose QR code you scan with your phone, signed in to Tailscale. It waits until Tailscale is connected.
2. Starting CodeConnect's background service now and at login (at boot on Linux), restarting it on crash (`codeconnect daemon install`).
3. Pairing your iPhone: it shows a QR code to scan with the CodeConnect Remote app, then waits for Return (`codeconnect pair` makes a new one). On Linux, when your iPhone may already find this computer by itself (see below), it says so under the code.
4. Signing in Claude Code and Codex: each one that is installed but signed out runs its own sign-in. Ctrl-C skips one.

On a Mac it never uses sudo; on Linux it uses sudo only for `tailscale up --qr` and, where systemd refuses it to you, `loginctl enable-linger`. Tailscale is the default, not a requirement: to use your local network instead, answer `n` to that question and see “Is Tailscale required?” below. Stopped partway, the same command picks up where it left off. Then start an agent from the CodeConnect app: choose this computer, the project and the agent.

When an agent asks for permission, the prompt appears on your phone; answering it there has the same effect as answering at the computer.

### More computers

Once your iPhone uses one computer, every other computer signed in to the same Tailscale account appears on it by itself, with no code, as long as neither is a tagged device and the computer does not run Tailscale in userspace mode, as most containers do. A computer your iPhone reaches another way, such as one on another Tailscale account shared with yours or one on your local network, needs its own code: on a Mac with the app, choose File › Add iPhone… there; otherwise run `codeconnect pair` on it. Then scan the code with the app.

## On Linux

Run the same command as your own user, not as root. On a computer where you have only root, as is common in the cloud, first install and connect Tailscale as root (`curl -fsSL https://tailscale.com/install.sh | sh`, then `tailscale up --qr`; in a container, start `tailscaled` first, as “Tailscale in userspace mode” below shows), then create a user and run it as that user: `useradd -m -s /bin/bash dev && su - dev`. A shell reached with `su` has no systemd user manager, so there the daemon is started by hand, as under “Without systemd”.

- **Tailscale** is the default way your phone reaches the computer, as on a Mac. The installer runs `sudo tailscale up --qr`, so a computer with no screen signs in from your phone; where sudo cannot run it, the installer says what to run in a root shell and waits. In a container, where Tailscale usually runs in userspace mode, see [Tailscale in userspace mode](https://github.com/faisalmumtaz89/CodeConnect/blob/main/mac/README.md#tailscale-in-userspace-mode-containers-cloud-sandboxes).
- **With systemd**, the daemon is a systemd user unit, `~/.config/systemd/user/com.codeconnect.ccd.service`, that starts at boot and restarts after a crash; `codeconnect daemon status`, `restart` and `uninstall` work as on a Mac. It keeps running after you log out only while systemd's *linger* is on for your user: the installer turns it on, with `sudo loginctl enable-linger` where systemd refuses it to you. `codeconnect daemon uninstall` leaves linger on and says how to turn it off.
- **Without systemd** — most containers and cloud sandboxes, Alpine and other OpenRC systems, and a shell reached with `su` or `sudo -u` — the installer starts the daemon itself and prints the line that starts it again. Nothing restarts it if it stops or the computer restarts, and neither `codeconnect daemon restart` nor `codeconnect update` restarts it: stop it (`codeconnect daemon status` shows its pid) and run that line again. `codeconnect daemon restart` prints the same line. `codeconnect daemon uninstall` needs systemd too: to uninstall, stop the daemon the same way instead.

## Sandboxes

A sandbox is a cloud computer for one session, run by E2B, Daytona or Vercel Sandbox in your own account with it and paid for with your own key. Claude Code and Codex are the agents that run in one; a row for any other agent reads “Not with <agent> yet”. Start a session in one from the computer menu of New Session on the Mac, or from Place on the iPhone, or move a running session into one from its menu. When you start one, CodeConnect asks where the agent should run. The [privacy policy](https://codeconnect.sh/privacy) says what a provider receives and keeps, and [SECURITY.md](https://github.com/faisalmumtaz89/CodeConnect/blob/main/SECURITY.md) what its boundaries are.

- **Add a provider.** On the Mac, choose CodeConnect › Settings, open Integrations and click Add Key beside the provider under Sandboxes; on the iPhone, open Settings › Integrations. Make the key where the sheet's step says: E2B Console › API keys; Daytona's Dashboard › API Keys, with a name and an expiry and Sandboxes and Snapshots ticked (write and delete); or Vercel's Account Settings › Tokens, scoped to your team, not Full Account, with All Projects and an expiry. Paste it, and set a monthly cap in vCPU-hours: it starts at 500, an empty cap means none, and a provider added on the iPhone starts at 500, which Change Cap changes on a Mac. The provider checks the key before CodeConnect keeps it. The first provider you add is the Default, the one Move to a sandbox uses and Start lists first; click another to make it the Default. For Vercel, Add also makes a project called `codeconnect` in your team. The keys, caps and the Default sync between your Macs and your iPhone through iCloud Keychain, so use one Apple Account with iCloud Keychain on. The provider bills your own account: Usage and Billing in the provider's menu opens its page.
- **A provider refuses the key.** Add and Replace Key show the provider's own words under the field and keep nothing. Check that the key is the right kind, as the step says (Vercel refuses a token that does not carry exactly one team), that it has not expired or been deleted, and that it is for the account you mean. A key that expires or is revoked after you added it makes a start or a move fail in the provider's words; make a new key and choose Replace Key in the provider's menu, on the Mac or the iPhone. Nothing is lost: the sandbox is still in the provider's account.
- **Where the agent runs.** In the sandbox, it uses the account you added in Settings › Accounts and goes on working while your computers sleep. A Claude account asks for your approval once a year before it can be used in sandboxes. Codex needs the session's computer on, with CodeConnect open on it or on another device, at least once every ten days. On one of your connected computers, it uses the sign-in, MCP servers and hooks it has there, and its commands and file changes happen in the sandbox; keep that computer awake while it works. The session starts in Full Access, like every session in a sandbox, so the agent also uses your own MCP servers there without asking; switch its mode in the session to be asked. In Ask before edits, Claude asks before every command, even one that only reads. That needs Claude Code 2.1.356 or Codex 0.179.0 or later. Edit Message works again once the session has moved to its computer, and the agent cannot start other CodeConnect sessions. Settings › Integrations › Where agents run sets the answer for every start. A session you move into a sandbox runs its agent there.
- **Daytona says it can't notify you.** A sandbox sends its notifications through CodeConnect's push relay, and Daytona accounts below Tier 3 limit which hosts a sandbox can reach, and the relay's, `codeconnect-push-relay.onrender.com`, is not among them. The session still works; open the app to see what it needs. Notifications start once the account reaches Tier 3 or Daytona allows that host. E2B and Vercel sandboxes are not affected.
- **Clear sandboxes from the provider's console.** CodeConnect names each sandbox `cc-`, or `ccw-` when its agent runs on a computer, and the session's id, so they are easy to pick out in E2B's Console, Daytona's Dashboard or Vercel's dashboard. Moving a session to its computer brings its work home first and then deletes its sandbox. Removing the session, from its menu, deletes the sandbox with the work that has not come home, after asking; so does deleting the sandbox in the console, so move the session home first to keep that work. Remove, beside a provider in Settings › Integrations, waits while the provider still holds sandboxes for sessions, paused ones included, and reads how many (“2 sessions are on E2B”); once the console shows none, it is offered. Remove only makes your devices forget the key and the cap: delete the key in the provider's console as well.

## Updating

Every computer keeps itself on the newest version. With the Mac app, the app downloads a new version by itself about once a day, and a card at the foot of the session list offers Restart; quitting installs it too, and CodeConnect › Check for Updates… checks now. The new app updates CodeConnect when it opens.

Each computer whose daemon runs as its service (launchd on a Mac, systemd on Linux) also runs `codeconnect update` by itself once a day, and as soon as a newer CodeConnect connects to it, so a computer whose app is closed or that has no app moves too. `codeconnect update` downloads the latest release, verifies its signature the same way the installer does, and replaces all of CodeConnect’s binaries in one step, so a computer that loses power mid-update comes back with the complete old set or the complete new one, never a mixture. A running daemon restarts onto the new binaries by itself once no terminal is open and no session is starting, and sessions keep running through it. `codeconnect --version` always tells you exactly what is installed, down to the commit it was built from.

The iPhone app updates from the App Store. When a computer runs a different version of CodeConnect from the app, the Mac app shows it as Updating while the two move to the same version, and reconnects on its own; the iPhone app says Different version, keeps asking, and if the iPhone’s is the older one, update it from the App Store. This page describes CodeConnect 0.19.87 and its Mac app, installer 1.7.25 and the iPhone app 1.1.62.

## Uninstalling

1. On a Mac with the Mac app, quit the app and move it to the Trash, then delete `~/Library/Application Support/CodeConnect`, where it keeps a copy of what your agents did.
2. `~/.codeconnect/bin/codeconnect daemon uninstall` — stops the daemon and removes its LaunchAgent.
3. Delete `~/.codeconnect`: it holds the binaries, your session history, pairing tokens, TLS material and the sign-ins of any accounts you added.
4. If you let the installer add CodeConnect to your `PATH`, delete each block between `# >>> codeconnect >>>` and `# <<< codeconnect <<<` in your shell's startup files (`~/.zshrc` for zsh; `~/.bashrc` and your login file, such as `~/.profile`, for bash). If nothing else is left in a file, you can delete it. With the Mac app, if you clicked Set up, delete the line under `# Added by CodeConnect: its command line tools.` in `~/.zprofile`, and that comment.
5. Delete the app from your iPhone.

## Troubleshooting

- **`codeconnect: command not found`** — `~/.codeconnect/bin` is not on your `PATH`. Open a new terminal if you let the installer add it; otherwise, for the current terminal: `export PATH="$HOME/.codeconnect/bin:$PATH"`. To add it for good, rerun the installer as `curl -fsSL https://codeconnect.sh | sh -s -- --path-yes`, or add that line to your shell's startup file yourself. With the Mac app, choose CodeConnect › Set Up CodeConnect… and click Set up beside “Use CodeConnect from Terminal”.
- **Phone shows “Offline”, “link stale” or no sessions** — confirm the Mac and phone can reach each other (Tailscale, or your own private network, connected on both), and that the daemon is running: with the Mac app, choose CodeConnect › Set Up CodeConnect…, which starts it again if it isn't running; its Background service row then says Running, or what went wrong. Otherwise run `codeconnect daemon status`.
- **The Mac app says “CodeConnect couldn't set up its background service.”** Choose Try Again, beside Done. If it says the same again, open an issue, as under Contact below.
- **Set Up CodeConnect shows a warning beside every agent**, with the reason under each: none of them can start, and you need one. While another agent can start, an agent that isn't installed is shown in grey, since you need only the agents you use. To use one, install it so that it starts in a new Terminal window, where the app looks for it, then choose Try Again.
- **`codeconnect pair` says a paired phone could never reach the daemon** — the message says why. Most often the daemon found no Tailscale address and no `ws_bind` is set: Tailscale is not set up or not connected on this computer. Set up or connect Tailscale, or set `ws_bind` as below, then run `codeconnect daemon restart` (on Linux without systemd, restart it as “On Linux” says) and `codeconnect pair` again.
- **`codeconnect pair` says no phone can pair with this daemon** — the daemon refuses every connection on the address it is bound to. The message says why and what to change; then run `codeconnect daemon restart` (on Linux without systemd, restart it as “On Linux” says).
- **A computer doesn't appear on my iPhone**: it appears by itself only when it is signed in to the same Tailscale account as a computer your iPhone already uses, neither is a tagged device, and it does not run Tailscale in userspace mode. Otherwise, show its code and scan it with the app: on a Mac with the app, choose File › Add iPhone… there; otherwise run `codeconnect pair` on it.
- **Pairing QR won't scan** — each code works once and expires after five minutes. On a Mac with the app, choose File › Add iPhone… to show a new code; otherwise run `codeconnect pair` again. To type it instead, before any computer is paired, tap “Enter the address and code instead” under “Scan pairing code” (“Pair by hand” on a device with no camera); later, Add a computer offers “Pair by hand” only when the camera can't be used. Then type the address and code shown with it.
- **Notifications not arriving** — they start at your own daemon (sent to Apple directly, or through CodeConnect's push relay), so it must be running, and the app must be allowed notifications in iOS Settings.
- **`codeconnect update` says another update or installation is already running**: an update and the installer hold the same lock, and two can’t run at once; rerun after a moment.
- **Revoke a lost device** — on each computer it uses: on a Mac with the app, choose CodeConnect › Settings…, open Computers and click Block beside it under Can reach this Mac; otherwise `codeconnect devices` lists them and `codeconnect revoke <device>` cuts one off. Either way that computer cuts it off immediately, including open connections, along with every other device it recognized through Tailscale as the same phone or computer. A revoked device stays out, even on your own Tailscale account, until you let it back in, with no new code: click Allow Again in the app, or run `codeconnect unblock <device>`. Pairing it again with a code also lets it in.
- **Use another Claude Code or Codex account**: on a Mac with the app, choose CodeConnect › Settings… and open Accounts. To add one, click Add Account… under Claude Code or Codex and sign in in your browser; then click the account to use. New sessions use it at once. An open session moves to it when you next send it a message, going on with the same conversation and looking just as it did. A session that is still busy sends that message on its current account and moves at a later one. A command a session started in the background outside its agent, such as with `&`, stops when it moves. Sessions open since before CodeConnect 0.19.28 keep their account until their agent's process stops.
- **Add a Grok Build account**: Grok Build 1 signs in with your xAI account, for a SuperGrok plan; Grok Build 2 signs in with your Cursor account, for a Cursor or Grok Build plan. The `grok` your shell runs decides which: `grok update --channel unified` moves it to Grok Build 2, and `grok update --legacy-stable` back to Grok Build 1. An account works only while the Grok Build it signed in with is the one installed.

## Frequently asked

**Does my code ever leave my devices?**  
Not to any server of ours. The exception you choose is a sandbox: a session you start or move into one sends its code, uncommitted changes included, and, unless its agent runs on one of your computers, its conversation to the provider's sandbox in your own account, which keeps them until the sandbox is deleted; the privacy policy lists what it receives and keeps. Sessions travel directly from your Mac to your phone and never touch a CodeConnect server, though the app's cache of recent session activity is part of your iPhone's backups, iCloud Backup included when it is on. Push notifications pass through Apple and, unless your daemon holds its own Apple push key, through CodeConnect's push relay first, which receives only a fixed handful of content-free fields. Dictation goes to Apple's speech recognition when your language can't be handled on the iPhone itself. Both are described exactly in the [privacy policy](https://codeconnect.sh/privacy). Your coding agent is different: to do its work, it sends your conversation, including the code in it, to the AI provider it uses, normally Anthropic for Claude Code and OpenAI for Codex, under that provider's own terms.

**Is Tailscale required?**  
No, but it is the default: out of the box the daemon listens on your computer's Tailscale address, so with your iPhone and your computer signed in to the same Tailscale account there is nothing to configure. On your local network:

1. Find the computer's address on that network — on a Mac, for Wi-Fi, `ipconfig getifaddr en0` (`en1` on a Mac with an Ethernet port); on Linux, `ip -4 addr`.
2. Put it in `~/.codeconnect/config.json` as `ws_bind`, with `ws_allow_plaintext`: CodeConnect then encrypts nothing on that connection.

   ```
   { "ws_bind": "192.168.1.20", "ws_allow_plaintext": true }
   ```

3. Run `codeconnect daemon restart` — or `codeconnect daemon install` if the daemon is not running yet; on Linux without systemd, start or restart it as “On Linux” says. Then show a new code: File › Add iPhone… in the Mac app; on Linux, or a Mac without the app, `codeconnect pair`.

For encryption, use Tailscale.

Every key is described in the [configuration reference](https://github.com/faisalmumtaz89/CodeConnect/blob/main/mac/README.md#configuration--codeconnectconfigjson).

**Which coding agents are supported?**  
Claude Code, Codex, Antigravity, OpenCode, Oh My Pi, Qwen Code, Grok Build, GitHub Copilot and Hermes, in the Mac app as on the iPhone. For Claude Code: the fleet, approvals, questions and diffs. For the others: the fleet, approvals, stopping a turn and saying something. Claude Code and Codex can also go back to an earlier message: edit it and send it again. Only Claude Code and Codex run in a sandbox.

**Can I edit a message I already sent?**  
Yes, in a Claude Code or Codex session: choose Edit Message from the message’s menu on the Mac, or touch and hold it on the iPhone, change the words and press Send. The conversation goes back to before that message, the agent answers the edited one, and every device shows “Conversation rewound” where it was cut. If Claude Code offers to restore files, choose “Conversation only” to keep them as they are. Files you attached to the message stay with it. You can’t edit while the agent is working or a card is waiting for your answer, nor a message sent before this version of CodeConnect. It works in sessions CodeConnect started, whether or not they are running. The computer and the app both need this version; with an older one, Edit doesn’t appear.

**Does every agent ask before it runs a command?**  
What asks depends on the agent, and CodeConnect shows you every request. OpenCode asks before every command and every edit, even if an `opencode.json` in your project allows them; the project's other OpenCode settings still apply. Your own OpenCode settings in `~/.config/opencode` are not used: each OpenCode account keeps its settings, sign-in and data in its own folder, and nothing is written to your own OpenCode folders. Oh My Pi and Grok Build ask before every command and every edit. Qwen Code and GitHub Copilot ask before editing a file or running a command that writes, and if you refuse, nothing is written; commands that only read, such as listing a folder, run without asking. Qwen Code starts in its default mode, which asks, even if yours is set to auto. Hermes runs commands without asking, even one that makes an edit you refused, and both apps warn you wherever you choose it.

**What exactly is installed on my Mac?**  
CodeConnect’s binaries in `~/.codeconnect/bin`, `codeconnect` and `ccd` among them, with their licence notices, plus state under `~/.codeconnect`. With the Mac app, there is also the app itself, which carries these files and copies them into `~/.codeconnect/bin`, and its copy of what your agents did, in `~/Library/Application Support/CodeConnect`. Every binary is Developer ID–signed, and `codeconnect --version` reports its exact version and build commit.

## Contact

Questions, bugs, feature requests: open an issue at [github.com/faisalmumtaz89/CodeConnect/issues](https://github.com/faisalmumtaz89/CodeConnect/issues).

Please include the app's version (in the iPhone's Settings app: General → iPhone Storage → CodeConnect; in the Mac app: CodeConnect › About CodeConnect), the output of `codeconnect --version` and, for connection issues, the output of `codeconnect daemon status`.

For security problems, please don't open a public issue — use [GitHub's private vulnerability reporting](https://github.com/faisalmumtaz89/CodeConnect/security) on the repository instead.
