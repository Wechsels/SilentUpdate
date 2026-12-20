# SilentUpdate 测试与部署验证报告

## 版本 1.1.0：托盘程序、响应式设置界面与 MOTW 构建验证

验证时间：2026-12-20 23:28（UTC+08:00）

### 自动化结果

执行：

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1
```

结果：**发布检查 18/18 通过，后端测试 12/12 通过**。

发布检查覆盖：

1. 使用本机 .NET Framework 4.8 `csc.exe` 把 C# 托盘程序、图标、清单和内嵌后端 ZIP 编译成约 140 KB 的 `SilentUpdate.exe`。
2. 连续构建两次，确认重复构建成功且最终 EXE/ZIP 都不存在 `Zone.Identifier`。
3. `dist\SHA256SUMS.txt` 与实际 EXE、ZIP 哈希一致。
4. 把发布 ZIP 解压到隔离目录后，内部 EXE 哈希一致且没有 MOTW。
5. 在测试目录中创建两个带 MOTW 的副本，只对显式指定的一个执行 `Remove-TrustedMotw`：目标被解除、另一个保持标记、输出目录之外的路径被拒绝。
6. 静态检查构建脚本，不含 Defender、SmartScreen、Attachment Manager 或注册表策略修改。
7. 未配置签名凭据时 `Get-AuthenticodeSignature` 与 `build-info.json` 都明确为 `NotSigned / signed=false`。
8. 内嵌负载自检包含 C# 侧 `DeleteFile(path:Zone.Identifier)` 定向 ADS 清理测试。
9. 五页设置界面生成 8 张截图：默认 1180×760、紧凑 1000×680、宽屏 1400×880；同时验证常规设置与更新策略都通过真实 UI 控件写回 JSON。
10. 托盘集成：真实计划任务、后台进程、自启副本、测试自启值、单实例 `--show`、窗口关闭隐藏后再次 `--show` 瞬时恢复、`--exit` 优雅退出和卸载清理。

### MOTW 与签名诊断

| 检查 | 实测 |
| --- | --- |
| `dist\SilentUpdate.exe` 的流 | 只有 `:$DATA`，无 `Zone.Identifier` |
| 发布 ZIP 的流 | 只有 `:$DATA`，无 `Zone.Identifier` |
| EXE Authenticode | `NotSigned`，无证书、无时间戳 |
| 当前用户代码签名证书 | 无项目可用的正式代码签名身份 |
| 带 MOTW 的副本复制后的副本 | 继承 `Zone.Identifier` 交替数据流 |
| `Expand-Archive` 解压普通发布 ZIP | 解压 EXE 不带 MOTW |
| 弹窗类型 | 带 MOTW 且未签名 EXE 的 Attachment Manager “打开文件 - 安全警告”，不是 SmartScreen 信誉页 |

因此构建脚本只对 `dist` 输出根目录内明确生成的 EXE/ZIP 执行 `Unblock-File`，并在解包后复核；托盘把自身复制到稳定自启路径后删除该副本的 `Zone.Identifier`。没有修改系统安全策略。官方发布时可配置 PFX 或当前用户证书指纹，由 `Set-AuthenticodeSignature` + 时间戳签名；未配置时明确报告 `NotSigned`。浏览器在用户电脑下载未签名文件时会重新写入 MOTW，这是构建端无法预先删除的边界，需要正式签名与发布者信誉。

### 正式机器部署

- 后端运行目录：`C:\ProgramData\SilentUpdate`，版本 `1.1.0`，`SilentUpdate-Monitor` 状态 `Running`。
- 最终托盘副本：`C:\Users\26673\AppData\Local\Programs\SilentUpdate\SilentUpdate.exe`，SHA-256 与 `dist\SilentUpdate.exe` 一致。
- 当前用户 `Run`：`"C:\Users\26673\AppData\Local\Programs\SilentUpdate\SilentUpdate.exe" --tray`。
- 实测托盘 PID 启动、`--show` 打开设置、关闭窗口后句柄隐藏但进程继续、再次 `--show` 立即恢复可见，最后保持隐藏驻留托盘。
- 界面改版：浅色侧栏、清晰字阶、卡片内边距、TableLayout 响应式三列/两列布局、紧凑与宽屏截图均无文字重叠或按钮裁切。

---

测试时间：2026-12-20（UTC+08:00）

## 环境

| 项目 | 实测结果 |
| --- | --- |
| 操作系统 | Microsoft Windows 11 专业工作站版，版本 10.0.26300，Build 26300 |
| 当前账户 | `HONORMAGICBOOKP\26673`，普通用户，非管理员 |
| 部署脚本运行时 | Windows PowerShell 5.1（`C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe`） |
| winget | `v1.30.320`，来源 `winget` 可用 |
| Git | `2.56.1.windows.2` |
| `C:\ProgramData` 写权限 | 可创建当前用户拥有的 `SilentUpdate` 运行目录 |
| 计划任务注册权限 | 可为当前用户注册 Limited + Interactive 任务 |
| 电源探针 | `root/wmi:BatteryStatus` 可用，测试时 AC 已接通 |
| winget CDN 网络探针 | `https://cdn.winget.microsoft.com/cache/source.msix` 返回 HTTP 200 |

## 自动化测试

执行命令：

```powershell
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File D:\Codex\AgentSandbox\SilentUpdate\tests\Run-Tests.ps1
```

最终结果：**12 项通过，0 项失败**。

| # | 测试 | 验证内容与结果 |
| --- | --- | --- |
| 1 | 空闲 API 与阈值 | 实测 `GetLastInputInfo` 返回非负空闲秒数；纯决策测试确认 1799 秒因 `user_active` 阻断，1800 秒通过 30 分钟阈值 |
| 2 | 安全暂停条件 | 构造快照分别触发高 CPU、低内存、高磁盘、电池、VASP、文件传输、安装冲突、断网和用户活动；手动模式只忽略空闲条件，其余条件仍生效 |
| 3 | VASP 进程名实测 | 在临时目录复制无害 `ping.exe` 为 `vasp_std.exe` 并短暂运行，真实进程扫描识别到 `vasp_std`，测试后仅清理该测试进程 |
| 4 | 电源与网络实测 | 实际 `BatteryStatus` 探针成功；真实 winget CDN 探测返回可用；指向 `127.0.0.1:9` 的离线配置返回不可用 |
| 5 | winget 实测发现 | Windows PowerShell 5.1 成功调用 winget 并解析当前升级列表 |
| 6 | 配置、控制与状态 | 部分配置自动补全默认值；暂停标志和带队列的状态原子写入并可重新读取 |
| 7 | winget 输出与作用域 | 解析含中文软件名、长名称单空格、复杂 ID 的表格；HKCU、HKLM、双作用域歧义分别识别为 User、Machine、Unknown |
| 8 | 日志轮转与历史裁剪 | 超过 1 KB 后生成 `.1`，不生成超过 `maxFiles` 的 `.3`；`Get-SULogTail` 返回指定行数；历史只保留最新 3 条 |
| 9 | 失败隔离与重试上限 | A 返回失败、B 抛异常、C 成功时三者都被尝试且 C 成功；失败项保留队列，第二次尝试后按每日上限进入次日冷却；新一天优先完整发现 |
| 10 | 用户活动中断 | A 执行时模拟键鼠恢复；A 自然完成后 B、C 均未启动，队列保存 B、C；再次空闲后按顺序继续 B、C |
| 11 | 跨进程单实例 | 独立 PowerShell 进程持有命名互斥锁；第二个进程 `WaitOne(0)` 被拒绝；释放后锁可再次获取 |
| 12 | 安装/重装/卸载幂等 | 在临时目录注册测试任务：Limited、Interactive、IgnoreNew、StopOnIdleEnd=False；重装不覆盖配置且任务仍唯一；从运行目录执行 `silentupdate status`、`silentupdate uninstall` 成功，任务、shim、运行目录均消失；再次卸载幂等 |

测试使用独立临时根目录、路径哈希互斥锁和 `SilentUpdate-Test-<PID>` 临时计划任务，不接触正式运行目录。除第 3 项使用无害改名 `ping.exe` 验证进程名外，没有启动计算任务；没有为测试安装或卸载任何真实软件。

## 正式部署验证

### 安装位置与任务

- 运行目录：`C:\ProgramData\SilentUpdate`
- 命令入口：`C:\Users\26673\AppData\Local\Microsoft\WindowsApps\silentupdate.cmd`
- 计划任务：`\SilentUpdate-Monitor`，唯一同名任务
- 任务主体：`HONORMAGICBOOKP\26673`，`Interactive`，`Limited`
- 触发：当前用户登录时 + 每 15 分钟恢复检查
- 设置：`IgnoreNew`、失败重启 3 次/间隔 1 分钟、无执行时间上限、`RunOnlyIfIdle=False`、`StopOnIdleEnd=False`、优先级 7
- 动作：`wscript.exe //B //Nologo "...\scripts\start-hidden.vbs"`

### 后台隐藏运行

实测进程链：

```text
wscript.exe (MainWindowHandle = 0, ~24.8 MB)
  -> powershell.exe -WindowStyle Hidden monitor.ps1 (MainWindowHandle = 0, ~37.8 MB)
```

- 计划任务状态：`Running`
- 监控心跳曾连续观测到 `21:07:42 -> 21:08:43`，间隔 61 秒，符合 60 秒周期
- 状态文件 `monitor.running=True`，最终部署监控 PID 为 `41520`
- 额外手工启动第二个 `monitor.ps1 -Once` 返回 0，并记录 `monitor_already_running`，未产生第二实例

### 中文 CLI

在正式部署上实际执行并通过：

```text
silentupdate status
silentupdate logs -n 25
silentupdate history -n 20
silentupdate check
silentupdate pause
silentupdate resume
silentupdate update
```

- `logs` 曾发现参数与局部变量同名导致空输出，修复后增加了尾部读取断言并通过
- `pause` 后 2 秒内状态变为“已手动暂停”，监控保持存活
- `resume` 后状态恢复“等待用户空闲”，日志记录暂停/恢复请求

### Winget 检查与真实维护

`silentupdate check` 在当前机器实测：

```text
候选项 6 个，可自动更新 0 个，跳过 6 个
```

跳过明细：

| 软件 | 版本变化 | 原因 |
| --- | --- | --- |
| ClassIn | `6.0.8.2931 -> 6.0.11.3101` | `scope_machine`，机器级安装需要管理员权限 |
| lolPing | `0.5.1 -> 0.6.1` | `scope_machine` |
| Microsoft Edge | `159.0.4402.55 -> 159.0.4402.70` | `scope_machine` |
| Microsoft Visual C++ ARM64 条目 | `14.38.33135.0 -> 14.52.37029.0` | `excluded_id`，运行时/系统组件 |
| Sunshine | `2025.924.154138 -> 2026.914.233613` | `scope_machine` |
| WinRAR | `7.23.0 -> 7.30.0` | `scope_machine` |

真实手动维护记录：

1. `21:11:46` 第一次手动维护：AC、内存 10.7 GB、网络正常，计算/传输/冲突进程为空，但 CPU 3 秒均值 **63.7%**，被 `cpu_high` 拒绝，退出码 2。
2. `21:12:39` 第二次手动维护：CPU 3 秒均值 **37.6%**，仍被 `cpu_high` 拒绝，退出码 2。
3. 交互式 Codex 宿主在测试期间持续占用 CPU，机器未自然降到 30% 以下。为完成显式手动维护冒烟测试，临时将 `safety.cpu.thresholdPercent` 从 30 调到 95，其他全部安全检查保持原值；运行结束后立即恢复为 30。该临时调整没有用于自动维护。
4. `21:15:03` 手动维护通过安全检查并完成一次真实 winget 全量发现：候选 6、合格 0、跳过 6、结果 `no_updates`，退出码 0；历史写入 6 条 `skipped`，队列 0；因为不存在可自动更新的用户级软件，**本次没有实际安装软件，也没有卸载或重启**。
5. 最终状态已恢复：CPU 阈值 30%，空闲阈值 30 分钟，完整检查日期 `2026-12-20`，监控阶段 `idle`，暂停恢复测试后最终为“等待用户空闲”。

说明：首次环境探测时 winget 曾报告 11 个可升级项，其中包含 4 个用户级软件；到正式检查时 winget 只报告上述 6 个机器级/运行时项。SilentUpdate 在所有安全探测通过前没有执行过任何安装，因此没有对那 4 项的消失进行操作。由于实时清单中已无用户级合格项，本次没有在正式机器上触发一次成功的真实包升级；成功/失败/中断路径已由隔离引擎测试和同架构的逐包代码覆盖。

## 已解决与剩余边界

已解决：

- 中文输出与 Windows PowerShell 5.1 无 BOM UTF-8 源码兼容
- 日志尾部读取变量冲突
- 运行时目录复制顺序
- 计划任务在空闲结束时被 Task Scheduler 误停的风险（显式 `StopOnIdleEnd=False`）
- 跨天时旧失败队列压过每日完整发现的问题
- 实时逐包状态进度保存、重装保留配置、卸载自清理

仍存在且已在设计中明示的边界：

- 交互式 Codex/桌面程序使 CPU 持续高于 30% 时，维护会按设计持续让路；这需要用户等待机器空闲或自行调整可配置阈值。
- 当前只有机器级/运行时升级项，SilentUpdate 为避免 UAC 不会自动更新它们；可在方便时手动升级。
- Winget CLI 没有通用安全取消协议，默认只等待当前安装自然结束；白名单 `CloseMainWindow()` 只在进程主窗口响应时有效。
- 未实际重启或重新登录来观察 AtLogOn 触发；已验证任务触发器 XML/对象、手动启动、周期触发/恢复和隐藏进程链。
- 未在正式运行目录执行卸载以免破坏交付；隔离目录中使用真实计划任务与部署版 CLI 完成了卸载和残留检查。
