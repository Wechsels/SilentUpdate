# SilentUpdate 2.2 · 架构与配置

## 进程边界

`SilentUpdate.exe` 是 .NET Framework 4.8 的 WinForms 托盘程序，内嵌 Windows PowerShell 模块、脚本和消息资源。界面读取本地 JSON，检查更新、手动维护、暂停和卸载共用部署后的 CLI。关闭窗口只隐藏界面；退出托盘会通过 `monitor.suspended` 停止接手新维护，等待维护锁和监控锁释放后关闭。已有计划任务在标记存在时直接返回；重新打开程序移除标记，保留原登录自启和暂停设置。

| 入口 | 用途 |
| --- | --- |
| `SilentUpdate.exe` | 首次部署并显示托盘图标；已有实例时打开窗口 |
| `SilentUpdate.exe --show` | 启动并打开设置 |
| `SilentUpdate.exe --exit` | 请求当前会话的托盘实例退出 |
| `SilentUpdate.exe --elevated-apply --elevation-token <token>` | 管理员模式 helper，仅由托盘以 `runas` 启动 |
| `silentupdate help` | 查看已部署的命令行入口及参数 |
| `silentupdate update --id <ID> [--id <ID> ...] --json` | 手动更新队列中勾选或指定的项目，并以 JSON 输出结果（最多 200 个不重复 ID） |
| `silentupdate config --json` | 查看补齐默认值后的有效配置 |
| `SilentUpdate.exe --self-test <report> --test-root <dir>` | 隔离自检；必须提供隔离 `--test-root`，拒绝受保护路径与重解析点；`--ui-smoke` / `--ui-qa` 同样校验隔离 |

托盘用会话互斥锁保证单实例，使用命名事件接收显示和退出请求。安装或升级时，`BackendService` 在临时目录展开资源，检查已有部署，调用 `install.ps1`，完成后清理本次临时目录。设置窗口和托盘保持响应。

默认计划任务 `SilentUpdate-Monitor` 以交互用户的有限权限（`Limited`）运行。开启管理员模式后，任务改为 `Highest`（详见下一节）。登录时触发，每 15 分钟检查一次；若已有实例，计划任务忽略本次启动。`wscript.exe` 调用 `scripts/start-hidden.vbs` 启动 `monitor.ps1`。`tray.json` 的 `autoStart` 默认为 `true`（首次运行默认开启登录自启并启用任务），与 `config.json` 的 `elevation.enabled`（默认 `false`）是两个独立设置；管理员模式下修改登录自启也通过 helper 请求 UAC。关闭登录自启会删除当前用户的 `Run` 值并禁用任务，已运行的进程仍可继续。需要马上暂停自动维护时，使用 `silentupdate pause`。

托盘通过 `scripts/set-monitor.ps1` 切换任务。安装、切换和卸载前都会核对任务调用的 `wscript.exe` 及运行目录下的启动脚本，避免操作其他同名任务。

## 管理员模式与提权边界

- **默认最低权限。** `elevation.enabled` 默认为 `false`，计划任务 `runLevel` 为 `Limited`，`install.json` 记录 `runLevel: "Limited"` 与 `elevated: false`。开启后 `runLevel` 为 `Highest`、`elevated: true`，仍以交互用户登录触发并保持 `IgnoreNew`。登录自启由 `tray.json` 的 `autoStart` 独立控制（默认 `true`），与管理员模式互不替代；管理员模式下修改登录自启仍需 UAC 授权。
- **旧版管理员后台需显式授权修复。** 配置已开启管理员模式，但 `install.json` 版本与当前 EXE 不一致、运行时文件不完整、任务元数据/权限不匹配或存在 `admin-repair-required.txt` 标记，且当前进程未提权时，`EnsureBackend` 不会自动提权安装，而是保留后台未就绪状态并提示。窗口显示 **授权修复后台** 按钮；只有用户点击后才通过同一 `runas` helper 明确请求 Windows UAC，完成后台升级、任务权限修复与结果校验；取消或失败会保留原设置，并在已修改时恢复原任务/自启/元数据（能安全恢复时），可再次点击重试。
- **同一 EXE 的 helper。** 保存管理员模式开关（或在管理员模式下切换开机自启）时，托盘以 `ShellExecute` + `runas` 启动当前 EXE：`--elevated-apply --elevation-token <32 位十六进制 token>`。helper 只接受无 token 或带合法 token 的这两种参数形式，不接受任意路径、test root 或环境覆盖；测试模式也拒绝进入 helper。
- **固定结果文件。** 结果只写入 `%LOCALAPPDATA%\SilentUpdate\elevation-result.json`，启动 helper 前先删除旧文件。内容包含 `ok`、`message`、`exitCode`、`elevated`、`enabled`、`token`、`testMode` 和时间戳。
- **helper 执行流程。** 确认进程已提权后，解压内嵌 payload、调用安装脚本、刷新运行时并校验 `install.json` 的 `runLevel` / `elevated`，读取结果文件核对 token、退出码、提权标志与开关值，再按 `tray.json` 的开机自启设置启停计划任务。托盘核对进程退出码、结果文件及元数据后才会提交设置。
- **取消与失败回滚。** 用户取消 UAC、等待超时或 helper 失败时，保留原设置并提示原因；若保存流程已写入 `config.json` 或 `tray.json`，仅在文件仍为本次写入内容时恢复原字节。管理员模式下非提权进程不会尝试注册 `Highest` 任务；安装脚本也会拒绝并给出明确错误。
- **CLI 自提权。** 开启管理员模式且当前未提权时，`silentupdate update` 会自动请求 UAC，并透传参数（包括重复 `--id` 与 `--json`）、子进程输出和退出码；非取消的退出码 `2` 按子进程结果原样返回。UAC 取消返回退出码 `2`，同一 PowerShell 会话内对完全相同的请求不再重复弹窗。`silentupdate uninstall` 仅在部署元数据或任务为 `Highest` 时这样做。`status`、`check`、`queue`、`history`、`logs`、`config` 等只读命令不弹 UAC，也不触发提权。
- **维护 guard。** 管理员模式已开启但当前进程未提权时，维护（包括指定 `--id` 的手动更新）以 `elevation_required` 阻塞，保留待处理队列与每日额度，不开始发现或安装，也不触发 UAC。发现、预览和其他只读检查不需要提权。
- **勾选与 `--id` 的边界。** 在队列中勾选项目或运行 `silentupdate update --id <ID> [--id <ID> ...] --json` 指定更新对象时，仍须经过权限与提权、安装范围、来源、白名单/排除和静默安装校验。未开启管理员模式时仍只接受已确认的 User 范围；管理员模式已开启但未提权时仍按 `elevation_required` 阻塞，需要 UAC 的调用仍受既有自提权与退出码规则约束。
- **更新范围。** 默认未开启管理员模式时只接受已确认的 User 范围，安装传 `--scope user`，并按 User 范围 ARP 校验版本。开启管理员模式后，已确认的 Machine 范围使用 `--scope machine` 并按 Machine ARP 校验；User 范围仍使用 `--scope user` 与 User ARP。未知范围默认仍被保守跳过；若显式关闭 `skipUnknownScope`，管理员模式下不传 `--scope` 并合并比较 User/Machine 两个范围的 ARP 版本。来源、排除、白名单、静默安装能力和冲突规则在所有模式下都不变。
- **边界。** Highest 任务仍绑定交互用户登录，不保存凭据、不安装常驻提权服务。SilentUpdate 不在启动时静默提权，仅在用户保存管理员设置、在管理员模式下修改登录自启或点击 **授权修复后台** 时通过 `runas` 请求 UAC。UAC 提示、组策略、安全软件拦截以及标准用户没有管理员凭据的情况都不受本程序控制。

## 构建与启动完整性

- `Build-Release.ps1` 将交付的 `dist\SilentUpdate.exe`、发布 ZIP 和验证解压出的 EXE 检查/提升到至少 Medium 完整性（RID ≥ 8192），并把 `exe`、`archive`、`extractedExe` 的级别写入 `build-info.json` 的 `integrity`；仍低于 Medium 时构建失败。
- 内嵌 payload 打包 `install.ps1`、`uninstall.ps1`、`VERSION` 以及 `src`、`scripts`、`resources` 目录，并排除仅用于本地发布仓库的 `scripts\Publish-GitHub.ps1`；该脚本仍保留在仓库中由发布流程直接调用，不随产品分发。
- 托盘在部署前读取当前进程完整性。低于 Medium（如从低完整性终端或工具启动）时拒绝部署，并提示“当前启动环境受限（低完整性）…请从资源管理器正常启动”。临时目录不可用或不可写时返回明确诊断，清理半成品而不影响已有部署。helper 也执行同样的完整性检查。

## 运行目录

新 EXE 部署到 `%LOCALAPPDATA%\SilentUpdate`。兼容旧安装时，托盘优先查找 `%ProgramData%\SilentUpdate`，再查找当前用户目录。直接运行源码中的 `install.ps1` 默认使用 ProgramData。请避免同时维护两套部署。

| 文件 | 内容 |
| --- | --- |
| `install.json` | 产品、版本、运行目录、任务、命令路径及 `runLevel` / `elevated` |
| `config.json` | 维护设置，`schemaVersion` 仍为 `1`，含 `elevation.enabled`（默认 `false`）、`winget.sources`（默认 `["winget"]`）和 `winget.excludedSources`（默认 `[]`） |
| `state.json` | 监控心跳、当前阶段、阻塞原因、队列和上次结果 |
| `control.json` | 暂停、UTC 截止时间、停止请求 |
| `history.json` | 逐包历史，默认保留最近 1,000 条 |
| `logs/silentupdate.log` | 运行日志，默认每 2 MiB 轮转，保留 5 个旧文件 |

托盘的 `tray.json` 和 `tray.log` 位于当前用户的 `SilentUpdate` 目录（`tray.json` 的 `autoStart` 默认 `true`、`hideTray` 默认 `false`），提权结果文件 `elevation-result.json` 也固定在当前用户目录。自启副本为 `%LOCALAPPDATA%\Programs\SilentUpdate\SilentUpdate.exe`，命令入口为 `%LOCALAPPDATA%\Microsoft\WindowsApps\silentupdate.cmd`。

## 配置示例

以下配置只允许在工作日晚上启动维护，每次最多处理两个包。请合并到现有 `config.json` 中；同名数组会整体替换。也可使用界面的「运行计划」和「更新策略」。

```json
{
  "schedule": {
    "window": {
      "enabled": true,
      "days": [1, 2, 3, 4, 5],
      "start": "22:00",
      "end": "07:00"
    },
    "maxPackagesPerRun": 2
  },
  "winget": {
    "includeIds": ["GitHub.GitHubDesktop", "Microsoft.VisualStudioCode"]
  }
}
```

- 自动时段默认关闭。以电脑本地时间计算，周日为 `0`，周六为 `6`。起点包含、终点不包含，二者不能相等。周五 22:00 开始的时段持续到周六 07:00。
- `maxPackagesPerRun` 默认为 `0`，表示不限。达到上限后保留剩余队列，下个监控周期可以继续。它限制每批数量，不限制整晚的总数。
- `includeIds` 默认为空，支持不区分大小写的通配符。来源、`excludeIds` 和 `excludeNamePatterns` 优先。后者是正则表达式。队列中的项目在执行前会按这一轮的规则重新筛选。
- `winget.sources` 默认为 `["winget"]`，`winget.excludedSources` 默认为 `[]`；名称不区分大小写，排除优先。升级不重写 `config.json`，旧版配置的 `excludedSources` 可能仍包含 `msstore`；手动启用 `msstore` 时需将其从 `excludedSources` 移除并加入 `sources`，并先在 WinGet 中由用户接受该来源协议。界面「更新策略 → Microsoft Store (msstore) → 一键准备 msstore」会执行相同修改，保存后生效。`winget` 为默认完整支持的来源；`msstore` 为可选手动启用，仅处理 WinGet 可发现更新的商店项目（按商店安装器类型与 Product ID 校验，不推断 ARP 范围、不传 `--scope`，仍受来源、排除、白名单和静默安装保护）；其他自定义或私有来源没有专门适配，须已在 WinGet 中配置并通过同一套校验。各启用来源独立发现，单个来源失败时保留成功来源结果并提示部分失败；执行前会跳过来自失败来源或存在跨来源歧义的候选（`source_unverified` / `ambiguous_source`），避免把未经确认的来源当作可信来源。
- `elevation.enabled` 默认为 `false`，与 `tray.json` 的 `autoStart`（默认 `true`）独立。通常通过「运行计划」的「以管理员权限运行更新」开关修改；保存时会在需要时请求 UAC，并校验 helper 结果及任务元数据；管理员模式下修改登录自启也调用同一 helper 请求 UAC。
- 监控默认每 60 秒读取配置。保存时先调用 `scripts/validate-config.ps1`，把临时文件交给与监控相同的验证器。若配置已被外部修改，界面会拒绝覆盖，需重新载入。未编辑的键会保留。
- 升级前请检查旧的 `safety.requireIdle`。若显式设为 `false`，2.0 起自动监控和包与包之间都会跳过空闲等待，可能在使用电脑时启动更新。需要空闲保护时请保持默认值 `true`。

## 安全加固与版本核验

- **winget 可执行文件路径信任。** 默认只接受 `%LOCALAPPDATA%\Microsoft\WindowsApps\winget.exe` 的应用执行别名（须指向 `Microsoft.DesktopAppInstaller_*`）或受信任的系统路径（带有效 Microsoft 签名的 `System32`/`SysWOW64` 可执行文件），拒绝 PATH 劫持、重解析点/符号链接与非受信任目录中的 `winget.exe`。`winget.allowUntrustedPath` 默认为 `false`；`winget.trustedPaths` 默认为空数组，条目必须是绝对文件路径。仅当 `allowUntrustedPath` 为 `true` 且解析到的规范化完整路径与 `trustedPaths` 中某项匹配（不区分大小写）时才额外信任该路径；`allowUntrustedPath=true` 单独不会放行任意路径，`trustedPaths` 也不能绕过重解析点检查。被拒绝时报 `error.winget_untrusted_path`，提示先安装官方 WinGet 或显式配置上述项。仅应在隔离测试（例如 `tests\Test-IntegrationManual.ps1` 的编译 `winget.exe` 替身，其工作区配置只信任替身的绝对路径）或明确自管的 WinGet 路径下启用。
- **版本判定与错误码。** `downgrade_blocked`：候选/队列/手动指定的目标版本低于已安装版本（两边均为可解析且非 `Unknown` 的版本号）时硬拒绝，不调用安装器，也不因管理员模式绕过。安装后核验：实际版本低于更新前版本记 `version_downgrade`；任一版本号无法解析记 `version_unparseable` 且不判成功；ARP 版本未变化但检测到版本证据不一致（如 `winget list` 与 ARP 不同或安装文件版本已更新，疑似 ARP 记录陈旧）记 `version_unverified_stale_arp` 并需人工确认；其他版本未变化记 `version_not_changed`，低于目标版本记 `version_mismatch`。
- **输出文本成功判定。** `winget.allowOutputOnlyVerification` 默认为 `false`：无法读取安装后版本时，即使退出码为 0 也不会仅凭输出文本判成功，而记为 `version_unverified`。设为 `true` 后，仅当输出包含明确的 WinGet 成功文本（如 `Successfully installed` / `successfully upgraded`）才以 `winget_output` 作为低置信度成功依据；这是显式降低核验强度的选项。
- **陈旧 ARP 例外名单。** `winget.acceptStaleArpIds` 默认为空数组，条目为非空 ID（精确、不区分大小写匹配，不支持通配符）。仅对列表中的包 ID，把 `version_not_changed` 或 `version_unverified_stale_arp` 接受为成功并在结果中记录原始错误码；默认不豁免。`winget.staleArpReviewThreshold` 默认为 `2`（整数，范围 1–100），连续多次版本未变化的项目达到阈值后标记为需要人工复核。
- **私有脚本白名单。** `src\SilentUpdate\SilentUpdate.psm1` 只按 `SUPrivateScriptAllowList` 显式列表加载私有脚本，不按通配符扫描。新增 `src\SilentUpdate\Private\*.ps1` 时必须同步把文件名（保持字母顺序）加入该清单，否则模块不会执行该脚本，只忽略并记录警告日志事件 `module_unexpected_scripts`；清单中的文件缺失或为目录/重解析点时模块导入直接失败（fail-closed）。

## 从发现到安装

1. 自动监控检查停止、暂停、维护时段、管理员模式提权状态和空闲要求。默认空闲 30 分钟，要求接通电源、CPU 低于 50%、磁盘忙碌率低于 80%、可用内存至少 2,048 MB，且网络可用、没有冲突任务。计算和传输进程按进程名识别，常驻同步软件可能让维护一直等待，可在「安全条件」调整。
2. 每个本地自然日最多完成一次全量发现，失败后默认等 30 分钟再试。`silentupdate check --json` 只返回 `DiscoverySucceeded`、错误信息、`All`、`Eligible`、`Skipped`、`PartialDiscovery` 和 `FailedSources` 等预览数据，不消耗每日额度，也不会请求 UAC。部分来源失败时仍返回成功来源的可用结果并保留失败来源错误；「检查结果」明确标注部分来源失败，可用结果为空不代表全部软件均为最新。
3. `Winget.ps1` 按 `winget.sources` 逐一查询来源，并跳过 `winget.excludedSources` 中的名称（排除优先）；单个来源报错、超时、输出无法识别或提示需要接受来源协议时记录该来源错误并继续其他来源，只有全部启用来源失败才判定发现失败，无启用来源返回 `no_enabled_sources`。每个来源独立调用 `winget upgrade --source <name>`；非 `msstore` 项目通过卸载注册表判断范围，再用 `winget show` 检查适用性及安装器类型。默认跳过无法确认的项目。类型名单只能估计静默能力，第三方安装器仍可能显示窗口。`msstore` 项目按商店安装器类型与 Product ID 校验，不通过 ARP 推断用户/机器范围，也不传 `--scope`。安装命令使用精确 ID、目标版本、指定来源、`--silent`、`--disable-interactivity`，并自动接受软件包协议；只有 `winget` 源自动接受来源协议，其他来源（如 `msstore`）的来源协议须先在 WinGet 中由用户接受，否则该来源在发现或检查阶段报告 `agreement_required`。范围参数与校验按上文规则选择：默认只使用 `--scope user` 与 User ARP，管理员模式对已确认 Machine 使用 `--scope machine` 与 Machine ARP。安装后通过 ARP 及必要时的 `winget list` 核对实际版本（兼容带版本号的显示名，如 WinRAR 7.30）：退出码为 0 但版本未变化，或低于目标版本且不高于原版本，记为 `version_not_changed`；低于目标但高于原版本记为 `version_mismatch`；无法读取实际版本时仅 WinGet 明确输出成功提示才接受，否则记为 `version_unverified`，失败项留在队列按退避重试。普通 `.exe` 未声明静默开关时跳过；内置唯一严格静默能力记录限定为 `winget` 源、`RARLab.WinRAR` 7.30.0、发布者 `win.rar GmbH`、安装器类型 `exe` 及英文 x64 安装器哈希 `fd96b506f92e06f5875734f7804ac8352058b892e547f6809f5c9946b83730b5`（静默开关 `-s1` 仅作上游清单证据，不向命令注入 `--override`/`--custom`，不忽略安全哈希）。其他版本、发布者、安装器类型或哈希保持 `unverified_exe`，默认 `skipUnsafeInstaller` 下跳过。
4. 维护互斥锁串行化手动和自动执行。每次只启动一个包。自动维护中检测到用户活动、暂停或时段结束时，当前安装可以完成，剩余项目保留。默认不请求关闭进程；`interruption.safeCancelPackageIds` 仅允许尝试正常关闭窗口。单包默认超时 45 分钟，超时后记录进程并中断本轮。
5. 失败项默认从 180 分钟开始指数退避，最长 1,440 分钟，每日最多尝试 3 次。手动 `silentupdate update` 可跳过空闲、暂停、维护时段和包重试等待，仍遵守停止请求、资源检查、冲突检测、批量和每日上限。队列中勾选的项目或 `silentupdate update --id <ID> [--id <ID> ...] --json` 指定的项目仍受同样的权限与提权、安装范围、来源、策略和静默安装保护。`--id` 值必须为安全格式（字母数字开头，允许 `._+-`，每项最长 200，最多 200 个不重复 ID；重复项忽略并记入 `Duplicates`）；未知 ID（`unknown_id`）、不可选或被策略/来源排除、来源未验证（`source_unverified`）以及跨来源或重复发现行歧义（`ambiguous_source` 等）会进入 `Skipped` 且不安装。逐项部分失败返回 `Outcome: partial_success`、`Success: false` 和退出码 `1`，失败项与未勾选项保留在队列中；不带 `--id` 的 `silentupdate update [--json]` 仍按原方式处理队列或到期的发现任务并输出 JSON。JSON 响应包含 `Success`、`RequestedIds`、`SelectedIds`、`Duplicates`、`Skipped`、`Results`、`PartialDiscovery`、`FailedSources` 和计数。

`silentupdate pause --minutes 90` 将截止时间写为 UTC；可选范围为 1 至 10,080 分钟。不带参数则持续暂停至 `resume`。暂停状态在读取时检查到期，重新启动程序后仍有效。

## 升级、恢复与卸载

升级前先备份运行目录、退出旧托盘并等待安装完成。从 2.1.0 或更早版本升级时，升级验证安装标记、路径、配置和命令文件，等待监控与维护释放互斥锁，再分阶段替换 `modules/SilentUpdate`、`scripts` 和 `resources`；原有 `config.json`、`state.json`（含待处理队列）、`history.json`、`control.json` 和 `tray.json`（含默认开启的登录自启）保留，升级不重写原配置文件，缺少的配置项只在内存中补齐（旧配置的 `winget.excludedSources` 若仍包含 `msstore` 会原样保留；缺少 `elevation.enabled` 的旧配置补为 `false`，2.1.0 中已开启的 `true` 保留），配置结构 `schemaVersion` 仍为 `1`。安装流程在核对现有计划任务归属（`wscript.exe` 指向该运行目录的 `scripts\start-hidden.vbs`）后重新注册 `SilentUpdate-Monitor`，并保留管理员模式对应的 `Limited` / `Highest` 权限与 `IgnoreNew` 设置；不覆盖无关同名任务。管理员模式开启时，非提权升级不会在首次启动时自动提权安装：窗口显示「授权修复后台」，用户点击后才明确请求 UAC 并通过 helper 完成后台升级/修复，取消可再次点击重试；也可由管理员终端运行新 EXE，helper 会在提权后完成升级并保持任务权限。

若升级或卸载提示繁忙，请等正在执行的任务完成后重试。配置错误可在「关于」中打开 `config.json` 修复。若提示目录归属不明或存在重解析点，请核对真实路径和备份，避免直接删除该目录。

「关于 → 完整卸载」会移除匹配的任务、命令入口和运行目录，成功后清理托盘自启与程序副本。仅执行 `silentupdate uninstall` 会卸载后端；管理员模式下若任务为 `Highest` 会自动请求 UAC。桌面用户请从界面完整卸载。下载目录中的原 EXE 由用户自行保管。
