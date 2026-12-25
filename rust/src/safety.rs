use crate::model::Config;
use crate::win::{self, ProcInfo};
use std::collections::HashSet;

#[derive(Debug, Clone)]
pub struct SafetySnapshot {
    pub idle_seconds: u64,
    pub ac_power: bool,
    pub cpu_percent: f64,
    pub memory_mb: u64,
    pub disk_percent: f64,
    pub compute_procs: Vec<String>,
    pub transfer_procs: Vec<String>,
    pub conflicts: Vec<String>,
}

pub fn is_own_descendant(pid: u32, procs: &[ProcInfo]) -> bool {
    let self_pid = std::process::id();
    let map: std::collections::HashMap<u32, u32> = procs.iter().map(|p| (p.pid, p.ppid)).collect();
    let mut cur = pid;
    for _ in 0..16 {
        if cur == self_pid {
            return true;
        }
        match map.get(&cur) {
            Some(&pp) if pp != 0 && pp != cur => cur = pp,
            _ => break,
        }
    }
    false
}

fn msiexec_is_active_install(cmd: &str) -> bool {
    // Idle Windows Installer service runs `msiexec /V` (server) or `/Embedding` (COM). Not an install!
    let re = regex::Regex::new(r"(?i)(^|\s)/(i|package|x|uninstall|f[a-z]*|update|p|a|jm)(\s|$|:)").unwrap();
    re.is_match(cmd)
}

pub fn detect_conflicts(procs: &[ProcInfo], cfg: &Config) -> Vec<String> {
    if !cfg.safety.conflicts.enabled {
        return Vec::new();
    }
    let conflict_names: HashSet<String> = cfg
        .safety
        .conflicts
        .process_names
        .iter()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty() && s != "wuauserv" && s != "msiserver")
        .collect();

    let mut found = Vec::new();
    for p in procs {
        if is_own_descendant(p.pid, procs) {
            continue;
        }
        if p.name == "msiexec" {
            // Only active installation switches count, never idle service `/V` or COM `/Embedding`
            if msiexec_is_active_install(&p.cmdline) {
                found.push(format!("process:msiexec({})", p.pid));
            }
            continue;
        }
        if conflict_names.contains(&p.name) {
            found.push(format!("process:{}", p.name));
        }
        // winget.exe started by someone else (not our child)
        if p.name == "winget" && !is_own_descendant(p.pid, procs) {
            found.push(format!("winget:{}", p.pid));
        }
    }
    found.sort();
    found.dedup();
    found
}

fn match_name_list(procs: &[ProcInfo], names: &[String]) -> Vec<String> {
    let set: HashSet<String> = names.iter().map(|s| s.trim().to_ascii_lowercase()).collect();
    let mut out = Vec::new();
    for p in procs {
        if set.contains(&p.name) {
            out.push(p.name.clone());
        }
    }
    out.sort();
    out.dedup();
    out
}

pub fn take_snapshot(cfg: &Config) -> SafetySnapshot {
    let procs = win::snapshot_processes_with_cmd();
    let compute = if cfg.safety.compute.enabled {
        match_name_list(&procs, &cfg.safety.compute.process_names)
    } else {
        vec![]
    };
    let transfer = if cfg.safety.transfer.enabled {
        match_name_list(&procs, &cfg.safety.transfer.process_names)
    } else {
        vec![]
    };
    let conflicts = detect_conflicts(&procs, cfg);
    SafetySnapshot {
        idle_seconds: win::idle_seconds(),
        ac_power: win::on_ac_power(),
        cpu_percent: win::cpu_usage_percent(),
        memory_mb: win::memory_available_mb(),
        disk_percent: win::disk_active_percent(),
        compute_procs: compute,
        transfer_procs: transfer,
        conflicts,
    }
}

/// Evaluate safety rules. For manual runs: skip idle & window checks, still respect resource & conflict safety.
pub fn evaluate(cfg: &Config, snap: &SafetySnapshot, require_idle: bool) -> Vec<String> {
    let mut reasons = Vec::new();
    if require_idle && cfg.safety.require_idle {
        let threshold = (cfg.monitor.idle_threshold_minutes as u64) * 60;
        if snap.idle_seconds < threshold {
            reasons.push("user_active".to_string());
        }
    }
    if cfg.safety.require_ac_power && !snap.ac_power {
        reasons.push("on_battery".to_string());
    }
    if cfg.safety.cpu.enabled && snap.cpu_percent >= cfg.safety.cpu.threshold_percent {
        reasons.push("cpu_high".to_string());
    }
    if cfg.safety.memory.enabled && snap.memory_mb < cfg.safety.memory.minimum_available_mb {
        reasons.push("low_memory".to_string());
    }
    if cfg.safety.disk.enabled && snap.disk_percent >= cfg.safety.disk.threshold_percent {
        reasons.push("disk_high".to_string());
    }
    if !snap.compute_procs.is_empty() {
        reasons.push("compute_process".to_string());
    }
    if !snap.transfer_procs.is_empty() {
        reasons.push("file_transfer".to_string());
    }
    if !snap.conflicts.is_empty() {
        reasons.push("installer_conflict".to_string());
    }
    reasons
}

pub fn reason_label(code: &str) -> String {
    match code {
        "user_active" => "用户正在使用电脑（未满足连续空闲时间）".into(),
        "on_battery" => "未接通电源（正在使用电池）".into(),
        "cpu_high" => "CPU 占用偏高".into(),
        "low_memory" => "可用内存不足".into(),
        "disk_high" => "磁盘占用偏高".into(),
        "compute_process" => "检测到计算任务进程正在运行".into(),
        "file_transfer" => "检测到文件传输任务正在运行".into(),
        "installer_conflict" => "检测到其他安装程序正在运行".into(),
        "outside_window" => "当前不在设定的维护时段内".into(),
        "paused" => "自动更新已暂停".into(),
        _ => crate::i18n::reason_text(code),
    }
}
