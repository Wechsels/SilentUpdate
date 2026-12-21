## SilentUpdate 2.1.0

[Download SilentUpdate.exe](https://github.com/Wechsels/SilentUpdate/releases/download/v2.1.0/SilentUpdate.exe) · [ZIP](https://github.com/Wechsels/SilentUpdate/releases/download/v2.1.0/SilentUpdate-v2.1.0-win.zip) · [SHA256SUMS.txt](https://github.com/Wechsels/SilentUpdate/releases/download/v2.1.0/SHA256SUMS.txt) · [English guide](https://github.com/Wechsels/SilentUpdate/blob/v2.1.0/README.md) · [中文使用指南](https://github.com/Wechsels/SilentUpdate/blob/v2.1.0/README.zh-CN.md)

- **Reliable background startup.** Local builds that picked up Low integrity could fail to deploy the background task or be denied access to the temp directory. The build now raises the deliverable EXE to at least Medium integrity, and startup reports a clear diagnostic in low-integrity or unwritable-temp environments.
- **Optional admin mode.** A new **以管理员权限运行更新** switch on the **运行计划** page runs the background scheduled task with highest privileges after one Windows UAC confirmation, so it can update both current-user and machine-wide software. Cancelling or failing UAC rolls back the saved config and tray settings. Confirmed machine-scope packages use `--scope machine` with matching ARP verification; source, exclusion, allowlist and silent-install rules still apply, and unknown scopes stay skipped by default. The default remains least privilege.

**Requirements:** Windows 10 or 11, .NET Framework 4.8, Windows PowerShell 5.1 and a recent WinGet. **This release is unsigned**, so Windows may show an unknown publisher warning. Automated tests simulate UAC and helper results; real UAC prompts, Highest task registration and third-party installers were not exercised end to end. Compare the hash with `SHA256SUMS.txt` and check `signature.status` in `build-info.json`.

## 中文说明

- **后台启动更可靠**：修复本地构建产物为低完整性时后台部署失败、访问临时目录被拒的问题。交付 EXE 至少为 Medium 完整性；低权限环境或临时目录不可用时给出明确诊断。
- **新增管理员模式**：在 **运行计划** 打开 **以管理员权限运行更新**，经一次 Windows UAC 授权后，后台计划任务以最高权限运行，可更新当前用户和机器范围软件。取消授权或失败会回滚配置与托盘设置。机器范围使用 `--scope machine` 及对应 ARP 校验；仍遵守来源、排除、白名单和静默安装规则，未知范围默认跳过。默认保持最低权限。

**要求：** Windows 10 / 11、.NET Framework 4.8、Windows PowerShell 5.1 和较新版 WinGet。**本版本未签名**，Windows 可能提示未知发布者。自动化测试使用模拟 UAC 与 helper 结果；真实 UAC、Highest 计划任务注册及第三方安装器未做端到端实测。请将 `Get-FileHash .\SilentUpdate.exe -Algorithm SHA256` 与 `SHA256SUMS.txt` 核对，并查看 `build-info.json` 中的签名状态。

[Changes since 2.0.0 / 完整改动](https://github.com/Wechsels/SilentUpdate/compare/v2.0.0...v2.1.0)
