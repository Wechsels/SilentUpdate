use crate::model::{wildcard_match, Config};
use crate::win;
use chrono::Utc;
use regex::Regex;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct Candidate {
    pub id: String,
    pub name: String,
    pub source: String,
    pub version: String,
    pub available: String,
    pub scope: String, // "User" | "Machine" | "Unknown"
}

#[derive(Debug, Clone)]
pub struct InstallPlan {
    pub scope: String,
    pub installer_types: Vec<String>,
    pub silent_safe: bool,
    pub capability: String, // manifest | user_trusted | blocked
    pub reason_code: String,
    pub publisher: String,
    pub hashes: Vec<String>,
    pub arch: String,
}

// -------------------- Output sanitization & parsing --------------------

fn strip_ansi(input: &str) -> String {
    let re_osc = Regex::new(r"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)").unwrap();
    let re_csi = Regex::new(r"\x1B\[[0-9;?]*[ -/]*[@-~]").unwrap();
    let re_esc = Regex::new(r"\x1B[@-_]").unwrap();
    let s = re_osc.replace_all(input, "");
    let s = re_csi.replace_all(&s, "");
    let s = re_esc.replace_all(&s, "");
    let mut s: String = s.replace('\u{FEFF}', "").replace('\t', "    ");
    // Handle backspace corrections
    let re_bs = Regex::new(r"[^\r\n\x08]\x08").unwrap();
    while re_bs.is_match(&s) {
        s = re_bs.replace_all(&s, "").to_string();
    }
    s.replace('\x08', "")
}

fn char_display_width(ch: char) -> usize {
    use unicode_width::UnicodeWidthChar;
    UnicodeWidthChar::width(ch).unwrap_or(1)
}

fn line_display_col(line: &str, byte_index: usize) -> usize {
    line[..byte_index.min(line.len())]
        .chars()
        .map(char_display_width)
        .sum()
}

fn slice_display_cols(line: &str, start_col: usize, end_col: usize) -> String {
    let mut out = String::new();
    let mut col = 0usize;
    for ch in line.chars() {
        let w = char_display_width(ch);
        let next = col + w;
        // Include character if its cell range overlaps [start_col, end_col)
        if next > start_col && col < end_col {
            out.push(ch);
        }
        col = next;
        if col >= end_col {
            break;
        }
    }
    out.trim().to_string()
}

fn valid_pkg_id(s: &str) -> bool {
    if s.is_empty() || s.len() > 200 {
        return false;
    }
    let mut chars = s.chars();
    let first = chars.next().unwrap();
    if !first.is_ascii_alphanumeric() {
        return false;
    }
    s.chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '+' | '-' | '*'))
}

fn is_comparator(s: &str) -> bool {
    matches!(s, "<=" | ">=" | "<" | ">" | "=" | "~")
}

fn field_ok(s: &str) -> bool {
    let tokens: Vec<&str> = s.split_whitespace().collect();
    match tokens.as_slice() {
        [single] => !single.is_empty(),
        [cmp, rest] if is_comparator(cmp) => !rest.is_empty(),
        _ => false,
    }
}

pub fn parse_upgrade_table(text: &str, fallback_source: &str) -> Vec<Candidate> {
    let clean = strip_ansi(text);
    let header_re = Regex::new(
        r"(?i)^(?:Name|名称|名稱)\s+(?:Id|ID)\s+(?:Version|版本)\s+(?:Available|可用(?:版本|更新)?)(?:\s+(?:Source|源|來源))?\s*$",
    )
    .unwrap();
    let summary_re = Regex::new(r"^\d+\s+(?:upgrades?\s+available|个升级可用)[.。]?$").unwrap();
    let footer_re = Regex::new(
        r"(?i)^(\d+\s+packages?\b|\d+\s+upgrades?\s+available\b|version number (?:that )?cannot be determined|cannot be determined|the following (?:packages?|applications?)\b|no installed package\b)",
    )
    .unwrap();
    let sep_re = Regex::new(r"^[-─━=_\s]{3,}$").unwrap();

    let mut in_table = false;
    let mut has_source = false;
    let mut col_starts: Vec<usize> = Vec::new();
    let mut out = Vec::new();

    for raw_line in clean.split(['\r', '\n']) {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        if header_re.is_match(line) {
            in_table = true;
            has_source = Regex::new(r"(?i)\s+(?:Source|源|來源)\s*$")
                .unwrap()
                .is_match(line);
            col_starts = Regex::new(r"\S+")
                .unwrap()
                .find_iter(line)
                .map(|m| line_display_col(line, m.start()))
                .collect();
            continue;
        }
        if !in_table {
            continue;
        }
        if sep_re.is_match(line) {
            continue;
        }
        if summary_re.is_match(line) || footer_re.is_match(line) {
            in_table = false;
            continue;
        }

        let parsed = try_parse_aligned(line, &col_starts, has_source)
            .or_else(|| try_parse_fallback(line));
        if let Some(mut c) = parsed {
            if c.source.is_empty() || c.source == "-" {
                c.source = fallback_source.to_string();
            }
            if !c.id.is_empty() {
                out.push(c);
            }
        }
    }

    // Deduplicate by (id, source) keeping first
    let mut seen = std::collections::HashSet::new();
    out.retain(|c| seen.insert((c.id.to_ascii_lowercase(), c.source.to_ascii_lowercase())));
    out
}

fn try_parse_aligned(
    line: &str,
    cols: &[usize],
    has_source: bool,
) -> Option<Candidate> {
    if cols.len() < 4 {
        return None;
    }
    let line_width: usize = line.chars().map(char_display_width).sum();
    let id_col = cols[1];
    let ver_col = cols[2];
    let avail_col = cols[3];
    let src_col = if has_source && cols.len() >= 5 {
        cols[4]
    } else {
        line_width + 1
    };
    if line_width <= id_col {
        return None;
    }
    let name = slice_display_cols(line, 0, id_col);
    let id = slice_display_cols(line, id_col, ver_col);
    let version = slice_display_cols(line, ver_col, avail_col);
    let (available, source) = if src_col <= line_width {
        (
            slice_display_cols(line, avail_col, src_col),
            slice_display_cols(line, src_col, line_width + 2),
        )
    } else {
        (slice_display_cols(line, avail_col, line_width + 2), String::new())
    };
    if valid_pkg_id(&id) && !name.is_empty() && !version.is_empty() && !available.is_empty() {
        return Some(Candidate {
            id,
            name,
            source,
            version,
            available,
            scope: "Unknown".into(),
        });
    }
    None
}

fn try_parse_fallback(line: &str) -> Option<Candidate> {
    let tokens: Vec<&str> = line.split_whitespace().collect();
    if tokens.len() < 4 {
        return None;
    }
    // Source is last token if simple name
    let (body, src) = if tokens.len() >= 4 && !is_comparator(tokens[tokens.len() - 1]) {
        // Heuristic: last token source if it looks like winget/msstore identifier
        let last = tokens[tokens.len() - 1];
        if matches!(last.to_ascii_lowercase().as_str(), "winget" | "msstore") {
            (&tokens[..tokens.len() - 1], last)
        } else {
            (tokens.as_slice(), "")
        }
    } else {
        (tokens.as_slice(), "")
    };
    if body.len() < 4 {
        return None;
    }
    // Parse from right: available (1..2 tokens), version (1..2 tokens), id (1 token)
    for avail_count in 1..=2usize {
        if body.len() < avail_count + 3 {
            continue;
        }
        let avail_start = body.len() - avail_count;
        if avail_count == 2 && !is_comparator(body[avail_start]) {
            continue;
        }
        let available = body[avail_start..].join(" ");
        if !field_ok(&available) {
            continue;
        }
        for ver_count in 1..=2usize {
            if avail_start < ver_count + 2 {
                continue;
            }
            let ver_start = avail_start - ver_count;
            if ver_count == 2 && !is_comparator(body[ver_start]) {
                continue;
            }
            let id_idx = ver_start - 1;
            let id = body[id_idx];
            if !valid_pkg_id(id) {
                continue;
            }
            let version = body[ver_start..avail_start].join(" ");
            if !field_ok(&version) {
                continue;
            }
            let name = body[..id_idx].join(" ");
            if name.is_empty() {
                continue;
            }
            return Some(Candidate {
                id: id.to_string(),
                name,
                source: src.to_string(),
                version,
                available,
                scope: "Unknown".into(),
            });
        }
    }
    None
}

pub fn is_no_updates_output(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    let en = [
        "no installed package",
        "no applicable update",
        "no applicable installer",
        "no newer",
        "no available upgrade",
        "no upgrades available",
        "no upgrades are available",
        "no updates available",
        "no updates are available",
        "no update found",
        "nothing to update",
        "already up to date",
        "already up-to-date",
    ]
    .iter()
    .any(|k| lower.contains(k));
    let zh = [
        "找不到与输入条件匹配",
        "未找到与输入条件匹配",
        "没有可用的升级",
        "没有可用的更新",
        "未找到可用的升级",
        "未找到可用的更新",
        "无需更新",
        "已是最新",
        "无可用更新",
    ]
    .iter()
    .any(|k| text.contains(k));
    en || zh
}

pub fn is_license_notice(line: &str) -> bool {
    let l = line.trim().to_ascii_lowercase();
    l.starts_with("this application is licensed to you by its owner")
        || l.starts_with("microsoft is not responsible for, nor does it grant any licenses")
        || l.starts_with("packages found available")
        || l.starts_with("许可证") || l.starts_with("本软件由所有者授权给你")
}

pub fn filter_license_noise(text: &str) -> String {
    text.lines()
        .filter(|l| !is_license_notice(l))
        .collect::<Vec<_>>()
        .join("\n")
        .trim()
        .to_string()
}

// -------------------- Version comparison --------------------

pub fn compare_versions(a: &str, b: &str) -> Option<std::cmp::Ordering> {
    let clean = |s: &str| -> String {
        s.trim()
            .trim_start_matches(|c| c == 'v' || c == 'V')
            .split(['-', '+', ' '])
            .next()
            .unwrap_or("")
            .to_string()
    };
    let sa = clean(a);
    let sb = clean(b);
    let parts_a: Vec<&str> = sa.split('.').collect();
    let parts_b: Vec<&str> = sb.split('.').collect();
    if parts_a.iter().all(|p| p.parse::<u64>().is_ok()) && parts_b.iter().all(|p| p.parse::<u64>().is_ok()) {
        let len = parts_a.len().max(parts_b.len());
        for i in 0..len {
            let na: u64 = parts_a.get(i).and_then(|p| p.parse().ok()).unwrap_or(0);
            let nb: u64 = parts_b.get(i).and_then(|p| p.parse().ok()).unwrap_or(0);
            if na != nb {
                return Some(na.cmp(&nb));
            }
        }
        return Some(std::cmp::Ordering::Equal);
    }
    if sa.eq_ignore_ascii_case(&sb) {
        return Some(std::cmp::Ordering::Equal);
    }
    None
}

// -------------------- Scope resolution from ARP registry --------------------

fn uninstall_roots() -> Vec<(windows::Win32::System::Registry::HKEY, &'static str)> {
    use windows::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    vec![
        (
            HKEY_CURRENT_USER,
            r"Software\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
        (
            HKEY_LOCAL_MACHINE,
            r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
        ),
    ]
}

pub struct ArpRecord {
    pub scope: String, // User | Machine
    pub version: String,
    pub install_location: String,
    pub display_icon: String,
}

pub fn read_arp_by_id(id: &str) -> HashMap<String, Vec<ArpRecord>> {
    use std::os::windows::ffi::OsStrExt;
    use windows::core::PCWSTR;
    use windows::Win32::System::Registry::*;
    let mut map: HashMap<String, Vec<ArpRecord>> = HashMap::new();
    let wide_str = |s: &str| -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    };
    unsafe {
        for (hive, base_sub) in uninstall_roots() {
            let scope = if hive.0 == HKEY_CURRENT_USER.0 { "User" } else { "Machine" };
            let mut hkey = HKEY::default();
            let sub_w = wide_str(base_sub);
            if RegOpenKeyExW(hive, PCWSTR(sub_w.as_ptr()), Some(0), KEY_READ | KEY_WOW64_64KEY, &mut hkey).is_err() {
                if RegOpenKeyExW(hive, PCWSTR(sub_w.as_ptr()), Some(0), KEY_READ, &mut hkey).is_err() {
                    continue;
                }
            }
            let mut idx = 0u32;
            loop {
                let mut name_buf = [0u16; 512];
                let mut name_len = name_buf.len() as u32;
                let rc = RegEnumKeyExW(
                    hkey,
                    idx,
                    Some(windows::core::PWSTR(name_buf.as_mut_ptr())),
                    &mut name_len,
                    None,
                    None,
                    None,
                    None,
                );
                if rc.is_err() {
                    break;
                }
                idx += 1;
                let key_name = String::from_utf16_lossy(&name_buf[..name_len as usize]);
                let full_sub = format!("{base_sub}\\{key_name}");
                let full_w = wide_str(&full_sub);
                let mut sub_h = HKEY::default();
                if RegOpenKeyExW(hive, PCWSTR(full_w.as_ptr()), Some(0), KEY_READ, &mut sub_h).is_err() {
                    continue;
                }
                let get_str = |val: &str| -> String {
                    let vn = wide_str(val);
                    let mut buf = [0u16; 1024];
                    let mut sz = (buf.len() * 2) as u32;
                    if RegQueryValueExW(
                        sub_h,
                        PCWSTR(vn.as_ptr()),
                        None,
                        None,
                        Some(buf.as_mut_ptr() as *mut u8),
                        Some(&mut sz),
                    )
                    .is_ok()
                        && sz >= 2
                    {
                        let n = (sz as usize / 2).min(buf.len());
                        let sl = &buf[..n];
                        let end = sl.iter().position(|&c| c == 0).unwrap_or(n);
                        String::from_utf16_lossy(&sl[..end]).trim().to_string()
                    } else {
                        String::new()
                    }
                };
                let locale_id = {
                    let mut dw = 0u32;
                    let vn = wide_str("Language");
                    let mut sz = 4u32;
                    let _ = RegQueryValueExW(
                        sub_h,
                        PCWSTR(vn.as_ptr()),
                        None,
                        None,
                        Some(&mut dw as *mut u32 as *mut u8),
                        Some(&mut sz),
                    );
                    dw
                };
                let _ = locale_id;
                let _ = RegCloseKey(sub_h);

                // Match key name to package id, or check explicit WinGetPackageIdentifier value
                let mut matched = key_name.eq_ignore_ascii_case(id);
                let lower_key = key_name.to_ascii_lowercase();
                if !matched && lower_key.contains(&id.to_ascii_lowercase()) {
                    matched = true;
                }
                if matched {
                    let mut sub_h2 = HKEY::default();
                    if RegOpenKeyExW(hive, PCWSTR(full_w.as_ptr()), Some(0), KEY_READ, &mut sub_h2).is_ok() {
                        let read_prop = |val: &str| -> String {
                            let vn = wide_str(val);
                            let mut buf = [0u16; 1024];
                            let mut sz = (buf.len() * 2) as u32;
                            if RegQueryValueExW(
                                sub_h2,
                                PCWSTR(vn.as_ptr()),
                                None,
                                None,
                                Some(buf.as_mut_ptr() as *mut u8),
                                Some(&mut sz),
                            )
                            .is_ok()
                                && sz >= 2
                            {
                                let n = (sz as usize / 2).min(buf.len());
                                let sl = &buf[..n];
                                let end = sl.iter().position(|&c| c == 0).unwrap_or(n);
                                String::from_utf16_lossy(&sl[..end]).trim().to_string()
                            } else {
                                String::new()
                            }
                        };
                        let rec = ArpRecord {
                            scope: scope.to_string(),
                            version: read_prop("DisplayVersion"),
                            install_location: read_prop("InstallLocation"),
                            display_icon: read_prop("DisplayIcon"),
                        };
                        let _ = RegCloseKey(sub_h2);
                        map.entry(key_name).or_default().push(rec);
                    }
                }
            }
            let _ = RegCloseKey(hkey);
        }
    }
    // Also check WinGetPackageIdentifier exact match across all uninstall entries (slower but exact)
    map
}



/// Query installed version via `winget list --id <id> --exact` which is exact and handles Store/ARP
pub fn query_installed_version(id: &str, source: &str) -> Option<String> {
    let winget = win::find_winget().ok()?;
    let args: Vec<String> = [
        "list", "--id", id, "--exact", "--source", source, "--output-locale", "en-US",
        "--disable-interactivity", "--accept-source-agreements",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    let out = win::run_process(&winget, &args, 45, &[]).ok()?;
    let cands = parse_upgrade_table(&out.stdout, source);
    for c in cands {
        if c.id.eq_ignore_ascii_case(id) && !c.version.is_empty() {
            return Some(c.version);
        }
    }
    // Fallback: parse list table (Name | Id | Version)
    for line in strip_ansi(&out.stdout).lines() {
        let toks: Vec<&str> = line.split_whitespace().collect();
        if toks.len() < 3 {
            continue;
        }
        for i in (1..toks.len() - 1).rev() {
            if toks[i].eq_ignore_ascii_case(id) {
                let v = toks[i + 1];
                if !matches!(v.to_ascii_lowercase().as_str(), "unknown" | "n/a" | "-") && v.chars().any(|c| c.is_ascii_digit()) {
                    return Some(v.to_string());
                }
            }
        }
    }
    None
}

// -------------------- ARP lookup by matching id / name --------------------

pub fn lookup_arp_scope(id: &str, name: &str) -> (String, String, String) {
    // Returns (scope, version, install_location_or_icon)
    use windows::core::PCWSTR;
    use windows::Win32::System::Registry::*;
    let id_lower = id.to_ascii_lowercase();
    // Strip version from display name like "WinRAR 7.23 (64-bit)" -> "WinRAR"
    let base_name: String = {
        let re = Regex::new(r"(?i)^\s*(.{2,40}?)\s+\d+\.\d+.*$").unwrap();
        re.captures(name)
            .and_then(|c| c.get(1))
            .map(|m| m.as_str().trim().to_string())
            .unwrap_or_else(|| name.to_string())
    };
    let mut best_scope = "Unknown".to_string();
    let mut best_ver = String::new();
    let mut best_loc = String::new();
    let wide_str = |s: &str| -> Vec<u16> { s.encode_utf16().chain(std::iter::once(0)).collect() };

    unsafe {
        for (hive, base_sub) in uninstall_roots() {
            let scope = if hive.0 == HKEY_CURRENT_USER.0 { "User" } else { "Machine" };
            for flag in [KEY_READ | KEY_WOW64_64KEY, KEY_READ] {
                let mut hkey = HKEY::default();
                let sub_w = wide_str(base_sub);
                if RegOpenKeyExW(hive, PCWSTR(sub_w.as_ptr()), Some(0), flag, &mut hkey).is_err() {
                    continue;
                }
                let mut idx = 0u32;
                loop {
                    let mut name_buf = [0u16; 512];
                    let mut name_len = name_buf.len() as u32;
                    if RegEnumKeyExW(
                        hkey,
                        idx,
                        Some(windows::core::PWSTR(name_buf.as_mut_ptr())),
                        &mut name_len,
                        None,
                        None,
                        None,
                        None,
                    )
                    .is_err()
                    {
                        break;
                    }
                    idx += 1;
                    let key_name = String::from_utf16_lossy(&name_buf[..name_len as usize]);
                    let full_w = wide_str(&format!("{base_sub}\\{key_name}"));
                    let mut sub_h = HKEY::default();
                    if RegOpenKeyExW(hive, PCWSTR(full_w.as_ptr()), Some(0), flag, &mut sub_h).is_err() {
                        continue;
                    }
                    let read_prop = |val: &str| -> String {
                        let vn = wide_str(val);
                        let mut buf = [0u16; 1024];
                        let mut sz = (buf.len() * 2) as u32;
                        if RegQueryValueExW(
                            sub_h,
                            PCWSTR(vn.as_ptr()),
                            None,
                            None,
                            Some(buf.as_mut_ptr() as *mut u8),
                            Some(&mut sz),
                        )
                        .is_ok()
                            && sz >= 2
                        {
                            let n = (sz as usize / 2).min(buf.len());
                            let sl = &buf[..n];
                            let end = sl.iter().position(|&c| c == 0).unwrap_or(n);
                            String::from_utf16_lossy(&sl[..end]).trim().to_string()
                        } else {
                            String::new()
                        }
                    };
                    // Check WinGetPackageIdentifier first
                    let wpid = read_prop("WinGetPackageIdentifier");
                    let exact_id = key_name.eq_ignore_ascii_case(id)
                        || (!wpid.is_empty() && wpid.eq_ignore_ascii_case(id));
                    let disp_name = read_prop("DisplayName");
                    let clean_disp = {
                        let re = Regex::new(r"\s+\d+\.\d+.*$").unwrap();
                        re.replace(&disp_name, "").trim().to_string()
                    };
                    let name_match = !base_name.is_empty()
                        && (disp_name.eq_ignore_ascii_case(name)
                            || clean_disp.eq_ignore_ascii_case(&base_name));
                    if exact_id || (key_name.to_ascii_lowercase().contains(&id_lower) && !id_lower.is_empty()) || name_match {
                        let ver = read_prop("DisplayVersion");
                        let loc = read_prop("InstallLocation");
                        let icon = read_prop("DisplayIcon");
                        if exact_id {
                            let _ = RegCloseKey(sub_h);
                            let _ = RegCloseKey(hkey);
                            return (scope.to_string(), ver, if loc.is_empty() { icon } else { loc });
                        }
                        if best_scope == "Unknown" {
                            best_scope = scope.to_string();
                            best_ver = ver;
                            best_loc = if loc.is_empty() { icon } else { loc };
                        }
                    }
                    let _ = RegCloseKey(sub_h);
                }
                let _ = RegCloseKey(hkey);
            }
        }
    }
    (best_scope, best_ver, best_loc)
}

// -------------------- Manifest / show inspection & silent safety --------------------

#[derive(Debug, Default, Clone)]
pub struct ShowInfo {
    pub id: String,
    pub version: String,
    pub publisher: String,
    pub arch: Vec<String>,
    pub installer_types: Vec<String>,
    pub hashes: Vec<String>,
    pub silent_switches: Vec<String>,
    pub scope_raw: String,
    pub elevation_required: Option<bool>,
}

pub fn parse_show_output(text: &str) -> ShowInfo {
    let clean = strip_ansi(text);
    let mut info = ShowInfo::default();
    let mut section = String::new();
    for raw in clean.lines() {
        let line = raw.trim_end_matches('\r');
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if !line.starts_with(' ') && !line.starts_with('\t') && trimmed.ends_with(':') {
            section = trimmed.trim_end_matches(':').to_ascii_lowercase();
            continue;
        }
        if section == "installer" || section.starts_with("install") {
            if let Some(rest) = trimmed.strip_prefix("Installer Type:") {
                let t = rest.trim().to_ascii_lowercase();
                if !info.installer_types.contains(&t) {
                    info.installer_types.push(t);
                }
            } else if let Some(rest) = trimmed.strip_prefix("Installer SHA256:") {
                let h = rest.trim().to_ascii_lowercase();
                if h.len() == 64 {
                    info.hashes.push(h);
                }
            } else if let Some(rest) = trimmed.strip_prefix("Architecture:") {
                info.arch.push(rest.trim().to_ascii_lowercase());
            } else if let Some(rest) = trimmed.strip_prefix("Scope:") {
                info.scope_raw = rest.trim().to_ascii_lowercase();
            } else if let Some(rest) = trimmed.strip_prefix("Elevation Requirement:") {
                let v = rest.trim().to_ascii_lowercase();
                info.elevation_required = Some(!v.contains("none"));
            } else if trimmed.starts_with("Silent:") || trimmed.starts_with("SilentWithProgress:") {
                let v = trimmed.split_once(':').map(|x| x.1.trim()).unwrap_or("");
                if !v.is_empty() && !info.silent_switches.contains(&v.to_string()) {
                    info.silent_switches.push(v.to_string());
                }
            }
        } else {
            if let Some(rest) = trimmed.strip_prefix("Publisher:") {
                if info.publisher.is_empty() {
                    info.publisher = rest.trim().to_string();
                }
            } else if let Some(rest) = trimmed.strip_prefix("Version:") {
                if info.version.is_empty() {
                    info.version = rest.trim().to_string();
                }
            }
        }
    }
    info
}

pub fn is_exe_silent_in_manifest(info: &ShowInfo, trusted_ids: &[String], id: &str) -> bool {
    if trusted_ids.iter().any(|t| t.eq_ignore_ascii_case(id)) {
        return true;
    }
    // Some installers publish custom silent switches via winget manifest switches
    !info.silent_switches.is_empty()
}

fn admin_mode_hint() -> bool {
    crate::model::Config::load().map(|c| c.elevation.enabled).unwrap_or(false)
        || crate::win::query_task(crate::win::TASK_NAME)
            .map(|t| t.exists && t.run_level == "Highest")
            .unwrap_or(false)
}

pub fn host_is_arm64() -> bool {
    std::env::consts::ARCH == "aarch64"
        || std::env::var("PROCESSOR_ARCHITEW6432")
            .map(|s| s.eq_ignore_ascii_case("arm64"))
            .unwrap_or(false)
}

pub fn arch_mismatches_host(arches: &[String]) -> bool {
    if arches.is_empty() {
        return false;
    }
    let is_arm = host_is_arm64();
    arches.iter().all(|a| {
        let l = a.to_ascii_lowercase();
        if is_arm {
            !(l.contains("arm64") || l.contains("arm64ec") || l.contains("neutral") || l == "any")
        } else {
            !(l.contains("x64") || l.contains("x86") || l.contains("neutral") || l == "any" || l.contains("amd64"))
        }
    })
}

pub fn inspect_install_plan(cand: &Candidate, cfg: &Config) -> InstallPlan {
    let trusted_ids = crate::model::load_trusted_ids();
    let user_trusted = trusted_ids.iter().any(|t| t.eq_ignore_ascii_case(&cand.id));
    let winget = match win::find_winget() {
        Ok(w) => w,
        Err(_e) => {
            return InstallPlan {
                scope: "Unknown".into(),
                installer_types: vec![],
                silent_safe: false,
                capability: "blocked".into(),
                reason_code: "winget_missing".into(),
                publisher: String::new(),
                hashes: vec![],
                arch: String::new(),
            };
        }
    };
    let args: Vec<String> = [
        "show", "--id", cand.id.as_str(), "--exact", "--version", cand.available.as_str(),
        "--source", cand.source.as_str(), "--output-locale", "en-US",
        "--disable-interactivity", "--accept-source-agreements",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    let out = win::run_process(&winget, &args, 60, &[]);
    let (info, ok) = match out {
        Ok(o) => (parse_show_output(&o.stdout), o.code == 0),
        Err(_) => (ShowInfo::default(), false),
    };
    if !ok || info.installer_types.is_empty() {
        // Fallback to winget upgrade --manifest / info when --version is unavailable
        return InstallPlan {
            scope: "Unknown".into(),
            installer_types: vec![],
            silent_safe: false,
            capability: "unknown".into(),
            reason_code: "manifest_unverified".into(),
            publisher: info.publisher,
            hashes: info.hashes,
            arch: String::new(),
        };
    }

    // Determine scope: ARP first (authoritative for installed copy), then manifest scope, then elevation flag
    let (arp_scope, _, _) = lookup_arp_scope(&cand.id, &cand.name);
    let scope = if cand.source == "msstore" {
        "Unknown".to_string()
    } else if arp_scope != "Unknown" {
        arp_scope
    } else if info.scope_raw == "machine" {
        "Machine".into()
    } else if info.scope_raw == "user" {
        "User".into()
    } else if info.elevation_required == Some(true) {
        "Machine".into()
    } else if info.elevation_required == Some(false) {
        "User".into()
    } else if admin_mode_hint() {
        // In admin mode, undeclared scope defaults to machine-level package handling
        "Machine".into()
    } else {
        "User".into()
    };

    if arch_mismatches_host(&info.arch) {
        return InstallPlan {
            scope,
            installer_types: info.installer_types,
            silent_safe: false,
            capability: "blocked".into(),
            reason_code: "arch_mismatch".into(),
            publisher: info.publisher,
            hashes: info.hashes,
            arch: info.arch.join(","),
        };
    }

    let allowed_types = &cfg.winget.allowed_silent_installer_types;
    let mut all_types_allowed = true;
    let mut has_exe = false;
    for t in &info.installer_types {
        let tl = t.to_ascii_lowercase();
        if tl == "exe" || tl == "inno" || tl == "nullsoft" || tl == "nsis" || tl == "burn" || tl == "installshield" {
            has_exe = tl == "exe" || has_exe;
        }
        if !allowed_types.iter().any(|a| a.eq_ignore_ascii_case(&tl)) {
            all_types_allowed = false;
        }
    }
    if has_exe && user_trusted {
        all_types_allowed = true;
    }

    let silent_safe = all_types_allowed || user_trusted || is_exe_silent_in_manifest(&info, &trusted_ids, &cand.id);
    let (capability, reason) = if silent_safe {
        if user_trusted && has_exe {
            ("user_trusted".to_string(), "user_trusted".to_string())
        } else {
            ("manifest".to_string(), String::new())
        }
    } else {
        ("blocked".to_string(), "untrusted_installer".to_string())
    };

    InstallPlan {
        scope,
        installer_types: info.installer_types,
        silent_safe,
        capability,
        reason_code: reason,
        publisher: info.publisher,
        hashes: info.hashes,
        arch: info.arch.join(","),
    }
}



// -------------------- Scope / policy evaluation (pure & testable) --------------------

pub fn policy_skip_reason(
    id: &str,
    name: &str,
    source: &str,
    scope: &str,
    admin_mode: bool,
    cfg: &Config,
) -> Option<String> {
    if !valid_pkg_id(id) || id.contains('*') {
        return Some("invalid_id".into());
    }
    if cfg.winget.excluded_sources.iter().any(|s| s.eq_ignore_ascii_case(source)) {
        return Some("excluded_source".into());
    }
    if !cfg.winget.sources.iter().any(|s| s.eq_ignore_ascii_case(source)) {
        return Some("source_disabled".into());
    }
    if !cfg.winget.include_ids.is_empty()
        && !cfg.winget.include_ids.iter().any(|p| wildcard_match(p, id))
    {
        return Some("not_included".into());
    }
    if cfg.winget.exclude_ids.iter().any(|p| wildcard_match(p, id)) {
        return Some("excluded_id".into());
    }
    for pat in &cfg.winget.exclude_name_patterns {
        if let Ok(re) = Regex::new(pat) {
            if re.is_match(name) {
                return Some("excluded_name".into());
            }
        }
    }
    if scope == "Machine" && !admin_mode {
        return Some("scope_machine".into());
    }
    if scope == "Unknown" && cfg.winget.skip_unknown_scope && source == "msstore" {
        return Some("scope_unknown".into());
    }
    None
}

pub fn build_upgrade_args(cand: &Candidate, plan: &InstallPlan, admin_mode: bool) -> Vec<String> {
    let mut args: Vec<String> = vec!["upgrade".into(), "--id".into(), cand.id.clone(), "--exact".into()];
    if !cand.available.is_empty() && !cand.available.eq_ignore_ascii_case("unknown") {
        args.push("--version".into());
        args.push(cand.available.clone());
    }
    args.extend(["--source".into(), cand.source.clone(), "--silent".into()]);
    if cand.source != "msstore" {
        if plan.scope == "Machine" {
            if admin_mode {
                args.extend(["--scope".into(), "machine".into()]);
            }
        } else if plan.scope == "User" {
            args.extend(["--scope".into(), "user".into()]);
        } else if !admin_mode {
            // Unknown scope under non-elevated run: try user scope first to avoid triggering UAC
            args.extend(["--scope".into(), "user".into()]);
        }
    }
    for extra in [
        "--accept-package-agreements",
        "--accept-source-agreements",
        "--disable-interactivity",
        "--output-locale",
        "en-US",
    ] {
        args.push(extra.into());
    }
    args
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_basic_table() {
        let sample = "Name                                            Id                             Version         Available       Source\n----------------------------------------------------------------------------------------------------------------------\n微信                                            Tencent.WeChat.Universal       4.2.2.8         4.2.2.13        winget\n图吧工具箱CE (x64)                              luolangaga.tubatools           2.0.0           2.0.1           winget\nlolPing 0.5.1                                   darrenprx.lolPing              0.5.1           0.6.1           winget\n11 upgrades available.\n";
        let v = parse_upgrade_table(sample, "winget");
        assert_eq!(v.len(), 3, "got: {:?}", v);
        assert_eq!(v[0].id, "Tencent.WeChat.Universal");
        assert_eq!(v[1].id, "luolangaga.tubatools");
        assert_eq!(v[2].available, "0.6.1");
    }

    #[test]
    fn window_and_version() {
        assert_eq!(
            compare_versions("1.2.3", "1.2.10"),
            Some(std::cmp::Ordering::Less)
        );
        assert!(is_no_updates_output("No installed package found matching input criteria."));
    }
}
