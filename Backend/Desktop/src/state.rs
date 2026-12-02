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

pub fn app_dir() -> Result<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        // The Windows runner stores its backend in %APPDATA%; respect the
        // same environment path here, including redirected roaming profiles.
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
        let dir = dirs::home_dir()
            .ok_or_else(|| anyhow!("cannot resolve HOME"))?
            .join(".la-lune");
        Ok(dir)
    }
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
        ("wdtt-core", "LATEST.WDTToR"),
        ("tots-client", "LATEST.ToTS"),
    ] {
        if name == "tots-client" && !cfg!(target_arch = "aarch64") {
            continue; // Only the arm64 ToTS release exists.
        }
        let dest = app_dir.join(name);
        let source = bundled.join(name);
        let marker_path = app_dir.join(marker);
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
