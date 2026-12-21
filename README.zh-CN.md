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

**管理员模式。** 在 **运行计划** 打开 **以管理员权限运行更新** 并保存，确认一次 Windows UAC 授权后，后台计划任务以最高权限运行，可更新当前用户和机器范围的软件。关闭该开关并保存时需要再次授权。默认仍保持最低权限。

从 1.x 或 2.0 升级时，先在托盘菜单退出旧版，等待正在进行的安装完成，再运行新 EXE。已有配置、历史和待处理队列会保留。

## 控制更新范围

| 想做什么 | 操作 |
| --- | --- |
| 只在工作日夜间运行 | 选择周一至周五，设为 `22:00` 至 `07:00`。跨午夜按开始日计算，周五的时段会延续到周六早上。 |
| 只更新指定软件 | 在 **更新策略 → 仅更新这些 ID** 每行填一个 WinGet ID，支持 `*`。留空允许所有符合条件的软件。排除规则优先。 |
| 更新机器级安装的软件 | 在 **运行计划** 打开 **以管理员权限运行更新** 并保存，确认 Windows UAC 授权。未知范围默认跳过。 |
| 暂时让出电脑 | 在托盘菜单暂停 1、4、24 小时，或暂停到手动恢复。退出托盘只关闭界面，后台监控继续。 |
| 立即运行一次 | **立即维护** 会跳过空闲等待、暂停及维护时段，仍检查资源与冲突。它处理维护队列或到期的发现任务。 |
| 排查失败 | 在 **历史与日志** 按名称、ID 或结果筛选，双击记录查看详情，也可以导出筛选后的 JSON。 |

默认仅使用 `winget` 源；未开启管理员模式时，只更新已确认当前用户范围的项目并使用 `--scope user`。开启管理员模式后可更新已确认的机器范围项目，安装时使用 `--scope machine`，仍遵守来源、排除、白名单和静默安装规则；未知范围默认跳过。驱动和部分系统组件不自动更新。安装时 WinGet 会自动接受软件包与来源协议。SilentUpdate 不请求重启，不强制结束安装器。第三方安装器的行为取决于发布者。

## 命令行

首次部署后打开新终端。界面及命令提示使用简体中文。`status`、`check`、`queue`、`history`、`logs` 和 `config` 均支持 `--json`。只读命令不会弹出 UAC。开启管理员模式后，`silentupdate update` 和 `silentupdate uninstall` 在需要时会自动请求 UAC。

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

构建产物在 `dist\`。测试使用隔离目录和临时计划任务。详见 [架构与配置](docs/ARCHITECTURE.md) · [测试说明](docs/TEST_REPORT.md) · [反馈问题](https://github.com/Wechsels/SilentUpdate/issues) · [MIT 许可](LICENSE)
