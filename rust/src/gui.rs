use crate::{engine, model, scheduler, win};
use model::{Config, State};
use native_windows_gui as nwg;
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver, Sender};

#[derive(Clone)]
enum WorkerCmd {
    Check,
    UpdateSelected(Vec<String>),
    UpdateAll,
    SaveSettings(SettingsDraft),
    ToggleAdmin(bool),
    ToggleAutoUpdate(bool),
    ApplyAutostart(bool),
    Pause(Option<u32>),
    Resume,
    OpenFolder,
    Uninstall,
    ExportHistory,
    TrustSelected(Vec<String>),
    UntrustSelected(Vec<String>),
}

#[derive(Clone)]
struct SettingsDraft {
    idle_minutes: u32,
    repeat_minutes: u32,
    window_enabled: bool,
    win_start: String,
    win_end: String,
    days: Vec<u32>,
    require_ac: bool,
    require_idle: bool,
    cpu_enabled: bool,
    cpu_pct: f64,
    mem_mb: u64,
    include_ids: String,
    exclude_ids: String,
    msstore_enabled: bool,
}

struct WorkerMsg {
    title: &'static str,
    body: String,
    ok: bool,
}

thread_local! {
    static TX_TO_WORKER: RefCell<Option<Sender<WorkerCmd>>> = const { RefCell::new(None) };
    static RX_FROM_WORKER: RefCell<Option<Rc<RefCell<Receiver<WorkerMsg>>>>> = const { RefCell::new(None) };
}

fn send_cmd(cmd: WorkerCmd) {
    TX_TO_WORKER.with(|tx| {
        if let Some(t) = tx.borrow().as_ref() {
            let _ = t.send(cmd);
        }
    });
}
struct App {
    window: nwg::Window,
    nav_buttons: Vec<nwg::Button>,
    page_controls: Vec<Vec<nwg::ControlHandle>>,

    ov_phase: nwg::Label,
    ov_detail: nwg::Label,
    ov_queue: nwg::Label,
    ov_check_btn: nwg::Button,
    ov_run_btn: nwg::Button,
    ov_open_btn: nwg::Button,

    queue_list: nwg::ListView,
    queue_refresh_btn: nwg::Button,
    queue_update_sel_btn: nwg::Button,
    queue_update_all_btn: nwg::Button,
    queue_trust_btn: nwg::Button,
    queue_untrust_btn: nwg::Button,

    hist_list: nwg::ListView,
    hist_filter: nwg::ComboBox<String>,
    hist_export_btn: nwg::Button,

    sc_auto_update_chk: nwg::CheckBox,
    sc_autostart_chk: nwg::CheckBox,
    sc_admin_chk: nwg::CheckBox,
    sc_idle_input: nwg::TextInput,
    sc_repeat_input: nwg::TextInput,
    sc_win_chk: nwg::CheckBox,
    sc_win_start: nwg::TextInput,
    sc_win_end: nwg::TextInput,
    sc_days: Vec<nwg::CheckBox>,
    sc_save_btn: nwg::Button,
    sc_status_note: nwg::Label,

    sa_ac_chk: nwg::CheckBox,
    sa_idle_chk: nwg::CheckBox,
    sa_cpu_chk: nwg::CheckBox,
    sa_cpu_input: nwg::TextInput,
    sa_mem_input: nwg::TextInput,
    sa_save_btn: nwg::Button,

    po_include: nwg::TextBox,
    po_exclude: nwg::TextBox,
    po_msstore_chk: nwg::CheckBox,
    po_save_btn: nwg::Button,

    ab_info: nwg::Label,
    ab_open_dir_btn: nwg::Button,
    ab_pause_1h_btn: nwg::Button,
    ab_resume_btn: nwg::Button,
    ab_uninstall_btn: nwg::Button,

    tray: nwg::TrayNotification,
    tray_menu: nwg::Menu,
    m_open: nwg::MenuItem,
    m_pause1: nwg::MenuItem,
    m_pause4: nwg::MenuItem,
    m_resume: nwg::MenuItem,
    m_exit: nwg::MenuItem,

    timer: nwg::Timer,
    current_page: usize,
    last_queue_sig: String,
    last_hist_sig: String,
    suppress_chk_events: bool,
    _event_handlers: Vec<nwg::EventHandler>,
    extra_labels: Vec<nwg::Label>,
    page_label_groups: Vec<Vec<usize>>,
}

fn is_chk(cb: &nwg::CheckBox) -> bool {
    cb.check_state() == nwg::CheckBoxState::Checked
}

fn set_chk(cb: &nwg::CheckBox, v: bool) {
    cb.set_check_state(if v { nwg::CheckBoxState::Checked } else { nwg::CheckBoxState::Unchecked });
}

fn confirm_dialog(title: &str, content: &str) -> bool {
    use nwg::{MessageButtons, MessageChoice, MessageIcons, MessageParams};
    let choice = nwg::message(&MessageParams {
        title,
        content,
        buttons: MessageButtons::YesNo,
        icons: MessageIcons::Question,
    });
    choice == MessageChoice::Yes
}

fn same_handle(a: nwg::ControlHandle, b: nwg::ControlHandle) -> bool {
    match (a, b) {
        (nwg::ControlHandle::Hwnd(x), nwg::ControlHandle::Hwnd(y)) => x == y,
        (nwg::ControlHandle::SystemTray(x), nwg::ControlHandle::SystemTray(y)) => x == y,
        (nwg::ControlHandle::MenuItem(h1, id1), nwg::ControlHandle::MenuItem(h2, id2)) => h1 == h2 && id1 == id2,
        (nwg::ControlHandle::Notice(h1, id1), nwg::ControlHandle::Notice(h2, id2)) => h1 == h2 && id1 == id2,
        (nwg::ControlHandle::Timer(h1, id1), nwg::ControlHandle::Timer(h2, id2)) => h1 == h2 && id1 == id2,
        (nwg::ControlHandle::Menu(h1, p1), nwg::ControlHandle::Menu(h2, p2)) => h1 == h2 && p1 == p2,
        (nwg::ControlHandle::PopMenu(w1, p1), nwg::ControlHandle::PopMenu(w2, p2)) => w1 == w2 && p1 == p2,
        (nwg::ControlHandle::NoHandle, nwg::ControlHandle::NoHandle) => true,
        _ => false,
    }
}

impl App {
    fn show_page(&mut self, idx: usize) {
        model::log("INFO", "ui_show_page", &format!("switching to page {}", idx));
        self.current_page = idx;
        for (i, handles) in self.page_controls.iter().enumerate() {
            let vis = i == idx;
            for h in handles {
                set_handle_visible(*h, vis);
            }
        }
        // Extra labels visibility is computed ONCE per label against target page idx only
        let groups = self.page_label_groups.get(idx).cloned().unwrap_or_default();
        for (gi, lbl) in self.extra_labels.iter().enumerate() {
            set_handle_visible(lbl.handle, groups.contains(&gi));
        }
        self.window.invalidate();
        self.refresh_local();
    }

    fn refresh_local(&mut self) {
        let rt = scheduler::evaluate_runtime();
        let ctrl = model::Control::load();
        let st = State::load();
        let prefs = &rt.prefs;

        self.suppress_chk_events = true;
        set_chk(&self.sc_auto_update_chk, rt.task.enabled && rt.task.exists);
        set_chk(&self.sc_autostart_chk, prefs.auto_start || win::get_autostart_exe().is_some());
        set_chk(&self.sc_admin_chk, rt.admin_mode);
        self.suppress_chk_events = false;

        let cfg = &rt.config;
        self.sc_idle_input.set_text(&cfg.monitor.idle_threshold_minutes.to_string());
        self.sc_repeat_input.set_text(&cfg.monitor.task_repeat_minutes.to_string());
        set_chk(&self.sc_win_chk, cfg.schedule.window.enabled);
        self.sc_win_start.set_text(&cfg.schedule.window.start);
        self.sc_win_end.set_text(&cfg.schedule.window.end);
        let day_map = [(1u32, 0usize), (2, 1), (3, 2), (4, 3), (5, 4), (6, 5), (0, 6)];
        for (d, idx) in day_map {
            if let Some(cb) = self.sc_days.get(idx) {
                set_chk(cb, cfg.schedule.window.days.contains(&d));
            }
        }
        self.sc_status_note.set_text(&format!(
            "当前后台权限：{}　|　计划任务：{}　|　{}",
            if rt.admin_mode { "管理员（Highest）" } else { "普通用户（Limited）" },
            if rt.task.enabled && rt.task.exists { "已启用" } else { "已停用" },
            if ctrl.is_paused() { "手动暂停中" } else { "未暂停" }
        ));

        set_chk(&self.sa_ac_chk, cfg.safety.require_ac_power);
        set_chk(&self.sa_idle_chk, cfg.safety.require_idle);
        set_chk(&self.sa_cpu_chk, cfg.safety.cpu.enabled);
        self.sa_cpu_input.set_text(&format!("{:.0}", cfg.safety.cpu.threshold_percent));
        self.sa_mem_input.set_text(&cfg.safety.memory.minimum_available_mb.to_string());

        self.po_include.set_text(&cfg.winget.include_ids.join("\r\n"));
        self.po_exclude.set_text(&cfg.winget.exclude_ids.join("\r\n"));
        let ms_on = cfg.winget.sources.iter().any(|s| s.eq_ignore_ascii_case("msstore"))
            && !cfg.winget.excluded_sources.iter().any(|s| s.eq_ignore_ascii_case("msstore"));
        set_chk(&self.po_msstore_chk, ms_on);

        let snap = crate::safety::take_snapshot(&rt.config);
        let mut reasons = Vec::new();
        if ctrl.is_paused() {
            let until = ctrl
                .pause_until_utc
                .map(|t| format!("（至 {}）", t.with_timezone(&chrono::Local).format("%H:%M")))
                .unwrap_or_else(|| "（手动恢复）".to_string());
            reasons.push(format!("自动维护已手动暂停 {until}"));
        } else if !rt.task.enabled || !rt.task.exists {
            reasons.push("后台计划任务未启用".to_string());
        } else {
            if !rt.config.in_window() {
                reasons.push("当前不在设定的维护时段内".to_string());
            }
            for r in crate::safety::evaluate(&rt.config, &snap, true) {
                reasons.push(crate::safety::reason_label(&r));
            }
        }
        let (phase_text, detail) = if let Some(ap) = &st.active_package {
            ("正在更新软件".to_string(), format!("正在安装 {}（{} -> {}）", ap.name, ap.from_version, ap.to_version))
        } else if ctrl.is_paused() {
            ("已暂停".into(), "自动维护已暂停，点击「恢复自动更新」或等待暂停到期后继续".to_string())
        } else if !rt.enabled {
            ("自动更新已停用".into(), "计划任务当前未启用。到「运行计划」勾选「后台自动更新」即可恢复。".into())
        } else if !reasons.is_empty() {
            ("等待电脑空闲".into(), reasons.join("；"))
        } else {
            ("条件已就绪".into(), "电脑处于空闲状态，计划任务将在下一个周期自动执行更新。".into())
        };
        self.ov_phase.set_text(&phase_text);
        let admin_txt = if rt.admin_mode { "管理员模式" } else { "普通权限模式" };
        self.ov_detail.set_text(&format!("{detail}\n{admin_txt}　|　计划任务：{}", if rt.task.enabled { "已启用" } else { "已停用" }));

        let failed = st.queue.iter().filter(|q| q.status == "failed").count();
        let last_disc = st
            .last_discovery_utc
            .map(|t| format!("上次检查：{}", t.with_timezone(&chrono::Local).format("%m-%d %H:%M")))
            .unwrap_or_else(|| "尚未检查过更新".to_string());
        self.ov_queue.set_text(&format!(
            "待处理队列：{} 项（失败 {} 项）　|　{}\n已连续空闲 {} 分钟　|　CPU {:.0}%　|　可用内存 {} MB",
            st.queue.len(),
            failed,
            last_disc,
            snap.idle_seconds / 60,
            snap.cpu_percent,
            snap.memory_mb
        ));

        let ids_sig: String = st
            .queue
            .iter()
            .map(|q| format!("{}|{}|{}|{}|{};", q.id, q.to_version, q.status, q.attempts_today, q.last_error_text.as_deref().unwrap_or("")))
            .collect::<Vec<_>>()
            .join(",");
        if ids_sig != self.last_queue_sig {
            self.last_queue_sig = ids_sig;
            self.queue_list.clear();
            let trusted = model::load_trusted_ids();
            for (row, q) in st.queue.iter().enumerate() {
                let is_trusted = trusted.iter().any(|t| t.eq_ignore_ascii_case(&q.id));
                let status_cn = match q.status.as_str() {
                    "pending" => "待更新".to_string(),
                    "failed" => "失败".to_string(),
                    "skipped" => "已跳过".to_string(),
                    other => other.to_string(),
                };
                let status_disp = if is_trusted {
                    format!("{}（已信任）", status_cn)
                } else {
                    status_cn
                };
                let last_err = q
                    .last_error_text
                    .clone()
                    .or_else(|| q.reason_code.clone().map(|c| crate::i18n::reason_text(&c)))
                    .unwrap_or_default();
                let short_err: String = last_err.chars().take(55).collect();
                let cells = [
                    q.name.clone(),
                    q.id.clone(),
                    format!("{} → {}", q.from_version, q.to_version),
                    if q.scope == "Machine" { "机器级".into() } else if q.scope == "User" { "用户级".into() } else { "未知".into() },
                    status_disp,
                    short_err,
                ];
                for (col, text) in cells.into_iter().enumerate() {
                    self.queue_list.insert_item(nwg::InsertListViewItem {
                        index: if col == 0 { Some(row as i32) } else { None },
                        column_index: col as i32,
                        text: Some(text),
                    });
                }
            }
        }

        let filter_idx = self.hist_filter.selection().unwrap_or(0);
        let status_filter = match filter_idx {
            1 => "success",
            2 => "failed",
            3 => "skipped",
            _ => "",
        };
        let mut entries = model::load_history();
        if !status_filter.is_empty() {
            entries.retain(|e| e.status == status_filter);
        }
        entries.reverse();
        entries.truncate(300);
        let h_sig = format!("{}:{}:{}", status_filter, entries.len(), entries.first().map(|e| e.timestamp_utc.timestamp()).unwrap_or(0));
        if h_sig != self.last_hist_sig {
            self.last_hist_sig = h_sig;
            self.hist_list.clear();
            for (row, e) in entries.iter().enumerate() {
                let status_cn = match e.status.as_str() {
                    "success" => "成功",
                    "failed" => "失败",
                    "skipped" => "跳过",
                    _ => "其他",
                };
                let ts = e.timestamp_utc.with_timezone(&chrono::Local).format("%Y-%m-%d %H:%M:%S").to_string();
                let reason_short: String = e.reason.chars().take(48).collect();
                let cells = [
                    ts,
                    status_cn.to_string(),
                    e.name.clone(),
                    format!("{} → {}", e.from_version, e.to_version),
                    reason_short,
                ];
                for (col, text) in cells.into_iter().enumerate() {
                    self.hist_list.insert_item(nwg::InsertListViewItem {
                        index: if col == 0 { Some(row as i32) } else { None },
                        column_index: col as i32,
                        text: Some(text),
                    });
                }
            }
        }

        self.ab_info.set_text(&format!(
            "版本：{}（Rust 原生版）\r\n\
             数据目录：{}\r\n\
             日志文件：{}\r\n\
             计划任务：{}（{}，{}）\r\n\
             管理员后台副本：{}\r\n\r\n\
             说明：关闭本窗口或点托盘菜单「退出托盘」只会关闭本界面，\r\n后台计划任务照常工作，下次登录也会自动运行。",
            env!("CARGO_PKG_VERSION"),
            model::paths().root.display(),
            model::paths().log_file().display(),
            win::task_name(),
            if rt.task.exists { "已注册" } else { "未注册" },
            if rt.task.enabled { "已启用" } else { "已禁用" },
            win::admin_exe_path().display(),
        ));
        self.tray.set_tip(&format!("SilentUpdate · {}", phase_text));
    }

    fn selected_queue_ids(&self) -> Vec<String> {
        self.queue_list
            .selected_items()
            .into_iter()
            .filter_map(|idx| self.last_queue_sig.split(',').nth(idx).map(|s| s.split('|').next().unwrap_or("").to_string()))
            .collect()
    }

    fn read_draft(&self) -> SettingsDraft {
        let days_idx = [1u32, 2, 3, 4, 5, 6, 0];
        let days = self
            .sc_days
            .iter()
            .enumerate()
            .filter(|(_, cb)| is_chk(cb))
            .map(|(i, _)| days_idx[i])
            .collect();
        SettingsDraft {
            idle_minutes: self.sc_idle_input.text().trim().parse().unwrap_or(30).clamp(1, 720),
            repeat_minutes: self.sc_repeat_input.text().trim().parse().unwrap_or(15).clamp(5, 720),
            window_enabled: is_chk(&self.sc_win_chk),
            win_start: self.sc_win_start.text().trim().to_string(),
            win_end: self.sc_win_end.text().trim().to_string(),
            days,
            require_ac: is_chk(&self.sa_ac_chk),
            require_idle: is_chk(&self.sa_idle_chk),
            cpu_enabled: is_chk(&self.sa_cpu_chk),
            cpu_pct: self.sa_cpu_input.text().trim().parse::<f64>().unwrap_or(80.0).clamp(5.0, 100.0),
            mem_mb: self.sa_mem_input.text().trim().parse().unwrap_or(2048).clamp(256, 262144),
            include_ids: self.po_include.text().lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect::<Vec<_>>().join("\n"),
            exclude_ids: self.po_exclude.text().lines().map(|l| l.trim().to_string()).filter(|l| !l.is_empty()).collect::<Vec<_>>().join("\n"),
            msstore_enabled: is_chk(&self.po_msstore_chk),
        }
    }

    fn handle_event(&mut self, evt: nwg::Event, evt_data: nwg::EventData, handle: nwg::ControlHandle) {
        use nwg::Event as E;

        // Close button -> hide window only
        if matches!(evt, E::OnWindowClose) {
            if let nwg::EventData::OnWindowClose(d) = evt_data {
                if same_handle(handle, self.window.handle) {
                    d.close(false);
                    self.window.set_visible(false);
                }
            }
            return;
        }

        if matches!(evt, E::OnTimerTick) {
            if win::check_and_reset_event(win::SHOW_EVENT_NAME) {
                self.window.set_visible(true);
                bring_to_front(self.window.handle);
                self.window.set_focus();
                self.refresh_local();
            }
            if win::check_and_reset_event(win::EXIT_EVENT_NAME) {
                self.exit_tray_only();
            }
            // Drain worker messages
            let mut msgs = Vec::new();
            RX_FROM_WORKER.with(|rx| {
                if let Some(cell) = rx.borrow().as_ref() {
                    while let Ok(m) = cell.borrow().try_recv() {
                        msgs.push(m);
                    }
                }
            });
            if !msgs.is_empty() {
                self.ov_check_btn.set_enabled(true);
                self.ov_run_btn.set_enabled(true);
                self.queue_update_sel_btn.set_enabled(true);
                for m in msgs {
                    if m.ok {
                        nwg::simple_message(m.title, &m.body);
                    } else {
                        nwg::error_message(m.title, &m.body);
                    }
                }
            }
            self.refresh_local();
            return;
        }

        // Navigation (triggered by OnButtonClick or by raw WM_COMMAND forwarded to main window)
        let is_btn_click = matches!(evt, E::OnButtonClick);
        if is_btn_click || matches!(evt, E::Unknown) {
            for (i, btn) in self.nav_buttons.iter().enumerate() {
                if same_handle(handle, btn.handle) {
                    self.show_page(i);
                    return;
                }
            }
        }

        // Tray context menu
        if same_handle(handle, self.tray.handle) {
            match evt {
                E::OnContextMenu => {
                    unsafe {
                        use windows::Win32::UI::WindowsAndMessaging::{GetCursorPos, SetForegroundWindow};
                        let mut pt = windows::Win32::Foundation::POINT::default();
                        if GetCursorPos(&mut pt).is_ok() {
                            if let Some(nwg::ControlHandle::Hwnd(hwnd)) = Some(self.window.handle) {
                                let _ = SetForegroundWindow(windows::Win32::Foundation::HWND(hwnd as *mut core::ffi::c_void));
                            }
                            self.tray_menu.popup_with_flags(pt.x, pt.y, nwg::PopupMenuFlags::LEFT_BUTTON | nwg::PopupMenuFlags::RIGHT_BUTTON);
                        }
                    }
                }
                E::OnMousePress(nwg::MousePressEvent::MousePressLeftUp) => {
                    self.window.set_visible(true);
                bring_to_front(self.window.handle);
                    self.window.set_focus();
                    self.refresh_local();
                }
                _ => {}
            }
            return;
        }

        // Tray menu items
        if matches!(evt, E::OnMenuItemSelected) {
            if same_handle(handle, self.m_open.handle) {
                self.window.set_visible(true);
                bring_to_front(self.window.handle);
                self.window.set_focus();
                self.refresh_local();
            } else if same_handle(handle, self.m_pause1.handle) {
                send_cmd(WorkerCmd::Pause(Some(60)));
            } else if same_handle(handle, self.m_pause4.handle) {
                send_cmd(WorkerCmd::Pause(Some(240)));
            } else if same_handle(handle, self.m_resume.handle) {
                send_cmd(WorkerCmd::Resume);
            } else if same_handle(handle, self.m_exit.handle) {
                self.exit_tray_only();
            }
            return;
        }

        if !matches!(evt, E::OnButtonClick) && !matches!(evt, E::OnComboxBoxSelection) {
            return;
        }

        if same_handle(handle, self.ov_check_btn.handle) {
            self.ov_check_btn.set_enabled(false);
            send_cmd(WorkerCmd::Check);
        } else if same_handle(handle, self.ov_run_btn.handle) {
            if confirm_dialog("立即维护", "立即执行一次维护？\n手动维护会跳过空闲与维护时段限制，但仍会检查资源负载和其他安装程序冲突。") {
                self.ov_run_btn.set_enabled(false);
                send_cmd(WorkerCmd::UpdateAll);
            }
        } else if same_handle(handle, self.ov_open_btn.handle) {
            self.show_page(1);
        } else if same_handle(handle, self.queue_refresh_btn.handle) {
            self.ov_check_btn.set_enabled(false);
            send_cmd(WorkerCmd::Check);
        } else if same_handle(handle, self.queue_update_sel_btn.handle) {
            let ids = self.selected_queue_ids();
            if ids.is_empty() {
                nwg::simple_message("提示", "请先点击列表中的项目选中要更新的软件（可按住 Ctrl 多选）。");
            } else {
                send_cmd(WorkerCmd::UpdateSelected(ids));
            }
        } else if same_handle(handle, self.queue_update_all_btn.handle) {
            if confirm_dialog("升级全部待更新", "确认升级队列中全部可更新的软件吗？") {
                send_cmd(WorkerCmd::UpdateAll);
            }
        } else if same_handle(handle, self.queue_trust_btn.handle) {
            let ids = self.selected_queue_ids();
            if !ids.is_empty()
                && confirm_dialog(
                    "信任所选软件的安装器",
                    &format!("确认允许以下软件使用其安装包声明的静默参数更新？\n{}\n\n仅建议在你确认来源可信时开启（例如微信、WinRAR 等 .exe 安装包）。", ids.join(", ")),
                )
            {
                send_cmd(WorkerCmd::TrustSelected(ids));
            }
        } else if same_handle(handle, self.queue_untrust_btn.handle) {
            let ids = self.selected_queue_ids();
            if !ids.is_empty() {
                send_cmd(WorkerCmd::UntrustSelected(ids));
            }
        } else if same_handle(handle, self.hist_filter.handle) {
            self.last_hist_sig = "__force__".into();
            self.refresh_local();
        } else if same_handle(handle, self.hist_export_btn.handle) {
            send_cmd(WorkerCmd::ExportHistory);
        } else if same_handle(handle, self.sc_auto_update_chk.handle) {
            if self.suppress_chk_events {
                return;
            }
            let want = is_chk(&self.sc_auto_update_chk);
            if !want && !confirm_dialog("停用后台自动更新", "停用后后台计划任务将被禁用，自动更新不再执行（不影响你手动点更新）。\n确认停用吗？") {
                self.suppress_chk_events = true;
                set_chk(&self.sc_auto_update_chk, true);
                self.suppress_chk_events = false;
                return;
            }
            send_cmd(WorkerCmd::ToggleAutoUpdate(want));
        } else if same_handle(handle, self.sc_autostart_chk.handle) {
            if !self.suppress_chk_events {
                send_cmd(WorkerCmd::ApplyAutostart(is_chk(&self.sc_autostart_chk)));
            }
        } else if same_handle(handle, self.sc_admin_chk.handle) {
            if self.suppress_chk_events {
                return;
            }
            let want = is_chk(&self.sc_admin_chk);
            let msg = if want {
                "开启管理员模式需要 Windows 管理员授权（UAC）。\n开启后机器级软件（如 WinRAR、Sunshine 等）才能在后台静默更新。\n\n现在请求授权吗？"
            } else {
                "关闭管理员模式需要一次 Windows 管理员授权（UAC），之后后台将恢复普通权限运行。\n\n现在请求授权吗？"
            };
            if !confirm_dialog("管理员模式", msg) {
                self.suppress_chk_events = true;
                set_chk(&self.sc_admin_chk, !want);
                self.suppress_chk_events = false;
                return;
            }
            send_cmd(WorkerCmd::ToggleAdmin(want));
        } else if same_handle(handle, self.sc_save_btn.handle)
            || same_handle(handle, self.sa_save_btn.handle)
            || same_handle(handle, self.po_save_btn.handle)
        {
            send_cmd(WorkerCmd::SaveSettings(self.read_draft()));
        } else if same_handle(handle, self.ab_open_dir_btn.handle) {
            send_cmd(WorkerCmd::OpenFolder);
        } else if same_handle(handle, self.ab_pause_1h_btn.handle) {
            send_cmd(WorkerCmd::Pause(Some(60)));
        } else if same_handle(handle, self.ab_resume_btn.handle) {
            send_cmd(WorkerCmd::Resume);
        } else if same_handle(handle, self.ab_uninstall_btn.handle) {
            if confirm_dialog("完整卸载 SilentUpdate", "将卸载计划任务、命令入口、登录自启并删除本地数据。\n确认继续吗？") {
                send_cmd(WorkerCmd::Uninstall);
            }
        }
    }

    fn exit_tray_only(&self) {
        // Only closes tray process; plan task & control.json untouched
        unsafe {
            use windows::Win32::System::Threading::ExitProcess;
            ExitProcess(0);
        }
    }
}

// -------------------- Layout builders --------------------

fn set_handle_visible(h: nwg::ControlHandle, visible: bool) {
    if let nwg::ControlHandle::Hwnd(hwnd) = h {
        unsafe {
            windows::Win32::UI::WindowsAndMessaging::ShowWindow(
                windows::Win32::Foundation::HWND(hwnd as *mut core::ffi::c_void),
                if visible { windows::Win32::UI::WindowsAndMessaging::SW_SHOW } else { windows::Win32::UI::WindowsAndMessaging::SW_HIDE },
            );
        }
    }
}

fn bring_to_front(hwnd_val: nwg::ControlHandle) {
    if let nwg::ControlHandle::Hwnd(hwnd) = hwnd_val {
        unsafe {
            use windows::Win32::UI::WindowsAndMessaging::*;
            let h = windows::Win32::Foundation::HWND(hwnd as *mut core::ffi::c_void);
            let _ = ShowWindow(h, SW_RESTORE);
            let _ = SetWindowPos(
                h,
                Some(windows::Win32::UI::WindowsAndMessaging::HWND_TOP),
                0,
                0,
                0,
                0,
                SWP_NOMOVE | SWP_NOSIZE,
            );
            let _ = SetForegroundWindow(h);
        }
    }
}

fn add_label(parent: &nwg::Window, text: &str, x: i32, y: i32, w: i32, h: i32, bold: bool) -> nwg::Label {
    let font = if bold {
        {
            let mut f = nwg::Font::default();
            if nwg::Font::builder().family("Microsoft YaHei UI").size(20).weight(700).build(&mut f).is_ok() {
                Some(f)
            } else {
                None
            }
        }
    } else {
        None
    };
    let mut lbl = nwg::Label::default();
    nwg::Label::builder()
        .parent(parent)
        .text(text)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(h)))
        .font(font.as_ref())
        .build(&mut lbl)
        .expect("label");
    lbl
}

fn sc() -> f64 {
    1.0
}

fn sc_i(v: i32) -> i32 {
    v
}

fn add_btn(parent: &nwg::Window, text: &str, x: i32, y: i32, w: i32, h: i32) -> nwg::Button {
    let mut b = nwg::Button::default();
    nwg::Button::builder()
        .parent(parent)
        .text(text)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(h)))
        .build(&mut b)
        .expect("button");
    b
}

fn add_chk(parent: &nwg::Window, text: &str, x: i32, y: i32, w: i32) -> nwg::CheckBox {
    let mut cb = nwg::CheckBox::default();
    nwg::CheckBox::builder()
        .parent(parent)
        .text(text)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(28)))
        .build(&mut cb)
        .expect("chk");
    cb
}

fn add_input(parent: &nwg::Window, text: &str, x: i32, y: i32, w: i32) -> nwg::TextInput {
    let mut ti = nwg::TextInput::default();
    nwg::TextInput::builder()
        .parent(parent)
        .text(text)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(30)))
        .build(&mut ti)
        .expect("input");
    ti
}

fn add_textbox(parent: &nwg::Window, text: &str, x: i32, y: i32, w: i32, h: i32) -> nwg::TextBox {
    let mut tb = nwg::TextBox::default();
    nwg::TextBox::builder()
        .parent(parent)
        .text(text)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(h)))
        .flags(nwg::TextBoxFlags::VSCROLL | nwg::TextBoxFlags::TAB_STOP)
        .ex_flags(0x00000200)
        .build(&mut tb)
        .expect("textbox");
    tb
}

fn add_list(parent: &nwg::Window, cols: &[(&str, i32)], x: i32, y: i32, w: i32, h: i32) -> nwg::ListView {
    let mut lv = nwg::ListView::default();
    nwg::ListView::builder()
        .parent(parent)
        .position((sc_i(x), sc_i(y)))
        .size((sc_i(w), sc_i(h)))
        .list_style(nwg::ListViewStyle::Detailed)
        .flags(nwg::ListViewFlags::VISIBLE | nwg::ListViewFlags::TAB_STOP)
        .ex_flags(nwg::ListViewExFlags::FULL_ROW_SELECT)
        .build(&mut lv)
        .expect("listview");
    for (i, (title, width)) in cols.iter().enumerate() {
        lv.insert_column(nwg::InsertListViewColumn {
            index: Some(i as i32),
            fmt: None,
            width: Some(sc_i(*width)),
            text: Some(title.to_string()),
        });
    }
    lv
}

fn build_ui(_show_now: bool) -> Result<App, nwg::NwgError> {
    let icon = nwg::Icon::from_bin(include_bytes!("../../rust-assets/app.ico"))?;

    let mut window = nwg::Window::default();
    // Use exact physical client size = (1030, 625) scaled by DPI, then place window at screen center
    nwg::Window::builder()
        .title("SilentUpdate")
        .size((sc_i(1030), sc_i(625)))
        .position((sc_i(120), sc_i(60)))
        .icon(Some(&icon))
        .flags(nwg::WindowFlags::WINDOW | nwg::WindowFlags::MINIMIZE_BOX | nwg::WindowFlags::RESIZABLE)
        .build(&mut window)?;

    let rail_w = 180;
    let nav_titles = ["概览", "队列", "历史与日志", "运行计划", "安全条件", "更新策略", "关于"];
    let mut nav_buttons = Vec::new();
    for (i, t) in nav_titles.iter().enumerate() {
        let b = add_btn(&window, t, 12, 18 + (i as i32) * 50, rail_w - 24, 38);
        nav_buttons.push(b);
    }

    let px = rail_w + 15; // content X = 195
    let cw = 815; // content width
    let mut page_controls: Vec<Vec<nwg::ControlHandle>> = vec![Vec::new(); 7];

    // ---- Page 0: Overview ----
    let mut p0c = Vec::new();
    let ov_phase = add_label(&window, "等待电脑空闲", px, 25, cw, 40, true); p0c.push(ov_phase.handle);
    let ov_detail = add_label(&window, "正在读取后台状态…", px, 75, cw, 60, false); p0c.push(ov_detail.handle);
    let ov_queue = add_label(&window, "队列加载中…", px, 155, cw, 60, false); p0c.push(ov_queue.handle);
    let ov_check_btn = add_btn(&window, "检查更新（仅预览）", px, 245, 190, 42); p0c.push(ov_check_btn.handle);
    let ov_run_btn = add_btn(&window, "立即维护一次", px + 205, 245, 170, 42); p0c.push(ov_run_btn.handle);
    let ov_open_btn = add_btn(&window, "打开更新队列 →", px + 390, 245, 170, 42); p0c.push(ov_open_btn.handle);
    let tip0 = add_label(&window, "提示：「检查更新」只预览可更新列表，不会安装任何软件。\n后台自动更新由 Windows 计划任务驱动，关闭或退出本窗口不影响后台运行。", px, 315, cw, 55, false);
    p0c.push(tip0.handle);
    page_controls[0] = p0c;

    // ---- Page 1: Queue ----
    let mut p1c = Vec::new();
    let queue_list = add_list(&window, &[("名称", 170), ("ID", 210), ("版本", 150), ("范围", 70), ("状态", 115), ("备注", 100)], px, 20, cw, 450); p1c.push(queue_list.handle);
    let queue_refresh_btn = add_btn(&window, "检查更新", px, 488, 130, 38); p1c.push(queue_refresh_btn.handle);
    let queue_update_sel_btn = add_btn(&window, "升级选中项", px + 142, 488, 135, 38); p1c.push(queue_update_sel_btn.handle);
    let queue_update_all_btn = add_btn(&window, "升级全部待更新", px + 290, 488, 155, 38); p1c.push(queue_update_all_btn.handle);
    let queue_trust_btn = add_btn(&window, "信任选中安装器", px + 458, 488, 155, 38); p1c.push(queue_trust_btn.handle);
    let queue_untrust_btn = add_btn(&window, "取消信任", px + 625, 488, 105, 38); p1c.push(queue_untrust_btn.handle);
    let tip1 = add_label(&window, "按住 Ctrl 可多选。对微信、WinRAR 等 .exe 安装包，选中后点「信任选中安装器」即可允许静默更新。", px, 540, cw, 35, false);
    p1c.push(tip1.handle);
    page_controls[1] = p1c;

    // ---- Page 2: History ----
    let mut p2c = Vec::new();
    let l_f = add_label(&window, "结果筛选：", px, 22, 90, 28, false); p2c.push(l_f.handle);
    let mut hist_filter = nwg::ComboBox::default();
    nwg::ComboBox::builder()
        .parent(&window)
        .position((sc_i(px + 90), sc_i(20)))
        .size((sc_i(170), sc_i(30)))
        .collection(vec!["全部".into(), "成功".into(), "失败".into(), "跳过".into()])
        .selected_index(Some(0))
        .build(&mut hist_filter)?;
    p2c.push(hist_filter.handle);
    let hist_export_btn = add_btn(&window, "导出历史 JSON", px + cw - 170, 18, 160, 34); p2c.push(hist_export_btn.handle);
    let hist_list = add_list(&window, &[("时间", 155), ("结果", 60), ("软件", 170), ("版本", 160), ("说明", 270)], px, 62, cw, 505); p2c.push(hist_list.handle);
    page_controls[2] = p2c;

    // ---- Page 3: Schedule ----
    let mut p3c = Vec::new();
    let sc_auto_update_chk = add_chk(&window, "后台自动更新（启用 Windows 计划任务）", px, 20, 560); p3c.push(sc_auto_update_chk.handle);
    let sc_autostart_chk = add_chk(&window, "登录后自动启动托盘图标（仅显示图标，与后台任务独立）", px, 54, 620); p3c.push(sc_autostart_chk.handle);
    let sc_admin_chk = add_chk(&window, "以管理员权限运行更新（开关都会请求 Windows UAC 授权）", px, 88, 620); p3c.push(sc_admin_chk.handle);
    let sc_status_note = add_label(&window, "", px, 125, cw, 28, false); p3c.push(sc_status_note.handle);
    let l_i = add_label(&window, "连续空闲（分钟）后自动更新：", px, 172, 230, 28, false); p3c.push(l_i.handle);
    let sc_idle_input = add_input(&window, "30", px + 235, 168, 90); p3c.push(sc_idle_input.handle);
    let l_r = add_label(&window, "计划任务检查间隔（分钟）：", px, 214, 230, 28, false); p3c.push(l_r.handle);
    let sc_repeat_input = add_input(&window, "15", px + 235, 210, 90); p3c.push(sc_repeat_input.handle);
    let sc_win_chk = add_chk(&window, "只在以下维护时段内自动运行", px, 258, 300); p3c.push(sc_win_chk.handle);
    let sc_win_start = add_input(&window, "22:00", px + 315, 254, 80); p3c.push(sc_win_start.handle);
    let l_to = add_label(&window, "至", px + 405, 258, 30, 28, false); p3c.push(l_to.handle);
    let sc_win_end = add_input(&window, "07:00", px + 440, 254, 80); p3c.push(sc_win_end.handle);
    let l_d = add_label(&window, "重复星期：", px, 300, 100, 28, false); p3c.push(l_d.handle);
    let day_labels = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"];
    let mut sc_days = Vec::new();
    for (i, dl) in day_labels.iter().enumerate() {
        let cb = add_chk(&window, dl, px + 100 + (i as i32) * 96, 296, 90);
        set_chk(&cb, true);
        p3c.push(cb.handle);
        sc_days.push(cb);
    }
    let sc_save_btn = add_btn(&window, "保存运行计划", px, 355, 175, 40); p3c.push(sc_save_btn.handle);
    page_controls[3] = p3c;

    // ---- Page 4: Safety ----
    let mut p4c = Vec::new();
    let sa_ac_chk = add_chk(&window, "仅接通电源（非电池供电）时自动更新", px, 22, 560); p4c.push(sa_ac_chk.handle);
    let sa_idle_chk = add_chk(&window, "仅在用户空闲（无键盘鼠标操作）时自动更新", px, 58, 560); p4c.push(sa_idle_chk.handle);
    let sa_cpu_chk = add_chk(&window, "CPU 平均占用低于阈值", px, 105, 230); p4c.push(sa_cpu_chk.handle);
    let sa_cpu_input = add_input(&window, "80", px + 235, 101, 80); p4c.push(sa_cpu_input.handle);
    let l_pct = add_label(&window, "%", px + 325, 105, 40, 28, false); p4c.push(l_pct.handle);
    let l_m = add_label(&window, "最小可用内存（MB）：", px, 152, 230, 28, false); p4c.push(l_m.handle);
    let sa_mem_input = add_input(&window, "2048", px + 235, 148, 100); p4c.push(sa_mem_input.handle);
    let tip4 = add_label(&window, "以下情况永远阻止自动更新：正在运行的其他安装程序、计算任务进程、文件传输进程。\n注意：Windows Update 后台服务闲置运行时不视为冲突，不会误拦。", px, 205, cw, 60, false);
    p4c.push(tip4.handle);
    let sa_save_btn = add_btn(&window, "保存安全条件", px, 285, 175, 40); p4c.push(sa_save_btn.handle);
    page_controls[4] = p4c;

    // ---- Page 5: Policy ----
    let mut p5c = Vec::new();
    let l_inc = add_label(&window, "仅更新以下 ID（每行一个，支持 *；留空表示全部允许）：", px, 18, 700, 28, false); p5c.push(l_inc.handle);
    let po_include = add_textbox(&window, "", px, 48, cw, 115); p5c.push(po_include.handle);
    let l_exc = add_label(&window, "排除以下 ID（每行一个，支持 *；默认排除运行库与驱动）：", px, 176, 700, 28, false); p5c.push(l_exc.handle);
    let po_exclude = add_textbox(&window, "", px, 206, cw, 165); p5c.push(po_exclude.handle);
    let po_msstore_chk = add_chk(&window, "启用 Microsoft Store (msstore) 来源（排除优先于启用）", px, 388, 620); p5c.push(po_msstore_chk.handle);
    let po_save_btn = add_btn(&window, "保存更新策略", px, 430, 175, 40); p5c.push(po_save_btn.handle);
    page_controls[5] = p5c;

    // ---- Page 6: About ----
    let mut p6c = Vec::new();
    let ab_info = add_label(&window, "", px, 22, cw, 200, false); p6c.push(ab_info.handle);
    let ab_open_dir_btn = add_btn(&window, "打开数据目录", px, 235, 155, 38); p6c.push(ab_open_dir_btn.handle);
    let ab_pause_1h_btn = add_btn(&window, "暂停自动更新 1 小时", px + 168, 235, 185, 38); p6c.push(ab_pause_1h_btn.handle);
    let ab_resume_btn = add_btn(&window, "恢复自动更新", px + 365, 235, 150, 38); p6c.push(ab_resume_btn.handle);
    let ab_uninstall_btn = add_btn(&window, "完整卸载 SilentUpdate", px, 290, 200, 40); p6c.push(ab_uninstall_btn.handle);
    page_controls[6] = p6c;

    // Hide all pages initially; show page 0
    let label_groups: Vec<Vec<usize>> = vec![vec![0], vec![1], vec![2], vec![3, 4, 5, 6], vec![7, 8, 9], vec![10, 11], vec![]];
    let extra_labels = vec![tip0, tip1, l_f, l_i, l_r, l_to, l_d, l_pct, l_m, tip4, l_inc, l_exc];
    for (i, handles) in page_controls.iter().enumerate() {
        for h in handles {
            set_handle_visible(*h, i == 0);
        }
    }
    for (gi, lbl) in extra_labels.iter().enumerate() {
        set_handle_visible(lbl.handle, label_groups[0].contains(&gi));
    }

    // Tray
    let mut tray = nwg::TrayNotification::default();
    nwg::TrayNotification::builder()
        .parent(&window)
        .icon(Some(&icon))
        .tip(Some("SilentUpdate"))
        .visible(true)
        .build(&mut tray)?;

    let mut tray_menu = nwg::Menu::default();
    nwg::Menu::builder().popup(true).parent(&window).build(&mut tray_menu)?;
    let mk_item = |text: &str, parent: &nwg::Menu| -> nwg::MenuItem {
        let mut it = nwg::MenuItem::default();
        nwg::MenuItem::builder().text(text).parent(parent).build(&mut it).unwrap();
        it
    };
    let m_open = mk_item("打开设置窗口", &tray_menu);
    let m_pause1 = mk_item("暂停自动更新 1 小时", &tray_menu);
    let m_pause4 = mk_item("暂停自动更新 4 小时", &tray_menu);
    let m_resume = mk_item("恢复自动更新", &tray_menu);
    let m_exit = mk_item("退出托盘（后台更新不受影响）", &tray_menu);

    let mut timer = nwg::Timer::default();
    nwg::Timer::builder().parent(&window).interval(1500).stopped(false).build(&mut timer)?;

    Ok(App {
        window,
        nav_buttons,
        page_controls,
        ov_phase,
        ov_detail,
        ov_queue,
        ov_check_btn,
        ov_run_btn,
        ov_open_btn,
        queue_list,
        queue_refresh_btn,
        queue_update_sel_btn,
        queue_update_all_btn,
        queue_trust_btn,
        queue_untrust_btn,
        hist_list,
        hist_filter,
        hist_export_btn,
        sc_auto_update_chk,
        sc_autostart_chk,
        sc_admin_chk,
        sc_idle_input,
        sc_repeat_input,
        sc_win_chk,
        sc_win_start,
        sc_win_end,
        sc_days,
        sc_save_btn,
        sc_status_note,
        sa_ac_chk,
        sa_idle_chk,
        sa_cpu_chk,
        sa_cpu_input,
        sa_mem_input,
        sa_save_btn,
        po_include,
        po_exclude,
        po_msstore_chk,
        po_save_btn,
        ab_info,
        ab_open_dir_btn,
        ab_pause_1h_btn,
        ab_resume_btn,
        ab_uninstall_btn,
        tray,
        tray_menu,
        m_open,
        m_pause1,
        m_pause4,
        m_resume,
        m_exit,
        timer,
        current_page: 0,
        last_queue_sig: String::new(),
        last_hist_sig: String::new(),
        suppress_chk_events: false,
        _event_handlers: Vec::new(),
        extra_labels,
        page_label_groups: label_groups,
    })
}
pub fn run_tray(show_now: bool) -> i32 {

    let _ = nwg::init();
    let _ = nwg::Font::set_global_family("Microsoft YaHei UI");

    let (cmd_tx, cmd_rx) = channel::<WorkerCmd>();
    let (res_tx, res_rx) = channel::<WorkerMsg>();

    std::thread::spawn(move || {
        while let Ok(cmd) = cmd_rx.recv() {
            match cmd {
                WorkerCmd::Check => {
                    let v = engine::check_json();
                    let items = v["Items"].as_array().map(|a| a.len()).unwrap_or(0);
                    let skipped = v["Skipped"].as_array().map(|a| a.len()).unwrap_or(0);
                    let mut msg = format!("检查完成：{items} 个可更新软件，{skipped} 个按规则跳过。\n\n");
                    if let Some(arr) = v["Items"].as_array() {
                        for it in arr.iter().take(40) {
                            msg.push_str(&format!(
                                "• {}：{} → {}\n",
                                it["Name"].as_str().unwrap_or(""),
                                it["Version"].as_str().unwrap_or(""),
                                it["Available"].as_str().unwrap_or("")
                            ));
                        }
                    }
                    // Also show a few skipped examples for clarity
                    if let Some(arr) = v["Skipped"].as_array() {
                        if !arr.is_empty() {
                            msg.push_str("\n部分跳过项：\n");
                            for it in arr.iter().take(6) {
                                msg.push_str(&format!(
                                    "• {}：{}\n",
                                    it["Id"].as_str().unwrap_or(""),
                                    it["Reason"].as_str().unwrap_or("")
                                ));
                            }
                        }
                    }
                    let _ = res_tx.send(WorkerMsg { title: "检查更新", body: msg, ok: true });
                }
                cmd @ (WorkerCmd::UpdateSelected(_) | WorkerCmd::UpdateAll) => {
                    let selected = match cmd {
                        WorkerCmd::UpdateSelected(v) => v,
                        _ => Vec::new(),
                    };
                    let res = engine::run_maintenance(engine::MaintenanceOptions {
                        manual: true,
                        ids: selected,
                    });
                    let outcome_code = res["Outcome"].as_str().unwrap_or("");
                    let mut msg = format!(
                        "结果：{}\n成功 {} 项，失败 {} 项，跳过 {} 项",
                        crate::i18n::t0(&format!("outcome.{outcome_code}")),
                        res["SucceededCount"],
                        res["FailedCount"],
                        res["SkippedCount"]
                    );
                    if let Some(arr) = res["Results"].as_array() {
                        for r in arr.iter().take(25) {
                            msg.push_str(&format!(
                                "\n• {} [{}] {}",
                                r["Id"].as_str().unwrap_or(""),
                                r["Status"].as_str().unwrap_or(""),
                                r["Reason"].as_str().unwrap_or("")
                            ));
                        }
                    }
                    let ok = res["Success"].as_bool().unwrap_or(false);
                    let _ = res_tx.send(WorkerMsg { title: "手动维护", body: msg, ok });
                }
                WorkerCmd::SaveSettings(draft) => {
                    let mut cfg = Config::load().unwrap_or_default();
                    cfg.monitor.idle_threshold_minutes = draft.idle_minutes;
                    cfg.monitor.task_repeat_minutes = draft.repeat_minutes;
                    cfg.schedule.window.enabled = draft.window_enabled;
                    cfg.schedule.window.start = draft.win_start;
                    cfg.schedule.window.end = draft.win_end;
                    cfg.schedule.window.days = draft.days;
                    cfg.safety.require_ac_power = draft.require_ac;
                    cfg.safety.require_idle = draft.require_idle;
                    cfg.safety.cpu.enabled = draft.cpu_enabled;
                    cfg.safety.cpu.threshold_percent = draft.cpu_pct;
                    cfg.safety.memory.minimum_available_mb = draft.mem_mb;
                    cfg.winget.include_ids = draft.include_ids.lines().map(String::from).collect();
                    cfg.winget.exclude_ids = draft.exclude_ids.lines().map(String::from).collect();
                    cfg.winget.excluded_sources.retain(|s| !s.eq_ignore_ascii_case("msstore"));
                    cfg.winget.sources.retain(|s| !s.eq_ignore_ascii_case("msstore"));
                    if draft.msstore_enabled {
                        cfg.winget.sources.push("msstore".into());
                    } else {
                        cfg.winget.excluded_sources.push("msstore".into());
                    }
                    match cfg.save() {
                        Ok(_) => {
                            // Apply task interval if schedule interval changed
                            let rt = scheduler::evaluate_runtime();
                            if rt.task.exists && rt.task.run_level != "Highest" {
                                let _ = scheduler::ensure_local_task(false, cfg.monitor.task_repeat_minutes);
                            }
                            let _ = res_tx.send(WorkerMsg { title: "保存设置", body: "设置已保存，后台下次触发时生效。".into(), ok: true });
                        }
                        Err(e) => {
                            let _ = res_tx.send(WorkerMsg { title: "保存失败", body: e, ok: false });
                        }
                    }
                }
                WorkerCmd::ToggleAutoUpdate(enable) => {
                    let res = scheduler::set_auto_update_enabled(enable);
                    if enable {
                        let _ = engine::resume();
                    }
                    let (body, ok) = match res {
                        Ok(_) => (if enable { "后台自动更新已启用。".into() } else { "后台自动更新已停用（计划任务已禁用）。".into() }, true),
                        Err(e) => (format!("切换失败：{e}"), false),
                    };
                    let _ = res_tx.send(WorkerMsg { title: "后台自动更新", body, ok });
                }
                WorkerCmd::ApplyAutostart(enable) => {
                    let res = scheduler::apply_autostart(enable);
                    let (body, ok) = match res {
                        Ok(_) => ("登录后自动启动托盘设置已更新。".into(), true),
                        Err(e) => (format!("设置失败：{e}"), false),
                    };
                    let _ = res_tx.send(WorkerMsg { title: "登录后自动启动", body, ok });
                }
                WorkerCmd::ToggleAdmin(enable) => {
                    let interval = Config::load().unwrap_or_default().monitor.task_repeat_minutes;
                    let res = scheduler::set_admin_mode(enable, interval);
                    let (body, ok) = match res {
                        Ok(_) => (if enable { "管理员模式已开启，后台更新现在可以处理机器级软件。".into() } else { "管理员模式已关闭。".into() }, true),
                        Err(e) => (format!("操作未完成：{e}"), false),
                    };
                    let _ = res_tx.send(WorkerMsg { title: "管理员模式", body, ok });
                }
                WorkerCmd::Pause(mins) => {
                    let res = engine::pause(mins);
                    let (body, ok) = match res {
                        Ok(_) => ("已暂停自动维护（后台计划任务保留，暂停到期自动恢复）。".into(), true),
                        Err(e) => (e, false),
                    };
                    let _ = res_tx.send(WorkerMsg { title: "暂停自动维护", body, ok });
                }
                WorkerCmd::Resume => {
                    let _ = engine::resume();
                    let (body, ok) = match scheduler::set_auto_update_enabled(true) {
                        Ok(_) => ("自动维护已恢复。".into(), true),
                        Err(e) => (format!("已清除暂停，但启用计划任务失败：{e}"), false),
                    };
                    let _ = res_tx.send(WorkerMsg { title: "恢复自动更新", body, ok });
                }
                WorkerCmd::OpenFolder => {
                    let p = model::paths().root.clone();
                    let _ = std::fs::create_dir_all(&p);
                    let _ = std::process::Command::new("explorer.exe").arg(p.display().to_string()).spawn();
                }
                cmd @ (WorkerCmd::TrustSelected(_) | WorkerCmd::UntrustSelected(_)) => {
                    let untrust = matches!(cmd, WorkerCmd::UntrustSelected(_));
                    let ids = match cmd {
                        WorkerCmd::TrustSelected(v) => v,
                        WorkerCmd::UntrustSelected(v) => v,
                        _ => Vec::new(),
                    };
                    let mut trusted = model::load_trusted_ids();
                    for id in &ids {
                        if untrust {
                            trusted.retain(|t| !t.eq_ignore_ascii_case(id));
                        } else if !trusted.iter().any(|t| t.eq_ignore_ascii_case(id)) {
                            trusted.push(id.clone());
                        }
                    }
                    let _ = model::set_trusted_ids(&trusted);
                    let _ = res_tx.send(WorkerMsg {
                        title: "信任列表已更新",
                        body: "设置已生效。被信任的软件将允许使用静默参数更新。".into(),
                        ok: true,
                    });
                }
                WorkerCmd::ExportHistory => {
                    let entries = model::load_history();
                    let out = model::paths().root.join(format!(
                        "history-export-{}.json",
                        chrono::Local::now().format("%Y%m%d-%H%M%S")
                    ));
                    let vals: Vec<serde_json::Value> = entries.iter().map(|e| e.to_value()).collect();
                    match model::write_json_atomic(&out, &serde_json::Value::Array(vals)) {
                        Ok(_) => {
                            let _ = res_tx.send(WorkerMsg { title: "导出历史", body: format!("已导出到：\n{}", out.display()), ok: true });
                        }
                        Err(e) => {
                            let _ = res_tx.send(WorkerMsg { title: "导出失败", body: e, ok: false });
                        }
                    }
                }
                WorkerCmd::Uninstall => {
                    let res = scheduler::full_uninstall();
                    let (body, ok) = match res {
                        Ok(_) => ("已完成卸载。托盘即将退出。".into(), true),
                        Err(e) => (format!("卸载未完成：{e}"), false),
                    };
                    let done = ok;
                    let _ = res_tx.send(WorkerMsg { title: "完整卸载", body, ok });
                    if done {
                        std::thread::sleep(std::time::Duration::from_millis(2500));
                        unsafe {
                            windows::Win32::System::Threading::ExitProcess(0);
                        }
                    }
                }
            }
        }
    });

    TX_TO_WORKER.with(|tx| *tx.borrow_mut() = Some(cmd_tx));
    RX_FROM_WORKER.with(|rx| *rx.borrow_mut() = Some(Rc::new(RefCell::new(res_rx))));

    let app = build_ui(show_now).expect("build UI");
    let app_rc = Rc::new(RefCell::new(app));

    {
        let mut app_ref = app_rc.borrow_mut();
        app_ref.refresh_local();
        if show_now {
            if let nwg::ControlHandle::Hwnd(hval) = app_ref.window.handle {
                unsafe {
                    use windows::Win32::Foundation::{HWND, RECT};
                    use windows::Win32::UI::WindowsAndMessaging::*;
                    let hwnd = HWND(hval as *mut core::ffi::c_void);
                    let _ = ShowWindow(hwnd, SW_SHOW);
                    let _ = ShowWindow(hwnd, SW_RESTORE);
                    let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
                    let _ = GetWindowRect(hwnd, &mut r);
                }
            }
            bring_to_front(app_ref.window.handle);
            app_ref.window.set_focus();
        }
    }

    let app_for_cb = app_rc.clone();
    let mk_handler = || {
        let c = app_for_cb.clone();
        move |evt: nwg::Event, evt_data: nwg::EventData, handle: nwg::ControlHandle| {
            if let Ok(mut app) = c.try_borrow_mut() {
                app.handle_event(evt, evt_data, handle);
            }
        }
    };
    let mut handlers = Vec::new();
    {
        let app = app_rc.borrow();
        // Keep EventHandler alive in App._event_handlers; dropping it unbinds immediately.
        handlers.push(nwg::full_bind_event_handler(&app.window.handle, mk_handler()));
    }
    app_rc.borrow_mut()._event_handlers = handlers;
    // Exact physical layout: compute all control rects in physical pixels using window DPI (never NWG's heuristic scaling)
    apply_exact_layout(&app_rc);
    // Ensure timer ticks keep flowing
    nwg::dispatch_thread_events();
    0
}

fn apply_exact_layout(app_rc: &Rc<RefCell<App>>) {
    use windows::Win32::UI::HiDpi::GetDpiForWindow;
    use windows::Win32::UI::WindowsAndMessaging::{
        SetWindowPos, SWP_NOZORDER, SWP_NOACTIVATE, AdjustWindowRectEx, WS_OVERLAPPEDWINDOW,
    };
    use windows::Win32::Foundation::RECT;
    use windows::Win32::UI::WindowsAndMessaging::{GetWindowLongW, GWL_STYLE, GWL_EXSTYLE, GetClientRect};
    let dpi_f: f64 = unsafe {
        if let nwg::ControlHandle::Hwnd(h) = app_rc.borrow().window.handle {
            let d = GetDpiForWindow(windows::Win32::Foundation::HWND(h as *mut core::ffi::c_void));
            if d > 0 { d as f64 } else { 96.0 }
        } else {
            96.0
        }
    };
    let f = |v: i32| -> i32 { ((v as f64) * (dpi_f / 96.0)).round() as i32 };
    // Set exact outer window rect so client area = 1010 x 620 logical px
    unsafe {
        if let nwg::ControlHandle::Hwnd(h) = app_rc.borrow().window.handle {
            let hwnd = windows::Win32::Foundation::HWND(h as *mut core::ffi::c_void);
            let mut r = RECT { left: 0, top: 0, right: f(1010), bottom: f(620) };
            let style = windows::Win32::UI::WindowsAndMessaging::WINDOW_STYLE(GetWindowLongW(hwnd, GWL_STYLE) as u32);
            let exstyle = windows::Win32::UI::WindowsAndMessaging::WINDOW_EX_STYLE(GetWindowLongW(hwnd, GWL_EXSTYLE) as u32);
            let _ = AdjustWindowRectEx(&mut r, style, false, exstyle);
            let ww = r.right - r.left;
            let wh = r.bottom - r.top;
            let _ = SetWindowPos(hwnd, None, f(60), f(40), ww, wh, SWP_NOZORDER);
            let mut cr = RECT::default();
            let _ = GetClientRect(hwnd, &mut cr);
        }
    }
    let app = app_rc.borrow();
    let place = |h: nwg::ControlHandle, x: i32, y: i32, w: i32, ht: i32| {
        if let nwg::ControlHandle::Hwnd(hval) = h {
            unsafe {
                let hwnd = windows::Win32::Foundation::HWND(hval as *mut core::ffi::c_void);
                let _ = SetWindowPos(hwnd, None, f(x), f(y), f(w), f(ht), SWP_NOZORDER | SWP_NOACTIVATE);
            }
        }
    };
    for (i, b) in app.nav_buttons.iter().enumerate() {
        place(b.handle, 12, 16 + (i as i32) * 50, 156, 38);
    }
    let px = 185;
    let cw = 805;
    // Page 0
    place(app.ov_phase.handle, px, 24, cw, 38);
    place(app.ov_detail.handle, px, 72, cw, 58);
    place(app.ov_queue.handle, px, 146, cw, 58);
    place(app.ov_check_btn.handle, px, 226, 185, 40);
    place(app.ov_run_btn.handle, px + 200, 226, 165, 40);
    place(app.ov_open_btn.handle, px + 380, 226, 165, 40);
    // find tip label? skip non-stored labels
    // Page 1
    place(app.queue_list.handle, px, 18, cw, 450);
    place(app.queue_refresh_btn.handle, px, 482, 125, 38);
    place(app.queue_update_sel_btn.handle, px + 136, 482, 132, 38);
    place(app.queue_update_all_btn.handle, px + 280, 482, 150, 38);
    place(app.queue_trust_btn.handle, px + 442, 482, 152, 38);
    place(app.queue_untrust_btn.handle, px + 606, 482, 105, 38);
    // Page 2
    place(app.hist_filter.handle, px + 88, 18, 165, 30);
    place(app.hist_export_btn.handle, px + cw - 165, 16, 158, 34);
    place(app.hist_list.handle, px, 60, cw, 505);
    // Page 3
    place(app.sc_auto_update_chk.handle, px, 18, 560, 28);
    place(app.sc_autostart_chk.handle, px, 52, 620, 28);
    place(app.sc_admin_chk.handle, px, 86, 620, 28);
    place(app.sc_status_note.handle, px, 122, cw, 28);
    place(app.sc_idle_input.handle, px + 235, 164, 90, 30);
    place(app.sc_repeat_input.handle, px + 235, 206, 90, 30);
    place(app.sc_win_chk.handle, px, 252, 290, 28);
    place(app.sc_win_start.handle, px + 305, 248, 80, 30);
    place(app.sc_win_end.handle, px + 428, 248, 80, 30);
    for (i, cb) in app.sc_days.iter().enumerate() {
        place(cb.handle, px + 100 + (i as i32) * 96, 294, 90, 28);
    }
    place(app.sc_save_btn.handle, px, 348, 175, 40);
    // Page 4
    place(app.sa_ac_chk.handle, px, 20, 560, 28);
    place(app.sa_idle_chk.handle, px, 56, 560, 28);
    place(app.sa_cpu_chk.handle, px, 102, 230, 28);
    place(app.sa_cpu_input.handle, px + 235, 98, 80, 30);
    place(app.sa_mem_input.handle, px + 235, 144, 100, 30);
    place(app.sa_save_btn.handle, px, 280, 175, 40);
    // Page 5
    place(app.po_include.handle, px, 46, cw, 112);
    place(app.po_exclude.handle, px, 204, cw, 162);
    place(app.po_msstore_chk.handle, px, 384, 620, 28);
    place(app.po_save_btn.handle, px, 426, 175, 40);
    for (idx, x, y, w, h) in extra_label_positions() {
        if let Some(lbl) = app.extra_labels.get(idx) {
            place(lbl.handle, x, y, w, h);
        }
    }
    // Page 6
    place(app.ab_info.handle, px, 20, cw, 195);
    place(app.ab_open_dir_btn.handle, px, 228, 155, 38);
    place(app.ab_pause_1h_btn.handle, px + 166, 228, 185, 38);
    place(app.ab_resume_btn.handle, px + 362, 228, 150, 38);
    place(app.ab_uninstall_btn.handle, px, 282, 200, 40);
}

fn fix_listview_columns(app_rc: &Rc<RefCell<App>>) {
    use windows::Win32::UI::Controls::*;
    use windows::Win32::UI::WindowsAndMessaging::SendMessageW;
    let app = app_rc.borrow();
    let sets: Vec<(nwg::ControlHandle, Vec<i32>)> = vec![
        (app.queue_list.handle, vec![160, 200, 135, 65, 105, 110]),
        (app.hist_list.handle, vec![150, 55, 165, 155, 250]),
    ];
    unsafe {
        for (h, widths) in sets {
            if let nwg::ControlHandle::Hwnd(hv) = h {
                let hwnd = windows::Win32::Foundation::HWND(hv as *mut core::ffi::c_void);
                for (i, w) in widths.iter().enumerate() {
                    let _ = SendMessageW(
                        hwnd,
                        LVM_SETCOLUMNWIDTH,
                        Some(windows::Win32::Foundation::WPARAM(i)),
                        Some(windows::Win32::Foundation::LPARAM(((*w as f64 * 2.0).round() as i32) as isize)),
                    );
                }
            }
        }
    }
}

fn extra_label_positions() -> Vec<(usize, i32, i32, i32, i32)> {
    vec![
        (0, 185, 300, 805, 55),
        (1, 185, 526, 805, 35),
        (2, 185, 20, 85, 28),
        (3, 185, 168, 230, 28),
        (4, 185, 210, 230, 28),
        (5, 577, 252, 30, 28),
        (6, 185, 298, 100, 28),
        (7, 507, 102, 35, 28),
        (8, 185, 148, 230, 28),
        (9, 185, 200, 805, 60),
        (10, 185, 16, 700, 28),
        (11, 185, 174, 700, 28),
    ]
}