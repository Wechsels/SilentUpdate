<p align="center"><img src="docs/images/mark.png" width="72" alt=""></p>
<h1 align="center">SilentUpdate</h1>
<p align="center">Update Windows apps while you’re away.</p>
<p align="center">
  <a href="https://github.com/Wechsels/SilentUpdate/releases/latest/download/SilentUpdate.exe"><strong>Download for Windows</strong></a> ·
  <a href="https://github.com/Wechsels/SilentUpdate/releases/latest">Release notes &amp; checksums</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

SilentUpdate is a Windows tray app that runs WinGet updates one at a time. By default, it waits for 30 minutes of inactivity, AC power and enough spare resources, and runs with standard user rights. When you return, it lets the current installer finish and saves the rest of the queue for later.

To update apps installed for all users, turn on admin mode in **运行计划**.

![Maintenance overview with sample data, showing idle time, power, schedule and recent updates](docs/images/01-overview.png)

[Schedule](docs/images/04-schedule.png) · [Package rules](docs/images/06-policy.png) · [History and logs](docs/images/03-history.png)

## Get started

Requires Windows 10 or 11, .NET Framework 4.8, Windows PowerShell 5.1 and a recent [WinGet](https://learn.microsoft.com/windows/package-manager/winget/) with `--output-locale` support. Check with `winget upgrade --help`. **The app and CLI messages are in Simplified Chinese.**

1. Run `SilentUpdate.exe`. First launch installs the per-user backend, registers a scheduled task and enables launch at sign-in. Look for the tray icon.
2. Double-click the icon or run the EXE again. Choose **检查更新** to preview eligible and skipped packages. A preview leaves the queue unchanged.
3. Set days, hours and batch size under **运行计划**. Adjust load limits and conflicting processes under **安全条件**. Choose **保存设置** to apply changes on the next monitoring cycle.

**Admin mode.** Turn on **以管理员权限运行更新** under **运行计划** and save. Windows asks for a single UAC confirmation, then the background task runs with highest privileges so it can update both current-user and machine-wide apps. Turning admin mode off and saving asks for authorization again. The default remains least privilege.

**Upgrading from 1.x or 2.0?** Exit the old tray app and let any active installer finish, then run the new EXE to upgrade in place. Your configuration, history and pending queue carry over.

## Choose when and what to update

| Goal | How |
| --- | --- |
| Run on weeknights | Select Monday–Friday and `22:00`–`07:00`. The start day owns an overnight window, so Friday’s window ends Saturday morning. |
| Limit updates to a few apps | In **更新策略 → 仅更新这些 ID**, enter one WinGet ID per line. `*` matches multiple IDs. Leave blank for all eligible apps. Exclusions take priority. |
| Update machine-wide apps | Turn on **以管理员权限运行更新** under **运行计划** and save. Confirm the Windows UAC prompt. Unknown scopes are skipped by default. |
| Pause automatic updates | Choose 1, 4 or 24 hours, or pause until resumed. Exiting the tray leaves the background monitor running. |
| Run maintenance now | **立即维护** processes queued work or a due discovery. It skips idle, pause and time restrictions while retaining resource and conflict checks. |
| Investigate a failure | In **历史与日志**, filter by name, ID or outcome. Double-click a row for details or export the filtered history as JSON. |

Defaults use the `winget` source and, with admin mode off, update only apps confirmed for the current user scope with `--scope user`. Admin mode allows confirmed machine-scope apps with `--scope machine`; source, exclusion, allowlist and silent-install rules still apply, and unknown scopes are skipped by default. Drivers and selected system components are skipped. WinGet accepts package and source agreements during installation. SilentUpdate never requests a reboot or forcibly ends an installer. Third-party installers control their own behavior.

## Command line

Open a new terminal after deployment. `status`, `check`, `queue`, `history`, `logs` and `config` accept `--json`. Read-only commands never prompt for UAC. When admin mode is on, `silentupdate update` and `silentupdate uninstall` request UAC automatically when needed.

```powershell
silentupdate status
silentupdate check --json
silentupdate queue
silentupdate pause --minutes 90
silentupdate resume
silentupdate history --status failed -n 10
silentupdate logs -n 80
silentupdate help
```

## Local data and removal

New installs use `%LOCALAPPDATA%\SilentUpdate`. Existing `%ProgramData%\SilentUpdate` deployments are supported. Open **关于** to locate the runtime, edit `config.json` or uninstall. Back up anything you need first: removal deletes settings, queue, history and logs. Check exported records for local paths and software names before sharing.

Compare `Get-FileHash .\SilentUpdate.exe -Algorithm SHA256` with `SHA256SUMS.txt` and check `signature.status` in `build-info.json`. Windows may show an unknown publisher warning for unsigned builds.

## Build and test

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\Build-Release.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend
```

Artifacts land in `dist\`. Tests use isolated directories and temporary scheduled tasks.

[Architecture & configuration (中文)](docs/ARCHITECTURE.md) · [Testing](docs/TEST_REPORT.md) · [Report an issue](https://github.com/Wechsels/SilentUpdate/issues) · [MIT license](LICENSE)
