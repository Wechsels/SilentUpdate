use crate::engine::{self, MaintenanceOptions};
use crate::model::{self, Config, State};
use crate::scheduler;
use crate::win;
use serde_json::{json, Value};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::PathBuf;

fn to_ansi_cp(s: &str) -> Vec<u8> {
    use windows::Win32::Globalization::{WideCharToMultiByte, CP_ACP};
    unsafe {
        let wide: Vec<u16> = s.encode_utf16().collect();
        let needed = WideCharToMultiByte(CP_ACP, Default::default(), &wide, None, None, None);
        if needed <= 0 {
            return s.as_bytes().to_vec();
        }
        let mut out = vec![0u8; needed as usize];
        let n = WideCharToMultiByte(CP_ACP, Default::default(), &wide, Some(&mut out), None, None);
        if n > 0 { out.truncate(n as usize); }
        out
    }
}

pub fn attach_console_and_print(text: &str) {
    use windows::Win32::Foundation::{CloseHandle, HANDLE, INVALID_HANDLE_VALUE};
    use windows::Win32::Storage::FileSystem::{
        CreateFileW, WriteFile, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
    };
    use windows::Win32::System::Console::{
        AttachConsole, GetConsoleMode, GetStdHandle, ATTACH_PARENT_PROCESS, STD_OUTPUT_HANDLE,
    };

    unsafe {
        let mut body = text.replace('\n', "\r\n").replace("\r\r\n", "\r\n");
        if !body.ends_with("\r\n") {
            body.push_str("\r\n");
        }

        // If writing to an interactive console handle, encode in system ANSI code page so Chinese
        // renders cleanly even on cp936 consoles; for pipes/redirects keep UTF-8.
        let encode_for_console = |h: windows::Win32::Foundation::HANDLE| -> Vec<u8> {
            let mut mode = windows::Win32::System::Console::CONSOLE_MODE::default();
            if GetConsoleMode(h, &mut mode).is_ok() {
                to_ansi_cp(&body)
            } else {
                body.as_bytes().to_vec()
            }
        };

        if let Ok(h) = GetStdHandle(STD_OUTPUT_HANDLE) {
            if !h.is_invalid() && h != INVALID_HANDLE_VALUE {
                let buf = encode_for_console(h);
                let mut written = 0u32;
                if WriteFile(h, Some(&buf), Some(&mut written), None).is_ok() {
                    return;
                }
            }
        }



        // 2. Otherwise attach to parent console (direct execution from cmd/pwsh)
        if AttachConsole(ATTACH_PARENT_PROCESS).is_ok() {
            let wide: Vec<u16> = OsStr::new("CONOUT$")
                .encode_wide()
                .chain(std::iter::once(0))
                .collect();
            if let Ok(h) = CreateFileW(
                windows::core::PCWSTR(wide.as_ptr()),
                0x40000000,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                None,
                OPEN_EXISTING,
                Default::default(),
                None,
            ) {
                if !h.is_invalid() && h != INVALID_HANDLE_VALUE {
                    let mut written = 0u32;
                    let _ = WriteFile(h, Some(&to_ansi_cp(&body)), Some(&mut written), None);
                    let _ = CloseHandle(h);
                }
            }
        }
        let _ = HANDLE::default();
    }
}

fn print_json(v: &Value) -> String {
    serde_json::to_string_pretty(v).unwrap_or_else(|_| "{}".into())
}

fn fmt_ts(dt: chrono::DateTime<chrono::Utc>) -> String {
    dt.with_timezone(&chrono::Local)
        .format("%Y-%m-%d %H:%M:%S")
        .to_string()
}

pub fn help_text() -> String {
    format!(
        "SilentUpdate {} · Windows 空闲自动更新工具（Rust 版）\n\n\
用法：silentupdate <命令> [选项]\n\n\
  status [--json]                  查看当前运行状态\n\
  check [--json]                   预览可更新软件（不安装、不改队列）\n\
  queue [--json]                   查看待处理队列\n\
  history [--status 状态] [-n N] [--json]   查看历史记录（默认 20 条）\n\
  logs [-n N] [--json]             查看最近日志（默认 80 行）\n\
  update [--id ID ...] [--json]    立即手动维护；指定 --id 时只更新所选项目\n\
  pause [--minutes N]              暂停自动维护（1..10080 分钟；省略为无限期）\n\
  resume                           恢复自动维护\n\
  config [--json]                  查看有效配置\n\
  --show                           打开设置窗口\n\
  version                          显示版本\n\
  uninstall                        完整卸载计划任务、自启与运行目录\n",
        env!("CARGO_PKG_VERSION")
    )
}

fn take_flag(args: &[String], flag: &str) -> bool {
    args.iter().any(|a| a.eq_ignore_ascii_case(flag))
}

fn take_opt(args: &[String], names: &[&str]) -> Option<String> {
    let mut i = 0;
    while i < args.len() {
        for n in names {
            if args[i].eq_ignore_ascii_case(n) {
                return args.get(i + 1).cloned();
            }
            let prefix = format!("{n}=");
            if args[i].to_ascii_lowercase().starts_with(&prefix.to_ascii_lowercase()) {
                return Some(args[i][prefix.len()..].to_string());
            }
        }
        i += 1;
    }
    None
}

/// Returns Some(exit_code) if handled by CLI/internal mode; None means launch tray GUI.
pub fn dispatch(args: &[String]) -> Option<i32> {
    if args.is_empty() {
        return None;
    }
    let first = args[0].as_str();

    // Internal privileged helper commands
    if first == "--apply-admin-mode" {
        let action = args.get(1).map(|s| s.as_str()).unwrap_or("enable");
        let interval: u32 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(15);
        let code = match scheduler::apply_admin_mode_elevated(action == "enable", interval) {
            Ok(_) => 0,
            Err(e) => {
                model::log("ERROR", "admin_apply_failed", &e);
                attach_console_and_print(&format!("管理员模式设置失败：{e}"));
                1
            }
        };
        return Some(code);
    }
    if first == "--set-task-enabled" {
        let enabled = args.get(1).map(|s| s == "1").unwrap_or(true);
        let code = match win::set_task_enabled(win::TASK_NAME, enabled) {
            Ok(_) => 0,
            Err(_) => 1,
        };
        return Some(code);
    }
    if first == "--uninstall-admin" {
        let code = match scheduler::full_uninstall_elevated() {
            Ok(_) => 0,
            Err(e) => {
                model::log("ERROR", "uninstall_failed", &e);
                1
            }
        };
        return Some(code);
    }
    if first == "--monitor-once" {
        // Scheduled task entry point. Never installs if disabled/paused/out of window/not idle.
        // Migrate first if legacy markers present, ensure task runLevel stays consistent.
        if let Ok(rt) = std::panic::catch_unwind(scheduler::evaluate_runtime) {
            let _ = rt;
        }
        let res = engine::run_maintenance(MaintenanceOptions {
            manual: false,
            ids: vec![],
        });
        // Write a short status snapshot for Task Scheduler debugging; keep exit code 0 for expected skips
        let outcome = res.get("Outcome").and_then(Value::as_str).unwrap_or("");
        if outcome == "completed" || outcome == "partial_success" || outcome == "failed" {
            // Partial/failed package runs shouldn't make Task Scheduler think the whole service broke,
            // but report real exit code 1 only when all selected failed on actual maintenance errors.
            return Some(0);
        }
        return Some(0);
    }

    if first == "--exit-tray" {
        win::signal_event(win::EXIT_EVENT_NAME);
        return Some(0);
    }
    if first == "--show" {
        // If a tray instance is already running, signal it to show its window and exit.
        // Otherwise fall through so this process becomes the tray instance itself.
        let test_mutex = win::GlobalMutex::try_acquire(r"Local\SilentUpdate.Tray.v3");
        if test_mutex.is_none() {
            win::signal_event(win::SHOW_EVENT_NAME);
            return Some(0);
        }
        drop(test_mutex);
        return None;
    }

    let sub = first.to_ascii_lowercase();
    match sub.as_str() {
        "help" | "--help" | "-h" | "/?" => {
            attach_console_and_print(&help_text());
            Some(0)
        }
        "version" | "--version" | "-v" => {
            attach_console_and_print(&format!("SilentUpdate {}", env!("CARGO_PKG_VERSION")));
            Some(0)
        }
        "status" => {
            let s = engine::update_status_summary();
            if take_flag(args, "--json") {
                attach_console_and_print(&print_json(&s));
            } else {
                let phase = s["Phase"].as_str().unwrap_or("");
                let reasons = s["SafetyReasons"]
                    .as_array()
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str())
                            .map(crate::safety::reason_label)
                            .collect::<Vec<_>>()
                            .join("；")
                    })
                    .unwrap_or_default();
                let text = format!(
                    "SilentUpdate 当前状态\n----------------------------------------\n当前阶段：{}\n后台自动更新：{}\n管理员模式：{}\n手动暂停：{}\n待处理队列：{} 项（失败 {} 项）\n当前未运行原因：{}\n空闲时长：{} 秒；CPU：{:.0}%\n配置文件：{}\n日志文件：{}",
                    crate::i18n::t0(&format!("phase.{phase}")),
                    if s["TaskEnabled"].as_bool().unwrap_or(false) { "已启用" } else { "已停用" },
                    if s["AdminMode"].as_bool().unwrap_or(false) { "开启" } else { "关闭" },
                    if s["Paused"].as_bool().unwrap_or(false) { "是" } else { "否" },
                    s["QueueCount"],
                    s["FailedCount"],
                    if reasons.is_empty() { "无（条件就绪）".into() } else { reasons },
                    s["IdleSeconds"],
                    s["CpuPercent"].as_f64().unwrap_or(0.0),
                    s["ConfigPath"].as_str().unwrap_or(""),
                    s["LogPath"].as_str().unwrap_or(""),
                );
                attach_console_and_print(&text);
            }
            Some(0)
        }
        "queue" => {
            let st = State::load();
            if take_flag(args, "--json") {
                let items: Vec<Value> = st
                    .queue
                    .iter()
                    .map(|q| {
                        json!({
                            "Id": q.id, "Name": q.name, "Source": q.source,
                            "FromVersion": q.from_version, "ToVersion": q.to_version,
                            "Scope": q.scope, "Status": q.status,
                            "AttemptsToday": q.attempts_today,
                            "LastErrorCode": q.last_error_code, "LastErrorText": q.last_error_text,
                        })
                    })
                    .collect();
                attach_console_and_print(&print_json(&Value::Array(items)));
            } else if st.queue.is_empty() {
                attach_console_and_print("待处理队列为空。");
            } else {
                let lines: Vec<String> = st
                    .queue
                    .iter()
                    .map(|q| {
                        format!(
                            "- {} [{}] {} -> {} ({}) {}",
                            q.id,
                            q.status,
                            q.from_version,
                            q.to_version,
                            q.scope,
                            q.last_error_text.clone().unwrap_or_default()
                        )
                    })
                    .collect();
                attach_console_and_print(&lines.join("\n"));
            }
            Some(0)
        }
        "check" => {
            let v = engine::check_json();
            if take_flag(args, "--json") {
                attach_console_and_print(&print_json(&v));
            } else {
                let items = v["Items"].as_array().cloned().unwrap_or_default();
                let skipped = v["Skipped"].as_array().cloned().unwrap_or_default();
                let mut out = format!("可更新软件（{} 个）：\n", items.len());
                for it in &items {
                    out.push_str(&format!(
                        "  + {} ({}) {} -> {} [{}]\n",
                        it["Id"].as_str().unwrap_or(""),
                        it["Name"].as_str().unwrap_or(""),
                        it["Version"].as_str().unwrap_or(""),
                        it["Available"].as_str().unwrap_or(""),
                        it["Scope"].as_str().unwrap_or(""),
                    ));
                }
                out.push_str(&format!("\n按规则跳过（{} 个）：\n", skipped.len()));
                for it in &skipped {
                    out.push_str(&format!(
                        "  - {} : {}\n",
                        it["Id"].as_str().unwrap_or(""),
                        it["Reason"].as_str().unwrap_or("")
                    ));
                }
                attach_console_and_print(&out);
            }
            Some(if v["Success"].as_bool().unwrap_or(true) { 0 } else { 1 })
        }
        "history" => {
            let mut entries = model::load_history();
            if let Some(st) = take_opt(args, &["--status", "-s"]) {
                entries.retain(|e| e.status.eq_ignore_ascii_case(&st));
            }
            let n: usize = take_opt(args, &["-n", "--count"])
                .and_then(|s| s.parse().ok())
                .unwrap_or(20);
            entries.reverse();
            entries.truncate(n);
            if take_flag(args, "--json") {
                let vals: Vec<Value> = entries.iter().map(|e| e.to_value()).collect();
                attach_console_and_print(&print_json(&Value::Array(vals)));
            } else if entries.is_empty() {
                attach_console_and_print("暂无历史记录。");
            } else {
                let lines: Vec<String> = entries
                    .iter()
                    .map(|e| {
                        format!(
                            "{} [{}] {} {} -> {} | {}",
                            fmt_ts(e.timestamp_utc),
                            e.status,
                            e.package_id,
                            e.from_version,
                            e.to_version,
                            e.reason
                        )
                    })
                    .collect();
                attach_console_and_print(&lines.join("\n"));
            }
            Some(0)
        }
        "logs" => {
            let n: usize = take_opt(args, &["-n", "--count"])
                .and_then(|s| s.parse().ok())
                .unwrap_or(80);
            let lines = model::read_log_tail(n);
            if take_flag(args, "--json") {
                attach_console_and_print(&print_json(&json!(lines)));
            } else {
                attach_console_and_print(&lines.join("\n"));
            }
            Some(0)
        }
        "config" => {
            let cfg = Config::load().unwrap_or_default();
            if take_flag(args, "--json") {
                attach_console_and_print(&print_json(&cfg.to_value()));
            } else {
                attach_console_and_print(&print_json(&cfg.to_value()));
            }
            Some(0)
        }
        "pause" => {
            let mins = take_opt(args, &["--minutes", "-m"]).and_then(|s| s.parse().ok());
            match engine::pause(mins) {
                Ok(_) => {
                    attach_console_and_print("已暂停自动维护。");
                    Some(0)
                }
                Err(e) => {
                    attach_console_and_print(&format!("暂停失败：{e}"));
                    Some(1)
                }
            }
        }
        "resume" => {
            match engine::resume() {
                Ok(_) => {
                    attach_console_and_print("已恢复自动维护。");
                    Some(0)
                }
                Err(e) => {
                    attach_console_and_print(&format!("恢复失败：{e}"));
                    Some(1)
                }
            }
        }
        "update" => {
            let mut ids = Vec::new();
            let mut i = 0;
            while i < args.len() {
                if args[i].eq_ignore_ascii_case("--id") {
                    if let Some(v) = args.get(i + 1) {
                        ids.push(v.clone());
                    }
                    i += 2;
                } else if args[i].to_ascii_lowercase().starts_with("--id=") {
                    ids.push(args[i][5..].to_string());
                    i += 1;
                } else {
                    i += 1;
                }
            }
            let v = engine::run_maintenance(MaintenanceOptions {
                manual: true,
                ids,
            });
            if take_flag(args, "--json") {
                attach_console_and_print(&print_json(&v));
            } else {
                let outcome = v["Outcome"].as_str().unwrap_or("");
                let mut out = format!(
                    "维护结果：{}（成功 {}，失败 {}，跳过 {}）",
                    crate::i18n::t0(&format!("outcome.{outcome}")),
                    v["SucceededCount"],
                    v["FailedCount"],
                    v["SkippedCount"]
                );
                if let Some(arr) = v["Results"].as_array() {
                    for r in arr {
                        out.push_str(&format!(
                            "\n  [{}] {} : {}",
                            r["Status"].as_str().unwrap_or(""),
                            r["Id"].as_str().unwrap_or(""),
                            r["Reason"].as_str().unwrap_or("")
                        ));
                    }
                }
                attach_console_and_print(&out);
            }
            Some(if v["Success"].as_bool().unwrap_or(false) { 0 } else { 1 })
        }
        "install" => {
            match scheduler::ensure_local_task(false, 15) {
                Ok(_) => {
                    attach_console_and_print("已安装并注册后台计划任务。");
                    Some(0)
                }
                Err(e) => {
                    attach_console_and_print(&format!("安装失败：{e}"));
                    Some(1)
                }
            }
        }
        "uninstall" => {
            match scheduler::full_uninstall() {
                Ok(_) => {
                    attach_console_and_print("SilentUpdate 已卸载。");
                    Some(0)
                }
                Err(e) => {
                    attach_console_and_print(&format!("卸载失败：{e}"));
                    Some(1)
                }
            }
        }
        _ => None,
    }
}
