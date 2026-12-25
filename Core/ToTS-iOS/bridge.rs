// SPDX-License-Identifier: Apache-2.0
//! NetworkExtension packet adapter for the pinned upstream ToTS workers.
#[path = "turn.rs"]
mod turn;

use crate::workers::WorkerManager;
use anyhow::{Context, Result, bail};
use base64::{Engine as _, engine::general_purpose::URL_SAFE_NO_PAD};
use serde_json::{Map, Value, json};
use std::{
    collections::VecDeque,
    ffi::{CStr, CString, c_char},
    os::{fd::FromRawFd, unix::net::UnixDatagram as StdDatagram},
    path::PathBuf,
    ptr,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicI32, Ordering},
    },
    thread,
    time::Duration,
};
use tokio::{net::UnixDatagram, sync::oneshot};
use tots_core::{ConnectionConfig, ProviderName, crypto::PacketCrypto};
use tracing::{Event, Subscriber, field::{Field, Visit}};
use tracing_subscriber::{
    EnvFilter,
    layer::{Context as LayerContext, Layer, SubscriberExt},
    util::SubscriberInitExt,
};
const STARTING: i32 = 0;
const READY: i32 = 1;
const FAILED: i32 = -1;
const MAX_URI: usize = 196 * 1024;
const MAX_ROUTES: usize = 256;
const MAX_LOG_LINES: usize = 1024;

static TOTS_LOGS: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());
static LOG_INIT: OnceLock<()> = OnceLock::new();

fn push_log(line: String) {
    if let Ok(mut logs) = TOTS_LOGS.lock() {
        if logs.len() >= MAX_LOG_LINES {
            logs.pop_front();
        }
        logs.push_back(line);
    }
}

/// Captures `tracing` events emitted by the ToTS workers. The iOS build has no
/// stderr that the app can read, so without this layer the only visible log
/// lines are the NetworkExtension state transitions.
#[derive(Default)]
struct FieldVisitor {
    message: String,
    fields: Vec<String>,
}

impl Visit for FieldVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        if field.name() == "message" {
            self.message = format!("{value:?}");
        } else {
            self.fields.push(format!("{}={value:?}", field.name()));
        }
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        if field.name() == "message" {
            self.message = value.to_owned();
        } else {
            self.fields.push(format!("{}={value}", field.name()));
        }
    }
}

struct CaptureLayer;

impl<S: Subscriber> Layer<S> for CaptureLayer {
    fn on_event(&self, event: &Event<'_>, _context: LayerContext<'_, S>) {
        let mut visitor = FieldVisitor::default();
        event.record(&mut visitor);
        let metadata = event.metadata();
        let fields = visitor.fields.join(" ");
        let message = if fields.is_empty() {
            visitor.message
        } else if visitor.message.is_empty() {
            fields
        } else {
            format!("{} {fields}", visitor.message)
        };
        push_log(format!(
            "{} {}: {}",
            metadata.level(),
            metadata.target(),
            message.trim()
        ));
    }
}

fn init_logging() {
    LOG_INIT.get_or_init(|| {
        let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
        let _ = tracing_subscriber::registry()
            .with(filter)
            .with(CaptureLayer)
            .try_init();
    });
}

#[derive(Clone, Copy)]
#[repr(C)]
pub struct LaluneTotsNetwork {
    tunnel_ipv4: [u8; 4],
    route_count: u16,
    routes: [[u8; 4]; MAX_ROUTES],
    mtu: u16,
}

struct RuntimeState {
    state: AtomicI32,
    network: Mutex<Option<LaluneTotsNetwork>>,
}

pub struct LaluneTotsHandle {
    state: Arc<RuntimeState>,
    stop: oneshot::Sender<()>,
}

struct Configuration {
    profile: ConnectionConfig,
    workers: usize,
    relay_only: bool,
    percentages: Option<String>,
}

fn configuration(link: &str, settings: &Value) -> Result<Configuration> {
    if link.len() > MAX_URI {
        bail!("ToTS URI too large");
    }
    // Android reads the provider data straight from the config JSON and fills
    // in account material from the app (VK token/call links, MAX group, ...)
    // before handing anything to the core. `decode_uri` validates every
    // provider immediately, so a server config that expects the client to
    // supply the VK token would fail here. Decode first, apply the same
    // overrides, then validate the completed profile.
    let encoded = link
        .strip_prefix("tots://")
        .context("ToTS config must start with tots://")?;
    let bytes = URL_SAFE_NO_PAD
        .decode(encoded)
        .context("ToTS config is not valid base64")?;
    let mut profile: ConnectionConfig =
        serde_json::from_slice(&bytes).context("ToTS config is not valid JSON")?;
    if !profile.peer_ip()?.is_ipv4() {
        bail!("ToTS on iOS requires an IPv4 peer");
    }
    let primary = profile.provider;
    let mut providers: Map<String, Value> = profile
        .provider_order()
        .into_iter()
        .filter_map(|provider| {
            profile
                .provider_data_for(provider)
                .cloned()
                .map(|data| (provider.as_str().to_owned(), data))
        })
        .collect();
    if primary == ProviderName::Workspace {
        providers.entry("vk-workspace").or_insert_with(|| json!({}));
    }
    // The settings screen allows the provider data of the URL-based
    // providers to be edited directly. Apply those overrides exactly like
    // the Android runtime builder does.
    for (provider, key) in [
        ("jazz", "totsJazzData"),
        ("ya-docs", "totsYaDocsData"),
        ("mail-docs", "totsMailDocsData"),
        ("cups", "totsCupsData"),
    ] {
        if let Some(text) = settings[key]
            .as_str()
            .map(str::trim)
            .filter(|text| !text.is_empty())
        {
            let value: Value = serde_json::from_str(text)
                .with_context(|| format!("{key} is not valid JSON"))?;
            if !value.is_object() {
                bail!("{key} must be a JSON object");
            }
            providers.insert(provider.into(), value);
        }
    }
    let vk_mode = settings["totsVkAuthMode"].as_str().unwrap_or("manual");
    let vk_token = settings["totsRuntimeVkToken"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let links: Vec<String> = settings["totsVkCallLinks"]
        .as_str()
        .unwrap_or("")
        .split(|c: char| c.is_whitespace() || c == ',' || c == '+' || c == ';')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|value| {
            if value.starts_with("https://") || value.starts_with("http://") {
                value.to_owned()
            } else {
                format!("https://vk.ru/call/join/{value}")
            }
        })
        .collect();
    if let Some(vk) = providers.get_mut("vk").and_then(Value::as_object_mut) {
        if vk_mode == "autoApi" {
            if let Some(token) = vk_token {
                vk.insert("vk_token".into(), json!(token));
                vk.remove("vk_call_links");
            }
        } else if !links.is_empty() {
            vk.remove("vk_token");
            vk.insert("vk_call_links".into(), json!(links));
        } else if let Some(token) = vk_token {
            // A bound VK account can create its own calls even in manual mode.
            vk.insert("vk_token".into(), json!(token));
        }
    }
    if let Some(jazz) = providers.get_mut("jazz").and_then(Value::as_object_mut) {
        let room = if settings["totsJazzRandomName"].as_bool().unwrap_or(true) {
            const NAMES: [&str; 18] = [
                "Иван", "Владимир", "Алексей", "Михаил", "Александр", "Дмитрий",
                "Николай", "Сергей", "Андрей", "Павел", "Мария", "Анна",
                "Елена", "Ольга", "Наталья", "Ирина", "Дарья", "София",
            ];
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.subsec_nanos() as usize)
                .unwrap_or(0);
            NAMES[(nanos >> 4) % NAMES.len()].to_owned()
        } else {
            settings["totsJazzRoomName"]
                .as_str()
                .unwrap_or("")
                .trim()
                .to_owned()
        };
        if !room.is_empty() {
            jazz.insert("name".into(), json!(room));
        }
    }
    let mut weights = Vec::new();
    for (provider, suffix, default_percent) in [
        ("vk", "Vk", 100),
        ("vk-workspace", "VkWorkspace", 100),
        ("jazz", "Jazz", 0),
        ("ya-docs", "YaDocs", 0),
        ("mail-docs", "MailDocs", 0),
        ("cups", "Cups", 0),
        ("wb-chat", "WbChat", 100),
        ("max", "Max", 100),
        ("dion", "Dion", 0),
    ] {
        if settings[format!("tots{suffix}Enabled")].as_bool() == Some(false) {
            providers.remove(provider);
        }
        if providers.contains_key(provider) {
            let percent = settings[format!("tots{suffix}Percent")]
                .as_i64()
                .unwrap_or(default_percent)
                .clamp(0, 100) as usize;
            if percent > 0 {
                weights.push((provider, percent));
            }
        }
    }
    if !providers.contains_key(primary.as_str()) {
        let (provider, _) = providers
            .iter()
            .next()
            .context("no enabled ToTS providers")?;
        profile.provider = ProviderName::parse(provider)?;
    }
    if let Some(max) = providers.get_mut("max").and_then(Value::as_object_mut) {
        let existing = max
            .get("group_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|group| !group.is_empty())
            .map(str::to_owned);
        let group = match existing {
            Some(group) => Some(group),
            None => turn::load_account(None).ok().map(|account| account.group_id),
        };
        match group {
            Some(group) => {
                max.insert("group_id".into(), json!(group));
            }
            None => bail!("MAX не привязан: откройте «Управление привязками» в настройках"),
        }
    }
    if providers.contains_key("wb-chat") {
        let session = std::env::var_os("TOTS_WB_CHAT_SESSION_FILE")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(|| {
                let home = std::env::var_os(if cfg!(windows) { "APPDATA" } else { "HOME" })?;
                Some(PathBuf::from(home).join(".la-lune").join("session.wb-session"))
            });
        if !session.is_some_and(|path| path.is_file()) {
            bail!("Войдите в ВБ Чат или импортируйте сессию в настройках ToTS");
        }
    }
    profile.provider_data = Value::Object(providers);
    if let Some(mtu) = settings["totsMtu"].as_u64() {
        profile.mtu = mtu.clamp(576, 1400) as usize;
    }
    profile.validate()?;

    let total: usize = weights.iter().map(|(_, weight)| weight).sum();
    let percentages = if total == 0 {
        // Android falls back to the primary provider when every configured
        // percentage is zero, rather than letting each worker try fallbacks.
        Some(json!({ profile.provider.as_str(): 100 }).to_string())
    } else {
        let mut assigned = 0;
        let mut sum = 0;
        let mut normalized = Map::new();
        for (provider, weight) in weights {
            sum += weight;
            let next = sum * 100 / total;
            normalized.insert(provider.into(), json!(next - assigned));
            assigned = next;
        }
        Some(Value::Object(normalized).to_string())
    };
    Ok(Configuration {
        profile,
        percentages,
        workers: settings["totsWorkers"].as_u64().unwrap_or(1).clamp(1, 256) as usize,
        relay_only: settings["totsRelayOnly"].as_bool().unwrap_or(false),
    })
}

fn ipv4(packet: &[u8], mtu: usize) -> bool {
    if packet.len() < 20 || packet.len() > mtu || packet[0] >> 4 != 4 {
        return false;
    }
    let ihl = usize::from(packet[0] & 15) * 4;
    ihl >= 20
        && ihl <= packet.len()
        && usize::from(u16::from_be_bytes([packet[2], packet[3]])) == packet.len()
}

async fn run(
    cfg: Configuration,
    fd: StdDatagram,
    state: Arc<RuntimeState>,
    mut stop: oneshot::Receiver<()>,
    packet_key: Option<[u8; 32]>,
) -> Result<()> {
    let flow = UnixDatagram::from_std(fd)?;
    let tunnel_ipv4 = cfg.profile.virtual_ipv4().octets();
    let mtu = cfg.profile.mtu;
    // iOS receives the MAX account token/device/group (and user agent) from
    // the binding. Fetch TURN through the matching MAX session (web or native)
    // before the provider starts, then keep it fresh in the background.
    let mut max_account = if cfg.profile.has_provider(ProviderName::Max) {
        let group_hint = cfg
            .profile
            .provider_data_for(ProviderName::Max)
            .and_then(|data| data.get("group_id"))
            .and_then(Value::as_str);
        let mut account = turn::load_account(group_hint)?;
        let mut conversation = None;
        turn::refresh(&mut account, &mut conversation).await?;
        Some((account, conversation))
    } else {
        None
    };
    let refresh = max_account.take().map(|(account, conversation)| {
        tokio::spawn(turn::refresh_loop(account, conversation))
    });
    let started = if let Some(key) = packet_key {
        WorkerManager::start_with_crypto(
            cfg.profile,
            cfg.workers,
            cfg.relay_only,
            cfg.percentages.as_deref(),
            PacketCrypto::from_key(key),
        )
        .await
    } else {
        WorkerManager::start(
            cfg.profile,
            cfg.workers,
            cfg.relay_only,
            cfg.percentages.as_deref(),
        )
        .await
    };
    let (manager, mut inbound) = match started {
        Ok(manager) => manager,
        Err(error) => {
            if let Some(handle) = refresh {
                handle.abort();
            }
            return Err(error.into());
        }
    };
    // ToTS workers only emit their `workers=...` status when log_status() is
    // called. The Android/iOS bridges do not use tots-client's status loop,
    // so publish it here for the in-app statistics and notification.
    manager.log_status();
    let status_manager = manager.clone();
    let status_task = tokio::spawn(async move {
        let mut tick = tokio::time::interval_at(
            tokio::time::Instant::now() + Duration::from_secs(1),
            Duration::from_secs(1),
        );
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut log_tick = 0u8;
        loop {
            tick.tick().await;
            log_tick = log_tick.wrapping_add(1);
            if log_tick >= 5 {
                status_manager.log_status();
                log_tick = 0;
            }
        }
    });
    let outcome = async {
        // The packet tunnel must be usable immediately. Android creates the
        // VpnService interface as soon as the core receives its descriptor,
        // long before a slow provider reports a healthy route. Do the same
        // here: publish the tunnel address/MTU with no bypass routes, then
        // add the transport routes to the same network record when they
        // become known. The worker pool is started independently and may
        // recover from a failed provider without tearing down the TUN.
        let network = LaluneTotsNetwork {
            tunnel_ipv4,
            route_count: 0,
            routes: [[0; 4]; MAX_ROUTES],
            mtu: mtu as u16,
        };
        *state
            .network
            .lock()
            .map_err(|_| anyhow::anyhow!("ToTS state unavailable"))? = Some(network);
        state.state.store(READY, Ordering::Release);
        let route_update = async {
            if manager
                .wait_for_first_route_ready(Duration::from_secs(35))
                .await
                .is_ok()
            {
                let routes = manager.route_ips().await;
                if let Ok(mut slot) = state.network.lock() {
                    if let Some(current) = slot.as_mut() {
                        current.route_count = 0;
                        for (index, ip) in routes.into_iter().enumerate() {
                            if index >= MAX_ROUTES {
                                break;
                            }
                            current.routes[index] = ip.octets();
                            current.route_count = (index + 1) as u16;
                        }
                    }
                }
            }
            // The route update is best-effort. A provider may become ready
            // later; the core keeps retrying workers and the TUN stays up.
            std::future::pending::<()>().await
        };
        let incoming = async {
            while let Some(packet) = inbound.recv().await {
                if ipv4(&packet, mtu) {
                    let _ = flow.try_send(&packet);
                }
            }
            Ok(())
        };
        let outgoing = async {
            let mut packet = vec![0; mtu + 1];
            loop {
                let count = flow.recv(&mut packet).await?;
                if ipv4(&packet[..count], mtu) {
                    let _ = manager.send_ip(&packet[..count]).await;
                }
            }
        };
        tokio::select! {
            _ = &mut stop => Ok(()),
            result = incoming => result,
            result = outgoing => result,
            _ = route_update => Ok(()),
        }
    }
    .await;
    status_task.abort();
    manager.shutdown().await;
    if let Some(handle) = refresh {
        handle.abort();
    }
    outcome
}

/// Start without waiting for network I/O; dup the caller-owned datagram fd.
/// The caller serializes access to the returned handle and owns stop.
/// # Safety
/// uri must be a readable NUL-terminated UTF-8 C string.
unsafe fn start_impl(
    uri: *const c_char,
    settings: *const c_char,
    fd: i32,
    packet_key: Option<[u8; 32]>,
) -> *mut LaluneTotsHandle {
    if uri.is_null() || settings.is_null() || fd < 0 {
        return ptr::null_mut();
    }
    init_logging();
    let Ok(link) = (unsafe { CStr::from_ptr(uri) }).to_str() else {
        push_log("ToTS start failed: invalid URI".into());
        return ptr::null_mut();
    };
    let Ok(settings) = serde_json::from_slice(unsafe { CStr::from_ptr(settings) }.to_bytes())
    else {
        push_log("ToTS start failed: invalid settings JSON".into());
        return ptr::null_mut();
    };
    let cfg = match configuration(link, &settings) {
        Ok(cfg) => cfg,
        Err(error) => {
            push_log(format!("ToTS configuration failed: {error:#}"));
            return ptr::null_mut();
        }
    };
    let duplicated = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if duplicated < 0 {
        return ptr::null_mut();
    }
    let flow = unsafe { StdDatagram::from_raw_fd(duplicated) };
    if flow.set_nonblocking(true).is_err() {
        return ptr::null_mut();
    }
    let state = Arc::new(RuntimeState {
        state: AtomicI32::new(STARTING),
        network: Mutex::new(None),
    });
    let worker_state = state.clone();
    let (stop, cancelled) = oneshot::channel();
    if thread::Builder::new()
        .name("lalune-tots".into())
        .spawn(move || {
            if let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            {
                match runtime.block_on(run(
                    cfg,
                    flow,
                    worker_state.clone(),
                    cancelled,
                    packet_key,
                )) {
                    Ok(()) => push_log("ToTS worker stopped".into()),
                    Err(error) => push_log(format!("ToTS worker error: {error:#}")),
                }
            } else {
                push_log("ToTS runtime failed to start".into());
            }
            worker_state.state.store(FAILED, Ordering::Release);
        })
        .is_err()
    {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(LaluneTotsHandle { state, stop }))
}

/// # Safety
/// uri/settings must be readable NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_start(
    uri: *const c_char,
    settings: *const c_char,
    fd: i32,
) -> *mut LaluneTotsHandle {
    unsafe { start_impl(uri, settings, fd, None) }
}

/// Start with the packet key already derived by the host app. This keeps the
/// 64 MiB Argon2id derivation out of the 50 MiB iOS Network Extension budget.
/// # Safety
/// uri/settings must be readable NUL-terminated UTF-8 C strings, and key must
/// point to at least 32 readable bytes.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_start_with_key(
    uri: *const c_char,
    settings: *const c_char,
    fd: i32,
    key: *const u8,
) -> *mut LaluneTotsHandle {
    if key.is_null() {
        push_log("ToTS start failed: missing packet key".into());
        return ptr::null_mut();
    }
    let mut packet_key = [0u8; 32];
    unsafe { ptr::copy_nonoverlapping(key, packet_key.as_mut_ptr(), packet_key.len()) };
    unsafe { start_impl(uri, settings, fd, Some(packet_key)) }
}

/// Derive the packet key in the host app process with the same Argon2id
/// parameters used by the ToTS protocol. Returns 0 on success, -1 on error.
/// # Safety
/// `uri` must be a readable NUL-terminated string and `out` writable for 32 bytes.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_derive_key(uri: *const c_char, out: *mut u8) -> i32 {
    if uri.is_null() || out.is_null() {
        return FAILED;
    }
    let Ok(link) = (unsafe { CStr::from_ptr(uri) }).to_str() else {
        return FAILED;
    };
    let Some(encoded) = link.strip_prefix("tots://") else {
        return FAILED;
    };
    let Ok(bytes) = URL_SAFE_NO_PAD.decode(encoded) else {
        return FAILED;
    };
    let Ok(profile) = serde_json::from_slice::<ConnectionConfig>(&bytes) else {
        return FAILED;
    };
    let Ok(key) = PacketCrypto::derive_key(&profile.password, profile.device_id) else {
        push_log("ToTS packet key derivation failed".into());
        return FAILED;
    };
    unsafe { ptr::copy_nonoverlapping(key.as_ptr(), out, key.len()) };
    0
}

/// Inspect the tunnel network record without starting workers or opening a
/// packet descriptor. The extension applies these settings immediately so
/// iOS has a TUN from the first moment instead of waiting for a provider.
/// # Safety
/// `uri` must be a readable NUL-terminated UTF-8 string and `out` writable.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_inspect(
    uri: *const c_char,
    settings: *const c_char,
    out: *mut LaluneTotsNetwork,
) -> i32 {
    if uri.is_null() || settings.is_null() || out.is_null() {
        return FAILED;
    }
    let Ok(link) = (unsafe { CStr::from_ptr(uri) }).to_str() else {
        return FAILED;
    };
    let Ok(settings) = serde_json::from_slice(unsafe { CStr::from_ptr(settings) }.to_bytes())
    else {
        return FAILED;
    };
    let Ok(cfg) = configuration(link, &settings) else {
        return FAILED;
    };
    let network = LaluneTotsNetwork {
        tunnel_ipv4: cfg.profile.virtual_ipv4().octets(),
        route_count: 0,
        routes: [[0; 4]; MAX_ROUTES],
        mtu: cfg.profile.mtu as u16,
    };
    unsafe { out.write(network) };
    0
}

/// Query readiness. On success writes the network record to a non-null out pointer.
/// # Safety
/// The handle must be live, exclusively borrowed and out writable if non-null.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_poll(
    handle: *mut LaluneTotsHandle,
    out: *mut LaluneTotsNetwork,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_ref() }) else {
        return FAILED;
    };
    let value = handle.state.state.load(Ordering::Acquire);
    if value == READY && !out.is_null() {
        let Ok(network) = handle.state.network.lock() else {
            return FAILED;
        };
        let Some(network) = *network else {
            return FAILED;
        };
        unsafe { out.write(network) };
    }
    value
}

/// Signal stop; network cleanup completes in the worker without blocking the NE queue.
/// # Safety
/// A non-null handle must be live, exclusively owned and consumed exactly once.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_stop(handle: *mut LaluneTotsHandle) {
    if !handle.is_null() {
        let LaluneTotsHandle { stop, .. } = *unsafe { Box::from_raw(handle) };
        let _ = stop.send(());
    }
}

/// Return and clear all buffered ToTS diagnostics. The caller owns the returned
/// NUL-terminated string until it passes it to `lalune_tots_logs_free`.
#[no_mangle]
pub extern "C" fn lalune_tots_take_logs() -> *mut c_char {
    let text = match TOTS_LOGS.lock() {
        Ok(mut logs) => logs.drain(..).collect::<Vec<_>>().join("\n"),
        Err(_) => String::new(),
    };
    CString::new(text)
        .map(CString::into_raw)
        .unwrap_or(ptr::null_mut())
}

/// # Safety
/// `logs` must be null or a pointer returned by `lalune_tots_take_logs`.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_logs_free(logs: *mut c_char) {
    if !logs.is_null() {
        unsafe { drop(CString::from_raw(logs)) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bounded_packet_check_requires_ipv4_and_declared_length() {
        let mut packet = [0; 20];
        packet[0] = 0x45;
        packet[3] = 20;
        assert!(ipv4(&packet, 20));
        assert!(!ipv4(&packet, 19));
        packet[0] = 0x46;
        assert!(!ipv4(&packet, 20));
        packet[0] = 0x65;
        assert!(!ipv4(&packet, 20));
    }
    #[test]
    fn workspace_options_reach_worker_configuration() {
        assert!(configuration("invalid", &json!({})).is_err());
        let profile = serde_json::json!({
            "version":1,"peer":"192.0.2.1","webrtc_port":4000,"turn_port":5000,
            "password":"dummy-fixture","device_id":"00000000-0000-4000-8000-000000000001",
            "provider":"vk-workspace","provider_data":{"vk-workspace":{}},"mtu":1280,
        });
        let cfg: ConnectionConfig = serde_json::from_value(profile).unwrap();
        let uri = cfg.encode_uri().unwrap();
        let options = configuration(
            &uri,
            &json!({
                "totsWorkers": 20, "totsRelayOnly": true, "totsVkWorkspacePercent": 70,
            }),
        )
        .unwrap();
        assert_eq!(options.profile.provider, ProviderName::Workspace);
        assert!(options.profile.has_provider(ProviderName::Workspace));
        assert_eq!(
            options.percentages.as_deref(),
            Some(r#"{"vk-workspace":100}"#)
        );
        assert_eq!(options.workers, 20);
        assert!(options.relay_only);
        assert!(configuration(&uri, &json!({"totsVkWorkspaceEnabled": false})).is_err());
    }

    #[test]
    fn empty_vk_provider_gets_the_bound_token_before_validation() {
        // The ToTS server may send VK as a relay without call links, leaving
        // the account material to the client. `decode_uri` would reject that
        // shape before overrides, so configuration() decodes without
        // validating first.
        let profile = serde_json::json!({
            "version":1,"peer":"192.0.2.1","webrtc_port":4000,"turn_port":5000,
            "password":"dummy-fixture","device_id":"00000000-0000-4000-8000-000000000001",
            "provider":"vk","provider_data":{"vk":{}},"mtu":1280,
        });
        let uri = format!(
            "tots://{}",
            URL_SAFE_NO_PAD.encode(serde_json::to_vec(&profile).unwrap())
        );
        let options = configuration(
            &uri,
            &json!({
                "totsVkEnabled": true,
                "totsVkAuthMode": "autoApi",
                "totsRuntimeVkToken": "vk-bound-token",
            }),
        )
        .unwrap();
        assert_eq!(
            options.profile.provider_data["vk"]["vk_token"],
            json!("vk-bound-token")
        );
    }
}
