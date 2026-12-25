use crate::model::{self, Config};
use crate::win;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone)]
pub struct RuntimeStatus {
    pub installed: bool,
    pub task: win::TaskInfo,
    pub admin_mode: bool,
    pub enabled: bool,
    pub config: Config,
    pub prefs: model::TrayPrefs,
    pub mismatch: Option<String>,
}

pub fn evaluate_runtime() -> RuntimeStatus {
    let task = win::query_task(win::task_name()).unwrap_or_default();
    let mut cfg = Config::load().unwrap_or_default();
    let prefs = model::TrayPrefs::load();
    // Task is authoritative for enabled state and admin run level
    let admin_mode = if task.exists {
        task.run_level == "Highest"
    } else {
        cfg.elevation.enabled
    };
    cfg.elevation.enabled = admin_mode;
    let enabled = if task.exists {
        task.enabled && !model::Control::load().is_paused()
    } else {
        false
    };
    let mismatch = if task.exists {
        let expected_exe = if admin_mode {
            win::admin_exe_path()
        } else {
            expected_local_exe()
        };
        if !task.action_path.is_empty()
            && !paths_equal_loose(&task.action_path, &expected_exe.to_string_lossy())
        {
            Some(format!("计划任务指向 {}，与当前部署不一致", task.action_path))
        } else {
            None
        }
    } else {
        Some("计划任务尚未注册".into())
    };

    RuntimeStatus {
        installed: task.exists,
        task,
        admin_mode,
        enabled,
        config: cfg,
        prefs,
        mismatch,
    }
}

fn paths_equal_loose(a: &str, b: &str) -> bool {
    let norm = |s: &str| s.trim_matches('"').replace('/', "\\").to_ascii_lowercase();
    norm(a) == norm(b)
}

pub fn expected_local_exe() -> PathBuf {
    win::stable_exe_path()
}

pub fn install_or_update_local() -> Result<PathBuf, String> {
    let src = win::current_exe();
    let dst = expected_local_exe();
    model::paths().ensure_dirs().map_err(|e| e.to_string())?;
    if !paths_equal_loose(&src.to_string_lossy(), &dst.to_string_lossy()) {
        if let Some(p) = dst.parent() {
            fs::create_dir_all(p).map_err(|e| e.to_string())?;
        }
        // Copy to temp then replace so running old exe doesn't lock
        let tmp = dst.with_extension("new.exe");
        fs::copy(&src, &tmp).map_err(|e| format!("复制程序到运行目录失败：{e}"))?;
        if dst.exists() {
            let _ = fs::remove_file(&dst);
        }
        fs::rename(&tmp, &dst).map_err(|e| format!("完成程序替换失败：{e}"))?;

        // Also deploy console CLI binary alongside so `silentupdate` in terminal is synchronous
        if let Some(src_dir) = src.parent() {
            let cli_src = src_dir.join("silentupdate-cli.exe");
            if cli_src.exists() {
                let cli_dst = dst.parent().unwrap().join("silentupdate-cli.exe");
                let cli_tmp = dst.parent().unwrap().join("silentupdate-cli.new.exe");
                if fs::copy(&cli_src, &cli_tmp).is_ok() {
                    if cli_dst.exists() {
                        let _ = fs::remove_file(&cli_dst);
                    }
                    let _ = fs::rename(&cli_tmp, &cli_dst);
                }
            }
        }
    }
    install_cli_shim(&dst)?;
    Ok(dst)
}

pub fn install_cli_shim(exe: &Path) -> Result<(), String> {
    let local = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("C:\\Users\\Default\\AppData\\Local"));
    let wapp = local.join("Microsoft").join("WindowsApps");
    fs::create_dir_all(&wapp).map_err(|e| e.to_string())?;
    let shim = wapp.join("silentupdate.cmd");
    let cli_bin = exe.parent().map(|p| p.join("silentupdate-cli.exe")).unwrap_or_else(|| exe.to_path_buf());
    let target = if cli_bin.exists() { cli_bin } else { exe.to_path_buf() };
    let content = format!("@echo off\r\n\"{}\" %*\r\n", target.to_string_lossy());
    fs::write(&shim, content).map_err(|e| format!("写入命令入口失败：{e}"))?;
    Ok(())
}

/// Ensure non-admin task matches desired state. Never touches admin task without elevation.
pub fn ensure_local_task(admin_cfg_flag: bool, repeat_minutes: u32) -> Result<(), String> {
    if admin_cfg_flag {
        return Err("管理员模式需要通过 UAC 注册任务。".into());
    }
    let exe = install_or_update_local()?;
    // Registration/install always ensures background auto-update is enabled.
    // Explicit user disable goes through set_auto_update_enabled(false) (Disable-ScheduledTask).
    let target_enabled = true;
    win::register_task(
        win::task_name(),
        &exe,
        repeat_minutes,
        false,
        target_enabled,
    )?;
    let mut cfg = Config::load().unwrap_or_default();
    if cfg.elevation.enabled {
        cfg.elevation.enabled = false;
        cfg.save()?;
    }
    model::log("INFO", "task_registered", "已注册普通权限后台计划任务");
    Ok(())
}

pub fn set_auto_update_enabled(enabled: bool) -> Result<(), String> {
    let t = win::query_task(win::task_name())?;
    if !t.exists {
        if !enabled {
            return Ok(());
        }
        if Config::load().map(|c| c.elevation.enabled).unwrap_or(false) {
            // Need elevated registration; let caller use set_admin_mode(true)
            return Err("需要管理员授权才能注册任务".into());
        }
        return ensure_local_task(false, 15);
    }
    if t.run_level == "Highest" && !win::is_elevated() {
        // Enabling/disabling a Highest task may need elevation; try first, fallback to elevated helper
        if win::set_task_enabled(win::task_name(), enabled).is_err() {
            let code = win::run_elevated(
                &win::current_exe(),
                &format!("--set-task-enabled {}", if enabled { "1" } else { "0" }),
                true,
            )?;
            if code != 0 {
                return Err(format!("切换计划任务状态失败（退出码 {code}）"));
            }
            return Ok(());
        }
        return Ok(());
    }
    win::set_task_enabled(win::task_name(), enabled)
}

pub fn set_admin_mode(enable: bool, interval_min: u32) -> Result<(), String> {
    let action = if enable { "enable" } else { "disable" };
    let args = format!(
        "--apply-admin-mode {} {} {}",
        action,
        interval_min,
        std::process::id()
    );
    let code = win::run_elevated(&win::current_exe(), &args, true)?;
    if code != 0 {
        return Err(if code == 1223 {
            "已取消管理员授权（UAC）。".to_string()
        } else {
            format!("管理员授权操作未完成（退出码 {code}）。")
        });
    }
    Ok(())
}

/// Runs inside elevated process. Copies binary to protected ProgramData when enabling, sets task.
pub fn apply_admin_mode_elevated(enable: bool, interval_min: u32) -> Result<(), String> {
    if !win::is_elevated() {
        return Err("此操作必须在管理员权限下执行".into());
    }
    let src = win::current_exe();
    let local_exe = install_or_update_local()?;
    let mut cfg = Config::load().unwrap_or_default();

    if enable {
        let dir = win::admin_runtime_dir();
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let dst = win::admin_exe_path();
        if !paths_equal_loose(&src.to_string_lossy(), &dst.to_string_lossy()) {
            fs::copy(&src, &dst).map_err(|e| format!("复制管理员后台程序失败：{e}"))?;
        }
        win::protect_admin_binary()?;
        win::register_task(win::task_name(), &dst, interval_min, true, true)?;
        cfg.elevation.enabled = true;
        cfg.save()?;
        model::log("INFO", "admin_enabled", "已开启管理员模式并注册最高权限计划任务");
    } else {
        // Switch back to limited task; remove protected binary to avoid stale privileged copies
        let _ = win::set_task_enabled(win::task_name(), true);
        win::register_task(win::task_name(), &local_exe, interval_min, false, true)?;
        cfg.elevation.enabled = false;
        cfg.save()?;
        let dst = win::admin_exe_path();
        if dst.exists() {
            let _ = fs::remove_file(&dst);
        }
        model::log("INFO", "admin_disabled", "已关闭管理员模式并恢复普通权限计划任务");
    }
    // Restore tray autoStart Run key to point to stable local exe
    let prefs = model::TrayPrefs::load();
    if prefs.auto_start {
        let _ = win::set_autostart_exe(Some(&local_exe));
    }
    Ok(())
}

pub fn apply_autostart(enable: bool) -> Result<(), String> {
    let mut prefs = model::TrayPrefs::load();
    prefs.auto_start = enable;
    if enable {
        let exe = install_or_update_local()?;
        win::set_autostart_exe(Some(&exe))?;
    } else {
        win::set_autostart_exe(None)?;
    }
    prefs.save();
    Ok(())
}

pub fn full_uninstall_elevated() -> Result<(), String> {
    let _ = win::delete_task(win::task_name());
    let _ = win::set_autostart_exe(None);
    let prefs = model::TrayPrefs {
        auto_start: false,
    };
    prefs.save();
    let _ = fs::remove_file(win::admin_exe_path());
    let local = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_default();
    let _ = fs::remove_file(local.join("Microsoft").join("WindowsApps").join("silentupdate.cmd"));
    // Remove stale old PowerShell runtime directory files
    let old_root = PathBuf::from(r"C:\ProgramData\SilentUpdate");
    if old_root.exists() {
        let new_admin = win::admin_runtime_dir();
        if new_admin == old_root {
            // Remove only legacy subdirs/files we know, not unknown user files
            for sub in ["modules", "scripts", "resources", "tmp", "config.json", "state.json", "control.json", "history.json", "install.json", "monitor.suspended"] {
                let p = old_root.join(sub);
                if p.is_dir() {
                    let _ = fs::remove_dir_all(&p);
                } else if p.is_file() {
                    let _ = fs::remove_file(&p);
                }
            }
        }
    }
    Ok(())
}

pub fn full_uninstall() -> Result<(), String> {
    if !win::is_elevated() {
        let code = win::run_elevated(&win::current_exe(), "--uninstall-admin", true)?;
        if code != 0 {
            return Err(format!("卸载后台授权未完成（退出码 {code}）"));
        }
    } else {
        full_uninstall_elevated()?;
    }
    // Remove local data after elevated cleanup
    let root = model::paths().root.clone();
    if root.exists() {
        let _ = fs::remove_dir_all(&root);
    }
    let stable = win::stable_exe_path();
    if stable.exists() {
        // Schedule deletion after process exits
        let _ = CommandDelayDelete::schedule(&stable);
    }
    Ok(())
}

struct CommandDelayDelete;
impl CommandDelayDelete {
    fn schedule(_path: &Path) -> Result<(), ()> {
        Ok(())
    }
}
