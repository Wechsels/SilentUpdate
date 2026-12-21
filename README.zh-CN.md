<p align="center"><img src="docs/images/mark.png" width="72" alt=""></p>
<h1 align="center">SilentUpdate</h1>
<p align="center">电脑闲下来，再更新应用。</p>
<p align="center">
  <a href="https://github.com/Wechsels/SilentUpdate/releases/latest/download/SilentUpdate.exe"><strong>下载 Windows 版</strong></a> ·
  <a href="https://github.com/Wechsels/SilentUpdate/releases/latest">版本说明与校验值</a> ·
  <a href="README.md">English</a>
</p>

SilentUpdate 是一款 Windows 托盘工具，使用 WinGet 逐个更新软件。默认等待电脑连续空闲 30 分钟、接通电源且系统负载合适，并以普通用户权限运行。你回来后，它会让当前安装完成，把剩下的留到下次空闲。

需要更新机器级安装的软件时，可在 **运行计划** 开启管理员模式。

![SilentUpdate 维护概览，使用示例数据](docs/images/01-overview.png)

[运行计划](docs/images/04-schedule.png) · [更新策略](docs/images/06-policy.png) · [历史与日志](docs/images/03-history.png)

## 开始使用

需要 Windows 10 / 11、.NET Framework 4.8、Windows PowerShell 5.1 和较新版 [WinGet](https://learn.microsoft.com/zh-cn/windows/package-manager/winget/)。在终端输入 `winget upgrade --help`，确认支持 `--output-locale`。

1. 下载并运行 `SilentUpdate.exe`。首次运行会为当前用户部署后台组件、注册计划任务并开启登录自启。默认只显示托盘图标。
2. 双击托盘图标或再次启动程序。点 **检查更新** 预览可更新和跳过的软件，检查不会安装软件或改变队列。
3. 在 **运行计划** 选择星期、时段和每批数量；在 **安全条件** 调整资源阈值与冲突进程。点 **保存设置**，下个监控周期生效。

**管理员模式与启动设置。** **运行计划** 中的 **登录后自动启动**（默认开启，保存在 `tray.json`）与 **以管理员权限运行更新**（默认关闭，保存在 `config.json`）是两个独立设置。开启或关闭管理员模式，或在管理员模式下修改登录自启，都会请求 Windows UAC；取消或失败时保留原设置。管理员模式让后台任务以 `Highest` 权限运行，可更新已确认的机器范围软件；默认仍保持最低权限。若旧版已开启管理员模式，升级后首次启动不会自动提权：请打开窗口点击 **授权修复后台**，明确触发 Windows UAC 后完成后台升级/修复；取消会保留原有状态，可再次点击重试。SilentUpdate 不保存凭据、不安装常驻提权服务；UAC 提示、组策略及标准用户限制由 Windows 控制。

从 2.2.0 或更早版本升级时，先在托盘菜单退出旧版，等待正在进行的安装完成，再运行新 EXE。已有配置、历史、待处理队列和托盘设置（包括登录自启）会保留，后台组件会替换，计划任务会重新注册。管理员模式开启时，旧版管理员后台不会自动提权：请在窗口点击 **授权修复后台** 明确触发 UAC，或在管理员终端运行新 EXE；取消会保留原有状态并允许重试。

## 控制更新范围

| 想做什么 | 操作 |
| --- | --- |
| 只在工作日夜间运行 | 选择周一至周五，设为 `22:00` 至 `07:00`。跨午夜按开始日计算，周五的时段会延续到周六早上。 |
| 只更新指定软件 | 在 **更新策略 → 仅更新这些 ID** 每行填一个 WinGet ID，支持 `*`。留空允许所有符合条件的软件。排除规则优先。 |
| 手动更新勾选的项目 | 在队列页的 **待处理** 或 **检查结果** 中勾选可更新项目（可用 **全选可更新**），再点 **升级选中项**；也可运行 `silentupdate update --id <ID> [--id <ID> ...] --json` 指定最多 200 个不重复 WinGet ID。仍遵守权限与范围、来源、策略和静默安装保护；未勾选项目保留在队列中。 |
| 更新机器级安装的软件 | 在 **运行计划** 打开 **以管理员权限运行更新** 并保存，确认 Windows UAC 授权。未知范围默认跳过。 |
| 暂停或完全退出 | 可在托盘菜单暂停 1、4、24 小时，或暂停到手动恢复。点 **退出托盘程序和后台维护** 会等待正在执行的安装安全结束、保留队列并停止后台维护。重新打开程序后可继续；登录自启设置保留。 |
| 立即运行一次 | **立即维护** 会跳过空闲等待、暂停及维护时段，仍检查资源与冲突。它处理维护队列或到期的发现任务。 |
| 排查失败 | 在 **历史与日志** 按名称、ID 或结果筛选，双击记录查看详情，也可以导出筛选后的 JSON。 |

默认仅使用 `winget` 源（`winget.sources` 默认 `["winget"]`，`winget.excludedSources` 默认 `[]`）；未开启管理员模式时，只更新已确认当前用户范围的项目并使用 `--scope user`。开启管理员模式后可更新已确认的机器范围项目，安装时使用 `--scope machine`，仍遵守来源、排除、白名单和静默安装规则；未知范围默认跳过。驱动和部分系统组件不自动更新。安装后 SilentUpdate 会通过 ARP 并在需要时查询 `winget list` 校验实际版本（兼容带版本号的显示名，如 WinRAR 7.30）。目标版本低于已安装版本会在安装前被硬拒绝（`downgrade_blocked`）；安装后版本低于更新前或版本号不可解析会记为失败（`version_downgrade` / `version_unparseable`）；版本未变化记为 `version_not_changed`（若证据显示 ARP 记录陈旧则为 `version_unverified_stale_arp`），低于目标版本记为 `version_mismatch`；无法读取实际版本时记为 `version_unverified`，只有显式开启 `winget.allowOutputOnlyVerification` 且输出包含明确 WinGet 成功提示才以低置信度接受。SilentUpdate 不请求重启，不强制结束安装器。第三方安装器的行为取决于发布者。普通 `.exe` 安装器未声明静默开关时会被跳过；唯一经复核的 `.exe` 静默能力记录限定为 `winget` 源 `RARLab.WinRAR` 7.30.0、发布者 `win.rar GmbH`、英文 x64 安装器 SHA-256 `fd96b506f92e06f5875734f7804ac8352058b892e547f6809f5c9946b83730b5`；其他版本、发布者、安装器类型或哈希不获批，也不会注入升级开关或绕过哈希。

**来源与 `msstore`。** 每个启用来源独立发现；单个来源报错、超时、输出无法识别或来源协议未接受，不会阻塞其他来源，只有全部启用来源失败才判定发现失败。单个来源失败时，**检查结果** 仅显示成功来源的结果并提示部分来源失败，JSON 通过 `PartialDiscovery` 和 `FailedSources` 暴露失败来源；来自失败来源或跨来源存在歧义的候选与勾选不会被视为已验证项目安装，会在 `Skipped` 中以 `source_unverified`、`ambiguous_source` 等原因码说明。升级不会重写 `config.json`，旧版配置的 `excludedSources` 可能仍包含 `msstore`。手动启用 `msstore` 时，需将它从 `excludedSources` 移除并加入 `sources`（或使用 **更新策略 → Microsoft Store (msstore) → 一键准备 msstore**），并先在 WinGet 中由用户接受其来源协议；排除仍优先于启用。安装时 SilentUpdate 会自动接受软件包协议，但只有 `winget` 源的来源协议会自动接受，其他来源在用户接受前会报告 `agreement_required`。支持边界：`winget` 是默认完整支持的来源；`msstore` 为可选手动启用，只处理 WinGet 能发现更新的商店项目，按商店安装器类型与 Product ID 校验，不推断 ARP 用户/机器范围、不传 `--scope`，仍遵守来源、排除、白名单和静默安装保护。其他自定义或私有来源没有专门适配，必须已在 WinGet 中配置，是否可用取决于 WinGet 及其清单。

**安全加固默认值。** `winget.allowUntrustedPath` 默认 `false`，`winget.trustedPaths` 默认 `[]`；位于常规 WindowsApps 别名或受信任签名系统位置之外的 `winget.exe` 会被拒绝（`error.winget_untrusted_path`），除非同时开启 `allowUntrustedPath` 并把解析后的绝对路径加入 `trustedPaths`。`winget.allowOutputOnlyVerification` 默认 `false`（仅凭输出文本判成功属于低置信度选项，需显式开启），`winget.acceptStaleArpIds` 默认 `[]`（按精确、不区分大小写的 ID 将 `version_not_changed` / `version_unverified_stale_arp` 接受为成功），`winget.staleArpReviewThreshold` 默认 `2`。私有脚本只按 `SilentUpdate.psm1` 的显式清单 `SUPrivateScriptAllowList` 加载：新增私有脚本必须同步加入文件名；遗漏会被忽略并记录 `module_unexpected_scripts` 警告日志，清单中文件缺失或为重解析点则模块导入失败关闭。

## 命令行

首次部署后打开新终端。界面及命令提示使用简体中文。`status`、`check`、`queue`、`history`、`logs`、`config` 和 `update` 均支持 `--json`。只读命令不会弹出 UAC。开启管理员模式后，`silentupdate update` 和 `silentupdate uninstall` 在需要时会自动请求 UAC。

手动更新队列中勾选的项目时，可用重复的 `--id` 指定一个或多个 WinGet ID（不区分大小写，重复项忽略，最多 200 个）并输出 JSON；不带 `--id` 的 `silentupdate update [--json]` 仍按原方式处理队列：

```powershell
silentupdate update --id <ID> [--id <ID> ...] --json
```

手动指定的项目仍受权限与范围、来源、策略和静默安装保护。未知、不可选、歧义或来源未验证的项目会在 `Skipped` 中说明且不会安装；逐项部分失败返回 `outcome: partial_success` 和退出码 1，失败项与未勾选项保留在队列中。JSON 包含计数、`RequestedIds`、`SelectedIds`、`Duplicates`、`Skipped`、`Results`、`PartialDiscovery`、`FailedSources` 和 `Success`。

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

## 数据与卸载

新部署使用 `%LOCALAPPDATA%\SilentUpdate`，兼容已有的 `%ProgramData%\SilentUpdate`。在 **关于** 中可打开运行目录、编辑 `config.json` 或完整卸载。卸载会删除本机配置、历史、队列和日志，请先备份。导出的记录可能包含应用清单和本机路径。

用 `Get-FileHash .\SilentUpdate.exe -Algorithm SHA256` 与发布页的 `SHA256SUMS.txt` 核对，并查看 `build-info.json` 中的 `signature.status`。未签名版本可能触发 Windows 未知发布者警告。

## 开发

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\Build-Release.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend
```

构建产物在 `dist\`。测试使用隔离目录和临时计划任务。直接运行自检必须提供隔离目录，例如 `SilentUpdate.exe --self-test <报告路径> --test-root <目录>`；测试脚本会自动传入。详见 [架构与配置](docs/ARCHITECTURE.md) · [测试说明](docs/TEST_REPORT.md) · [反馈问题](https://github.com/Wechsels/SilentUpdate/issues) · [MIT 许可](LICENSE)
