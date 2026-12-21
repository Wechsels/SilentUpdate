## SilentUpdate 2.2.1

**Note:** 2.2.0 was not published separately; 2.2.1 carries the 2.2.* changes since 2.1.0 together with the fixes below.

- **Manual update selection.** Select updateable items from the queue or check preview, or run `silentupdate update --id <ID> [--id <ID> ...] --json` (up to 200 unique IDs). Unselected queue items are preserved; unknown, ambiguous or unverified selections are reported in `Skipped` without installing, and partial failures return `partial_success` with exit code 1.
- **Source isolation and safer decisions.** Each enabled source is discovered independently (`winget` by default; `msstore` remains optional and manual). A failed or unaccepted source does not block other sources and is reported through `PartialDiscovery` / `FailedSources`. Post-update state is verified through ARP and `winget list`; unchanged, downgraded or unverified versions are not treated as success. Machine scope, filter rules and silent-installer protections still apply.
- **Scale-aware UI.** The settings window adapts to DPI and window size, including resize, maximize and restore, with improved painting and high-DPI layout.
- **Live WinGet progress.** During updates the UI shows current package progress, phase (preparing, downloading, installing, verifying) and percentage when available, plus clearer feedback for partial or failed updates. CLI update output supports `--progress`.
- **Full shutdown from the tray.** **退出托盘程序和后台维护** waits for an active installation to finish safely, stops monitoring, prevents the scheduled task from relaunching the backend while exited, and preserves the queue. Reopening SilentUpdate clears the shutdown state and respects your login-autostart and manual pause settings.
- **Clearer blocked states and elevated output.** Blocked maintenance explains actionable retry guidance (for example high CPU/disk load or another installer running). Elevated CLI output is preserved so admin-mode commands return their normal JSON/status output.
- **Upgrade note.** Before upgrading from 2.2.0 or earlier, exit the old tray app and let any active installer finish. Configuration, history, pending queue and tray settings are preserved. If admin mode was enabled in the old version, open the window and click **授权修复后台** to request UAC explicitly, or run the new EXE from an elevated terminal; cancelling keeps the previous state.

**Requirements:** Windows 10 or 11, .NET Framework 4.8, Windows PowerShell 5.1 and a recent WinGet. Builds are currently unsigned, so Windows may show an unknown publisher warning.

## 中文说明

**说明：** 2.2.0 未单独发布；2.2.1 一并包含 2.1.0 以来的 2.2.* 变更与以下修复。

- **手动选择更新**：可在队列或检查结果中勾选可更新项目并升级选中项，也可运行 `silentupdate update --id <ID> [--id <ID> ...] --json`（最多 200 个不重复 ID）。未勾选项保留在队列中；未知、歧义或来源未验证的项目会列入 `Skipped` 且不会安装；逐项部分失败返回 `partial_success` 和退出码 1。
- **来源隔离与更稳妥的升级判断**：每个启用来源独立发现（默认仅 `winget`，`msstore` 仍需手动启用）；单个来源失败或未接受协议不会阻塞其他来源，并通过 `PartialDiscovery` / `FailedSources` 暴露。升级后通过 ARP 和 `winget list` 校验实际版本，版本未变化、降级或无法验证不会记为成功；继续遵守机器范围、策略和静默安装保护。
- **自适应缩放界面**：设置窗口按 DPI 和窗口尺寸适配，改善调整大小、最大化、恢复以及高 DPI 下的布局与重绘。
- **实时 WinGet 进度**：升级过程中显示当前软件、阶段（准备、下载、安装、校验）及可用时的百分比，并改进部分失败或失败的反馈；CLI 更新支持 `--progress`。
- **从托盘完整退出**：**退出托盘程序和后台维护** 会等待当前安装安全结束、停止监控，并在退出期间阻止计划任务重新拉起后台，同时保留队列。重新打开程序会清除退出状态，并沿用登录自启和手动暂停设置。
- **阻塞原因提示与提权输出修复**：因 CPU/磁盘负载过高或其他安装程序占用而阻塞时给出可执行的重试指引；管理员模式下 CLI 的输出会被保留，正常返回 JSON/状态结果。
- **升级方式**：从 2.2.0 或更早版本升级前，先在托盘菜单退出旧版并等待正在进行的安装完成。已有配置、历史、待处理队列和托盘设置会保留。若旧版已开启管理员模式，请打开窗口点击 **授权修复后台** 明确触发 UAC，或在管理员终端运行新 EXE；取消会保留原状态。

**要求：** Windows 10 / 11、.NET Framework 4.8、Windows PowerShell 5.1 和较新版 WinGet。当前构建未签名，Windows 可能提示未知发布者。
