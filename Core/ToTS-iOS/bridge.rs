// SPDX-License-Identifier: Apache-2.0
//! Packet-flow adapter compiled in the pinned ToTS iOS crate.
//! Accepts only operator-authorized mine-turns; no provider fallback.
use std::{
    ffi::{c_char, CStr},
    net::SocketAddr,
    os::{fd::FromRawFd, unix::net::UnixDatagram as StdDatagram},
    ptr,
    sync::{
        atomic::{AtomicI32, Ordering},
        Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use tokio::{net::UnixDatagram, sync::oneshot, time};
use tots_core::{
    providers::{mine_turns::{self, MineTurnsProvider}, Provider},
    transport::{probe, DatagramPath},
    ConnectionConfig, DecodedPacket, Error, ProviderName, Result, SessionEngine,
};
const STARTING: i32 = 0;
const READY: i32 = 1;
const FAILED: i32 = -1;
const MAX_URI: usize = 196 * 1024;
const IO_DEADLINE: Duration = Duration::from_secs(3);

#[derive(Clone, Copy)]
#[repr(C)]
pub struct LaluneTotsNetwork {
    tunnel_ipv4: [u8; 4],
    relay_ipv4: [u8; 4],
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

fn invalid(text: &'static str) -> Error {
    Error::Config(text.into())
}

fn config(link: &str) -> Result<ConnectionConfig> {
    if link.len() > MAX_URI {
        return Err(invalid("ToTS URI too large"));
    }
    let cfg = ConnectionConfig::decode_uri(link)?;
    if cfg.provider != ProviderName::MineTurns
        || !cfg.peer_ip()?.is_ipv4()
        || cfg.provider_data_for(ProviderName::MineTurns).is_none()
    {
        return Err(invalid("iOS requires an owned mine-turns IPv4 profile"));
    }
    Ok(cfg)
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

async fn timed<T>(op: impl std::future::Future<Output = Result<T>>) -> Result<T> {
    time::timeout(IO_DEADLINE, op)
        .await
        .map_err(|_| Error::Transport("ToTS packet transport timed out".into()))?
}

const RELAY_IDLE_DEADLINE: Duration = Duration::from_secs(30);
const STABLE_SESSION: Duration = Duration::from_secs(45);
const RETRY_DELAYS: [Duration; 3] = [
    Duration::from_millis(250),
    Duration::from_secs(1),
    Duration::from_secs(3),
];

#[derive(Default)]
struct RecoveryBudget {
    retries: usize,
}

impl RecoveryBudget {
    fn next(&mut self, uptime: Option<Duration>) -> Option<Duration> {
        if uptime.is_some_and(|elapsed| elapsed >= STABLE_SESSION) {
            self.retries = 0;
        }
        let delay = RETRY_DELAYS.get(self.retries).copied()?;
        self.retries += 1;
        Some(delay)
    }
}

/// The provider installed one fixed TURN exclusion. Re-establish only on the
/// same address and do not publish READY for an unprobed or changed path.
fn publish_network(state: &RuntimeState, network: LaluneTotsNetwork) -> Result<bool> {
    let mut slot = state.network.lock().map_err(|_| invalid("ToTS state unavailable"))?;
    if let Some(previous) = slot.as_ref() {
        if previous.relay_ipv4 != network.relay_ipv4
            || previous.tunnel_ipv4 != network.tunnel_ipv4
            || previous.mtu != network.mtu
        {
            return Err(invalid("ToTS network changed; reconnect to install new routes"));
        }
        return Ok(false);
    }
    *slot = Some(network);
    state.state.store(READY, Ordering::Release);
    Ok(true)
}

async fn run(
    cfg: ConnectionConfig,
    fd: StdDatagram,
    state: Arc<RuntimeState>,
    mut stop: oneshot::Receiver<()>,
) -> Result<()> {
    let flow = UnixDatagram::from_std(fd)?;
    let tunnel_ipv4 = cfg.virtual_ipv4().octets();
    let mtu = cfg.mtu;
    let peer = SocketAddr::new(cfg.peer_ip()?, cfg.turn_port);
    let provider = cfg.provider_data_for(ProviderName::MineTurns)
        .ok_or_else(|| invalid("missing mine-turns credentials"))?;
    let bootstrap = MineTurnsProvider.bootstrap(provider).await?;
    let mut budget = RecoveryBudget::default();
    loop {
        // Keep the installed packet interface intact during a brief outage, but
        // hold all application packet traffic until a fresh allocation probes.
        let attempt = tokio::select! {
            _ = &mut stop => return Ok(()),
            result = time::timeout(Duration::from_secs(16), mine_turns::connect_worker(&bootstrap, 0, peer)) => {
                match result {
                    Ok(path) => path,
                    Err(_) => Err(Error::Transport("TURN allocation timed out".into())),
                }
            }
        };
        let mut active_since = None;
        let result = match attempt {
            Err(error) => Err(error),
            Ok(path) => {
                let path: Arc<dyn DatagramPath> = Arc::new(path);
                let outcome = async {
                    let relay_ipv4 = path.route_ips().first()
                        .ok_or_else(|| invalid("iOS requires an IPv4 TURN endpoint"))?.octets();
                    let network = LaluneTotsNetwork { tunnel_ipv4, relay_ipv4, mtu: mtu as u16 };
                    {
                        let previous = state.network.lock()
                            .map_err(|_| invalid("ToTS state unavailable"))?;
                        if previous.as_ref().is_some_and(|network| network.relay_ipv4 != relay_ipv4) {
                            return Err(invalid("ToTS TURN address changed; reconnect to install new routes"));
                        }
                    }
                    let engine = SessionEngine::new(cfg.clone())?;
                    tokio::select! {
                        _ = &mut stop => return Ok(()),
                        result = probe::probe(&engine, path.clone(), Duration::from_secs(7)) => { result?; }
                    }
                    let first_start = publish_network(&state, network)?;
                    if !first_start {
                        // Bounded, nonblocking cleanup of stale packets left in
                        // the local socket while no verified transport existed.
                        let mut stale = [0; 1401];
                        for _ in 0..64 {
                            if flow.try_recv(&mut stale).is_err() { break; }
                        }
                    }
                    active_since = Some(time::Instant::now());
                    tokio::select! {
                        _ = &mut stop => Ok(()),
                        result = packet_flow(&flow, &engine, path.as_ref(), mtu) => result
                    }
                }.await;
                let _ = time::timeout(Duration::from_secs(1), path.close()).await;
                outcome
            }
        };
        let error = match result {
            Ok(()) => return Ok(()),
            Err(error) => error,
        };
        if state.state.load(Ordering::Acquire) != READY {
            return Err(error);
        }
        let Some(delay) = budget.next(active_since.map(|start| start.elapsed())) else {
            return Err(error);
        };
        tokio::select! {
            _ = &mut stop => return Ok(()),
            _ = time::sleep(delay) => {},
        }
    }
}

async fn packet_flow(
    flow: &UnixDatagram,
    engine: &SessionEngine,
    path: &dyn DatagramPath,
    mtu: usize,
) -> Result<()> {
    let incoming = async {
        let mut wire = vec![0; 65535];
        let mut deadline = time::Instant::now() + RELAY_IDLE_DEADLINE;
        loop {
            let count = time::timeout_at(deadline, path.recv(&mut wire))
                .await.map_err(|_| Error::Transport("ToTS relay stopped responding".into()))??;
            let decoded = engine.decapsulate(&wire[..count]);
            // Only authentic traffic proves path health, not an arbitrary
            // datagram from the TURN allocation. A probe ACK counts.
            if matches!(decoded, Ok(Some(_))) {
                deadline = time::Instant::now() + RELAY_IDLE_DEADLINE;
            }
            match decoded {
                Ok(Some(DecodedPacket::Ip { packet_id, bytes, .. })) => {
                    let ack = engine.make_ack(packet_id)?;
                    timed(path.send(&ack)).await?;
                    if ipv4(&bytes, mtu) {
                        // Never block the relay receive loop on the bounded packet queue.
                        let _ = flow.try_send(&bytes);
                    }
                }
                Ok(Some(DecodedPacket::Duplicate { packet_id })) => {
                    let ack = engine.make_ack(packet_id)?;
                    timed(path.send(&ack)).await?;
                }
                Ok(Some(DecodedPacket::Probe { token, sent_micros })) => {
                    let ack = engine.make_probe_ack(token, sent_micros)?;
                    timed(path.send(&ack)).await?;
                }
                _ => {}
            }
        }
    };
    let outgoing = async {
        let mut packet = vec![0; mtu + 1];
        loop {
            let count = flow.recv(&mut packet).await?;
            if !ipv4(&packet[..count], mtu) {
                continue;
            }
            let (_, datagrams) = engine.encapsulate_ip(0, &packet[..count])?;
            for datagram in datagrams {
                timed(path.send(&datagram)).await?;
            }
        }
    };
    let liveness = async {
        let mut interval = time::interval(Duration::from_secs(5));
        interval.set_missed_tick_behavior(time::MissedTickBehavior::Delay);
        let start = Instant::now();
        let mut token: u64 = 0;
        loop {
            interval.tick().await;
            token = token.wrapping_add(1);
            let ping = engine.make_probe(token, start.elapsed().as_micros() as u64)?;
            timed(path.send(&ping)).await?;
        }
    };
    tokio::select! { result = incoming => result, result = outgoing => result, result = liveness => result }
}

/// Start without waiting for network I/O; dup the caller-owned datagram fd.
/// The caller serializes access to the returned handle and owns stop.
/// # Safety
/// uri must be a readable NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn lalune_tots_start(
    uri: *const c_char,
    fd: i32,
) -> *mut LaluneTotsHandle {
    if uri.is_null() || fd < 0 {
        return ptr::null_mut();
    }
    let Ok(link) = (unsafe { CStr::from_ptr(uri) }).to_str() else { return ptr::null_mut(); };
    let Ok(cfg) = config(link) else { return ptr::null_mut(); };
    let duplicated = unsafe { libc::fcntl(fd, libc::F_DUPFD_CLOEXEC, 0) };
    if duplicated < 0 {
        return ptr::null_mut();
    }
    let flow = unsafe { StdDatagram::from_raw_fd(duplicated) };
    if flow.set_nonblocking(true).is_err() {
        return ptr::null_mut();
    }
    let state = Arc::new(RuntimeState { state: AtomicI32::new(STARTING), network: Mutex::new(None) });
    let worker_state = state.clone();
    let (stop, cancelled) = oneshot::channel();
    if thread::Builder::new().name("lalune-tots".into()).spawn(move || {
        if let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_all().build() {
            let _ = runtime.block_on(run(cfg, flow, worker_state.clone(), cancelled));
        }
        worker_state.state.store(FAILED, Ordering::Release);
    }).is_err() {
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
    let Some(handle) = (unsafe { handle.as_ref() }) else { return FAILED; };
    let value = handle.state.state.load(Ordering::Acquire);
    if value == READY && !out.is_null() {
        let Ok(network) = handle.state.network.lock() else { return FAILED; };
        let Some(network) = *network else { return FAILED; };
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
    fn short_failures_are_bounded_and_stable_sessions_restore_budget() {
        let mut budget = RecoveryBudget::default();
        for delay in RETRY_DELAYS {
            assert_eq!(budget.next(Some(Duration::from_secs(2))), Some(delay));
        }
        assert_eq!(budget.next(None), None);
        assert_eq!(budget.next(Some(STABLE_SESSION)), Some(RETRY_DELAYS[0]));
        assert_eq!(budget.next(None), Some(RETRY_DELAYS[1]));
    }

    #[test]
    fn recovered_path_cannot_replace_the_installed_route() {
        let state = RuntimeState {
            state: AtomicI32::new(STARTING),
            network: Mutex::new(None),
        };
        let seeded = LaluneTotsNetwork {
            tunnel_ipv4: [10, 0, 0, 2],
            relay_ipv4: [192, 0, 2, 1],
            mtu: 1280,
        };
        assert!(publish_network(&state, seeded).unwrap());
        assert_eq!(state.state.load(Ordering::Acquire), READY);
        assert!(!publish_network(&state, seeded).unwrap());
        assert!(publish_network(&state, LaluneTotsNetwork {
            relay_ipv4: [192, 0, 2, 2],
            ..seeded
        }).is_err());
        assert_eq!(state.network.lock().unwrap().unwrap().relay_ipv4, seeded.relay_ipv4);
    }

    #[tokio::test]
    async fn local_packet_flow_round_trips_via_mock_transport() {
        use std::{future::Future, pin::Pin};
        use tokio::sync::{mpsc, Mutex as AsyncMutex};

        struct MockTransport {
            outgoing: mpsc::Sender<Vec<u8>>,
            incoming: AsyncMutex<mpsc::Receiver<Vec<u8>>>,
        }
        impl DatagramPath for MockTransport {
            fn name(&self) -> &str { "local-test" }
            fn send<'a, 'b, 'f>(&'a self, bytes: &'b [u8])
                -> Pin<Box<dyn Future<Output = Result<()>> + Send + 'f>>
            where 'a: 'f, 'b: 'f, Self: 'f {
                Box::pin(async move {
                    self.outgoing.send(bytes.to_vec()).await
                        .map_err(|_| invalid("mock endpoint closed"))
                })
            }
            fn recv<'a, 'b, 'f>(&'a self, bytes: &'b mut [u8])
                -> Pin<Box<dyn Future<Output = Result<usize>> + Send + 'f>>
            where 'a: 'f, 'b: 'f, Self: 'f {
                Box::pin(async move {
                    let wire = self.incoming.lock().await.recv().await
                        .ok_or_else(|| invalid("mock endpoint closed"))?;
                    let target = bytes.get_mut(..wire.len())
                        .ok_or_else(|| invalid("mock packet exceeded buffer"))?;
                    target.copy_from_slice(&wire);
                    Ok(wire.len())
                })
            }
        }

        let cfg: ConnectionConfig = serde_json::from_value(serde_json::json!({
            "version":1,"peer":"192.0.2.1","webrtc_port":4000,"turn_port":5000,
            "password":"dummy-fixture","device_id":"00000000-0000-4000-8000-000000000001",
            "provider":"mine-turns","provider_data":{"mine-turns":{"credentials":[{
                "url":"turns:relay.example.test:5349?transport=udp",
                "username":"test-worker","password":"fixture-password"
            }]}},"mtu":1280,
        })).unwrap();
        let uri = cfg.encode_uri().unwrap();
        assert_eq!(config(&uri).unwrap().provider, ProviderName::MineTurns);

        let outside = SessionEngine::new(cfg.clone()).unwrap();
        let inside = SessionEngine::with_session(cfg, outside.session_id()).unwrap();
        let (flow, device) = UnixDatagram::pair().unwrap();
        let (outgoing, mut outbound) = mpsc::channel(8);
        let (inbound, incoming) = mpsc::channel(8);
        let mock = MockTransport { outgoing, incoming: AsyncMutex::new(incoming) };
        let worker = tokio::spawn(async move { packet_flow(&flow, &inside, &mock, 1280).await });

        let mut sent = [0; 20];
        sent[0] = 0x45;
        sent[3] = 20;
        sent[8] = 64;
        device.send(&sent).await.unwrap();
        let bob = time::timeout(Duration::from_secs(3), async {
            loop {
                let wire = outbound.recv().await.unwrap();
                if let Some(DecodedPacket::Ip { bytes, .. }) = outside.decapsulate(&wire).unwrap() {
                    break bytes;
                }
            }
        }).await.unwrap();
        assert_eq!(bob, sent);
        let mut reply = sent;
        reply[8] = 63;
        for wire in outside.encapsulate_ip(0, &reply).unwrap().1 {
            inbound.send(wire).await.unwrap();
        }
        let mut returned = [0; 64];
        let count = time::timeout(Duration::from_secs(3), device.recv(&mut returned)).await.unwrap().unwrap();
        assert_eq!(&returned[..count], &reply);
        worker.abort();
        assert!(worker.await.unwrap_err().is_cancelled());
    }

    #[test]
    fn reject_other_profiles_without_connecting() {
        assert!(config("invalid").is_err());
        let profile = serde_json::json!({
            "version":1,"peer":"192.0.2.1","webrtc_port":4000,"turn_port":5000,
            "password":"dummy-fixture","device_id":"00000000-0000-4000-8000-000000000001",
            "provider":"vk-workspace","provider_data":{"vk-workspace":{}},"mtu":1280,
        });
        let cfg: ConnectionConfig = serde_json::from_value(profile).unwrap();
        assert!(config(&cfg.encode_uri().unwrap()).is_err());
    }
}
