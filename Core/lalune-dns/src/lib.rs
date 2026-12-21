// SPDX-License-Identifier: Apache-2.0
use hickory_proto::{
    op::{Message, MessageType, OpCode, Query, ResponseCode},
    rr::{Name, RecordType},
};
use std::{
    io::{self},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::{TcpListener, TcpStream, UdpSocket},
    sync::Semaphore,
    time::timeout,
};

#[cfg(target_os = "android")]
mod android;

pub const DEFAULT_PORT: u16 = 15353;

fn err(s: impl std::fmt::Display) -> io::Error {
    io::Error::other(s.to_string())
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Auto,
    Doq,
    Doh,
    Dot,
    Dns,
}
impl std::fmt::Display for Mode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Auto => "auto",
            Self::Doq => "doq",
            Self::Doh => "doh",
            Self::Dot => "dot",
            Self::Dns => "dns",
        })
    }
}
impl std::str::FromStr for Mode {
    type Err = io::Error;
    fn from_str(s: &str) -> io::Result<Self> {
        Ok(match s {
            "auto" => Self::Auto,
            "doq" => Self::Doq,
            "doh" => Self::Doh,
            "dot" => Self::Dot,
            "dns" => Self::Dns,
            _ => return Err(err("mode must be auto, doq, doh, dot or dns")),
        })
    }
}
#[derive(Clone)]
struct Target {
    addr: SocketAddr,
    name: String,
    path: String,
}
impl Target {
    fn parse(value: &str, mode: Mode) -> io::Result<Self> {
        let port = match mode {
            Mode::Dns => 53,
            Mode::Doh => 443,
            _ => 853,
        };
        let fields: Vec<_> = value.split(',').collect();
        if (mode == Mode::Dns && fields.len() != 1)
            || (mode != Mode::Dns
                && !(2..=if mode == Mode::Doh { 3 } else { 2 }).contains(&fields.len()))
        {
            return Err(err(
                "upstream must be IP[:port],tls-name[,/dns-query] or just IP[:port] for DNS",
            ));
        }
        let addr = fields[0]
            .parse()
            .or_else(|_| {
                fields[0]
                    .parse::<IpAddr>()
                    .map(|ip| SocketAddr::new(ip, port))
            })
            .map_err(err)?;
        let name = fields.get(1).copied().unwrap_or_default();
        let path = fields.get(2).copied().unwrap_or("/dns-query");
        if addr.port() == 0
            || (mode != Mode::Dns
                && !matches!(
                    rustls::pki_types::ServerName::try_from(name),
                    Ok(rustls::pki_types::ServerName::DnsName(_))
                ))
            || !path.starts_with('/')
            || path.starts_with("//")
            || path.contains(['?', '#', '\\', ' '])
        {
            return Err(err("invalid endpoint, TLS hostname, or DoH path"));
        }
        Ok(Self {
            addr,
            name: name.into(),
            path: path.into(),
        })
    }
}
#[derive(Clone)]
pub struct Config {
    pub mode: Mode,
    pub port: u16,
    pub timeout: Duration,
    targets: Vec<(Mode, Target)>,
    probe: Name,
}
impl Default for Config {
    fn default() -> Self {
        Self {
            mode: Mode::Auto,
            port: DEFAULT_PORT,
            timeout: Duration::from_secs(3),
            probe: Name::from_ascii("example.com.").unwrap(),
            targets: [
                (Mode::Doq, "94.140.14.140,unfiltered.adguard-dns.com"),
                (Mode::Doh, "1.1.1.1,cloudflare-dns.com"),
                (Mode::Dot, "8.8.8.8,dns.google"),
                (Mode::Dns, "77.88.8.8"),
            ]
            .into_iter()
            .map(|(m, s)| (m, Target::parse(s, m).unwrap()))
            .collect(),
        }
    }
}
impl Config {
    pub fn from_args<I, S>(args: I) -> io::Result<Self>
    where
        I: IntoIterator<Item = S>,
        S: AsRef<str>,
    {
        let mut cfg = Self::default();
        let mut args = args.into_iter();
        let mut common_ip = None;
        let mut common_name = None;
        let mut common_path = None;
        while let Some(flag) = args.next() {
            let value = args
                .next()
                .ok_or_else(|| err(format!("missing value for {}", flag.as_ref())))?;
            let s = value.as_ref();
            match flag.as_ref() {
                "--mode" => cfg.mode = s.parse()?,
                "--port" => cfg.port = s.parse().map_err(err)?,
                "--timeout-ms" => {
                    let ms = s.parse::<u64>().map_err(err)?;
                    if !(100..=30_000).contains(&ms) {
                        return Err(err("timeout must be 100–30000 ms"));
                    }
                    cfg.timeout = Duration::from_millis(ms);
                }
                "--probe-name" => {
                    cfg.probe = Name::from_ascii(s).map_err(err)?;
                    cfg.probe.set_fqdn(true);
                }
                "--upstream-ip" => common_ip = Some(s.parse::<IpAddr>().map_err(err)?),
                "--tls-name" => common_name = Some(s.to_owned()),
                "--doh-path" => common_path = Some(s.to_owned()),
                "--doq" | "--doh" | "--dot" | "--dns" => {
                    let m: Mode = flag.as_ref()[2..].parse()?;
                    cfg.targets.retain(|(kind, _)| *kind != m);
                    if s != "off" {
                        cfg.targets.push((m, Target::parse(s, m)?));
                    }
                    cfg.targets.sort_by_key(|(kind, _)| match kind {
                        Mode::Doq => 0,
                        Mode::Doh => 1,
                        Mode::Dot => 2,
                        Mode::Dns => 3,
                        Mode::Auto => 4,
                    });
                }
                _ => return Err(err(format!("unknown option {}", flag.as_ref()))),
            }
        }
        for (m, t) in &mut cfg.targets {
            if let Some(ip) = common_ip {
                t.addr.set_ip(ip);
            }
            if *m != Mode::Dns {
                if let Some(ref n) = common_name {
                    t.name = n.clone();
                }
            }
            if *m == Mode::Doh {
                if let Some(ref p) = common_path {
                    t.path = p.clone();
                }
            }
            let target = if *m == Mode::Dns {
                t.addr.to_string()
            } else if *m == Mode::Doh {
                format!("{},{},{}", t.addr, t.name, t.path)
            } else {
                format!("{},{}", t.addr, t.name)
            };
            *t = Target::parse(&target, *m)?;
        }
        if cfg.targets.is_empty()
            || (cfg.mode != Mode::Auto && !cfg.targets.iter().any(|(m, _)| *m == cfg.mode))
        {
            return Err(err("the selected DNS upstream is disabled"));
        }
        Ok(cfg)
    }
}

enum Transport {
    Quic(quinn::Endpoint, Target),
    Https(reqwest::Client, String),
    Tls(tokio_rustls::TlsConnector, Target),
    Plain(SocketAddr),
}
fn tls_config() -> rustls::ClientConfig {
    let roots = rustls::RootCertStore::from_iter(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    rustls::ClientConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .expect("ring TLS versions")
        .with_root_certificates(roots)
        .with_no_client_auth()
}
impl Transport {
    fn new(mode: Mode, target: &Target) -> io::Result<Self> {
        Ok(match mode {
            Mode::Doh => {
                let client = reqwest::Client::builder()
                    .no_proxy()
                    .redirect(reqwest::redirect::Policy::none())
                    .resolve(&target.name, target.addr)
                    .build()
                    .map_err(err)?;
                Self::Https(
                    client,
                    format!(
                        "https://{}:{}{}",
                        target.name,
                        target.addr.port(),
                        target.path
                    ),
                )
            }
            Mode::Dot => Self::Tls(
                tokio_rustls::TlsConnector::from(Arc::new(tls_config())),
                target.clone(),
            ),
            Mode::Doq => {
                let mut tls = tls_config();
                tls.alpn_protocols = vec![b"doq".to_vec()];
                let crypto = quinn::crypto::rustls::QuicClientConfig::try_from(tls).map_err(err)?;
                let bind = if target.addr.is_ipv6() {
                    "[::]:0"
                } else {
                    "0.0.0.0:0"
                };
                let mut endpoint = quinn::Endpoint::client(bind.parse().unwrap())?;
                endpoint.set_default_client_config(quinn::ClientConfig::new(Arc::new(crypto)));
                Self::Quic(endpoint, target.clone())
            }
            Mode::Dns => Self::Plain(target.addr),
            Mode::Auto => return Err(err("auto is not an upstream transport")),
        })
    }

    async fn exchange(&self, data: &[u8]) -> io::Result<Vec<u8>> {
        let request = Message::from_vec(data).map_err(err)?;
        if request.message_type() != MessageType::Query
            || request.op_code() != OpCode::Query
            || request.queries().len() != 1
        {
            return Err(err(
                "only standard single-question DNS queries are accepted",
            ));
        }
        let mut wire = data.to_vec();
        // RFC 9250 requires the message ID to be zero for DoQ.
        if matches!(self, Self::Quic(..)) {
            wire[..2].copy_from_slice(&[0, 0]);
        }
        let mut answer = match self {
            Self::Https(client, url) => {
                let mut reply = client
                    .post(url)
                    .header("Content-Type", "application/dns-message")
                    .header("Accept", "application/dns-message")
                    .body(wire.clone())
                    .send()
                    .await
                    .map_err(err)?;
                if reply.status() != reqwest::StatusCode::OK
                    || reply
                        .headers()
                        .get("content-type")
                        .and_then(|v| v.to_str().ok())
                        .and_then(|v| v.split(';').next())
                        != Some("application/dns-message")
                {
                    return Err(err("upstream returned a non-DNS HTTP response"));
                }
                let mut bytes = Vec::new();
                while let Some(chunk) = reply.chunk().await.map_err(err)? {
                    if bytes.len() + chunk.len() > u16::MAX as usize {
                        return Err(err("oversized DoH response"));
                    }
                    bytes.extend_from_slice(&chunk);
                }
                bytes
            }
            Self::Tls(connector, t) => {
                let name = rustls::pki_types::ServerName::try_from(t.name.clone()).map_err(err)?;
                let mut stream = connector
                    .connect(name, TcpStream::connect(t.addr).await?)
                    .await?;
                write_frame(&mut stream, &wire).await?;
                read_frame(&mut stream).await?
            }
            Self::Quic(endpoint, t) => {
                let conn = endpoint
                    .connect(t.addr, &t.name)
                    .map_err(err)?
                    .await
                    .map_err(err)?;
                let (mut send, mut recv) = conn.open_bi().await.map_err(err)?;
                write_frame(&mut send, &wire).await?;
                send.finish().map_err(err)?;
                let bytes = read_frame(&mut recv).await?;
                if !recv.read_to_end(0).await.map_err(err)?.is_empty() {
                    return Err(err("extra DoQ frames"));
                }
                bytes
            }
            Self::Plain(addr) => {
                // Randomize the upstream UDP ID and source port; accept only the configured peer.
                let id = random_id()?;
                wire[..2].copy_from_slice(&id.to_be_bytes());
                let sock = UdpSocket::bind(if addr.is_ipv6() {
                    "[::]:0"
                } else {
                    "0.0.0.0:0"
                })
                .await?;
                sock.connect(addr).await?;
                sock.send(&wire).await?;
                let mut reply = vec![0; 65535];
                let len = sock.recv(&mut reply).await?;
                reply.truncate(len);
                let m = Message::from_vec(&reply).map_err(err)?;
                if m.id() != id
                    || m.queries() != request.queries()
                    || m.message_type() != MessageType::Response
                {
                    return Err(err("invalid UDP response"));
                }
                if m.truncated() {
                    let mut stream = TcpStream::connect(addr).await?;
                    write_frame(&mut stream, &wire).await?;
                    read_frame(&mut stream).await?
                } else {
                    reply
                }
            }
        };
        let response = Message::from_vec(&answer).map_err(err)?;
        if response.id().to_be_bytes() != wire[..2]
            || response.message_type() != MessageType::Response
            || response.op_code() != request.op_code()
            || response.queries() != request.queries()
        {
            return Err(err("DNS response does not match the query"));
        }
        answer[..2].copy_from_slice(&request.id().to_be_bytes());
        Ok(answer)
    }
}
fn random_id() -> io::Result<u16> {
    let mut bytes = [0; 2];
    getrandom::fill(&mut bytes).map_err(err)?;
    Ok(u16::from_be_bytes(bytes))
}
async fn read_frame(stream: &mut (impl AsyncRead + Unpin)) -> io::Result<Vec<u8>> {
    let size = stream.read_u16().await?;
    if size < 12 {
        return Err(err("short DNS frame"));
    }
    let mut bytes = vec![0; size as usize];
    stream.read_exact(&mut bytes).await?;
    Ok(bytes)
}
async fn write_frame(stream: &mut (impl AsyncWrite + Unpin), bytes: &[u8]) -> io::Result<()> {
    stream
        .write_u16(u16::try_from(bytes.len()).map_err(err)?)
        .await?;
    stream.write_all(bytes).await?;
    stream.flush().await
}

pub struct Running {
    pub addr: SocketAddr,
    pub mode: Mode,
    workers: [tokio::task::JoinHandle<io::Result<()>>; 2],
}
impl Drop for Running {
    fn drop(&mut self) {
        for task in &self.workers {
            task.abort();
        }
    }
}
impl Running {
    pub async fn wait(&mut self) -> io::Result<()> {
        let [udp, tcp] = &mut self.workers;
        tokio::select! { value=udp=>value.map_err(err)?, value=tcp=>value.map_err(err)? }
    }
}
async fn forward(upstream: &Transport, data: &[u8], deadline: Duration) -> io::Result<Vec<u8>> {
    if let Ok(Ok(response)) = timeout(deadline, upstream.exchange(data)).await {
        return Ok(response);
    }
    let request = Message::from_vec(data).map_err(err)?;
    let mut response = Message::new();
    response
        .set_id(request.id())
        .set_message_type(MessageType::Response)
        .set_op_code(request.op_code())
        .set_recursion_desired(request.recursion_desired())
        .set_recursion_available(true)
        .set_response_code(ResponseCode::ServFail)
        .add_queries(request.queries().iter().cloned());
    response.to_vec().map_err(err)
}
pub async fn start(config: Config) -> io::Result<Running> {
    let mut request = Message::new();
    request
        .set_id(random_id()?)
        .set_recursion_desired(true)
        .add_query(Query::query(config.probe.clone(), RecordType::A));
    let bytes = request.to_vec().map_err(err)?;
    let mut selected = None;
    let mut failed = Vec::new();
    for (mode, target) in &config.targets {
        if config.mode != Mode::Auto && config.mode != *mode {
            continue;
        }
        let result = async {
            let upstream = Transport::new(*mode, target)?;
            let probe = timeout(config.timeout, upstream.exchange(&bytes))
                .await
                .map_err(err)??;
            let response = Message::from_vec(&probe).map_err(err)?;
            if response.response_code() != ResponseCode::NoError
                || response.truncated()
                || response.answers().is_empty()
            {
                return Err(err("DNS readiness query has no usable answer"));
            }
            Ok(upstream)
        }
        .await;
        match result {
            Ok(upstream) => {
                selected = Some((*mode, Arc::new(upstream)));
                break;
            }
            Err(e) => failed.push(format!("{mode}: {e}")),
        }
    }
    let (mode, upstream) =
        selected.ok_or_else(|| err(format!("no working DNS upstream ({})", failed.join("; "))))?;
    let tcp = TcpListener::bind((Ipv4Addr::LOCALHOST, config.port)).await?;
    let addr = tcp.local_addr()?;
    let udp = Arc::new(UdpSocket::bind(addr).await?);
    let deadline = config.timeout;
    let udp_upstream = upstream.clone();
    let udp_task = tokio::spawn(async move {
        let limit = Arc::new(Semaphore::new(128));
        let mut buf = vec![0; 65535];
        let mut tasks = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                input=udp.recv_from(&mut buf)=>{
                    let (len,peer)=input?;
                    let Ok(permit)=limit.clone().try_acquire_owned() else {continue};
                    let (udp,upstream,data)=(udp.clone(),udp_upstream.clone(),buf[..len].to_vec());
                    tasks.spawn(async move {
                        let _permit=permit;
                        if let Ok(mut response)=forward(&upstream,&data,deadline).await {
                            if let Ok(req)=Message::from_vec(&data) {
                                if response.len()>usize::from(req.max_payload().min(4096)) {
                                    if let Ok(mut m)=Message::from_vec(&response) {m.set_truncated(true); m.take_answers();m.take_name_servers();m.take_additionals(); if let Ok(wire)=m.to_vec(){response=wire;}}
                                }
                            }
                            let _=udp.send_to(&response,peer).await;
                        }
                    });
                },
                _=tasks.join_next(),if !tasks.is_empty()=>{}
            }
        }
    });
    let tcp_task = tokio::spawn(async move {
        let limit = Arc::new(Semaphore::new(128));
        let mut tasks = tokio::task::JoinSet::new();
        loop {
            tokio::select! {
                input=tcp.accept()=>{
                    let(mut socket,_)=input?;
                    let Ok(permit)=limit.clone().try_acquire_owned() else {continue};
                    let upstream=upstream.clone();
                    tasks.spawn(async move {
                        let _permit=permit;
                        loop {
                            let data=match timeout(deadline,read_frame(&mut socket)).await {Ok(Ok(data))=>data,_=>break};
                            let Ok(response)=forward(&upstream,&data,deadline).await else {break};
                            if !matches!(timeout(deadline,write_frame(&mut socket,&response)).await,Ok(Ok(()))){break;}
                        }
                    });
                },
                _=tasks.join_next(),if !tasks.is_empty()=>{}
            }
        }
    });
    Ok(Running {
        addr,
        mode,
        workers: [udp_task, tcp_task],
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use hickory_proto::rr::{rdata::A, RData, Record};

    #[test]
    fn config_enforces_ports_and_authenticated_names() {
        assert_eq!(Config::default().port, 15353);
        assert_eq!(Config::from_args(["--port", "5353"]).unwrap().port, 5353);
        assert!(Config::from_args(["--doq", "1.1.1.1,1.1.1.1"]).is_err());
        assert!(Config::from_args(["--dns", "127.0.0.1:0"]).is_err());
        assert!(Config::from_args(["--doh", "1.1.1.1,cloudflare-dns.com,//example.org"]).is_err());
        let c = Config::from_args(["--mode", "dot", "--dot", "127.0.0.1:9999,dns.test"]).unwrap();
        assert_eq!(c.mode, Mode::Dot);
        assert_eq!(c.targets[2].1.addr.port(), 9999);
    }

    #[tokio::test]
    async fn udp_and_tcp_listener_forward_and_restore_transaction_id() {
        let mock = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let addr = mock.local_addr().unwrap().to_string();
        let server =
            tokio::spawn(async move {
                for _ in 0..3 {
                    let mut buf = [0; 512];
                    let (size, from) = mock.recv_from(&mut buf).await.unwrap();
                    let mut response = Message::from_vec(&buf[..size]).unwrap();
                    let name = response.queries()[0].name().clone();
                    response.set_message_type(MessageType::Response).add_answer(
                        Record::from_rdata(name, 60, RData::A(A(Ipv4Addr::new(192, 0, 2, 1)))),
                    );
                    mock.send_to(&response.to_vec().unwrap(), from)
                        .await
                        .unwrap();
                }
            });
        let dot = format!("{addr},dns.test");
        let config = Config::from_args([
            "--mode",
            "auto",
            "--doq",
            "off",
            "--doh",
            "off",
            "--dot",
            &dot,
            "--dns",
            &addr,
            "--port",
            "0",
            "--timeout-ms",
            "1000",
        ])
        .unwrap();
        let running = start(config).await.unwrap();
        assert_eq!(running.mode, Mode::Dns);
        assert_eq!(running.addr.ip(), IpAddr::V4(Ipv4Addr::LOCALHOST));
        let query = Message::new()
            .set_id(12345)
            .add_query(Query::query(
                Name::from_ascii("test.example.").unwrap(),
                RecordType::A,
            ))
            .to_vec()
            .unwrap();
        let local = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        local.connect(running.addr).await.unwrap();
        local.send(&query).await.unwrap();
        let mut reply = [0; 512];
        let size = timeout(Duration::from_secs(2), local.recv(&mut reply))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(Message::from_vec(&reply[..size]).unwrap().id(), 12345);
        let mut stream = TcpStream::connect(running.addr).await.unwrap();
        write_frame(&mut stream, &query).await.unwrap();
        let reply = timeout(Duration::from_secs(2), read_frame(&mut stream))
            .await
            .unwrap()
            .unwrap();
        let answer = Message::from_vec(&reply).unwrap();
        assert_eq!(answer.id(), 12345);
        assert_eq!(answer.answers().len(), 1);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn fixed_encrypted_mode_does_not_fall_back_to_plaintext() {
        let udp = UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let dns = udp.local_addr().unwrap().to_string();
        let dot = format!("{dns},dns.test");
        let config = Config::from_args([
            "--mode",
            "dot",
            "--dot",
            &dot,
            "--dns",
            &dns,
            "--port",
            "0",
            "--timeout-ms",
            "100",
        ])
        .unwrap();
        assert!(start(config).await.is_err());
        let mut buf = [0; 512];
        assert!(timeout(Duration::from_millis(100), udp.recv_from(&mut buf))
            .await
            .is_err());
    }
}
