use crate::model::{self,
    append_history, paths, wildcard_match, ActivePackage, Config, Control, HistoryEntry, QueueItem,
    SkippedItem, State,
};
use crate::safety;
use crate::winget::{self, Candidate, InstallPlan};
use crate::{scheduler, win};
use chrono::{Duration, Local, Utc};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;

#[derive(Debug, Clone)]
pub struct PackageResult {
    pub id: String,
    pub name: String,
    pub status: String, // success | failed | skipped
    pub reason_code: String,
    pub reason: String,
    pub after_version: String,
    pub exit_code: i32,
    pub duration_secs: u64,
}

impl PackageResult {
    pub fn to_value(&self) -> Value {
        json!({
            "Id": self.id,
            "Name": self.name,
            "Status": self.status,
            "ReasonCode": self.reason_code,
            "Reason": self.reason,
            "AfterVersion": self.after_version,
            "ExitCode": self.exit_code,
            "DurationSeconds": self.duration_secs,
        })
    }
}

pub struct DiscoveryResult {
    pub candidates: Vec<Candidate>,
    pub skipped: Vec<SkippedItem>,
    pub failed_sources: Vec<String>,
    pub enabled_sources: Vec<String>,
}

/// Preview discovery (never modifies queue or installs anything).
pub fn discover(cfg: &Config, admin_mode: bool) -> DiscoveryResult {
    let sources: Vec<String> = cfg
        .winget
        .sources
        .iter()
        .filter(|s| !cfg.winget.excluded_sources.iter().any(|e| e.eq_ignore_ascii_case(s)))
        .cloned()
        .collect();
    let mut candidates = Vec::new();
    let mut failed_sources = Vec::new();
    let enabled_sources = sources.clone();

    let winget_bin = match win::find_winget() {
        Ok(w) => w,
        Err(_) => {
            return DiscoveryResult {
                candidates: vec![],
                skipped: vec![],
                failed_sources: sources,
                enabled_sources,
            }
        }
    };

    for src in &sources {
        let args: Vec<String> = vec![
            "upgrade",
            "--source",
            src,
            "--output-locale",
            "en-US",
            "--disable-interactivity",
            "--accept-source-agreements",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        match win::run_process(&winget_bin, &args, 180, &[]) {
            Ok(out) => {
                if !src.eq_ignore_ascii_case("msstore")
                    && out.code != 0
                    && !winget::is_no_updates_output(&out.stdout)
                    && !winget::is_no_updates_output(&out.stderr)
                {
                    failed_sources.push(src.clone());
                    continue;
                }
                if winget::is_no_updates_output(&out.stdout) {
                    continue;
                }
                let list = winget::parse_upgrade_table(&out.stdout, src);
                candidates.extend(list);
            }
            Err(_) => failed_sources.push(src.clone()),
        }
    }

    let mut skipped = Vec::new();
    let mut keep = Vec::new();
    for cand in candidates {
        // Cheap checks before calling `winget show` (scope via ARP + config)
        let (arp_scope, _, _) = if cand.source == "msstore" {
            ("Unknown".to_string(), String::new(), String::new())
        } else {
            winget::lookup_arp_scope(&cand.id, &cand.name)
        };
        let prelim_scope = if arp_scope != "Unknown" {
            arp_scope
        } else if cand.source == "msstore" {
            "Unknown".into()
        } else {
            // Unknown until show; do not skip scope_unknown yet (scope may come from manifest)
            "Unknown".into()
        };
        // Filter arm-only ID suffix early (e.g. .arm64) to avoid false redistributable matches
        if cand.id.to_ascii_lowercase().ends_with(".arm64") && !winget::host_is_arm64() {
            skipped.push(SkippedItem {
                id: cand.id,
                name: cand.name,
                reason_code: "arch_mismatch".into(),
            });
            continue;
        }
        if let Some(code) = winget::policy_skip_reason(
            &cand.id,
            &cand.name,
            &cand.source,
            &prelim_scope,
            admin_mode,
            cfg,
        ) {
            skipped.push(SkippedItem {
                id: cand.id,
                name: cand.name,
                reason_code: code,
            });
            continue;
        }
        keep.push((cand, prelim_scope));
    }

    let mut eligible = Vec::new();
    for (cand, prelim_scope) in keep {
        let plan = winget::inspect_install_plan(&cand, cfg);
        let scope_val = if plan.scope != "Unknown" {
            plan.scope.clone()
        } else {
            prelim_scope
        };
        let reason = winget::policy_skip_reason(
            &cand.id,
            &cand.name,
            &cand.source,
            &scope_val,
            admin_mode,
            cfg,
        )
        .or_else(|| {
            if !plan.silent_safe {
                Some(if plan.reason_code.is_empty() {
                    "untrusted_installer".into()
                } else {
                    plan.reason_code.clone()
                })
            } else {
                None
            }
        });
        if let Some(code) = reason {
            skipped.push(SkippedItem {
                id: cand.id.clone(),
                name: cand.name.clone(),
                reason_code: code,
            });
        } else {
            let mut c = cand.clone();
            c.scope = scope_val;
            let sc = c.scope.clone(); eligible.push((c, sc));
        }
    }

    DiscoveryResult {
        candidates: eligible.into_iter().map(|(c, _)| c).collect(),
        skipped,
        failed_sources,
        enabled_sources,
    }
}

fn migrate_legacy_install_if_needed() {
    // One-time cleanup of legacy marker files that locked background updates
    let root = paths().root.clone();
    for marker in ["monitor.suspended", "admin-repair-required.txt", "admin_repair.pending"] {
        let p = root.join(marker);
        if p.exists() {
            let _ = std::fs::remove_file(&p);
            model::log("INFO", "legacy_marker_removed", &format!("清理旧版遗留标记 {marker}"));
        }
    }
    // Also remove old ProgramData legacy suspend marker if present and current user can access
    let pd_marker = PathBuf::from(r"C:\ProgramData\SilentUpdate\monitor.suspended");
    if pd_marker.exists() {
        let _ = std::fs::remove_file(&pd_marker);
    }
}

fn reconcile_queue_with_discovery(st: &mut State, disc: &DiscoveryResult, cfg: &Config) {
    let today = Local::now().format("%Y-%m-%d").to_string();
    for item in &mut st.queue {
        if item.attempt_date.as_deref() != Some(today.as_str()) {
            item.attempts_today = 0;
            item.attempt_date = Some(today.clone());
        }
    }
    // Map existing by lowercase id
    let mut idx_map: HashMap<String, usize> = HashMap::new();
    for (i, item) in st.queue.iter().enumerate() {
        idx_map.entry(item.id.to_ascii_lowercase()).or_insert(i);
    }
    for cand in &disc.candidates {
        let key = cand.id.to_ascii_lowercase();
        if let Some(&i) = idx_map.get(&key) {
            let item = &mut st.queue[i];
            // Update target version; if new target, reset retry backoff
            if !item.to_version.eq_ignore_ascii_case(&cand.available) {
                item.to_version = cand.available.clone();
                item.status = "pending".into();
                item.attempts_today = 0;
                item.next_eligible_utc = Some(Utc::now());
            }
            item.name = cand.name.clone();
            item.from_version = cand.version.clone();
            item.source = cand.source.clone();
            if cand.scope != "Unknown" {
                item.scope = cand.scope.clone();
            }
        } else {
            st.queue.push(QueueItem {
                id: cand.id.clone(),
                name: cand.name.clone(),
                source: cand.source.clone(),
                from_version: cand.version.clone(),
                to_version: cand.available.clone(),
                scope: cand.scope.clone(),
                installer_types: vec![],
                status: "pending".into(),
                attempts_today: 0,
                attempt_date: Some(today.clone()),
                total_attempts: 0,
                next_eligible_utc: Some(Utc::now()),
                last_exit_code: None,
                last_error_code: None,
                last_error_text: None,
                reason_code: None,
            });
        }
    }
    // Remove queue items whose update is no longer offered (already up to date)
    // Only when discovery was complete (no failed sources)
    if disc.failed_sources.is_empty() && disc.enabled_sources.len() == cfg.winget.sources.len() {
        let offered: HashSet<String> = disc
            .candidates
            .iter()
            .map(|c| c.id.to_ascii_lowercase())
            .collect();
        let skipped_ids: HashSet<String> = disc
            .skipped
            .iter()
            .map(|s| s.id.to_ascii_lowercase())
            .collect();
        st.queue.retain(|item| {
            let k = item.id.to_ascii_lowercase();
            // Keep failed items so user can inspect/retry, unless policy skipped it
            let offered_or_failed = offered.contains(&k) || item.status == "failed";
            offered_or_failed && !skipped_ids.contains(&k)
        });
    }
}

pub fn update_status_summary() -> Value {
    let rt = scheduler::evaluate_runtime();
    let ctrl = Control::load();
    let st = State::load();
    let snap = safety::take_snapshot(&rt.config);
    let reasons = if ctrl.is_paused() {
        vec!["paused".to_string()]
    } else if !rt.enabled {
        vec!["task_disabled".to_string()]
    } else {
        let mut r = safety::evaluate(&rt.config, &snap, true);
        if !rt.config.in_window() {
            r.push("outside_window".into());
        }
        r
    };
    let phase = if st.active_package.is_some() {
        "maintaining"
    } else if ctrl.is_paused() {
        "paused"
    } else if !rt.enabled {
        "stopped"
    } else if !reasons.is_empty() {
        "waiting_for_idle"
    } else {
        "idle"
    };
    json!({
        "Version": env!("CARGO_PKG_VERSION"),
        "Phase": phase,
        "TaskExists": rt.task.exists,
        "TaskEnabled": rt.task.enabled,
        "AdminMode": rt.admin_mode,
        "Paused": ctrl.is_paused(),
        "PauseUntilUtc": ctrl.pause_until_utc,
        "QueueCount": st.queue.len(),
        "FailedCount": st.queue.iter().filter(|q| q.status == "failed").count(),
        "ActivePackage": st.active_package,
        "LastDiscoveryUtc": st.last_discovery_utc,
        "LastMaintenanceUtc": st.last_maintenance_utc,
        "LastOutcome": st.last_outcome,
        "SafetyReasons": reasons,
        "IdleSeconds": snap.idle_seconds,
        "CpuPercent": snap.cpu_percent,
        "MemoryAvailableMB": snap.memory_mb,
        "AcPower": snap.ac_power,
        "ConfigPath": paths().config(),
        "LogPath": paths().log_file(),
    })
}

pub fn pause(minutes: Option<u32>) -> Result<(), String> {
    let mut ctrl = Control::load();
    ctrl.manual_paused = true;
    ctrl.pause_until_utc = minutes.map(|m| Utc::now() + Duration::minutes(m.clamp(1, 10080) as i64));
    ctrl.pause_reason = Some("用户手动暂停".into());
    ctrl.stop_requested = false;
    ctrl.save()?;
    model::log("INFO", "pause_requested", "用户请求暂停自动维护");
    Ok(())
}

pub fn resume() -> Result<(), String> {
    let mut ctrl = Control::load();
    ctrl.manual_paused = false;
    ctrl.pause_until_utc = None;
    ctrl.pause_reason = None;
    ctrl.stop_requested = false;
    ctrl.save()?;
    model::log("INFO", "resume_requested", "用户请求恢复自动维护");
    Ok(())
}

pub fn check_json() -> Value {
    let cfg = Config::load().unwrap_or_default();
    let rt = scheduler::evaluate_runtime();
    let disc = discover(&cfg, rt.admin_mode);
    let items: Vec<Value> = disc
        .candidates
        .iter()
        .map(|c| {
            json!({
                "Id": c.id, "Name": c.name, "Source": c.source,
                "Version": c.version, "Available": c.available, "Scope": c.scope,
            })
        })
        .collect();
    let skipped: Vec<Value> = disc
        .skipped
        .iter()
        .map(|s| {
            json!({
                "Id": s.id, "Name": s.name, "ReasonCode": s.reason_code,
                "Reason": crate::i18n::reason_text(&s.reason_code),
            })
        })
        .collect();
    json!({
        "Success": disc.failed_sources.len() < disc.enabled_sources.len() || disc.enabled_sources.is_empty(),
        "Items": items,
        "Skipped": skipped,
        "PartialDiscovery": !disc.failed_sources.is_empty() && disc.failed_sources.len() < disc.enabled_sources.len(),
        "FailedSources": disc.failed_sources,
    })
}

pub struct MaintenanceOptions {
    pub manual: bool,
    pub ids: Vec<String>,
}

pub fn run_maintenance(opts: MaintenanceOptions) -> Value {
    migrate_legacy_install_if_needed();
    let (mutex_opt, _proc_lock) = win::maintenance_mutex();
    if mutex_opt.is_none() {
        return maintenance_outcome("busy", false, vec![], vec![], vec![], vec![], 0, false, 0);
    }

    let mut cfg = Config::load().unwrap_or_default();
    let mut ctrl = Control::load();
    if ctrl.stop_requested {
        ctrl.stop_requested = false;
        let _ = ctrl.save();
    }
    let rt = scheduler::evaluate_runtime();
    let admin_mode = rt.admin_mode;
    cfg.elevation.enabled = admin_mode;
    let mut st = State::load();
    // Clear stale active_package from killed process
    if let Some(ref ap) = st.active_package {
        let alive = ap
            .pid
            .map(|pid| win::list_processes().iter().any(|p| p.pid == pid))
            .unwrap_or(false);
        if !alive {
            st.active_package = None;
        }
    }

    if !opts.manual {
        if ctrl.is_paused() {
            st.phase = "paused".into();
            let _ = st.save();
            return maintenance_outcome("paused", false, vec![], vec![], vec![], vec![], 0, false, 0);
        }
        if !rt.task.enabled || !rt.task.exists {
            st.phase = "stopped".into();
            let _ = st.save();
            return maintenance_outcome("paused", false, vec![], vec![], vec![], vec![], 0, false, 0);
        }
        if !cfg.in_window() {
            st.phase = "waiting_for_idle".into();
            st.last_reasons = vec!["outside_window".into()];
            let _ = st.save();
            return maintenance_outcome("blocked", false, vec![], vec![], vec!["outside_window".into()], vec![], 0, false, 0);
        }
    }

    // Discover if queue empty, or discovery stale (> 60 min for manual, > interval*4 for auto), or ids requested
    let now = Utc::now();
    let stale_threshold = if opts.manual {
        Duration::minutes(60)
    } else {
        Duration::minutes((cfg.monitor.task_repeat_minutes as i64).max(30))
    };
    let need_discovery = !opts.ids.is_empty()
        || st.queue.is_empty()
        || st
            .last_discovery_utc
            .map(|t| now - t >= stale_threshold)
            .unwrap_or(true);

    let mut disc_partial = false;
    let mut disc_failed_sources: Vec<String> = Vec::new();
    if need_discovery {
        model::log("INFO", "discovery_started", "开始检查可升级软件");
        let disc = discover(&cfg, admin_mode);
        st.last_skipped = disc.skipped.clone();
        st.partial_discovery = !disc.failed_sources.is_empty()
            && disc.failed_sources.len() < disc.enabled_sources.len();
        st.failed_sources = disc.failed_sources.clone();
        disc_partial = st.partial_discovery;
        disc_failed_sources = st.failed_sources.clone();
        if disc.failed_sources.len() == disc.enabled_sources.len() && !disc.enabled_sources.is_empty() {
            st.last_outcome = Some("discovery_failed".into());
            let _ = st.save();
            model::log("WARN", "discovery_failed", "WinGet 更新源检查失败");
            return maintenance_outcome("discovery_failed", false, vec![], vec![], vec!["discovery_failed".into()], vec![], 0, false, 0);
        }
        reconcile_queue_with_discovery(&mut st, &disc, &cfg);
        st.last_discovery_utc = Some(Utc::now());
        let _ = st.save();
        model::log(
            "INFO",
            "discovery_complete",
            &format!("发现 {} 个可更新软件，{} 个按规则跳过", disc.candidates.len(), disc.skipped.len()),
        );
    }

    // Build target list
    let mut targets: Vec<QueueItem> = Vec::new();
    let mut pre_skipped: Vec<PackageResult> = Vec::new();
    if !opts.ids.is_empty() {
        let mut seen = HashSet::new();
        for raw_id in &opts.ids {
            let id = raw_id.trim();
            if !seen.insert(id.to_ascii_lowercase()) {
                continue;
            }
            if let Some(item) = st.queue.iter().find(|q| q.id.eq_ignore_ascii_case(id)) {
                targets.push(item.clone());
            } else {
                // Look up in winget discovery even if not in queue yet
                let mut found: Option<Candidate> = None;
                let winget_bin = win::find_winget().ok();
                if let Some(wb) = &winget_bin {
                    for src in &cfg.winget.sources {
                        let args: Vec<String> = vec![
                            "upgrade", "--id", id, "--exact", "--source", src,
                            "--output-locale", "en-US", "--disable-interactivity",
                            "--accept-source-agreements",
                        ]
                        .into_iter()
                        .map(String::from)
                        .collect();
                        if let Ok(o) = win::run_process(wb, &args, 60, &[]) {
                            let mut cs = winget::parse_upgrade_table(&o.stdout, src);
                            cs.retain(|c| c.id.eq_ignore_ascii_case(id));
                            if let Some(c) = cs.into_iter().next() {
                                found = Some(c);
                                break;
                            }
                        }
                    }
                }
                match found {
                    Some(c) => targets.push(QueueItem {
                        id: c.id,
                        name: c.name,
                        source: c.source,
                        from_version: c.version,
                        to_version: c.available,
                        scope: c.scope,
                        installer_types: vec![],
                        status: "pending".into(),
                        attempts_today: 0,
                        attempt_date: None,
                        total_attempts: 0,
                        next_eligible_utc: Some(Utc::now()),
                        last_exit_code: None,
                        last_error_code: None,
                        last_error_text: None,
                        reason_code: None,
                    }),
                    None => pre_skipped.push(PackageResult {
                        id: id.to_string(),
                        name: id.to_string(),
                        status: "skipped".into(),
                        reason_code: "unknown_id".into(),
                        reason: "未在 WinGet 发现该软件的可更新版本，或该 ID 不存在".into(),
                        after_version: String::new(),
                        exit_code: 0,
                        duration_secs: 0,
                    }),
                }
            }
        }
    } else {
        for item in &st.queue {
            let eligible_status = item.status == "pending" || (opts.manual && item.status == "failed");
            if !eligible_status {
                continue;
            }
            if !opts.manual {
                let retry_ok = item
                    .next_eligible_utc
                    .map(|t| t <= now)
                    .unwrap_or(true)
                    && item.attempts_today < cfg.schedule.retry.max_attempts_per_day.max(1);
                if !retry_ok {
                    continue;
                }
            }
            targets.push(item.clone());
        }
    }

    if targets.is_empty() && pre_skipped.is_empty() {
        st.phase = "waiting_for_idle".into();
        st.last_outcome = Some("no_work".into());
        let _ = st.save();
        return maintenance_outcome("no_work", true, vec![], vec![], vec![], vec![], 0, false, 0);
    }

    // Safety check before starting first install
    let snap = safety::take_snapshot(&cfg);
    let reasons = safety::evaluate(&cfg, &snap, !opts.manual);
    if !reasons.is_empty() {
        st.phase = "blocked".into();
        st.last_reasons = reasons.clone();
        let _ = st.save();
        model::log(
            "INFO",
            "maintenance_paused",
            &format!("安全检查未通过：{}", reasons.join(", ")),
        );
        return maintenance_outcome("blocked", false, vec![], vec![], reasons, vec![], targets.len(), false, 0);
    }

    let mut results: Vec<PackageResult> = pre_skipped;
    let mut interrupted_reasons: Vec<String> = Vec::new();
    let trigger = if opts.manual { "manual" } else { "automatic" };
    let mut processed = 0usize;

    for (idx, target) in targets.iter().enumerate() {
        // Check interruption between packages
        if opts.manual {
            let ctrl_now = Control::load();
            if ctrl_now.stop_requested {
                interrupted_reasons.push("stop_requested".into());
                break;
            }
        } else {
            let ctrl_now = Control::load();
            let snap_now = safety::take_snapshot(&cfg);
            let r = safety::evaluate(&cfg, &snap_now, true);
            if ctrl_now.is_paused() || !r.is_empty() {
                interrupted_reasons.push("user_interrupted".into());
                break;
            }
        }
        if !cfg.in_window() && !opts.manual {
            interrupted_reasons.push("outside_window".into());
            break;
        }

        // Refresh plan if not inspected in discovery (e.g. specified by ID or already in queue)
        let cand = Candidate {
            id: target.id.clone(),
            name: target.name.clone(),
            source: target.source.clone(),
            version: target.from_version.clone(),
            available: target.to_version.clone(),
            scope: target.scope.clone(),
        };
        let plan = winget::inspect_install_plan(&cand, &cfg);
        if plan.reason_code == "arch_mismatch" {
            results.push(skipped_pkg(&cand, "arch_mismatch", "安装包架构与本机系统不匹配"));
            continue;
        }
        let scope = if plan.scope != "Unknown" { &plan.scope } else { &target.scope };
        if let Some(code) = winget::policy_skip_reason(
            &cand.id,
            &cand.name,
            &cand.source,
            scope,
            admin_mode,
            &cfg,
        ) {
            let msg = crate::i18n::reason_text(&code);
            results.push(skipped_pkg(&cand, &code, &msg));
            continue;
        }
        if !plan.silent_safe {
            let code = if plan.reason_code.is_empty() {
                "untrusted_installer"
            } else {
                &plan.reason_code
            };
            let msg = crate::i18n::reason_text(code);
            results.push(skipped_pkg(&cand, code, &msg));
            continue;
        }

        // Downgrade guard
        if let Some(std::cmp::Ordering::Greater) = winget::compare_versions(&cand.version, &cand.available) {
            results.push(skipped_pkg(&cand, "downgrade_blocked", "目标版本低于已安装版本，已拒绝降级"));
            continue;
        }

        processed += 1;
        st.phase = "maintaining".into();
        st.active_package = Some(ActivePackage {
            id: cand.id.clone(),
            name: cand.name.clone(),
            from_version: cand.version.clone(),
            to_version: cand.available.clone(),
            started_at_utc: Utc::now(),
            pid: None,
        });
        let _ = st.save();
        model::log(
            "INFO",
            "package_start",
            &format!("开始更新 {} ({} -> {})", cand.id, cand.version, cand.available),
        );

        let start = std::time::Instant::now();
        let mut res = execute_package(&cand, &plan, &cfg, admin_mode, trigger, start.elapsed());
        res.duration_secs = start.elapsed().as_secs();
        st.active_package = None;

        // Update queue entry
        if let Some(q) = st.queue.iter_mut().find(|q| q.id.eq_ignore_ascii_case(&cand.id)) {
            q.total_attempts += 1;
            q.attempts_today += 1;
            q.attempt_date = Some(Local::now().format("%Y-%m-%d").to_string());
            q.last_exit_code = Some(res.exit_code);
            q.last_error_code = if res.status == "success" { None } else { Some(res.reason_code.clone()) };
            q.last_error_text = if res.status == "success" { None } else { Some(res.reason.clone()) };
            match res.status.as_str() {
                "success" => {
                    q.status = "done".into();
                    q.next_eligible_utc = None;
                }
                "skipped" => {
                    q.status = "skipped".into();
                    q.reason_code = Some(res.reason_code.clone());
                }
                _ => {
                    q.status = "failed".into();
                    let base = cfg.schedule.retry.base_delay_minutes.max(10);
                    let mult = 1u64 << q.attempts_today.min(6);
                    let delay = (base as u64 * mult).min(cfg.schedule.retry.max_delay_minutes as u64);
                    q.next_eligible_utc = Some(Utc::now() + Duration::minutes(delay as i64));
                }
            }
        } else if res.status == "failed" {
            // Keep failed requested package visible in queue for retry
            st.queue.push(QueueItem {
                id: cand.id.clone(),
                name: cand.name.clone(),
                source: cand.source.clone(),
                from_version: cand.version.clone(),
                to_version: cand.available.clone(),
                scope: scope.clone(),
                installer_types: plan.installer_types.clone(),
                status: "failed".into(),
                attempts_today: 1,
                attempt_date: Some(Local::now().format("%Y-%m-%d").to_string()),
                total_attempts: 1,
                next_eligible_utc: Some(Utc::now() + Duration::minutes(180)),
                last_exit_code: Some(res.exit_code),
                last_error_code: Some(res.reason_code.clone()),
                last_error_text: Some(res.reason.clone()),
                reason_code: None,
            });
        }
        st.last_maintenance_utc = Some(Utc::now());
        let _ = st.save();

        // Drop done items from pending queue on success
        st.queue.retain(|q| !(q.id.eq_ignore_ascii_case(&cand.id) && res.status == "success"));
        let _ = st.save();

        if res.status == "failed" {
            model::log("WARN", "package_failed", &format!("{} 更新失败：{}", cand.id, res.reason));
        } else if res.status == "success" {
            model::log("INFO", "package_success", &format!("{} 已更新至 {}", cand.id, res.after_version));
        }

        results.push(res);

        // Timeout of winget child -> stop remaining batch to avoid stuck installer chain
        let timeout_happened = results.last().map(|r| r.reason_code == "package_timeout").unwrap_or(false);
        if timeout_happened {
            interrupted_reasons.push("package_timeout".into());
            break;
        }
        if idx + 1 >= targets.len() {
            break;
        }
    }

    let succeeded = results.iter().filter(|r| r.status == "success").count();
    let failed = results.iter().filter(|r| r.status == "failed").count();
    let skipped = results.iter().filter(|r| r.status == "skipped").count();
    let pending_remaining = st.queue.iter().filter(|q| q.status == "pending" || q.status == "failed").count();

    let (outcome, success) = if !interrupted_reasons.is_empty() && processed > succeeded {
        ("interrupted", false)
    } else if failed > 0 && succeeded > 0 {
        ("partial_success", false)
    } else if failed > 0 {
        ("failed", false)
    } else if succeeded > 0 {
        ("completed", true)
    } else if skipped > 0 {
        ("no_work", true)
    } else {
        ("no_work", true)
    };

    st.phase = "waiting_for_idle".into();
    st.last_maintenance_utc = Some(Utc::now());
    st.last_outcome = Some(outcome.to_string());
    st.last_reasons = interrupted_reasons.clone();
    let _ = st.save();

    model::log(
        "INFO",
        "maintenance_complete",
        &format!("维护结束：成功 {}，失败 {}，跳过 {}", succeeded, failed, skipped),
    );

    maintenance_outcome(
        outcome,
        success,
        results,
        pre_skipped_ids(opts_ids_from(&targets)),
        interrupted_reasons,
        disc_failed_sources,
        pending_remaining,
        disc_partial,
        skipped,
    )
}

fn opts_ids_from(t: &[QueueItem]) -> Vec<String> {
    t.iter().map(|x| x.id.clone()).collect()
}

fn pre_skipped_ids(ids: Vec<String>) -> Vec<String> {
    ids
}

fn skipped_pkg(c: &Candidate, code: &str, msg: &str) -> PackageResult {
    PackageResult {
        id: c.id.clone(),
        name: c.name.clone(),
        status: "skipped".into(),
        reason_code: code.to_string(),
        reason: msg.to_string(),
        after_version: String::new(),
        exit_code: 0,
        duration_secs: 0,
    }
}

fn maintenance_outcome(
    outcome: &str,
    success: bool,
    results: Vec<PackageResult>,
    selected: Vec<String>,
    reasons: Vec<String>,
    failed_sources: Vec<String>,
    pending: usize,
    partial_disc: bool,
    skipped_count: usize,
) -> Value {
    let vals: Vec<Value> = results.iter().map(PackageResult::to_value).collect();
    let skipped: Vec<Value> = results
        .iter()
        .filter(|r| r.status == "skipped")
        .map(PackageResult::to_value)
        .collect();
    json!({
        "Success": success,
        "Outcome": outcome,
        "Results": vals,
        "Skipped": skipped,
        "SelectedIds": selected,
        "Reasons": reasons,
        "PartialDiscovery": partial_disc,
        "FailedSources": failed_sources,
        "SucceededCount": results.iter().filter(|r| r.status == "success").count(),
        "FailedCount": results.iter().filter(|r| r.status == "failed").count(),
        "SkippedCount": skipped_count,
        "PendingCount": pending,
    })
}

fn execute_package(
    cand: &Candidate,
    plan: &InstallPlan,
    cfg: &Config,
    admin_mode: bool,
    trigger: &str,
    _elapsed: std::time::Duration,
) -> PackageResult {
    let winget_bin = match win::find_winget() {
        Ok(w) => w,
        Err(e) => {
            return failed_pkg(cand, -1, "winget_missing", &e, 0);
        }
    };
    let args = winget::build_upgrade_args(cand, plan, admin_mode);
    let timeout_secs = (cfg.monitor.package_timeout_minutes.clamp(5, 180) as u64) * 60;
    let out = match win::run_process(&winget_bin, &args, timeout_secs, &[("SILENTUPDATE_UTF8", "1")]) {
        Ok(o) => o,
        Err(e) => return failed_pkg(cand, -1, "spawn_failed", &e, 0),
    };
    let dur = 0u64; // caller computes duration
    // Persist full raw transaction log for debugging
    let tx_dir = paths().logs_dir().join("transactions");
    let _ = std::fs::create_dir_all(&tx_dir);
    let stamp = Local::now().format("%Y%m%d-%H%M%S").to_string();
    let tx_path = tx_dir.join(format!("{stamp}-{}.log", cand.id.replace(['/', '\\'], "_")));
    let _ = std::fs::write(
        &tx_path,
        format!(
            "Command: {} {:?}\nExitCode: {}\n\n=== STDOUT ===\n{}\n=== STDERR ===\n{}\n",
            winget_bin.display(),
            args,
            out.code,
            out.stdout,
            out.stderr
        ),
    );

    if out.timed_out {
        let p = failed_pkg(cand, -2, "package_timeout", "安装超过设定的单包超时时间，已终止安装进程树", dur);
        record_history(cand, &p, trigger);
        return p;
    }

    // Verify installed version via `winget list`
    let after = winget::query_installed_version(&cand.id, &cand.source);
    let after_str = after.clone().unwrap_or_default();
    let mut status_ok = false;
    let mut code = String::new();
    let mut msg = String::new();

    if let Some(ref a) = after {
        match winget::compare_versions(a, &cand.available) {
            Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal) => {
                status_ok = true;
            }
            Some(std::cmp::Ordering::Less) => {
                // Check stale ARP evidence via file version in InstallLocation
                if has_stale_arp_evidence(&cand.id, &cand.name, &cand.available) {
                    status_ok = true;
                    msg = "安装文件版本已达到目标（系统卸载列表版本号未刷新）".into();
                } else if let Some(std::cmp::Ordering::Less) = winget::compare_versions(a, &cand.version) {
                    code = "version_downgrade".into();
                    msg = format!("安装后版本 {a} 低于更新前版本 {}", cand.version);
                } else {
                    code = "version_mismatch".into();
                    msg = format!("安装后版本 {a} 仍低于目标版本 {}", cand.available);
                }
            }
            None => {
                // Non-semver version string equal?
                if a.eq_ignore_ascii_case(&cand.available) {
                    status_ok = true;
                } else {
                    status_ok = out.code == 0 && !winget::is_no_updates_output(&out.stderr);
                    if !status_ok {
                        code = "version_unparseable".into();
                        msg = format!("版本号无法比较：{a}");
                    }
                }
            }
        }
    } else {
        // Could not query version: if exit code 0 and target file version matches, accept; otherwise unverified
        if has_stale_arp_evidence(&cand.id, &cand.name, &cand.available) {
            status_ok = true;
        } else if out.code == 0 {
            code = "version_unverified".into();
            msg = "安装器返回成功，但无法读取安装后的版本号以确认结果".into();
        }
    }

    if !status_ok {
        if code.is_empty() {
            if out.code == 0 {
                code = "version_not_changed".into();
                msg = "安装器返回成功，但版本号未发生变化".into();
            } else {
                let filtered = winget::filter_license_noise(&format!("{}\n{}", out.stdout, out.stderr));
                let is_noapp = winget::is_no_updates_output(&filtered);
                if is_noapp {
                    // Non-zero "no applicable update" is treated as skipped
                    let p = PackageResult {
                        id: cand.id.clone(),
                        name: cand.name.clone(),
                        status: "skipped".into(),
                        reason_code: "no_applicable_update".into(),
                        reason: "当前环境没有适用于此软件的新安装包（可能被安装器或系统策略限制）".into(),
                        after_version: after_str.clone(),
                        exit_code: out.code,
                        duration_secs: dur,
                    };
                    record_history(cand, &p, trigger);
                    return p;
                }
                code = if out.code == -1 { "exit_-1".into() } else { format!("exit_{}", out.code) };
                let summary = summarize_error(&filtered);
                msg = if summary.is_empty() {
                    format!("WinGet 返回非零退出码 {}（详情见事务日志）", out.code)
                } else {
                    summary
                };
            }
        }
        let p = failed_pkg(cand, out.code, &code, &msg, dur);
        record_history(cand, &p, trigger);
        return p;
    }

    let final_msg = if msg.is_empty() {
        format!("已更新至 {}", after_str)
    } else {
        msg
    };
    let p = PackageResult {
        id: cand.id.clone(),
        name: cand.name.clone(),
        status: "success".into(),
        reason_code: "updated".into(),
        reason: final_msg,
        after_version: after_str,
        exit_code: out.code,
        duration_secs: dur,
    };
    record_history(cand, &p, trigger);
    p
}

fn summarize_error(text: &str) -> String {
    let lines: Vec<&str> = text
        .lines()
        .map(|l| l.trim())
        .filter(|l| {
            !l.is_empty()
                && !l.starts_with("The following")
                && !l.starts_with("Name ")
                && !l.starts_with("---")
                && !l.starts_with("Command:")
                && !winget::is_license_notice(l)
        })
        .collect();
    // Prefer last meaningful error line
    lines
        .iter()
        .rev()
        .take(3)
        .map(|s| s.to_string())
        .collect::<Vec<_>>()
        .into_iter()
        .rev()
        .collect::<Vec<_>>()
        .join(" | ")
        .chars()
        .take(500)
        .collect()
}

fn has_stale_arp_evidence(id: &str, name: &str, target: &str) -> bool {
    let (_scope, _ver, loc) = winget::lookup_arp_scope(id, name);
    if loc.is_empty() {
        return false;
    }
    let p = PathBuf::from(loc.trim_matches('"'));
    if !p.exists() {
        return false;
    }
    // Collect candidate exe files and check highest file version >= target
    let mut files: Vec<PathBuf> = Vec::new();
    if p.is_file() {
        files.push(p.clone());
    } else if let Ok(rd) = std::fs::read_dir(&p) {
        for e in rd.flatten() {
            let path = e.path();
            if path.extension().map(|x| x.eq_ignore_ascii_case("exe")).unwrap_or(false) {
                files.push(path);
            }
        }
        // Check one level of subdirs too
        if files.is_empty() {
            for e in std::fs::read_dir(&p).into_iter().flatten().flatten() {
                let sub = e.path();
                if sub.is_dir() {
                    if let Ok(rd2) = std::fs::read_dir(&sub) {
                        for e2 in rd2.flatten() {
                            let f = e2.path();
                            if f.extension().map(|x| x.eq_ignore_ascii_case("exe")).unwrap_or(false) {
                                files.push(f);
                            }
                        }
                    }
                }
            }
        }
    }
    let _ = id;
    files.iter().any(|f| {
        file_version(f)
            .and_then(|fv| winget::compare_versions(&fv, target))
            .map(|ord| ord != std::cmp::Ordering::Less)
            .unwrap_or(false)
    })
}

fn file_version(path: &std::path::Path) -> Option<String> {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::Storage::FileSystem::{
        GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW, VS_FIXEDFILEINFO,
    };
    let w: Vec<u16> = path.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
    unsafe {
        let mut handle = 0u32;
        let size = GetFileVersionInfoSizeW(PCWSTR(w.as_ptr()), Some(&mut handle));
        if size == 0 {
            return None;
        }
        let mut buf = vec![0u8; size as usize];
        if GetFileVersionInfoW(PCWSTR(w.as_ptr()), None, size, buf.as_mut_ptr() as *mut _).is_err() {
            return None;
        }
        let mut info_ptr: *mut core::ffi::c_void = std::ptr::null_mut();
        let mut info_len = 0u32;
        let ok = VerQueryValueW(
            buf.as_ptr() as *const _,
            windows::core::w!("\\"),
            &mut info_ptr,
            &mut info_len,
        );
        if !ok.as_bool() || info_ptr.is_null() {
            return None;
        }
        let info = &*(info_ptr as *const VS_FIXEDFILEINFO);
        let major = (info.dwFileVersionMS >> 16) & 0xFFFF;
        let minor = info.dwFileVersionMS & 0xFFFF;
        let build = (info.dwFileVersionLS >> 16) & 0xFFFF;
        let rev = info.dwFileVersionLS & 0xFFFF;
        Some(format!("{major}.{minor}.{build}.{rev}"))
    }
}

fn record_history(cand: &Candidate, r: &PackageResult, trigger: &str) {
    append_history(&HistoryEntry {
        timestamp_utc: Utc::now(),
        trigger: trigger.to_string(),
        package_id: r.id.clone(),
        name: if cand.name.is_empty() { r.name.clone() } else { cand.name.clone() },
        source: cand.source.clone(),
        from_version: cand.version.clone(),
        to_version: cand.available.clone(),
        after_version: r.after_version.clone(),
        status: r.status.clone(),
        reason_code: r.reason_code.clone(),
        reason: r.reason.clone(),
        exit_code: Some(r.exit_code),
        duration_seconds: r.duration_secs,
    });
}

fn failed_pkg(cand: &Candidate, code: i32, reason_code: &str, msg: &str, dur: u64) -> PackageResult {
    PackageResult {
        id: cand.id.clone(),
        name: cand.name.clone(),
        status: "failed".into(),
        reason_code: reason_code.to_string(),
        reason: msg.to_string(),
        after_version: String::new(),
        exit_code: code,
        duration_secs: dur,
    }
}
