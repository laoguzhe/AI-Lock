<p align="center"><img src="icon.png" alt="AI Lock icon" width="128"></p>

<h1 align="center">AI Lock</h1>

<p align="center">Keeps watch over the AI tools on your Mac, and asks you before they touch keys, startup items or send files out.</p>

<p align="center"><a href="README.md">简体中文</a> | <a href="README_EN.md">English</a></p>

<p align="center"><a href="https://github.com/laoguzhe/AI-Lock/releases/latest/download/AILock.dmg"><b>Download the latest DMG</b></a> · <a href="https://github.com/laoguzhe/AI-Lock/releases">All releases</a> · Free · macOS 14 or later · Apple Silicon only</p>

<p align="center"><img src="screenshots/en/ask-prompt.png" alt="Prompt: Claude Code wants to access your SSH keys, with Block, Allow and Always Allow" width="460"></p>

AI tools such as Claude Code, Codex and Cursor can read files, run commands and go online on your Mac. AI Lock is a native macOS app that watches them through a system-level Endpoint Security extension:

- **Asks first.** When an AI tries to read SSH keys or cloud credentials, write to startup items, escalate with sudo, or send files to another machine with a command, AI Lock pauses it and lets you block or allow.
- **Readable records.** See which files each AI read or changed, which commands it ran, and which actions it didn't report itself, in plain language.
- **Watches the network.** See where each program connects and how much it sends. If a program started by an AI suddenly uploads a lot, it is paused and you are asked.
- **Checks AI tool settings.** Points out risky settings such as skipped confirmations, plug-ins with too much access and keys stored in plain text.

It also comes with network diagnostics, a quick action bar, Dock Lock and a menu bar organizer. Records stay on your Mac and are never uploaded.

> Interested in permanent memory that works across AI models? Take a look at my other project, [DAOSHI](https://daoshi.me).

## Install

1. [Download the DMG](https://github.com/laoguzhe/AI-Lock/releases/latest/download/AILock.dmg), open it, drag `AILock.app` to Applications, then launch it.
2. The audit extension installs itself on first launch. Approve it in System Settings when macOS asks.
3. Turn on AI Lock Audit Extension under System Settings › Privacy & Security › Full Disk Access.

Monitoring then starts by itself. To be protected from the moment you log in, turn on Launch at Login in General Settings. The app checks for updates at launch and installs one only after you confirm.

For a full record of the files an AI reads and the commands it runs, connect your AI tools too: the popover and the AI Behavior page list tools that aren't connected yet. Click Set Up, then restart that tool. This only records and never blocks, and the original settings are backed up first. Claude Code, Codex, Cursor, Windsurf, Gemini CLI and OpenCode are supported.

## Menu bar popover

<p align="center"><img src="screenshots/en/menubar-popover.png" alt="Menu bar popover with blocked, not blocked and upload risk counts, today's AI behavior, feature shortcuts and resource usage" width="380"></p>

Click the AI Lock icon in the menu bar to see today at a glance:

- **The verdict comes first:** how many high-risk actions were blocked or not blocked, and how many upload risks there were, with the matching records below. Click one to see its details.
- **AI Behavior:** how many files were read, edited and deleted, how many commands were run, and how often software was installed, plug-ins were used, web pages were visited and files were downloaded or uploaded. Click a category for its log.
- **Features and resources:** the status of AI Activity and Network Activity, plus CPU, memory, disk and network speed.

## AI Activity

![AI Activity overview with status banner, today's counts, 7-day trend, risk types and counts per AI tool](screenshots/en/ai-activity.png)

From top to bottom, the overview shows today's verdict, counts, the 7-day trend, risk types, each AI tool and the latest risky actions. Every risky action says which AI did what, what it could lead to, a safer way to do it, and whether it was blocked, allowed or only logged. If protection isn't running, a button in the banner fixes it.

If an AI reads keys or credentials and, within 2 minutes, runs an upload command or reaches an address it has never used before, the record is raised to high risk and you are notified.

### Ask, block or just log

Protection applies only to AI tools and the commands they start. Other programs are unaffected. Switch modes with Settings at the top right of AI Activity:

| Mode | What happens |
| --- | --- |
| **Ask Me** (default) | Pauses the action and asks in the top-right corner of the screen. Your answer can hold just once, for this run (the default) or for an hour, or you can choose Always Allow. |
| **Auto-Block** | Blocks without asking. |
| **Log Only** | Neither asks nor blocks; only logs. |
| **Off** | Neither asks nor blocks; risky actions only appear in the records. |

macOS sets a deadline for each prompt, usually a little over ten seconds. **If you don't answer in time, the action is allowed by default** and listed on the overview for you to check. For stricter protection, change the setting to block instead.

<p align="center"><img src="screenshots/en/ai-protection.png" alt="AI Activity Settings with protection mode, what happens without an answer, always-allowed actions and advanced options" width="620"></p>

These locations and actions are protected by default:

| Category | What's covered |
| --- | --- |
| Keys and credentials | The SSH key folder; AWS / Azure / GCloud credentials; `.git-credentials` and `.netrc`; key agent sockets (ssh-agent / gpg-agent / 1Password) |
| Startup and configuration (writes only) | Startup item folders; `.zshrc`, `.bash_profile`, `.gitconfig` and similar; the settings and MCP configuration of AI tools |
| Admin rights | `sudo`, `su`, `dscl`, `sysadminctl` and similar |
| Files leaving | Sending files to another machine with curl, wget, scp, sftp, rsync, rclone or nc |

GPG keys, Docker / Kubernetes credentials, the Docker socket, package manager tokens, keychain commands, system configuration and automation commands, and preventing AI from quitting or tampering with AI Lock are off by default. Turn them on under Settings › Advanced Options › Protection Scope.

<details>
<summary>More about protection</summary>

- `git push` started by an AI still works: SSH keys are left to the system's own ssh, ssh-add and ssh-keygen, and the key agent to the system's own ssh. When ssh is told to read another configuration file with `-F`, its key reads are blocked or asked about too.
- Renaming or cloning a protected folder, or any folder above it (such as `~/.config` or your home folder), is handled the same way, so the whole folder can't be moved or copied to get around protection.
- An AI tool saving its own settings is not affected. What is stopped is a command run by the AI rewriting them.
- Downloads and requests to this Mac don't count as files leaving.
- Once an AI has run a program it just downloaded, earlier This Run, 1 Hour and Always Allow answers no longer count for it, and you are asked again.
- Choosing a milder mode, turning a category off, adding an exception or clicking Always Allow needs Touch ID or your login password, so an AI can't click through on your behalf.
- Actions you always allow are listed under Always Allowed in the settings. You can switch any of them back to asking.
- Protection settings and the Always Allowed list are signed with a key in your login keychain. If another program rewrites them, AI Lock resets them to the defaults at the next launch and tells you.

</details>

### What the AI actually did

![AI Behavior grouped by instruction, with what each AI reported compared against what the system saw](screenshots/en/ai-behavior.png)

Click All Records to open AI Behavior. Look at today, yesterday or the last 7 days, filter by category or AI tool, or search.

- **Group by Instruction** puts each action under the instruction you gave at the time: you asked for X, and this is what it did. Claude Code only for now.
- **Reconciliation** compares what the AI reported with the sensitive actions the system saw, and marks anything it left out. For example, you asked it to install dependencies and an install script also read `.npmrc`.

Four more tabs are there for deeper digging: File Events, Running Processes, Security Timeline, and Apps & Network.

### Running AI and setup check

<p align="center"><img src="screenshots/en/ai-tools.png" alt="Claude Code expanded to show the programs it started and the findings of its setup check" width="720"></p>

Expand a tool under Running AI on the overview to see which programs it started, what they use, and its **setup check**:

- every confirmation skipped, approvals or the sandbox turned off, or risky commands allowed without confirmation;
- plug-ins that a project brings being turned on automatically, and plug-ins that are new, can reach your whole home folder, aren't encrypted or download their latest version on every start;
- keys stored in plain text, old backups included (it names the file, never the key);
- hooks you added, and requests sent to an unofficial address.

The check covers Claude Code, Codex, Cursor, Gemini CLI, Windsurf, OpenCode and the Claude desktop app.

You are notified when programs an AI started keep running after the AI quits, or when one stays above 80% CPU for 2 minutes. You can end them from the notification.

<details>
<summary>What is recorded, and its limits (technical details)</summary>

- **Process attribution:** the audit extension tracks process launches live, so shells, scripts and commands started by an AI join one AI process tree. When name rules don't match, it falls back to the environment variable names AI tools set for their child processes. Commands you type in an AI app's built-in terminal count as that AI's too.
- **File Events:**
  - keeps sensitive-path access system-wide, plus file changes by AI process trees; an AI's reads of ordinary files are not recorded here;
  - covers open, create, write, close, delete, move, clone, copy, hard link, exchange data and truncate;
  - an open event doesn't prove the content was read or that the file was sent anywhere.
- **AI Behavior:**
  - file reads and edits, commands, web visits and plug-ins come from the AI tools' own hooks; uploads and downloads are also picked up by the audit extension, so they show even for tools that aren't connected;
  - only paths, commands and URLs are kept, never file contents or tool output, for 8 days;
  - instructions are read from Claude Code's session logs and shown only on this Mac, with secrets masked;
  - you are notified when a connected hook is removed.
- **Security Timeline:**
  - records system-wide security events such as logins, screen locks, authentication, SSH logins, screen sharing, sudo, startup items, profiles, account changes, volume mounts and XProtect;
  - includes Gatekeeper overrides from macOS 15 and privacy permission changes from macOS 15.4;
  - not limited to AI, metadata only, kept for 7 days.
- **Running Processes:** lists only AI process trees and unsigned or ad-hoc signed programs, sampled every 5 seconds. Use Activity Monitor for ordinary processes.
- **Tamper-evident records:** every record is signed with a keychain key. If another program rewrites, deletes or adds records, you are told at the next launch.

See the [extension notes](extensions/README.md) (in Chinese) for implementation and limitations.

</details>

## Network Activity

![Network Activity with one row per program, marking programs started by AI and large uploads](screenshots/en/network-activity.png)

AI Lock records every program's network use in the background, one row per program. Open a row to see every address it reached. You can search, filter, export CSV, end a program that is online, and pause or clear recording. For connections through a local proxy such as Clash Verge or mihomo, it shows the real destination where it can.

- **Large uploads by AI ask first.** When a program started by an AI sends 20 MB within 60 seconds, it is paused (apps excepted) and you choose to block or allow. Blocking ends the program; data already sent can't be recalled.
- **New addresses.** When a program started by an AI reaches an internet address for the first time, it is marked and you are notified.
- **Upload analysis.** A program's details show which files an upload may have involved.

<p align="center"><img src="screenshots/en/upload-analysis.png" alt="Upload analysis: curl, started by Codex, uploaded 46 MB and its command named build.zip" width="620"></p>

Upload analysis shows the files named in the upload command first. Without a command, it lists up to five files the same AI process opened in the 60 seconds before the alert. These are clues, not proof that a file was sent. It doesn't read file contents, chat text or network request bodies.

<details>
<summary>How it counts, and its limits (technical details)</summary>

- With the audit extension, system-wide connections are read every 5 seconds with system privileges; otherwise lsof is used every 15 seconds. Very short connections can be missed, but their traffic is measured with nettop and still counts toward the totals.
- An app's helper processes count as the app. Each address is listed once with a connection count. Records are kept for 7 days.
- If an upload prompt isn't answered within a minute, the program is resumed or ended, following the same timeout setting as other prompts.
- Large Uploads Today counts only today's alerts. A new one is possible after traffic drops below the threshold. Large uploads by other programs are marked without a prompt.
- Transfers between programs on this Mac aren't uploads, and suspected duplicates relayed through a proxy are left out of today's count. Proxy detection and traffic sampling can miss transfers.

</details>

### Network Diagnostics

![Network Diagnostics with regional latency map, speed test, DNS, latency and loss, route path and local configuration](screenshots/en/network-diagnostics.png)

Open it from the top right of Network Activity. One run covers speed, regional latency (mainly mainland China), DNS, packet loss and jitter, routes, TCP ports, IPv6 and local network settings. You can copy or export the report.

<details>
<summary>External services used by diagnostics</summary>

- **Speed test:** uses macOS `networkQuality` first. Without a valid result it tries backup nodes, downloading at most 4 MiB and uploading 2 MiB of test data per node. Your files are never uploaded. Some backup nodes use unencrypted HTTP.
- **Node catalog:** at launch, the app updates China Telecom, Unicom and Mobile nodes from public GitHub CSV files. If that fails, it keeps the last catalog and the built-in nodes.
- **Public IP:** diagnostics get your public IP from public lookup services and send it to ipwho.is to estimate its location.
- CDNs and VPNs can change a node's apparent location, and a probe without a response doesn't always mean a network fault.

</details>

## Quick action bar

<p align="center"><img src="screenshots/en/quick-search.png" alt="Quick action bar showing Network Activity and Network Diagnostics for the query “network”" width="560"></p>

Double-press ⌘ in any app to search apps, files, folders and AI Lock pages. Enter a URL to open it in the browser, or `> command` to run it in Terminal. Ordinary search text is never executed. You can record your own shortcut under General Settings › Quick Search.

## Quick tools

- **Dock Lock:** on multi-display setups, keeps the Dock on the display you choose instead of following the pointer.
- **Menu Bar Organizer:** folds less-used menu bar icons to the left of an arrow until you need them. Not supported on macOS 27 yet.

| Dock Lock | Menu Bar Organizer |
| --- | --- |
| ![Dock Lock settings](screenshots/en/docklock.png) | ![Menu Bar Organizer settings](screenshots/en/menu-bar.png) |

<details>
<summary>Adjust Dock Lock from the command line</summary>

```bash
defaults write com.laogu.ailock edgeMargin -float 6.5
defaults write com.laogu.ailock autoSnap -bool true
defaults write com.laogu.ailock targetDisplay -string builtin # builtin | main | display ID
```

Settings normally reload within a few seconds.

</details>

## General settings

![General Settings with appearance, quick search, menu bar metrics, launch at login and alert thresholds](screenshots/en/settings.png)

Theme, text size, Chinese or English, the quick search shortcut, menu bar readings and launch at login are all here. Further down, alert thresholds cover CPU, memory, disk, network, battery and temperature. Camera and microphone reminders are off by default. Click the version number at the bottom right to check for updates.

## Permissions and privacy

| Permission | Used for |
| --- | --- |
| Audit extension + Full Disk Access | Required. AI Activity, blocking and system-wide network records depend on it |
| Accessibility | Dock Lock and some global shortcuts |
| Input Monitoring | Opening the quick action bar with its shortcut from other apps |
| Full Disk Access (main app) | Optional. Widens file search |

- All records stay on your Mac and are never uploaded. You can delete them from the relevant pages.
- At launch, the app contacts GitHub to check for updates and refresh the speed-test node catalog. Diagnostics connect to external services only after you start them.
- The app log is at `~/Library/Logs/AILock.log`.

AI Lock infers risk from rules. It helps you see and stop common risky actions, but it can't promise to catch everything, and it doesn't replace backups or least-privilege access.

## Build from source

Requires Xcode Command Line Tools:

```bash
./build.sh
```

A development build doesn't include the audit extension, so it can't block AI actions or audit the system. Embedding the extension takes an Endpoint Security capability approved by Apple and matching provisioning profiles; see the [extension notes](extensions/README.md) (in Chinese).

<details>
<summary>Create a signed, notarized DMG</summary>

With a Developer ID Application certificate and a configured `notarytool` profile:

```bash
VERSION="$(cat VERSION)" BUILD_NUM="$(cat BUILD_NUM)" ./release.sh
```

This creates a local DMG only, not a GitHub Release. Release credentials and the publishing script are kept locally by the maintainer and are not in this repository.

</details>

Test scripts are in [`tests/`](tests/).

## License

AI Lock uses a **modified MIT license with source attribution**. You may use, copy, modify and redistribute it for free, including commercially. Redistributions must keep the license and credit AI Lock, and modified versions must say what changed. See [LICENSE](LICENSE) for the full terms. Attribution example:

> Based on AI Lock by 老谷: https://github.com/laoguzhe/AI-Lock
>
> Modified by &lt;name&gt;; changes: &lt;summary&gt;.

---

<sub>Screenshots show the real interface with demo data. Paths, addresses and counts are made up.</sub>
