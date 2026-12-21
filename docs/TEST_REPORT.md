# SilentUpdate 2.2 · 测试说明

## 隔离验证方式

在 Windows 桌面会话、仓库根目录运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend -CheckWindowPaint
```

- `Run-Release-Tests.ps1` 会调用 `Build-Release.ps1` 两次，检查 `dist\` 产物的版本/文件一致性、签名状态、MOTW、文件完整性（至少 Medium）、归档、SHA-256、ZIP 内容与解压 EXE 一致性，并依次运行托盘自检、设置界面冒烟（可选真实像素比对）、低完整性/不可用临时目录诊断、隔离托盘进程检查和后端测试套件。摘要与诊断写入 `tests/artifacts/release-*/`，可能包含本机路径。
- `-SkipLiveBackend` 向 `Run-Tests.ps1` 传入 `-SkipLiveEnvironment`：跳过本机实时电源/网络/WinGet 探测，以及需要真实注册临时计划任务的后端部署/自启集成组（该组显示 `[SKIP]`）。去掉该开关会执行这些检查，需要能注册当前用户的临时计划任务；托盘集成检查本身也会使用独立测试根目录和临时任务名（如 `SilentUpdate-ReleaseTray-<PID>`），并在结束时清理。
- 自检和界面冒烟必须显式隔离：`SilentUpdate.exe --self-test <report> --test-root <dir>`，以及 `SilentUpdate.exe --ui-smoke <out> --test-root <dir>` 或 `--ui-qa <out> --test-root <dir>`（`--test-task` 可指定测试任务名）。缺少 `--test-root`、指向受保护路径或重解析点会被拒绝；`Run-Release-Tests.ps1` 会自动生成并传入隔离目录。`-CheckWindowPaint` 只用于可交互桌面，读取真实窗口客户区并与 `DrawToBitmap` 逐个比对按钮/开关，要求窗口完整显示；无桌面环境只保留离屏截图和交互检查。`-KeepArtifacts` 可保留测试产物与隔离根目录。
- `Run-Tests.ps1` 自身在临时目录中运行核心用例，并串行调用子套件：`Policy`、`Cli`、`Winget`、`WingetSources`、`ElevationPassThrough`、`Upgrade`、`Validator`、`IntegrationManual`。其中 `IntegrationManual` 在临时工作区部署隔离运行时并编译 `winget.exe` 测试替身，同时把 `Register-ScheduledTask`/`Unregister-ScheduledTask` 替换为抛错，确保不会触碰真实计划任务。`Test-TrayLifecycle.ps1` 是独立的托盘生命周期回归脚本（使用隔离测试根目录），不在 `Run-Tests.ps1` 的默认子套件列表中。

## 2.2 覆盖范围

| 测试 | 核验内容 |
| --- | --- |
| `Run-Release-Tests.ps1` | 两次构建、签名状态、构建脚本未改全局安全策略、最终产物无 MOTW、定向 MOTW 清理、EXE/ZIP/解压 EXE 完整性至少 Medium、体积阈值、归档与 `SHA256SUMS.txt`、解压后 EXE 一致性、自检、设置界面冒烟、低完整性启动诊断、不可用临时目录诊断、隔离托盘后台/自启/单实例显示/退出 |
| `SelfTest.cs` | `--self-test` 隔离守卫（缺 `--test-root`、受保护路径、重解析点拒绝）、版本、空闲 API、内嵌 payload、`tray.json` 读写、JSON 往返、定向清理 `Zone.Identifier`；UI 冒烟覆盖七页、紧凑与宽屏截图、设置保存重载、管理员开关保存/重启保持/关闭回落及取消回滚（模拟 helper）；`--ui-qa` 覆盖页面点击、刷新/F5、暂停恢复、预览、队列勾选/全选/无效 ID 拒绝、部分来源失败提示、失败/成功/部分成功反馈、配置错误恢复、主题/布局/窗口像素 |
| `Run-Tests.ps1` | 空闲判定、安全条件（CPU/内存/磁盘/电源/网络/VASP/传输/冲突）、队列中断恢复、跨进程互斥、日志轮转与历史裁剪、状态修复与原子写入；完整模式下验证临时任务安装/启用/禁用/卸载与默认 `Limited` 元数据 |
| `Test-Policy.ps1` | 默认配置合并与 `winget.sources`/`excludedSources` 校验、旧配置兼容、时段/重试/批量上限、动态规则筛选、手动与自动维护、部分失败 `partial_success`、未提权管理员模式 `elevation_required` 阻塞且不改队列/额度、任务权限 `Limited`/`Highest`、模拟 CLI 自提权与资源探针 |
| `Test-Cli.ps1` | 帮助/版本/UTF-8、暂停与恢复、状态/配置/队列/历史/检查 JSON、`update --id` 参数校验、去重、仅更新所选项目、未知/不可选/歧义/不匹配项目报告、部分来源失败与队列保留、安全/发现失败反馈、管理员模式前置 guard、`update --json` 字段与退出码 |
| `Test-Winget.ps1` | 列表解析（旧/新列、中文、ANSI）、来源与排除优先级、异常/超时/失败安全、ARP 范围解析、`show` 身份/来源/发布者/哈希/静默能力/商店校验、WinRAR 7.30.0 英文 x64 哈希白名单及版本/发布者/哈希不匹配拒绝、更新参数与范围、安装后版本核验（不变化/降级/低于目标均不判成功）、`winget list` 3/4/5 列与本地化、参数引用与超时 |
| `Test-WingetSources.ps1` | 默认仅 `winget` 且 `excludedSources` 为空、显式 `msstore`、仅有 `sources` 的旧配置、排除优先、各来源失败/超时/异常隔离、协议未接受不自动接受且不阻塞其他来源、来源列解析、表尾注释与严格 ID |
| `Test-ElevationPassThrough.ps1` | 提权包装器对普通 `update` 不透传多余参数、重复 `--id` 与 `--json` 及特殊字符/中文路径透传、非取消退出码 `2` 原样返回、只读命令不请求提权、取消 UAC 返回 `2` 且同一会话相同请求不重复弹窗、监控循环重试与配置错误处理 |
| `Test-Upgrade.ps1` | 升级保留配置/队列/历史/暂停状态、繁忙/失败回滚、未归属目录与重解析点保护、外来命令入口保护、非提权 `Highest` 安装拦截且不改目标、任务注册失败回滚、自删除命令入口退出码 |
| `Test-Validator.ps1` | 默认/部分/空对象/显式 `msstore`/旧 `sources` 配置校验、空来源与类型错误、只读验证不修改候选或正式配置、源码与部署布局、`ConfigValidator.cs` 编译及 `msstore`/非法候选处理 |
| `Test-IntegrationManual.ps1` | 隔离运行时 + 编译 `winget` 替身：所选更新成功与未选队列保留、逐项部分失败 `partial_success`、未知/重复参数/恶意 ID 拒绝且不改状态、范围/策略/静默安装保护、管理员模式未提权在发现前阻塞、版本不升反降不判成功、重复发现行歧义拒绝、无 `--id` 的旧 `update --json` 仍工作 |
| `Test-TrayLifecycle.ps1`（独立脚本） | 编译托盘测试宿主并验证隔离根下的启动、托盘菜单、窗口隐藏/重建、后台显示回调与退出行为 |
| `Test-WindowScale.ps1`（独立脚本） | 隔离根下检查基线、微缩放、还原、最大化和恢复五个阶段的字体有效性、绘制失败与线程异常 |

## 2.2.1 实际测试结果

2026-12-21 在 Windows 桌面会话执行，全部通过：

- 发布与桌面：`tests\Run-Release-Tests.ps1 -SkipBackendTests -CheckWindowPaint` 退出码 `0`，`Release checks passed: 31 / 31; failed: 0`。包含两次构建、产物与校验和、自检、界面冒烟、低完整性与临时目录诊断、托盘单实例、退出等待正在进行的维护、退出后停止监控且计划启动器不再拉起、重开恢复并保留手动暂停、旧版 2.2.0 `Highest` 退出的停止请求归属、启动期间立即 `--exit` 和无实例 `--exit`。产物为未签名的 2.2.1 构建。
- 后端：`tests\Run-Tests.ps1 -SkipLiveEnvironment` 退出码 `0`，`Tests passed: 16; failed: 0`；Policy 24 项、CLI 25 项、Winget 13 项、WingetSources 7 项、提权透传与监控 10 项、Upgrade、Validator、手动集成 8 项。`-SkipLiveEnvironment` 按预期跳过实时电源/网络/WinGet 探测和需要真实临时任务的后端集成组。
- 界面：`--ui-qa --test-root --check-window-paint` 退出码 `0`，21 项检查全部通过，`windowPaint=true`，`scale=2.683239`。`Test-TrayLifecycle.ps1` 15 项、`Test-WindowScale.ps1` 五阶段均通过，绘制失败、无效字体和线程异常均为 0。
- 实时进度：隔离 `winget` 替身探针 10 / 10；首个下载事件在替身启动后约 209 ms 到达，早于替身结束约 2257 ms。提权路径同样验证了进度在子进程结束前到达。
- 验证边界：真实 UAC 确认/取消对话框、真实 `Highest` 计划任务注册与登录运行、真实管理员模式下更新机器级软件、旧版管理员后台点击「授权修复后台」后的真实 UAC 升级流程及宿主真实软件升级均未执行。上述验证使用隔离测试根、替身与模拟 CLI，未弹出真实 UAC，未升级任何第三方软件，未改动本机配置、自启注册表或既有计划任务。

## 2.2.0 实际测试结果（历史记录）

2026-12-21 执行 `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File tests\Run-Tests.ps1 -SkipLiveEnvironment`，退出码 `0`：

- 后端套件：`Tests passed: 16; failed: 0`；子套件 Policy 24 项、CLI 24 项（失败 0）、Winget 11 项、WingetSources 7 项、提权透传与监控 8 项（失败 0）、Upgrade 8 项、Validator 通过、手动集成 8 项（失败 0）。`-SkipLiveEnvironment` 按预期跳过了实时 VASP、AC/网络探测、实时 WinGet 发现和需要真实注册临时任务的后端集成组。
- 独立托盘回归：15 项检查通过（使用隔离测试根目录）。
- 真实只读扫描：使用现有管理员模式配置的临时副本，唯一来源为 `winget`；`DiscoverySucceeded=true`，共发现 5 项，其中 4 项符合、1 项按 `excluded_id` 跳过。扫描未触发真实 UAC，也未执行安装。
- 整窗自检与界面（隔离测试根目录、fixture 与模拟 CLI）：`--self-test --test-root` 8 / 8 项通过（含隔离路径、版本、内嵌 payload、托盘设置、JSON 往返与 `Zone.Identifier` 清理）；`--ui-qa --test-root --check-window-paint` 18 / 18 项通过、失败 0；`--ui-smoke --test-root --check-window-paint` 退出码 0，`windowPaint=true`，配置保存、管理员开关保存与取消回滚检查均通过，生成 10 张截图。
- `Test-WindowScale` 五阶段（基线、微缩放、还原、最大化、恢复）全部通过：当前五个阶段均为 0 无效字体、0 绘制失败、0 线程异常。与修复前记录对比，微缩放阶段曾有 221 个无效字体、2 个绘制失败和 1 个线程异常，修复后归零。
- 真实窗口截图无红叉：对 25 张 UI QA 截图与 10 张 UI smoke 截图做纯红错误标记像素扫描（`R>=230, G<=60, B<=60`）均为 0；修复前暗色截图中每张 3634 个的错误标记像素在修复后为 0。
- 上述 UI 验证全部在隔离测试根目录中，使用 fixture 与模拟 CLI，未执行未授权实装，未触发真实 UAC 或安装，未改动本机配置、自启注册表或计划任务，也不构成固定性能承诺。

## 人工复核（历史记录，2.2 未重跑）

- 在 Windows PowerShell 5.1 上使用 WinGet `v1.30.320` 进行真实只读预览（2.0 记录，2.1 未重跑实时后端）。该次发现 5 个候选，3 个机器级安装、1 个范围不明、1 个命中排除项。检查前后 `state.json` 的 SHA-256 一致。候选数量取决于本机环境。
- 从 `v1.1.0` 标签建立隔离部署，暂停后升级到 2.0（旧版升级实测记录保留，2.1 未重复真实旧版覆盖安装）。`config.json`、`state.json` 和 `history.json` 的文件哈希保持一致，暂停状态保留，`config --json` 可读到新增默认值。2.1 在自动化隔离测试中核验旧配置补齐 `elevation.enabled: false`，未对真实部署执行覆盖升级。
- 在 200% 系统缩放下检查真实窗口，另以 `SILENTUPDATE_TEST_DPI` 分别设为 `96`、`120`、`144`、`168` 模拟应用布局（2.0 记录）。五档共 50 个画面通过按钮与开关像素检查，覆盖七个页面、紧凑布局和恢复窗口后的宽屏布局。在临时构建中还原错误的 `Opaque` 标记后，测试成功检出残影。文档截图取自真实窗口，使用隔离环境中的示例历史与队列；2.1 的 `01-overview`、`03-history`、`04-schedule`、`06-policy` 取自带 `-CheckWindowPaint` 的最终测试运行，该次系统缩放为 125%（`scale=1.25`），10 个画面像素比对通过。

## 2.1.0 实际测试结果（历史记录，2.2 未重跑）

2026-12-21 在 Windows 桌面会话执行 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Release-Tests.ps1 -SkipLiveBackend -CheckWindowPaint`，退出码 `0`：

- 发布检查：`Release checks passed: 22 / 22; failed: 0`（两次构建、完整性、MOTW、签名状态、校验和、自检、UI 冒烟、低完整性诊断、临时目录诊断、托盘交互与后端套件）。
- 托盘自检：7 / 7 项通过，版本 `2.1.0`，内嵌 payload 61,830 字节。
- 界面冒烟：10 张截图，`windowPaint=true`，`scale=1.25`，`configSave=true`、`elevationSave=true`、`elevationRollback=true`。
- 后端套件：`Tests passed: 17; failed: 0`；其中 Policy 18 项、CLI 11 项（失败 0）、Winget 7 项、Upgrade 9 项、Validator 通过。
- 低完整性启动与不可用临时目录均按预期以非零码退出，并命中对应中文诊断提示。

## 验证边界

- 自动化中的提权路径、自检 UI 冒烟与管理设置保存使用隔离测试根、替身脚本、模拟结果文件或测试覆盖（例如 `TestElevationOverride`、模拟的 `Invoke-SUStartProcess`、编译的 `winget` 替身），不会弹出真实 UAC。真实 UAC 确认/取消对话框、真实 `Highest` 计划任务注册与登录运行、真实管理员模式下更新机器级软件、旧版管理员后台点击「授权修复后台」后的真实 UAC 升级流程均未由自动化端到端实测。
- 默认 `-SkipLiveBackend` 不访问真实 WinGet 后端，也不注册后端集成组使用的临时任务；它验证的是解析器、模拟进程、隔离 CLI 集成和替身行为。去掉该开关可补充本机只读发现/电源/网络与临时任务检查，但仍不等于人工 UAC 或真实软件更新冒烟。
- 测试没有实际升级第三方软件。WinRAR 7.30.0 的静默能力记录仅按上游清单的版本、发布者、安装器类型和英文 x64 安装器哈希做严格匹配，并在自动化中用模拟 `winget show` 输出验证；其他版本、哈希或真实安装器的静默行为未实测，不能推断为已批准。第三方安装器仍可能显示窗口、失败或要求额外交互。
- 未覆盖真实 `msstore` 来源协议接受流程、商店应用实际更新、自定义/私有来源兼容性，也未穷举不同 Windows 版本、显示器缩放组合、组策略、安全软件拦截及网络/来源故障。
- 低完整性诊断通过环境变量注入 RID 验证，临时目录不可用通过占用路径模拟。构建校验只验证本次输出，下载后的系统信任提示取决于签名、来源和本机策略。

[GitHub Actions 运行记录](https://github.com/Wechsels/SilentUpdate/actions/workflows/release.yml) · [发布文件与校验值](https://github.com/Wechsels/SilentUpdate/releases)
