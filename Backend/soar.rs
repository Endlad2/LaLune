// SPDX-License-Identifier: Apache-2.0

use anyhow::{anyhow, ensure, Context, Result};
use base64::{engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD}, Engine as _};
use serde::Deserialize;
use std::{net::{IpAddr, SocketAddr}, path::Path, process::Stdio, time::Duration};
use tokio::{io::{AsyncBufReadExt, AsyncReadExt, BufReader}, process::{Child, Command}, sync::Semaphore};

pub const BINARY: &str = if cfg!(windows) { "lalune-soar.exe" } else { "lalune-soar" };
pub const VERSION: &str = "0.1.0";
const LIMIT: usize = 2 * 1024 * 1024;
static FETCHES: Semaphore = Semaphore::const_new(2);

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Profile {
    pub zone: String,
    pub pubkey: String,
    pub resolvers: Vec<String>,
}

impl Profile {
    pub fn from_link(link: &str) -> Result<Self> {
        let (scheme, payload) = link.trim().split_once("://")
            .ok_or_else(|| anyhow!("invalid Soar link"))?;
        ensure!(scheme.eq_ignore_ascii_case("soar") && payload.len() <= 8192, "invalid Soar link");
        let bytes = URL_SAFE_NO_PAD.decode(payload).or_else(|_| URL_SAFE.decode(payload))
            .map_err(|_| anyhow!("invalid Soar link encoding"))?;
        let profile: Self = serde_json::from_slice(&bytes).map_err(|_| anyhow!("invalid Soar profile"))?;
        profile.validate()?;
        Ok(profile)
    }

    pub fn resolver_ip(value: &str) -> Option<IpAddr> {
        value.parse::<IpAddr>().ok().or_else(|| {
            value.parse::<SocketAddr>().ok().filter(|a| a.port() != 0).map(|a| a.ip())
        }).filter(|a| !a.is_unspecified() && !a.is_multicast())
    }

    pub fn validate(&self) -> Result<()> {
        let zone = self.zone.strip_suffix('.').unwrap_or(&self.zone);
        ensure!(zone.len() <= 253 && zone.contains('.') && zone.split('.').all(|label|
            (1..=63).contains(&label.len()) &&
            !label.starts_with('-') && !label.ends_with('-') &&
            label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')), "invalid Soar zone");
        ensure!(self.pubkey.len() == 44 && STANDARD.decode(&self.pubkey)
            .is_ok_and(|bytes| bytes.len() == 32), "invalid Soar public key");
        ensure!((1..=16).contains(&self.resolvers.len()) &&
            self.resolvers.iter().all(|r| Self::resolver_ip(r).is_some()), "invalid Soar resolvers");
        Ok(())
    }

    pub fn args(&self, port: u16) -> Vec<String> {
        let mut args = vec![
            "--zone".into(), self.zone.clone(),
            "--pubkey".into(), self.pubkey.clone(),
            "--listen".into(), format!("127.0.0.1:{port}"),
        ];
        for resolver in &self.resolvers {
            args.push("--resolver".into());
            args.push(resolver.clone());
        }
        args
    }
}

pub async fn start(binary: &Path, profile: &Profile) -> Result<(Child, SocketAddr)> {
    let mut command = Command::new(binary);
    command.args(profile.args(0));
    start_command(command).await
}

pub async fn start_command(mut command: Command) -> Result<(Child, SocketAddr)> {
    let mut child = command
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true).spawn().context("could not start Soar")?;
    let stdout = child.stdout.take().ok_or_else(|| anyhow!("Soar did not report readiness"))?;
    let mut stdout = BufReader::new(stdout.take(80));
    let mut line = Vec::new();
    tokio::time::timeout(Duration::from_secs(8), stdout.read_until(b'\n', &mut line)).await
        .context("Soar did not start in time")??;
    ensure!(line.ends_with(b"\n"), "Soar did not report readiness");
    let ready = std::str::from_utf8(&line).ok().and_then(|line| line.trim_end().strip_prefix("SOAR_READY "))
        .and_then(|address| address.parse::<SocketAddr>().ok())
        .filter(|address| address.ip() == IpAddr::V4(std::net::Ipv4Addr::LOCALHOST) && address.port() != 0)
        .ok_or_else(|| anyhow!("Soar did not report a loopback listener"))?;
    Ok((child, ready))
}

pub fn subscription_url(raw: &str) -> Result<reqwest::Url> {
    ensure!(raw.len() <= 8192, "invalid subscription URL");
    let url = reqwest::Url::parse(raw).map_err(|_| anyhow!("invalid subscription URL"))?;
    ensure!(matches!(url.scheme(), "http" | "https") && url.host().is_some() &&
        url.username().is_empty() && url.password().is_none() && url.fragment().is_none(),
        "invalid subscription URL");
    Ok(url)
}

pub async fn fetch(binary: &Path, profile: &Profile, url: reqwest::Url) -> Result<String> {
    let _permit = FETCHES.try_acquire().context("too many Soar subscription requests")?;
    let (mut child, listen) = start(binary, profile).await?;
    let result = fetch_through(listen, url).await;
    let _ = child.kill().await;
    result
}

async fn fetch_through(listen: SocketAddr, url: reqwest::Url) -> Result<String> {
    let proxy = reqwest::Proxy::all(format!("socks5h://{listen}"))?;
    let http = reqwest::Client::builder()
        .no_proxy()
        .proxy(proxy)
        .redirect(reqwest::redirect::Policy::none())
        .timeout(Duration::from_secs(35))
        .connect_timeout(Duration::from_secs(15))
        .build()?;
    let mut response = http.get(url).send().await.map_err(|_| anyhow!("Soar subscription request failed"))?;
    ensure!(response.status().is_success(), "Soar subscription returned HTTP {}", response.status().as_u16());
    ensure!(response.content_length().unwrap_or(0) <= LIMIT as u64, "Soar subscription exceeds 2 MiB");
    let mut output = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| anyhow!("could not read Soar subscription"))? {
        ensure!(chunk.len() <= LIMIT - output.len(), "Soar subscription exceeds 2 MiB");
        output.extend_from_slice(&chunk);
    }
    String::from_utf8(output).map_err(|_| anyhow!("Soar subscription is not UTF-8"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    #[test]
    fn rejects_invalid_profiles_and_urls() {
        let encode = |json: &str| format!("soar://{}", URL_SAFE_NO_PAD.encode(json));
        let valid = r#"{"zone":"tun.example.test","pubkey":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","resolvers":["1.1.1.1","[2001:4860:4860::8888]:53"]}"#;
        let cfg = Profile::from_link(&encode(valid)).unwrap();
        assert_eq!(cfg.args(0).last().unwrap(), "[2001:4860:4860::8888]:53");
        for bad in [valid.replace("1.1.1.1", "unknown.test"), valid.replace("tun.example.test", "-bad.test"), valid.replace("1.1.1.1", "1.1.1.1:0")] {
            assert!(Profile::from_link(&encode(&bad)).is_err());
        }
        assert!(subscription_url("https://example.test:8445/sub").is_ok());
        assert!(subscription_url("https://user@host.test/sub").is_err());
        assert!(subscription_url("file:///etc/hosts").is_err());
    }

    #[tokio::test]
    async fn uses_remote_dns_through_socks_and_preserves_body() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut s, _) = listener.accept().await.unwrap();
            let mut hello = [0; 3];
            s.read_exact(&mut hello).await.unwrap();
            assert_eq!(hello, [5, 1, 0]);
            s.write_all(&[5, 0]).await.unwrap();
            let mut request = [0; 5];
            s.read_exact(&mut request).await.unwrap();
            assert_eq!(&request[..4], &[5, 1, 0, 3]);
            let mut dst = vec![0; usize::from(request[4]) + 2];
            s.read_exact(&mut dst).await.unwrap();
            assert_eq!(&dst[..dst.len() - 2], b"unresolvable.invalid");
            assert_eq!(&dst[dst.len() - 2..], &8081u16.to_be_bytes());
            s.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).await.unwrap();
            let mut incoming = BufReader::new(s);
            let mut line = String::new();
            incoming.read_line(&mut line).await.unwrap();
            assert_eq!(line, "GET /sub HTTP/1.1\r\n");
            while line != "\r\n" {
                line.clear();
                assert_ne!(incoming.read_line(&mut line).await.unwrap(), 0);
            }
            incoming.get_mut().write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\n{}\n").await.unwrap();
        });
        let result = fetch_through(addr, subscription_url("http://unresolvable.invalid:8081/sub").unwrap()).await.unwrap();
        assert_eq!(result, "{}\n");
        server.await.unwrap();
    }
}
