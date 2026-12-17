// SPDX-License-Identifier: Apache-2.0
//! Bridge for the TUN fd created by Android VpnService. The app owns the
//! original fd and DNS routing, while this thread owns a duplicate until stop.

use clap::Parser;
use jni::{
    JNIEnv,
    objects::JObject,
    sys::{JNI_FALSE, JNI_TRUE, jboolean, jint, jlong},
};
use std::{
    os::fd::{AsRawFd, BorrowedFd},
    sync::mpsc,
    thread::{self, JoinHandle},
    time::Duration,
};
use tun2proxy::{Args, CancellationToken};

struct Tunnel {
    cancel: CancellationToken,
    worker: JoinHandle<()>,
}

fn tunnel_args(port: u16) -> Result<Args, clap::Error> {
    Args::try_parse_from([
        "lalune-soar-tun",
        "--proxy",
        &format!("socks5://127.0.0.1:{port}"),
        "--dns",
        "virtual",
    ])
}

fn start(fd: i32, mtu: u16, port: u16) -> Option<Tunnel> {
    // All supported callers hold the VpnService ParcelFileDescriptor open
    // through this call. Clone it before passing ownership to the thread.
    let fd = unsafe { BorrowedFd::borrow_raw(fd) }
        .try_clone_to_owned()
        .ok()?;
    let args = tunnel_args(port).ok()?;
    let cancel = CancellationToken::new();
    let worker_cancel = cancel.clone();
    let (ready_tx, ready_rx) = mpsc::sync_channel(1);
    let worker = thread::Builder::new()
        .name("lalune-soar-tun".into())
        .spawn(move || {
            let Ok(runtime) = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
            else {
                return;
            };
            let raw_fd = fd.as_raw_fd();
            runtime.block_on(async move {
                let mut config = tun::Configuration::default();
                config
                    .raw_fd(raw_fd)
                    .close_fd_on_drop(false)
                    .mtu(mtu);
                let Ok(device) = tun::create_as_async(&config) else {
                    return;
                };
                if ready_tx.send(()).is_err() {
                    return;
                }
                // Do not invoke the global C API, which can exit the app on
                // shutdown timeout. Support clean cancellation per instance.
                tokio::select! {
                    _ = worker_cancel.cancelled() => {}
                    _ = tun2proxy::run(device, mtu, args, worker_cancel.clone()) => {}
                }
            });
            // The async runtime and its device tasks are fully gone before
            // closing the descriptor. The VpnService retains its original.
            drop(runtime);
            drop(fd);
        })
        .ok()?;
    if ready_rx.recv_timeout(Duration::from_secs(3)).is_err() {
        cancel.cancel();
        let _ = worker.join();
        return None;
    }
    Some(Tunnel { cancel, worker })
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_lalune_lalune_SoarTunNative_startTun(
    _env: JNIEnv<'_>,
    _object: JObject<'_>,
    fd: jint,
    mtu: jint,
    port: jint,
) -> jlong {
    let (Ok(mtu), Ok(port)) = (u16::try_from(mtu), u16::try_from(port)) else {
        return 0;
    };
    if fd < 0 || port == 0 || !(576..=9000).contains(&mtu) {
        return 0;
    }
    start(fd, mtu, port)
        .map(|tunnel| Box::into_raw(Box::new(tunnel)) as jlong)
        .unwrap_or(0)
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_lalune_lalune_SoarTunNative_tunRunning(
    _env: JNIEnv<'_>,
    _object: JObject<'_>,
    handle: jlong,
) -> jboolean {
    if handle == 0 {
        return JNI_FALSE;
    }
    // Kotlin's tunnelMutex serializes reads and destruction of the handle.
    if unsafe { &*(handle as *const Tunnel) }.worker.is_finished() {
        JNI_FALSE
    } else {
        JNI_TRUE
    }
}

#[unsafe(no_mangle)]
pub extern "system" fn Java_com_lalune_lalune_SoarTunNative_stopTun(
    _env: JNIEnv<'_>,
    _object: JObject<'_>,
    handle: jlong,
) {
    if handle != 0 {
        // The serialized caller relinquishes this handle exactly once.
        let tunnel = unsafe { Box::from_raw(handle as *mut Tunnel) };
        tunnel.cancel.cancel();
        let _ = tunnel.worker.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_a_local_socks_proxy_with_virtual_dns_is_configured() {
        let args = tunnel_args(47234).unwrap();
        assert_eq!(args.dns, tun2proxy::ArgDns::Virtual);
        assert_eq!(args.proxy.proxy_type, tun2proxy::ProxyType::Socks5);
        assert_eq!(args.proxy.addr.unwrap().to_string(), "127.0.0.1:47234");
        assert!(!args.setup);
    }

    #[test]
    fn fake_tun_answers_virtual_dns_and_stop_leaves_original_fd_open() {
        use std::os::unix::net::UnixDatagram;

        let (tun, app) = UnixDatagram::pair().unwrap();
        app.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let bridge = start(tun.as_raw_fd(), 1300, 1080).unwrap();

        // DNS question with an A record request for soar.test. No network
        // access is needed: tun2proxy's virtual DNS synthesizes the answer.
        let dns = b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x04soar\x04test\x00\x00\x01\x00\x01";
        let mut header = [
            0x45_u8, 0, 0, (20 + 8 + dns.len()) as u8,
            0, 1, 0, 0, 64, 17, 0, 0,
            10, 66, 67, 12, 198, 18, 0, 1,
        ];
        let sum: u32 = header
            .chunks_exact(2)
            .map(|pair| u32::from(u16::from_be_bytes([pair[0], pair[1]])))
            .sum();
        let checksum = !(((sum & 0xffff) + (sum >> 16)) as u16);
        header[10..12].copy_from_slice(&checksum.to_be_bytes());
        let udp = [0x9c, 0x40, 0, 53, 0, (8 + dns.len()) as u8, 0, 0];
        let query = [&header[..], &udp[..], &dns[..]].concat();
        app.send(&query).unwrap();
        let mut reply = [0; 512];
        let n = app.recv(&mut reply).unwrap();
        assert!(n > 40);
        let payload = &reply[28..n];
        assert_eq!(&payload[..2], &dns[..2]);
        assert_eq!(u16::from_be_bytes([payload[6], payload[7]]), 1);
        assert_eq!(payload[payload.len() - 4], 198);
        assert!((18..=19).contains(&payload[payload.len() - 3]));

        bridge.cancel.cancel();
        bridge.worker.join().unwrap();
        tun.send(b"original fd still open").unwrap();
        assert_eq!(app.recv(&mut reply).unwrap(), 22);
    }
}
