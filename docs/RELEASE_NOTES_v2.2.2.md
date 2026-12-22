## SilentUpdate 2.2.2

This release fixes real-world failures in admin mode, repair/authorization and repeated WinGet update errors.

- **Admin mode and repair now work after switching modes.** Reinstalling the backend in limited mode no longer strips code-tree ACL protection, so the hardened module loader accepts the installed scripts. Enabling, disabling or repairing admin mode from the settings page now keeps `ProgramData\SilentUpdate` protected while allowing the backend to run. Existing LocalAppData installations can migrate their scheduled task to the new runtime without being rejected as an unrelated task.
- **Clearer repair failures.** If the elevated repair helper fails, the full error is surfaced and logged instead of being truncated in the overview label.
- **Stale ARP updates are no longer retried forever.** Packages whose installer updates files but leaves the ARP/WinGet version stale (for example ClassIn 6.0.8 -> 6.0.11) are detected from file versions, accepted once the file version covers the target, and skipped during later discovery instead of failing every day.
- **WinGet robustness.** Timed-out WinGet commands are terminated instead of leaking processes, non-zero "no applicable update" results are treated as skipped instead of failures, WinGet license notices are filtered from real errors, and stale interrupted-package logging is reduced.
- **Tray menu consistency.** All context-menu entries use the same font; the bold override on "打开设置" was removed.
- **Safer UI shutdown and logging.** Fixed timer/control disposal races around window close, made suspend/resume decisions authoritative in Monitor instead of duplicating them in VBScript, and prevented log-rotation recursion when a log file is locked.
- **Safer CLI elevation.** Self-elevation now refuses user-writable runtimes and non-system script paths, and uninstall still requests elevation when a protected ProgramData runtime has a damaged config.
- **Additional fixes.** Idle `msiserver` / `msiexec /V` no longer blocks maintenance; `install.stopWaitSeconds=0` and `wait=0` are handled; failed fresh installs clean up partial directories; uninstall no longer swallows shim removal errors; `check --json` now always includes `PartialDiscovery` and `FailedSources`; `monitor.suspendMaxHours` is validated and defaults to 168; history corruption preserves a backup instead of silently overwriting it.

**Requirements:** Windows 10 or 11, .NET Framework 4.8, Windows PowerShell 5.1 and a recent WinGet. Builds are currently unsigned, so Windows may show an unknown publisher warning.

## 更新说明

- 修复管理员模式开关、授权修复失败与 ACL 保护丢失；LocalAppData 迁移到 ProgramData 时不再被当作无关计划任务拒绝。
- 修复应用安装后 ARP/WinGet 版本陈旧导致的反复更新失败（如 ClassIn），发现阶段会依据文件版本跳过已更新的软件。
- 修复 WinGet 超时进程泄漏、非零“无适用更新”被当成失败、菜单字体不一致、窗口关闭释放竞态、日志轮转递归等问题。
- 改进提权安全校验、卸载流程、`check --json` 字段一致性与损坏历史文件的备份保护。
