// SPDX-License-Identifier: Apache-2.0
//
// Per-application routing table for the desktop client.
//
// The table lives in the system temp directory so local routing helpers can
// open it without going through the backend API. Columns are PID, Name, Rule
// (Rule is "direct" or "proxy"). The monitor keeps it in sync with live PIDs;
// `Name` is the window title when the process has a visible window and the
// process name otherwise. Matching accepts either a PID or a name that is at
// least 90% similar to the process/window name.

use anyhow::Result;
use rusqlite::{params, Connection};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

const DB_NAME: &str = "routing.db";
const POLL_INTERVAL: Duration = Duration::from_secs(1);

pub struct Handle {
    stop: Arc<AtomicBool>,
    join: Option<std::thread::JoinHandle<()>>,
    path: PathBuf,
}

impl Handle {
    pub fn path(&self) -> &PathBuf { &self.path }

    pub fn stop(mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(join) = self.join.take() {
            let _ = join.join();
        }
        let _ = std::fs::remove_file(&self.path);
        let _ = std::fs::remove_file(self.path.with_extension("db-wal"));
        let _ = std::fs::remove_file(self.path.with_extension("db-shm"));
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
    }
}

#[derive(Clone, Debug)]
struct ProcessInfo {
    pid: u32,
    process_name: String,
    window_name: Option<String>,
}

pub fn db_path() -> PathBuf {
    std::env::temp_dir().join(DB_NAME)
}

pub fn start(mode: &str, apps: &[String]) -> Result<Handle> {
    let mode = normalize_mode(mode);
    let apps: Vec<String> = apps.iter().map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty()).collect();
    let path = db_path();
    let _ = std::fs::remove_file(&path);
    let mut conn = Connection::open(&path)?;
    conn.execute_batch(
        "PRAGMA journal_mode=DELETE;\
         CREATE TABLE IF NOT EXISTS routing (\
           PID INTEGER PRIMARY KEY,\
           Name TEXT NOT NULL,\
           Rule TEXT NOT NULL CHECK(Rule IN ('direct','proxy'))\
         );",
    )?;
    rewrite(&mut conn, &mode, &apps)?;

    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    let thread_path = path.clone();
    let join = std::thread::spawn(move || {
        while !flag.load(Ordering::Acquire) {
            std::thread::sleep(POLL_INTERVAL);
            if flag.load(Ordering::Acquire) { break; }
            if rewrite(&mut conn, &mode, &apps).is_err() {
                break;
            }
        }
        drop(conn);
        let _ = std::fs::remove_file(thread_path);
    });
    log::info!("[ROUTING] app routing database: {}", path.display());
    Ok(Handle { stop, join: Some(join), path })
}

fn rewrite(conn: &mut Connection, mode: &str, apps: &[String]) -> Result<()> {
    let processes = list_processes();
    let tx = conn.transaction()?;
    tx.execute("DELETE FROM routing", [])?;
    {
        let mut insert = tx.prepare(
            "INSERT OR REPLACE INTO routing (PID, Name, Rule) VALUES (?1, ?2, ?3)",
        )?;
        for process in processes {
            let name = process.window_name.clone()
                .filter(|value| !value.trim().is_empty())
                .unwrap_or_else(|| process.process_name.clone());
            let rule = rule_for(mode, apps, &process);
            insert.execute(params![process.pid as i64, name, rule])?;
        }
    }
    tx.commit()?;
    Ok(())
}

fn normalize_mode(mode: &str) -> String {
    if mode.trim().eq_ignore_ascii_case("whitelist") {
        "whitelist".into()
    } else {
        "blacklist".into()
    }
}

fn rule_for(mode: &str, apps: &[String], process: &ProcessInfo) -> &'static str {
    let listed = apps.iter().any(|entry| matches_entry(entry, process));
    if mode == "whitelist" {
        if listed { "proxy" } else { "direct" }
    } else if listed {
        "direct"
    } else {
        "proxy"
    }
}

fn matches_entry(entry: &str, process: &ProcessInfo) -> bool {
    let entry = entry.trim();
    if entry.is_empty() { return false; }
    if let Ok(pid) = entry.parse::<u32>() {
        return pid == process.pid;
    }
    name_matches(entry, &process.process_name)
        || process.window_name.as_deref()
            .is_some_and(|window| name_matches(entry, window))
}

fn name_matches(needle: &str, candidate: &str) -> bool {
    let needle = normalize_name(needle);
    let candidate = normalize_name(candidate);
    if needle.is_empty() || candidate.is_empty() { return false; }
    if needle == candidate {
        return true;
    }
    similarity(&needle, &candidate) >= 0.9
}

fn normalize_name(value: &str) -> String {
    let mut value = value.trim().to_lowercase();
    if let Some(stripped) = value.strip_suffix(".exe") {
        value = stripped.to_string();
    }
    value.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn similarity(a: &str, b: &str) -> f64 {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let longest = a.len().max(b.len());
    if longest == 0 { return 1.0; }
    let mut previous: Vec<usize> = (0..=b.len()).collect();
    let mut current = vec![0usize; b.len() + 1];
    for (i, ca) in a.iter().enumerate() {
        current[0] = i + 1;
        for (j, cb) in b.iter().enumerate() {
            let cost = usize::from(ca != cb);
            current[j + 1] = (previous[j + 1] + 1)
                .min(current[j] + 1)
                .min(previous[j] + cost);
        }
        std::mem::swap(&mut previous, &mut current);
    }
    1.0 - (previous[b.len()] as f64 / longest as f64)
}

#[cfg(target_os = "linux")]
fn list_processes() -> Vec<ProcessInfo> {
    use std::collections::HashMap;
    let windows = linux_window_titles();
    let mut result = Vec::new();
    let Ok(entries) = std::fs::read_dir("/proc") else { return result; };
    for entry in entries.flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|s| s.parse::<u32>().ok()) else {
            continue;
        };
        let comm = std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .map(|s| s.trim().to_string()).unwrap_or_default();
        let exe = std::fs::read_link(format!("/proc/{pid}/exe")).ok();
        let exe_name = exe.as_ref().and_then(|path| path.file_name())
            .and_then(|name| name.to_str()).unwrap_or("");
        let process_name = if !exe_name.is_empty() { exe_name.to_string() } else { comm };
        if process_name.is_empty() { continue; }
        result.push(ProcessInfo {
            pid,
            process_name,
            window_name: windows.get(&pid).cloned(),
        });
    }
    result
}

#[cfg(target_os = "linux")]
fn linux_window_titles() -> std::collections::HashMap<u32, String> {
    use std::collections::HashMap;
    let mut result = HashMap::new();
    let Ok(output) = std::process::Command::new("wmctrl").arg("-lp").output() else {
        return result;
    };
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        // 0x...  desktop  PID  hostname  window title
        let mut parts = line.split_whitespace();
        let _window = parts.next();
        let _desktop = parts.next();
        let Some(pid) = parts.next().and_then(|v| v.parse::<u32>().ok()) else {
            continue;
        };
        let _host = parts.next();
        let title: Vec<&str> = parts.collect();
        if !title.is_empty() {
            result.entry(pid).or_insert_with(|| title.join(" "));
        }
    }
    result
}

#[cfg(target_os = "macos")]
fn list_processes() -> Vec<ProcessInfo> {
    let output = std::process::Command::new("ps")
        .args(["-axo", "pid=,comm="])
        .output();
    let Ok(output) = output else { return Vec::new(); };
    let mut result = Vec::new();
    for line in String::from_utf8_lossy(&output.stdout).lines() {
        let mut parts = line.trim().splitn(2, char::is_whitespace);
        let Some(pid) = parts.next().and_then(|v| v.parse::<u32>().ok()) else { continue; };
        let path = parts.next().map(str::trim).unwrap_or("");
        let name = path.rsplit('/').next().unwrap_or(path).trim();
        if !name.is_empty() {
            result.push(ProcessInfo { pid, process_name: name.to_string(), window_name: None });
        }
    }
    result
}

#[cfg(target_os = "windows")]
fn list_processes() -> Vec<ProcessInfo> {
    windows_impl::list_processes()
}

#[cfg(target_os = "windows")]
mod windows_impl {
    use super::ProcessInfo;
    use std::collections::HashMap;

    type Handle = isize;
    const INVALID_HANDLE_VALUE: Handle = -1;
    const TH32CS_SNAPPROCESS: u32 = 0x2;
    const GW_OWNER: u32 = 4;

    #[repr(C)]
    struct PROCESSENTRY32W {
        dw_size: u32,
        cnt_usage: u32,
        th32_process_id: u32,
        th32_default_heap_id: usize,
        th32_module_id: u32,
        cnt_threads: u32,
        th32_parent_process_id: u32,
        pc_pri_class_base: i32,
        dw_flags: u32,
        sz_exe_file: [u16; 260],
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn CreateToolhelp32Snapshot(flags: u32, process_id: u32) -> Handle;
        fn Process32FirstW(snapshot: Handle, entry: *mut PROCESSENTRY32W) -> i32;
        fn Process32NextW(snapshot: Handle, entry: *mut PROCESSENTRY32W) -> i32;
        fn CloseHandle(handle: Handle) -> i32;
    }

    #[link(name = "user32")]
    extern "system" {
        fn EnumWindows(callback: unsafe extern "system" fn(isize, isize) -> i32, lparam: isize) -> i32;
        fn IsWindowVisible(hwnd: isize) -> i32;
        fn GetWindow(hwnd: isize, command: u32) -> isize;
        fn GetWindowThreadProcessId(hwnd: isize, process_id: *mut u32) -> u32;
        fn GetWindowTextLengthW(hwnd: isize) -> i32;
        fn GetWindowTextW(hwnd: isize, buffer: *mut u16, capacity: i32) -> i32;
    }

    fn wide_string(buffer: &[u16]) -> String {
        let end = buffer.iter().position(|&c| c == 0).unwrap_or(buffer.len());
        String::from_utf16_lossy(&buffer[..end])
    }

    unsafe extern "system" fn collect_window(hwnd: isize, lparam: isize) -> i32 {
        if IsWindowVisible(hwnd) == 0 || GetWindow(hwnd, GW_OWNER) != 0 {
            return 1;
        }
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, &mut pid);
        if pid == 0 { return 1; }
        let length = GetWindowTextLengthW(hwnd);
        if length <= 0 { return 1; }
        let mut buffer = vec![0u16; length as usize + 1];
        GetWindowTextW(hwnd, buffer.as_mut_ptr(), buffer.len() as i32);
        let title = wide_string(&buffer);
        if title.trim().is_empty() { return 1; }
        let titles = &mut *(lparam as *mut HashMap<u32, String>);
        titles.entry(pid).or_insert(title);
        1
    }

    pub fn list_processes() -> Vec<ProcessInfo> {
        let mut windows: HashMap<u32, String> = HashMap::new();
        unsafe {
            EnumWindows(collect_window, &mut windows as *mut _ as isize);
        }
        let mut result = Vec::new();
        unsafe {
            let snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
            if snapshot == INVALID_HANDLE_VALUE { return result; }
            let mut entry: PROCESSENTRY32W = std::mem::zeroed();
            entry.dw_size = std::mem::size_of::<PROCESSENTRY32W>() as u32;
            let mut ok = Process32FirstW(snapshot, &mut entry) != 0;
            while ok {
                let name = wide_string(&entry.sz_exe_file);
                if !name.is_empty() {
                    result.push(ProcessInfo {
                        pid: entry.th32_process_id,
                        process_name: name,
                        window_name: windows.get(&entry.th32_process_id).cloned(),
                    });
                }
                ok = Process32NextW(snapshot, &mut entry) != 0;
            }
            CloseHandle(snapshot);
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn creates_the_temp_routing_database_with_pid_name_rule_and_removes_it() {
        let handle = start("whitelist", &["Steam".to_string()]).unwrap();
        let path = handle.path().clone();
        let conn = Connection::open(&path).unwrap();
        let columns: Vec<String> = conn
            .prepare("PRAGMA table_info(routing)")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(1))
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert_eq!(columns, vec!["PID", "Name", "Rule"]);
        let rows: i64 = conn.query_row("SELECT COUNT(*) FROM routing", [], |row| row.get(0)).unwrap();
        assert!(rows >= 1);
        drop(conn);
        handle.stop();
        assert!(!path.exists());
    }

    #[test]
    fn blacklist_routes_listed_apps_direct_and_the_rest_proxy() {
        let info = ProcessInfo { pid: 10, process_name: "steam.exe".into(), window_name: Some("Steam".into()) };
        let apps = vec!["Steam".to_string()];
        assert_eq!(rule_for("blacklist", &apps, &info), "direct");
        assert_eq!(rule_for("whitelist", &apps, &info), "proxy");
        let other = ProcessInfo { pid: 11, process_name: "notepad.exe".into(), window_name: Some("Notepad".into()) };
        assert_eq!(rule_for("blacklist", &apps, &other), "proxy");
        assert_eq!(rule_for("whitelist", &apps, &other), "direct");
    }

    #[test]
    fn names_match_at_ninety_percent_and_numeric_entries_match_pid() {
        assert!(name_matches("steam", "steam"));
        assert!(name_matches("steam", "steam.exe"));
        assert!(name_matches("steamwebhelper", "steamwebhelpe"));
        assert!(!name_matches("steam", "stean"));
        assert!(!name_matches("steam", "notepad"));
        let info = ProcessInfo { pid: 42, process_name: "chrome.exe".into(), window_name: Some("Chrome".into()) };
        assert!(matches_entry("42", &info));
        assert!(!matches_entry("43", &info));
    }
}
