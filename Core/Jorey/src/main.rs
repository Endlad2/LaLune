// SPDX-License-Identifier: Apache-2.0

use std::{
    ffi::{CString, c_char, c_void},
    io::{BufRead, Read},
    net::SocketAddr,
    ptr::NonNull,
    time::Duration,
};

use anyhow::{Context, Result, ensure};
use base64::{
    Engine as _,
    engine::general_purpose::{URL_SAFE, URL_SAFE_NO_PAD},
};
use serde_json::{Value, json};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpStream,
    time::timeout,
};
use tun2proxy::{ArgDns, Args, CancellationToken};

use jorey as _;

const MTU: u16 = 1400;
const MAX_PROFILE_LINE: u64 = ("jorey://".len() + 32_768 + 1) as u64;

unsafe extern "C" {
    fn jorey_client_start(configuration: *const c_char) -> *mut c_void;
    fn jorey_client_stop(client: *mut c_void);
}

struct Proxy(NonNull<c_void>);

impl Proxy {
    fn start(profile: &Value, socks: SocketAddr) -> Result<Self> {
        let config = CString::new(
            json!({
                "socks": socks,
                "kcp": "127.0.0.1:0",
                "wss": profile["wss"],
                "https": profile["https"],
                "tls_name": profile["tlsName"],
                "seed": profile["seed"],
                "ca_pem": profile["caPem"],
                "psk": profile["psk"],
                "key_id": profile["clientId"],
            })
            .to_string(),
        )?;
        // Jorey parses and copies the JSON before returning its client handle.
        NonNull::new(unsafe { jorey_client_start(config.as_ptr()) })
            .map(Self)
            .context("could not start Jorey")
    }
}

impl Drop for Proxy {
    fn drop(&mut self) {
        unsafe { jorey_client_stop(self.0.as_ptr()) };
    }
}

fn read_profile() -> Result<Value> {
    let mut line = Vec::new();
    std::io::stdin()
        .lock()
        .take(MAX_PROFILE_LINE)
        .read_until(b'\n', &mut line)?;
    ensure!(
        line.pop() == Some(b'\n'),
        "missing or oversized Jorey profile"
    );
    let link = std::str::from_utf8(&line)?.trim();
    let (scheme, encoded) = link.split_once("://").context("expected jorey://")?;
    ensure!(scheme.eq_ignore_ascii_case("jorey"), "expected jorey://");
    let payload = URL_SAFE_NO_PAD
        .decode(encoded)
        .or_else(|_| URL_SAFE.decode(encoded))?;
    let profile: Value = serde_json::from_slice(&payload)?;
    ensure!(profile["version"] == 1, "unsupported Jorey profile version");
    Ok(profile)
}

fn endpoint(profile: &Value, key: &str) -> Result<SocketAddr> {
    let address: SocketAddr = profile[key]
        .as_str()
        .context("missing Jorey endpoint")?
        .parse()?;
    ensure!(address.port() != 0, "invalid Jorey endpoint port");
    Ok(address)
}

async fn check_proxy(socks: SocketAddr) -> Result<()> {
    // Successful CONNECT confirms the issued PSK and the remote TCP path.
    let mut stream = TcpStream::connect(socks).await?;
    stream.write_all(&[5, 1, 0]).await?;
    let mut method = [0; 2];
    stream.read_exact(&mut method).await?;
    ensure!(method == [5, 0], "Jorey SOCKS negotiation failed");
    stream.write_all(&[5, 1, 0, 1, 1, 1, 1, 1, 1, 187]).await?;
    let mut reply = [0; 4];
    stream.read_exact(&mut reply).await?;
    ensure!(reply[..2] == [5, 0], "Jorey server rejected the connection");
    // SOCKS replies carry a bound address and port even for a health check.
    let address_len = match reply[3] {
        1 => 4,
        3 => stream.read_u8().await? as usize,
        4 => 16,
        _ => anyhow::bail!("invalid Jorey SOCKS response"),
    };
    let mut address_and_port = [0; 257];
    stream
        .read_exact(&mut address_and_port[..address_len + 2])
        .await?;
    stream.shutdown().await?;
    Ok(())
}

#[cfg(not(target_os = "android"))]
async fn tunnel(
    args: Args,
    bypass: &[String],
    socks: SocketAddr,
    shutdown: CancellationToken,
) -> Result<()> {
    use tproxy_config::{TUN_GATEWAY, TUN_IPV4, TUN_NETMASK};
    use tun::AbstractDevice;

    let mut config = tun::Configuration::default();
    config
        .address(TUN_IPV4)
        .netmask(TUN_NETMASK)
        .destination(TUN_GATEWAY)
        .mtu(MTU)
        .up();
    #[cfg(target_os = "linux")]
    config.tun_name("jorey0");
    #[cfg(target_os = "windows")]
    config.tun_name("LaLune Jorey");
    let device = tun::create_as_async(&config)?;
    let name = device.tun_name()?;
    ensure!(!shutdown.is_cancelled(), "connection cancelled");
    let bypass = bypass
        .iter()
        .map(|prefix| prefix.parse())
        .collect::<Result<Vec<_>, _>>()?;
    let routes = tproxy_config::TproxyArgs::new()
        .tun_name(&name)
        .tun_dns(args.dns_addr)
        .proxy_addr(socks)
        .bypass_ips(&bypass)
        .ipv6_default_route(args.ipv6_enabled);
    let restore = tproxy_config::tproxy_setup(&routes).await?;
    println!("JOREY_TUN_READY {name}");
    let result = tun2proxy::run(device, MTU, args, shutdown).await;
    tproxy_config::tproxy_remove(Some(restore)).await?;
    result.map_err(|error| anyhow::anyhow!("{error}"))?;
    Ok(())
}

#[tokio::main]
async fn main() -> Result<()> {
    let profile = read_profile()?;
    let wss = endpoint(&profile, "wss")?;
    let https = endpoint(&profile, "https")?;
    let mut options = std::env::args().skip(1);
    let first = options.next();
    let check_only = first.as_deref() == Some("--check");
    #[cfg(not(target_os = "android"))]
    let mut bypass = [wss.ip(), https.ip()]
        .map(|ip| {
            let bits = if ip.is_ipv4() { 32 } else { 128 };
            format!("{ip}/{bits}")
        })
        .to_vec();
    #[cfg(target_os = "android")]
    let _ = (wss, https);

    let shutdown = CancellationToken::new();
    if !check_only {
        let stop = shutdown.clone();
        std::thread::spawn(move || {
            let _ = std::io::copy(&mut std::io::stdin().lock(), &mut std::io::sink());
            stop.cancel();
        });
    }

    let socks = std::net::TcpListener::bind("127.0.0.1:0")?.local_addr()?;
    let _proxy = Proxy::start(&profile, socks)?;
    tokio::select! {
        _ = shutdown.cancelled() => return Ok(()),
        result = timeout(Duration::from_secs(20), check_proxy(socks)) => result.context("Jorey connection timed out")??,
    }
    if check_only {
        println!("JOREY_PROXY_READY");
        return Ok(());
    }

    let mut args = Args::default();
    args.proxy = format!("socks5://{socks}").parse()?;
    args.dns = ArgDns::OverTcp;
    args.dns_addr = "1.1.1.1".parse()?;
    // Only IPv4 is configured on the desktop TUN. Filter AAAA in DNS
    // replies so applications use the working TCP route through SOCKS5.
    args.ipv6_enabled = false;

    #[cfg(not(target_os = "android"))]
    {
        unsafe {
            tun2proxy::tun2proxy_set_traffic_status_callback(
                1,
                Some(print_traffic),
                std::ptr::null_mut(),
            );
        }
        if let Some(first) = first {
            bypass.push(first);
        }
        bypass.extend(options);
        bypass.sort_unstable();
        bypass.dedup();
        tunnel(args, &bypass, socks, shutdown).await
    }
    #[cfg(target_os = "android")]
    {
        android::tunnel(
            args,
            &first.context("missing VPN descriptor socket")?,
            shutdown,
        )
        .await
    }
}

#[cfg(target_os = "android")]
mod android;

#[cfg(not(target_os = "android"))]
unsafe extern "C" fn print_traffic(status: *const tun2proxy::TrafficStatus, _: *mut c_void) {
    // tun2proxy supplies a pointer to a live snapshot for this call.
    if let Some(status) = unsafe { status.as_ref() } {
        println!("JOREY_TRAFFIC {} {}", status.rx, status.tx);
    }
}
