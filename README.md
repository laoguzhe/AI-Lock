<p align="center"><img src="icon.png" alt="AI Lock logo" width="128"></p>

<p align="center"><a href="README.md">简体中文</a> | <a href="README_EN.md">English</a></p>

# AI Lock

AI Lock 是一个免费的原生 Swift/AppKit macOS 工具，主要是想用来监视大模型 AI 等工具，监视它们不作恶。（Endpoint Security 能力已获 Apple 批准；全机文件审计与敏感目录拦截需要安装随签名构建嵌入的审计扩展）同时集合系统监控、网络诊断、快捷启动、多屏协作的时候锁定 DOCK、解决 macos 任务栏图标拥挤和多显示器辅助功能。支持 macOS 14 或更高版本，仅支持 Apple Silicon（M 系列芯片，arm64）Mac。

本地文件和应用设置均保存在本机。应用启动时会尝试从 GitHub 更新公开测速节点目录；其他网络诊断和在线查询会按需连接相应外部服务。

# 有兴趣做跨模型永久记忆的可以一起研究我的另一个项目 [DAOSHI](https://daoshi.me)

## 下载与安装

- [从 GitHub Releases 下载最新版 DMG](https://github.com/laoguzhe/AI-Lock/releases/latest)
- [直接下载 AI Lock DMG](https://github.com/laoguzhe/AI-Lock/releases/latest/download/AILock.dmg)

AI Lock 免费使用，不含订阅或应用内购买。下载 DMG 后打开，将 `AI Lock.app` 拖到“应用程序”文件夹，再从 Launchpad 或 Finder 启动。首次使用文件搜索或 DockLock 时，macOS 可能会提示授予相应权限。


## 功能详解

![AI Lock 菜单栏总览：实时资源指标、主要模块入口与快捷搜索](screenshots/features-overview.png)

总览面板把 CPU、内存、磁盘和网络概况、功能模块入口及搜索集中在一处；图中数值为截图时的实时状态。

### 系统监控与维护

- **资源总览与预警**：持续采样 CPU、内存、磁盘、网络、交换空间、电池和热状态；可设置阈值与通知。关闭总览窗口后，预警仍可在后台运行；相同类型提醒有冷却时间。

### 网络活动与诊断

- **网络活动**：应用运行期间在后台记录所有程序的联网情况，每个程序一行（App 的辅助进程并入 App），同一地址只记一次并累计连接次数；列出最近活动、地址数、网络范围、累计上传与下载，点开可看全部连接过的地址，支持搜索、筛选（正在联网、今天、全部，网络范围，只看 AI 相关）和导出 CSV。记录只存在本机，保留 7 天。审计扩展可用时每 5 秒由扩展以系统权限读取全机 socket（含其他用户的进程，带完整可执行路径和 AI 归属），否则每 15 秒用 lsof 读取；轮询会漏掉很短的连接，但流量按 nettop 统计，仍会计入累计。AI 启动的程序 1 分钟内上传超过 20 MB 时弹窗询问，可选拦截（立即结束该程序，已发出的数据无法收回）、放行或总是允许；其他程序的大量上传只在列表里标出。
- **网络诊断**：运行测速、多节点和网络接口对比、DNS 查询、ICMP 路由追踪、Ping 丢包与抖动、TCP 端口及 IPv6 连通性检查；检查本机 IP、网关、路由和代理信息，并复制或导出报告。
- **自动备用测速**：macOS `networkQuality` 未能返回有效结果时，按所选测速节点尝试备用测试，优先上海电信和 Cloudflare；可分别报告下载成功但上传不可用或未成功的情况，不把下载结果误报为完整双向测速。应用启动时会尝试从公开 GitHub CSV 更新中国电信、联通和移动的节点目录；更新失败时保留上次成功目录并继续使用内置节点。
- **网络过滤准备**：项目包含 Network Extension 内容过滤相关代码和原型配置。系统级过滤需要签名扩展、相应 Apple capability、用户批准和实机验收；默认发行包不承诺提供已启用的全机过滤能力。

![网络活动面板的连接统计、速率和筛选工具](screenshots/network-activity.png)

为保护隐私，截图仅展示汇总与筛选区，连接明细已裁去。

![网络诊断面板：地区延时图、上传下载、DNS、Ping、路由和本机配置卡片](screenshots/network-diagnostics.png)

截图展示尚未启动诊断的空状态，不含本机地址或测试结果。

网络诊断会按所选项目连接相应测试端点。启动时的 GitHub 请求只更新测速节点目录元数据；备用测速每个节点最多下载 4 MiB 样本，支持上传的节点会收到 2 MiB 测试数据，不会上传用户文件。测速协议由节点决定，部分备用节点使用未加密的 HTTP，节点可看到连接元数据和测试载荷。节点位置可能由 CDN 或 VPN 改变；探测无响应也不一定代表网络故障。

### 文件与 AI 工具活动

本地补充索引包含隐藏文件与文件夹。快捷操作窗口不透明度为 95%，输入与结果之间以细分隔线区分。

- **统一悬浮搜索**：搜索本机应用、Spotlight 可索引的文件和文件夹，以及 AI Lock 快捷操作。结果可在 Finder 中显示或打开；常用目录名称也会在本机建立有限深度缓存。
- **快捷操作条**：双击 Command 打开，可搜索应用、文件和快捷操作，支持键盘选择和最近使用排序。输入 `> 命令` 可主动选择在 Terminal 中运行该命令；普通搜索文字不会自动执行。快捷操作窗口不透明度为 95%。
- **文件活动审计与敏感目录保护**：Endpoint Security 审计扩展实时追踪进程启动与派生关系，把 AI 程序启动的 shell、脚本和命令归入同一 AI 进程树（名称规则不命中时再看 AI 工具为子进程设置的环境变量名）；全机模式保留敏感路径访问，以及 AI 进程树的文件修改和行为；AI 进程树对普通文件的读取不记录。记录打开、创建、写入、关闭、删除、移动、克隆、复制、硬链接、交换内容与截断事件，以及 AI 进程树的行为线索：执行值得注意的系统命令（只存命令路径与首个子命令）、连接 ssh-agent / gpg-agent / Docker 等本机 socket、sudo / su / 切换到 root、向进程树以外发送信号、获取任务端口或附加调试器、移除隔离属性、挂载卷。事件详情列出访问后 2 分钟内同一 AI 进程树新建的连接，只表示时间先后。可选的保护策略按模式拒绝或记录 AI 进程树访问 SSH、云服务凭据等位置，连接密钥代理或容器 socket，执行所选受限命令，用 curl、wget、scp、sftp、rsync、rclone、nc 把文件或数据传到其他机器（执行前按命令行判断，下载和发往本机的请求不算），以及写入启动项目录（读取仍放行）；提供演练模式和例外程序，默认关闭。OPEN 不证明读取了文件正文，CLOSE.modified 也不表示捕获到每次写调用。需要安装审计扩展、在系统设置中批准并为扩展开启完全磁盘访问；**只有使用获批 profile 打包的发行包才包含该扩展**。
- **安全事件**：审计扩展运行或安全活动页打开时，记录全机的系统级安全事件：登录与登出、锁屏与解锁、身份认证、SSH 远程登录、屏幕共享接入、sudo / su、启动项注册、描述文件安装、内核扩展加载、账户与用户组变更、卷挂载、XProtect 检出与处置；macOS 15 起含用户越过 Gatekeeper，15.4 起含隐私权限授予与撤销。不限于 AI 进程，AI 进程树发起的会带 AI 标签；事件只含元数据，本机保留 7 天。
- **运行中的 AI 与进程提醒**：AI 活动首页列出正在运行的 AI 工具，以及它们启动的程序数量、处理器和内存占用；「全部记录 › 运行中的进程」只列 AI 进程树和未签名或 ad-hoc 签名的程序，显示签名 ID、Team ID、派生链、命令行、工作目录与监听端口。后台每 5 秒采样一次：AI 退出 1 分钟后它启动的程序仍在运行，或 AI 启动的程序（不含 AI 工具自身）连续 2 分钟占用超过 80% 处理器时发通知，可在通知上直接结束或选择不再提醒。结束前会再次核对 PID、启动时间和路径，先请求退出，3 秒后仍在运行再强制结束。需要审计扩展；一般进程请用系统自带的活动监视器。
- **Agent Hooks**：可为 Claude Code、Codex 和 Cursor 配置 hooks，记录实际经过 hooks 的会话、工具、路径或命令，以及完成、失败或阻止状态；可按规则阻止部分敏感路径写入或危险命令。事件元数据和策略保存在本机，不保存文件正文或工具输出。它只覆盖触发了相应 hook 的调用，不是全机行为监控。

![快捷操作条：搜索“网络”后显示网络活动与网络诊断入口](screenshots/quick-search.png)

截图展示候选项，不会自动打开模块或执行操作。

![安全活动页面：文件审计状态与 Agent Hooks 接入状态](screenshots/file-activity.png)

截图展示文件审计尚未连接及 Agent Hooks 接入状态；事件明细未显示。

文件活动功能需要相应授权；扩展状态和限制见[扩展说明](extensions/README.md)。

### 快捷工具

在主窗口侧栏的「快捷工具」中配置，也可以在菜单栏弹窗里一键开关。

- **DockLock**：在多显示器环境中限制指针从非目标屏幕边缘进入目标屏幕，并在空闲时将 Dock 指针带回目标屏幕；真实鼠标移动会取消正在进行的回弹。需要辅助功能权限。
- **菜单栏收纳**：把不常用菜单栏图标折叠到箭头左侧，并展开查看；可设置展开后的自动收起行为。

| DockLock | 菜单栏收纳 |
| --- | --- |
| ![DockLock 设置](screenshots/docklock.png) | ![菜单栏收纳设置](screenshots/menu-bar.png) |

## 权限与隐私

AI Lock 的常规数据保存在本机。Agent Hooks 事件默认不上传；网络诊断会连接用户选择或配置的测试服务器。部分能力需要用户主动授权：

- **辅助功能**：DockLock 与部分全局快捷键操作需要。
- **输入监控**：部分全局快捷键监听需要；可从应用快捷键设置打开系统授权入口。
- **完全磁盘访问**：用于扩展文件搜索范围；未授权时，应用搜索和快捷操作搜索仍可使用。
- **Endpoint Security / Network Extension**：仅系统级审计、拦截或过滤需要；扩展须使用含对应能力的 provisioning profile 签名嵌入并经系统批准，不能仅通过授予普通隐私权限启用。

应用不会把“未获授权”伪装成采集成功。删除本地文件活动历史或 Agent Hooks 数据，可以在相应模块中操作。请在启用采集前阅读功能说明并选择适合自己的保留时间和范围。

阈值未修改时「保存阈值」为灰色；修改后启用，保存过程中禁用，保存完成后再次禁用。模块切换复用同一个窗口，并保持窗口位置和尺寸。

## 快捷键与设置

在快捷键设置中配置 `⌘⌃1–9` 打开模块；快捷操作支持双击 Command 或 `⌘⌃⌥Space`。统一悬浮搜索默认使用 `⌥Space`。可在设置中调整模块显示和排序、通知阈值、启动行为及快捷键。

![设置页面：外观、文字大小、界面语言和登录启动选项](screenshots/settings.png)

图中仅展示设置界面，具体选项和数值以用户设置为准。

DockLock 也支持通过偏好设置调整边缘距离和目标显示器，例如：

```bash
defaults write com.laogu.ailock edgeMargin -float 6.5
defaults write com.laogu.ailock autoSnap -bool true
defaults write com.laogu.ailock targetDisplay -string builtin # builtin | main | 显示器 ID
```

设置通常会在数秒内重新加载。文件日志位于 `~/Library/Logs/AILock.log`。

## 构建与生成 DMG

需要安装 Xcode Command Line Tools。构建开发版应用：

```bash
./build.sh
```

需要 Developer ID Application 证书和 `notarytool` 公证配置时，可用 `release.sh` 生成已签名、公证并通过 Gatekeeper 验收的 DMG：

```bash
VERSION="$(cat VERSION)" BUILD_NUM="$(cat BUILD_NUM)" ./release.sh
```

该脚本只生成本地 DMG，不创建 GitHub Release。公开版本发布会先提交并推送源码，再构建、公证并上传 DMG、SHA-256 校验和及 `AILock-update.json` 更新清单。仓库必须为公开仓库，应用才能免登录检查和下载更新。应用启动时检查更新清单；发现新版后提示用户，确认后校验下载文件、安装并重新启动。

仓库不包含自动发布脚本；发布凭据和发布流程由维护者在本地管理。

其他开发检查命令见 [`tests/`](tests/)。审计扩展的打包方法见 [`extensions/README.md`](extensions/README.md)；本地原型构建不能代替在签名设备上的安装与验收。

## 许可证与来源署名

本项目使用**附来源署名条款的修改版 MIT 许可**，允许免费使用、复制、修改和再分发，包括商业使用；再分发时必须保留许可证，并注明源自 AI Lock。修改版本还应清楚说明做过哪些修改。它不是未经修改的标准 MIT 许可，完整条款见 [LICENSE](LICENSE)。

署名示例：

> Based on AI Lock by 老谷: https://github.com/laoguzhe/AI-Lock

修改版本可补充：`Modified by <name>; changes: <summary>.`

代码主要使用 Swift、AppKit、SwiftUI 和 macOS 系统框架。扩展实现边界见 [`extensions/README.md`](extensions/README.md)。
