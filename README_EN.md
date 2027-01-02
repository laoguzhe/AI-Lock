<p align="center"><img src="icon.png" alt="AI Lock logo" width="128"></p>

<p align="center"><a href="README.md">简体中文</a> | <a href="README_EN.md">English</a></p>

# AI Lock

AI Lock is a free, native macOS app that keeps watch over the AI tools on your Mac, such as Claude Code, Codex, Cursor, ChatGPT and Devin. When an AI tries to read your SSH keys or cloud credentials, write to startup items, escalate with sudo, or send files to another machine, AI Lock pauses it and asks whether to allow or block. Every risky action is logged in plain language. It also includes network activity records, network diagnostics, a quick action bar, and two small tools: Dock Lock and Menu Bar Organizer.

It requires macOS 14 or later. Only Apple Silicon Macs (M-series chips, arm64) are supported. Live auditing and blocking run in an Endpoint Security system extension. Apple has approved this capability, and the extension ships inside the release build.

Records stay on your Mac. At launch, the app contacts GitHub to check for updates and to refresh the public speed-test node catalog. Network diagnostics connect to external services when you use them.

Screenshots show the Chinese interface. The app has a full English interface; switch it in Settings › General Settings › Language.

# If you're interested in cross-model permanent memory, check out my other project [DAOSHI](https://daoshi.me)

## Download and install

- [Download the latest DMG from GitHub Releases](https://github.com/laoguzhe/AI-Lock/releases/latest)
- [Download AI Lock DMG directly](https://github.com/laoguzhe/AI-Lock/releases/latest/download/AILock.dmg)

AI Lock is free and has no subscription or in-app purchases. Open the downloaded DMG, drag `AILock.app` to Applications, then launch it from Launchpad or Finder.

On first launch, AI Lock installs its audit extension automatically. Approve the extension when macOS asks, then turn on AI Lock Audit Extension under Privacy & Security › Full Disk Access. From then on, monitoring starts automatically and reconnects after the extension updates or restarts.

## Menu bar: the verdict at a glance

<p align="center"><img src="screenshots/menubar-popover.png" alt="Menu bar popover with today's blocked and unblocked high-risk actions, today's AI behavior and feature shortcuts" width="380"></p>

Click the AI Lock icon in the menu bar. The top of the popover shows today's verdict: how many high-risk actions were blocked and how many were not, with the matching records listed below. Click a record to jump straight to its details in AI Activity.

Further down, in order:

- today's AI behavior: how many files were read, edited and deleted, how many commands were run, how many times software was installed, plugins were used, web pages were visited and files were downloaded or uploaded. Click any category to open its full log;
- the status of AI Activity and Network Activity;
- CPU, memory and disk usage rings with network speeds at the bottom.

Drag the feature cards in the popover to change their order.

## AI Activity

![AI Activity overview with status banner, today's counts, running AI, 7-day trend and per-tool breakdown](screenshots/ai-activity.png)

AI Activity is the first page of the main window. It gives the verdict first, then the details:

- **Status banner:** whether any high-risk action went unblocked today. If protection is not running or is turned off, a button there fixes it or turns it back on.
- **Today's counts:** risky, blocked and allowed actions today, plus the 7-day total.
- **Running AI:** how many programs each AI tool has started and how much CPU and memory they use. Expand a tool to see which programs.
- **AI Tool Setup Check:** reads the configuration of Claude Code, Codex, Cursor, Gemini CLI, Windsurf, OpenCode and the Claude desktop app and points out, in plain words, settings that skip every confirmation, turn approvals or the sandbox off, turn on every plug-in a project brings or run risky commands without confirmation, hooks you added, requests sent to an unofficial address, and keys kept in plain text (old backups included; it names the file, never the key). It also points out MCP plug-ins that are new, can reach your whole home folder, are not encrypted or download their latest version on every start. Findings of the same kind share one row that opens for details. The full list of MCP plug-ins is one click away.
- **Trend and breakdown:**
  - 7-day trend;
  - counts by AI tool;
  - counts by risk type: Keys & Privacy, Files Leaving, Startup Items, Admin Rights, Download & Run, Tampering and Other.
- **Recent risky actions:** plain-language notes on which AI did what, what it could lead to, a safer way to do it, and whether it was blocked, allowed or only logged. Click Details for the process chain, paths and other technical information. When an AI touches keys or credentials and opens a new network connection within two minutes, the action becomes the high-risk "go online right after touching credentials" and you are notified.
- **All Records:** for deeper digging, with five tabs: AI Behavior, File Events, Running Processes, Security Timeline, and Apps & Network. Filter by program, app, operation and time.

AI Lock sends a notification in two cases: programs an AI started are still running after the AI quits, or a program started by AI stays above 80% CPU for 2 minutes. From the notification you can end the program or stop further reminders.

### Protection mode: ask, block or just log

![AI Activity › Settings with protection mode, always-allowed actions and protection scope](screenshots/ai-protection.png)

The local path under Always Allowed is blurred in this screenshot.

Protection applies only to AI tools and the commands they start; other programs are unaffected. There are four modes, switchable in AI Activity › Settings:

| Mode | What happens |
| --- | --- |
| **Ask Me** (default) | When an AI touches a protected location, AI Lock pauses it and shows a prompt in the top-right corner: Block (Recommended), Allow or Always Allow, with a safer way to do it; the answer can hold just once, for this run (the default) or for an hour. If you don't answer before the system deadline (usually a little over ten seconds), the action is allowed (the default) or blocked, as you set, and logged; actions allowed this way are listed on the AI Activity overview until you've checked them. Once an AI has run a program it just downloaded, earlier This Run, 1 Hour and Always Allow answers no longer count for it, and it is asked again. |
| **Auto-Block** | Blocks without asking. |
| **Log Only** | Logs without interrupting you or blocking. |
| **Off** | Neither asks nor blocks; risky actions only appear in the records. |

These locations and actions are protected by default:

- the SSH key folder;
- cloud credentials (AWS / Azure / GCloud);
- Git and network credential files (.git-credentials / .netrc);
- startup item folders (writes only; reads stay allowed);
- terminal startup scripts and global Git configuration (.zshrc, .bash_profile, .gitconfig and similar; writes only);
- AI tool configuration files (settings and MCP configuration of Claude Code, Codex, Cursor, Gemini CLI, Windsurf, OpenCode and the Claude desktop app; writes only. An AI tool saving its own settings is not affected; what is stopped is a command run by the AI rewriting them);
- key agent sockets (ssh-agent / gpg-agent / 1Password);
- privilege and account commands (sudo / su / dscl / sysadminctl);
- sending files to another machine with curl, wget, scp, sftp, rsync, rclone or nc (downloads and requests to this Mac don't count).

A protected folder itself, and every folder above it (such as `~/.config` or your home folder), is handled the same way when it is renamed or cloned, so the whole folder can't be moved away or copied to get around the protection.

These are off by default and can be turned on under Protection Scope (Advanced):

- GPG keys;
- Docker / Kubernetes credentials;
- package manager tokens;
- the Docker socket;
- keychain commands;
- system configuration and automation commands;
- preventing AI from quitting or tampering with AI Lock.

Actions you chose Always Allow for are listed under Always Allowed, and you can switch any of them back to asking at any time. SSH keys are left to the system's own ssh, ssh-add and ssh-keygen, and the key agent to the system's own ssh, so git push started by an AI still works; when ssh is told to read another configuration file with `-F`, its key reads are blocked or asked about too.

Choosing a milder mode, turning a protection category off, adding an exception program or clicking Always Allow needs Touch ID or your login password first, so an AI can't click through on your behalf. The protection settings and the Always Allowed list carry a signature made with a key in your login keychain; if another program rewrites them (with `defaults write`, for example), AI Lock resets them to the defaults at the next launch and tells you.

<details>
<summary>What the audit extension records (technical details)</summary>

- **File auditing:** the audit extension tracks process launches and spawns live, so shells, scripts and commands started by an AI program join one AI process tree. When name rules don't match, it falls back to the environment variable names AI tools set for their child processes.
  - System-wide mode keeps sensitive-path access plus file modifications and behaviour of AI process trees. Ordinary file reads by AI trees are not recorded.
  - Recorded file events: open, create, write, close, delete, move, clone, copy, hard link, exchange data and truncate.
  - Behavioural clues from AI trees: running notable system commands (command path and first sub-command only), connecting to local sockets such as ssh-agent, gpg-agent or Docker, sudo / su / switching to root, signalling processes outside the tree, obtaining task ports or attaching debuggers, removing quarantine attributes, and mounting volumes.
  - Event details list new connections from the same AI tree within 2 minutes after an access. This shows timing only.
  - OPEN does not prove the content was read, and CLOSE.modified does not mean every write was captured.
- **Security Timeline:** while the audit extension runs, it records system-wide security events:
  - logins and logouts, screen lock and unlock, authentication, SSH remote logins, screen sharing connections;
  - sudo / su, startup item registrations, profile installs, kernel extension loads, account and group changes, volume mounts;
  - XProtect detections and remediations;
  - user Gatekeeper overrides from macOS 15, and privacy permission grants and revocations from macOS 15.4.

  These events are not limited to AI processes; events started by an AI process tree carry an AI tag. Metadata only, kept on this Mac for 7 days.
- **Running Processes:** lists only AI process trees and unsigned or ad-hoc signed programs, with signing ID, Team ID, lineage, command line, working directory and listening ports. A background sample runs every 5 seconds. Before ending a program, AI Lock rechecks its PID, start time and path, asks it to quit, and force-ends it only if it is still running 3 seconds later. Use the built-in Activity Monitor for ordinary processes.
- **AI Behavior:** for today, yesterday or the last 7 days, lists which files each AI tool read and edited, which commands it ran, which web pages it visited and which plugins it used, plus the deletes, software installs, downloads and uploads found inside its commands (such as rm, pip install, curl -o, scp, git push). Filter by category or AI tool, or search.
  - File reads and edits, commands, web visits and plugins come from the AI tools' own hooks, supported for Claude Code, Codex, Cursor, Windsurf, Gemini CLI and OpenCode. When one of these tools is on the Mac but not connected yet, the popover and this tab say so; click Set Up to connect it (record-only, never blocks, the original settings are backed up first, and it takes effect after restarting that tool).
  - Uploads and downloads are also picked up by the audit extension, so they show even for AI tools without hooks.
  - **Reconciliation:** a sensitive action the system saw (reading credentials, changing a startup script…) that none of the same AI's reported calls at the time names is marked Not reported by the AI, with a per-tool summary at the top — for example an install script reading `.npmrc` while you asked for dependencies. You are notified when a connected hook is removed.
  - **Group by Instruction:** shows each action under the instruction you gave the AI at the time ("you asked it to do X; this is what it did"). Instructions are read from Claude Code's session logs, shown only on this Mac, with secrets masked.
  - Only paths, commands and URLs are kept, never file contents or tool output, on this Mac for 8 days.
- **Tamper-evident records:** every local record carries a signature made with the keychain key, and the set of record IDs one more. Records rewritten, deleted or added by another program are reported at the next launch.
- Requires installing the audit extension, approving it in System Settings and giving it Full Disk Access. **Only release builds packaged with the approved profile include the extension.** See the [extension notes](extensions/README.md) for status and limitations.

</details>

## Network Activity

![Network Activity with programs online today, online now, AI-related programs, large uploads today and live speed](screenshots/network-activity.png)

To protect privacy, the screenshot keeps only the summary and filter area; the program list is cropped out.

AI Lock records every program's network use in the background, one row per program (an app's helper processes count as the app). The top of the page shows the number of programs online today, programs online now, AI-related programs, large uploads today, and live speed.

When a program started by an AI sends at least 20 MB over identifiable connections within 60 seconds, AI Lock pauses it (apps excepted) and a prompt asks what to do:

- Block: ends the program at once; data already sent cannot be recalled;
- Allow;
- Always Allow.

Without an answer within a minute, the program is resumed or ended as set under "When there's no answer in time". When a program started by an AI reaches an internet address for the first time, the program's details mark it "First reached by the AI" and you get a notification (at most one per AI and hour; you can silence it).

Large uploads by other programs are only marked in the list.

In Network Activity, open a program and expand **Upload analysis** under **Large upload**. With system-wide auditing and a compatible extension, AI Lock shows paths named in an upload command. If none are available, it can show up to five files that the same AI-related process opened for reading in the preceding 60 seconds. You can reveal them in Finder. Older records and events without evidence show “Contents unknown.” Neither a command nor an open event proves a file was sent. This feature does not read file contents, chat text or network request bodies.

Today’s count follows the local calendar day. A new alert is possible after traffic drops below the threshold. Process totals without identifiable connections cannot trigger an alert. Live total speed excludes local proxy hops. Suspected duplicate relays through the same proxy port remain visible and are excluded from today’s count. Sampling and proxy detection can miss transfers.

Search and filter the list (online now, today, all; network scope; AI-related only), export CSV, or pause or clear recording. Records stay on this Mac for 7 days.

<details>
<summary>How it collects (technical details)</summary>

- Each address is listed once with a connection count; open a program to see every address it used.
- With the audit extension, the extension reads system-wide sockets every 5 seconds with system privileges, including other users' processes, full executable paths and AI attribution. Otherwise, lsof is used every 15 seconds.
- Polling misses very short connections, but traffic is measured with nettop and still counts toward the totals.

</details>

### Network Diagnostics

![Network Diagnostics with regional latency map, speed test, DNS, latency and loss, route path and local configuration](screenshots/network-diagnostics.png)

Local addresses, the public IP, the ISP and route addresses are blurred in this screenshot.

Open it with the Network Diagnostics button at the top right of Network Activity. It can:

- run speed tests and compare endpoints and interfaces;
- query DNS and trace routes with ICMP;
- measure ping loss and jitter;
- test TCP ports and IPv6 connectivity;
- show local IP, gateway, routes and proxy settings.

You can copy or export a report.

<details>
<summary>Speed-test nodes and privacy</summary>

- **Automatic fallback:** if macOS `networkQuality` does not return a valid result, AI Lock tries the selected backup nodes, preferring Shanghai Telecom and Cloudflare. A successful download is reported separately when upload is unavailable or fails, rather than presenting a one-way result as a complete test.
- **Node catalog:** at launch, the app tries to update China Telecom, Unicom and Mobile node metadata from public GitHub CSV files. If that fails, it keeps the last successful catalog and the built-in nodes.
- **Data volume:** each fallback node downloads at most a 4 MiB sample; nodes that support upload testing receive a 2 MiB test payload. These tests do not upload user files.
- **Protocol and privacy:** the transport depends on the node. Some backup nodes use unencrypted HTTP and can see connection metadata and test payloads.
- **Reading results:** CDN or VPN routing can change a node's apparent location, and an unresponsive probe does not always mean a network failure.

</details>

## Quick action bar

![Quick action bar showing Network Activity and Network Diagnostics for the “网络” (network) query](screenshots/quick-search.png)

Double-press ⌘ in any app to open it. Settings › General Settings › Quick Search shows the current shortcut and lets you record your own; you can also click the search bar there to open it. With the quick action bar you can:

- search local apps, files and folders indexed by Spotlight, and AI Lock pages;
- navigate with the keyboard; results are sorted by recent use;
- enter `> command` to explicitly choose running a command in Terminal;
- enter a URL to open it in the browser.

Ordinary search text is never executed automatically.

The supplemental local index includes hidden files and folders, and the app keeps a bounded name cache for common folders.

## Quick tools

Configure these in the Quick Tools group of the main window sidebar, or switch them on and off from the menu bar popover.

- **Dock Lock (DockLock):** on multi-display setups, keeps the Dock on the display you choose. It stops the pointer from entering the target display across an edge from another display, and returns the pointer to the target display when idle. Real mouse movement cancels a return in progress. Requires Accessibility permission.
- **Menu Bar Organizer:** folds less-used menu bar icons to the left of an arrow and expands them on demand, with optional automatic collapse after expanding.

| Dock Lock | Menu Bar Organizer |
| --- | --- |
| ![Dock Lock settings](screenshots/docklock.png) | ![Menu Bar Organizer settings](screenshots/menu-bar.png) |

DockLock also supports preferences for edge margin and target display, for example:

```bash
defaults write com.laogu.ailock edgeMargin -float 6.5
defaults write com.laogu.ailock autoSnap -bool true
defaults write com.laogu.ailock targetDisplay -string builtin # builtin | main | display ID
```

Settings normally reload within a few seconds.

## Settings

![Settings › General Settings with theme, text size, language, menu bar metrics and launch at login](screenshots/settings.png)

Settings no longer open in a separate window; each section is listed directly in the main window sidebar:

- **General:** General Settings — theme, text size, language, quick search and its shortcut, menu bar metrics, launch at login, and alert thresholds; the version number at the bottom right checks for updates when clicked.
- **Quick Tools:** Dock Lock, Menu Bar Organizer, with Quit AI Lock below them.

Protection mode, always-allowed actions, protection scope and AI Call Monitoring are not here; open them with Settings at the top right of the AI Activity page.

General Settings › Alert Thresholds has two parts:

- **AI risk alerts:** one switch that sends system notifications when an AI's risky action is detected or blocked, when an AI leaves programs running after it quits, or when a program started by AI keeps the CPU busy for a long time.
- **Resource thresholds:** CPU, memory, free disk space, network rate, battery level and temperature, with a notification when a threshold is crossed. Camera and microphone use reminders are here too, off by default.

Readings you tick under General Settings › Menu Bar Metrics appear in the menu bar and turn red when they cross a threshold.

The app log is at `~/Library/Logs/AILock.log`.

## Permissions and privacy

AI Lock's records stay on your Mac and are not uploaded. Some features need your explicit permission:

- **Audit extension (Endpoint Security):** required for AI Activity, blocking and system-wide network records. It installs on first launch; approve it in System Settings and give AI Lock Audit Extension Full Disk Access. The extension must be signed with a provisioning profile that carries the capability and embedded in the app; ordinary privacy permissions alone cannot enable it.
- **Accessibility:** required for DockLock and some global shortcut actions.
- **Input Monitoring:** required to open the quick action bar with its shortcut while another app is active. macOS asks on first launch; you can also allow AI Lock under System Settings › Privacy & Security › Input Monitoring.
- **Full Disk Access (main app):** extends file search. App and action search remain available without it.

AI Lock does not present an unauthorized feature as successfully collecting data. Local records can be deleted from the relevant pages. Before enabling collection, review each feature's description and choose a scope and retention period that suit you.

## Build and create a DMG

Install Xcode Command Line Tools. Build the development app with:

```bash
./build.sh
```

With a Developer ID Application certificate and a configured `notarytool` profile, `release.sh` creates a signed, notarized DMG that passes Gatekeeper validation:

```bash
VERSION="$(cat VERSION)" BUILD_NUM="$(cat BUILD_NUM)" ./release.sh
```

This script creates a local DMG and does not create a GitHub Release. Public releases go in this order:

1. commit and push the source;
2. build and notarize;
3. upload the DMG, SHA-256 checksum and `AILock-update.json` manifest.

The repository must be public so the app can check for and download updates without GitHub credentials. At launch, the app checks the update manifest. When a newer version is available, it prompts the user, verifies the download, installs the update and relaunches.

The repository does not include the automated publishing script; maintainers manage release credentials and publishing locally.

Other development checks are listed in [`tests/`](tests/). Packaging the audit extension is described in [`extensions/README.md`](extensions/README.md); a local prototype build does not replace installation and validation on a signed Mac.

## License and attribution

This project uses a **modified MIT license with source attribution**. It permits free use, copying, modification and redistribution, including commercial use. Redistributions must retain the license and credit AI Lock as the source, and modified versions must describe their changes. This is not the unmodified standard MIT license; see [LICENSE](LICENSE) for the complete terms.

Attribution example:

> Based on AI Lock by 老谷: https://github.com/laoguzhe/AI-Lock

A modified version can add: `Modified by <name>; changes: <summary>.`

The code is primarily written in Swift and uses AppKit, SwiftUI and macOS system frameworks. See [`extensions/README.md`](extensions/README.md) for extension implementation limits.
