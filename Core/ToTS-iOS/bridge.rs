// SPDX-License-Identifier: Apache-2.0
//! NetworkExtension packet adapter for the pinned upstream ToTS workers.
use crate::workers::WorkerManager;
use anyhow::{Context, Result, bail};
use serde_json::{Map, Value, json};
use std::{
    ffi::{CStr, c_char},
    os::{fd::FromRawFd, unix::net::UnixDatagram as StdDatagram},
    ptr,
    sync::{
        Arc, Mutex,
        atomic::{AtomicI32, Ordering},
    },
    thread,
    time::Duration,
};
use tokio::{net::UnixDatagram, sync::oneshot};
use tots_core::{ConnectionConfig, ProviderName};
const STARTING: i32 = 0;
const READY: i32 = 1;
const FAILED: i32 = -1;
const MAX_URI: usize = 196 * 1024;
const MAX_ROUTES: usize = 256;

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
    let mut profile = ConnectionConfig::decode_uri(link)?;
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
    if settings["totsVkAuthMode"] == "autoApi" {
        if let (Some(vk), Some(token)) = (
            providers.get_mut("vk").and_then(Value::as_object_mut),
            settings["totsRuntimeVkToken"]
                .as_str()
                .filter(|s| !s.is_empty()),
        ) {
            vk.insert("vk_token".into(), json!(token));
        }
    } else if let Some(links) = settings["totsVkCallLinks"].as_str() {
        let links: Vec<_> = links
            .split(|c: char| c.is_whitespace() || c == ',' || c == '+')
            .filter(|s| !s.is_empty())
            .collect();
        if !links.is_empty() {
            if let Some(vk) = providers.get_mut("vk").and_then(Value::as_object_mut) {
                vk.remove("vk_token");
                vk.insert("vk_call_links".into(), json!(links));
            }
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
    profile.provider_data = Value::Object(providers);
    if let Some(mtu) = settings["totsMtu"].as_u64() {
        profile.mtu = mtu.clamp(576, 1400) as usize;
    }
    profile.validate()?;

    let total: usize = weights.iter().map(|(_, weight)| weight).sum();
    let percentages = if total == 0 {
        None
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
) -> Result<()> {
    let flow = UnixDatagram::from_std(fd)?;
    let tunnel_ipv4 = cfg.profile.virtual_ipv4().octets();
    let mtu = cfg.profile.mtu;
    let (manager, mut inbound) = WorkerManager::start(
        cfg.profile,
        cfg.workers,
        cfg.relay_only,
        cfg.percentages.as_deref(),
    )
    .await?;
    let outcome = async {
        tokio::select! {
            _ = &mut stop => return Ok(()),
            ready = manager.wait_for_first_route_ready(Duration::from_secs(35)) => ready?,
        }
        let mut network = LaluneTotsNetwork {
            tunnel_ipv4,
            route_count: 0,
            routes: [[0; 4]; MAX_ROUTES],
            mtu: mtu as u16,
        };
        for (index, ip) in manager.route_ips().await.into_iter().enumerate() {
            if index >= MAX_ROUTES {
                bail!("too many ToTS transport routes");
            }
            network.routes[index] = ip.octets();
            network.route_count += 1;
        }
        *state
            .network
            .lock()
            .map_err(|_| anyhow::anyhow!("ToTS state unavailable"))? = Some(network);
        state.state.store(READY, Ordering::Release);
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
        }
    }
    .await;
    manager.shutdown().await;
    outcome
}

/// Start without waiting for network I/O; dup the caller-owned datagram fd.
/// The caller serializes access to the returned handle and owns stop.
/// # Safety
/// uri must be a readable NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_start(
    uri: *const c_char,
    settings: *const c_char,
    fd: i32,
) -> *mut LaluneTotsHandle {
    if uri.is_null() || settings.is_null() || fd < 0 {
        return ptr::null_mut();
    }
    let Ok(link) = (unsafe { CStr::from_ptr(uri) }).to_str() else {
        return ptr::null_mut();
    };
    let Ok(settings) = serde_json::from_slice(unsafe { CStr::from_ptr(settings) }.to_bytes())
    else {
        return ptr::null_mut();
    };
    let Ok(cfg) = configuration(link, &settings) else {
        return ptr::null_mut();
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
                let _ = runtime.block_on(run(cfg, flow, worker_state.clone(), cancelled));
            }
            worker_state.state.store(FAILED, Ordering::Release);
        })
        .is_err()
    {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(LaluneTotsHandle { state, stop }))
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
}
