# SilentUpdate 3.0（Rust 原生重写版）

使用 Rust 重写的 Windows 空闲自动更新工具，**编译为单一原生可执行文件**，不依赖 .NET Framework、不依赖内嵌 PowerShell 后端模块。

## 设计原则

- **退出托盘 = 只关闭托盘图标与窗口。** 绝不禁用计划任务，绝不写入休眠标记文件。后台自动更新照常工作。
- **Windows 计划任务是唯一后台权威状态。**
  - 启用 / 停用「后台自动更新」= 启用 / 禁用计划任务 `SilentUpdate-Monitor`。
  - 「暂停 / 恢复」只修改 `control.json` 的暂停截止时间，不改变计划任务启用状态。
  - 无长驻监控进程：计划任务每次触发 `SilentUpdate.exe --monitor-once`，条件不满足则快速退出，不存在心跳假死。
- **数据目录固定**：配置、队列、历史、日志只保存在 `%LOCALAPPDATA%\SilentUpdate`，永不迁移目录。
- **管理员模式只改变运行级别**：开启或关闭管理员模式请求一次 UAC；开启时把程序二进制复制到受 ACL 保护的 `%ProgramData%\SilentUpdate\SilentUpdate.exe`（防止普通权限篡改提权代码），以 `Highest` 运行；配置与历史仍在原处。
- **真实系统状态核验**：安装后通过 `winget list` 与 ARP 核验版本；支持识别「安装文件已更新但 ARP 版本陈旧」的情况。
- **用户信任列表替代硬编码哈希白名单**：队列中选中软件点击「信任选中安装器」，即可允许其静默参数（如微信、WinRAR 等 `.exe` 安装包），不再写死单一版本 SHA-256。

## 构建

需要 Rust stable（MSVC toolchain）与 Visual Studio 2022 C++ 生成工具：

```powershell
cd rust
cargo build --release --bin SilentUpdate --bin silentupdate-cli
cargo test --lib
```

产物位于 `rust\target\release\`：

- `SilentUpdate.exe`：托盘、设置窗口、计划任务后台入口（无控制台子系统）。
- `silentupdate-cli.exe`：终端命令行入口（控制台子系统，终端内同步等待与输出）。部署后会自动生成 `%LOCALAPPDATA%\Microsoft\WindowsApps\silentupdate.cmd` 调用它。

> 注意：不要将编译在沙箱目录（带 `Low Mandatory Level` 标签）的 exe 直接原地运行作为后台程序——Windows 会让它降级为 Low IL 进程，无法激活 WinGet MSIX 包身份。请通过 `silentupdate install` 或复制到 `%LOCALAPPDATA%\Programs\SilentUpdate\` 运行。

## 安装与使用

```powershell
# 安装/更新普通权限计划任务、注册命令入口
silentupdate install

# 查看状态 / 预览更新（不改队列、不安装）/ 手动更新
silentupdate status
silentupdate check
silentupdate update --id <包ID>

# 暂停与恢复（不影响计划任务启用状态）
silentupdate pause --minutes 60
silentupdate resume
```
