## SilentUpdate 2.0.0

[Download SilentUpdate.exe](https://github.com/Wechsels/SilentUpdate/releases/download/v2.0.0/SilentUpdate.exe) · [English guide](https://github.com/Wechsels/SilentUpdate/blob/v2.0.0/README.md) · [中文使用指南](https://github.com/Wechsels/SilentUpdate/blob/v2.0.0/README.zh-CN.md)

See why maintenance is waiting, preview what WinGet would update, and decide which apps can run overnight. The native Windows tray app and CLI use Simplified Chinese.

- **Preview first.** Review eligible and skipped packages, inspect the reason for a skip, or add an ID to your exclusions. Previewing leaves the queue untouched.
- **Schedule automatic updates.** Pick weekdays, set an overnight window, cap each batch or pause for 1, 4 or 24 hours. An installer already running can finish.
- **Review results.** Search by app or ID, filter by outcome and export the matching history as JSON. Scripts can use `silentupdate check --json` and `silentupdate pause --minutes 90`.
- **Keep your settings.** The editor validates changes before writing. Upgrades preserve configuration, pending updates, history and pause state.
- **Desktop fixes.** Buttons and switches repaint cleanly after navigation and resizing. Closing the settings window and opening it again from the tray reuses the same window.

**Requirements:** Windows 10 or 11, .NET Framework 4.8, Windows PowerShell 5.1 and a recent WinGet. To upgrade from 1.x, back up the runtime folder, exit the old tray app, wait for any installer to finish, then run the new EXE. Double-click the tray icon to open settings.

If you previously set `safety.requireIdle` to `false`, automatic updates can now start while you are using the computer. Keep the default `true` to wait for idle time.

## 中文说明

- **全新原生界面**：概览显示空闲时间、电源、维护时段和待处理数量。检查更新时可以查看跳过原因，选中软件即可加入排除列表，保存后生效。
- **运行计划**：可指定星期、跨午夜时段、单次更新上限和允许更新的软件 ID。托盘支持暂停 1、4、24 小时，已启动的安装可自然完成。
- **历史与命令行**：按软件、ID 或结果筛选并导出记录。`silentupdate check --json` 只预览，`silentupdate pause --minutes 90` 可定时恢复。
- **配置保护**：写入前校验配置，升级时保留原有设置、队列、历史和暂停状态。
- **窗口显示**：修复侧栏黑块、按钮文字重影和开关圆角残影。关闭设置后可从托盘再次打开同一窗口。

需要 Windows 10 / 11、.NET Framework 4.8、Windows PowerShell 5.1 和较新版 WinGet。从 1.x 升级前，建议备份运行目录，退出旧版托盘，等安装结束后再运行新 EXE。双击托盘图标打开设置。

若旧配置显式设置了 `safety.requireIdle: false`，新版可在使用电脑时启动自动更新。如需等待电脑空闲，请保持默认值 `true`。

### Verify your download / 校验下载

**This release is unsigned.** Windows may show an unknown publisher warning. The ZIP contains the same EXE and both guides. Compare the hash with `SHA256SUMS.txt` and check `signature.status` in `build-info.json`.

**本版本未签名**，Windows 可能提示未知发布者。ZIP 内含同一份 EXE 和双语说明。请将以下结果与 `SHA256SUMS.txt` 核对，并查看 `build-info.json` 内的签名状态。

```powershell
Get-FileHash .\SilentUpdate.exe -Algorithm SHA256
```

[Changes since 1.1.0 / 完整改动](https://github.com/Wechsels/SilentUpdate/compare/v1.1.0...v2.0.0)
