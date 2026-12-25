use chrono::{DateTime, Datelike, Local, Timelike, Utc};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppPaths {
    pub root: PathBuf,
    pub local_root: PathBuf,
}

impl Default for AppPaths {
    fn default() -> Self {
        Self::for_root(None)
    }
}

impl AppPaths {
    pub fn for_root(custom: Option<PathBuf>) -> Self {
        let local_base = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("C:\\Users\\Default\\AppData\\Local"));
        let root = custom.unwrap_or_else(|| local_base.join("SilentUpdate"));
        Self {
            local_root: root.clone(),
            root,
        }
    }

    pub fn config(&self) -> PathBuf {
        self.root.join("config.json")
    }
    pub fn state(&self) -> PathBuf {
        self.root.join("state.json")
    }
    pub fn control(&self) -> PathBuf {
        self.root.join("control.json")
    }
    pub fn history(&self) -> PathBuf {
        self.root.join("history.json")
    }
    pub fn install(&self) -> PathBuf {
        self.root.join("install.json")
    }
    pub fn trusted(&self) -> PathBuf {
        self.root.join("trusted.json")
    }
    pub fn tray(&self) -> PathBuf {
        self.root.join("tray.json")
    }
    pub fn logs_dir(&self) -> PathBuf {
        self.root.join("logs")
    }
    pub fn log_file(&self) -> PathBuf {
        self.logs_dir().join("silentupdate.log")
    }
    pub fn lock_file(&self) -> PathBuf {
        self.root.join(".maintenance.lock")
    }

    pub fn ensure_dirs(&self) -> std::io::Result<()> {
        fs::create_dir_all(&self.root)?;
        fs::create_dir_all(self.logs_dir())?;
        Ok(())
    }
}

pub fn paths() -> &'static AppPaths {
    static P: OnceLock<AppPaths> = OnceLock::new();
    P.get_or_init(|| {
        if let Ok(v) = std::env::var("SILENTUPDATE_ROOT") {
            if !v.trim().is_empty() {
                return AppPaths::for_root(Some(PathBuf::from(v)));
            }
        }
        AppPaths::for_root(None)
    })
}

// -------------------- Config --------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct MonitorCfg {
    pub idle_threshold_minutes: u32,
    pub task_repeat_minutes: u32,
    pub package_timeout_minutes: u32,
}

impl Default for MonitorCfg {
    fn default() -> Self {
        Self {
            idle_threshold_minutes: 30,
            task_repeat_minutes: 15,
            package_timeout_minutes: 45,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ThresholdCfg {
    pub enabled: bool,
    pub threshold_percent: f64,
}

impl Default for ThresholdCfg {
    fn default() -> Self {
        Self {
            enabled: true,
            threshold_percent: 80.0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct MemoryCfg {
    pub enabled: bool,
    pub minimum_available_mb: u64,
}

impl Default for MemoryCfg {
    fn default() -> Self {
        Self {
            enabled: true,
            minimum_available_mb: 2048,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct NameListCfg {
    pub enabled: bool,
    pub process_names: Vec<String>,
}

impl Default for NameListCfg {
    fn default() -> Self {
        Self {
            enabled: true,
            process_names: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct NetworkCfg {
    pub enabled: bool,
}

impl Default for NetworkCfg {
    fn default() -> Self {
        Self { enabled: true }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct SafetyCfg {
    pub require_ac_power: bool,
    pub require_idle: bool,
    pub cpu: ThresholdCfg,
    pub memory: MemoryCfg,
    pub disk: ThresholdCfg,
    pub network: NetworkCfg,
    pub compute: NameListCfg,
    pub transfer: NameListCfg,
    pub conflicts: NameListCfg,
}

impl Default for SafetyCfg {
    fn default() -> Self {
        Self {
            require_ac_power: true,
            require_idle: true,
            cpu: ThresholdCfg {
                enabled: true,
                threshold_percent: 80.0,
            },
            memory: MemoryCfg::default(),
            disk: ThresholdCfg {
                enabled: true,
                threshold_percent: 80.0,
            },
            network: NetworkCfg::default(),
            compute: NameListCfg {
                enabled: true,
                process_names: vec![
                    "vasp", "vasp_std", "vasp_gam", "vasp_ncl", "lammps", "lmp", "g16", "g09",
                    "orca", "cp2k", "pw.x", "cp.x",
                ]
                .into_iter()
                .map(String::from)
                .collect(),
            },
            transfer: NameListCfg {
                enabled: true,
                process_names: vec![
                    "robocopy", "xcopy", "teracopy", "fastcopy", "rclone", "7z", "7zfm",
                    "winscp", "filezilla", "syncthing",
                ]
                .into_iter()
                .map(String::from)
                .collect(),
            },
            // Note: idle services like wuauserv/msiserver are NOT conflicts. Only active install processes.
            conflicts: NameListCfg {
                enabled: true,
                process_names: vec![
                    "msiexec",
                    "trustedinstaller",
                    "tiworker",
                    "officec2rclient",
                    "installshield",
                    "isbew64",
                ]
                .into_iter()
                .map(String::from)
                .collect(),
            },
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct WingetCfg {
    pub sources: Vec<String>,
    pub excluded_sources: Vec<String>,
    pub skip_unknown_scope: bool,
    pub allowed_silent_installer_types: Vec<String>,
    pub include_ids: Vec<String>,
    pub exclude_ids: Vec<String>,
    pub exclude_name_patterns: Vec<String>,
}

impl Default for WingetCfg {
    fn default() -> Self {
        Self {
            sources: vec!["winget".into()],
            excluded_sources: vec![],
            skip_unknown_scope: true,
            // exe is NOT globally allowed; users can trust specific package IDs explicitly.
            allowed_silent_installer_types: vec![
                "msi", "wix", "burn", "inno", "nullsoft", "nsis", "msix", "msixbundle", "appx",
                "portable",
            ]
            .into_iter()
            .map(String::from)
            .collect(),
            include_ids: vec![],
            exclude_ids: vec![
                "Microsoft.VCRedist.*".into(),
                "Microsoft.DotNet.*".into(),
                "Microsoft.WindowsAppRuntime.*".into(),
                "Microsoft.EdgeWebView2Runtime".into(),
                "Microsoft.EdgeUpdate".into(),
                "Microsoft.WindowsUpdate.*".into(),
                "*Driver*".into(),
                "*Firmware*".into(),
            ],
            exclude_name_patterns: vec![
                "(?i)\\b(driver|firmware|redistributable|system component|webview2 runtime)\\b".into(),
            ],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct WindowCfg {
    pub enabled: bool,
    pub start: String,
    pub end: String,
    pub days: Vec<u32>,
}

impl Default for WindowCfg {
    fn default() -> Self {
        Self {
            enabled: false,
            start: "22:00".into(),
            end: "07:00".into(),
            days: vec![1, 2, 3, 4, 5, 6, 0],
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct RetryCfg {
    pub max_attempts_per_day: u32,
    pub base_delay_minutes: u32,
    pub max_delay_minutes: u32,
}

impl Default for RetryCfg {
    fn default() -> Self {
        Self {
            max_attempts_per_day: 3,
            base_delay_minutes: 180,
            max_delay_minutes: 1440,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ScheduleCfg {
    pub window: WindowCfg,
    pub retry: RetryCfg,
}

impl Default for ScheduleCfg {
    fn default() -> Self {
        Self {
            window: WindowCfg::default(),
            retry: RetryCfg::default(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct ElevationCfg {
    pub enabled: bool,
}

impl Default for ElevationCfg {
    fn default() -> Self {
        Self { enabled: false }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct Config {
    #[serde(flatten)]
    pub extra: serde_json::Map<String, Value>,
    pub monitor: MonitorCfg,
    pub safety: SafetyCfg,
    pub winget: WingetCfg,
    pub schedule: ScheduleCfg,
    pub elevation: ElevationCfg,
}

// Convert snake_case in serde to match existing camelCase config.json keys cleanly
// We implement custom (de)serialization via serde_json Value merge so keys stay camelCase.
impl Config {
    pub fn load() -> Result<Self, String> {
        Self::load_from(&paths().config())
    }

    pub fn load_from(path: &Path) -> Result<Self, String> {
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(path).map_err(|e| format!("无法读取配置：{e}"))?;
        let v: Value =
            serde_json::from_str(&raw).map_err(|e| format!("config.json 格式错误：{e}"))?;
        Self::from_value(v)
    }

    pub fn from_value(v: Value) -> Result<Self, String> {
        // Translate legacy camelCase to snake_case where needed by reading explicit fields
        let mut cfg = Config::default();
        if let Some(m) = v.get("monitor").and_then(Value::as_object) {
            if let Some(n) = m.get("idleThresholdMinutes").and_then(Value::as_u64) {
                cfg.monitor.idle_threshold_minutes = n as u32;
            }
            if let Some(n) = m.get("taskRepeatMinutes").and_then(Value::as_u64) {
                cfg.monitor.task_repeat_minutes = n as u32;
            }
            if let Some(n) = m.get("packageTimeoutMinutes").and_then(Value::as_u64) {
                cfg.monitor.package_timeout_minutes = n as u32;
            } else if let Some(n) = v
                .get("winget")
                .and_then(|w| w.get("packageTimeoutMinutes"))
                .and_then(Value::as_u64)
            {
                cfg.monitor.package_timeout_minutes = n as u32;
            }
        }
        if let Some(s) = v.get("safety").and_then(Value::as_object) {
            if let Some(b) = s.get("requireAcPower").and_then(Value::as_bool) {
                cfg.safety.require_ac_power = b;
            }
            if let Some(b) = s.get("requireIdle").and_then(Value::as_bool) {
                cfg.safety.require_idle = b;
            }
            for (key, th) in [
                ("cpu", &mut cfg.safety.cpu),
                ("disk", &mut cfg.safety.disk),
            ] {
                if let Some(o) = s.get(key).and_then(Value::as_object) {
                    if let Some(b) = o.get("enabled").and_then(Value::as_bool) {
                        th.enabled = b;
                    }
                    if let Some(f) = o.get("thresholdPercent").and_then(Value::as_f64) {
                        th.threshold_percent = f;
                    }
                }
            }
            if let Some(o) = s.get("memory").and_then(Value::as_object) {
                if let Some(b) = o.get("enabled").and_then(Value::as_bool) {
                    cfg.safety.memory.enabled = b;
                }
                if let Some(n) = o.get("minimumAvailableMB").and_then(Value::as_u64) {
                    cfg.safety.memory.minimum_available_mb = n;
                }
            }
            if let Some(o) = s.get("network").and_then(Value::as_object) {
                if let Some(b) = o.get("enabled").and_then(Value::as_bool) {
                    cfg.safety.network.enabled = b;
                }
            }
            for (key, nl) in [
                ("compute", &mut cfg.safety.compute),
                ("transfer", &mut cfg.safety.transfer),
                ("conflicts", &mut cfg.safety.conflicts),
            ] {
                if let Some(o) = s.get(key).and_then(Value::as_object) {
                    if let Some(b) = o.get("enabled").and_then(Value::as_bool) {
                        nl.enabled = b;
                    }
                    if let Some(arr) = o.get("processNames").and_then(Value::as_array) {
                        nl.process_names = arr
                            .iter()
                            .filter_map(|x| x.as_str().map(String::from))
                            .collect();
                    }
                }
            }
            // Preserve defaults unless explicitly configured
            if s.get("conflicts")
                .and_then(|c| c.get("processNames"))
                .and_then(Value::as_array)
                .is_some()
            {
                // If legacy config still lists msiexec/msiserver/wuauserv, sanitize to active installer names only
                cfg.safety.conflicts.process_names.retain(|n| {
                    !matches!(
                        n.to_ascii_lowercase().as_str(),
                        "wuauserv" | "msiserver" | "wuauclt" | "mousocoreworker" | "usoshared" | "setup"
                    )
                });
            }
        }
        if let Some(w) = v.get("winget").and_then(Value::as_object) {
            for (key, target) in [
                ("sources", &mut cfg.winget.sources),
                ("excludedSources", &mut cfg.winget.excluded_sources),
                (
                    "allowedSilentInstallerTypes",
                    &mut cfg.winget.allowed_silent_installer_types,
                ),
                ("includeIds", &mut cfg.winget.include_ids),
                ("excludeIds", &mut cfg.winget.exclude_ids),
                ("excludeNamePatterns", &mut cfg.winget.exclude_name_patterns),
            ] {
                if let Some(arr) = w.get(key).and_then(Value::as_array) {
                    *target = arr
                        .iter()
                        .filter_map(|x| x.as_str().map(String::from))
                        .collect();
                }
            }
            if let Some(b) = w.get("skipUnknownScope").and_then(Value::as_bool) {
                cfg.winget.skip_unknown_scope = b;
            }
        }
        if let Some(sc) = v.get("schedule").and_then(Value::as_object) {
            if let Some(w) = sc.get("window").and_then(Value::as_object) {
                if let Some(b) = w.get("enabled").and_then(Value::as_bool) {
                    cfg.schedule.window.enabled = b;
                }
                if let Some(s) = w.get("start").and_then(Value::as_str) {
                    cfg.schedule.window.start = s.to_string();
                }
                if let Some(s) = w.get("end").and_then(Value::as_str) {
                    cfg.schedule.window.end = s.to_string();
                }
                if let Some(arr) = w.get("days").and_then(Value::as_array) {
                    cfg.schedule.window.days =
                        arr.iter().filter_map(|x| x.as_u64().map(|n| n as u32)).collect();
                }
            }
            if let Some(r) = sc.get("retry").and_then(Value::as_object) {
                if let Some(n) = r.get("maxAttemptsPerDay").and_then(Value::as_u64) {
                    cfg.schedule.retry.max_attempts_per_day = n as u32;
                }
                if let Some(n) = r.get("baseDelayMinutes").and_then(Value::as_u64) {
                    cfg.schedule.retry.base_delay_minutes = n as u32;
                }
                if let Some(n) = r.get("maxDelayMinutes").and_then(Value::as_u64) {
                    cfg.schedule.retry.max_delay_minutes = n as u32;
                }
            }
        }
        if let Some(e) = v.get("elevation").and_then(Value::as_object) {
            if let Some(b) = e.get("enabled").and_then(Value::as_bool) {
                cfg.elevation.enabled = b;
            }
        }
        cfg.extra = v.as_object().cloned().unwrap_or_default();
        Ok(cfg)
    }

    pub fn to_value(&self) -> Value {
        serde_json::json!({
            "schemaVersion": 1,
            "monitor": {
                "idleThresholdMinutes": self.monitor.idle_threshold_minutes,
                "taskRepeatMinutes": self.monitor.task_repeat_minutes,
                "packageTimeoutMinutes": self.monitor.package_timeout_minutes,
            },
            "safety": {
                "requireAcPower": self.safety.require_ac_power,
                "requireIdle": self.safety.require_idle,
                "cpu": { "enabled": self.safety.cpu.enabled, "thresholdPercent": self.safety.cpu.threshold_percent },
                "memory": { "enabled": self.safety.memory.enabled, "minimumAvailableMB": self.safety.memory.minimum_available_mb },
                "disk": { "enabled": self.safety.disk.enabled, "thresholdPercent": self.safety.disk.threshold_percent },
                "network": { "enabled": self.safety.network.enabled },
                "compute": { "enabled": self.safety.compute.enabled, "processNames": self.safety.compute.process_names },
                "transfer": { "enabled": self.safety.transfer.enabled, "processNames": self.safety.transfer.process_names },
                "conflicts": { "enabled": self.safety.conflicts.enabled, "processNames": self.safety.conflicts.process_names },
            },
            "winget": {
                "sources": self.winget.sources,
                "excludedSources": self.winget.excluded_sources,
                "skipUnknownScope": self.winget.skip_unknown_scope,
                "allowedSilentInstallerTypes": self.winget.allowed_silent_installer_types,
                "includeIds": self.winget.include_ids,
                "excludeIds": self.winget.exclude_ids,
                "excludeNamePatterns": self.winget.exclude_name_patterns,
            },
            "schedule": {
                "window": {
                    "enabled": self.schedule.window.enabled,
                    "start": self.schedule.window.start,
                    "end": self.schedule.window.end,
                    "days": self.schedule.window.days,
                },
                "retry": {
                    "maxAttemptsPerDay": self.schedule.retry.max_attempts_per_day,
                    "baseDelayMinutes": self.schedule.retry.base_delay_minutes,
                    "maxDelayMinutes": self.schedule.retry.max_delay_minutes,
                }
            },
            "elevation": { "enabled": self.elevation.enabled },
        })
    }

    pub fn save(&self) -> Result<(), String> {
        write_json_atomic(&paths().config(), &self.to_value())
    }

    /// Pause / enable logic separated:
    /// - `elevation.enabled` controls task runLevel (and is mirrored by Task Scheduler itself).
    /// - Auto maintenance enabled = task enabled. Pause is ONLY in control.json.
    pub fn in_window_at(&self, t: DateTime<Local>) -> bool {
        let w = &self.schedule.window;
        if !w.enabled {
            return true;
        }
        let parse = |s: &str| -> Option<i32> {
            let parts: Vec<&str> = s.split(':').collect();
            if parts.len() != 2 {
                return None;
            }
            let h: i32 = parts[0].parse().ok()?;
            let m: i32 = parts[1].parse().ok()?;
            if (0..24).contains(&h) && (0..60).contains(&m) {
                Some(h * 60 + m)
            } else {
                None
            }
        };
        let (start, end) = match (parse(&w.start), parse(&w.end)) {
            (Some(a), Some(b)) if a != b => (a, b),
            _ => return false,
        };
        let now_min = (t.hour() as i32) * 60 + (t.minute() as i32);
        // chrono weekday: Sunday = 0
        let today = t.weekday().num_days_from_sunday() as i32;
        let allowed = |d: i32| w.days.contains(&(d as u32));
        if start < end {
            now_min >= start && now_min < end && allowed(today)
        } else if now_min >= start {
            allowed(today)
        } else {
            allowed((today + 6) % 7)
        }
    }

    pub fn in_window(&self) -> bool {
        self.in_window_at(Local::now())
    }
}

// -------------------- Control (pause/stop) --------------------

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct Control {
    #[serde(default)]
    pub manual_paused: bool,
    #[serde(default)]
    pub pause_until_utc: Option<DateTime<Utc>>,
    #[serde(default)]
    pub pause_reason: Option<String>,
    #[serde(default)]
    pub stop_requested: bool,
}

impl Control {
    pub fn load() -> Self {
        read_json(&paths().control())
            .ok()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    pub fn save(&self) -> Result<(), String> {
        write_json_atomic(&paths().control(), &serde_json::to_value(self).unwrap())
    }

    pub fn is_paused(&self) -> bool {
        if !self.manual_paused {
            return false;
        }
        match self.pause_until_utc {
            Some(until) => until > Utc::now(),
            None => true,
        }
    }
}

// -------------------- Queue & State --------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QueueItem {
    pub id: String,
    pub name: String,
    pub source: String,
    pub from_version: String,
    pub to_version: String,
    pub scope: String,
    pub installer_types: Vec<String>,
    pub status: String,
    pub attempts_today: u32,
    pub attempt_date: Option<String>,
    pub total_attempts: u32,
    pub next_eligible_utc: Option<DateTime<Utc>>,
    pub last_exit_code: Option<i32>,
    pub last_error_code: Option<String>,
    pub last_error_text: Option<String>,
    pub reason_code: Option<String>,
}

impl QueueItem {
    pub fn pending(id: &str) -> bool {
        !id.is_empty()
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct ActivePackage {
    pub id: String,
    pub name: String,
    pub from_version: String,
    pub to_version: String,
    pub started_at_utc: DateTime<Utc>,
    pub pid: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct State {
    #[serde(default)]
    pub phase: String,
    #[serde(default)]
    pub queue: Vec<QueueItem>,
    #[serde(default)]
    pub active_package: Option<ActivePackage>,
    #[serde(default)]
    pub last_discovery_utc: Option<DateTime<Utc>>,
    #[serde(default)]
    pub last_maintenance_utc: Option<DateTime<Utc>>,
    #[serde(default)]
    pub last_outcome: Option<String>,
    #[serde(default)]
    pub last_reasons: Vec<String>,
    #[serde(default)]
    pub last_skipped: Vec<SkippedItem>,
    #[serde(default)]
    pub partial_discovery: bool,
    #[serde(default)]
    pub failed_sources: Vec<String>,
}

impl State {
    pub fn load() -> Self {
        let path = paths().state();
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(v) = serde_json::from_str::<Value>(&raw) {
                return Self::from_value(&v);
            }
        }
        Self {
            phase: "waiting_for_idle".into(),
            ..Default::default()
        }
    }

    pub fn from_value(v: &Value) -> Self {
        let mut st = State {
            phase: v
                .get("phase")
                .and_then(Value::as_str)
                .unwrap_or("waiting_for_idle")
                .to_string(),
            last_discovery_utc: v
                .get("lastDiscoveryAtUtc")
                .or_else(|| v.get("last_discovery_utc"))
                .and_then(Value::as_str)
                .and_then(|s| s.parse().ok()),
            last_maintenance_utc: v
                .get("lastMaintenanceAtUtc")
                .or_else(|| v.get("last_maintenance_utc"))
                .and_then(Value::as_str)
                .and_then(|s| s.parse().ok()),
            last_outcome: v
                .get("lastOutcome")
                .or_else(|| v.get("last_outcome"))
                .and_then(Value::as_str)
                .map(String::from),
            ..Default::default()
        };
        if let Some(q) = v.get("queue").and_then(Value::as_array) {
            for item in q {
                let s = |k1: &str, k2: &str| -> String {
                    item.get(k1)
                        .or_else(|| item.get(k2))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string()
                };
                st.queue.push(QueueItem {
                    id: s("Id", "id"),
                    name: s("Name", "name"),
                    source: s("Source", "source"),
                    from_version: s("FromVersion", "from_version"),
                    to_version: s("ToVersion", "to_version"),
                    scope: s("Scope", "scope"),
                    installer_types: item
                        .get("InstallerTypes")
                        .or_else(|| item.get("installer_types"))
                        .and_then(Value::as_array)
                        .map(|a| {
                            a.iter()
                                .filter_map(|x| x.as_str().map(String::from))
                                .collect()
                        })
                        .unwrap_or_default(),
                    status: s("Status", "status"),
                    attempts_today: item
                        .get("AttemptsToday")
                        .or_else(|| item.get("attempts_today"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0) as u32,
                    attempt_date: item
                        .get("AttemptDate")
                        .or_else(|| item.get("attempt_date"))
                        .and_then(Value::as_str)
                        .map(String::from),
                    total_attempts: item
                        .get("TotalAttempts")
                        .or_else(|| item.get("total_attempts"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0) as u32,
                    next_eligible_utc: item
                        .get("NextEligibleAtUtc")
                        .or_else(|| item.get("next_eligible_utc"))
                        .and_then(Value::as_str)
                        .and_then(|s| s.parse().ok()),
                    last_exit_code: item
                        .get("LastExitCode")
                        .or_else(|| item.get("last_exit_code"))
                        .and_then(Value::as_i64)
                        .map(|n| n as i32),
                    last_error_code: item
                        .get("LastErrorCode")
                        .or_else(|| item.get("last_error_code"))
                        .and_then(Value::as_str)
                        .map(String::from),
                    last_error_text: item
                        .get("LastErrorText")
                        .or_else(|| item.get("last_error_text"))
                        .and_then(Value::as_str)
                        .map(String::from),
                    reason_code: None,
                });
            }
        }
        if let Some(sk) = v.get("lastSkipped").and_then(Value::as_array) {
            for item in sk {
                st.last_skipped.push(SkippedItem {
                    id: item
                        .get("Id")
                        .or_else(|| item.get("id"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    name: item
                        .get("Name")
                        .or_else(|| item.get("name"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                    reason_code: item
                        .get("ReasonCode")
                        .or_else(|| item.get("reason_code"))
                        .and_then(Value::as_str)
                        .unwrap_or("")
                        .to_string(),
                });
            }
        }
        if let Some(p) = v.get("activePackage").and_then(|a| a.as_object()) {
            st.active_package = Some(ActivePackage {
                id: p.get("id").and_then(Value::as_str).unwrap_or("").to_string(),
                name: p
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                from_version: p
                    .get("from_version")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                to_version: p
                    .get("to_version")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                started_at_utc: Utc::now(),
                pid: p.get("pid").and_then(Value::as_u64).map(|n| n as u32),
            });
        }
        st
    }

    pub fn save(&self) -> Result<(), String> {
        let q: Vec<Value> = self
            .queue
            .iter()
            .map(|i| {
                serde_json::json!({
                    "Id": i.id, "Name": i.name, "Source": i.source,
                    "FromVersion": i.from_version, "ToVersion": i.to_version,
                    "Scope": i.scope, "InstallerTypes": i.installer_types,
                    "Status": i.status, "AttemptsToday": i.attempts_today,
                    "AttemptDate": i.attempt_date, "TotalAttempts": i.total_attempts,
                    "NextEligibleAtUtc": i.next_eligible_utc,
                    "LastExitCode": i.last_exit_code, "LastErrorCode": i.last_error_code,
                    "LastErrorText": i.last_error_text,
                })
            })
            .collect();
        let skipped: Vec<Value> = self
            .last_skipped
            .iter()
            .map(|s| serde_json::json!({"Id": s.id, "Name": s.name, "ReasonCode": s.reason_code}))
            .collect();
        let active = match &self.active_package {
            Some(a) => serde_json::json!({"id": a.id, "name": a.name, "from_version": a.from_version, "to_version": a.to_version, "pid": a.pid, "started_at": a.started_at_utc}),
            None => Value::Null,
        };
        write_json_atomic(
            &paths().state(),
            &serde_json::json!({
                "schemaVersion": 1,
                "phase": self.phase,
                "queue": q,
                "activePackage": active,
                "lastDiscoveryAtUtc": self.last_discovery_utc,
                "lastMaintenanceAtUtc": self.last_maintenance_utc,
                "lastOutcome": self.last_outcome,
                "lastReasons": self.last_reasons,
                "lastSkipped": skipped,
                "partialDiscovery": self.partial_discovery,
                "failedSources": self.failed_sources,
            }),
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SkippedItem {
    pub id: String,
    pub name: String,
    pub reason_code: String,
}

// -------------------- History & Logs --------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HistoryEntry {
    pub timestamp_utc: DateTime<Utc>,
    pub trigger: String,
    pub package_id: String,
    pub name: String,
    pub source: String,
    pub from_version: String,
    pub to_version: String,
    pub after_version: String,
    pub status: String,
    pub reason_code: String,
    pub reason: String,
    pub exit_code: Option<i32>,
    pub duration_seconds: u64,
}

impl HistoryEntry {
    pub fn to_value(&self) -> Value {
        serde_json::json!({
            "TimestampUtc": self.timestamp_utc,
            "Trigger": self.trigger,
            "PackageId": self.package_id,
            "Name": self.name,
            "Source": self.source,
            "FromVersion": self.from_version,
            "ToVersion": self.to_version,
            "AfterVersion": self.after_version,
            "Status": self.status,
            "ReasonCode": self.reason_code,
            "Reason": self.reason,
            "ExitCode": self.exit_code,
            "DurationSeconds": self.duration_seconds,
        })
    }

    pub fn from_value(v: &Value) -> Self {
        let s = |k: &str| v.get(k).and_then(Value::as_str).unwrap_or("").to_string();
        HistoryEntry {
            timestamp_utc: v
                .get("TimestampUtc")
                .and_then(Value::as_str)
                .and_then(|x| x.parse().ok())
                .unwrap_or_else(Utc::now),
            trigger: s("Trigger"),
            package_id: s("PackageId"),
            name: s("Name"),
            source: s("Source"),
            from_version: s("FromVersion"),
            to_version: s("ToVersion"),
            after_version: s("AfterVersion"),
            status: s("Status"),
            reason_code: s("ReasonCode"),
            reason: s("Reason"),
            exit_code: v.get("ExitCode").and_then(Value::as_i64).map(|n| n as i32),
            duration_seconds: v.get("DurationSeconds").and_then(Value::as_u64).unwrap_or(0),
        }
    }
}

static HISTORY_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

pub fn append_history(entry: &HistoryEntry) {
    let _guard = HISTORY_LOCK.get_or_init(|| Mutex::new(())).lock().ok();
    let path = paths().history();
    let mut entries: Vec<HistoryEntry> = if path.exists() {
        fs::read_to_string(&path)
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .and_then(|v| serde_json::from_value::<Vec<Value>>(v).ok())
            .map(|arr| arr.iter().map(HistoryEntry::from_value).collect())
            .unwrap_or_default()
    } else {
        Vec::new()
    };
    entries.push(entry.clone());
    if entries.len() > 1000 {
        let cut = entries.len() - 1000;
        entries.drain(0..cut);
    }
    let vals: Vec<Value> = entries.iter().map(HistoryEntry::to_value).collect();
    let _ = write_json_atomic(&path, &serde_json::to_value(vals).unwrap());
}

pub fn load_history() -> Vec<HistoryEntry> {
    fs::read_to_string(paths().history())
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<Value>>(&s).ok())
        .map(|arr| arr.iter().map(HistoryEntry::from_value).collect())
        .unwrap_or_default()
}

pub fn log(level: &str, event: &str, message: &str) {
    let _ = paths().ensure_dirs();
    let file_path = paths().log_file();
    if let Ok(meta) = fs::metadata(&file_path) {
        if meta.len() > 2 * 1024 * 1024 {
            let p1 = paths().logs_dir().join("silentupdate.log.1");
            let _ = fs::rename(&file_path, p1);
        }
    }
    let clean = message.replace(['\r', '\n'], " ");
    let line = format!(
        "{} [{}] [{}] {}\r\n",
        Local::now().format("%Y-%m-%d %H:%M:%S %z"),
        level,
        event,
        clean
    );
    if let Ok(mut f) = fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&file_path)
    {
        let _ = f.write_all(line.as_bytes());
    }
}

pub fn read_log_tail(n: usize) -> Vec<String> {
    fs::read_to_string(paths().log_file())
        .map(|s| {
            let mut lines: Vec<String> =
                s.lines().map(|l| l.trim_end_matches('\r').to_string()).collect();
            if lines.len() > n {
                lines = lines.split_off(lines.len() - n);
            }
            lines
        })
        .unwrap_or_default()
}

// -------------------- Tray preferences (autostart EXE & runLevel mirror) --------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TrayPrefs {
    pub auto_start: bool,
}

impl Default for TrayPrefs {
    fn default() -> Self {
        Self { auto_start: true }
    }
}

impl TrayPrefs {
    pub fn load() -> Self {
        let local = crate::win::tray_prefs_path();
        read_json(&local)
            .ok()
            .and_then(|v| {
                v.get("autoStart")
                    .and_then(Value::as_bool)
                    .map(|b| TrayPrefs { auto_start: b })
            })
            .unwrap_or_default()
    }
    pub fn save(&self) {
        let local = crate::win::tray_prefs_path();
        if let Some(parent) = local.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let _ = write_json_atomic(
            &local,
            &serde_json::json!({"schemaVersion": 1, "autoStart": self.auto_start}),
        );
    }
}

// -------------------- User-trusted package IDs (replaces hardcoded hash whitelist) --------------------

pub fn load_trusted_ids() -> Vec<String> {
    fs::read_to_string(paths().trusted())
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<String>>(&s).ok())
        .unwrap_or_default()
}

pub fn set_trusted_ids(ids: &[String]) -> Result<(), String> {
    let mut sorted = ids.to_vec();
    sorted.sort_by_key(|s| s.to_ascii_lowercase());
    sorted.dedup_by(|a, b| a.eq_ignore_ascii_case(b));
    write_json_atomic(&paths().trusted(), &serde_json::to_value(sorted).unwrap())
}

// -------------------- File helpers --------------------

pub fn read_json(path: &Path) -> Result<Value, String> {
    let raw = fs::read_to_string(path).map_err(|e| e.to_string())?;
    serde_json::from_str(&raw).map_err(|e| e.to_string())
}

pub fn write_json_atomic(path: &Path, value: &Value) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension(format!("tmp.{}", std::process::id()));
    let text = serde_json::to_string_pretty(value).map_err(|e| e.to_string())?;
    fs::write(&tmp, text).map_err(|e| e.to_string())?;
    fs::rename(&tmp, path).or_else(|_| {
        fs::remove_file(path).ok();
        fs::rename(&tmp, path)
    }).map_err(|e| e.to_string())
}

pub fn wildcard_match(pattern: &str, text: &str) -> bool {
    let regex_str = format!(
        "^{}$",
        regex::escape(pattern).replace(r"\*", ".*")
    );
    regex::RegexBuilder::new(&regex_str)
        .case_insensitive(true)
        .build()
        .map(|r| r.is_match(text))
        .unwrap_or(false)
}
