// SPDX-License-Identifier: Apache-2.0
//! Packet-preserving adapter for a public NetworkExtension packetFlow bridge.
use clap::Parser;
use std::{
    ffi::{CStr, c_char, c_void},
    io,
    net::{IpAddr, Ipv4Addr},
    os::{fd::BorrowedFd, unix::net::UnixDatagram},
    pin::Pin,
    sync::mpsc,
    task::{Context, Poll},
    thread::{self, JoinHandle},
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncWrite, ReadBuf},
    net::UnixDatagram as AsyncDatagram,
};
use tun2proxy::{Args, CancellationToken};

struct PacketSocket(AsyncDatagram);

impl AsyncRead for PacketSocket {
    fn poll_read(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        self.0.poll_recv(cx, buf)
    }
}

impl AsyncWrite for PacketSocket {
    fn poll_write(
        self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &[u8],
    ) -> Poll<io::Result<usize>> {
        self.0.poll_send(cx, buf)
    }
    fn poll_flush(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
    fn poll_shutdown(self: Pin<&mut Self>, _: &mut Context<'_>) -> Poll<io::Result<()>> {
        Poll::Ready(Ok(()))
    }
}

struct Tunnel {
    cancel: CancellationToken,
    worker: JoinHandle<()>,
}

enum DnsMode<'a> {
    Virtual,
    OverTcp(Ipv4Addr),
    AuthenticatedVirtual {
        resolver: Ipv4Addr,
        password: &'a str,
    },
}

fn configured_args(port: u16, mode: DnsMode<'_>) -> Option<Args> {
    let (proxy, dns, resolver) = match mode {
        DnsMode::Virtual => (format!("socks5://127.0.0.1:{port}"), "virtual", None),
        DnsMode::OverTcp(ip) => (format!("socks5://127.0.0.1:{port}"), "over-tcp", Some(ip)),
        DnsMode::AuthenticatedVirtual { resolver, password } => {
            if password.len() != 36 || !password.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
            {
                return None;
            }
            (
                format!("socks5://lalune:{password}@127.0.0.1:{port}"),
                "virtual",
                Some(resolver),
            )
        }
    };
    let mut args =
        Args::try_parse_from(["lalune-soar-ios-tun", "--proxy", &proxy, "--dns", dns]).ok()?;
    if let Some(ip) = resolver {
        let o = ip.octets();
        if o[0] == 0
            || ip.is_loopback()
            || o[0] >= 224
            || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
        {
            return None;
        }
        args.dns_addr(IpAddr::V4(ip));
    }
    Some(args)
}

fn tunnel_args(port: u16, dns: Option<Ipv4Addr>) -> Option<Args> {
    configured_args(port, dns.map_or(DnsMode::Virtual, DnsMode::OverTcp))
}

fn start(fd: i32, mtu: u16, port: u16, dns: Option<Ipv4Addr>) -> Option<Tunnel> {
    launch(fd, mtu, tunnel_args(port, dns)?)
}

fn launch(fd: i32, mtu: u16, args: Args) -> Option<Tunnel> {
    let owned = unsafe { BorrowedFd::borrow_raw(fd) }
        .try_clone_to_owned()
        .ok()?;
    let socket = UnixDatagram::from(owned);
    socket.set_nonblocking(true).ok()?;
    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    let (ready, result) = mpsc::sync_channel(1);
    let worker = thread::Builder::new()
        .name("lalune-soar-ios-tun".into())
        .spawn(move || {
            let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                return;
            };
            runtime.block_on(async move {
            let Ok(socket) = AsyncDatagram::from_std(socket) else { return };
            if ready.send(()).is_err() { return; }
            tokio::select! {
                _ = worker_cancel.cancelled() => {},
                _ = tun2proxy::run(PacketSocket(socket), mtu, args, worker_cancel.clone()) => {},
            }
        });
        })
        .ok()?;
    if result.recv_timeout(Duration::from_secs(3)).is_err() {
        cancel.cancel();
        return None;
    }
    Some(Tunnel { cancel, worker })
}

/// The fd is a live connected SOCK_DGRAM socket and remains caller-owned.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_tun_start(fd: i32, mtu: u16, port: u16) -> *mut c_void {
    if fd < 0 || port == 0 || !(576..=9000).contains(&mtu) {
        return std::ptr::null_mut();
    }
    start(fd, mtu, port, None).map_or(std::ptr::null_mut(), |t| Box::into_raw(Box::new(t)).cast())
}

/// Uses the chosen resolver through the existing SOCKS transport. tun2proxy
/// converts UDP DNS into TCP; explicit TCP DNS already goes through SOCKS.
///
/// # Safety
/// fd must be a live caller-owned connected SOCK_DGRAM socket.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_tun_start_with_dns(
    fd: i32,
    mtu: u16,
    port: u16,
    dns_ipv4: u32,
) -> *mut c_void {
    if fd < 0 || port == 0 || !(576..=9000).contains(&mtu) {
        return std::ptr::null_mut();
    }
    start(fd, mtu, port, Some(Ipv4Addr::from(dns_ipv4)))
        .map_or(std::ptr::null_mut(), |t| Box::into_raw(Box::new(t)).cast())
}

/// Use authenticated SOCKS and virtual DNS, preserving original hostnames for
/// the routing policy. The resolver is used for non-address DNS records.
/// # Safety
/// fd must be a live caller-owned datagram socket, password valid NUL-terminated UTF-8.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_tun_start_routed(
    fd: i32,
    mtu: u16,
    port: u16,
    dns_ipv4: u32,
    password: *const c_char,
) -> *mut c_void {
    if fd < 0 || port == 0 || !(576..=9000).contains(&mtu) || password.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(password) = (unsafe { CStr::from_ptr(password) }).to_str() else {
        return std::ptr::null_mut();
    };
    let Some(args) = configured_args(
        port,
        DnsMode::AuthenticatedVirtual {
            resolver: Ipv4Addr::from(dns_ipv4),
            password,
        },
    ) else {
        return std::ptr::null_mut();
    };
    launch(fd, mtu, args).map_or(std::ptr::null_mut(), |t| Box::into_raw(Box::new(t)).cast())
}

/// Pass NULL or a valid serialized handle not being released concurrently.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_tun_running(handle: *const c_void) -> bool {
    unsafe { handle.cast::<Tunnel>().as_ref() }.is_some_and(|t| !t.worker.is_finished())
}

/// Consume a handle once. The caller retains its socket.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_tun_stop(handle: *mut c_void) {
    if !handle.is_null() {
        let tunnel = unsafe { Box::from_raw(handle.cast::<Tunnel>()) };
        tunnel.cancel.cancel();
        let _ = tunnel.worker.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::AsRawFd;

    #[test]
    fn explicit_dns_uses_tcp_without_disabling_virtual_default() {
        use tun2proxy::ArgDns;
        let ip = Ipv4Addr::new(9, 9, 9, 9);
        let explicit = tunnel_args(1080, Some(ip)).unwrap();
        assert_eq!(explicit.dns, ArgDns::OverTcp);
        assert_eq!(explicit.dns_addr, IpAddr::V4(ip));
        assert_eq!(tunnel_args(1080, None).unwrap().dns, ArgDns::Virtual);
        assert!(tunnel_args(1080, Some(Ipv4Addr::LOCALHOST)).is_none());
        assert!(tunnel_args(1080, Some(Ipv4Addr::new(198, 18, 0, 1))).is_none());
    }

    #[test]
    fn packet_socket_sends_custom_resolver_requests_through_socks() {
        use std::{
            io::{Read, Write},
            net::TcpListener,
            time::Instant,
        };

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        let (tun, app) = UnixDatagram::pair().unwrap();
        app.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let resolver = Ipv4Addr::new(9, 9, 9, 9);
        let bridge = start(tun.as_raw_fd(), 1280, port, Some(resolver)).unwrap();
        let dns =
            b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04soar\x04test\x00\x00\x01\x00\x01";
        let server = thread::spawn(move || {
            let deadline = Instant::now() + Duration::from_secs(5);
            let mut socket = loop {
                match listener.accept() {
                    Ok((socket, _)) => break socket,
                    Err(e)
                        if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline =>
                    {
                        thread::sleep(Duration::from_millis(5))
                    }
                    Err(e) => panic!("SOCKS accept failed: {e}"),
                }
            };
            socket.set_nonblocking(false).unwrap();
            socket
                .set_read_timeout(Some(Duration::from_secs(3)))
                .unwrap();
            socket
                .set_write_timeout(Some(Duration::from_secs(3)))
                .unwrap();
            let mut greeting = [0; 2];
            socket.read_exact(&mut greeting).unwrap();
            assert_eq!(greeting[0], 5);
            let mut methods = vec![0; usize::from(greeting[1])];
            socket.read_exact(&mut methods).unwrap();
            assert!(methods.contains(&0));
            socket.write_all(&[5, 0]).unwrap();
            let mut request = [0; 10];
            socket.read_exact(&mut request).unwrap();
            assert_eq!(request, [5, 1, 0, 1, 9, 9, 9, 9, 0, 53]);
            socket.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).unwrap();
            let mut length = [0; 2];
            socket.read_exact(&mut length).unwrap();
            let mut query = vec![0; usize::from(u16::from_be_bytes(length))];
            socket.read_exact(&mut query).unwrap();
            assert!(&query[12..] == &dns[12..]);
            query[2..4].copy_from_slice(&0x8180_u16.to_be_bytes());
            query[6..8].copy_from_slice(&1_u16.to_be_bytes());
            query.extend([0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 20, 0, 4, 192, 0, 2, 1]);
            socket
                .write_all(&(query.len() as u16).to_be_bytes())
                .unwrap();
            socket.write_all(&query).unwrap();
        });
        let mut ipv4 = [
            0x45_u8,
            0,
            0,
            (28 + dns.len()) as u8,
            0,
            1,
            0,
            0,
            64,
            17,
            0,
            0,
            10,
            66,
            67,
            12,
            9,
            9,
            9,
            9,
        ];
        let sum: u32 = ipv4
            .chunks_exact(2)
            .map(|pair| u32::from(u16::from_be_bytes([pair[0], pair[1]])))
            .sum();
        let checksum = !(((sum & 0xffff) + (sum >> 16)) as u16);
        ipv4[10..12].copy_from_slice(&checksum.to_be_bytes());
        let udp = [0x9c, 0x40, 0, 53, 0, (8 + dns.len()) as u8, 0, 0];
        let packet = [&ipv4[..], &udp[..], &dns[..]].concat();
        app.send(&packet).unwrap();
        let mut response = [0; 512];
        let received = app.recv(&mut response);
        bridge.cancel.cancel();
        bridge.worker.join().unwrap();
        server.join().unwrap();
        let read = received.unwrap();
        assert_eq!(&response[12..16], &resolver.octets());
        assert_eq!(&response[28..30], &dns[..2]);
        assert_eq!(&response[read - 4..read], &[192, 0, 2, 1]);
    }

    #[test]
    fn packet_socket_answers_virtual_dns() {
        let (tun, app) = UnixDatagram::pair().unwrap();
        app.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let bridge = start(tun.as_raw_fd(), 1300, 1080, None).unwrap();
        let dns =
            b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04soar\x04test\x00\x00\x01\x00\x01";
        let mut ipv4 = [
            0x45_u8,
            0,
            0,
            (28 + dns.len()) as u8,
            0,
            1,
            0,
            0,
            64,
            17,
            0,
            0,
            10,
            66,
            67,
            12,
            198,
            18,
            0,
            1,
        ];
        let sum: u32 = ipv4
            .chunks_exact(2)
            .map(|pair| u32::from(u16::from_be_bytes([pair[0], pair[1]])))
            .sum();
        let checksum = !(((sum & 0xffff) + (sum >> 16)) as u16);
        ipv4[10..12].copy_from_slice(&checksum.to_be_bytes());
        let udp = [0x9c, 0x40, 0, 53, 0, (8 + dns.len()) as u8, 0, 0];
        let packet = [&ipv4[..], &udp[..], &dns[..]].concat();
        app.send(&packet).unwrap();
        let mut response = [0; 512];
        let read = app.recv(&mut response).unwrap();
        assert!(read > 40);
        let payload = &response[28..read];
        assert_eq!(&payload[..2], &dns[..2]);
        assert_eq!(u16::from_be_bytes([payload[6], payload[7]]), 1);
        assert_eq!(payload[payload.len() - 4], 198);
        assert!((18..=19).contains(&payload[payload.len() - 3]));
        bridge.cancel.cancel();
        bridge.worker.join().unwrap();
        tun.send(b"still open").unwrap();
        assert_eq!(app.recv(&mut response).unwrap(), 10);
    }
}
