// SPDX-License-Identifier: Apache-2.0
//
// Desktop OS resolver configurations accept IP addresses only. Keep the
// application resolver at 15353, with a localhost-only compatibility socket
// at DNS port 53 for the lifetime of the selected VPN.

use std::{io, net::{Ipv4Addr, SocketAddr}, sync::Arc, time::Duration};
use tokio::{
    io::copy_bidirectional,
    net::{TcpListener, TcpStream, UdpSocket},
    sync::Semaphore,
    task::{JoinHandle, JoinSet},
    time::timeout,
};

const MAX_DNS_DATAGRAM: usize = 4096;
const MAX_IN_FLIGHT: usize = 64;
const UDP_TIMEOUT: Duration = Duration::from_secs(8);
const TCP_TIMEOUT: Duration = Duration::from_secs(20);

pub struct DnsStub {
    tasks: [JoinHandle<()>; 2],
}

impl Drop for DnsStub {
    fn drop(&mut self) {
        for task in &self.tasks {
            task.abort();
        }
    }
}

impl DnsStub {
    pub async fn bind(port: u16, relay: SocketAddr) -> io::Result<(Self, SocketAddr)> {
        if relay.ip() != Ipv4Addr::LOCALHOST || relay.port() == 0 || port == relay.port() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid local DNS relay"));
        }
        let udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, port)).await?;
        let addr = udp.local_addr()?;
        let tcp = TcpListener::bind(addr).await?;
        let udp = tokio::spawn(serve_udp(Arc::new(udp), relay));
        let tcp = tokio::spawn(serve_tcp(tcp, relay));
        Ok((Self { tasks: [udp, tcp] }, addr))
    }
}

async fn serve_udp(listener: Arc<UdpSocket>, relay: SocketAddr) {
    let mut tasks = JoinSet::new();
    let capacity = Arc::new(Semaphore::new(MAX_IN_FLIGHT));
    let mut packet = [0; MAX_DNS_DATAGRAM + 1];
    loop {
        tokio::select! {
            _ = tasks.join_next(), if !tasks.is_empty() => {}
            incoming = listener.recv_from(&mut packet) => {
                let Ok((length, peer)) = incoming else { break };
                if !peer.ip().is_loopback() || !(12..=MAX_DNS_DATAGRAM).contains(&length) { continue; }
                let Ok(permit) = capacity.clone().try_acquire_owned() else { continue };
                let bytes = packet[..length].to_vec();
                let listener = listener.clone();
                tasks.spawn(async move {
                    let _permit = permit;
                    let _ = timeout(UDP_TIMEOUT, async {
                        let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await?;
                        socket.connect(relay).await?;
                        socket.send(&bytes).await?;
                        let mut reply = [0; MAX_DNS_DATAGRAM + 1];
                        let count = socket.recv(&mut reply).await?;
                        if (12..=MAX_DNS_DATAGRAM).contains(&count) && reply[..2] == bytes[..2] {
                            listener.send_to(&reply[..count], peer).await?;
                        }
                        Ok::<_, io::Error>(())
                    }).await;
                });
            }
        }
    }
}

async fn serve_tcp(listener: TcpListener, relay: SocketAddr) {
    let mut tasks = JoinSet::new();
    let capacity = Arc::new(Semaphore::new(MAX_IN_FLIGHT));
    loop {
        tokio::select! {
            _ = tasks.join_next(), if !tasks.is_empty() => {}
            incoming = listener.accept() => {
                let Ok((mut client, peer)) = incoming else { break };
                if !peer.ip().is_loopback() { continue; }
                let Ok(permit) = capacity.clone().try_acquire_owned() else { continue };
                tasks.spawn(async move {
                    let _permit = permit;
                    let _ = timeout(TCP_TIMEOUT, async {
                        let mut upstream = TcpStream::connect(relay).await?;
                        copy_bidirectional(&mut client, &mut upstream).await
                    }).await;
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[tokio::test]
    async fn forwards_both_system_dns_transports_to_same_high_port() {
        let udp = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let relay = udp.local_addr().unwrap();
        let tcp = TcpListener::bind(relay).await.unwrap();
        let (_stub, frontend) = DnsStub::bind(0, relay).await.unwrap();
        assert_ne!(frontend.port(), relay.port());

        let bytes = [21, 33, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0];
        let udp_echo = tokio::spawn(async move {
            let mut query = [0; 12];
            let (n, peer) = udp.recv_from(&mut query).await.unwrap();
            udp.send_to(&query[..n], peer).await.unwrap();
        });
        let tcp_echo = tokio::spawn(async move {
            let (mut client, _) = tcp.accept().await.unwrap();
            let mut query = [0; 12];
            client.read_exact(&mut query).await.unwrap();
            client.write_all(&query).await.unwrap();
        });
        let client = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        client.connect(frontend).await.unwrap();
        client.send(&bytes).await.unwrap();
        let mut reply = [0; 12];
        assert_eq!(timeout(Duration::from_secs(1), client.recv(&mut reply)).await.unwrap().unwrap(), 12);
        assert_eq!(reply, bytes);
        let mut client = TcpStream::connect(frontend).await.unwrap();
        client.write_all(&bytes).await.unwrap();
        timeout(Duration::from_secs(1), client.read_exact(&mut reply)).await.unwrap().unwrap();
        assert_eq!(reply, bytes);
        udp_echo.await.unwrap();
        tcp_echo.await.unwrap();
    }

    #[tokio::test]
    async fn disallows_non_loopback_target_and_forwarding_loop() {
        assert!(DnsStub::bind(0, "192.0.2.1:15353".parse().unwrap()).await.is_err());
        assert!(DnsStub::bind(15353, "127.0.0.1:15353".parse().unwrap()).await.is_err());
    }
}
