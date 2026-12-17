// SPDX-License-Identifier: Apache-2.0

use anyhow::{anyhow, Result};
use std::net::{IpAddr, SocketAddr};
use tokio::process::Child;
use tun2proxy::{ArgDns, Args, CancellationToken};

pub struct Tunnel {
    cancel: CancellationToken,
    task: tokio::task::JoinHandle<()>,
}

impl Tunnel {
    pub fn spawn(
        mut child: Child,
        socket: SocketAddr,
        resolvers: &[String],
        runtime: std::sync::Arc<crate::vpn::VpnRuntime>,
        events: crate::events::EventBus,
    ) -> Result<Self> {
        use tun_soar::AbstractDevice;

        let mut args = Args::default();
        args.proxy(format!("socks5://{socket}").as_str().try_into().map_err(|_| anyhow!("invalid local Soar listener"))?);
        args.dns(ArgDns::Virtual).ipv6_enabled(true);
        #[cfg(not(target_os = "linux"))]
        if resolvers.iter().filter_map(|r| crate::soar::Profile::resolver_ip(r)).any(|ip| ip.is_ipv6()) {
            anyhow::bail!("Soar TUN currently needs IPv4 resolvers on this platform");
        }
        // DNS carrier sockets must keep using their physical routes after installing the TUN.
        let mut ips = Vec::new();
        for resolver in resolvers {
            let ip = crate::soar::Profile::resolver_ip(resolver).ok_or_else(|| anyhow!("invalid Soar resolver"))?;
            if !ips.contains(&ip) {
                ips.push(ip);
                args.bypass(format!("{ip}/{}", if ip.is_ipv4() { 32 } else { 128 }).parse().map_err(|_| anyhow!("invalid bypass address"))?);
            }
        }
        let dns: IpAddr = "198.18.0.1".parse().unwrap();
        args.dns_addr(dns);
        const MTU: u16 = 1400;
        let mut cfg = tun_soar::Configuration::default();
        cfg.address(tproxy_config::TUN_IPV4)
            .netmask(tproxy_config::TUN_NETMASK)
            .destination(tproxy_config::TUN_GATEWAY)
            .mtu(MTU)
            .up();
        #[cfg(target_os = "windows")]
        cfg.tun_name("LaLune Soar");
        #[cfg(target_os = "linux")]
        cfg.platform_config(|pc| {
            pc.ensure_root_privileges(true);
        });
        let dev = tun_soar::create_as_async(&cfg)?;
        let name = dev.tun_name()?;
        #[cfg(target_os = "linux")]
        let routing = tproxy_config::TproxyArgs::new()
            .tun_dns(dns)
            .proxy_addr(socket)
            .bypass_ips(&args.bypass)
            .ipv6_default_route(true)
            .tun_name(&name);
        let runtime_cancel = CancellationToken::new();
        let cancel = runtime_cancel.clone();
        let task = tokio::spawn(async move {
            use std::sync::atomic::Ordering;
            #[cfg(target_os = "linux")]
            let routes = tproxy_config::tproxy_setup(&routing).await.map_err(anyhow::Error::from);
            #[cfg(target_os = "macos")]
            let routes = crate::macos_tun::install_soar_routes(
                &name, &dns.to_string(), ips, events.clone(),
            );
            #[cfg(target_os = "windows")]
            let routes = WindowsRoutes::install(&name, dns, ips);
            let route_state = match routes {
                Ok(routes) => routes,
                Err(error) => {
                    runtime.set_phase("error", "Не удалось настроить маршруты Soar");
                    events.emit(crate::events::Event::error(format!("Soar routes: {error}")));
                    let _ = child.kill().await;
                    return;
                }
            };
            if !cancel.is_cancelled() {
                *runtime.started_at.lock() = Some(std::time::Instant::now());
                *runtime.session_id.lock() = uuid::Uuid::new_v4().to_string();
                *runtime.tun_conf.lock() = Some(crate::vpn::TunConf {
                    ip: tproxy_config::TUN_IPV4.to_string(),
                    dns: dns.to_string(),
                    mtu: MTU,
                });
                runtime.running.store(true, Ordering::Release);
                runtime.set_phase("connected", "Подключено");
                events.emit(crate::events::Event::status_detail(true, "connected", "Подключено"));
            }
            let bridge = tun2proxy::run(dev, MTU, args, cancel.clone());
            tokio::pin!(bridge);
            let failure = tokio::select! {
                result = &mut bridge => result.err().map(|error| error.to_string()),
                _ = child.wait() => {
                    cancel.cancel();
                    let _ = (&mut bridge).await;
                    Some("Soar stopped".to_string())
                }
            };
            #[cfg(target_os = "linux")]
            if let Err(error) = tproxy_config::tproxy_remove(Some(route_state)).await {
                events.emit(crate::events::Event::error(format!("Soar route cleanup: {error}")));
            }
            #[cfg(not(target_os = "linux"))]
            drop(route_state);
            let _ = child.kill().await;
            runtime.running.store(false, Ordering::Release);
            *runtime.tun_conf.lock() = None;
            if let Some(error) = failure {
                runtime.set_phase("error", "Туннель Soar остановлен");
                events.emit(crate::events::Event::error(error));
            }
        });
        Ok(Self { cancel: runtime_cancel, task })
    }

    pub async fn stop(self) {
        self.cancel.cancel();
        let _ = self.task.await;
    }
}

#[cfg(target_os = "windows")]
struct WindowsRoutes {
    undo: Vec<Vec<String>>,
}

#[cfg(target_os = "windows")]
impl WindowsRoutes {
    fn netsh(args: &[String]) -> Result<()> {
        use std::{os::windows::process::CommandExt, process::Command};
        let output = Command::new("netsh").args(args).creation_flags(0x08000000).output()?;
        anyhow::ensure!(output.status.success(), "Soar could not configure the Windows network adapter");
        Ok(())
    }

    fn install(name: &str, dns: IpAddr, peers: Vec<IpAddr>) -> Result<Self> {
        let mut routes = Self { undo: Vec::new() };
        let gw = crate::vpn::get_physical_gateway();
        anyhow::ensure!(gw.parse::<std::net::Ipv4Addr>().is_ok(), "Soar needs a physical default gateway");
        for ip in peers.into_iter().filter(|ip| !ip.is_loopback()) {
            use std::{os::windows::process::CommandExt, process::Command};
            let peer = ip.to_string();
            // The Windows route tool selects the physical interface from its next hop.
            let status = Command::new("route").args(["add", &peer, "mask", "255.255.255.255", &gw])
                .creation_flags(0x08000000).status()?;
            anyhow::ensure!(status.success(), "Soar could not install a resolver bypass");
            routes.undo.push(vec!["route".into(), peer, gw.clone()]);
        }
        let iface = format!("interface={name}");
        for (family, prefix, hop) in [
            ("ipv4", "0.0.0.0/1", "0.0.0.0"),
            ("ipv4", "128.0.0.0/1", "0.0.0.0"),
            ("ipv6", "::/1", "::"),
            ("ipv6", "8000::/1", "::"),
        ] {
            let prefix = format!("prefix={prefix}");
            let hop = format!("nexthop={hop}");
            Self::netsh(&["interface".into(), family.into(), "add".into(),
                "route".into(), prefix.clone(), iface.clone(), hop.clone(), "store=active".into()])?;
            routes.undo.push(vec!["interface".into(), family.into(), "delete".into(),
                "route".into(), prefix, iface.clone(), hop, "store=active".into()]);
        }
        Self::netsh(&["interface".into(), "ipv4".into(), "add".into(), "dnsservers".into(),
            format!("name={name}"), format!("address={dns}"), "index=1".into(), "validate=no".into()])?;
        routes.undo.push(vec!["interface".into(), "ipv4".into(), "delete".into(),
            "dnsservers".into(), format!("name={name}"), format!("address={dns}"), "validate=no".into()]);
        Ok(routes)
    }
}

#[cfg(target_os = "windows")]
impl Drop for WindowsRoutes {
    fn drop(&mut self) {
        use std::{os::windows::process::CommandExt, process::Command};
        for args in self.undo.iter().rev() {
            if args[0] == "route" {
                let _ = Command::new("route").args(["delete", &args[1], "mask", "255.255.255.255", &args[2]])
                    .creation_flags(0x08000000).output();
            } else {
                let _ = Self::netsh(args);
            }
        }
    }
}
