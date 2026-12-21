// SPDX-License-Identifier: Apache-2.0

use base64::{Engine as _, engine::general_purpose};
use ed25519_dalek::VerifyingKey;
use serde::Deserialize;
use soar::client::{Client, ClientConfig};
use std::{
    ffi::{CStr, c_char, c_void},
    io,
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpListener as StdListener},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    net::TcpListener,
    sync::{Semaphore, oneshot},
    task::JoinSet,
};

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(8);
const CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Config {
    pub zone: String,
    pub pubkey: String,
    pub resolvers: Vec<String>,
}

fn valid_name(name: &str) -> bool {
    let name = name.strip_suffix('.').unwrap_or(name);
    !name.is_empty()
        && name.len() <= 253
        && name.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

impl Config {
    fn into_client(self) -> io::Result<ClientConfig> {
        if !valid_name(&self.zone) {
            return Err(invalid("invalid Soar zone"));
        }
        let key = [
            &general_purpose::STANDARD,
            &general_purpose::STANDARD_NO_PAD,
            &general_purpose::URL_SAFE,
            &general_purpose::URL_SAFE_NO_PAD,
        ]
        .iter()
        .find_map(|engine| engine.decode(&self.pubkey).ok())
        .and_then(|bytes| <[u8; 32]>::try_from(bytes).ok())
        .and_then(|bytes| VerifyingKey::from_bytes(&bytes).ok())
        .ok_or_else(|| invalid("invalid Soar public key"))?;
        if self.resolvers.is_empty()
            || self.resolvers.len() > 16
            || self.resolvers.iter().any(|r| {
                r.parse::<IpAddr>().is_err()
                    && !r.parse::<SocketAddr>().is_ok_and(|addr| addr.port() != 0)
            })
        {
            return Err(invalid("invalid Soar resolvers"));
        }
        let resolvers: Vec<_> = self.resolvers.iter().map(String::as_str).collect();
        Ok(ClientConfig::new(&self.zone, key, &resolvers))
    }
}

async fn destination<S: AsyncRead + AsyncWrite + Unpin>(stream: &mut S) -> io::Result<String> {
    let mut greeting = [0; 2];
    stream.read_exact(&mut greeting).await?;
    if greeting[0] != 5 || greeting[1] == 0 {
        return Err(invalid("invalid SOCKS5 greeting"));
    }
    let mut methods = vec![0; greeting[1] as usize];
    stream.read_exact(&mut methods).await?;
    if !methods.contains(&0) {
        stream.write_all(&[5, 0xff]).await?;
        return Err(invalid("SOCKS5 authentication method unsupported"));
    }
    stream.write_all(&[5, 0]).await?;
    let mut request = [0; 4];
    stream.read_exact(&mut request).await?;
    if request[0] != 5 || request[2] != 0 {
        return Err(invalid("invalid SOCKS5 request"));
    }
    if request[1] != 1 {
        reply(stream, 7).await?;
        return Err(invalid("only SOCKS5 TCP CONNECT is supported"));
    }
    let host = match request[3] {
        1 => {
            let mut bytes = [0; 4];
            stream.read_exact(&mut bytes).await?;
            Ipv4Addr::from(bytes).to_string()
        }
        3 => {
            let len = stream.read_u8().await? as usize;
            let mut name = vec![0; len];
            stream.read_exact(&mut name).await?;
            let name = std::str::from_utf8(&name).map_err(|_| invalid("invalid host"))?;
            if !valid_name(name) {
                reply(stream, 8).await?;
                return Err(invalid("invalid SOCKS5 domain"));
            }
            name.to_owned()
        }
        4 => {
            let mut bytes = [0; 16];
            stream.read_exact(&mut bytes).await?;
            format!("[{}]", Ipv6Addr::from(bytes))
        }
        _ => {
            reply(stream, 8).await?;
            return Err(invalid("invalid SOCKS5 address type"));
        }
    };
    let port = stream.read_u16().await?;
    if port == 0 {
        reply(stream, 1).await?;
        return Err(invalid("invalid SOCKS5 port"));
    }
    Ok(format!("{host}:{port}"))
}

async fn reply<S: AsyncWrite + Unpin>(stream: &mut S, code: u8) -> io::Result<()> {
    stream.write_all(&[5, code, 0, 1, 0, 0, 0, 0, 0, 0]).await
}

pub struct Server {
    listener: TcpListener,
    client: Arc<Client>,
}

impl Server {
    pub async fn bind(config: Config, port: u16) -> io::Result<Self> {
        let config = config.into_client()?;
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).await?;
        let client = Arc::new(Client::new(config).await?);
        Ok(Self { listener, client })
    }

    pub fn port(&self) -> io::Result<u16> {
        Ok(self.listener.local_addr()?.port())
    }

    pub async fn serve(self) -> io::Result<()> {
        let capacity = Arc::new(Semaphore::new(128));
        let mut tasks = JoinSet::new();
        loop {
            tokio::select! {
                pair = self.listener.accept() => {
                    let (mut socket, _) = pair?;
                    let Ok(permit) = capacity.clone().try_acquire_owned() else { continue };
                    let client = self.client.clone();
                    tasks.spawn(async move {
                        let _permit = permit;
                        let Ok(Ok(addr)) =
                            tokio::time::timeout(HANDSHAKE_TIMEOUT, destination(&mut socket)).await
                        else { return };
                        let Ok(Ok(mut tunnel)) =
                            tokio::time::timeout(CONNECT_TIMEOUT, client.connect(&addr)).await
                        else {
                            let _ = reply(&mut socket, 4).await;
                            return;
                        };
                        if reply(&mut socket, 0).await.is_ok() {
                            let _ = tokio::io::copy_bidirectional(&mut socket, &mut tunnel).await;
                        }
                    });
                }
                _ = tasks.join_next(), if !tasks.is_empty() => {}
            }
        }
    }
}

struct Handle {
    port: u16,
    stop: oneshot::Sender<()>,
    thread: std::thread::JoinHandle<()>,
}

fn start(json: &str, port: u16) -> io::Result<*mut c_void> {
    if json.len() > 8192 {
        return Err(invalid("Soar config too large"));
    }
    let config: Config = serde_json::from_str(json)?;
    // Bind on the calling thread so a stopped/failed listener never hands the app a stale port.
    let config = config.into_client()?;
    let listener = StdListener::bind((Ipv4Addr::LOCALHOST, port))?;
    listener.set_nonblocking(true)?;
    let port = listener.local_addr()?.port();
    let (stop, cancelled) = oneshot::channel();
    let (ready, result) = std::sync::mpsc::sync_channel(1);
    let thread = std::thread::Builder::new()
        .name("lalune-soar".into())
        .spawn(move || {
            let init = || -> io::Result<_> {
                let runtime = tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()?;
                let server = runtime.block_on(async {
                    Ok::<_, io::Error>(Server {
                        listener: TcpListener::from_std(listener)?,
                        client: Arc::new(Client::new(config).await?),
                    })
                })?;
                Ok((runtime, server))
            };
            match init() {
                Ok((runtime, server)) => {
                    if ready.send(Ok(())).is_ok() {
                        runtime.block_on(async {
                            tokio::select! { _ = cancelled => {}, _ = server.serve() => {} }
                        });
                    }
                }
                Err(error) => {
                    let _ = ready.send(Err(error));
                }
            }
        })?;
    match result.recv() {
        Ok(Ok(())) => Ok(Box::into_raw(Box::new(Handle { port, stop, thread })).cast()),
        error => {
            let _ = thread.join();
            Err(error
                .ok()
                .and_then(Result::err)
                .unwrap_or_else(|| io::Error::other("Soar initialization failed")))
        }
    }
}

/// # Safety
/// `config_json` must be a readable NUL-terminated UTF-8 string for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_start(
    config_json: *const c_char,
    listen_port: u16,
) -> *mut c_void {
    if config_json.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(json) = (unsafe { CStr::from_ptr(config_json) }).to_str() else {
        return std::ptr::null_mut();
    };
    start(json, listen_port).unwrap_or(std::ptr::null_mut())
}

/// # Safety
/// Pass null, or a live handle from `lalune_soar_start` not being stopped concurrently.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_port(handle: *const c_void) -> u16 {
    unsafe { handle.cast::<Handle>().as_ref() }.map_or(0, |h| h.port)
}

/// # Safety
/// Pass null, or a live handle from `lalune_soar_start` exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn lalune_soar_stop(handle: *mut c_void) {
    if !handle.is_null() {
        let Handle { stop, thread, .. } = *unsafe { Box::from_raw(handle.cast::<Handle>()) };
        let _ = stop.send(());
        let _ = thread.join();
    }
}

#[cfg(target_os = "android")]
mod android {
    use super::*;
    use jni::{
        JNIEnv,
        objects::{JObject, JString},
        sys::{jint, jlong},
    };

    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_lalune_lalune_SoarNative_start(
        mut env: JNIEnv,
        _receiver: JObject,
        json: JString,
        port: jint,
    ) -> jlong {
        let Ok(port) = u16::try_from(port) else {
            return 0;
        };
        let Ok(json) = env.get_string(&json) else {
            return 0;
        };
        let json = String::from(json);
        start(&json, port).map_or(0, |pointer| pointer as usize as jlong)
    }

    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_lalune_lalune_SoarNative_port(
        _env: JNIEnv,
        _receiver: JObject,
        handle: jlong,
    ) -> jint {
        unsafe { lalune_soar_port(handle as usize as *const c_void) }.into()
    }

    #[unsafe(no_mangle)]
    pub extern "system" fn Java_com_lalune_lalune_SoarNative_stop(
        _env: JNIEnv,
        _receiver: JObject,
        handle: jlong,
    ) {
        unsafe { lalune_soar_stop(handle as usize as *mut c_void) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn domain_is_preserved_in_connect_request() {
        let (mut local, mut server) = tokio::io::duplex(64);
        let client = async {
            local.write_all(&[5, 1, 0]).await.unwrap();
            assert_eq!(local.read_u16().await.unwrap(), 0x0500);
            local
                .write_all(b"\x05\x01\x00\x03\x0cexample.test\x01\xbb")
                .await
                .unwrap();
        };
        let (_, address) = tokio::join!(client, destination(&mut server));
        assert_eq!(address.unwrap(), "example.test:443");
    }

    #[tokio::test]
    async fn udp_is_rejected_explicitly() {
        let (mut local, mut server) = tokio::io::duplex(64);
        let client = async {
            local.write_all(&[5, 1, 0, 5, 3, 0, 1]).await.unwrap();
            assert_eq!(local.read_u16().await.unwrap(), 0x0500);
            let mut response = [0; 10];
            local.read_exact(&mut response).await.unwrap();
            assert_eq!(response[1], 7);
        };
        let (_, address) = tokio::join!(client, destination(&mut server));
        assert!(address.is_err());
    }
}

#[cfg(any(target_os = "ios", all(test, unix)))]
mod ios_tun;
