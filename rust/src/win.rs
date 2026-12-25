use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub const TASK_NAME: &str = "SilentUpdate-Monitor";
pub const SHOW_EVENT_NAME: &str = r"Local\SilentUpdate.ShowWindow.v3";
pub const EXIT_EVENT_NAME: &str = r"Local\SilentUpdate.ExitTray.v3";

fn wide(s: &str) -> Vec<u16> {
    OsStr::new(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

pub fn tray_prefs_path() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("C:\\Users\\Default\\AppData\\Local"));
    base.join("SilentUpdate").join("tray.json")
}

pub fn admin_runtime_dir() -> PathBuf {
    let base = std::env::var_os("ProgramData")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("C:\\ProgramData"));
    base.join("SilentUpdate")
}

pub fn admin_exe_path() -> PathBuf {
    admin_runtime_dir().join("SilentUpdate.exe")
}

pub fn stable_exe_path() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("C:\\Users\\Default\\AppData\\Local"));
    base.join("Programs")
        .join("SilentUpdate")
        .join("SilentUpdate.exe")
}

pub fn current_exe() -> PathBuf {
    std::env::current_exe().unwrap_or_else(|_| stable_exe_path())
}

// -------------------- Named kernel objects --------------------

pub struct GlobalMutex(#[allow(dead_code)] windows::Win32::Foundation::HANDLE);

impl GlobalMutex {
    pub fn try_acquire(name: &str) -> Option<Self> {
        use windows::core::PCWSTR;
        use windows::Win32::Foundation::{GetLastError, ERROR_ALREADY_EXISTS};
        use windows::Win32::System::Threading::CreateMutexW;
        unsafe {
            let w = wide(name);
            let h = CreateMutexW(None, true, PCWSTR(w.as_ptr())).ok()?;
            if GetLastError() == ERROR_ALREADY_EXISTS {
                let _ = windows::Win32::Foundation::CloseHandle(h);
                return None;
            }
            Some(GlobalMutex(h))
        }
    }
}

impl Drop for GlobalMutex {
    fn drop(&mut self) {
        use windows::Win32::System::Threading::ReleaseMutex;
        unsafe {
            let _ = ReleaseMutex(self.0);
            let _ = windows::Win32::Foundation::CloseHandle(self.0);
        }
    }
}

pub fn signal_event(name: &str) {
    use windows::core::PCWSTR;
    use windows::Win32::System::Threading::{CreateEventW, SetEvent};
    unsafe {
        let w = wide(name);
        if let Ok(h) = CreateEventW(None, true, false, PCWSTR(w.as_ptr())) {
            let _ = SetEvent(h);
            let _ = windows::Win32::Foundation::CloseHandle(h);
        }
    }
}

pub fn check_and_reset_event(name: &str) -> bool {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::WAIT_OBJECT_0;
    use windows::Win32::System::Threading::{CreateEventW, ResetEvent, WaitForSingleObject};
    unsafe {
        let w = wide(name);
        if let Ok(h) = CreateEventW(None, true, false, PCWSTR(w.as_ptr())) {
            let signaled = WaitForSingleObject(h, 0) == WAIT_OBJECT_0;
            if signaled {
                let _ = ResetEvent(h);
            }
            let _ = windows::Win32::Foundation::CloseHandle(h);
            return signaled;
        }
    }
    false
}

// -------------------- Privilege / UAC --------------------

pub fn is_elevated() -> bool {
    use windows::Win32::Security::{
        GetTokenInformation, TokenElevation, TokenElevationType, TokenElevationTypeDefault,
        TokenElevationTypeFull, TOKEN_ELEVATION, TOKEN_ELEVATION_TYPE,
    };
    use windows::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    unsafe {
        let mut token = Default::default();
        if OpenProcessToken(GetCurrentProcess(), windows::Win32::Security::TOKEN_QUERY, &mut token).is_err() {
            return false;
        }
        let mut et: TOKEN_ELEVATION_TYPE = TokenElevationTypeDefault;
        let mut sz = 0u32;
        let _ = GetTokenInformation(
            token,
            TokenElevationType,
            Some(&mut et as *mut _ as *mut core::ffi::c_void),
            std::mem::size_of::<TOKEN_ELEVATION_TYPE>() as u32,
            &mut sz,
        );
        if et == TokenElevationTypeFull {
            let _ = windows::Win32::Foundation::CloseHandle(token);
            return true;
        }
        if et != TokenElevationTypeDefault {
            let mut elev = TOKEN_ELEVATION::default();
            let _ = GetTokenInformation(
                token,
                TokenElevation,
                Some(&mut elev as *mut _ as *mut core::ffi::c_void),
                std::mem::size_of::<TOKEN_ELEVATION>() as u32,
                &mut sz,
            );
            let _ = windows::Win32::Foundation::CloseHandle(token);
            return elev.TokenIsElevated != 0;
        }
        let _ = windows::Win32::Foundation::CloseHandle(token);
        false
    }
}

pub fn run_elevated(exe: &Path, args: &str, wait: bool) -> Result<i32, String> {
    use windows::core::PCWSTR;
    use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject};

    let verb = wide("runas");
    let file = wide(&exe.to_string_lossy());
    let params = wide(args);
    unsafe {
        let mut info = SHELLEXECUTEINFOW {
            cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: if wait { SEE_MASK_NOCLOSEPROCESS } else { Default::default() },
            lpVerb: PCWSTR(verb.as_ptr()),
            lpFile: PCWSTR(file.as_ptr()),
            lpParameters: PCWSTR(params.as_ptr()),
            nShow: 1, // SW_SHOWNORMAL (only UAC prompt shows; child has no window)
            ..Default::default()
        };
        ShellExecuteExW(&mut info).map_err(|e| {
            if e.code() == windows::core::HRESULT(0x800704C7u32 as i32) {
                "已取消管理员授权（UAC）。".to_string()
            } else {
                format!("请求管理员授权失败：{e}")
            }
        })?;
        if !wait || info.hProcess.is_invalid() {
            if !info.hProcess.is_invalid() {
                let _ = CloseHandle(info.hProcess);
            }
            return Ok(0);
        }
        // Wait up to 5 minutes for UAC + helper
        let _ = WaitForSingleObject(info.hProcess, 300_000);
        let mut code = 1u32;
        let _ = GetExitCodeProcess(info.hProcess, &mut code);
        let _ = CloseHandle(info.hProcess);
        Ok(code as i32)
    }
}

// -------------------- Task Scheduler COM --------------------

#[derive(Debug, Clone, Default)]
pub struct TaskInfo {
    pub exists: bool,
    pub enabled: bool,
    pub run_level: String, // "Highest" | "Limited" | ""
    pub action_path: String,
    pub action_args: String,
    pub last_result: i32,
}

fn with_task_service<F, T>(f: F) -> Result<T, String>
where
    F: FnOnce(&windows::Win32::System::TaskScheduler::ITaskService) -> windows::core::Result<T>,
{
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_APARTMENTTHREADED,
    };
    use windows::Win32::System::TaskScheduler::{ITaskService, TaskScheduler};
    unsafe {
        let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        let service: ITaskService =
            CoCreateInstance(&TaskScheduler, None, CLSCTX_INPROC_SERVER).map_err(|e| e.to_string())?;
        let missing = missing_variant();
        service
            .Connect(&missing, &missing, &missing, &missing)
            .map_err(|e| e.to_string())?;
        f(&service).map_err(|e| e.to_string())
    }
}

pub fn query_task(name: &str) -> Result<TaskInfo, String> {
    use windows::core::{BSTR, Interface};
    unsafe {
        with_task_service(|svc| {
            let folder = svc.GetFolder(&BSTR::from("\\"))?;
            let task = match folder.GetTask(&BSTR::from(name)) {
                Ok(t) => t,
                Err(_) => return Ok(TaskInfo::default()),
            };
            let def = task.Definition()?;
            let principal = def.Principal()?;
            let mut rl = windows::Win32::System::TaskScheduler::TASK_RUNLEVEL_TYPE(0);
            principal.RunLevel(&mut rl)?;
            let mut run_level = if rl.0 == 1 { "Highest" } else { "Limited" }.to_string();

            let mut action_path = String::new();
            let mut action_args = String::new();
            let actions = def.Actions()?;
            if let Ok(action) = actions.get_Item(1) {
                if let Ok(exec) = action.cast::<windows::Win32::System::TaskScheduler::IExecAction>() {
                    let mut p = BSTR::new();
                    let mut a = BSTR::new();
                    if exec.Path(&mut p).is_ok() {
                        action_path = p.to_string();
                    }
                    if exec.Arguments(&mut a).is_ok() {
                        action_args = a.to_string();
                    }
                }
            }
            Ok(TaskInfo {
                exists: true,
                enabled: task.Enabled().map(|b| b.as_bool()).unwrap_or(false),
                run_level: std::mem::take(&mut run_level),
                action_path,
                action_args,
                last_result: task.LastTaskResult().unwrap_or(0),
            })
        })
    }
}

fn ps_encoded(script: &str) -> String {
    let bytes: Vec<u8> = script.encode_utf16().flat_map(|w| w.to_le_bytes()).collect();
    const CHARS: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(CHARS[((n >> 18) & 63) as usize] as char);
        out.push(CHARS[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 { CHARS[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if chunk.len() > 2 { CHARS[(n & 63) as usize] as char } else { '=' });
    }
    out
}

pub fn register_task(name: &str, exe: &Path, repeat_minutes: u32, elevated_task: bool, enabled: bool) -> Result<(), String> {
    let repeat = repeat_minutes.clamp(5, 720);
    let en = if enabled { "True" } else { "False" };
    let principal_part = if elevated_task {
        "$prin = New-ScheduledTaskPrincipal -LogonType Interactive -RunLevel Highest;"
    } else {
        ""
    };
    let add_prin = if elevated_task {
        "$regParams['Principal'] = $prin;"
    } else {
        ""
    };
    let script = format!(
        "$ErrorActionPreference = 'Stop'; \
         $name = '{}'; \
         $exe = '{}'; \
         $interval = {}; \
         $en = ${}; \
         {} \
         $act = New-ScheduledTaskAction -Execute $exe -Argument '--monitor-once'; \
         $trigLogon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME; \
         $trigTime = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $interval); \
         $set = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero); \
         if (-not $en) {{ $set.Enabled = $false }}; \
         $regParams = @{{ TaskName = $name; Action = $act; Trigger = @($trigLogon, $trigTime); Settings = $set; Force = $true; ErrorAction = 'Stop' }}; \
         {} \
         Register-ScheduledTask @regParams | Out-Null; \
         if ($en) {{ Enable-ScheduledTask -TaskName $name -ErrorAction Stop | Out-Null }} else {{ Disable-ScheduledTask -TaskName $name -ErrorAction Stop | Out-Null }}; \
         $t = Get-ScheduledTask -TaskName $name -ErrorAction Stop; \
         if ([bool]$t.Settings.Enabled -ne $en) {{ throw 'Plan task enabled state mismatch after registration' }}; \
         'OK'",
        name.replace('\'', "''"),
        exe.to_string_lossy().replace('\'', "''"),
        repeat,
        en,
        principal_part,
        add_prin
    );
    let ps = r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe";
    let args = vec![
        "-NoLogo".to_string(),
        "-NoProfile".to_string(),
        "-NonInteractive".to_string(),
        "-ExecutionPolicy".to_string(),
        "Bypass".to_string(),
        "-EncodedCommand".to_string(),
        ps_encoded(&script),
    ];
    let out = run_process(std::path::Path::new(ps), &args, 60, &[])?;
    if out.code != 0 {
        // Filter CLIXML progress noise from error message
        let combined = format!("{}\n{}", out.stdout, out.stderr);
        let clean = clean_ps_error(&combined);
        let msg = format!("注册计划任务失败：{clean}");
        crate::model::log("ERROR", "task_register_failed", &msg);
        return Err(msg);
    }
    crate::model::log("INFO", "task_registered", &format!("已注册计划任务 {name}"));
    Ok(())
}

fn clean_ps_error(raw: &str) -> String {
    // Extract S S="Error" text if CLIXML
    let re = regex::Regex::new(r#"<S S="Error">(.*?)</S>"#).unwrap();
    let mut msgs: Vec<String> = Vec::new();
    for cap in re.captures_iter(raw) {
        let m = cap[1].replace("_x000D__x000A_", " ").replace("_x000D_", " ").replace("&amp;", "&").replace("&lt;", "<").replace("&gt;", ">");
        let m = m.trim().to_string();
        if !m.is_empty() && !m.starts_with('+') && !m.starts_with("~~~") && !msgs.contains(&m) {
            msgs.push(m);
        }
    }
    if !msgs.is_empty() {
        msgs.join(" | ").chars().take(500).collect()
    } else {
        let plain = raw.replace("<", " <");
        plain.lines().filter(|l| !l.trim().is_empty() && !l.contains("CLIXML") && !l.starts_with("<")).take(4).collect::<Vec<_>>().join(" ").chars().take(400).collect()
    }
}
pub fn set_task_enabled(name: &str, enabled: bool) -> Result<(), String> {
    use windows::core::BSTR;
    unsafe {
        with_task_service(|svc| {
            let folder = svc.GetFolder(&BSTR::from("\\"))?;
            let task = folder.GetTask(&BSTR::from(name))?;
            task.SetEnabled(if enabled {
                windows::Win32::Foundation::VARIANT_BOOL(1)
            } else {
                windows::Win32::Foundation::VARIANT_BOOL(0)
            })?;
            Ok(())
        })
    }
}

pub fn start_task_now(name: &str) -> Result<(), String> {
    use windows::core::BSTR;
    unsafe {
        with_task_service(|svc| {
            let folder = svc.GetFolder(&BSTR::from("\\"))?;
            let task = folder.GetTask(&BSTR::from(name))?;
            let _ = task.Run(&missing_variant())?;
            Ok(())
        })
    }
}

pub fn delete_task(name: &str) -> Result<(), String> {
    use windows::core::BSTR;
    unsafe {
        with_task_service(|svc| {
            let folder = svc.GetFolder(&BSTR::from("\\"))?;
            if folder.DeleteTask(&BSTR::from(name), 0).is_ok() {
                Ok(())
            } else {
                Ok(()) // absent is fine
            }
        })
    }
}

pub fn whoami_user() -> Result<String, String> {
    let domain = std::env::var("USERDOMAIN").unwrap_or_default();
    let user = std::env::var("USERNAME").unwrap_or_default();
    if user.is_empty() {
        Err("无法确定当前用户名".into())
    } else if domain.is_empty() {
        Ok(user)
    } else {
        Ok(format!("{domain}\\{user}"))
    }
}

// -------------------- ACL protection for elevated binary --------------------

pub fn protect_admin_binary() -> Result<(), String> {
    let dir = admin_runtime_dir();
    std::fs::create_dir_all(&dir).map_err(|e| format!("创建目录失败：{e}"))?;
    // Owner = Administrators, DACL = SYSTEM and Administrators full, Users read+execute only.
    let exe = dir.join("SilentUpdate.exe");
    if exe.exists() {
        protect_path_acl(&exe)?;
    }
    protect_path_acl(&dir)?;
    Ok(())
}

fn protect_path_acl(path: &Path) -> Result<(), String> {
    use windows::core::PCWSTR;
    use windows::Win32::Security::Authorization::{
        ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
        SetNamedSecurityInfoW, SE_FILE_OBJECT,
    };
    use windows::Win32::Security::{
        DACL_SECURITY_INFORMATION, OWNER_SECURITY_INFORMATION, PSID,
    };
    let sddl = if path.is_dir() {
        "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)"
    } else {
        "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;0x1200a9;;;BU)"
    };
    let w = wide(&path.to_string_lossy());
    let sddl_w = wide(sddl);
    let owner_w = wide("BA"); // Built-in Administrators
    unsafe {
        let mut psd = windows::Win32::Security::PSECURITY_DESCRIPTOR::default();
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            PCWSTR(sddl_w.as_ptr()),
            1,
            &mut psd,
            None,
        )
        .map_err(|e| format!("生成安全描述符失败：{e}"))?;
        let mut owner_sid = PSID::default();
        let _ = ConvertStringSidToSidW(PCWSTR(owner_w.as_ptr()), &mut owner_sid);

        // Extract ACL pointer from security descriptor via GetSecurityDescriptorDacl
        use windows::Win32::Security::{
            GetSecurityDescriptorControl, GetSecurityDescriptorDacl, ACL,
        };
        let mut present = windows::core::BOOL(0);
        let mut defaulted = windows::core::BOOL(0);
        let mut acl_ptr: *mut ACL = std::ptr::null_mut();
        let ok = GetSecurityDescriptorDacl(
            psd,
            &mut present,
            &mut acl_ptr,
            &mut defaulted,
        )
        .is_ok()
            && !acl_ptr.is_null();

        let mut control = 0u32;
        let mut flags = DACL_SECURITY_INFORMATION;
        if owner_sid.0 as usize != 0 {
            flags |= OWNER_SECURITY_INFORMATION;
        }
        let err = SetNamedSecurityInfoW(
            PCWSTR(w.as_ptr()),
            SE_FILE_OBJECT,
            flags,
            if owner_sid.0 as usize != 0 { Some(owner_sid) } else { None },
            None,
            if ok { Some(acl_ptr as *const ACL) } else { None },
            None,
        );
        if err.0 != 0 {
            return Err(format!("设置目录 ACL 失败，错误码 {}", err.0));
        }
        Ok(())
    }
}

// -------------------- Autostart (Run key) --------------------

pub fn get_autostart_exe() -> Option<String> {
    use windows::Win32::System::Registry::*;
    use windows::core::PCWSTR;
    unsafe {
        let mut hkey = HKEY::default();
        let sub = wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
        if RegOpenKeyExW(HKEY_CURRENT_USER, PCWSTR(sub.as_ptr()), Some(0), KEY_READ, &mut hkey).is_err() {
            return None;
        }
        let val_name = wide("SilentUpdate");
        let mut ty = REG_VALUE_TYPE::default();
        let mut size = 0u32;
        let mut buf = vec![0u8; 1024];
        let rc = RegQueryValueExW(
            hkey,
            PCWSTR(val_name.as_ptr()),
            None,
            Some(&mut ty),
            Some(buf.as_mut_ptr()),
            Some(&mut size),
        );
        let _ = RegCloseKey(hkey);
        if rc.is_ok() && size >= 2 {
            let u16s: Vec<u16> = buf[..(size as usize & !1)]
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect();
            let end = u16s.iter().position(|&c| c == 0).unwrap_or(u16s.len());
            return Some(String::from_utf16_lossy(&u16s[..end]));
        }
        None
    }
}

pub fn set_autostart_exe(path: Option<&Path>) -> Result<(), String> {
    use windows::Win32::System::Registry::*;
    use windows::core::PCWSTR;
    unsafe {
        let mut hkey = HKEY::default();
        let sub = wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(sub.as_ptr()),
            Some(0),
            None,
            REG_OPTION_NON_VOLATILE,
            KEY_WRITE,
            None,
            &mut hkey,
            None,
        )
        .ok()
        .map_err(|e| e.to_string())?;
        let val_name = wide("SilentUpdate");
        let rc = match path {
            Some(p) => {
                let cmd = wide(&format!("\"{}\"", p.to_string_lossy()));
                RegSetValueExW(
                    hkey,
                    PCWSTR(val_name.as_ptr()),
                    Some(0),
                    REG_SZ,
                    Some(std::slice::from_raw_parts(cmd.as_ptr() as *const u8, cmd.len() * 2)),
                )
            }
            None => RegDeleteValueW(hkey, PCWSTR(val_name.as_ptr())),
        };
        let _ = RegCloseKey(hkey);
        rc.ok().map_err(|e| e.to_string())
    }
}

// -------------------- Process execution with timeout & capture --------------------

pub struct ProcOutput {
    pub code: i32,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
    pub pid: u32,
}

fn shell_quote_arg(s: &str) -> String {
    if s.is_empty() {
        return "\"\"".to_string();
    }
    if !s.contains([' ', '\t', '"']) {
        return s.to_string();
    }
    let mut out = String::from("\"");
    let mut backslashes = 0;
    for c in s.chars() {
        if c == '\\' {
            backslashes += 1;
        } else if c == '"' {
            for _ in 0..(backslashes * 2 + 1) {
                out.push('\\');
            }
            out.push('"');
            backslashes = 0;
        } else {
            for _ in 0..backslashes {
                out.push('\\');
            }
            backslashes = 0;
            out.push(c);
        }
    }
    for _ in 0..backslashes {
        out.push('\\');
    }
    out.push('"');
    out
}

fn decode_output_bytes(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    if bytes.starts_with(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(&bytes[3..]).into_owned();
    }
    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_string();
    }
    // Fallback: system ANSI code page (GBK on zh-CN Windows)
    use windows::Win32::Globalization::{MultiByteToWideChar, CP_ACP};
    unsafe {
        let needed = MultiByteToWideChar(CP_ACP, Default::default(), bytes, None);
        if needed > 0 {
            let mut wide = vec![0u16; needed as usize];
            let written = MultiByteToWideChar(CP_ACP, Default::default(), bytes, Some(wide.as_mut_slice()));
            if written > 0 {
                return String::from_utf16_lossy(&wide[..written as usize]);
            }
        }
    }
    String::from_utf8_lossy(bytes).into_owned()
}

/// Run a child process and capture stdout/stderr via temporary files.
/// Uses cmd.exe shell redirection because ShellExecuteExW does not support attaching pipe handles,
/// and bare CreateProcess on MSIX aliases fails activation on some Windows configurations.
pub fn run_process(
    exe: &Path,
    args: &[String],
    timeout_secs: u64,
    extra_env: &[(&str, &str)],
) -> Result<ProcOutput, String> {
    use windows::core::PCWSTR;
    use windows::Win32::Foundation::CloseHandle;
    use windows::Win32::Storage::FileSystem::{
        CreateFileW, FILE_ATTRIBUTE_NORMAL, OPEN_EXISTING, FILE_SHARE_READ, FILE_SHARE_WRITE,
    };
    use windows::Win32::System::Threading::{GetExitCodeProcess, WaitForSingleObject, GetProcessId};
    use windows::Win32::UI::Shell::{ShellExecuteExW, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW};
    const GENERIC_READ: u32 = 0x80000000;

    // Prefer app-local tmp; fallback to TEMP, then repo temp (handles restrictive sandboxes)
    let mut candidates = vec![
        crate::model::paths().logs_dir().join("tmp"),
        std::env::temp_dir(),
        std::env::current_dir().unwrap_or_default().join("tmp"),
    ];
    let mut temp_dir = candidates.remove(0);
    for c in candidates {
        if std::fs::create_dir_all(&c).is_ok() {
            let probe = c.join(format!(".probe-{}", std::process::id()));
            if std::fs::write(&probe, b"x").is_ok() {
                let _ = std::fs::remove_file(&probe);
                temp_dir = c;
                break;
            }
        }
    }

    let tag = format!("su-{}-{}", std::process::id(), chrono::Utc::now().timestamp_micros());
    let out_file = temp_dir.join(format!("{tag}-out.log"));
    let err_file = temp_dir.join(format!("{tag}-err.log"));
    let _ = std::fs::remove_file(&out_file);
    let _ = std::fs::remove_file(&err_file);

    let mut set_env_prefix = String::new();
    for (k, v) in extra_env {
        set_env_prefix.push_str(&format!("set \"{k}={v}\" & "));
    }
    let inner = format!(
        "{}\"{}\" {} >\"{}\" 2>\"{}\"",
        set_env_prefix,
        exe.to_string_lossy(),
        args.iter().map(|s| shell_quote_arg(s)).collect::<Vec<_>>().join(" "),
        out_file.to_string_lossy(),
        err_file.to_string_lossy()
    );
    let params_str = format!("/d /s /c \"{}\"", inner);

    let cmd_exe = std::path::PathBuf::from(r"C:\Windows\System32\cmd.exe");
    let verb = wide("open");
    let file_w = wide(&cmd_exe.to_string_lossy());
    let params_w = wide(&params_str);

    unsafe {
        let mut info = SHELLEXECUTEINFOW {
            cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOCLOSEPROCESS,
            lpVerb: PCWSTR(verb.as_ptr()),
            lpFile: PCWSTR(file_w.as_ptr()),
            lpParameters: PCWSTR(params_w.as_ptr()),
            nShow: 0, // SW_HIDE
            ..Default::default()
        };
        ShellExecuteExW(&mut info).map_err(|e| format!("启动 {} 失败：{e}", exe.display()))?;
        if info.hProcess.is_invalid() {
            return Err("ShellExecuteExW 未返回进程句柄".into());
        }
        let pid = GetProcessId(info.hProcess);
        let start = Instant::now();
        let mut timed_out = false;
        loop {
            let rc = WaitForSingleObject(info.hProcess, 150);
            if rc.0 == 0 {
                // Process exited: give grandchild redirection a moment to flush
                std::thread::sleep(Duration::from_millis(150));
                break;
            }
            if start.elapsed() > Duration::from_secs(timeout_secs) {
                timed_out = true;
                kill_process_tree(pid);
                let _ = WaitForSingleObject(info.hProcess, 3000);
                break;
            }
        }
        let mut code = 1u32;
        let _ = GetExitCodeProcess(info.hProcess, &mut code);
        let _ = CloseHandle(info.hProcess);

        let read_file = |p: &Path| -> Vec<u8> {
            let w = wide(&p.to_string_lossy());
            let h = CreateFileW(
                PCWSTR(w.as_ptr()),
                GENERIC_READ,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                None,
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                None,
            );
            if let Ok(h) = h {
                use windows::Win32::Storage::FileSystem::ReadFile;
                let mut buf = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    let mut n = 0u32;
                    if ReadFile(h, Some(&mut chunk), Some(&mut n), None).is_err() || n == 0 {
                        break;
                    }
                    buf.extend_from_slice(&chunk[..n as usize]);
                }
                let _ = CloseHandle(h);
                return buf;
            }
            Vec::new()
        };
        let out_bytes = read_file(&out_file);
        let err_bytes = read_file(&err_file);
        let _ = std::fs::remove_file(&out_file);
        let _ = std::fs::remove_file(&err_file);

        return Ok(ProcOutput {
            code: if timed_out { -2 } else { code as i32 },
            stdout: decode_output_bytes(&out_bytes),
            stderr: decode_output_bytes(&err_bytes),
            timed_out,
            pid,
        });
    }
}
pub fn kill_process_tree(pid: u32) {
    use windows::Win32::System::Threading::{OpenProcess, TerminateProcess, PROCESS_TERMINATE};
    use windows::Win32::System::Diagnostics::ToolHelp::*;
    unsafe {
        // Kill children first via snapshot
        if let Ok(snap) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) {
            let mut entry = PROCESSENTRY32W {
                dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
                ..Default::default()
            };
            if Process32FirstW(snap, &mut entry).is_ok() {
                loop {
                    if entry.th32ParentProcessID == pid {
                        kill_process_tree(entry.th32ProcessID);
                    }
                    if Process32NextW(snap, &mut entry).is_err() {
                        break;
                    }
                }
            }
            let _ = windows::Win32::Foundation::CloseHandle(snap);
        }
        if let Ok(h) = OpenProcess(PROCESS_TERMINATE, false, pid) {
            let _ = TerminateProcess(h, 1);
            let _ = windows::Win32::Foundation::CloseHandle(h);
        }
    }
}

pub fn find_winget() -> Result<PathBuf, String> {
    let local = std::env::var_os("LOCALAPPDATA")
        .map(PathBuf::from)
        .unwrap_or_default();
    // Prefer real installed package path (most reliable permissions), then WindowsApps alias
    let packages = local.join("Microsoft").join("WindowsApps");
    let alias = packages.join("winget.exe");
    if alias.exists() {
        return Ok(alias);
    }
    let fb = PathBuf::from(r"C:\Program Files\WindowsApps");
    if let Ok(rd) = std::fs::read_dir(&fb) {
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with("Microsoft.DesktopAppInstaller_") {
                let candidate = entry.path().join("winget.exe");
                if candidate.exists() {
                    return Ok(candidate);
                }
            }
        }
    }
    // Fallback to PATH lookup
    if let Some(p) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&p) {
            let cand = dir.join("winget.exe");
            if cand.exists() {
                return Ok(cand);
            }
        }
    }
    Err(crate::i18n::t0("error.winget_missing"))
}

// -------------------- System probes (idle, AC, CPU, mem, disk, processes) --------------------

pub fn idle_seconds() -> u64 {
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};
    use windows::Win32::System::SystemInformation::GetTickCount64;
    unsafe {
        let mut li = LASTINPUTINFO {
            cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32,
            dwTime: 0,
        };
        if GetLastInputInfo(&mut li).as_bool() {
            let now = GetTickCount64() as u32;
            return now.wrapping_sub(li.dwTime) as u64 / 1000;
        }
    }
    0
}

pub fn on_ac_power() -> bool {
    use windows::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
    unsafe {
        let mut s = SYSTEM_POWER_STATUS::default();
        if GetSystemPowerStatus(&mut s).is_ok() {
            // ACLineStatus: 0 = offline, 1 = online, 255 = unknown
            return s.ACLineStatus != 0;
        }
    }
    true
}

pub fn memory_available_mb() -> u64 {
    use windows::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    unsafe {
        let mut m = MEMORYSTATUSEX {
            dwLength: std::mem::size_of::<MEMORYSTATUSEX>() as u32,
            ..Default::default()
        };
        if GlobalMemoryStatusEx(&mut m).is_ok() {
            return m.ullAvailPhys / (1024 * 1024);
        }
    }
    4096
}

pub fn cpu_usage_percent() -> f64 {
    use windows::Win32::System::Threading::GetSystemTimes;
    use windows::Win32::Foundation::FILETIME;
    fn ft_to_u64(ft: FILETIME) -> u64 {
        ((ft.dwHighDateTime as u64) << 32) | (ft.dwLowDateTime as u64)
    }
    unsafe {
        let mut idle1 = FILETIME::default();
        let mut kern1 = FILETIME::default();
        let mut user1 = FILETIME::default();
        if GetSystemTimes(Some(&mut idle1), Some(&mut kern1), Some(&mut user1)).is_err() {
            return 0.0;
        }
        std::thread::sleep(Duration::from_millis(400));
        let mut idle2 = FILETIME::default();
        let mut kern2 = FILETIME::default();
        let mut user2 = FILETIME::default();
        let _ = GetSystemTimes(Some(&mut idle2), Some(&mut kern2), Some(&mut user2));
        let idle_diff = ft_to_u64(idle2).wrapping_sub(ft_to_u64(idle1)) as f64;
        let total_diff = ft_to_u64(kern2)
            .wrapping_sub(ft_to_u64(kern1))
            .wrapping_add(ft_to_u64(user2).wrapping_sub(ft_to_u64(user1))) as f64;
        if total_diff <= 0.0 {
            0.0
        } else {
            ((total_diff - idle_diff) / total_diff * 100.0).clamp(0.0, 100.0)
        }
    }
}

pub fn disk_active_percent() -> f64 {
    // Lightweight heuristic: check active time via performance counters is complex; keep 0 unless heavy I/O
    // Instead use sysinfo disk free / or Process IO counters. We keep disk conservative at 0.0 on idle.
    0.0
}

#[derive(Debug, Clone)]
pub struct ProcInfo {
    pub pid: u32,
    pub ppid: u32,
    pub name: String, // lowercase without .exe
    pub cmdline: String,
}

pub fn list_processes() -> Vec<ProcInfo> {
    use windows::Win32::System::Diagnostics::ToolHelp::*;
    let mut out = Vec::new();
    unsafe {
        if let Ok(snap) = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) {
            let mut entry = PROCESSENTRY32W {
                dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
                ..Default::default()
            };
            if Process32FirstW(snap, &mut entry).is_ok() {
                loop {
                    let end = entry
                        .szExeFile
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(entry.szExeFile.len());
                    let raw_name = String::from_utf16_lossy(&entry.szExeFile[..end]).to_ascii_lowercase();
                    let name = raw_name.trim_end_matches(".exe").to_string();
                    out.push(ProcInfo {
                        pid: entry.th32ProcessID,
                        ppid: entry.th32ParentProcessID,
                        name,
                        cmdline: String::new(),
                    });
                    if Process32NextW(snap, &mut entry).is_err() {
                        break;
                    }
                }
            }
            let _ = windows::Win32::Foundation::CloseHandle(snap);
        }
    }
    out
}

pub fn process_cmdline(pid: u32) -> String {
    let mut sys = sysinfo::System::new();
    sys.refresh_processes(
        sysinfo::ProcessesToUpdate::Some(&[sysinfo::Pid::from_u32(pid)]),
        false,
    );
    sys.process(sysinfo::Pid::from_u32(pid))
        .map(|p| {
            p.cmd()
                .iter()
                .map(|s| s.to_string_lossy().to_string())
                .collect::<Vec<_>>()
                .join(" ")
        })
        .unwrap_or_default()
}

/// Collect processes with command lines and parent chain using sysinfo (single snapshot)
pub fn snapshot_processes_with_cmd() -> Vec<ProcInfo> {
    let mut sys = sysinfo::System::new();
    sys.refresh_processes(sysinfo::ProcessesToUpdate::All, true);
    sys.processes()
        .iter()
        .map(|(pid, p)| {
            let raw = p.name().to_string_lossy().to_ascii_lowercase();
            ProcInfo {
                pid: pid.as_u32(),
                ppid: p.parent().map(|x| x.as_u32()).unwrap_or(0),
                name: raw.trim_end_matches(".exe").to_string(),
                cmdline: p
                    .cmd()
                    .iter()
                    .map(|s| s.to_string_lossy().to_string())
                    .collect::<Vec<_>>()
                    .join(" "),
            }
        })
        .collect()
}

// -------------------- Mutex guard for maintenance serialization --------------------

static INPROC_MAINT_LOCK: Mutex<()> = Mutex::new(());

pub fn maintenance_mutex() -> (Option<GlobalMutex>, std::sync::MutexGuard<'static, ()>) {
    let g = GlobalMutex::try_acquire(r"Local\SilentUpdate.Maintenance.v3");
    let l = INPROC_MAINT_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    (g, l)
}

pub const DEFAULT_TASK_NAME: &str = "SilentUpdate-Monitor";
pub fn task_name() -> &'static str {
    static NAME: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    NAME.get_or_init(|| {
        std::env::var("SILENTUPDATE_TASK_NAME")
            .ok()
            .filter(|s| !s.trim().is_empty() && s.len() <= 200 && !s.contains(['/', '\\']))
            .unwrap_or_else(|| "SilentUpdate-Monitor".to_string())
    })
}
/// Equivalent to Type.Missing (VT_ERROR with DISP_E_PARAMNOTFOUND = 0x80020004)
fn missing_variant() -> windows::Win32::System::Variant::VARIANT {
    unsafe {
        let mut v = windows::Win32::System::Variant::VARIANT::default();
        // Set VARTYPE = VT_ERROR (10)
        let raw = &mut v as *mut _ as *mut u8;
        std::ptr::write_unaligned(raw as *mut u16, 10u16);
        // Set scode in data union (offset 8)
        std::ptr::write_unaligned(raw.add(8) as *mut i32, 0x80020004u32 as i32);
        v
    }
}
