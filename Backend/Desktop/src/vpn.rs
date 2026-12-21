// SPDX-License-Identifier: Apache-2.0
//
// VPN: TUN-интерфейс, UDP-мост к ядру, маршруты, DNS, bypass.
// отправляют трафик на локальный SOCKS-прокси через tun2socks-подобный мост.
// Здесь упрощённый вариант — используется тот же UDP-мост, что и для CSQTT
//
// а TUN-мост сам подключается к SOCKS5 127.0.0.1:{CORE_LISTEN_PORT}.

use anyhow::Result;
#[cfg(target_os = "windows")]
use anyhow::anyhow;
use parking_lot::{Mutex, RwLock};
use std::borrow::Cow;
use std::net::{IpAddr, Ipv4Addr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
#[cfg(target_os = "linux")]
use std::sync::atomic::AtomicU32;
use std::sync::{Arc, LazyLock};
use std::time::Instant;
#[cfg(target_os = "windows")]
use std::time::Duration;

use crate::events::{Event, EventBus};

pub const CORE_LISTEN_PORT: u16 = 1080;
/// CSQTT/CSQTTR TUN interface created by LaLune itself.
pub const CSQTT_TUN_NAME: &str = "csqtt0";
#[cfg(not(target_os = "macos"))]
pub const TOTS_TUN_NAME: &str = "tots0";
#[cfg(target_os = "macos")]
pub const TOTS_TUN_NAME: &str = "utun106";
/// WDTToR creates and owns its own TUN interface.
pub const WDTT_TUN_NAME: &str = "wdtt0";
pub const TUN_MTU: u16 = 1400;
 
/// Conservative TUN MTU for RoVS's encapsulated transport.
/// Never increase a smaller MTU negotiated with the server.
pub const ROVS_MAX_MTU: u16 = 1040;

pub fn rovs_safe_mtu(requested: u16) -> u16 {
    requested.min(ROVS_MAX_MTU)
}

#[cfg(test)]
mod rovs_mtu_tests {
    use super::*;

    #[test]
    fn caps_large_mtu_without_increasing_smaller_values() {
        assert_eq!(rovs_safe_mtu(TUN_MTU), 1040);
        assert_eq!(rovs_safe_mtu(1500), 1040);
        assert_eq!(rovs_safe_mtu(1280), 1040);
        assert_eq!(rovs_safe_mtu(1000), 1000);
    }
}

pub const DEFAULT_TUN_IP: &str = "10.66.67.12";
pub const DEFAULT_DNS: &str = "8.8.8.8,8.8.4.4";

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VpnStatus {
    pub state: String,
    pub connected: bool,
    pub uptime_sec: u64,
    pub config_id: i64,
    pub message: String,
    pub since: String,
}

impl Default for VpnStatus {
    fn default() -> Self {
        Self {
            state: "disconnected".into(),
            connected: false,
            uptime_sec: 0,
            config_id: 0,
            message: String::new(),
            since: String::new(),
        }
    }
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VpnStats {
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub rx_rate: u64,
    pub tx_rate: u64,
    pub active_sessions: i32,
    pub workers: u64,
    pub workers_target: u64,
    pub workers_vk: u64,
    pub workers_jazz: u64,
    pub workers_ya_docs: u64,
    pub workers_mail_docs: u64,
    pub workers_cups: u64,
    pub workers_vk_workspace: u64,
    pub workers_max: u64,
}

#[derive(Debug, Clone, Copy, Default)]
pub struct TotsMetrics {
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub workers: u64,
    pub workers_target: u64,
    pub workers_vk: u64,
    pub workers_jazz: u64,
    pub workers_ya_docs: u64,
    pub workers_mail_docs: u64,
    pub workers_cups: u64,
    pub workers_vk_workspace: u64,
    pub workers_max: u64,
}

struct RateSample {
    sampled_at: Instant,
    rx_bytes: u64,
    tx_bytes: u64,
    rx_rate: u64,
    tx_rate: u64,
}

#[derive(Debug, Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TunConf {
    pub ip: String,
    pub dns: String,
    pub mtu: u16,
}

pub struct VpnRuntime {
    pub running: Arc<AtomicBool>,
    pub rx_bytes: Arc<AtomicU64>,
    pub tx_bytes: Arc<AtomicU64>,
    pub workers: Arc<AtomicU64>,
    pub workers_target: Arc<AtomicU64>,
    pub workers_vk: Arc<AtomicU64>,
    pub workers_jazz: Arc<AtomicU64>,
    pub workers_ya_docs: Arc<AtomicU64>,
    pub workers_mail_docs: Arc<AtomicU64>,
    pub workers_cups: Arc<AtomicU64>,
    pub workers_vk_workspace: Arc<AtomicU64>,
    pub workers_max: Arc<AtomicU64>,
    rate_sample: Mutex<RateSample>,
    pub session_id: Mutex<String>,
    pub active_config_id: Mutex<i64>,
    pub started_at: Arc<Mutex<Option<Instant>>>,
    pub tun_conf: Arc<Mutex<Option<TunConf>>>,
    pub dns_relay: Mutex<Option<(crate::dns_stub::DnsStub, lalune_dns::Running)>>,
    pub bypass_routes: Arc<Mutex<Vec<String>>>,
    pub proxy_routes: Arc<Mutex<Vec<String>>>,
    pub physical_gateway: Arc<Mutex<String>>,
    pub phase: Arc<RwLock<String>>,
    pub phase_message: Arc<RwLock<String>>,

    #[cfg(target_os = "windows")]
    pub wintun: crate::wintun::SharedWintunSession,
    #[cfg(target_os = "windows")]
    pub tun_generation: Arc<AtomicU64>,

    #[cfg(target_os = "linux")]
    pub handle: Mutex<Option<crate::linux_tun::Session>>,
    #[cfg(target_os = "linux")]
    pub core_uid: AtomicU32,
    #[cfg(target_os = "linux")]
    tots_routes: Mutex<Option<crate::linux_tun::Routes>>,
    #[cfg(target_os = "macos")]
    tots_routes: Mutex<Option<crate::macos_tun::Routes>>,

    #[cfg(target_os = "macos")]
    pub handle: Mutex<Option<crate::macos_tun::Session>>,
    /// PID и адрес сервера ядра: нужны macOS, чтобы трафик самого ядра шёл мимо TUN.
    pub core_pid: std::sync::atomic::AtomicU32,
    pub core_peer: Mutex<String>,
    /// Интерфейс, которым владеет ядро (ToTS, WDTToR). Пусто, когда TUN
    /// создаёт сама LaLune (CSQTT): тогда адрес берётся из `tun_conf`.
    pub core_tun_name: Mutex<String>,
    pub lifecycle: tokio::sync::Mutex<()>,
    pub operation: tokio::sync::Mutex<()>,
    pub soar_tunnel: Mutex<Option<crate::soar_tunnel::Tunnel>>,
    pub watchdog: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl VpnRuntime {
    pub fn new() -> Self {
        Self {
            running: Arc::new(AtomicBool::new(false)),
            rx_bytes: Arc::new(AtomicU64::new(0)),
            tx_bytes: Arc::new(AtomicU64::new(0)),
            workers: Arc::new(AtomicU64::new(0)),
            workers_target: Arc::new(AtomicU64::new(0)),
            workers_vk: Arc::new(AtomicU64::new(0)),
            workers_jazz: Arc::new(AtomicU64::new(0)),
            workers_ya_docs: Arc::new(AtomicU64::new(0)),
            workers_mail_docs: Arc::new(AtomicU64::new(0)),
            workers_cups: Arc::new(AtomicU64::new(0)),
            workers_vk_workspace: Arc::new(AtomicU64::new(0)),
            workers_max: Arc::new(AtomicU64::new(0)),
            rate_sample: Mutex::new(RateSample {
                sampled_at: Instant::now(),
                rx_bytes: 0,
                tx_bytes: 0,
                rx_rate: 0,
                tx_rate: 0,
            }),
            session_id: Mutex::new(String::new()),
            active_config_id: Mutex::new(0),
            started_at: Arc::new(Mutex::new(None)),
            tun_conf: Arc::new(Mutex::new(None)),
            dns_relay: Mutex::new(None),
            bypass_routes: Arc::new(Mutex::new(Vec::new())),
            proxy_routes: Arc::new(Mutex::new(Vec::new())),
            physical_gateway: Arc::new(Mutex::new(String::new())),
            phase: Arc::new(RwLock::new("disconnected".into())),
            phase_message: Arc::new(RwLock::new(String::new())),
            core_tun_name: Mutex::new(String::new()),

            #[cfg(target_os = "windows")]
            wintun: crate::wintun::new_shared_session(),
            #[cfg(target_os = "windows")]
            tun_generation: Arc::new(AtomicU64::new(0)),

            #[cfg(target_os = "linux")]
            handle: Mutex::new(None),
            #[cfg(target_os = "linux")]
            core_uid: AtomicU32::new(0),
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            tots_routes: Mutex::new(None),

            #[cfg(target_os = "macos")]
            handle: Mutex::new(None),
            core_pid: std::sync::atomic::AtomicU32::new(0),
            core_peer: Mutex::new(String::new()),
            lifecycle: tokio::sync::Mutex::new(()),
            operation: tokio::sync::Mutex::new(()),
            soar_tunnel: Mutex::new(None),
            watchdog: Mutex::new(None),
        }
    }

    pub fn status(&self, config_id: i64) -> VpnStatus {
        let running = self.running.load(Ordering::Relaxed);
        let started_at = *self.started_at.lock();
        let uptime = started_at.map(|t| t.elapsed().as_secs()).unwrap_or(0);
        let since = started_at
            .map(|_| chrono::Utc::now().to_rfc3339())
            .unwrap_or_default();

        let phase = self.phase.read().clone();
        let message = self.phase_message.read().clone();
        VpnStatus {
            state: if running && phase == "disconnected" { "connected".into() } else { phase },
            connected: running,
            uptime_sec: uptime,
            config_id,
            message,
            since,
        }
    }

    pub fn set_phase(&self, state: &str, message: &str) {
        *self.phase.write() = state.to_string();
        *self.phase_message.write() = message.to_string();
    }

    pub fn reset_stats(&self) {
        self.rx_bytes.store(0, Ordering::Relaxed);
        self.tx_bytes.store(0, Ordering::Relaxed);
        self.workers.store(0, Ordering::Relaxed);
        self.workers_target.store(0, Ordering::Relaxed);
        self.workers_vk.store(0, Ordering::Relaxed);
        self.workers_jazz.store(0, Ordering::Relaxed);
        self.workers_ya_docs.store(0, Ordering::Relaxed);
        self.workers_mail_docs.store(0, Ordering::Relaxed);
        self.workers_cups.store(0, Ordering::Relaxed);
        self.workers_vk_workspace.store(0, Ordering::Relaxed);
        self.workers_max.store(0, Ordering::Relaxed);
        *self.rate_sample.lock() = RateSample {
            sampled_at: Instant::now(),
            rx_bytes: 0,
            tx_bytes: 0,
            rx_rate: 0,
            tx_rate: 0,
        };
    }

    pub fn update_tots_worker_counts(&self, workers: u64, workers_target: u64) {
        self.workers.store(workers, Ordering::Relaxed);
        self.workers_target.store(workers_target, Ordering::Relaxed);
    }

    pub fn update_tots_metrics(&self, metrics: TotsMetrics) {
        self.rx_bytes.store(metrics.rx_bytes, Ordering::Relaxed);
        self.tx_bytes.store(metrics.tx_bytes, Ordering::Relaxed);
        self.workers.store(metrics.workers, Ordering::Relaxed);
        self.workers_target.store(metrics.workers_target, Ordering::Relaxed);
        self.workers_vk.store(metrics.workers_vk, Ordering::Relaxed);
        self.workers_jazz.store(metrics.workers_jazz, Ordering::Relaxed);
        self.workers_ya_docs.store(metrics.workers_ya_docs, Ordering::Relaxed);
        self.workers_mail_docs.store(metrics.workers_mail_docs, Ordering::Relaxed);
        self.workers_cups.store(metrics.workers_cups, Ordering::Relaxed);
        self.workers_vk_workspace.store(metrics.workers_vk_workspace, Ordering::Relaxed);
        self.workers_max.store(metrics.workers_max, Ordering::Relaxed);
    }

    pub fn stats(&self) -> VpnStats {
        let rx_bytes = self.rx_bytes.load(Ordering::Relaxed);
        let tx_bytes = self.tx_bytes.load(Ordering::Relaxed);
        let workers = self.workers.load(Ordering::Relaxed);
        let workers_target = self.workers_target.load(Ordering::Relaxed);
        let workers_vk = self.workers_vk.load(Ordering::Relaxed);
        let workers_jazz = self.workers_jazz.load(Ordering::Relaxed);
        let workers_ya_docs = self.workers_ya_docs.load(Ordering::Relaxed);
        let workers_mail_docs = self.workers_mail_docs.load(Ordering::Relaxed);
        let workers_cups = self.workers_cups.load(Ordering::Relaxed);
        let mut sample = self.rate_sample.lock();
        let elapsed = sample.sampled_at.elapsed().as_secs_f64();
        // Keep the last measured rate between ToTS's 5-second status lines.
        // Reset to zero only after a genuinely idle interval; otherwise a
        // 2-second UI poll would show a short speed spike followed by zero.
        if elapsed >= 0.25 && (rx_bytes != sample.rx_bytes || tx_bytes != sample.tx_bytes) {
            sample.rx_rate = (rx_bytes.saturating_sub(sample.rx_bytes) as f64 / elapsed) as u64;
            sample.tx_rate = (tx_bytes.saturating_sub(sample.tx_bytes) as f64 / elapsed) as u64;
            sample.rx_bytes = rx_bytes;
            sample.tx_bytes = tx_bytes;
            sample.sampled_at = Instant::now();
        } else if elapsed >= 10.0 {
            sample.rx_rate = 0;
            sample.tx_rate = 0;
        }
        let running = self.running.load(Ordering::Relaxed);
        VpnStats {
            rx_bytes,
            tx_bytes,
            rx_rate: sample.rx_rate,
            tx_rate: sample.tx_rate,
            active_sessions: if workers_target > 0 {
                i32::try_from(workers).unwrap_or(i32::MAX)
            } else if running {
                1
            } else {
                0
            },
            workers,
            workers_target,
            workers_vk,
            workers_jazz,
            workers_ya_docs,
            workers_mail_docs,
            workers_cups,
            workers_vk_workspace: self.workers_vk_workspace.load(Ordering::Relaxed),
            workers_max: self.workers_max.load(Ordering::Relaxed),
        }
    }

    pub async fn stop(&self) {
        let watchdog = { self.watchdog.lock().take() };
        if let Some(task) = watchdog { task.abort(); let _ = task.await; }
        self.stop_tun().await;
    }

    pub async fn stop_tun(&self) {
        let soar = { self.soar_tunnel.lock().take() };
        if let Some(soar) = soar { soar.stop().await; }
        self.running.store(false, Ordering::Release);
        self.session_id.lock().clear();
        *self.active_config_id.lock() = 0;
        #[cfg(target_os = "windows")]
        {
            // Invalidate both bridge threads before dropping the Wintun session.
            // A new TUN may set `running=true` almost immediately, so a separate
            // generation guard is required to prevent old threads from reviving.
            self.tun_generation.fetch_add(1, Ordering::AcqRel);
            *self.wintun.lock() = None;
        }
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            let routes = { self.tots_routes.lock().take() };
            drop(routes);
            let session = { self.handle.lock().take() };
            if let Some(session) = session { session.stop().await; }
        }
        self.dns_relay.lock().take();
        *self.started_at.lock() = None;
        *self.tun_conf.lock() = None;
        self.set_phase("disconnected", "");
    }
}

// ============================================================
//  Desktop routing helpers
// ============================================================

fn parse_ipv4_prefix(input: &str) -> Option<(Ipv4Addr, u8, Ipv4Addr)> {
    let trimmed = input.trim();
    if trimmed.is_empty() { return None; }
    let (ip_text, prefix) = match trimmed.split_once('/') {
        Some((ip, prefix)) => (ip, prefix.parse::<u8>().ok()?),
        None => (trimmed, 32),
    };
    if prefix > 32 { return None; }
    let ip = ip_text.parse::<Ipv4Addr>().ok()?;
    let mask_u32 = if prefix == 0 { 0 } else { u32::MAX << (32 - prefix) };
    let network = Ipv4Addr::from(u32::from(ip) & mask_u32);
    let mask = Ipv4Addr::from(mask_u32);
    Some((network, prefix, mask))
}

pub fn configure_bypass_routes(
    runtime: &VpnRuntime,
    mode: &str,
    raw: &str,
    events: &EventBus,
) {
    runtime.bypass_routes.lock().clear();
    if mode == "whitelist" {
        events.emit(Event::log(
            "[ROUTE] desktop whitelist mode is not applied yet; use blacklist for direct-IP exclusions",
        ));
        return;
    }

    let mut routes = runtime.bypass_routes.lock();
    for value in raw.lines().flat_map(|line| line.split(',')) {
        let value = value.trim();
        if value.is_empty() { continue; }
        if let Some((network, prefix, _)) = parse_ipv4_prefix(value) {
            let normalized = format!("{}/{}", network, prefix);
            if !routes.iter().any(|existing| existing == &normalized) {
                routes.push(normalized);
            }
        } else if value.parse::<std::net::Ipv6Addr>().is_ok() || value.contains(':') {
            // Current desktop tunnel is IPv4-only, therefore IPv6 traffic already
            // stays on the physical network and does not need a bypass route.
            events.emit(Event::log(format!(
                "[ROUTE] IPv6 exclusion {} is already direct (desktop tunnel is IPv4-only)",
                value
            )));
        } else {
            events.emit(Event::log(format!("[ROUTE] ignored invalid IP/CIDR: {}", value)));
        }
    }
}

#[cfg(target_os = "windows")]
pub(crate) fn get_physical_gateway() -> String {
    use std::process::Command;
    let out = match Command::new("cmd").args(["/c", "route", "print", "0.0.0.0"]).output() {
        Ok(o) => o,
        Err(_) => return String::new(),
    };
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        if !line.contains("0.0.0.0") { continue; }
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.len() >= 3 && fields[0] == "0.0.0.0" {
            return fields[2].to_string();
        }
    }
    String::new()
}

#[cfg(target_os = "windows")]
fn add_windows_bypass(prefix: &str, gateway: &str) {
    use std::process::Command;
    let Some((network, _plen, mask)) = parse_ipv4_prefix(prefix) else { return; };
    if gateway.is_empty() { return; }
    let destination = network.to_string();
    let _ = Command::new("route")
        .args([
            "ADD",
            &destination,
            "MASK",
            &mask.to_string(),
            gateway,
            "METRIC",
            "1",
        ])
        .output();
}

#[cfg(target_os = "windows")]
fn remove_windows_bypass(prefix: &str) {
    use std::process::Command;
    let Some((network, _plen, mask)) = parse_ipv4_prefix(prefix) else { return; };
    let _ = Command::new("route")
        .args(["DELETE", &network.to_string(), "MASK", &mask.to_string()])
        .output();
}

/// Bind the interface so a bypass route cannot send the probe out over the
/// physical network. ToTS owns its interface and lets the OS pick its source.
pub fn latency_socket(runtime: &VpnRuntime, source: Option<Ipv4Addr>) -> Result<tokio::net::TcpSocket> {
    let socket = tokio::net::TcpSocket::new_v4()?;
    #[cfg(target_os = "linux")]
    {
        let _ = runtime;
        use std::os::fd::AsRawFd;
        let name = if source.is_some() {
            CSQTT_TUN_NAME.to_string()
        } else {
            runtime.core_tun_name.lock().clone()
        };
        if name.is_empty() {
            return Err(anyhow::anyhow!("no active tunnel interface"));
        }
        let name = std::ffi::CString::new(name)?.into_bytes_with_nul();
        let result = unsafe {
            libc::setsockopt(socket.as_raw_fd(), libc::SOL_SOCKET, libc::SO_BINDTODEVICE,
                name.as_ptr().cast(), name.len() as libc::socklen_t)
        };
        if result != 0 { return Err(std::io::Error::last_os_error().into()); }
    }
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // CSQTT's interface name comes from the session; ToTS creates its
        // own adapter, so its well-known name is used instead.
        let name = if source.is_some() {
            runtime.handle.lock().as_ref().map(|h| h.interface.clone())
                .ok_or_else(|| anyhow::anyhow!("no active tunnel interface"))?
        } else {
            runtime.core_tun_name.lock().clone()
        };
        if name.is_empty() {
            return Err(anyhow::anyhow!("no active tunnel interface"));
        }
        let name = std::ffi::CString::new(name)?;
        let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
        if index == 0 { return Err(std::io::Error::last_os_error().into()); }
        let result = unsafe {
            libc::setsockopt(socket.as_raw_fd(), libc::IPPROTO_IP, libc::IP_BOUND_IF,
                (&index as *const u32).cast(), std::mem::size_of::<u32>() as libc::socklen_t)
        };
        if result != 0 { return Err(std::io::Error::last_os_error().into()); }
    }
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "iphlpapi")]
        extern "system" {
            fn ConvertInterfaceAliasToLuid(alias: *const u16, luid: *mut u64) -> u32;
            fn ConvertInterfaceLuidToIndex(luid: *const u64, index: *mut u32) -> u32;
        }
        #[link(name = "ws2_32")]
        extern "system" {
            fn setsockopt(socket: usize, level: i32, optname: i32, value: *const u8, len: i32) -> i32;
            fn WSAGetLastError() -> i32;
        }
        let _ = runtime;
        let alias_name = if source.is_some() {
            crate::wintun::WINTUN_ADAPTER_NAME.to_string()
        } else {
            runtime.core_tun_name.lock().clone()
        };
        if alias_name.is_empty() {
            return Err(anyhow::anyhow!("no active tunnel interface"));
        }
        let alias: Vec<u16> = alias_name.encode_utf16().chain([0]).collect();
        let mut luid = 0;
        let mut index = 0;
        let result = unsafe { ConvertInterfaceAliasToLuid(alias.as_ptr(), &mut luid) };
        if result != 0 { return Err(std::io::Error::from_raw_os_error(result as i32).into()); }
        let result = unsafe { ConvertInterfaceLuidToIndex(&luid, &mut index) };
        if result != 0 { return Err(std::io::Error::from_raw_os_error(result as i32).into()); }
        // IP_UNICAST_IF takes the interface index in network byte order.
        let index = index.to_be_bytes();
        if unsafe { setsockopt(socket.as_raw_socket() as usize, 0, 31, index.as_ptr(), 4) } != 0 {
            return Err(std::io::Error::from_raw_os_error(unsafe { WSAGetLastError() }).into());
        }
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    anyhow::bail!("tunnel-bound latency probes are unavailable");

    if let Some(source) = source {
        socket.bind(std::net::SocketAddr::new(source.into(), 0))?;
    }
    Ok(socket)
}

pub fn tunnel_ipv4(runtime: &VpnRuntime) -> Result<Ipv4Addr> {
    let conf = runtime.tun_conf.lock().clone()
        .ok_or_else(|| anyhow::anyhow!("tunnel parameters are not ready"))?;
    conf.ip.parse::<Ipv4Addr>()
        .map_err(|e| anyhow::anyhow!("invalid tunnel IPv4 {}: {}", conf.ip, e))
}

pub fn tunnel_dns_ipv4(runtime: &VpnRuntime) -> Option<Ipv4Addr> {
    runtime.tun_conf.lock().as_ref().and_then(|conf| {
        conf.dns.split(',').map(str::trim).find_map(|v| v.parse::<Ipv4Addr>().ok())
    })
}

pub fn ensure_proxy_route(runtime: &VpnRuntime, target: IpAddr, events: &EventBus) -> Result<()> {
    let IpAddr::V4(ip) = target else {
        anyhow::bail!("desktop SOCKS5 tunnel currently supports IPv4 destinations only");
    };
    let prefix = format!("{}/32", ip);
    {
        let routes = runtime.proxy_routes.lock();
        if routes.iter().any(|existing| existing == &prefix) {
            return Ok(());
        }
    }

    #[cfg(target_os = "windows")]
    {
        use std::process::Command;
        let output = Command::new("netsh")
            .args([
                "interface", "ipv4", "add", "route",
                &format!("prefix={}", prefix),
                "interface=\"CSQTT\"",
                "nexthop=0.0.0.0",
                "metric=1",
                "store=active",
            ])
            .output()
            .map_err(|e| anyhow::anyhow!("netsh route {}: {}", prefix, e))?;
        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            let stdout = String::from_utf8_lossy(&output.stdout);
            anyhow::bail!("netsh route {} failed: {}{}", prefix, stdout.trim(), stderr.trim());
        }
    }

    #[cfg(target_os = "linux")]
    {
        use std::process::Command;
        let source = tunnel_ipv4(runtime)?;
        let output = Command::new("ip")
            .args([
                "-4", "route", "replace", &prefix,
                "dev", CSQTT_TUN_NAME,
                "src", &source.to_string(),
            ])
            .output()
            .map_err(|e| anyhow::anyhow!("ip route {}: {}", prefix, e))?;
        if !output.status.success() {
            anyhow::bail!(
                "ip route {} failed: {}",
                prefix,
                String::from_utf8_lossy(&output.stderr).trim()
            );
        }
    }

    runtime.proxy_routes.lock().push(prefix.clone());
    events.emit(Event::log(format!("[PROXY] tunnel route ready: {}", prefix)));
    Ok(())
}

// ============================================================
//  Маршруты и DNS
// ============================================================

#[cfg(target_os = "windows")]
pub fn setup_routes(runtime: &VpnRuntime, tun_ip: &str, tun_dns: &str, mtu: u16, events: &EventBus) -> Result<()> {
    setup_routes_windows(runtime, tun_ip, tun_dns, mtu, events)
}

#[cfg(target_os = "windows")]
pub fn cleanup_routes(runtime: &VpnRuntime, events: &EventBus) {
    #[cfg(target_os = "windows")]
    cleanup_routes_windows(runtime, events);
}

#[cfg(target_os = "windows")]
fn setup_routes_windows(runtime: &VpnRuntime, tun_ip: &str, tun_dns: &str, mtu: u16, events: &EventBus) -> Result<()> {
    use std::process::Command;

    let gateway = get_physical_gateway();
    if !gateway.is_empty() {
        events.emit(Event::log(format!("[TUN] physical gateway: {}", gateway)));
    }
    *runtime.physical_gateway.lock() = gateway.clone();

    let bypass_list = runtime.bypass_routes.lock().clone();
    for prefix in &bypass_list {
        add_windows_bypass(prefix, &gateway);
    }

    let _ = Command::new("netsh")
        .args(["interface", "ipv4", "set", "address",
               "name=\"CSQTT\"", "source=static",
               &format!("address={}", tun_ip), "mask=255.255.255.255"])
        .output();

    let _ = Command::new("netsh")
        .args(["interface", "ipv4", "set", "subinterface",
               "\"CSQTT\"", &format!("mtu={}", mtu), "store=active"])
        .output();

    for (index, dns) in tun_dns.split(',').map(str::trim).filter(|s| !s.is_empty()).take(2).enumerate() {
        let address: Ipv4Addr = dns.parse()?;
        // Replace rather than append the primary DNS so a prior session
        // cannot remain a secondary resolver behind a fixed encrypted mode.
        let mut args = vec!["interface".to_owned(), "ipv4".into()];
        args.extend([if index == 0 { "set" } else { "add" }.into(), "dnsservers".into(), "name=CSQTT".into()]);
        if index == 0 { args.push("source=static".into()); }
        args.push(format!("address={address}"));
        if index != 0 { args.push(format!("index={}", index + 1)); }
        args.push("validate=no".into());
        if !Command::new("netsh").args(args).status()?.success() {
            anyhow::bail!("Windows не применил выбранный DNS к интерфейсу CSQTT");
        }
    }

    let _ = Command::new("netsh")
        .args(["interface", "ipv4", "add", "route",
               "prefix=0.0.0.0/0", "interface=\"CSQTT\"",
               "nexthop=0.0.0.0", "metric=5", "store=active"])
        .output();

    events.emit(Event::log("[TUN] Windows routes + DNS configured"));
    Ok(())
}

#[cfg(target_os = "windows")]
fn cleanup_routes_windows(runtime: &VpnRuntime, events: &EventBus) {
    use std::process::Command;

    let _ = Command::new("netsh")
        .args(["interface", "ipv4", "delete", "dnsservers", "name=CSQTT", "address=all"])
        .output();

    let _ = Command::new("netsh")
        .args(["interface", "ipv4", "delete", "route",
               "prefix=0.0.0.0/0", "interface=\"CSQTT\"", "store=active"])
        .output();

    let bypass_list = runtime.bypass_routes.lock().clone();
    for prefix in &bypass_list {
        remove_windows_bypass(prefix);
    }
    runtime.bypass_routes.lock().clear();

    let proxy_routes = runtime.proxy_routes.lock().clone();
    for prefix in &proxy_routes {
        let _ = Command::new("netsh")
            .args([
                "interface", "ipv4", "delete", "route",
                &format!("prefix={}", prefix),
                "interface=\"CSQTT\"",
                "store=active",
            ])
            .output();
    }
    runtime.proxy_routes.lock().clear();
    *runtime.physical_gateway.lock() = String::new();

    events.emit(Event::log("[TUN] Windows routes cleaned"));
}

// ============================================================
//  Windows: Wintun + UDP-мост
// ============================================================

#[cfg(target_os = "windows")]
pub fn start_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_windows(runtime, tun_ip, tun_dns, mtu, events, true)
}

#[cfg(target_os = "windows")]
pub fn start_proxy_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_windows(runtime, tun_ip, tun_dns, mtu, events, false)
}

#[cfg(target_os = "windows")]
fn configure_proxy_adapter_windows(tun_ip: &str, mtu: u16, events: &EventBus) {
    use std::process::Command;

    let _ = Command::new("netsh")
        .args([
            "interface", "ipv4", "set", "address",
            "name=\"CSQTT\"", "source=static",
            &format!("address={}", tun_ip), "mask=255.255.255.255",
        ])
        .output();

    let _ = Command::new("netsh")
        .args([
            "interface", "ipv4", "set", "subinterface",
            "\"CSQTT\"", &format!("mtu={}", mtu), "store=active",
        ])
        .output();

    // Proxy mode deliberately has no default route and does not replace system DNS.
    let _ = Command::new("netsh")
        .args([
            "interface", "ipv4", "delete", "route",
            "prefix=0.0.0.0/0", "interface=\"CSQTT\"", "store=active",
        ])
        .output();

    events.emit(Event::log("[TUN] Windows proxy adapter configured without default route"));
}

#[cfg(target_os = "windows")]
fn start_tun_windows(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
    full_tunnel: bool,
) -> Result<()> {
    use std::net::UdpSocket;
    use std::path::PathBuf;

    let app_dir = crate::state::app_dir()?;
    let dll_path: PathBuf = app_dir.join("wintun.dll");
    events.emit(Event::log(format!("[WINTUN] загружаю DLL: {}", dll_path.display())));

    let session = crate::wintun::WintunSession::open_or_create(&dll_path)?;
    events.emit(Event::log(format!(
        "[WINTUN] адаптер {} готов, ring={} bytes",
        session.adapter_name(),
        crate::wintun::WINTUN_RING_CAPACITY
    )));

    let sock = UdpSocket::bind("127.0.0.1:0")?;
    sock.connect(format!("127.0.0.1:{}", CORE_LISTEN_PORT))?;
    // The receive side must wake periodically so a retry can retire this bridge
    // even if the core is not currently sending any packets.
    sock.set_read_timeout(Some(Duration::from_millis(250)))?;

    use std::os::windows::io::AsRawSocket;
    const SOL_SOCKET: i32 = 0xFFFF;
    const SO_RCVBUF: i32 = 0x1002;
    const SO_SNDBUF: i32 = 0x1001;
    const BUFSIZE: i32 = 8 * 1024 * 1024;

    extern "system" {
        fn setsockopt(s: usize, level: i32, optname: i32, optval: *const i8, optlen: i32) -> i32;
    }

    let raw = sock.as_raw_socket();
    unsafe {
        let v = BUFSIZE;
        setsockopt(raw as usize, SOL_SOCKET, SO_RCVBUF, &v as *const i32 as *const i8, std::mem::size_of::<i32>() as i32);
        setsockopt(raw as usize, SOL_SOCKET, SO_SNDBUF, &v as *const i32 as *const i8, std::mem::size_of::<i32>() as i32);
    }

    let sock = Arc::new(sock);

    *runtime.tun_conf.lock() = Some(TunConf {
        ip: tun_ip.clone(),
        dns: tun_dns.clone(),
        mtu,
    });

    {
        let mut guard = runtime.wintun.lock();
        *guard = Some(session);
    }

    runtime.rx_bytes.store(0, Ordering::Relaxed);
    runtime.tx_bytes.store(0, Ordering::Relaxed);
    let generation = runtime.tun_generation.fetch_add(1, Ordering::AcqRel) + 1;
    runtime.running.store(true, Ordering::Release);
    *runtime.started_at.lock() = Some(Instant::now());
    *runtime.session_id.lock() = uuid::Uuid::new_v4().to_string();

    if full_tunnel {
        setup_routes(&runtime, &tun_ip, &tun_dns, mtu, &events)?;
    } else {
        configure_proxy_adapter_windows(&tun_ip, mtu, &events);
    }

    let running_a = runtime.running.clone();
    let generation_a = runtime.tun_generation.clone();
    let tx_bytes = runtime.tx_bytes.clone();
    let events_a = events.clone();
    let wintun_a = runtime.wintun.clone();
    let sock_a = sock.clone();

    let wintun_b = runtime.wintun.clone();
    let sock_b = sock.clone();
    let running_b = runtime.running.clone();
    let generation_b = runtime.tun_generation.clone();
    let rx_bytes = runtime.rx_bytes.clone();

    std::thread::Builder::new()
        .name("wintun->udp".into())
        .spawn(move || {
            let mut buf = vec![0u8; 65535];
            while running_a.load(Ordering::Relaxed)
                && generation_a.load(Ordering::Acquire) == generation
            {
                let n = {
                    let guard = wintun_a.lock();
                    match guard.as_ref() {
                        Some(sess) => sess.recv_into(&mut buf),
                        None => 0,
                    }
                };
                if n == 0 {
                    std::thread::sleep(Duration::from_micros(200));
                    continue;
                }
                match sock_a.send(&buf[..n]) {
                    Ok(sent) => { tx_bytes.fetch_add(sent as u64, Ordering::Relaxed); }
                    Err(e) => { events_a.emit(Event::log(format!("[TUN] udp send: {}", e))); }
                }
            }
            log::info!("[TUN] wintun->udp stop");
        })
        .map_err(|e| anyhow!("spawn wintun->udp: {}", e))?;

    std::thread::Builder::new()
        .name("udp->wintun".into())
        .spawn(move || {
            let mut buf = vec![0u8; 65535];
            while running_b.load(Ordering::Relaxed)
                && generation_b.load(Ordering::Acquire) == generation
            {
                let n = match sock_b.recv(&mut buf) {
                    Ok(n) if n > 0 => n,
                    Ok(_) => continue,
                    Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => continue,
                    Err(_) => break,
                };
                let guard = wintun_b.lock();
                if let Some(sess) = guard.as_ref() {
                    if let Err(_e) = sess.send_packet(&buf[..n]) {
                        std::thread::sleep(Duration::from_micros(200));
                    } else {
                        rx_bytes.fetch_add(n as u64, Ordering::Relaxed);
                    }
                }
            }
            log::info!("[TUN] udp->wintun stop");
        })
        .map_err(|e| anyhow!("spawn udp->wintun: {}", e))?;

    events.emit(Event::log(if full_tunnel {
        "[TUN] Wintun bridge started (full tunnel)"
    } else {
        "[TUN] Wintun bridge started (SOCKS5 proxy mode)"
    }));
    Ok(())
}

// ============================================================
//  Linux: TUN через крейт tun
// ============================================================

#[cfg(target_os = "linux")]
pub fn start_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_linux(runtime, tun_ip, tun_dns, mtu, events, true)
}

#[cfg(target_os = "linux")]
pub fn start_proxy_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_linux(runtime, tun_ip, tun_dns, mtu, events, false)
}

/// Поднимает MRTT на Linux в режиме rawtun: TUN принадлежит ядру MRTT.
///
/// Ядро получает дескриптор по unix-сокету и работает с интерфейсом напрямую,
/// поэтому здесь нет ни UDP-моста, ни его сокетов, ни потолка MTU: пакеты из
/// TUN идут в диспетчер воркеров без промежуточного копирования через loopback.
#[cfg(target_os = "linux")]
pub fn start_mrtt_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    socket_path: std::path::PathBuf,
    events: EventBus,
) -> Result<()> {
    let bypass = runtime.bypass_routes.lock().clone();
    let session = crate::linux_tun::Session::start_mrtt(
        CSQTT_TUN_NAME,
        &tun_ip,
        &tun_dns,
        mtu,
        &socket_path,
        runtime.core_uid.load(Ordering::Acquire),
        runtime.running.clone(),
        events.clone(),
        true,
        bypass,
    )?;
    *runtime.handle.lock() = Some(session);
    *runtime.started_at.lock() = Some(Instant::now());
    *runtime.session_id.lock() = uuid::Uuid::new_v4().to_string();
    *runtime.tun_conf.lock() = Some(TunConf { ip: tun_ip, dns: tun_dns, mtu });
    events.emit(Event::log(
        "[TUN] MRTT owns the Linux TUN (rawtun, no UDP bridge)",
    ));
    Ok(())
}

#[cfg(target_os = "linux")]
fn start_tun_linux(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
    full_tunnel: bool,
) -> Result<()> {
    let bypass = runtime.bypass_routes.lock().clone();
    let session = crate::linux_tun::Session::start(
        CSQTT_TUN_NAME,
        &tun_ip,
        &tun_dns,
        mtu,
        CORE_LISTEN_PORT,
        runtime.core_uid.load(Ordering::Acquire),
        runtime.running.clone(),
        runtime.rx_bytes.clone(),
        runtime.tx_bytes.clone(),
        events.clone(),
        full_tunnel,
        bypass,
    )?;
    *runtime.handle.lock() = Some(session);
    *runtime.started_at.lock() = Some(Instant::now());
    *runtime.session_id.lock() = uuid::Uuid::new_v4().to_string();
    *runtime.tun_conf.lock() = Some(TunConf { ip: tun_ip, dns: tun_dns, mtu });
    events.emit(Event::log(if full_tunnel {
        "[TUN] bridge started (Linux full tunnel)"
    } else {
        "[TUN] bridge started (Linux SOCKS5 proxy mode)"
    }));
    Ok(())
}

// ============================================================
//  macOS: utun через крейт tun
// ============================================================

#[cfg(target_os = "macos")]
pub fn start_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_macos(runtime, tun_ip, tun_dns, mtu, events, true)
}

#[cfg(target_os = "macos")]
pub fn start_proxy_tun(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
) -> Result<()> {
    start_tun_macos(runtime, tun_ip, tun_dns, mtu, events, false)
}

#[cfg(target_os = "macos")]
fn start_tun_macos(
    runtime: Arc<VpnRuntime>,
    tun_ip: String,
    tun_dns: String,
    mtu: u16,
    events: EventBus,
    full_tunnel: bool,
) -> Result<()> {
    let bypass = runtime.bypass_routes.lock().clone();
    let peer = runtime.core_peer.lock().clone();
    let session = crate::macos_tun::Session::start(
        &tun_ip,
        &tun_dns,
        mtu,
        CORE_LISTEN_PORT,
        runtime.core_pid.load(Ordering::Acquire),
        &peer,
        runtime.running.clone(),
        runtime.rx_bytes.clone(),
        runtime.tx_bytes.clone(),
        events.clone(),
        full_tunnel,
        bypass,
    )?;
    *runtime.handle.lock() = Some(session);
    *runtime.started_at.lock() = Some(Instant::now());
    *runtime.session_id.lock() = uuid::Uuid::new_v4().to_string();
    *runtime.tun_conf.lock() = Some(TunConf { ip: tun_ip, dns: tun_dns, mtu });
    events.emit(Event::log(if full_tunnel {
        "[TUN] bridge started (macOS full tunnel)"
    } else {
        "[TUN] bridge started (macOS SOCKS5 proxy mode)"
    }));
    Ok(())
}

// ============================================================
//  Парсинг логов ядра
// ============================================================

/// MRTT в packet-режиме сообщает выданные сервером параметры TUN:
/// Проверяет, что через поднятый туннель действительно ходит интернет.
///
/// Возвращает то, что стоит показать в логе: куда ядро отправляет обычный
/// адрес, и открывается ли настоящее TCP-соединение. Туннель, который «поднят»
/// и считает пакеты, но не пускает трафик, — самый дорогой класс ошибок в
/// этом проекте: со стороны всё зелёное, а страницы не грузятся. Поэтому после
/// старта TUN спрашиваем у сети напрямую, а не верим флагам.
#[cfg(target_os = "linux")]
pub fn self_test_tunnel() -> String {
    let route = std::process::Command::new("ip")
        .args(["-4", "route", "get", "1.1.1.1"])
        .output()
        .ok()
        .map(|out| String::from_utf8_lossy(&out.stdout).trim().to_string())
        .unwrap_or_else(|| "ip route get недоступен".to_string());

    let started = std::time::Instant::now();
    match std::net::TcpStream::connect_timeout(
        &std::net::SocketAddr::from(([1, 1, 1, 1], 443)),
        std::time::Duration::from_secs(4),
    ) {
        Ok(_) => format!(
            "TCP 1.1.1.1:443 открылся за {} мс; маршрут: {route}",
            started.elapsed().as_millis()
        ),
        Err(error) => format!(
            "TCP 1.1.1.1:443 НЕ открылся ({error}); маршрут: {route}"
        ),
    }
}

#[cfg(not(target_os = "linux"))]
pub fn self_test_tunnel() -> String {
    "самопроверка маршрута поддерживается только на Linux".to_string()
}

/// Насколько MRTT раздувает каждый пакет: RTP-заголовок (до 24), AEAD-тег
/// (16) и padding — до 80 байт, плюс 28 байт IPv4/UDP.
///
/// Ядро считает этот запас неявно: оно берёт из TUN пакет размером с MTU
/// туннеля и отправляет его как одну UDP-датаграмму. Если суммарный размер
/// больше MTU физического канала, ядро отбивает запись с EMSGSIZE
/// («write: message too long»), и uplink встаёт целиком: соединение
/// установлено, воркеры «готовы», а интернета нет. Ровно это видно в логе,
/// когда из TUN прочитан пакет 1278 байт и следующей строкой идёт отказ.
pub const MRTT_WIRE_OVERHEAD: u16 = 108;

/// MTU, при котором пакет MRTT гарантированно влезает в физический канал.
///
/// Сервер отдаёт 1300 (rawMTU в server/core.go) — это нормально для канала
/// 1500, но мобильная точка доступа, PPPoE и часть провайдеров дают меньше,
/// и тогда 1300+108 не проходит. Спрашиваем MTU интерфейса, по которому идёт
/// физический default, и урезаем запрошенный MTU до его запаса. Никогда не
/// повышаем: сервер знает лучше, сколько он готов принять.
#[cfg(target_os = "linux")]
pub fn mrtt_safe_mtu(requested: u16) -> u16 {
    match physical_interface_mtu() {
        Some(physical) => clamp_mtu_for_wire(requested, physical),
        None => requested,
    }
}

/// Арифметика клампа отдельно от чтения интерфейса — чтобы её можно было
/// проверить тестом без реальной сети.
pub fn clamp_mtu_for_wire(requested: u16, physical: u16) -> u16 {
    // Меньше 576+108 не бывает живого канала; такое значение означает, что
    // MTU прочитан не оттуда — не гадаем и оставляем как просил сервер.
    if physical <= MRTT_WIRE_OVERHEAD + 576 {
        return requested;
    }
    requested.min(physical - MRTT_WIRE_OVERHEAD)
}

#[cfg(target_os = "linux")]
fn physical_interface_mtu() -> Option<u16> {
    let output = std::process::Command::new("ip")
        .args(["-4", "route", "show", "default"])
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&output.stdout);
    let dev = text
        .lines()
        .find_map(|line| {
            let fields: Vec<&str> = line.split_whitespace().collect();
            if fields.first().copied() != Some("default") {
                return None;
            }
            fields.windows(2).find(|w| w[0] == "dev").map(|w| w[1])
        })?;
    let mtu = std::fs::read_to_string(format!("/sys/class/net/{dev}/mtu")).ok()?;
    mtu.trim().parse::<u16>().ok()
}

/// IPv4-адреса TURN-серверов, названные строкой лога ядра.
///
/// Ядро печатает их перед подключением:
///   `[ГРУППА #1] Креды OK, TURN: [155.212.193.12:19302 155.212.207.29:19302]`
/// Это единственное место, где панель узнаёт адреса: они выдаются VK/MAX на
/// каждый звонок и заранее неизвестны. Собственный TUN приложения MRTT их не
/// заворачивает (Android исключает своё приложение из VPN, `addDisallowedApplication`),
/// иначе UDP до TURN уходил бы в собственный туннель — петля, при которой
/// соединение устанавливается, а страницы не грузятся.
pub fn parse_turn_hosts(line: &str) -> Vec<String> {
    // Ядро называет адреса в трёх видах, и все три — адреса, к которым оно
    // реально шлёт UDP:
    //   `[ГРУППА #1] Креды OK, TURN: [155.212.193.12:19302 155.212.207.29:19302]`
    //   `[СЕССИЯ #1] TURN UDP (155.212.199.136:19302)`
    //   `[СЕССИЯ #1] Relay: 155.212.199.136:63443`
    // Relay нужен наравне с сервером: в WRAP-режиме данные идут именно на
    // relay-адрес, а он не совпадает с адресом TURN-сервера.
    if !line.contains("TURN") && !line.contains("Relay") {
        return Vec::new();
    }
    let mut hosts = Vec::new();
    let bytes: Vec<char> = line.chars().collect();
    let mut index = 0;
    while index < bytes.len() {
        if !bytes[index].is_ascii_digit() {
            index += 1;
            continue;
        }
        let start = index;
        while index < bytes.len()
            && (bytes[index].is_ascii_digit() || bytes[index] == '.' || bytes[index] == ':')
        {
            index += 1;
        }
        let token: String = bytes[start..index].iter().collect();
        // Берём только «IPv4:порт»; голый IP без порта здесь не встречается, а
        // случайное число из текста портом не примем.
        let Some((host, port)) = token.rsplit_once(':') else {
            continue;
        };
        if port.parse::<u16>().is_err() || host.parse::<std::net::Ipv4Addr>().is_err() {
            continue;
        }
        if !hosts.iter().any(|known| known == host) {
            hosts.push(host.to_string());
        }
    }
    hosts
}

/// `MRTT_RAWCONF|<ip>|<dns-csv>|<mtu>`.
pub fn parse_mrtt_rawconf(line: &str) -> Option<(String, String, u16)> {
    let rest = line.trim().strip_prefix("MRTT_RAWCONF|")?;
    let parts: Vec<&str> = rest.split('|').collect();
    if parts.len() != 3 {
        return None;
    }
    let ip = parts[0].trim();
    let dns = parts[1].trim();
    let mtu: u16 = parts[2].trim().parse().ok()?;
    if ip.is_empty() || dns.is_empty() || !(576..=1400).contains(&mtu) {
        return None;
    }
    Some((ip.to_string(), dns.to_string(), mtu))
}

pub fn parse_tunconf(line: &str) -> Option<(String, String)> {
    if let Some(rest) = line.strip_prefix("TUNCONF:") {
        let parts: Vec<&str> = rest.splitn(2, ':').collect();
        if parts.len() == 2 {
            return Some((parts[0].trim().to_string(), parts[1].trim().to_string()));
        }
    }

    if line.contains("Tunnel IP:") && line.contains("DNS:") {
        let ip_idx = line.find("Tunnel IP:")?;
        let dns_idx = line.find("DNS:")?;
        if dns_idx > ip_idx {
            let ip_part = line[ip_idx + 10..dns_idx].trim().trim_end_matches('|').trim();
            let ip_clean = ip_part.split('/').next()?.trim().to_string();
            let dns_part = line[dns_idx + 4..].split('|').next()?.trim().to_string();
            if !ip_clean.is_empty() && !dns_part.is_empty() {
                return Some((ip_clean, dns_part));
            }
        }
    }
    None
}

pub fn parse_stats(line: &str) -> Option<(i32, f64)> {
    if !line.contains("Активных:") {
        return None;
    }
    let idx = line.find("Активных:")?;
    let after = &line[idx + "Активных:".len()..];
    let trimmed = after.trim_start();

    let end = trimmed
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(trimmed.len());
    if end == 0 {
        return None;
    }
    let active: i32 = trimmed[..end].parse().ok()?;

    let traffic = line
        .find("Трафик:")
        .and_then(|i| {
            let after = &line[i + "Трафик:".len()..];
            let t = after.trim_start();
            let end = t
                .find(|c: char| !c.is_ascii_digit() && c != '.')
                .unwrap_or(t.len());
            t[..end].parse::<f64>().ok()
        })
        .unwrap_or(0.0);

    Some((active, traffic))
}

/// Признак готовности ядра WDTToR: событие `__WDTT_EVENT__|READY|` либо
/// строка лога «туннель готов».
///
/// Ядро поднимает WireGuard и TUN само, поэтому ждать «Активных: N» бессмысленно:
/// этот счётчик у WDTToR относится к сессиям, а не к трафику.
pub fn is_wdtt_ready(line: &str) -> bool {
    let trimmed = line.trim();
    trimmed.starts_with("__WDTT_EVENT__|READY|")
        || trimmed.contains("[READY] туннель готов")
        || trimmed.contains("туннель работает")
}

/// Разбирает статистику из событий WDTToR.
///
/// Ядро печатает `__WDTT_EVENT__|STATS|{"active":9,"bytes_up":...,"bytes_down":...}`
/// и лог `[СТАТИСТИКА] активных: N | отправлено: X МБ | получено: Y МБ`.
pub fn parse_wdtt_stats(line: &str) -> Option<(i32, u64, u64)> {
    if let Some(rest) = line.trim().strip_prefix("__WDTT_EVENT__|STATS|") {
        let value: serde_json::Value = serde_json::from_str(rest).ok()?;
        let active = value.get("active")?.as_i64()? as i32;
        let up = value.get("bytes_up").and_then(|v| v.as_u64()).unwrap_or(0);
        let down = value.get("bytes_down").and_then(|v| v.as_u64()).unwrap_or(0);
        return Some((active, up, down));
    }

    if !line.contains("активных:") {
        return None;
    }
    let idx = line.find("активных:")?;
    let after = line[idx + "активных:".len()..].trim_start();
    let end = after
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(after.len());
    if end == 0 {
        return None;
    }
    let active: i32 = after[..end].parse().ok()?;

    let mb = |label: &str| -> u64 {
        line.find(label)
            .and_then(|i| {
                let tail = line[i + label.len()..].trim_start();
                let end = tail
                    .find(|c: char| !c.is_ascii_digit() && c != '.')
                    .unwrap_or(tail.len());
                tail[..end].parse::<f64>().ok()
            })
            .map(|v| (v * 1024.0 * 1024.0) as u64)
            .unwrap_or(0)
    };
    Some((active, mb("отправлено:"), mb("получено:")))
}

/// Готовит метрики WDTToR для UI: воркеры = число активных сессий.
pub fn wdtt_metrics(active: i32, up: u64, down: u64) -> TotsMetrics {
    TotsMetrics {
        rx_bytes: down,
        tx_bytes: up,
        workers: active.max(0) as u64,
        workers_target: active.max(0) as u64,
        workers_vk: active.max(0) as u64,
        ..TotsMetrics::default()
    }
}

fn plain_tots_log(line: &str) -> Cow<'_, str> {
    static ANSI_CSI: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"\x1b\[[0-?]*[ -/]*[@-~]").expect("valid ANSI control sequence pattern")
    });
    if line.contains('\x1b') {
        ANSI_CSI.replace_all(line, "")
    } else {
        Cow::Borrowed(line)
    }
}

fn tracing_field<'a>(line: &'a str, key: &str) -> Option<&'a str> {
    line.split_whitespace().find_map(|part| {
        let part = part.trim_matches(|c: char| c == ',' || c == ';');
        part.strip_prefix(key)?.strip_prefix('=')
    })
}

fn mb_to_bytes(value: f64) -> u64 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    (value * 1_048_576.0).min(u64::MAX as f64).round() as u64
}

/// Parse the structured `tracing` status line emitted by tots-client.
/// Example: `ToTS status tun_tx_mb=1.25 tun_rx_mb=2.5 workers=8 workers_target=10`.
pub fn parse_tots_status(line: &str) -> Option<TotsMetrics> {
    let line = plain_tots_log(line);
    if !line.to_ascii_lowercase().contains("tots status") {
        return None;
    }
    let tx_mb = tracing_field(&line, "tun_tx_mb")?.trim_end_matches(',').parse::<f64>().ok()?;
    let rx_mb = tracing_field(&line, "tun_rx_mb")?.trim_end_matches(',').parse::<f64>().ok()?;
    let workers = tracing_field(&line, "workers")?.trim_end_matches(',').parse::<u64>().ok()?;
    let parse_worker = |key: &str| {
        tracing_field(&line, key)
            .and_then(|v| v.trim_end_matches(',').parse::<u64>().ok())
            .unwrap_or(0)
    };
    let workers_target = tracing_field(&line, "workers_target")
        .and_then(|v| v.trim_end_matches(',').parse::<u64>().ok())
        .unwrap_or(workers);
    Some(TotsMetrics {
        rx_bytes: mb_to_bytes(rx_mb),
        tx_bytes: mb_to_bytes(tx_mb),
        workers,
        workers_target,
        workers_vk: parse_worker("workers_vk"),
        workers_jazz: parse_worker("workers_jazz"),
        workers_ya_docs: parse_worker("workers_ya_docs"),
        workers_mail_docs: parse_worker("workers_mail_docs"),
        workers_cups: parse_worker("workers_cups"),
        workers_vk_workspace: parse_worker("workers_vk_workspace"),
        workers_max: parse_worker("workers_max"),
    })
}

/// Worker counts are available before the TUN status task starts. Read them
/// from the pool-ready / TUN-connected line so the UI can show the pool as soon
/// as the actual tunnel comes up.
pub fn parse_tots_worker_status(line: &str) -> Option<(u64, u64)> {
    let line = plain_tots_log(line);
    let lower = line.to_ascii_lowercase();
    if !lower.contains("tots worker pool ready")
        && !lower.contains("tots tun connected")
        && !lower.contains("tots windows full-tunnel connected")
    {
        return None;
    }
    let workers = tracing_field(&line, "workers")?.trim_end_matches(',').parse::<u64>().ok()?;
    let target = tracing_field(&line, "workers_target")
        .and_then(|v| v.trim_end_matches(',').parse::<u64>().ok())
        .unwrap_or(workers);
    Some((workers, target))
}

#[cfg(target_os = "linux")]
pub fn start_tots_routing(runtime: &VpnRuntime, dns: &str, events: &EventBus) -> Result<()> {
    let routes = crate::linux_tun::Routes::install(
        TOTS_TUN_NAME,
        dns,
        runtime.core_uid.load(Ordering::Acquire),
        true,
        &runtime.bypass_routes.lock().clone(),
        events.clone(),
    )?;
    *runtime.tots_routes.lock() = Some(routes);
    Ok(())
}

#[cfg(target_os = "macos")]
pub fn start_tots_routing(runtime: &VpnRuntime, dns: &str, events: &EventBus) -> Result<()> {
    let routes = crate::macos_tun::install_tots_routes(
        TOTS_TUN_NAME,
        dns,
        runtime.core_pid.load(Ordering::Acquire),
        &runtime.core_peer.lock(),
        &runtime.bypass_routes.lock().clone(),
        events.clone(),
    )?;
    *runtime.tots_routes.lock() = Some(routes);
    Ok(())
}

/// The pool-ready log is not enough: TUN and default routes are established
/// only after tots-client emits this explicit message.
pub fn is_tots_tun_connected(line: &str) -> bool {
    let line = plain_tots_log(line);
    let lower = line.to_ascii_lowercase();
    lower.contains("tots tun connected")
        || lower.contains("tots windows full-tunnel connected")
}

pub fn extract_ipv4_addrs(line: &str) -> Vec<String> {
    use std::net::Ipv4Addr;
    let mut result = Vec::new();
    let bytes = line.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        if !bytes[i].is_ascii_digit() {
            i += 1;
            continue;
        }
        let start = i;
        let mut dots = 0;
        let mut last_was_digit = false;

        while i < bytes.len() {
            let c = bytes[i];
            if c.is_ascii_digit() {
                last_was_digit = true;
                i += 1;
            } else if c == b'.' && last_was_digit && dots < 3 {
                dots += 1;
                last_was_digit = false;
                i += 1;
            } else {
                break;
            }
        }

        if dots == 3 && last_was_digit {
            if let Ok(candidate) = std::str::from_utf8(&bytes[start..i]) {
                if candidate.parse::<Ipv4Addr>().is_ok() {
                    result.push(candidate.to_string());
                }
            }
        } else {
            i = start + 1;
        }
    }

    result
}

#[cfg(all(test, target_os = "windows"))]
mod windows_lifecycle_tests {
    use super::*;

    #[tokio::test]
    async fn stop_cancels_watchdog_and_clears_runtime_without_tun() {
        struct OnDrop(Arc<AtomicBool>);
        impl Drop for OnDrop {
            fn drop(&mut self) { self.0.store(true, Ordering::Release); }
        }

        let runtime = VpnRuntime::new();
        let started = Arc::new(tokio::sync::Notify::new());
        let cancelled = Arc::new(AtomicBool::new(false));
        let started_task = started.clone();
        let cancelled_task = cancelled.clone();
        *runtime.watchdog.lock() = Some(tokio::spawn(async move {
            let _on_drop = OnDrop(cancelled_task);
            started_task.notify_one();
            std::future::pending::<()>().await;
        }));
        started.notified().await;
        runtime.running.store(true, Ordering::Release);
        *runtime.started_at.lock() = Some(Instant::now());
        *runtime.tun_conf.lock() = Some(TunConf {
            ip: "192.0.2.1".into(), dns: "192.0.2.53".into(), mtu: TUN_MTU,
        });

        tokio::time::timeout(Duration::from_secs(2), runtime.stop()).await.unwrap();
        assert!(cancelled.load(Ordering::Acquire));
        assert!(!runtime.running.load(Ordering::Acquire));
        assert!(runtime.watchdog.lock().is_none());
        assert!(runtime.wintun.lock().is_none());
        assert!(runtime.started_at.lock().is_none());
        assert!(runtime.tun_conf.lock().is_none());
        runtime.stop().await;
    }
}


#[cfg(test)]
mod tots_log_tests {
    use super::*;

    #[test]
    fn parses_colored_windows_tots_status() {
        let line = concat!(
            "ToTS status \x1b[3mtun_tx_mb\x1b[0m\x1b[2m=\x1b[0m1.5 ",
            "tun_rx_mb=2.25 \x1b[3mworkers\x1b[0m\x1b[2m=\x1b[0m100 workers_target=100 ",
            "workers_vk_workspace=80 workers_max=20",
        );
        let stats = parse_tots_status(line).unwrap();
        assert_eq!((stats.workers, stats.workers_target), (100, 100));
        assert_eq!((stats.workers_vk_workspace, stats.workers_max), (80, 20));
        assert_eq!((stats.rx_bytes, stats.tx_bytes), (2_359_296, 1_572_864));
        let ready = "ToTS worker pool ready \x1b[3mworkers\x1b[0m=100 workers_target=100";
        assert_eq!(parse_tots_worker_status(ready), Some((100, 100)));
    }

    #[test]
    fn parses_tots_status_counters_and_workers() {
        let line = "2026-11-20T10:00:00Z INFO tots_client::workers: ToTS status tun_tx_mb=1.5 tun_rx_mb=2.25 workers=7 workers_target=10 workers_vk=3 workers_jazz=2 workers_ya_docs=1 workers_mail_docs=1 workers_cups=0 rtt_min_ms=12.0";
        let stats = parse_tots_status(line).expect("ToTS status line should parse");
        assert_eq!(stats.tx_bytes, 1_572_864);
        assert_eq!(stats.rx_bytes, 2_359_296);
        assert_eq!(stats.workers, 7);
        assert_eq!(stats.workers_target, 10);
        assert_eq!(stats.workers_vk, 3);
        assert_eq!(stats.workers_jazz, 2);
        assert_eq!(stats.workers_ya_docs, 1);
        assert_eq!(stats.workers_mail_docs, 1);
        assert_eq!(stats.workers_cups, 0);
    }

    #[test]
    fn parses_live_colored_tots_status_and_readiness() {
        let line = concat!(
            "\x1b[32m INFO\x1b[0m tots_client::workers: ToTS status ",
            "\x1b[3mtun_tx_mb\x1b[0m\x1b[2m=\x1b[0m0.125 ",
            "\x1b[3mtun_rx_mb\x1b[0m\x1b[2m=\x1b[0m0.5 ",
            "\x1b[3mworkers\x1b[0m\x1b[2m=\x1b[0m50 ",
            "\x1b[3mworkers_target\x1b[0m\x1b[2m=\x1b[0m50 ",
            "\x1b[3mworkers_vk_workspace\x1b[0m\x1b[2m=\x1b[0m25 ",
            "\x1b[3mworkers_max\x1b[0m\x1b[2m=\x1b[0m25"
        );
        let stats = parse_tots_status(line).unwrap();
        assert_eq!((stats.workers, stats.workers_target), (50, 50));
        assert_eq!((stats.workers_vk_workspace, stats.workers_max), (25, 25));
        assert_eq!((stats.tx_bytes, stats.rx_bytes), (131_072, 524_288));

        let ready = "ToTS \x1b[32mTUN connected\x1b[0m \x1b[3mworkers\x1b[0m\x1b[2m=\x1b[0m10";
        assert!(is_tots_tun_connected(ready));
        assert_eq!(parse_tots_worker_status(ready), Some((10, 10)));
    }

    #[test]
    fn parses_worker_pool_counts_before_tun_is_ready() {
        assert_eq!(
            parse_tots_worker_status("ToTS worker pool ready workers=8 workers_target=10"),
            Some((8, 10)),
        );
    }

    #[test]
    fn does_not_mark_worker_pool_ready_as_tun_connected() {
        assert!(!is_tots_tun_connected("ToTS worker pool ready workers=10"));
        assert!(is_tots_tun_connected("ToTS TUN connected workers=10"));
    }

    #[test]
    fn recognizes_windows_full_tunnel_readiness_and_worker_counts() {
        let line = "ToTS Windows full-tunnel connected workers=10 workers_target=10";
        assert!(is_tots_tun_connected(line));
        assert_eq!(parse_tots_worker_status(line), Some((10, 10)));
    }
}

#[cfg(test)]
mod wdtt_log_tests {
    use super::*;

    #[test]
    fn recognizes_wdtt_ready_event() {
        assert!(is_wdtt_ready("__WDTT_EVENT__|READY|"));
        assert!(is_wdtt_ready("[2026-11-27T19:36:18Z INFO  wdtt_rslib::session] [ВОРКЕР #1] [READY] туннель готов"));
        assert!(!is_wdtt_ready("__WDTT_EVENT__|STARTED|{\"workers\":9}"));
        assert!(!is_wdtt_ready("[СЕССИЯ #1] TURN 90.156.236.71:19302"));
    }

    #[test]
    fn parses_wdtt_stats_event() {
        let line = r#"__WDTT_EVENT__|STATS|{"active":9,"bytes_up":1234,"bytes_down":5678}"#;
        assert_eq!(parse_wdtt_stats(line), Some((9, 1234, 5678)));
        // A malformed payload must not panic or produce bogus numbers.
        assert_eq!(parse_wdtt_stats("__WDTT_EVENT__|STATS|not json"), None);
        assert_eq!(parse_wdtt_stats("__WDTT_EVENT__|STATS|{}"), None);
    }

    #[test]
    fn parses_wdtt_stats_log_line() {
        let line = "[СТАТИСТИКА] активных: 9 | отправлено: 1.50 МБ | получено: 2.25 МБ";
        let (active, up, down) = parse_wdtt_stats(line).expect("stats");
        assert_eq!(active, 9);
        assert_eq!(up, (1.5 * 1024.0 * 1024.0) as u64);
        assert_eq!(down, (2.25 * 1024.0 * 1024.0) as u64);
    }

    #[test]
    fn wdtt_metrics_report_active_workers() {
        let metrics = wdtt_metrics(9, 1000, 2000);
        assert_eq!(metrics.workers, 9);
        assert_eq!(metrics.workers_target, 9);
        assert_eq!(metrics.tx_bytes, 1000);
        assert_eq!(metrics.rx_bytes, 2000);
    }
}

#[cfg(test)]
mod mrtt_log_tests {
    use super::*;

    #[test]
    fn clamps_the_mtu_so_a_wrapped_packet_fits_the_link() {
        // Канал 1500 — серверные 1300 проходят как есть, ничего не режем.
        assert_eq!(clamp_mtu_for_wire(1300, 1500), 1300);
        // Мобильная точка доступа на 1400: 1300+108 = 1408 не влезает,
        // отдаём 1292, и пакет ровно укладывается.
        assert_eq!(clamp_mtu_for_wire(1300, 1400), 1292);
        // PPPoE 1492 — запас есть, не трогаем.
        assert_eq!(clamp_mtu_for_wire(1300, 1492), 1300);
        // Канал 1280: остаётся 1172, иначе ядро отбивало бы запись.
        assert_eq!(clamp_mtu_for_wire(1300, 1280), 1172);
        // Невменяемый MTU — не гадаем, доверяем серверу.
        assert_eq!(clamp_mtu_for_wire(1300, 100), 1300);
    }

    #[test]
    fn never_raises_the_mtu_the_server_asked_for() {
        // Широкий канал не повод поднимать MTU выше серверного: сервер
        // собирает пакеты по своему rawMTU.
        assert_eq!(clamp_mtu_for_wire(1280, 9000), 1280);
    }

    #[test]
    fn reads_the_turn_hosts_the_core_names() {
        // Ровно та строка, которую печатает ядро MRTT перед подключением.
        let line = "2026/12/05 22:18:26.179105 [ГРУППА #1] Креды OK, TURN: [155.212.193.12:19302 155.212.207.29:19302], 9 воркеров";
        assert_eq!(
            parse_turn_hosts(line),
            vec!["155.212.193.12".to_string(), "155.212.207.29".to_string()]
        );
    }

    #[test]
    fn reads_the_session_and_relay_addresses_too() {
        // Данные идут на relay, а он не совпадает с адресом TURN-сервера —
        // если не исключить и его, поток уходит в собственный туннель.
        assert_eq!(
            parse_turn_hosts("[СЕССИЯ #1] TURN UDP (155.212.199.136:19302)"),
            vec!["155.212.199.136".to_string()]
        );
        assert_eq!(
            parse_turn_hosts("[СЕССИЯ #1] Relay: 155.212.199.136:63443"),
            vec!["155.212.199.136".to_string()]
        );
        // Строка сессии и строка relay одного адреса не дают дубликата.
        assert_eq!(
            parse_turn_hosts("[СЕССИЯ #2] Relay: 155.212.205.5:44269"),
            vec!["155.212.205.5".to_string()]
        );
    }

    #[test]
    fn never_takes_a_bare_number_or_a_hostname() {
        // «Активных: 9» в строке со словом TURN не должно стать адресом.
        assert!(parse_turn_hosts("[TURN] Активных: 9").is_empty());
        assert!(parse_turn_hosts("[TURN] пир 13.143.161.84 без порта").is_empty());
    }

    #[test]
    fn ignores_lines_that_name_no_turn_hosts() {
        assert!(parse_turn_hosts("[КЛИЕНТ] Режим: packet").is_empty());
        assert!(parse_turn_hosts("TURN: [").is_empty());
        assert!(parse_turn_hosts("TURN: [turn.example.com:3478]").is_empty());
    }
}
