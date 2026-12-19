<p align="center"><img src="icon.png" alt="AI Lock logo" width="128"></p>

<p align="center"><a href="README.md">简体中文</a> | <a href="README_EN.md">English</a></p>

# AI Lock

AI Lock is a free, native Swift/AppKit utility for macOS. It is primarily designed to monitor AI tools and ensure they don't misbehave. (Apple has approved the Endpoint Security capability; system-wide file auditing and sensitive-location blocking require the audit extension embedded in a signed build.) It also integrates system monitoring, network diagnostics, quick launch, Dock locking during multi-display collaboration, menu bar icon crowding solutions, and multi-display assistance features. It requires macOS 14 or later. Only Apple Silicon Macs (M-series chips, arm64) are supported.

Local files and app settings stay on your Mac. At launch, the app attempts to refresh the public speed-test node catalog from GitHub; other diagnostics and online lookups connect to external services when used.

# If you're interested in cross-model permanent memory, check out my other project [DAOSHI](https://daoshi.me)

## Download and install

- [Download the latest DMG from GitHub Releases](https://github.com/laoguzhe/AI-Lock/releases/latest)
- [Download AI Lock DMG directly](https://github.com/laoguzhe/AI-Lock/releases/latest/download/AILock.dmg)

AI Lock is free and has no subscription or in-app purchases. Open the downloaded DMG, drag `AI Lock.app` to Applications, then launch it from Launchpad or Finder. macOS may ask for permissions when you first use file search or DockLock.

> The repository must be Public for these links and in-app updates to work without GitHub credentials.

## Features

![AI Lock menu bar overview with live metrics, feature modules, and quick search](screenshots/features-overview.png)

The overview brings CPU, memory, disk, and network status together with the module shortcuts and search. Metrics shown are live values from the capture.

### System monitoring and maintenance

- **Resource overview and alerts:** Samples CPU, memory, disk, network, swap, battery, and thermal status. Configure thresholds and notifications. Alerts can continue in the background while the overview window is closed, with a cooldown for repeated alerts of the same type.

### Network activity and diagnostics

- **Network activity:** While the app runs, it records every program's network use in the background: one row per program (an app's helper processes count as the app), each address listed once with a connection count. Rows show last activity, number of addresses, network scope and total upload and download; open one to see every address it used. Search, filter (online now, today, all; scope; AI-related only) and export CSV. Records stay on this Mac for 7 days. With the audit extension the extension reads system-wide sockets every 5 seconds with system privileges (including other users' processes, full executable paths and AI attribution); otherwise lsof is used every 15 seconds. Polling misses very short connections, but traffic comes from nettop and still counts toward the totals. When a program started by an AI uploads more than 20 MB within a minute, a prompt offers Block (ends the program at once; data already sent cannot be recalled), Allow or Always Allow; large uploads by other programs are only marked in the list.
- **Network diagnostics:** Run speed tests, compare endpoints and interfaces, query DNS, trace routes with ICMP, measure ping loss and jitter, test TCP ports and IPv6 connectivity, and inspect local IP, gateway, routes, and proxy settings. Copy or export a report.
- **Automatic speed-test fallback:** If macOS `networkQuality` does not return a valid result, AI Lock tries the selected backup nodes, preferring Shanghai Telecom and Cloudflare. It reports a successful download separately when upload is unavailable or fails rather than presenting a one-way result as a complete test. At launch, it attempts to update China Telecom, Unicom, and Mobile node metadata from public GitHub CSV files. If that request fails, it keeps the last successful catalog and built-in nodes.
- **Network filtering preparation:** The project includes Network Extension content-filtering code and prototype configuration. System-wide filtering requires a signed extension, the relevant Apple capability, user approval, and testing on a real Mac. The default release does not claim to provide an enabled system-wide filter.

![Network activity summary with connection counts, rates, and filters](screenshots/network-activity.png)

Connection rows are cropped from the screenshot to protect privacy.

![Network diagnostics dashboard with latency, speed, DNS, ping, route, and local-configuration panels](screenshots/network-diagnostics.png)

This screenshot shows the idle dashboard before diagnostics have run; it contains no local addresses or test results.

Network diagnostics connect to the selected test endpoints. The launch-time GitHub request updates only public speed-test catalog metadata. Each fallback node downloads at most a 4 MiB sample; nodes that support upload testing receive a 2 MiB test payload. These tests do not upload user files. The transport protocol depends on the selected node; some backup nodes use unencrypted HTTP and can observe connection metadata and test payloads. CDN or VPN routing can affect the apparent location of a node, and an unresponsive probe does not always indicate a network failure.

### Files and AI tool activity

The supplemental local index includes hidden files and folders. The quick-action window is 95% opaque and uses a thin divider between input and results.

- **Unified floating search:** Search local apps, files and folders indexed by Spotlight, and AI Lock actions. Open a result or reveal it in Finder. The app also keeps a bounded local name cache for common folders.
- **Quick action bar:** Double-press Command to open it. Search apps, files, and actions; navigate with the keyboard and sort by recent use. Enter `> command` to explicitly choose running a command in Terminal. Ordinary search text is never executed automatically.
- **File activity audit and sensitive-location protection:** The Endpoint Security audit extension tracks process launches and spawns live, so shells, scripts and commands started by an AI program join one AI process tree (falling back to the environment variable names AI tools set for their children when name rules do not match); system-wide mode keeps sensitive-path access plus file modifications and behaviour of AI process trees; ordinary file reads by AI trees are not recorded. It records open, create, write, close, delete, move, clone, copy, hard-link, exchange-data and truncate events, plus behavioural clues from AI trees: running notable system commands (command path and first sub-command only), connecting to local sockets such as ssh-agent, gpg-agent or Docker, sudo / su / switching to root, signalling processes outside the tree, obtaining task ports or attaching debuggers, removing quarantine attributes and mounting volumes. Event details list new connections from the same AI tree within 2 minutes after an access, as timing only. The optional protection policy denies or logs, by mode, AI process-tree access to SSH and cloud credential locations, connections to key agent or container sockets, execution of selected restricted commands, sending files or data to another machine with curl, wget, scp, sftp, rsync, rclone or nc (judged from the command line before it runs; downloads and requests to this Mac do not count), and writes to startup item folders (reads stay allowed); it offers a dry-run mode and exception programs and is off by default. OPEN does not prove the content was read and CLOSE.modified does not mean every write was captured. Requires installing the audit extension, approving it in System Settings and granting it Full Disk Access; **only release builds packaged with the approved profile include the extension**.
- **Security events:** While the audit extension runs or the Security Activity page is open, system-wide security events are recorded: logins and logouts, screen lock and unlock, authentication, SSH remote logins, screen sharing connections, sudo / su, startup item registrations, profile installs, kernel extension loads, account and group changes, volume mounts, and XProtect detections and remediations; macOS 15 adds user Gatekeeper overrides and 15.4 adds privacy permission grants and revocations. Not limited to AI processes; events started by an AI process tree carry an AI tag. Metadata only, kept locally for 7 days.
- **Running AI and process alerts:** The AI Activity overview lists the AI tools that are running, with how many programs each started and their CPU and memory use. All Records › Running Processes lists only AI process trees and unsigned or ad-hoc signed programs, with signing ID, Team ID, lineage, command line, working directory and listening ports. A background sample runs every 5 seconds and sends a notification when programs an AI started are still running a minute after the AI quit, or when a program started by AI (not the AI tool itself) stays above 80% CPU for 2 minutes; the notification can end the program or stop further reminders. AI Lock rechecks the PID, start time and path before ending anything, asks the program to quit, and force-ends it only if it is still running 3 seconds later. Requires the audit extension; use the built-in Activity Monitor for ordinary processes.
- **Agent Hooks:** Configure hooks for Claude Code, Codex, and Cursor to record sessions, tools, paths or commands, and completion, failure, or block status for calls that pass through those hooks. Rules can block some writes to sensitive paths or dangerous command patterns. Event metadata and rules stay on the Mac; file contents and tool output are not stored. Hooks cover only calls that trigger the configured hooks and are not a full-machine monitor.

![Quick action bar showing Network Activity and Network Diagnostics for the “network” query](screenshots/quick-search.png)

The screenshot shows suggestions only; it does not open a module or run a command.

![Security Activity view with File Activity status and Agent Hooks connections](screenshots/file-activity.png)

The screenshot shows File Activity before Endpoint Security is connected and Agent Hooks connection status; event details are omitted.

File activity requires the relevant permissions. See the [extension notes](extensions/README.md) for extension status and limitations.

### Dock, menu bar, and displays

- **DockLock:** On multi-display setups, restrict the pointer from crossing an edge away from the target display and return the pointer to the Dock on that display when idle. Real mouse movement cancels a return in progress. Accessibility permission is required.
- **Menu bar organizer:** Fold less-used menu bar icons to the left of an arrow and expand them on demand. Configure automatic collapse after expansion.
- **Screen mask:** Show a black visual mask on selected displays while keeping at least one display visible. Press `⌘⌃⇧Esc` to remove all masks. A mask does not turn off a display or prevent macOS or other apps from reading its contents.

| DockLock | Menu bar organizer |
| --- | --- |
| ![DockLock and screen mask controls](screenshots/docklock.png) | ![Menu bar organizer module](screenshots/menu-bar.png) |

## Permissions and privacy

Most AI Lock data stays on the Mac. Agent Hooks events are not uploaded by default. Network diagnostics connect to the test servers selected or configured by the user. Some features need explicit authorization:

- **Accessibility:** Required for DockLock and some global shortcut actions.
- **Input Monitoring:** Required for some global shortcut listeners. Open the authorization page from the shortcut settings in the app.
- **Full Disk Access:** Extends file search. App and action search remain available without it.
- **Endpoint Security / Network Extension:** Needed only for system-wide auditing, blocking or filtering. Extensions must be signed with a provisioning profile that carries the capability, embedded, and approved by the system; ordinary privacy permissions alone cannot enable them.

AI Lock does not represent an unauthorized feature as successfully collecting data. File activity history and Agent Hooks data can be deleted from their respective modules. Review each feature's description and choose an appropriate collection scope and retention period.

Save Thresholds is gray until a setting changes, disabled while saving, and disabled again after saving. Switching modules reuses the same window and preserves its position and size.

## Shortcuts and settings

Configure `⌘⌃1–9` to open modules. The quick action bar supports double-pressing Command or `⌘⌃⌥Space`. Unified floating search defaults to `⌥Space`. Settings include module visibility and order, alert thresholds, startup behavior, and shortcuts.

![Settings page with appearance, text size, language, and login options](screenshots/settings.png)

The screenshot illustrates the settings layout; specific options and values reflect each user's preferences.

DockLock also supports preferences for edge margin and target display, for example:

```bash
defaults write com.laogu.ailock edgeMargin -float 6.5
defaults write com.laogu.ailock autoSnap -bool true
defaults write com.laogu.ailock targetDisplay -string builtin # builtin | main | display ID
```

Settings normally reload within a few seconds. The app log is at `~/Library/Logs/AILock.log`.

## Build and create a DMG

Install Xcode Command Line Tools. Build the development app with:

```bash
./build.sh
```

With a Developer ID Application certificate and configured `notarytool` profile, `release.sh` creates a signed, notarized DMG that passes Gatekeeper validation:

```bash
VERSION="$(cat VERSION)" BUILD_NUM="$(cat BUILD_NUM)" ./release.sh
```

This script creates a local DMG and does not create a GitHub Release. Public releases commit and push the source before building, notarizing, and uploading the DMG, SHA-256 checksum, and `AILock-update.json` manifest. The repository must be public so the app can check for and download updates without GitHub credentials. At launch, the app checks the update manifest; when a newer version is available, it prompts the user, verifies the downloaded file, installs the update, and relaunches.

The repository does not include the automated publishing script; maintainers manage release credentials and publishing locally.

Other development checks are listed in [`tests/`](tests/). Packaging the audit extension is described in [`extensions/README.md`](extensions/README.md); a local prototype build does not replace installation and validation on a signed Mac.

## License and attribution

This project uses a **modified MIT license with source attribution**. It permits free use, copying, modification, and redistribution, including commercial use. Redistributions must retain the license and credit AI Lock as the source. Modified versions must also describe their changes. This is not the unmodified standard MIT license; see [LICENSE](LICENSE) for the complete terms.

Attribution example:

> Based on AI Lock by 老谷: https://github.com/laoguzhe/AI-Lock

A modified version can add: `Modified by <name>; changes: <summary>.`

The code is primarily written in Swift and uses AppKit, SwiftUI, and macOS system frameworks. See [`extensions/README.md`](extensions/README.md) for extension implementation limits.
