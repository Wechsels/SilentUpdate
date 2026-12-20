# SilentUpdate 2.0 · 架构与配置

## 进程边界

`SilentUpdate.exe` 是 .NET Framework 4.8 的 WinForms 托盘程序，内嵌 Windows PowerShell 模块、脚本和消息资源。界面读取本地 JSON，检查更新、手动维护、暂停和卸载共用部署后的 CLI。关闭窗口会隐藏它，退出托盘后计划任务仍能运行。

| 入口 | 用途 |
| --- | --- |
| `SilentUpdate.exe` | 首次部署并显示托盘图标；已有实例时打开窗口 |
| `SilentUpdate.exe --show` | 启动并打开设置 |
| `SilentUpdate.exe --exit` | 请求当前会话的托盘实例退出 |
| `silentupdate help` | 查看已部署的命令行入口及参数 |
| `silentupdate config --json` | 查看补齐默认值后的有效配置 |

托盘用会话互斥锁保证单实例，使用命名事件接收显示和退出请求。安装或升级时，`BackendService` 在临时目录展开资源，检查已有部署，调用 `install.ps1`，完成后清理本次临时目录。设置窗口和托盘保持响应。

默认计划任务 `SilentUpdate-Monitor` 以交互用户的有限权限运行。登录时触发，每 15 分钟检查一次；若已有实例，计划任务忽略本次启动。`wscript.exe` 调用 `scripts/start-hidden.vbs` 启动 `monitor.ps1`。关闭登录自启会删除当前用户的 `Run` 值并禁用任务，已运行的进程仍可继续。需要马上暂停自动维护时，使用 `silentupdate pause`。

托盘通过 `scripts/set-monitor.ps1` 切换任务。安装、切换和卸载前都会核对任务调用的 `wscript.exe` 及运行目录下的启动脚本，避免操作其他同名任务。

## 运行目录

新 EXE 部署到 `%LOCALAPPDATA%\SilentUpdate`。兼容旧安装时，托盘优先查找 `%ProgramData%\SilentUpdate`，再查找当前用户目录。直接运行源码中的 `install.ps1` 默认使用 ProgramData。请避免同时维护两套部署。

| 文件 | 内容 |
| --- | --- |
| `install.json` | 产品、版本、运行目录、任务和命令路径 |
| `config.json` | 维护设置，`schemaVersion` 仍为 `1` |
| `state.json` | 监控心跳、当前阶段、阻塞原因、队列和上次结果 |
| `control.json` | 暂停、UTC 截止时间、停止请求 |
| `history.json` | 逐包历史，默认保留最近 1,000 条 |
| `logs/silentupdate.log` | 运行日志，默认每 2 MiB 轮转，保留 5 个旧文件 |

托盘的 `tray.json` 和 `tray.log` 位于当前用户的 `SilentUpdate` 目录。自启副本为 `%LOCALAPPDATA%\Programs\SilentUpdate\SilentUpdate.exe`，命令入口为 `%LOCALAPPDATA%\Microsoft\WindowsApps\silentupdate.cmd`。

## 配置示例

以下配置只允许在工作日晚上启动维护，每次最多处理两个包。请合并到现有 `config.json` 中；同名数组会整体替换。也可使用界面的「运行计划」和「更新策略」。

```json
{
  "schedule": {
    "window": {
      "enabled": true,
      "days": [1, 2, 3, 4, 5],
      "start": "22:00",
      "end": "07:00"
    },
    "maxPackagesPerRun": 2
  },
  "winget": {
    "includeIds": ["GitHub.GitHubDesktop", "Microsoft.VisualStudioCode"]
  }
}
```

- 自动时段默认关闭。以电脑本地时间计算，周日为 `0`，周六为 `6`。起点包含、终点不包含，二者不能相等。周五 22:00 开始的时段持续到周六 07:00。
- `maxPackagesPerRun` 默认为 `0`，表示不限。达到上限后保留剩余队列，下个监控周期可以继续。它限制每批数量，不限制整晚的总数。
- `includeIds` 默认为空，支持不区分大小写的通配符。来源、`excludeIds` 和 `excludeNamePatterns` 优先。后者是正则表达式。队列中的项目在执行前会按这一轮的规则重新筛选。
- 监控默认每 60 秒读取配置。保存时先调用 `scripts/validate-config.ps1`，把临时文件交给与监控相同的验证器。若配置已被外部修改，界面会拒绝覆盖，需重新载入。未编辑的键会保留。
- 升级前请检查旧的 `safety.requireIdle`。若显式设为 `false`，2.0 会在自动监控和包与包之间都跳过空闲等待，可能在使用电脑时启动更新。需要空闲保护时请保持默认值 `true`。

## 从发现到安装

1. 自动监控检查停止、暂停、维护时段和空闲要求。默认空闲 30 分钟，要求接通电源、CPU 低于 30%、磁盘忙碌率低于 80%、可用内存至少 2,048 MB，且网络可用、没有冲突任务。计算和传输进程按进程名识别，常驻同步软件可能让维护一直等待，可在「安全条件」调整。
2. 每个本地自然日最多完成一次全量发现，失败后默认等 30 分钟再试。`silentupdate check --json` 只返回 `DiscoverySucceeded`、错误信息、`All`、`Eligible` 和 `Skipped` 等预览数据，不消耗每日额度。
3. `Winget.ps1` 解析 `winget upgrade` 的列表，通过卸载注册表判断范围，再用 `winget show` 检查适用性及安装器类型。默认跳过无法确认的项目。类型名单只能估计静默能力，第三方安装器仍可能显示窗口。安装命令始终使用 `--scope user`、精确 ID、目标版本、指定来源、`--silent` 和 `--disable-interactivity`，并接受相关协议。
4. 维护互斥锁串行化手动和自动执行。每次只启动一个包。自动维护中检测到用户活动、暂停或时段结束时，当前安装可以完成，剩余项目保留。默认不请求关闭进程；`interruption.safeCancelPackageIds` 仅允许尝试正常关闭窗口。单包默认超时 45 分钟，超时后记录进程并中断本轮。
5. 失败项默认从 180 分钟开始指数退避，最长 1,440 分钟，每日最多尝试 3 次。手动 `silentupdate update` 可跳过空闲、暂停、维护时段和包重试等待，仍遵守停止请求、资源检查、冲突检测、批量和每日上限。

`silentupdate pause --minutes 90` 将截止时间写为 UTC；可选范围为 1 至 10,080 分钟。不带参数则持续暂停至 `resume`。暂停状态在读取时检查到期，重新启动程序后仍有效。

## 升级、恢复与卸载

升级前先备份运行目录、退出旧托盘并等待安装完成。升级验证安装标记、路径、配置和命令文件，等待监控与维护释放互斥锁，再分阶段替换 `modules/SilentUpdate`、`scripts` 和 `resources`。缺少的配置项在内存中补齐，不会因升级重写原配置。

若升级或卸载提示繁忙，请等正在执行的任务完成后重试。配置错误可在「关于」中打开 `config.json` 修复。若提示目录归属不明或存在重解析点，请核对真实路径和备份，避免直接删除该目录。

「关于 → 完整卸载」会移除匹配的任务、命令入口和运行目录，成功后清理托盘自启与程序副本。仅执行 `silentupdate uninstall` 会卸载后端；桌面用户请从界面完整卸载。下载目录中的原 EXE 由用户自行保管。
