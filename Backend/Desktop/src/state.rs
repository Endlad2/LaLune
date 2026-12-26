// SPDX-License-Identifier: Apache-2.0
//
// Глобальное состояние демона.

use anyhow::{anyhow, Result};
use parking_lot::{Mutex, RwLock};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::Notify;

use crate::config::{ConfigItem, ConfigStore};
use crate::core_manager::CoreProcess;
use crate::events::EventBus;
use crate::lua_runtime::LuaRuntime;
use crate::settings::Settings;
use crate::vpn::VpnRuntime;

/// Files the backend owns in the data directory and can safely carry over.
const MIGRATED_FILES: [&str; 7] = [
    "configs.db",
    "settings.json",
    "token.json",
    "session.wb-session",
    "selected_config_id.txt",
    "logs_config_id.txt",
    "device_id.json",
];

/// Cores that were downloaded into the old directory. Copying them avoids a
/// pointless re-download after the directory moves.
#[cfg(not(target_os = "windows"))]
const MIGRATED_CORES: [&str; 7] = [
    "tots-client",
    "csqtt-core",
    "csqtt-219",
    "csqttr-core",
    "rovs-core",
    "wdtt-core",
    "wintun.dll",
];

/// Give the data directory back to the user who started the app.
///
/// The backend runs elevated, so everything it creates would otherwise belong to
/// root: the user could not write `session.wb-session` next to it, nor remove an
/// old installation. Only the directory itself and the files the backend owns
/// are adopted; the MAX browser profile and the core's copy stay with their own
/// owners.
#[cfg(not(target_os = "windows"))]
fn adopt_ownership(app_dir: &std::path::Path) {
    let Some(uid) = session_user_uid() else { return; };
    let chown = |path: &std::path::Path| {
        if path.exists() {
            let _ = std::os::unix::fs::chown(path, Some(uid), Some(uid));
        }
    };
    chown(app_dir);
    for name in [
        "configs.db",
        "settings.json",
        "token.json",
        "session.wb-session",
        "logs.log",
        "LaLuneManager.log",
        "selected_config_id.txt",
        "logs_config_id.txt",
        "device_id.json",
    ] {
        chown(&app_dir.join(name));
    }
}

/// Copy the data that was written while the backend used root's `HOME`.
///
/// Before the app directory followed the GUI user, pkexec made the backend
/// create `/root/.la-lune`: the saved configs, settings and VK token ended up
/// there. Moving the directory would silently look like "no configs", so the
/// first start with the corrected path imports that data once.
#[cfg(not(target_os = "windows"))]
fn migrate_from_root_home(app_dir: &std::path::Path) {
    if app_dir.join("configs.db").exists() {
        return;
    }
    let Some(root_home) = dirs::home_dir() else { return; };
    let source = root_home.join(".la-lune");
    if source == app_dir {
        return;
    }
    import_data(&source, app_dir, session_user_uid());
}

/// Copies the backend-owned files from `source` into `app_dir`.
#[cfg(not(target_os = "windows"))]
fn import_data(source: &std::path::Path, app_dir: &std::path::Path, uid: Option<u32>) {
    if source == app_dir || !source.join("configs.db").exists() {
        return;
    }
    for name in MIGRATED_FILES {
        let from = source.join(name);
        if !from.is_file() {
            continue;
        }
        let to = app_dir.join(name);
        if to.exists() {
            continue;
        }
        if std::fs::copy(&from, &to).is_ok() {
            if let Some(uid) = uid {
                let _ = std::os::unix::fs::chown(&to, Some(uid), Some(uid));
            }
            log::info!("[INFO] imported {} from {}", name, from.display());
        }
    }
    for name in MIGRATED_CORES {
        let from = source.join(name);
        let to = app_dir.join(name);
        if !from.is_file() || to.exists() {
            continue;
        }
        if std::fs::copy(&from, &to).is_ok() {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&to, std::fs::Permissions::from_mode(0o755));
            if let Some(uid) = uid {
                let _ = std::os::unix::fs::chown(&to, Some(uid), Some(uid));
            }
            log::info!("[INFO] imported core {}", name);
        }
    }
    // LATEST markers keep an already downloaded core from being fetched again.
    if let Ok(entries) = std::fs::read_dir(&source) {
        for entry in entries.flatten() {
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if !name.starts_with("LATEST.") {
                continue;
            }
            let to = app_dir.join(name.as_ref());
            if !to.exists() && std::fs::copy(entry.path(), &to).is_ok() {
                if let Some(uid) = uid {
                    let _ = std::os::unix::fs::chown(&to, Some(uid), Some(uid));
                }
            }
        }
    }
}

pub struct AppState {
    pub app_dir: PathBuf,
    pub configs_path: PathBuf,
    pub settings_path: PathBuf,
    pub logs_path: PathBuf,
    pub logs_config_id_path: PathBuf,
    pub logs_config_id: Mutex<Option<i64>>,
    pub selected_config_path: PathBuf,
    pub token_path: PathBuf,
    pub core_path: PathBuf,

    pub events: EventBus,
    pub settings: RwLock<Settings>,
    pub selected_config: RwLock<Option<ConfigItem>>,
    pub configs: ConfigStore,

    pub vpn: Arc<VpnRuntime>,
    pub app_routing: Mutex<Option<crate::app_routing::Handle>>,
    pub core: Mutex<Option<CoreProcess>>,

    pub logs: Mutex<Vec<String>>,
    pub active_vk_call_ids: Mutex<Vec<String>>,
    pub core_downloading: Mutex<bool>,
    pub deploy_busy: Mutex<bool>,
    pub deploy_log: Mutex<String>,
    pub smarttunnel_running: Mutex<bool>,

    pub socks5: Mutex<Option<tokio::task::JoinHandle<()>>>,
    /// Порт, который реально слушает SOCKS5 (0 = не запущен).
    pub socks5_port: RwLock<u16>,

    pub lua: Mutex<Option<Arc<LuaRuntime>>>,

    shutdown: Notify,
}

/// The data directory of the GUI user.
///
/// On Linux the GUI elevates the backend with pkexec/sudo, which resets `HOME`
/// to `/root`. Without an override the backend would then read a *different*
/// `~/.la-lune` than the app: the MAX binding, the WB Chat session, the saved
/// configs and the downloaded core would all appear missing. The runner passes
/// `LALUNE_APP_DIR`, and `PKEXEC_UID`/`SUDO_UID` cover a runner that does not.
pub fn app_dir() -> Result<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        // The Windows runner stores its backend in %APPDATA%; respect the
        // same environment path here, including redirected roaming profiles.
        if let Some(dir) = std::env::var_os("LALUNE_APP_DIR").filter(|value| !value.is_empty()) {
            return Ok(PathBuf::from(dir));
        }
        let dir = std::env::var_os("APPDATA")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(dirs::data_dir)
            .ok_or_else(|| anyhow!("cannot resolve APPDATA"))?
            .join(".la-lune");
        Ok(dir)
    }
    #[cfg(not(target_os = "windows"))]
    {
        if let Some(dir) = std::env::var_os("LALUNE_APP_DIR").filter(|value| !value.is_empty()) {
            return Ok(PathBuf::from(dir));
        }
        // Elevation dropped the original HOME: recover the GUI user's one.
        // The data directory itself may not exist yet (fresh install), so only
        // the home directory is required.
        if let Some(home) = session_user_home() {
            if home.is_dir() {
                return Ok(home.join(".la-lune"));
            }
        }
        let dir = dirs::home_dir()
            .ok_or_else(|| anyhow!("cannot resolve HOME"))?
            .join(".la-lune");
        Ok(dir)
    }
}

/// Home directory of the user who elevated this process, if any.
///
/// `PKEXEC_UID` is set by pkexec and `SUDO_UID` by sudo; both are only trusted
/// while the process really runs as root.
#[cfg(not(target_os = "windows"))]
pub fn session_user_home() -> Option<PathBuf> {
    if unsafe { libc::geteuid() } != 0 {
        return None;
    }
    let uid = ["PKEXEC_UID", "SUDO_UID"]
        .iter()
        .find_map(|name| std::env::var(name).ok())
        .and_then(|value| value.trim().parse::<u32>().ok())?;
    if uid == 0 {
        return None;
    }
    // Read the passwd database directly: no libc getpwuid state, no allocation
    // rules and it also works in a stripped container.
    let passwd = std::fs::read_to_string("/etc/passwd").ok()?;
    home_of_uid(&passwd, uid)
}

/// UID of the user who elevated this process, if any.
#[cfg(not(target_os = "windows"))]
pub fn session_user_uid() -> Option<u32> {
    if unsafe { libc::geteuid() } != 0 {
        return None;
    }
    ["PKEXEC_UID", "SUDO_UID"]
        .iter()
        .find_map(|name| std::env::var(name).ok())
        .and_then(|value| value.trim().parse::<u32>().ok())
        .filter(|uid| *uid != 0)
}

/// Home directory of `uid` in the passwd database text.
#[cfg(not(target_os = "windows"))]
fn home_of_uid(passwd: &str, uid: u32) -> Option<PathBuf> {
    passwd.lines().find_map(|line| {
        let mut fields = line.split(':');
        let _name = fields.next()?;
        let _password = fields.next()?;
        let id = fields.next()?.parse::<u32>().ok()?;
        let _gid = fields.next()?;
        let _gecos = fields.next()?;
        let home = fields.next()?;
        (id == uid && !home.is_empty() && home != "/").then(|| PathBuf::from(home))
    })
}

// Install packaged cores into the same data directory used by the download API.
// Run in the backend (not the unprivileged GUI), so HOME is resolved consistently.
// Refresh an old ToTS binary when the bundle carries the compatible revision.
#[cfg(target_os = "macos")]
fn seed_macos_cores(app_dir: &std::path::Path) -> Result<()> {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    let exe = std::env::current_exe()?;
    let Some(resources) = exe.parent() else { return Ok(()); };
    let bundled = resources.join("cores");
    if !bundled.is_dir() {
        return Ok(()); // Standalone backend and old bundles remain supported.
    }

    for (name, marker) in [
        ("csqtt-core", "LATEST.Csqtt"),
        ("csqtt-219", "LATEST.CSQTT-2.1.9"),
        ("csqttr-core", "LATEST.Csqttr"),
        ("rovs-core", "LATEST.RoVS"),
        ("tots-client", "LATEST.ToTS"),
        ("lalune-soar", "LATEST.Soar"),
    ] {
        if name == "tots-client" && !cfg!(target_arch = "aarch64") {
            continue; // Only the arm64 ToTS release exists.
        }
        let dest = app_dir.join(name);
        let source = bundled.join(name);
        let marker_path = app_dir.join(marker);
        if matches!(name, "rovs-core" | "lalune-soar") && !source.is_file() { continue; } // Older DMGs lack RoVS.
        if dest.exists() && (name != "tots-client"
            || fs::read_to_string(&marker_path).is_ok_and(|version| {
                version.trim() == crate::core_manager::TOTS_CORE_VERSION
            }))
        {
            continue;
        }
        let version = fs::read(bundled.join(marker))?;
        if version.is_empty() || fs::metadata(&source)?.len() == 0 {
            anyhow::bail!("empty bundled core or version: {}", name);
        }
        // Stage before publishing the executable so a failed copy cannot
        // leave a partial binary that would be treated as installed.
        let staging = app_dir.join(format!(".{}-{}.tmp", name, uuid::Uuid::new_v4()));
        let install = (|| -> Result<()> {
            fs::copy(&source, &staging)?;
            fs::set_permissions(&staging, fs::Permissions::from_mode(0o755))?;
            fs::rename(&staging, &dest)?;
            fs::write(&marker_path, &version)?;
            Ok(())
        })();
        if install.is_err() {
            let _ = fs::remove_file(&staging);
        }
        install?;
        log::info!("[CORE] installed bundled macOS core: {}", name);
    }
    Ok(())
}

/// Ядро, лежащее рядом с исполняемым файлом LaLune.
///
/// Бэкенд и интерфейс стоят в разных каталогах: бэкенд — в `<app_dir>`
/// (`~/.la-lune/LaLuneManager`), интерфейс — в `<app_dir>/app/LaLune`.
/// build.py кладёт ядра в сборку интерфейса, поэтому проверяем оба места.
pub fn soar_binary(app_dir: &std::path::Path) -> Option<PathBuf> {
    let name = crate::soar::BINARY;
    bundled_core(name).or_else(|| {
        let path = app_dir.join(name);
        path.is_file().then_some(path)
    })
}

pub fn bundled_core(name: &str) -> Option<PathBuf> {
    let backend_dir = std::env::current_exe().ok()?.parent()?.to_path_buf();
    let mut candidates = vec![backend_dir.join(name), backend_dir.join("app").join(name)];
    if let Ok(app_dir) = app_dir() {
        candidates.push(app_dir.join(name));
        candidates.push(app_dir.join("app").join(name));
    }
    candidates.into_iter().find(|candidate| candidate.is_file())
}

/// Копирует встроенное ядро в каталог данных, чтобы его можно было обновлять.
pub fn install_bundled_core(app_dir: &PathBuf, name: &str) -> Option<PathBuf> {
    let destination = app_dir.join(name);
    if destination.is_file() {
        return Some(destination);
    }
    let source = bundled_core(name)?;
    std::fs::create_dir_all(app_dir).ok()?;
    std::fs::copy(&source, &destination).ok()?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&destination, std::fs::Permissions::from_mode(0o755));
    }
    Some(destination)
}

pub fn core_path_for(app_dir: &PathBuf, protocol_id: &str) -> PathBuf {
    if protocol_id.trim().eq_ignore_ascii_case("CSQTT 2.1.9") {
        #[cfg(target_os = "windows")]
        { return app_dir.join("csqtt-219.exe"); }
        #[cfg(not(target_os = "windows"))]
        { return app_dir.join("csqtt-219"); }
    }
    let kind = crate::protocol::ProtocolKind::from_id(protocol_id)
        .unwrap_or(crate::protocol::ProtocolKind::Csqtt);
    app_dir.join(kind.local_filename())
}


/// Loads or creates a stable UUIDv4 in app_dir/device_id.json.
/// Existing settings IDs are migrated once so upgrades do not change identity.
pub fn ensure_device_id(app_dir: &std::path::Path, preferred: &str) -> Result<String> {
    use serde_json::Value;
    use uuid::Uuid;

    let path = app_dir.join("device_id.json");
    let existing = std::fs::read_to_string(&path)
        .ok()
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok())
        .and_then(|json| json.get("deviceId").and_then(Value::as_str).map(str::to_owned));

    let existing_uuid = existing.as_deref()
        .and_then(|raw| Uuid::parse_str(raw).ok())
        .filter(|id| id.get_version_num() == 4);
    let preferred_uuid = Uuid::parse_str(preferred).ok()
        .filter(|id| id.get_version_num() == 4);
    let candidate = existing_uuid.or(preferred_uuid)
        .unwrap_or_else(Uuid::new_v4)
        .to_string();

    let payload = serde_json::json!({ "deviceId": candidate });
    std::fs::write(&path, serde_json::to_string_pretty(&payload)?)?;
    Ok(candidate)
}

impl AppState {
    pub async fn new() -> Result<Self> {
        let app_dir = app_dir()?;
        std::fs::create_dir_all(&app_dir)?;
        #[cfg(not(target_os = "windows"))]
        migrate_from_root_home(&app_dir);
        #[cfg(target_os = "macos")]
        seed_macos_cores(&app_dir)?;

        let configs_path = app_dir.join("configs.db");
        let settings_path = app_dir.join("settings.json");
        let logs_path = app_dir.join("logs.log");
        let logs_config_id_path = app_dir.join("logs_config_id.txt");
        let logs_config_id = std::fs::read_to_string(&logs_config_id_path)
            .ok()
            .and_then(|value| value.trim().parse::<i64>().ok());
        let selected_config_path = app_dir.join("selected_config_id.txt");
        let token_path = app_dir.join("token.json");
        let core_path = core_path_for(&app_dir, "CSQTT");

        let mut settings = if settings_path.exists() {
            let data = std::fs::read_to_string(&settings_path)?;
            serde_json::from_str::<Settings>(&data).unwrap_or_default()
        } else {
            Settings::default()
        };
        settings.normalize();
        let device_id = ensure_device_id(&app_dir, &settings.device_id)?;
        settings.device_id = device_id;
        std::fs::write(&settings_path, serde_json::to_string_pretty(&settings)?)?;
        #[cfg(not(target_os = "windows"))]
        adopt_ownership(&app_dir);

        let configs = ConfigStore::open(&configs_path)?;
        let selected_config = std::fs::read_to_string(&selected_config_path)
            .ok()
            .and_then(|value| value.trim().parse::<i64>().ok())
            .and_then(|id| configs.get(id).ok().flatten());
        let events = EventBus::new(1024);

        events.emit(crate::events::Event::log(format!(
            "[INFO] app dir: {}",
            app_dir.display()
        )));

        Ok(Self {
            app_dir,
            configs_path,
            settings_path,
            logs_path,
            logs_config_id_path,
            logs_config_id: Mutex::new(logs_config_id),
            selected_config_path,
            token_path,
            core_path,
            events,
            settings: RwLock::new(settings),
            selected_config: RwLock::new(selected_config),
            configs,
            vpn: Arc::new(VpnRuntime::new()),
            app_routing: Mutex::new(None),
            core: Mutex::new(None),
            logs: Mutex::new(Vec::new()),
            active_vk_call_ids: Mutex::new(Vec::new()),
            core_downloading: Mutex::new(false),
            deploy_busy: Mutex::new(false),
            deploy_log: Mutex::new(String::new()),
            smarttunnel_running: Mutex::new(false),
            socks5: Mutex::new(None),
            socks5_port: RwLock::new(0),
            lua: Mutex::new(None),
            shutdown: Notify::new(),
        })
    }

    pub fn init_lua(self: &Arc<Self>) -> Result<()> {
        let runtime = Arc::new(LuaRuntime::new(self.clone())?);
        runtime.clone().install_global();
        *self.lua.lock() = Some(runtime);
        Ok(())
    }

    pub fn lua(&self) -> Option<Arc<LuaRuntime>> {
        self.lua.lock().clone()
    }

    pub fn log(&self, line: impl Into<String>) {
        let line = line.into();
        log::info!("{}", line);
        let mut logs = self.logs.lock();
        logs.push(line.clone());
        drop(logs);
        self.events.emit(crate::events::Event::log(line.clone()));

        if let Some(lua) = self.lua() {
            lua.on_log(&line);
        }
    }

    pub fn save_settings(&self) -> Result<()> {
        let s = self.settings.read().clone();
        std::fs::write(&self.settings_path, serde_json::to_string_pretty(&s)?)?;
        Ok(())
    }

    pub fn logs_snapshot(&self) -> Vec<String> {
        self.logs.lock().clone()
    }

    pub async fn maybe_autostart_smarttunnel(&self) {
        let enabled = self.settings.read().enable_smart_tunnel;
        if enabled {
            *self.smarttunnel_running.lock() = true;
            self.log("[SMART-TUNNEL] auto-started");
        }
    }

    pub fn notify_shutdown(&self) {
        self.shutdown.notify_waiters();
    }

    pub async fn shutdown_notified(&self) {
        self.shutdown.notified().await;
    }

    pub async fn cleanup(&self) {
        let _operation = self.vpn.operation.lock().await;
        {
            let handle = { self.socks5.lock().take() };
            if let Some(h) = handle { h.abort(); }
        }
        *self.socks5_port.write() = 0;

        self.vpn.stop().await;
        #[cfg(target_os = "windows")]
        crate::vpn::cleanup_routes(&self.vpn, &self.events);

        let maybe_proc = {
            let mut core = self.core.lock();
            core.take()
        };
        if let Some(mut p) = maybe_proc {
            let _ = p.kill().await;
        }
    }

    pub fn uptime(&self) -> u64 {
        0
    }
}

#[cfg(all(test, not(target_os = "windows")))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    const PASSWD: &str = "root:x:0:0:root:/root:/bin/bash\nalice:x:1000:1000:Alice:/home/alice:/bin/bash\nsvc:x:61062:61062::/:/usr/sbin/nologin\n";

    #[test]
    fn imports_the_data_left_in_the_root_home() {
        let root = std::env::temp_dir().join(format!("lalune-import-{}", uuid::Uuid::new_v4()));
        let source = root.join("root-home/.la-lune");
        let target = root.join("user-home/.la-lune");
        std::fs::create_dir_all(&source).unwrap();
        std::fs::create_dir_all(&target).unwrap();
        std::fs::write(source.join("configs.db"), b"db").unwrap();
        std::fs::write(source.join("settings.json"), b"{}").unwrap();
        std::fs::write(source.join("LATEST.ToTS"), b"rev").unwrap();
        std::fs::write(source.join("secret-unrelated"), b"x").unwrap();
        // An existing file in the target must win over the imported one.
        std::fs::write(target.join("settings.json"), b"{\"mine\":1}").unwrap();

        import_data(&source, &target, None);

        assert_eq!(std::fs::read(target.join("configs.db")).unwrap(), b"db");
        assert_eq!(std::fs::read(target.join("settings.json")).unwrap(), b"{\"mine\":1}");
        assert_eq!(std::fs::read(target.join("LATEST.ToTS")).unwrap(), b"rev");
        assert!(!target.join("secret-unrelated").exists());
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn imports_a_downloaded_core() {
        let root = std::env::temp_dir().join(format!("lalune-core-{}", uuid::Uuid::new_v4()));
        let source = root.join("root/.la-lune");
        let target = root.join("user/.la-lune");
        std::fs::create_dir_all(&source).unwrap();
        std::fs::create_dir_all(&target).unwrap();
        std::fs::write(source.join("configs.db"), b"db").unwrap();
        std::fs::write(source.join("tots-client"), b"binary").unwrap();
        std::fs::write(source.join("LATEST.ToTS"), b"rev").unwrap();

        import_data(&source, &target, None);

        let core = target.join("tots-client");
        assert_eq!(std::fs::read(&core).unwrap(), b"binary");
        assert_eq!(std::fs::metadata(&core).unwrap().permissions().mode() & 0o111, 0o111);
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn resolves_the_gui_user_home() {
        assert_eq!(home_of_uid(PASSWD, 1000), Some(PathBuf::from("/home/alice")));
        assert_eq!(home_of_uid(PASSWD, 0), Some(PathBuf::from("/root")));
    }

    #[test]
    fn ignores_unknown_users_and_empty_homes() {
        assert_eq!(home_of_uid(PASSWD, 4242), None);
        // A service account with "/" as its home is not a usable data dir.
        assert_eq!(home_of_uid(PASSWD, 61062), None);
        assert_eq!(home_of_uid("", 1000), None);
    }
}
