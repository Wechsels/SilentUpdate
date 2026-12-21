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

**Admin mode and startup.** Under **运行计划**, **登录后自动启动** (on by default, saved in `tray.json`) and **以管理员权限运行更新** (off by default, saved in `config.json`) are separate settings. Turning admin mode on or off, or changing launch at sign-in while admin mode is on, requests Windows UAC; cancelling or failing keeps the previous settings. Admin mode runs the background task as `Highest` for confirmed machine-wide apps; the default remains least privilege. If an older version already had admin mode enabled, startup will not elevate automatically after upgrading: open the window and click **授权修复后台** to request UAC explicitly and complete the background upgrade or repair; cancelling leaves the old state and you can retry. SilentUpdate does not store credentials or install an elevated service; UAC prompts, policy restrictions and standard-user limits remain under Windows control.

**Upgrading from 2.2.0 or earlier?** Exit the old tray app and let any active installer finish, then run the new EXE to upgrade in place. Your configuration, history, pending queue and tray settings (including launch at sign-in) carry over; the backend is replaced and the scheduled task is re-registered. If admin mode is on, the old admin backend is not elevated automatically: click **授权修复后台** in the window to trigger UAC explicitly, or run the new EXE from an elevated terminal; cancelling keeps the previous state and allows retry.

## Choose when and what to update

| Goal | How |
| --- | --- |
| Run on weeknights | Select Monday–Friday and `22:00`–`07:00`. The start day owns an overnight window, so Friday’s window ends Saturday morning. |
| Limit updates to a few apps | In **更新策略 → 仅更新这些 ID**, enter one WinGet ID per line. `*` matches multiple IDs. Leave blank for all eligible apps. Exclusions take priority. |
| Manually update selected items | On the queue page, tick eligible rows under **待处理** or **检查结果** (or use **全选可更新**), then choose **升级选中项**; from the CLI pass repeated `--id` options with `--json` (up to 200 unique IDs). Selected items still obey permission and scope, source, policy and silent-install protections; unselected items stay in the queue. |
| Update machine-wide apps | Turn on **以管理员权限运行更新** under **运行计划** and save. Confirm the Windows UAC prompt. Unknown scopes are skipped by default. |
| Pause updates or quit | Choose 1, 4 or 24 hours, or pause until resumed. **退出托盘程序和后台维护** waits for any active installer, saves the queue and stops background maintenance until you reopen SilentUpdate. Your sign-in preference is preserved. |
| Run maintenance now | **立即维护** processes queued work or a due discovery. It skips idle, pause and time restrictions while retaining resource and conflict checks. |
| Investigate a failure | In **历史与日志**, filter by name, ID or outcome. Double-click a row for details or export the filtered history as JSON. |

Defaults use the `winget` source (`winget.sources: ["winget"]`, `winget.excludedSources: []`). With admin mode off, SilentUpdate updates only apps confirmed for the current user scope with `--scope user`; admin mode allows confirmed machine-scope apps with `--scope machine`. Source, exclusion, allowlist and silent-install rules still apply, and unknown scopes are skipped by default. Drivers and selected system components are skipped. After installation, SilentUpdate verifies the installed version through ARP and, when needed, `winget list` (including versioned display names such as WinRAR 7.30). Downgrade targets are rejected before install (`downgrade_blocked`); a post-install version lower than before or an unparseable version fails (`version_downgrade` / `version_unparseable`); an unchanged version is `version_not_changed` (or `version_unverified_stale_arp` when evidence suggests a stale ARP record); below-target is `version_mismatch`; and an unreadable version is `version_unverified` unless `winget.allowOutputOnlyVerification` is explicitly enabled and the output contains an explicit WinGet success message. SilentUpdate never requests a reboot or forcibly ends an installer. Third-party installers control their own behavior. Generic `.exe` installers without declared silent switches are skipped; the only reviewed `.exe` silent-capability exception is `winget` source `RARLab.WinRAR` 7.30.0, publisher `win.rar GmbH`, for the English x64 installer SHA-256 `fd96b506f92e06f5875734f7804ac8352058b892e547f6809f5c9946b83730b5`. Other versions, publishers, installer types or hashes are not approved, and no upgrade switch or hash bypass is injected.

**Sources and `msstore`.** Each enabled source is queried separately; an error, timeout, unrecognized output or unaccepted agreement on one source does not block discovery from the others, and discovery fails only when all enabled sources fail. If one source fails, **检查结果** keeps the successful sources' results with a partial-source warning, and JSON exposes `PartialDiscovery` and `FailedSources`; candidates and selections from a failed source or IDs that are ambiguous across sources are not trusted or installed and are reported in `Skipped` with reason codes such as `source_unverified` or `ambiguous_source`. Upgrades do not rewrite `config.json`, so older configs may still exclude `msstore` in `excludedSources`. To enable `msstore`, remove it from `excludedSources`, add it to `sources` (or use **更新策略 → Microsoft Store (msstore) → 一键准备 msstore**), and accept its source agreement in WinGet first; `excludedSources` still takes priority. SilentUpdate accepts package agreements during installation, but only the `winget` source's source agreement is accepted automatically; non-`winget` sources report `agreement_required` until accepted by the user. Support boundary: `winget` is the default fully supported source; `msstore` is optional and must be enabled manually, and only Store items that WinGet reports as updatable are considered. `msstore` items are verified by Store installer type and product ID without ARP scope inference or `--scope`, and still obey source, exclusion, allowlist and silent-install checks. Other custom or private sources are not specifically adapted; they must already be configured in WinGet, and whether they work depends on WinGet and its manifests.

**Hardened defaults.** `winget.allowUntrustedPath` defaults to `false` and `winget.trustedPaths` to `[]`; `winget.exe` outside the normal WindowsApps alias or a trusted signed system location is refused (`error.winget_untrusted_path`) unless `allowUntrustedPath` is `true` and the resolved absolute path is listed in `trustedPaths`. `winget.allowOutputOnlyVerification` defaults to `false` (output-only success is low-confidence and opt-in), `winget.acceptStaleArpIds` defaults to `[]` (exact case-insensitive IDs exempted from `version_not_changed` / `version_unverified_stale_arp`), and `winget.staleArpReviewThreshold` defaults to `2`. Private scripts load only from the explicit `SUPrivateScriptAllowList` in `SilentUpdate.psm1`: add new private script names there; an omitted script is ignored with a `module_unexpected_scripts` warning log, while a missing or reparse-point entry fails module import.

## Command line

Open a new terminal after deployment. `status`, `check`, `queue`, `history`, `logs`, `config` and `update` accept `--json`. Read-only commands never prompt for UAC. When admin mode is on, `silentupdate update` and `silentupdate uninstall` request UAC automatically when needed.

To update selected queue items manually, pass one or more WinGet IDs with repeated `--id` options (case-insensitive, duplicates ignored, at most 200) and request JSON output; plain `silentupdate update [--json]` still processes the queue as before:

```powershell
silentupdate update --id <ID> [--id <ID> ...] --json
```

Selected updates still require the same permission and scope, source, policy and silent-install protections as other maintenance. Unknown, ineligible, ambiguous or source-unverified selections are reported in `Skipped` without installing; a partial item failure returns `outcome: partial_success` with exit code 1 and keeps failed and unselected items in the queue. JSON includes counts, `RequestedIds`, `SelectedIds`, `Duplicates`, `Skipped`, `Results`, `PartialDiscovery`, `FailedSources` and `Success`.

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

Artifacts land in `dist\`. Tests use isolated directories and temporary scheduled tasks. Direct self-test runs require an isolated root, for example `SilentUpdate.exe --self-test <report> --test-root <dir>`; the test scripts pass it automatically.

[Architecture & configuration (中文)](docs/ARCHITECTURE.md) · [Testing](docs/TEST_REPORT.md) · [Report an issue](https://github.com/Wechsels/SilentUpdate/issues) · [MIT license](LICENSE)
