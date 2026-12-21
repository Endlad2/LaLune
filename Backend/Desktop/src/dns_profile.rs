// SPDX-License-Identifier: Apache-2.0

use crate::protocol::ProtocolKind;
use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::time::Duration;
use url::{Host, Url};

pub const MODES: [&str; 5] = ["dns", "dot", "doh", "doq", "auto"];
pub const LOOPBACK: &str = "127.0.0.1";
pub const RELAY_PORT: u16 = lalune_dns::DEFAULT_PORT;
const DNS: &str = "77.88.8.8";
const DOT: &str = "tls://dns.google|8.8.8.8";
const DOH: &str = "https://cloudflare-dns.com/dns-query|1.1.1.1";
const DOQ: &str = "quic://unfiltered.adguard-dns.com|94.140.14.140";

#[derive(Clone, Debug, Default, Deserialize, Serialize)]
#[serde(default)]
pub struct DnsProfile {
    dns_type: String,
    dns_address: String,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    dns_auto: BTreeMap<String, String>,
}

struct Endpoint {
    mode: &'static str,
    ip: Option<Ipv4Addr>,
    host: String,
    port: u16,
    path: String,
}

fn ipv4(s: &str) -> Result<Ipv4Addr> {
    let ip: Ipv4Addr = s.parse().context("Укажите IPv4 DNS-сервера")?;
    ensure!(
        !ip.is_unspecified() && !ip.is_loopback() && !ip.is_multicast() && !ip.is_broadcast(),
        "Недопустимый IPv4 DNS-сервера"
    );
    Ok(ip)
}

fn default_for(mode: &str) -> &'static str {
    match mode {
        "dns" => DNS,
        "dot" => DOT,
        "doh" => DOH,
        "doq" => DOQ,
        _ => "",
    }
}

fn endpoint(mode: &str, address: &str) -> Result<Endpoint> {
    let mode = MODES.into_iter().find(|m| *m == mode && *m != "auto")
        .ok_or_else(|| anyhow!("Неизвестный тип DNS"))?;
    let address = address.trim();
    let address = if address.is_empty() { default_for(mode) } else { address };
    ensure!(address.len() <= 512 && !address.chars().any(|c| c.is_whitespace() || c.is_control()), "Недопустимый адрес DNS");
    if mode == "dns" {
        return Ok(Endpoint { mode, ip: Some(ipv4(address)?), host: String::new(), port: 53, path: String::new() });
    }

    let (str_url, bootstrap) = match address.split_once('|') {
        Some((url, ip)) => (url, Some(ipv4(ip)?)),
        None => (address, None),
    };
    let (scheme, port) = match mode { "dot" => ("tls", 853), "doh" => ("https", 443), _ => ("quic", 853) };
    let str_url = if !str_url.contains("://") { format!("{scheme}://{str_url}") } else { str_url.to_owned() };
    let url = Url::parse(&str_url).context("Некорректный адрес защищённого DNS")?;
    ensure!(url.scheme() == scheme && url.username().is_empty() && url.password().is_none()
        && url.query().is_none() && url.fragment().is_none(), "Адрес не соответствует типу DNS");
    let Host::Domain(host) = url.host().ok_or_else(|| anyhow!("Укажите имя TLS-сервера DNS"))? else {
        bail!("Для защищённого DNS укажите имя TLS-сервера, не IP");
    };
    ensure!(host.len() <= 253 && host.contains('.') && host.split('.').all(|label|
        !label.is_empty() && label.len() <= 63 && !label.starts_with('-') && !label.ends_with('-')
          && label.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')), "Недопустимое имя DNS-сервера");
    ensure!(mode == "doh" || matches!(url.path(), "" | "/"), "Путь поддерживается только в DoH");
    ensure!(!url.path().contains(','), "Недопустимый путь DoH");
    let port = url.port().unwrap_or(port);
    ensure!(port != 0, "Некорректный порт DNS");
    let path = if mode == "doh" && matches!(url.path(), "" | "/") { "/dns-query" } else { url.path() };
    Ok(Endpoint { mode, ip: bootstrap, host: host.to_ascii_lowercase(), port, path: path.into() })
}

impl Endpoint {
    async fn flag_value(self) -> Result<String> {
        let ip = match self.ip {
            Some(ip) => ip,
            None => {
                let found = tokio::time::timeout(Duration::from_secs(3), tokio::net::lookup_host((self.host.as_str(), self.port)))
                    .await.context("Не удалось определить bootstrap IP DNS: истекло время")??;
                found.filter_map(|a| match a.ip() {
                    IpAddr::V4(ip) => ipv4(&ip.to_string()).ok(),
                    _ => None,
                }).next().context("Не найден IPv4 DNS. Укажите bootstrap IP.")?
            },
        };
        let addr = SocketAddr::from((ip, self.port));
        Ok(match self.mode {
            "dns" => addr.to_string(),
            "doh" => format!("{addr},{},{}", self.host, self.path),
            _ => format!("{addr},{}", self.host),
        })
    }
}

impl DnsProfile {
    fn endpoints(&self) -> Result<Vec<Endpoint>> {
        ensure!(MODES.contains(&self.dns_type.as_str()), "Неизвестный тип DNS");
        if self.dns_type != "auto" {
            return Ok(vec![endpoint(&self.dns_type, &self.dns_address)?]);
        }
        ensure!(self.dns_address.trim().is_empty(), "В режиме Авто адрес задаётся отдельно для каждого типа DNS");
        // By default all four are configured. Explicit entries may replace
        // endpoints or use an empty string to disable that candidate.
        ["doq", "doh", "dot", "dns"].into_iter().filter_map(|m| match self.dns_auto.get(m) {
            Some(text) if text.trim().is_empty() => None,
            Some(text) => Some(endpoint(m, text)),
            None => Some(endpoint(m, default_for(m))),
        }).collect()
    }

    pub fn validate(&self) -> Result<()> {
        ensure!(self.dns_auto.len() <= 4 && self.dns_auto.keys().all(|m| matches!(m.as_str(), "doq" | "doh" | "dot" | "dns")), "Некорректные варианты DNS в Авто");
        ensure!(!self.endpoints()?.is_empty(), "Не настроено ни одного сервера DNS");
        Ok(())
    }

    pub fn mode(&self) -> &str { &self.dns_type }

    pub fn plain_address(&self) -> Result<String> {
        let candidate = endpoint("dns", &self.dns_address)?;
        Ok(candidate.ip.expect("plain endpoint has an IPv4").to_string())
    }

    pub async fn resolver_args(&self) -> Result<Vec<String>> {
        let mut args = vec!["--mode".into(), self.dns_type.clone(), "--port".into(), RELAY_PORT.to_string()];
        let endpoints = self.endpoints()?;
        for candidate in endpoints {
            let mode = candidate.mode;
            let resolved = candidate.flag_value().await;
            match resolved {
                Ok(value) => { args.push(format!("--{mode}")); args.push(value); },
                Err(error) if self.dns_type == "auto" => log::warn!("DNS bootstrap failed for {mode}: {error}"),
                Err(error) => return Err(error),
            }
        }
        ensure!(args.len() > 4, "DNS-серверы недоступны");
        if self.dns_type == "auto" {
            for mode in ["--doq", "--doh", "--dot", "--dns"] {
                if !args.iter().any(|arg| arg == mode) {
                    args.push(mode.into());
                    args.push("off".into());
                }
            }
        }
        Ok(args)
    }
}

pub fn validate_profiles(profiles: &BTreeMap<String, DnsProfile>) -> Result<()> {
    ensure!(profiles.len() <= 2048, "Слишком много профилей DNS");
    for (id, profile) in profiles {
        ensure!(id.parse::<i64>().is_ok_and(|n| n > 0 && n.to_string() == *id), "Некорректный ID профиля DNS");
        profile.validate()?;
    }
    Ok(())
}

pub fn supports_dns(kind: ProtocolKind) -> bool {
    matches!(kind, ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs | ProtocolKind::Mrtt)
      || (cfg!(any(target_os = "linux", target_os = "macos")) && kind == ProtocolKind::Tots)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn input_limits_and_transport_schemes() {
        for input in ["127.0.0.1", "0.0.0.0", "224.1.2.3", "1.1.1.1:53", "1.1.1.1\nfoo"] {
            assert!(endpoint("dns", input).is_err(), "{input}");
        }
        for input in ["http://cloudflare-dns.com/dns-query", "https://foo@example.com", "https://cloudflare-dns.com/dns-query?unsafe=yes", "https://1.1.1.1/dns-query"] {
            assert!(endpoint("doh", input).is_err(), "{input}");
        }
        assert!(endpoint("dns", "192.168.1.2").is_ok());
    }
    #[tokio::test]
    async fn ordered_auto_defaults_and_fixed_endpoint() {
        let mut profile = DnsProfile { dns_type: "auto".into(), ..Default::default() };
        let flags = profile.resolver_args().await.unwrap();
        assert_eq!(&flags[..4], ["--mode", "auto", "--port", "15353"]);
        assert_eq!(&flags[4..], [
            "--doq","94.140.14.140:853,unfiltered.adguard-dns.com",
            "--doh","1.1.1.1:443,cloudflare-dns.com,/dns-query",
            "--dot","8.8.8.8:853,dns.google",
            "--dns","77.88.8.8:53",
        ]);
        profile.dns_auto.insert("doq".into(), String::new());
        let flags = profile.resolver_args().await.unwrap();
        assert_eq!(&flags[4], "--doh");
        assert!(flags.windows(2).any(|pair| pair == ["--doq", "off"]));
        profile.dns_type = "dot".into();
        assert_eq!(&profile.resolver_args().await.unwrap()[4..], ["--dot","8.8.8.8:853,dns.google"]);
    }
}
