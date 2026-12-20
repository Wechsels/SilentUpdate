# SilentUpdate

Windows 无感智能后台软件更新系统：一个约 130 KB 的原生托盘程序 + 内嵌的 PowerShell/winget 维护后端。电脑使用时让路，电脑空闲且安全时逐个更新软件；用户回来时不启动新项目，也绝不强制结束正在运行的安装。

项目主页：<https://github.com/Wechsels/SilentUpdate>

当前版本：`1.1.0`

![SilentUpdate 概览](docs/images/01-overview.png)

## 下载与启动

从 GitHub Releases 下载 `SilentUpdate-v1.1.0-win.zip`，解压后直接运行 `SilentUpdate.exe`：

1. 程序启动后进入系统托盘，不弹出主窗口，也不弹出更新通知。
2. 首次运行会从 EXE 内嵌资源中解压后台组件并完成部署，无需管理员权限。
3. 新安装默认使用 `%LOCALAPPDATA%\SilentUpdate` 作为运行目录；若检测到旧的 `C:\ProgramData\SilentUpdate` 部署，会原地升级并保留配置、历史、日志和队列。
4. 双击托盘图标或再次运行 `SilentUpdate.exe` 打开完整设置界面。
5. 右键托盘图标可打开设置、立即检查、立即维护、暂停/恢复、切换开机自启，或仅退出托盘程序。
6. 在“常规与安全”中可关闭托盘图标：程序仍继续后台运行，再次运行 `SilentUpdate.exe` 会唤出设置窗口。

发布包只有一个可执行文件和文档，EXE 同时内嵌后端、默认消息资源和应用图标，不依赖 .NET 8 或额外安装器；Windows 10/11 自带的 .NET Framework 4.8 即可运行。

## 设置界面

| 概览 | 常规与安全 |
| --- | --- |
| ![概览](docs/images/01-overview.png) | ![常规与安全](docs/images/02-general-safety.png) |

| 更新策略 | 历史与日志 |
| --- | --- |
| ![更新策略](docs/images/03-update-policy.png) | ![历史与日志](docs/images/04-history-logs.png) |

界面功能：

- **概览**：后台阶段、用户空闲、电源、待处理队列、上次维护、当前安装、运行/日志路径；检查、维护、暂停/恢复与刷新。
- **常规与安全**：登录后自动启动、隐藏托盘、空闲阈值、检查周期、AC/CPU/磁盘/网络开关、采样窗口、内存阈值、网络 URL、计算/传输/安装冲突进程名。
- **更新策略**：winget 来源、排除来源、静默安装器类型、用户作用域边界、排除 ID/正则、安全取消白名单、单包超时、失败退避和每日尝试上限。
- **历史与日志**：最近历史表格（时间、状态、软件、目标版本、原因；悬停查看完整详情）和最近 200 行日志。
- **关于与卸载**：版本、运行目录、计划任务、程序副本、项目链接、打开目录/配置以及完整卸载。

修改设置后写入正式 `config.json`，监控下一周期自动重新加载。常规设置页的“保存设置”同时保存安全配置与托盘/自启选项。

## 托盘与开机自启

- 托盘程序使用 `Local\SilentUpdate.Tray.Instance.*` 互斥锁保证单实例；第二次启动通过命名事件唤醒已有实例。
- “登录后自动启动”默认开启：把程序复制到 `%LOCALAPPDATA%\Programs\SilentUpdate\SilentUpdate.exe`，写入当前用户 `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`，并启用/运行 `SilentUpdate-Monitor` 计划任务。
- 关闭开机自启会删除当前用户 `Run` 项并禁用后台计划任务；当前正在运行的进程和安装不会被强杀。
- 关闭“隐藏系统托盘图标”后不显示通知区图标；程序进程、键盘/鼠标事件唤醒和后台维护仍然有效。
- “退出托盘程序”只退出托盘 UI，后台维护计划任务继续运行。

## 命令行管理

托盘程序安装后端后同样提供 `silentupdate` 命令：

```powershell
silentupdate status
silentupdate check
silentupdate update
silentupdate history
silentupdate logs -n 100
silentupdate pause
silentupdate resume
silentupdate config
silentupdate uninstall
silentupdate help
```

所有命令输出中文。`check` 只读调用 winget，不安装任何软件；`update` 是手动维护，会跳过“等待空闲”条件，但仍检查 AC 电源、CPU、内存、磁盘、网络、计算进程和安装冲突。`pause` 只暂停自动维护，已经启动的安装不会被强制结束。

## 构建与开发

```powershell
cd D:\Codex\AgentSandbox\SilentUpdate

# 编译 dist\SilentUpdate.exe、发布 zip 和 SHA256SUMS.txt
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\Build-Release.ps1

# 完整发布测试：重复构建、MOTW/签名状态、自检、默认/紧凑/宽屏 UI 冒烟、托盘集成测试、12 项后端测试
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1

# 仅运行后端测试
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

从源码直接部署 PowerShell 后端：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\uninstall.ps1
```

发布前先提交工作区并登录 GitHub CLI：

```powershell
gh auth login
.\scripts\Publish-GitHub.ps1
```

脚本会创建或使用 `Wechsels/SilentUpdate`、运行完整测试、推送 `main` 与 `v1.1.0` 标签，并上传 EXE、zip 和校验和。仓库内的 GitHub Actions 也会在推送与标签时执行相同测试并创建 Release。

## MOTW（Zone.Identifier）与代码签名

Windows 在浏览器下载的文件上写入 NTFS 备用数据流 `Zone.Identifier`（Mark of the Web）。未带可信 Authenticode 签名的 EXE 带 MOTW 启动时，Attachment Manager 会显示“打开文件 - 安全警告：无法验证发布者”。这与 SmartScreen 信誉拦截不同；`Unblock-File` 只删除 MOTW，不会创建数字签名，也不会提升 SmartScreen 信誉。

构建脚本 `build/Build-Release.ps1` 现在会：

- 仅对本次输出目录 `dist` 中明确生成的 `SilentUpdate.exe` 和发布 ZIP 调用 `Unblock-File`。
- 通过 `build/Build-Common.ps1` 拒绝处理输出根目录之外的任何文件。
- 把 ZIP 解压到临时校验目录，确认内部 EXE 哈希一致且没有 `Zone.Identifier`。
- 在 `dist/build-info.json` 中明确写入 MOTW 结果和 Authenticode 状态：开发构建未配置证书时固定为 `NotSigned`，不会误报为已签名。
- 不修改 Defender、SmartScreen、Attachment Manager、注册表策略，也不自动安装或信任自签名根证书。

托盘程序把自身复制到 `%LOCALAPPDATA%\Programs\SilentUpdate\SilentUpdate.exe` 作为开机自启副本时，会定向删除该副本继承的 `Zone.Identifier`，不会处理其他文件。

发布包上传到 GitHub 后，用户下载时浏览器仍可能在用户电脑上创建**新的** MOTW；构建阶段无法提前清除别人机器上尚未产生的 ADS。要从根本上避免未知发布者弹窗，需要受信任 CA 签发的 Authenticode 证书：

```powershell
# 方式一：PFX（密码放环境变量，不写入脚本和日志）
$env:SILENTUPDATE_SIGN_PFX = 'D:\secure\silentupdate-codesign.pfx'
$env:SILENTUPDATE_SIGN_PFX_PASSWORD = '从安全凭据读取的密码'
.\build\Build-Release.ps1 -RequireSignature

# 方式二：当前用户证书存储中的代码签名证书
$env:SILENTUPDATE_SIGN_CERT_THUMBPRINT = '证书指纹'
.\build\Build-Release.ps1 -RequireSignature

# 可选：自定义 RFC 3161 时间戳服务
$env:SILENTUPDATE_TIMESTAMP_URL = 'http://timestamp.digicert.com'
```

没有正式证书时直接运行 `Build-Release.ps1` 仍会生成可用的开发构建并输出 `Authenticode: NotSigned` 提示；`-RequireSignature` 会在缺少凭据时明确失败。GitHub Actions 也支持 `SIGNING_PFX_BASE64` / `SIGNING_PFX_PASSWORD` 密钥，在测试通过后重建并签名正式发布 EXE。

## 核心行为

### 启动与生命周期

- 计划任务在用户登录时启动，并额外每 15 分钟触发一次恢复检查。
- 任务设置 `MultipleInstances=IgnoreNew`，加上命名互斥锁双重防止多实例。
- 任务由 `wscript.exe //B //Nologo` 调用 `start-hidden.vbs`，再由 `-WindowStyle Hidden` 的 Windows PowerShell 运行监控，不显示控制台窗口。
- 任务失败时最多自动重启 3 次，间隔 1 分钟；执行时间不限。
- 任务允许在电池上存在以便监控状态，但维护开始前会检查 AC 电源。
- 任务不会设置唤醒计时器，不会把电脑从睡眠中唤醒。

### 空闲检测

通过 Win32 API `GetLastInputInfo` 获取当前交互会话最后一次键鼠输入时间。默认连续 30 分钟无输入才成为维护候选，监控每 60 秒评估一次。

- 用户恢复操作：立即停止启动后续软件。
- 正在运行的安装：不调用 `Stop-Process`、`taskkill` 或 `TerminateProcess`；等待其自然结束。
- 中断后：已完成项写入历史，当前失败项和剩余项保存到 `state.json` 的队列。
- 下次重新满足空闲与安全条件：继续队列，不必重新完整检查。
- 如果维护前或两个软件之间键鼠恢复，本次维护直接让路，不启动任何新包。

`interruption.safeCancelPackageIds` 默认是空列表。只有显式加入的软件 ID 才会在中断时调用 `Process.CloseMainWindow()` 发送正常关闭请求；该调用失败或进程不支持时继续等待，绝不强杀。Winget CLI 没有跨安装器通用、可验证的安全取消接口，因此保守默认是不请求取消。

### 维护前安全检查

默认阈值如下，全部位于 `config.json`：

| 检查 | 默认规则 | 暂停原因代码 |
| --- | --- | --- |
| 用户活动 | 空闲少于 30 分钟 | `user_active` |
| 电源 | 未接通 AC | `on_battery` |
| CPU | 3 个 1 秒窗口的平均负载不低于 30% | `cpu_high` |
| 内存 | 可用内存低于 2048 MB | `low_memory` |
| 磁盘 | 3 个 1 秒窗口中最忙物理磁盘平均负载不低于 80% | `disk_high` |
| 网络 | 无法 HTTPS 访问 winget 源 CDN | `network_unavailable` |
| 计算任务 | 发现配置中的 VASP 等进程名 | `compute_process` |
| 文件传输 | 发现 robocopy、7-Zip、WinSCP 等进程 | `file_transfer` |
| 安装冲突 | `msiexec`、TiWorker、Windows Update 服务等 | `installer_conflict` |
| 探针失败 | 无法确认关键状态时保守暂停 | `*_probe_failed` |

CPU 与磁盘使用 `Win32_PerfRawData_*` 原始计数器，在时间窗口内计算增量，不依赖瞬时值。每个软件启动前都会重新检查，避免两个软件之间开始 VASP 计算或用户恢复操作。

### Winget 更新策略

1. 每天最多执行一次完整发现，来源与排除项由配置控制。
2. 默认只查询 `winget` 源，排除 `msstore`。
3. 自动跳过驱动、固件、VC++ Redistributable、.NET、Windows App Runtime、WebView2 Runtime 等系统组件和驱动。
4. 通过卸载注册表项判断软件属于 `HKCU` 还是 `HKLM`。
5. 默认只自动更新能确认属于当前用户作用域的软件。机器级软件需要管理员权限，会触发 UAC，因此记录为 `scope_machine` 并跳过。
6. 无法确认作用域的软件记录为 `scope_unknown` 并跳过。
7. 用 `winget show` 检查安装器类型。默认只允许 `msi`、`wix`、`burn`、`inno`、`nullsoft`、`nsis`、`msix`、`msixbundle`、`appx`、`portable`；`exe` 清单未证明静默能力、类型为 `null` 或无法检查时跳过。
8. 每个包单独调用：

   ```text
   winget upgrade --id <Id> --exact --version <Available> --source <Source>
     --scope user --silent --accept-package-agreements --accept-source-agreements
     --disable-interactivity --output-locale en-US
   ```

   不传 `--allow-reboot`，不调用 `--all`，不更新其他软件。
9. 每个包读取 HKCU 卸载项记录更新后版本；退出码、十六进制错误码、错误摘要、耗时和尝试次数写入历史。
10. 单包失败、抛异常、超时只影响该包，其他到期项继续执行。

> 机器级软件被跳过是刻意的安全边界。注册提升权限的计划任务或弹出 UAC 都会破坏“无感”和最小权限原则。

### 失败重试与每日限制

- `schedule.maxFullRunsPerDay` 固定为 1，配置为其他值会被判为无效。
- 新的一天优先重新完整发现，再处理仍可升级的项目。
- 失败项目进入指数退避：默认 180 分钟、360 分钟，最大 1440 分钟。
- 同一软件每天最多尝试 3 次；达到上限后冷却到次日 05:00，新一天由完整发现重新评估。
- 中断后的 `pending` 项没有冷却，下一次满足空闲和安全条件即可继续。
- 单个安装超过 45 分钟会被记录为 `package_timeout`，但不强杀进程；`state.json` 保存 PID 和 `orphanProcess`，在进程自然结束前安全检查会持续暂停。

### 配置

修改运行目录中的 `config.json`（新安装默认是 `%LOCALAPPDATA%\SilentUpdate\config.json`，旧部署可能是 `C:\ProgramData\SilentUpdate\config.json`）后无需重启任务，也可以直接在设置界面修改。监控每个周期重新读取配置；配置无效时进入 `config_error` 并暂停维护，修复后自动恢复。可用 `silentupdate config` 查看当前生效配置和路径。

主要配置段：

| 配置段 | 说明 |
| --- | --- |
| `monitor` | 60 秒周期、30 分钟空闲阈值、启动延迟、15 分钟任务恢复周期、维护锁等待时间 |
| `safety.cpu` | 开关、阈值、采样次数和采样间隔 |
| `safety.memory` | 开关和最低可用内存 MB |
| `safety.disk` | 开关、阈值、采样次数和采样间隔 |
| `safety.network` | 开关、HTTPS 探测 URL 列表、超时 |
| `safety.compute` | 计算进程名列表，默认含 `vasp`、`vasp_std`、`vasp_gam`、`vasp_ncl`、LAMMPS、Gaussian、ORCA、CP2K、Quantum ESPRESSO |
| `safety.transfer` | 大量文件传输/压缩进程名列表 |
| `safety.conflicts` | 安装器/Windows Update 进程名、服务名、是否检查 winget 命令行 |
| `winget.sources` / `excludedSources` | 要查询和要排除的 winget 来源 |
| `winget.excludeIds` | 通配符形式的软件 ID 排除列表 |
| `winget.excludeNamePatterns` | 名称/ID 正则排除列表（用于驱动和系统组件） |
| `winget.allowedSilentInstallerTypes` | 允许自动更新的静默安装器类型 |
| `winget.onlyUserScope` / `skipUnknownScope` / `skipUnsafeInstaller` | 安全边界开关，默认均为 `true` |
| `winget.packageTimeoutMinutes` | 单个安装等待上限，默认 45 分钟 |
| `schedule.retry` | 退避、每日最大尝试次数和发现失败冷却 |
| `interruption` | 进程轮询间隔和允许安全取消的软件 ID 列表 |
| `logging` | 单文件字节上限（默认 2 MB）和保留的轮转文件数（默认 5） |
| `history.maxEntries` | 历史记录最大条数，默认 1000 |
| `install.commandDirectory` | 可选的自定义 CLI shim 目录；默认 `%LOCALAPPDATA%\Microsoft\WindowsApps` |

配置数组会按原样使用；缺少的字段会自动从内置默认值补齐。JSON 不允许注释和尾随逗号。

## 状态、日志与历史

`state.json` 保存：

- 监控 PID、启动时间、心跳与最近周期时间
- 当前阶段、进入空闲时间、最近暂停原因和最近探测快照
- 上次完整发现日期、队列、待重试项、当前安装包
- 超时后仍存活的安装进程 PID
- 最近一次维护汇总

`silentupdate.log` 记录：

- 系统启动时间（UTC 字段 `boot_time_utc`）
- 进入空闲与用户恢复活动
- 维护开始、暂停原因、中断和结束
- 每个软件的名称、ID、更新前后版本、尝试次数
- 是否成功、退出码、错误代码和错误摘要
- 调度跳过原因、计划任务注册/移除、安装/卸载

日志超过 `logging.maxFileBytes` 后轮转为 `.1`、`.2` 等，最多保留 `logging.maxFiles` 个历史文件。

`history.json` 每条记录包含状态（`success`、`failed`、`skipped`）、软件 ID/名称、来源、原版本、目标版本、更新后版本、退出码及十六进制值、原因代码、错误文本、开始/结束时间、耗时、尝试次数和是否因用户活动中断。

## 项目结构

```text
SilentUpdate/
├─ VERSION
├─ install.ps1
├─ uninstall.ps1
├─ LICENSE
├─ build/Build-Release.ps1
├─ app/SilentUpdate.Tray/
│  ├─ Program.cs
│  ├─ TrayApplicationContext.cs
│  ├─ SettingsForm.Core.cs
│  ├─ SettingsForm.Pages.cs
│  ├─ BackendService.cs
│  ├─ AppEnvironment.cs
│  ├─ Theme.cs
│  ├─ JsonUtil.cs
│  ├─ NativeMethods.cs
│  ├─ SelfTest.cs
│  ├─ AssemblyInfo.cs
│  └─ app.manifest
├─ scripts/
│  ├─ silentupdate.ps1
│  ├─ monitor.ps1
│  ├─ start-hidden.vbs
│  └─ Publish-GitHub.ps1
├─ resources/messages.json
├─ src/SilentUpdate/
│  ├─ SilentUpdate.psd1
│  ├─ SilentUpdate.psm1
│  └─ Private/
│     ├─ Config.ps1
│     ├─ State.ps1
│     ├─ Logging.ps1
│     ├─ History.ps1
│     ├─ Probes.ps1
│     ├─ Winget.ps1
│     ├─ Maintenance.ps1
│     ├─ Monitor.ps1
│     ├─ Scheduler.ps1
│     ├─ Cli.ps1
│     └─ Install.ps1
├─ tests/
│  ├─ Run-Tests.ps1
│  ├─ Run-Release-Tests.ps1
│  └─ LockHolder.ps1
├─ .github/workflows/release.yml
└─ docs/
   ├─ ARCHITECTURE.md
   ├─ TEST_REPORT.md
   ├─ RELEASE_NOTES_v1.1.0.md
   └─ images/
```

## 测试

完整发布测试使用 Windows PowerShell 5.1，覆盖托盘程序与后端，默认使用隔离运行目录和临时计划任务：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1
```

仅运行后端测试：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
```

- **发布测试链（18 项）**：重复编译、MOTW 定向清理与目录边界、ZIP 解包无 MOTW、签名状态如实报告、无全局安全策略改动、EXE 体积、SHA-256、自检、默认/紧凑/宽屏 8 张 UI 截图、设置保存、内嵌后端启动、托盘后台运行、开机自启副本/值、单实例 `--show`、关闭隐藏后再次显示、优雅退出、资源清理。
- **后端测试链（12 项）**：空闲 API 与阈值、全部安全暂停条件、无害 `vasp_std.exe` 进程名实测、AC/网络实测、winget 实测发现、配置与状态持久化、winget 输出解析与作用域识别、日志轮转与历史裁剪、单包失败隔离与重试上限、用户活动中断与恢复、跨进程单实例互斥、临时部署的安装/重装/卸载幂等性。

详细结果与正式部署验证见 [docs/TEST_REPORT.md](docs/TEST_REPORT.md)。

## 故障排查

### 后台任务未运行

```powershell
silentupdate status
Get-ScheduledTask -TaskName SilentUpdate-Monitor | Format-List State,Principal,Settings
Get-ScheduledTaskInfo -TaskName SilentUpdate-Monitor
Start-ScheduledTask -TaskName SilentUpdate-Monitor
silentupdate logs -n 80
```

- `State=Ready` 且没有监控进程：运行 `Start-ScheduledTask`，然后看日志中的 `monitor_error`。
- `LastTaskResult` 为非零：在“事件查看器 → 应用程序和服务日志 → Microsoft → Windows → TaskScheduler → Operational”中按时间查看。
- 常见原因是 `config.json` 无效；错误写入 `state.json` 的 `lastPauseReasons` 和日志。

### 一直显示“检测到用户键鼠活动”

- 确认阈值：`config.json` 的 `monitor.idleThresholdMinutes` 默认 30。
- `GetLastInputInfo` 只观察当前交互式 Windows 会话；远程桌面、远程控制软件、触控板或某些外设注入输入都会重置空闲时间。
- 运行 `silentupdate status`，将显示的实际空闲秒数与阈值比较。

### 一直因 CPU、内存或磁盘暂停

- 默认 CPU 30%、可用内存 2048 MB、磁盘 80%，均按 3 秒窗口计算。
- 临时放宽时修改 `safety.cpu.thresholdPercent`、`safety.memory.minimumAvailableMB`、`safety.disk.thresholdPercent`。
- 保持采样次数至少 2，避免瞬时波动导致频繁切换。
- 查看 `state.json` 的 `lastEvaluation` 获取最近一次 CPU、内存、磁盘数值及暂停原因。

### 被 VASP 或其他计算进程暂停

- 默认匹配 `vasp`、`vasp_std`、`vasp_gam`、`vasp_ncl`、`lammps`、`lmp`、`g16`、`g09`、`orca`、`cp2k`、`pw.x`、`cp.x`。
- 新计算程序可加入 `safety.compute.processNames`，使用不带 `.exe` 的进程名。
- 这是可靠性优先设计：检测到计算进程时宁可跳过维护。

### 一直提示安装冲突

- Windows Update 或 Defender 后台维护时出现 `TrustedInstaller`、`TiWorker`、`MoUsoCoreWorker` 是正常冲突，应等待其自然结束。
- `service:msiserver` 或 `service:wuauserv` 运行表示 Windows Installer/Windows Update 正在工作。
- winget 会忽略仅有消息窗口的后台进程，只把命令行含 `install/upgrade/uninstall/add/remove` 的 winget 进程视为冲突。

### winget 找不到或检查失败

```powershell
winget --version
winget source list
winget upgrade --include-unknown --source winget --accept-source-agreements --output-locale en-US
silentupdate check
```

- 确认“应用安装程序”和 winget 可用，且 `winget` 源已启用。
- 网络检查默认访问 `https://cdn.winget.microsoft.com/cache/source.msix`；代理或防火墙阻止时需要调整 `safety.network.probeUrls` 或系统代理。
- 发现失败默认冷却 30 分钟，不会每 60 秒无限打网络。

### 软件全部显示“机器级安装需要管理员权限”

这是预期行为。为避免无提示 UAC 弹窗，任务以 Limited 权限运行，只更新 `HKCU` 用户作用域软件。机器级软件可在方便时手动运行 `winget upgrade --id <ID>` 并由用户确认 UAC。

不建议把任务改成管理员或 SYSTEM；那会允许后台进程触达系统级安装，违背最小权限。

### 软件显示“无法确认可静默安装”

- `winget show --id <ID> --exact --source winget --output-locale en-US` 可查看 `Installer Type`。
- 默认允许已具有可靠静默参数约定的安装器类型。
- 不要为了提速把 `exe` 或 `null` 加入 `allowedSilentInstallerTypes`，除非已核实该软件清单明确提供静默参数。
- 只想排除某个可安全静默升级的软件时，把其 ID 或 ID 通配符加入 `winget.excludeIds`。

### 安装或卸载提示正在等待维护结束

- 说明有安装程序正在运行。SilentUpdate 不会强制结束，45 秒内未结束就放弃本次安装/卸载并保留现场。
- 用 `silentupdate status` 查看“正在安装”或 `orphanProcess`，等待安装自然完成后再重试。
- 如果某安装器本身卡死，应由用户在桌面确认后手动处理；SilentUpdate 不会擅自终止安装进程。

### 日志太多或找不到日志

```powershell
silentupdate logs -n 100
```

- 日志在 `C:\ProgramData\SilentUpdate\logs\silentupdate.log`。
- 默认 2 MB 轮转一次，保留 5 个历史文件。
- 调整 `logging.maxFileBytes`（最小 1024）和 `logging.maxFiles`。

### 配置改坏后系统不维护

- 用 JSON 校验工具检查 `config.json`，或删除后重新运行 `install.ps1` 生成默认配置（不会删除历史、日志）。
- 运行 `silentupdate config` 查看合并默认值后的生效内容。
- 监控读到无效配置时会进入 `config_error`，修复后下一周期自动恢复，无需重启。

## 已明确的边界

- 只支持当前 Windows 用户登录后的会话；不在锁屏前或无人登录时以 SYSTEM 运行。
- 不主动更新机器级软件、驱动程序、固件或 Windows 系统组件，不修改 Windows Update 策略。
- 不主动重启、不休眠、不关机，不调用 `--allow-reboot`。
- 不强制终止安装器；超时后保留进程并暂停后续项目，直到进程自然退出。
- Winget CLI 没有统一的“安全取消”接口，因此只对显式白名单调用 `CloseMainWindow()` 正常关闭请求。
- 任务计划程序只能保证当前已登录会话；切换用户后，各用户需要各自的安装实例。
- 该工具依赖 winget 清单的静默安装声明；清单质量取决于软件发布者和 winget 社区。

更多实现细节见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。
