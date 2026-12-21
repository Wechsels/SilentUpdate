# SilentUpdate 2.1 · 测试说明

## 复现

在 Windows 桌面会话、仓库根目录运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend -CheckWindowPaint
```

去掉 `-SkipLiveBackend` 可额外检查本机电源、网络和 WinGet 发现。需要能注册当前用户的临时计划任务。测试使用独立目录和任务名，模拟托盘自启值；包安装通过测试替身执行，UAC 提权与 Highest 任务通过测试替身或模拟进程验证，不会弹出真实 UAC。`tests/artifacts/release-*/` 包含测试摘要、界面截图和诊断日志，可能带有本机路径。

`-CheckWindowPaint` 针对可交互的 Windows 桌面，从测试窗口客户区读取真实画面，与 `DrawToBitmap` 的离屏结果逐个比对按钮及开关；此模式要求窗口能完整显示。无桌面的 CI 保留离屏截图与交互测试。

## 覆盖范围

| 测试 | 核验内容 |
| --- | --- |
| `Run-Release-Tests.ps1` | 两次构建、签名状态、文件完整性至少 Medium（EXE / ZIP / 解压 EXE）、下载区域标记、SHA-256、解压后 EXE 一致性、双语文档、低完整性启动诊断、不可用临时目录诊断、托盘唤醒和退出 |
| `SelfTest.cs` | 内嵌资源、空闲 API、设置读写、隔离部署、七页界面与三种窗口尺寸、管理员开关默认关闭/保存 Highest/重启保持/关闭回落 Limited、取消授权回滚且保留原设置、历史筛选、预览到排除、拒绝无效配置、定时暂停和恢复 |
| `Run-Tests.ps1` | 系统安全条件、进程检测、队列中断与恢复、跨进程互斥、计划任务安装和卸载、默认 `install.json` 记录 `Limited` 与 `elevated=false` |
| `Test-Policy.ps1` | 配置类型与 `elevation.enabled` 默认值、跨午夜时段、每日重试、批量上限、规则变化、手动与自动维护、管理员模式未提权时 `elevation_required` 阻塞且不消耗队列/额度、任务权限选择 `Limited`/`Highest`、CLI update 与 Highest uninstall 模拟自提权及退出码透传 |
| `Test-Cli.ps1` | 命令参数、JSON 结构、暂停过期和历史筛选 |
| `Test-Winget.ps1` | 表格解析、来源与包筛选、异常和超时、进程退出码、管理员模式允许机器范围同时保留未知/过滤/不安全规则、`--scope machine`/`--scope user` 参数与按范围 ARP 校验 |
| `Test-Upgrade.ps1` | 数据保留、繁忙回滚、未归属目录和重解析点保护、命令入口自删除、非提权 Highest 安装拦截、任务注册失败回滚半安装 |
| `Test-Validator.ps1` | 源码及已部署布局、候选配置校验、C# 调用和临时文件清理 |

## 人工复核

- 在 Windows PowerShell 5.1 上使用 WinGet `v1.30.320` 进行真实只读预览（2.0 记录，2.1 未重跑实时后端）。该次发现 5 个候选，3 个机器级安装、1 个范围不明、1 个命中排除项。检查前后 `state.json` 的 SHA-256 一致。候选数量取决于本机环境。
- 从 `v1.1.0` 标签建立隔离部署，暂停后升级到 2.0（旧版升级实测记录保留，2.1 未重复真实旧版覆盖安装）。`config.json`、`state.json` 和 `history.json` 的文件哈希保持一致，暂停状态保留，`config --json` 可读到新增默认值。2.1 在自动化隔离测试中核验旧配置补齐 `elevation.enabled: false`，未对真实部署执行覆盖升级。
- 在 200% 系统缩放下检查真实窗口，另以 `SILENTUPDATE_TEST_DPI` 分别设为 `96`、`120`、`144`、`168` 模拟应用布局（2.0 记录）。五档共 50 个画面通过按钮与开关像素检查，覆盖七个页面、紧凑布局和恢复窗口后的宽屏布局。在临时构建中还原错误的 `Opaque` 标记后，测试成功检出残影。文档截图取自真实窗口，使用隔离环境中的示例历史与队列；2.1 的 `01-overview`、`03-history`、`04-schedule`、`06-policy` 取自带 `-CheckWindowPaint` 的最终测试运行，该次系统缩放为 125%（`scale=1.25`），10 个画面像素比对通过。

## 2.1.0 实际测试结果

2026-12-21 在 Windows 桌面会话执行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend -CheckWindowPaint`，退出码 `0`：

- 发布检查：`Release checks passed: 22 / 22; failed: 0`（两次构建、完整性、MOTW、签名状态、校验和、自检、UI 冒烟、低完整性诊断、临时目录诊断、托盘交互与后端套件）。
- 托盘自检：7 / 7 项通过，版本 `2.1.0`，内嵌 payload 61,830 字节。
- 界面冒烟：10 张截图，`windowPaint=true`，`scale=1.25`，`configSave=true`、`elevationSave=true`、`elevationRollback=true`。
- 后端套件：`Tests passed: 17; failed: 0`；其中 Policy 18 项、CLI 11 项（失败 0）、Winget 7 项、Upgrade 9 项、Validator 通过。
- 低完整性启动与不可用临时目录均按预期以非零码退出，并命中对应中文诊断提示。

## 验证边界

真实 UAC 确认/取消对话框、真实 `Highest` 计划任务注册与登录运行、真实管理员模式下更新机器级软件均未实测；自动化只验证参数、元数据、回滚与模拟路径，不能替代人工 UAC 冒烟。测试没有实际升级第三方软件，无法保证每种安装器都支持静默模式、无重启或完全无弹窗。没有穷举不同 Windows 版本、显示器缩放组合、组策略及软件源。低完整性诊断通过测试环境变量注入 RID 验证，临时目录不可用通过占用路径模拟。构建校验只验证本次输出，下载后的系统信任提示取决于签名、来源和本机策略。

[GitHub Actions 运行记录](https://github.com/Wechsels/SilentUpdate/actions/workflows/release.yml) · [发布文件与校验值](https://github.com/Wechsels/SilentUpdate/releases)
