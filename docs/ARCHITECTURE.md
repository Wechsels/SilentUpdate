# SilentUpdate 架构说明

## 版本 1.1.0 托盘宿主

发布产物是一个面向 .NET Framework 4.8 的原生 C# WinForms `winexe`（约 130 KB），通过 `/resource` 内嵌经过 ZIP 压缩的 PowerShell 后端。进程入口 `Program.cs` 支持正常托盘、`--show` 唤醒、`--exit` 优雅退出、`--self-test` 与 `--ui-smoke` 自动化模式。

### 托盘进程模型

- `Local\SilentUpdate.Tray.Instance.<scope>` 互斥锁保证单实例。
- `Local\SilentUpdate.Tray.Show.<scope>` 与 `...Exit.<scope>` 命名事件由后台线程 `WaitAny` 监听；第二个实例只负责发信号后退出。
- 托盘模式不显示主窗体，但构造时会强制创建 `SettingsForm.Handle`，这样 `Control.BeginInvoke` 在窗体从未显示时仍可把显示/退出请求封送到 UI 线程。
- `TrayApplicationContext` 管理 `NotifyIcon`、中文右键菜单、状态提示和 2.5 秒一次的低成本状态刷新；`hideTray=true` 时只把 `NotifyIcon.Visible` 设为 `false`，消息循环与命名事件仍运行。
- 主窗体关闭按钮默认取消并 `Hide()`；只有“完整卸载/退出托盘程序/事件退出”会设置 `allowClose=true` 并结束消息循环。

### 内嵌后端与首次运行

- `BackendService` 从程序集资源 `SilentUpdate.Payload.zip` 解压到 `%LOCALAPPDATA%\SilentUpdate\.bootstrap-*`，调用内嵌 `install.ps1` 部署后端后删除临时目录。
- 选择运行目录的顺序：已有 `%ProgramData%\SilentUpdate\install.json`（兼容旧部署）→ 已有 `%LOCALAPPDATA%\SilentUpdate\install.json` → 新安装默认 `%LOCALAPPDATA%\SilentUpdate`。
- 子 PowerShell 的 `TEMP/TMP` 指向应用自己的 `.process-temp`，避免受限环境无法写入用户共享 TEMP，并保证 `Add-Type` 与 PowerShell 临时文件可写。
- 已是最新版本且 `state.json` 中监控 PID 存活时，不重复执行安装；只有版本不匹配、运行目录不存在、或监控与计划任务均缺失时才重建。
- 正常启动异步执行 `EnsureBackend`，不阻塞托盘图标、右键菜单或设置窗口。

### 开机自启与自启副本

- 开启时把当前 EXE 复制到 `%LOCALAPPDATA%\Programs\SilentUpdate\SilentUpdate.exe`，当前用户 `Run` 值写入 `"<stable exe>" --tray`。
- 使用 `schtasks.exe /Change /ENABLE` 与 `/Run` 启用并触发 `SilentUpdate-Monitor`；关闭时删除 `Run` 值并 `/DISABLE` 计划任务，不修改正在运行的旧进程。
- 测试模式不写真实 `Run` 键，而把同一字符串写入测试根目录的 `autostart-run-value.txt`；测试根目录的路径哈希同时隔离托盘互斥锁与事件。

### 设置界面与配置写回

- `SettingsForm` 分为 `Core`（壳、概览、异步 CLI、历史日志刷新）与 `Pages`（五个页面的控件树、载入和保存）。
- `JsonUtil` 用 `JavaScriptSerializer` 解析成字典树，以递归格式化器原子写回 UTF-8（无 BOM）JSON；保存时保留未在 UI 中展示的配置字段。
- 常规页保存前检查 URL、重试上下限和数值控件范围；更新策略页保存前检查来源非空、退避一致性和所有排除正则可编译。
- 所有按钮点击由 `BackendService.RunCliAsync` 在后台线程调用已部署的 `silentupdate.ps1`，结果通过 `BeginInvoke` 回到 UI；不额外复制更新逻辑。
- 历史在 `DataGridView` 中显示时间、状态、软件、目标版本和原因，完整时间、软件 ID、原版本、错误文本放在单元格 ToolTip；日志使用只读多行 `TextBox` 显示最多 200 行。

### 发布与自测

- `build/Build-Release.ps1` 生成运行时图标，打包 `install.ps1`、`uninstall.ps1`、`src`、`scripts`、`resources` 为内嵌 ZIP，调用 .NET Framework `csc.exe` 编译，输出 EXE、发布 zip、SHA-256 与构建信息。
- `--self-test` 验证隔离环境、版本、空闲 API、内嵌负载、托盘设置 JSON 和嵌套 JSON 往返。
- `--ui-smoke` 在隔离测试根目录真实部署后端（测试模式跳过 CIM 计划任务注册以适配受限自动化宿主），填充代表性状态/历史/日志，显示窗体并逐页 `DrawToBitmap` 输出 PNG，再实际修改并保存两项配置验证 UI→JSON 写回。
- `tests/Run-Release-Tests.ps1` 负责发布包校验、EXE 自检、UI 冒烟、真实计划任务下的托盘进程/自启副本/单实例信号/优雅退出，以及原有 12 项后端测试。

## 组件

| 文件 | 职责 |
| --- | --- |
| `Environment.ps1` | 路径解析、UTF-8 资源加载、JSON 原子写入、按运行目录隔离的互斥锁名 |
| `Config.ps1` | 默认配置、递归补全、严格校验 |
| `State.ps1` | `state.json`、`control.json` 模型与互斥更新 |
| `Logging.ps1` | 带互斥与轮转的中文结构化文本日志 |
| `History.ps1` | 历史追加、最大条数裁剪 |
| `Probes.ps1` | `GetLastInputInfo`、WMI/CIM 电源/内存/资源计数器、网络、进程冲突与安全决策 |
| `Winget.ps1` | winget 进程封装、表格解析、ARP 作用域识别、安装器类型检查、逐包更新、版本复核 |
| `Maintenance.ps1` | 每日发现、队列、失败退避、逐包隔离、用户活动中断与状态汇总 |
| `Monitor.ps1` | 单实例主循环、空闲状态迁移、周期重载配置、心跳 |
| `Scheduler.ps1` | 最小权限计划任务注册、查询、按运行目录匹配卸载 |
| `Cli.ps1` | 中文命令行界面 |
| `Install.ps1` | 可重复安装、Quiesce 等待、CLI shim、完整卸载 |

入口脚本只负责解析路径、导入模块、设置退出码和顶层异常日志。

## 进程与锁

| 锁/入口 | 名称 | 作用 |
| --- | --- | --- |
| 计划任务 | `SilentUpdate-Monitor` | 登录启动 + 每 15 分钟恢复检查；`IgnoreNew` |
| 监控互斥锁 | `Local\SilentUpdate.Monitor` | 防止多个监控循环并存 |
| 维护互斥锁 | `Local\SilentUpdate.Maintenance` | 防止自动与手动维护、两个 CLI 同时执行 |
| 状态锁 | `Local\SilentUpdate.State` | 防止状态读改写丢失 |
| 控制锁 | `Local\SilentUpdate.Control` | 串行化暂停、恢复、停止信号 |
| 日志/历史锁 | `Local\SilentUpdate.Log` / `.History` | 防止并发写入与轮转冲突 |

非默认运行目录使用路径哈希追加后缀，避免测试或第二个用户实例冲突。

正式监控进程链：

```text
Task Scheduler (Limited, Interactive)
  -> wscript.exe //B //Nologo start-hidden.vbs
     -> powershell.exe -WindowStyle Hidden monitor.ps1
```

任务动作是 `wscript.exe`，它通过 `WshShell.Run(..., 0, True)` 以隐藏窗口启动 PowerShell，并原样返回退出码。

## 状态机

`state.json` 的阶段：

```text
starting
  -> waiting_for_idle <-> idle
  -> maintaining
     -> idle              (完成或无更新)
     -> interrupted       (用户活动、暂停、超时)
     -> blocked           (安全检查失败)
  -> cooldown             (重试或发现冷却)
  -> paused               (手动暂停)
  -> stopping -> stopped
```

`control.json` 与监控状态分离，CLI 可以随时写入暂停/停止信号，而不会与监控写 `state.json` 竞争。所有重要 JSON 写入同目录临时文件后替换，避免半写文件。

## 维护流程

1. 自动触发：监控确认空闲达到阈值；手动触发：跳过空闲要求。
2. 获取维护互斥锁。拿不到即返回 `busy`，不排队也不重复启动。
3. 读取控制信号；自动模式遇 `manualPaused` 或 `stopRequested` 直接退出。
4. 清理已经自然退出的超时孤儿 PID；仍存活则保留并由安全检查阻断。
5. 决定工作：
   - 新的一天：完整发现优先，即使前一天有失败队列。
   - 当天已有完整发现：只执行到期队列；失败项按退避控制是否到期。
   - 当日无工作：不采样资源，直接进入 `idle/cooldown`。
6. 若维护开始前安全探测有任何原因，记录 `lastEvaluation` 和 `lastPauseReasons`；只有原因变化时写一条暂停日志，防止每分钟刷日志。
7. 完整发现：
   - 调用 winget（来源循环、排除来源）。
   - 解析固定列输出：从右向左识别 ID、版本、可用版本，兼容中文名称和单空格长名称。
   - 读取 HKCU/HKLM 卸载项，按显示名称和当前版本判定作用域。
   - 排除系统组件/驱动，机器级/未知作用域直接跳过。
   - 仅对用户作用域包调用 `winget show` 检查安装器类型和静默安全性。
   - 跳过项写入历史；合格项写入队列，随后立即把队列原子保存到 `state.json`。
8. 逐包执行：
   - 每个包开始前再次检查控制信号、空闲状态和完整安全探测。
   - `Start-Process` 隐藏启动 winget，标准输出/错误重定向到临时文件，避免管道死锁。
   - 按轮询间隔检查进程是否退出、控制暂停/停止、用户空闲时间。
   - 用户恢复操作时仅标记中断并继续等待当前进程；不再启动下一包。
   - 进程自然退出后计算更新后版本、写历史、通过 `OnPackageEnd` 即时从队列删除成功项或写回带退避的失败项。
   - 失败和异常被单包边界捕获，继续处理下一个原始候选。
   - 超时只记录 PID 和 `orphanProcess`，不终止进程；本轮立即停止启动后续项。
9. 汇总写入 `lastMaintenance`，把剩余队列、冷却或孤儿进程持久化。

## 资源采样

- CPU：`Win32_PerfRawData_PerfOS_Processor(Name='_Total')` 的 `PercentProcessorTime`（空闲时间）与 `Timestamp_Sys100NS` 增量，利用率 = `100 * (1 - delta_idle / delta_time)`。
- 磁盘：`Win32_PerfRawData_PerfDisk_PhysicalDisk` 每个非 `_Total` 实体的 `PercentDiskTime` 与 `Timestamp_Sys100NS` 增量；每个窗口取最忙物理盘，再对窗口求平均。
- CPU 与磁盘在同一采样循环读取，默认 3 个 1 秒窗口，兼顾“持续”与延迟。
- 任一必需探针失败时按 fail-closed 暂停，不用“默认正常”掩盖未知状态。

## 安全决策

`Get-SUSystemSnapshot` 只采集事实；`Get-SUSafetyDecision` 是纯函数，只根据快照与配置产生 `Ok` 和原因数组。这样单元测试可以直接构造代表电池、VASP、高 CPU、断网等状态的快照，覆盖所有分支。

实际进程名检测测试会复制系统自带的 `ping.exe` 为无害的 `vasp_std.exe` 并短暂运行，然后由测试清理，验证真实进程名匹配路径，不启动任何 VASP 计算。

## 重试模型

队列项字段：

```text
Id, Name, Source, FromVersion, ToVersion, Scope, InstallerTypes
Status = pending | failed
AttemptsToday, AttemptDate, TotalAttempts
NextEligibleAtUtc
LastExitCode, LastExitCodeHex, LastErrorCode, LastErrorText, LastDurationSeconds
```

- 每次尝试前按本地日期重置 `AttemptsToday`。
- 失败后，若当日尝试次数不足：`NextEligible = now + min(maxDelay, base * 2^(TotalAttempts-1))`。
- 达到每日上限：`NextEligible = 次日 05:00（本地时间）`。
- 自动调度在新一天优先完整发现；完整发现会从当前 winget 状态重建队列，避免永久重试已经不存在的更新。
- 手动 `update` 会把已有队列视为立即到期，但不绕过每日完整发现次数或安全探测。

## 安装与卸载的一致性

- `install.json` 是运行目录归属标记，记录产品名、任务名、CLI 路径和超时。
- 重装先写 `stopRequested=true`，轮询监控锁和维护锁；超时则清除停止请求并中止，绝不强杀。
- 只替换 `modules/`、`scripts/`、`resources/`；配置、状态、历史、日志保留。
- 卸载先写停止请求并等待锁全部空闲，再删除任务、校验 CLI shim 标记后删除 shim，最后校验 `install.json`、保护路径和非重解析点后删除运行目录。
- 删除运行目录时当前 PowerShell 脚本已读入内存；部署测试已实际验证可从运行目录内执行 `silentupdate.ps1 uninstall` 并完成自清理。

## PowerShell 兼容性

代码目标为 Windows PowerShell 5.1。源码脚本只含 ASCII，中文文案集中在 UTF-8 的 `resources/messages.json`，由 .NET 显式按 UTF-8 读取，避免 Windows PowerShell 5.1 对无 BOM UTF-8 脚本按本地代码页解析造成乱码。README 和文档本身为 UTF-8。
