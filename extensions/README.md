# AI Lock 扩展开发与授权构建

默认 `build.sh` 只构建主应用，不嵌入、安装或启用扩展。设置的“系统扩展”页面提供显式安装/更新、查询及移除；没有有效团队签名和匹配能力的构建会拒绝安装。测试没有改变真实网络配置或安装系统扩展。

## 编译与可选打包

```sh
./extensions/build-prototypes.sh
```

产出 Apple Silicon（arm64）原型；Xcode 工程包含 AILock、AuditPrototype 和 FilterPrototype。编译通过不代表系统授权通过。

已有获批配置文件和匹配 Developer ID 身份时，可先构建主应用，再选择打包：

```sh
AILOCK_HOST_PROFILE=/absolute/host.provisionprofile \
AILOCK_FILTER_PROFILE=/absolute/filter.provisionprofile \
SIGN_ID='Developer ID Application: your identity' ./extensions/package-filter.sh

AILOCK_HOST_PROFILE=/absolute/host.provisionprofile \
AILOCK_AUDIT_PROFILE=/absolute/audit.provisionprofile \
SIGN_ID='Developer ID Application: your identity' ./extensions/package-audit.sh
```

脚本校验准确 Bundle ID、能力、到期时间、相同 Team ID、签名证书是否属于两个 profile，编译并嵌入对应 `.systemextension`，再签名主应用。同时嵌入两个扩展时，host profile 必须保留两者需要的能力。脚本不安装、不激活，也不申请 Apple 能力；真实授权 profile 的打包尚未执行。正式分发还需沿发布流程公证。

## Endpoint Security

Apple 已批准本团队的 Endpoint Security 能力（2026-12）。批准只代表可以生成带 `com.apple.developer.endpoint-security.client` 的 profile；扩展仍需按下文打包、安装、系统批准并授予完全磁盘访问。

### 采集与进程归属

NOTIFY 客户端订阅 OPEN/CLOSE/CREATE/WRITE/UNLINK/RENAME 和 EXEC/FORK/EXIT，不读取正文。OPEN/CLOSE.modified 不能解释为每次 read/write 调用。重命名包含来源与目标路径，跨目录移入/移出也会匹配。

进程树按 audit token（PID + pidversion）记录 FORK/EXEC/EXIT：AI 程序本身仍按名称规则识别（可执行路径、签名 ID，node/python 等解释器看脚本路径），它派生的 shell、脚本和命令继承同一个 AI 根；AI 应用的 Helper 也挂在最上层 AI 根下，文件与网络事件因此共用一个根标识（PID@启动时间）。经 launchd 启动的辅助服务按系统责任进程（`responsible_audit_token`）归属。客户端创建前已运行的进程用一次 libproc 快照按父进程链归属，并用启动时间核对身份，不信任单独的 PID。归属类型随事件导出：`self`、`descendant`、`responsible`、`baseline`、`none`。由 AI 应用派生的进程也可能来自用户在该应用中的手动操作（例如 Cursor 内置终端）。

根目录 `/` 是全机模式：任何进程的敏感路径访问都保留，launchd 启动的苹果系统服务（secd、bluetoothd 等维护钥匙串的守护进程）除外，除非它归属到 AI 进程树；AI 进程树只保留文件修改（写入、创建、删除、移动、截断、复制、修改后关闭），不保留普通文件的打开，并跳过系统目录和 10 秒内的重复事件。被过滤的事件按会话计数并随 fetch 返回 `filtered`，与交付遗漏、内核序列缺口分开显示。其他根目录仍保留目录内全部事件。

### 访问后联网

扩展每 2 秒用 libproc 读取 AI 进程树成员的 TCP/UDP socket，读取后再用启动时间核对 PID 未被复用，新连接以 `network` 事件交付；审计开始时已存在的连接标记 `preexisting`。主应用把文件事件与同一 AI 根在其后 2 分钟内的新连接关联为“访问后联网”，只表示时间先后。回环地址（常见于本机代理）不会被过滤，但真实目标不可见；已有长连接上的后续传输和极短连接观察不到。

### 敏感目录保护（AUTH）

默认开启，防护方式默认为「询问我」（见下文「询问模式」）。开启后创建独立的 AUTH 客户端，用反向目标路径静音只接收受保护位置的事件，避免全机 open 都等待决策。订阅 AUTH_OPEN/CREATE/RENAME/LINK/CLONE/COPYFILE/EXCHANGEDATA/UNLINK/TRUNCATE，覆盖经复制、克隆和硬链接绕开路径规则的方式。归属到 AI 进程树、路径命中所选位置且可执行文件不在例外列表时：「自动拦截」拒绝，「只记录」放行并记为「演练：本应拦截」，「询问我」挂起后询问。所有回应都不缓存，因为 ES 缓存键是文件而判断取决于进程。处理器总是立即回应；扩展退出或主应用断开后 AUTH 客户端随之删除，系统回到放行。

可选位置：SSH（默认）、AWS/Azure/GCloud（默认）、.git-credentials/.netrc（默认）、GPG、Docker/Kubernetes、.npmrc/.pypirc。默认例外 `/usr/bin/ssh`。目录规则要求至少三级绝对路径。按文件名判断的规则（如任意目录的 `.env`）和浏览器、钥匙串数据库只记录不拦截：这些路径的系统进程访问频繁，放进 AUTH 会拖慢系统。通过其他应用间接打开文件（访达、文本编辑等由 LaunchServices 启动的应用）不在归属范围内。

### IPC

系统扩展模式无 CLI 参数，通过 `NSEndpointSecurityMachServiceName` 的 NSXPC 服务收取目录配置和 JSON 保护策略。主应用和扩展双向设置同一 Team ID、准确 Bundle ID 与 Apple 签名链 requirement；不使用易复用 PID 作身份认证。未配置目录时不创建 ES 客户端；最后一个会话失效后删除全部客户端。最多 16 个连接、4 个活动目录会话；保护策略取最近配置的活动会话。

每会话保留最多 5000 条内存事件，每次 fetch 至多 500 条，取满时主应用立即续取。目录切换使旧回调失效并清空窗口。主应用历史保留 7 天、最多 10000 条文件事件和 5000 条连接，超出时先淘汰非敏感、非拦截事件。交付窗口不跨重启保存，不保证完整可靠审计。

CLI 模式仍需显式绝对目录（`/` 为全机模式），向 stdout 输出 JSON Lines；有界异步写入最多 500 条等待记录，输出失败会停止写入。

### 打包前准备 profile

在 Apple Developer → Certificates, Identifiers & Profiles：

1. Identifiers：`com.laogu.ailock` 勾选 System Extension；`com.laogu.ailock.auditprototype` 在 Additional Capabilities 中勾选 Endpoint Security。
2. Profiles：分别为两个 App ID 生成 **Developer ID** 类型 profile，选择 `Developer ID Application: gu lao (TQ74Z4L53F)` 证书，下载为 host / audit 两个 `.provisionprofile`（仓库 `.gitignore` 已排除该扩展名，请放在仓库外）。
3. 打包：`AILOCK_HOST_PROFILE=… AILOCK_AUDIT_PROFILE=… ./release.sh` 会在公证前嵌入扩展；只验证本机时可 `./build.sh --release` 后运行 `package-audit.sh`。
4. **本机安装前必须公证**：macOS 26 的 sysextd 激活前会查询公证状态，未公证的包会以 `code signature invalid`（日志为 `-67050 does not satisfy requirement`）失败并被卸载。`package-audit.sh` 之后需要 `ditto -c -k --keepParent` 压缩、`xcrun notarytool submit --wait`、`xcrun stapler staple`，再用 `ditto` 拷到 `/Applications`。
5. **每次重装都要换构建号**：系统只在扩展版本不同时替换，扩展版本跟随主应用 `CFBundleVersion`；本地测试可用 `BUILD_NUM=<n> ./build.sh --release` 临时覆盖。替换后旧版本显示为 `terminated waiting to uninstall on reboot`，重启后清理，不影响新版本运行。

### 实机验收清单

只用临时虚构文件，不要用真实密钥。

1. 把应用放到 `/Applications` 后打开：应用启动时会比对已安装的扩展版本，缺失或较旧时自动提交安装 / 更新，并自动开始全机审计；扩展重启或被替换后审计客户端自动重连。首次安装需在系统设置批准，并为「AI Lock 审计扩展」开启完全磁盘访问。
2. 开始文件审计：状态应为“全机审计已开始”。未授权时应显示具体原因（完全磁盘访问、签名能力等）。
3. 在 Claude Code / Codex 等 Agent 中执行 `cat ~/.ssh/ailock-test-key`（预先创建的虚构文件）：事件应标为“AI 子进程”，归属链包含 Agent → shell → cat。在普通终端执行同一命令：不应归属到 AI。
4. 让 Agent 执行 `curl https://example.com`：相关敏感事件详情应出现“访问后联网”。
5. 防护方式选「只记录」：Agent 再读虚构文件应成功，并记录“演练：本应拦截”；切到「自动拦截」：应收到 Operation not permitted，并记录“已拦截”；`cp`、`ln`、`mv` 同一文件同样被拒；普通终端不受影响；`ssh -T git@github.com` 在默认例外下仍可用。
6. 停止审计后拦截应立即解除；大量编译期间检查交付遗漏和序列缺口提示是否可见。

### 2026-12-18 ES 能力扩展

**NOTIFY 清单补齐**：新增 CLONE / COPYFILE / LINK / EXCHANGEDATA / TRUNCATE，与 AUTH 清单一致；`cp -c`、clonefile 和硬链接复制敏感文件不再只在保护开启时可见。

**进程行为事件（只记录 AI 进程树）**：执行值得注意的命令（`AuditNotableCommands`：sudo / su / dscl / sysadminctl / visudo、security / ssh-add、launchctl / profiles / spctl / tccutil / nvram / systemsetup / kmutil / csrutil / crontab、osascript / xattr；只存命令路径和首个不含空白的子命令，不存参数值）、UIPC_CONNECT（连接本机 socket）、SIGNAL（目标不在同一 AI 树）、SETUID 到 root、GET_TASK / REMOTE_THREAD_CREATE / TRACE（目标不在同一 AI 树）、DELETEEXTATTR 删除 `com.apple.quarantine`。事件类型 `exec / socket / signal / privilege / inject / dequarantine`，不经重复过滤；目录会话只收路径落在目录内的行为事件。

**AI 识别补充**：名称规则不命中时，EXEC 事件扫描环境变量名（`AuditAIRules.environmentMarkers`，如 `CLAUDECODE`、`CURSOR_TRACE_ID`），命中则作为证据 `environment` 建立 AI 根；只记录变量名。事件附带进程的 `cwd`（exec 时记录，fork 继承）与 `tty`。

**保护策略扩展**（`AuditProtectionPolicy` 新增 `sockets` / `executables` / `writeDirectories`，旧版策略缺少这些键仍可解码）：
- 受限命令：AUTH_EXEC 按目标可执行文件字面路径静音，只收所选命令；AI 树执行时按模式拒绝或记录。默认只开提权类；security 默认关闭，因为 Claude Code 自身用它读写钥匙串。
- 密钥代理与容器 socket：AUTH_UIPC_CONNECT 按前缀静音（launchd 的 ssh-agent 目录名随机，规则为前缀 + 文件名前缀），覆盖 ssh-agent、gpg-agent、1Password 代理，Docker / Colima / OrbStack / Rancher socket 单独一类默认关闭。`/usr/bin/ssh` 默认例外，git push 不受影响。
- 只限写入的启动项目录：`~/Library/LaunchAgents`、`/Library/LaunchAgents`、`/Library/LaunchDaemons`。AUTH_OPEN 按 `fflag & FWRITE` 区分只读与写入，只读放行；创建、改写、重命名、链接、复制、删除、截断拒绝。
- 例外列表仍按发起进程的可执行路径匹配，对三类规则一致。

**系统安全事件（全机，不限 AI）**：BTM_LAUNCH_ITEM_ADD / REMOVE（归属到 instigator 或注册应用，含类型、legacy、MDM、uid、可执行路径）、SUDO / SU、MOUNT / UNMOUNT、KEXTLOAD、AUTHENTICATION、LOGIN_LOGIN / LOGOUT、LW_SESSION_*、SCREENSHARING_ATTACH / DETACH、OPENSSH_LOGIN / LOGOUT、PROFILE_ADD / REMOVE、OD_*（用户、用户组、密码、启停用）、XP_MALWARE_DETECTED / REMEDIATED；macOS 15 起 GATEKEEPER_USER_OVERRIDE，15.4 起 TCC_MODIFY，这两项单独 `es_subscribe` 并做运行时版本判断。事件带 `category: security`，同时投递给文件审计会话和遥测会话；主应用合并去重后保存在 `security-timeline.json`（7 天、3000 条）。

**遥测模式**：IPC 新增 `configureTelemetry(_:)`、`processSnapshot`、`connectionSnapshot`。开启遥测的会话让 NOTIFY 客户端常驻，但只订阅 EXEC / FORK / EXIT、行为与系统事件；文件事件只在有审计根目录时通过 `es_subscribe` 追加，最后一个根目录停止时 `es_unsubscribe`。`processSnapshot` 以 root 枚举全部进程：pid、ppid、uid、启动时间、可执行路径、前 16 个参数（每个截 256 字符）、签名 ID / Team ID / 平台标记 / 签名标志（ES 在 exec 时记录的优先，早于客户端的进程通过 Security 框架按运行代码读取并缓存，每次快照最多 40 次查询）、AI 归属与派生链、cwd / tty、监听端口（每 10 秒重扫）。快照 1 秒内复用；`connectionSnapshot` 枚举全部进程的 TCP / UDP socket（含 LISTEN 与未连接 UDP），2 秒内复用。主应用 AI 活动的「运行中的进程」与网络活动页在扩展可用时改用这两个快照，不可用时回退到 libproc / lsof，失败后 60 秒再试。

**订阅保护**：核心生命周期事件订阅失败才算失败；行为、系统和版本化事件分别订阅，单个类型不被内核接受不影响其他。

验收补充（只用虚构文件）：在 Agent 中执行 `ssh-add -l` 应出现 `socket` 事件，开启拦截后应被拒绝而 `ssh -T git@github.com` 仍可用；`sudo -n true` 应出现 `privilege` 事件并在受限命令拦截下被拒绝；向 `~/Library/LaunchAgents` 写入 plist 应被拒绝而 `ls` 该目录成功，系统设置里新增登录项应在「AI 活动 › 全部记录 › 安全时间线」中出现「新增启动项」；锁屏再解锁应在安全时间线中出现会话事件；「运行中的进程」应显示签名 Team ID 与 AI 归属，网络活动页状态应显示「审计扩展提供全机连接」。

### 2026-12-19 询问模式、自我防护、行为链与新增事件

**询问模式**（`AuditProtectionMode.ask`）：命中规则的 AUTH 请求用 `es_retain_message` 挂起，以 `auth-prompt` 事件交给主应用，主应用在屏幕右上角浮窗询问（不抢焦点、无键盘快捷键），经 IPC `answerPrompt` 回答。扩展按每条消息的 `deadline` 自行在截止前 2 秒（最长 45 秒）放行并记录 `timeout-allowed`；剩余时间不足 5 秒时不弹窗，直接放行并记录。同一 AI 根、同一规则（目录、文件、socket 模式、命令、进程或偏好设置域）的并发请求合并为一次询问；勾选「本会话记住」后，该 AI 根对该规则的后续请求按记住的答案直接回应，每分钟只记一条。保护客户端重建（策略变更、审计停止）前先放行全部挂起的请求，记住的答案随之清空。这改变了上文「处理器总是立即回应」：询问模式下回应在 `AuditPromptBroker` 的队列上完成。

**自我防护**（类别 `selfProtection`，默认不勾选，随保护模式生效）：AUTH_SIGNAL / AUTH_PROC_SUSPEND_RESUME / AUTH_GET_TASK 按目标进程的可执行文件做目标静音，只收到发往 AI Lock 主程序与审计扩展自身的请求（扩展自行补上自己的路径）；`launchctl kill` 这类经 launchd 发出的信号在消息版本 9 起按 instigator 归属。应用包与 `~/Library/Application Support/AILock` 只限写入，偏好设置文件读写均受保护。例外：`agent-hook-history.sqlite3`（含 -wal / -shm）由 AI 工具中运行的 AI Lock 钩子写入，策略字段 `writeExemptions` 放行；钩子与主程序是同一个可执行文件，所以发给 AI 进程树内进程的信号、挂起和任务端口请求不拦截，受保护的只有不在任何 AI 进程树中的 AI Lock 实例（实机验收中发现：否则 AI 调用记录写入失败，Agent 也无法结束超时的钩子）。`defaults` 经 cfprefsd 写入，所以 AUTH_EXEC 额外静音 `/usr/bin/defaults`，解析参数中的 write / delete / rename / import 与目标域（含 `-app`、plist 路径形式）。用 AppleScript 让应用退出、用户在系统设置中停用扩展不在范围内。

**行为链与新增事件（只记录 AI 进程树，除注明者外）**：

- `exec-downloaded`：curl / wget / scp 等下载工具在 AI 树中写入的文件（含 shell 重定向：写入发生在 exec 之后），被同一 AI 根移动、复制后仍追踪，10 分钟内被同一 AI 根执行（可执行文件、shebang 脚本或交给 shell / 解释器的脚本）即记录，详情含是否加过执行权限。自己编译后运行不在此列。
- `permission`：NOTIFY_SETMODE / SETOWNER / SETACL，只保留凭据路径、setuid / setgid 位、改属主为 root，以及给追踪中的下载文件改权限。
- `listing`：独立 NOTIFY 客户端只订阅 READDIR，用反向目标前缀静音只接收各本地账户的 `.ssh`、`.gnupg`、`.aws`、`.azure`、`.config/gcloud`；仅在有审计根目录时存在。
- `authorization`（全机安全事件）：NOTIFY_AUTHORIZATION_JUDGEMENT 中规则类为 user（需要用户认证）的授权，归属到 petitioner。
- 主应用对 AI 记录的文件修改另判：Shell 启动脚本、全局 Git 配置、Git 钩子（不含 `.sample`）、启动项目录，以及写入 `/Volumes` 下的外部卷或网络共享。
- 评估后未做：XPC_CONNECT（所有进程每秒连接大量系统服务，钥匙串读取已由 `security` 命令事件覆盖）；AUTH_MOUNT 与 `/Volumes` 写入拦截（Time Machine 等写入外部卷的流量都会经过 AUTH 处理器）。

验收补充（只用虚构文件）：保护选询问，Agent 读 `~/.ssh/ailock-test-key` 应弹窗，拒绝后命令收到 Operation not permitted，允许后成功，不回答约 45 秒内放行并记录「询问超时：已放行」；`cp -r ~/.ssh /tmp/x` 只弹一次。勾选自我防护并选拦截后，Agent 执行 `pkill AILock`、`defaults write com.laogu.ailock x -bool true`、`touch /Applications/AILock.app/x` 都应被拒绝，普通终端不受影响。Agent 执行 `curl -o /tmp/t.sh https://example.com && chmod +x /tmp/t.sh && /tmp/t.sh` 应出现 `permission` 与 `exec-downloaded`；`ls ~/.ssh` 应出现 `listing`；`echo >> ~/.zshrc` 应标「Shell 启动脚本」。

## Content Filter

NEFilterDataProvider 通过 `vendorConfiguration.policyData` 收取带 UUID 版本的规则；保留旧 `blockedHosts` 配置的读取兼容。至多 256 条全局精确主机/IP 和 128 条应用规则。拒绝通配符、URL、端口及畸形主机；无效配置启动失败。只读取连接元数据，不订阅或解密载荷。

应用规则包含准确签名标识与 10 位 Team ID，可阻断应用所有新连接或指定精确主机。选择 .app 时验证 Apple 签名链和所有架构；运行时用 `sourceAppAuditToken` 查询原始进程的动态签名，避免 PID 复用。身份不能核实时不匹配应用规则，全局主机规则仍生效。未签名或无开发团队标识的应用暂不支持；相同签名身份的不同版本共用规则。socket 端点可能是 IP，规则不保证覆盖域名的 DNS/CDN、代理和辅助进程，也不会主动断开已有连接。

健康 IPC 使用稳定 Objective-C 协议、同团队准确 Bundle ID 双向签名要求和至多 8 个连接。每 5 秒检查一次，3 秒请求超时，核对 running 与规则版本；首次显式保存后的运行规则更新前重新加载系统配置，确认来源、启用状态和 UUID 都匹配。重新连接只检查心跳，不把缓存旧规则写回。应用启动只对已嵌入、具备匹配签名与能力的 NE 构建恢复自己的已有健康监测，不自动安装或启用。

“过滤器故障时优先恢复联网”默认关闭：关闭时保留阻断并提示异常；开启时连续 3 次心跳异常才尝试停用自己的同版本配置，保存后读取复核，保留规则供手动重新启用。网络不可用或休眠打断连续异常计数。扩展另有 30 秒心跳租约：仅选择此选项时，仍在运行但与主应用失联的 provider 放行新连接，正常心跳回来后恢复规则；这不等同于移除系统过滤配置，且不保证 provider/系统自身崩溃时仍可恢复。心跳证明进程响应和规则一致，不能证明实际阻断、VPN 兼容或联网质量。

主应用通过 NEFilterManager 加载原配置、保存后读取核对；失败时检查当前来源、恢复并再次核对。原先未配置时用 removeFromPreferences，停用保留规则，不覆盖其他应用配置。授权和实机验收仍未执行。

健康服务使用 `NetworkExtension.NEMachServiceName = <TEAM>.com.laogu.ailock.filterprototype`。host 与 NE profile/实际签名都需包含同名 `com.apple.security.application-groups`；打包脚本和安装前检查会拒绝缺失项，打包时写入准确服务名。此配置须在开发者账号和真实签名设备验收，不能由本地无签名编译证明。

受控验收步骤见 [网络扩展验收清单](../docs/网络扩展验收清单.md)。

## 官方接口依据

- [System Extensions](https://developer.apple.com/documentation/systemextensions)
- [OSSystemExtensionRequest](https://developer.apple.com/documentation/systemextensions/ossystemextensionrequest)
- [NEFilterManager](https://developer.apple.com/documentation/networkextension/nefiltermanager)
- [NEFilterProviderConfiguration](https://developer.apple.com/documentation/networkextension/nefilterproviderconfiguration)
- `NSEndpointSecurityMachServiceName` 依据本机 Apple `man EndpointSecurity`；连接签名要求依据 macOS SDK `NSXPCConnection.h` 的公开 `setCodeSigningRequirement`（macOS 13+）。

## 2026-10-09 同类工具参考补强

增加 CREATE 和 WRITE 通知；WRITE 没有正文或字节数，不保证逐次系统调用完整覆盖。CREATE 表示系统交付的创建事件，不能直接作为创建成功证明。CLI 和 IPC 共用订阅清单。

事件详情及导出增加 ES 提供的 pidVersion、父 PID、签名 ID、Team ID、签名标志、平台程序标记和 OPEN 的原始 fflag（不是 POSIX O_* 值）。签名字段不是 AI 身份认证，父 PID 不代表已经建立可靠进程树。

敏感路径增加 Git、包管理器、GCloud、Kubernetes、Docker 和常见浏览器登录/会话/历史数据库及其 WAL/SHM 路径。标签只提示可能敏感，包含样例配置和公钥的误报仍需人工核实。
