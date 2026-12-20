# SilentUpdate 2.0 · 测试说明

## 复现

在 Windows 桌面会话、仓库根目录运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend
```

去掉 `-SkipLiveBackend` 可额外检查本机电源、网络和 WinGet 发现。需要能注册当前用户的临时计划任务。测试使用独立目录和任务名，模拟托盘自启值；包安装通过测试替身执行。`tests/artifacts/release-*/` 包含测试摘要、界面截图和诊断日志，可能带有本机路径。

在可交互的 Windows 桌面上加 `-CheckWindowPaint`，可从测试窗口的客户区读取真实画面，与 `DrawToBitmap` 的离屏结果逐个比对按钮及开关。此模式要求窗口能完整显示。无桌面的 CI 保留离屏截图与交互测试。

## 覆盖范围

| 测试 | 核验内容 |
| --- | --- |
| `Run-Release-Tests.ps1` | 两次构建、签名状态、下载区域标记、SHA-256、解压后 EXE 一致性、双语文档、托盘唤醒和退出 |
| `SelfTest.cs` | 内嵌资源、空闲 API、设置读写、隔离部署、七页界面与三种窗口尺寸、历史筛选、预览到排除、拒绝无效配置、定时暂停和恢复 |
| `Run-Tests.ps1` | 系统安全条件、进程检测、队列中断与恢复、跨进程互斥、计划任务安装和卸载 |
| `Test-Policy.ps1` | 配置类型、跨午夜时段、每日重试、批量上限、规则变化、手动与自动维护 |
| `Test-Cli.ps1` | 命令参数、JSON 结构、暂停过期和历史筛选 |
| `Test-Winget.ps1` | 表格解析、来源与包筛选、异常和超时、进程退出码 |
| `Test-Upgrade.ps1` | 数据保留、繁忙回滚、未归属目录和重解析点保护、命令入口自删除 |
| `Test-Validator.ps1` | 源码及已部署布局、候选配置校验、C# 调用和临时文件清理 |

## 人工复核

- 在 Windows PowerShell 5.1 上使用 WinGet `v1.30.320` 进行真实只读预览。该次发现 5 个候选，3 个机器级安装、1 个范围不明、1 个命中排除项。检查前后 `state.json` 的 SHA-256 一致。候选数量取决于本机环境。
- 从 `v1.1.0` 标签建立隔离部署，暂停后升级到 2.0。`config.json`、`state.json` 和 `history.json` 的文件哈希保持一致，暂停状态保留，`config --json` 可读到新增默认值。
- 在 200% 系统缩放下检查真实窗口，另以 `SILENTUPDATE_TEST_DPI` 分别设为 `96`、`120`、`144`、`168` 模拟应用布局。五档共 50 个画面通过按钮与开关像素检查，覆盖七个页面、紧凑布局和恢复窗口后的宽屏布局。在临时构建中还原错误的 `Opaque` 标记后，测试成功检出残影。文档截图取自真实窗口，使用隔离环境中的示例历史与队列。

## 验证边界

测试没有实际升级第三方软件，无法保证每种安装器都支持静默模式、无重启或完全无弹窗。没有穷举不同 Windows 版本、显示器缩放组合、组策略及软件源。构建校验只验证本次输出，下载后的系统信任提示取决于签名、来源和本机策略。

[GitHub Actions 运行记录](https://github.com/Wechsels/SilentUpdate/actions/workflows/release.yml) · [发布文件与校验值](https://github.com/Wechsels/SilentUpdate/releases)
