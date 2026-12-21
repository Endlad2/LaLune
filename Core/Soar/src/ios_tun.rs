// SPDX-License-Identifier: Apache-2.0
//! Packet-preserving adapter for a public NetworkExtension packetFlow bridge.
use clap::Parser;
use std::{
    ffi::c_void,
    io,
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
    fn poll_read(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        self.0.poll_recv(cx, buf)
    }
}

impl AsyncWrite for PacketSocket {
    fn poll_write(self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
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

fn start(fd: i32, mtu: u16, port: u16) -> Option<Tunnel> {
    let owned = unsafe { BorrowedFd::borrow_raw(fd) }.try_clone_to_owned().ok()?;
    let socket = UnixDatagram::from(owned);
    socket.set_nonblocking(true).ok()?;
    let args = Args::try_parse_from([
        "lalune-soar-ios-tun", "--proxy", &format!("socks5://127.0.0.1:{port}"),
        "--dns", "virtual",
    ]).ok()?;
    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    let (ready, result) = mpsc::sync_channel(1);
    let worker = thread::Builder::new().name("lalune-soar-ios-tun".into()).spawn(move || {
        let Ok(runtime) = tokio::runtime::Builder::new_current_thread().enable_all().build() else { return };
        runtime.block_on(async move {
            let Ok(socket) = AsyncDatagram::from_std(socket) else { return };
            if ready.send(()).is_err() { return; }
            tokio::select! {
                _ = worker_cancel.cancelled() => {},
                _ = tun2proxy::run(PacketSocket(socket), mtu, args, worker_cancel.clone()) => {},
            }
        });
    }).ok()?;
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
    start(fd, mtu, port).map_or(std::ptr::null_mut(), |t| Box::into_raw(Box::new(t)).cast())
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
    fn packet_socket_answers_virtual_dns() {
        let (tun, app) = UnixDatagram::pair().unwrap();
        app.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let bridge = start(tun.as_raw_fd(), 1300, 1080).unwrap();
        let dns = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04soar\x04test\x00\x00\x01\x00\x01";
        let mut ipv4 = [0x45_u8, 0, 0, (28 + dns.len()) as u8, 0, 1, 0, 0, 64, 17, 0, 0, 10, 66, 67, 12, 198, 18, 0, 1];
        let sum: u32 = ipv4.chunks_exact(2)
            .map(|pair| u32::from(u16::from_be_bytes([pair[0], pair[1]]))).sum();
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
