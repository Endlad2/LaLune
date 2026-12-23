// SPDX-License-Identifier: Apache-2.0
//! MAX TURN acquisition for the iOS ToTS bridge.
//!
//! Unlike Android (which keeps a hidden WebView open), iOS imports a Rawline
//! account binding: a MAX session token, its device id and a group id. The
//! bridge signs in to MAX with that token (INIT 6, LOGIN 19, call token 158)
//! and exchanges the call token for TURN credentials through the Calls
//! service, then publishes them as `max-turn.json` for the ToTS MAX provider.
//!
//! Two session kinds are supported: a web session from the Safari script
//! (`wss://api.oneme.ru/websocket`) and a native app session from LaLune Auth
//! (raw TLS on `api2.oneme.ru`, Android user agent in the binding).
//!
//! This mirrors the mobile TURN account code of Rawline (qwdtt), so the same
//! binding file works both in Rawline and in LaLune.

use anyhow::{Context, Result, bail};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use futures_util::{SinkExt, StreamExt};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::{
    path::PathBuf,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::time::sleep;
use tokio_tungstenite::{
    connect_async,
    tungstenite::{Message, client::IntoClientRequest, http::HeaderValue},
};
use uuid::Uuid;

const MAX_ORIGIN: &str = "https://web.max.ru";
const MAX_SOCKET: &str = "wss://api.oneme.ru/websocket";
const MAX_AGENT: &str =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 Safari/537.36";
const MAX_NATIVE_HOST: &str = "api2.oneme.ru";
const MAX_NATIVE_PORT: u16 = 443;
const ONEME_CA_PEM: &str = include_str!("oneme_ca.pem");
const MAX_APP_KEY: &str = "CNHIJPLGDIHBABABA";
const CALLS_ENDPOINT: &str = "https://calls.okcdn.ru/fb.do";
const MAX_HTTP_LIMIT: usize = 1 << 20;
const REFRESH_MARGIN_SECONDS: i64 = 120;
const REFRESH_MAX_SECONDS: i64 = 240;

// Komet's anti-spoof digests (app 26.23.2 / build 6779). A native MAX
// session derives `mode` (authRequest) and `chatCacheFingerprint` (login)
// from these plus int64_be(callsSeed) and the device id.
const NATIVE_SIGNATURE_DIGEST: &str =
    "1684414033eb263e2c615f8b7df5ed8793850a07656304997fbf07e9e21e1e93";
const NATIVE_DEX_DIGEST: &str =
    "38cff46f392dc1734c308be011c2f0d8da152a390b41063dbb2c913e3032f4b3";
const NATIVE_SO_DIGEST: &str =
    "634ecc42b246784d975f180b4fecf903df235cdf0476da47163a85630eb1a6a8";

/// A bound MAX account as present in `max-binding.json` (Rawline profile shape).
#[derive(Debug, Clone)]
pub struct MaxAccount {
    pub token: String,
    pub device_id: String,
    pub group_id: String,
    /// Present in Rawline profiles: tells us whether this is a web session
    /// (Safari/Rawline) or a native app session (LaLune Auth phone login).
    pub user_agent: Option<Map<String, Value>>,
    pub native: bool,
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn max_binding_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("TOTS_MAX_BINDING").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(path));
    }
    let home = std::env::var_os(if cfg!(windows) { "APPDATA" } else { "HOME" })?;
    let base = PathBuf::from(home);
    let base = if cfg!(target_os = "macos") {
        base.join("Library/Application Support")
    } else {
        base
    };
    Some(base.join(".la-lune").join("max-binding.json"))
}

fn turn_file_path() -> Option<PathBuf> {
    if let Some(path) = std::env::var_os("TOTS_MAX_TURN_FILE").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(path));
    }
    let home = std::env::var_os(if cfg!(windows) { "APPDATA" } else { "HOME" })?;
    let base = PathBuf::from(home);
    let base = if cfg!(target_os = "macos") {
        base.join("Library/Application Support")
    } else {
        base
    };
    Some(base.join(".la-lune").join("max-turn.json"))
}

/// Reads `max-binding.json` and returns the MAX account fields. `group_hint`
/// comes from the ToTS profile when it already pins a group.
pub fn load_account(group_hint: Option<&str>) -> Result<MaxAccount> {
    let path = max_binding_path().context("MAX binding path is unavailable")?;
    let raw = std::fs::read(&path)
        .with_context(|| format!("MAX не привязан: нет файла {}", path.display()))?;
    let value: Value = serde_json::from_slice(&raw).context("MAX binding is not valid JSON")?;
    let token = value
        .get("token")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| (32..=4096).contains(&s.len()) && !s.chars().any(char::is_whitespace))
        .context("MAX привязка без токена: привяжите аккаунт заново")?
        .to_owned();
    let device_id = value
        .get("device_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| (4..=128).contains(&s.len()) && !s.contains(char::is_whitespace) && !s.contains('|'))
        .context("MAX привязка без device_id: привяжите аккаунт заново")?
        .to_owned();
    let mut group = group_hint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| {
            value
                .get("group_id")
                .and_then(Value::as_str)
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
        })
        .or_else(|| {
            value
                .get("group_url")
                .and_then(Value::as_str)
                .and_then(group_from_url)
        })
        .context("MAX привязка без группы")?;
    if let Some(rest) = group.strip_prefix("https://web.max.ru/") {
        group = rest.trim_end_matches('/').to_owned();
    }
    let digits = group.strip_prefix('-').unwrap_or("");
    if digits.is_empty() || digits.len() > 64 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        bail!("MAX привязка содержит некорректную группу");
    }
    let user_agent = value.get("user_agent").and_then(Value::as_object).cloned();
    let native = match value
        .get("transport")
        .and_then(Value::as_str)
        .map(|transport| transport.trim().to_ascii_lowercase())
        .as_deref()
    {
        Some("native") | Some("android") => true,
        Some("web") => false,
        _ => user_agent
            .as_ref()
            .and_then(|agent| agent.get("deviceType"))
            .and_then(Value::as_str)
            .is_some_and(|kind| kind.eq_ignore_ascii_case("ANDROID")),
    };
    Ok(MaxAccount {
        token,
        device_id,
        group_id: group,
        user_agent,
        native,
    })
}

/// MAX rotates the session token on LOGIN. Store the rotated value in the
/// Rawline binding so a later tunnel start does not use an expired token.
fn persist_token(account: &MaxAccount) -> Result<()> {
    let path = max_binding_path().context("MAX binding path is unavailable")?;
    let raw = std::fs::read(&path)?;
    let mut value: Value = serde_json::from_slice(&raw)?;
    let object = value
        .as_object_mut()
        .context("MAX binding is not a JSON object")?;
    if object.get("token").and_then(Value::as_str) == Some(account.token.as_str()) {
        return Ok(());
    }
    object.insert("token".into(), json!(account.token));
    let temporary = path.with_extension(format!("json.rot.{}", std::process::id()));
    std::fs::write(&temporary, serde_json::to_vec(&value)?)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&temporary, &path)?;
    Ok(())
}

pub fn group_from_url(url: &str) -> Option<String> {
    let trimmed = url.trim().trim_end_matches('/');
    let path = trimmed.strip_prefix("https://web.max.ru/")?;
    let candidate = path
        .split('/')
        .find(|part| {
            let digits = part.strip_prefix('-').unwrap_or("");
            !digits.is_empty() && digits.len() <= 64 && digits.bytes().all(|b| b.is_ascii_digit())
        })
        .map(str::to_owned)?;
    Some(candidate)
}

#[derive(Debug, Clone)]
struct Assignment {
    username: String,
    password: String,
    urls: Vec<String>,
    stun: Vec<String>,
    conversation_id: Option<String>,
    expires_at: i64,
}

fn json_string(value: &Value) -> String {
    value
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| value.to_string())
}

fn list_of_strings(value: Option<&Value>) -> Vec<String> {
    match value {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect(),
        Some(Value::String(text)) => text
            .split(',')
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect(),
        _ => Vec::new(),
    }
}

fn turn_from_params(params: &Value) -> Option<Assignment> {
    let read = |turn: &Value| -> Option<Assignment> {
        let username = turn
            .get("username")
            .or_else(|| turn.get("user"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let password = turn
            .get("credential")
            .or_else(|| turn.get("password"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_owned();
        let mut urls: Vec<String> = list_of_strings(turn.get("urls"))
            .into_iter()
            .filter(|url| url.starts_with("turn:"))
            .collect();
        if let Some(single) = turn.get("url").and_then(Value::as_str) {
            let single = single.trim();
            if single.starts_with("turn:") {
                urls.push(single.to_owned());
            }
        }
        urls.sort();
        urls.dedup();
        if username.is_empty() || password.is_empty() || urls.is_empty() {
            return None;
        }
        let expires_at = username
            .split(':')
            .next()
            .and_then(|stamp| stamp.parse::<i64>().ok())
            .unwrap_or_else(|| now_secs() + 300);
        let stun = params
            .get("stun_server")
            .or_else(|| {
                params
                    .get("stun_servers")
                    .and_then(Value::as_array)
                    .and_then(|items| items.first())
            })
            .map(|stun| {
                list_of_strings(stun.get("urls"))
                    .into_iter()
                    .filter(|url| url.starts_with("stun:"))
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        Some(Assignment {
            username,
            password,
            urls,
            stun,
            conversation_id: params
                .get("conversationId")
                .or_else(|| params.get("conversation_id"))
                .and_then(Value::as_str)
                .map(str::to_owned),
            expires_at,
        })
    };
    if let Some(one) = params.get("turn_server") {
        if let Some(assignment) = read(one) {
            return Some(assignment);
        }
    }
    for field in ["turn_servers", "iceServers"] {
        if let Some(servers) = params.get(field).and_then(Value::as_array) {
            for server in servers {
                if let Some(assignment) = read(server) {
                    return Some(assignment);
                }
            }
        }
    }
    None
}

// ---------------------------------------------------------------------------
// MAX MsgPack frames
// ---------------------------------------------------------------------------

fn to_mp(value: &Value) -> rmpv::Value {
    use rmpv::Value as M;
    match value {
        Value::Null => M::Nil,
        Value::Bool(b) => M::Boolean(*b),
        Value::Number(number) => {
            if let Some(i) = number.as_i64() {
                M::Integer(i.into())
            } else if let Some(u) = number.as_u64() {
                M::Integer(u.into())
            } else {
                M::F64(number.as_f64().unwrap_or(0.0))
            }
        }
        Value::String(text) => M::String(text.as_str().into()),
        Value::Array(items) => M::Array(items.iter().map(to_mp).collect()),
        Value::Object(map) => M::Map(
            map.iter()
                .map(|(key, item)| (M::String(key.as_str().into()), to_mp(item)))
                .collect(),
        ),
    }
}

fn mp_to_json(value: rmpv::Value) -> Value {
    use rmpv::Value as M;
    match value {
        M::Nil => Value::Null,
        M::Boolean(b) => Value::Bool(b),
        M::Integer(i) => {
            if let Some(v) = i.as_i64() {
                Value::from(v)
            } else if let Some(v) = i.as_u64() {
                Value::from(v)
            } else {
                Value::from(i.to_string())
            }
        }
        M::F32(v) => serde_json::Number::from_f64(v as f64).map(Value::Number).unwrap_or(Value::Null),
        M::F64(v) => serde_json::Number::from_f64(v).map(Value::Number).unwrap_or(Value::Null),
        M::String(s) => Value::String(s.into_str().unwrap_or_default().to_owned()),
        M::Binary(b) => Value::Array(b.into_iter().map(|byte| Value::from(byte)).collect()),
        M::Array(items) => Value::Array(items.into_iter().map(mp_to_json).collect()),
        M::Map(entries) => {
            let mut map = Map::new();
            for (key, item) in entries {
                let key = match key {
                    M::String(s) => s.into_str().unwrap_or_default().to_owned(),
                    other => mp_to_json(other).to_string(),
                };
                map.insert(key, mp_to_json(item));
            }
            Value::Object(map)
        }
        M::Ext(typecode, bytes) => {
            // MAX uses extension 1 for 64-bit ids: the payload is a nested
            // MsgPack value, which callers convert to a decimal string.
            if typecode == 1 {
                let mut cursor = bytes.as_slice();
                if let Ok(inner) = rmpv::decode::read_value(&mut cursor) {
                    match inner {
                        M::Integer(i) => Value::String(i.to_string()),
                        other => Value::String(mp_to_json(other).to_string()),
                    }
                } else {
                    Value::String(String::from_utf8_lossy(&bytes).into_owned())
                }
            } else {
                Value::Null
            }
        }
    }
}

fn decode_body(flag: u8, body: &[u8]) -> Result<Value> {
    if body.is_empty() {
        return Ok(json!({}));
    }
    let decoded: Vec<u8> = if flag == 0 {
        body.to_vec()
    } else if body.starts_with(&[0x28, 0xb5, 0x2f, 0xfd]) {
        zstd::stream::decode_all(body).context("MAX zstd response")?
    } else if body.starts_with(&[0x04, 0x22, 0x4d, 0x18]) {
        use std::io::Read;
        let mut reader = lz4_flex::frame::FrameDecoder::new(body);
        let mut out = Vec::new();
        reader
            .read_to_end(&mut out)
            .context("MAX lz4 frame response")?;
        out
    } else {
        decompress_lz4_block(body, 32 << 20).context("MAX lz4 response")?
    };
    if decoded.len() > 8 << 20 {
        bail!("MAX response is too large");
    }
    let mut cursor = decoded.as_slice();
    let value = rmpv::decode::read_value(&mut cursor).context("MAX response is not MsgPack")?;
    match mp_to_json(value) {
        Value::Object(map) => Ok(Value::Object(map)),
        _ => Ok(json!({})),
    }
}

/// Raw LZ4 block decompression where the output size is not stored in the
/// block (MAX sets only a ratio hint in the frame header).
fn decompress_lz4_block(src: &[u8], max_size: usize) -> Result<Vec<u8>> {
    let mut out: Vec<u8> = Vec::with_capacity(4096);
    let mut pos = 0usize;
    while pos < src.len() {
        let token = src[pos];
        pos += 1;
        let mut literal_len = (token >> 4) as usize;
        if literal_len == 15 {
            loop {
                if pos >= src.len() {
                    bail!("truncated LZ4 block");
                }
                let byte = src[pos];
                pos += 1;
                literal_len = literal_len.saturating_add(byte as usize);
                if byte != 255 {
                    break;
                }
            }
        }
        if literal_len > 0 {
            if pos + literal_len > src.len() || out.len() + literal_len > max_size {
                bail!("invalid LZ4 literal length");
            }
            out.extend_from_slice(&src[pos..pos + literal_len]);
            pos += literal_len;
        }
        if pos >= src.len() {
            break;
        }
        if pos + 2 > src.len() {
            bail!("truncated LZ4 offset");
        }
        let offset = usize::from(src[pos]) | (usize::from(src[pos + 1]) << 8);
        pos += 2;
        if offset == 0 || offset > out.len() {
            bail!("invalid LZ4 offset");
        }
        let mut match_len = usize::from(token & 0x0f) + 4;
        if (token & 0x0f) == 0x0f {
            loop {
                if pos >= src.len() {
                    bail!("truncated LZ4 match");
                }
                let byte = src[pos];
                pos += 1;
                match_len = match_len.saturating_add(byte as usize);
                if byte != 255 {
                    break;
                }
            }
        }
        if out.len() + match_len > max_size {
            bail!("LZ4 output is too large");
        }
        let start = out.len() - offset;
        for index in 0..match_len {
            let byte = out[start + index];
            out.push(byte);
        }
    }
    Ok(out)
}

struct MaxSocket {
    websocket: tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >,
    seq: u16,
}

impl MaxSocket {
    async fn connect() -> Result<Self> {
        let mut request = MAX_SOCKET.into_client_request()?;
        request
            .headers_mut()
            .insert("Origin", HeaderValue::from_static(MAX_ORIGIN));
        request
            .headers_mut()
            .insert("User-Agent", HeaderValue::from_str(MAX_AGENT)?);
        let (websocket, _) = connect_async(request)
            .await
            .context("MAX websocket connection failed")?;
        Ok(Self { websocket, seq: 0 })
    }

    async fn exchange(&mut self, opcode: u16, body: &Value) -> Result<Value> {
        let mut payload = Vec::new();
        rmpv::encode::write_value(&mut payload, &to_mp(body))
            .context("cannot encode MAX request")?;
        if payload.len() > 4 << 20 {
            bail!("MAX request is too large");
        }
        self.seq = self.seq.wrapping_add(1);
        let mut frame = Vec::with_capacity(10 + payload.len());
        frame.push(10u8);
        frame.push(0u8);
        frame.extend_from_slice(&self.seq.to_be_bytes());
        frame.extend_from_slice(&opcode.to_be_bytes());
        frame.extend_from_slice(&[0u8; 4]);
        let length = payload.len() as u32;
        let start = frame.len() - 4;
        frame[start..].copy_from_slice(&length.to_be_bytes());
        frame.extend_from_slice(&payload);
        self.websocket
            .send(Message::Binary(frame.into()))
            .await
            .context("MAX websocket send failed")?;
        for _ in 0..256 {
            let message = self
                .websocket
                .next()
                .await
                .context("MAX websocket closed")?
                .context("MAX websocket read failed")?;
            let Message::Binary(data) = message else {
                continue;
            };
            let mut offset = 0usize;
            while offset + 10 <= data.len() {
                if data[offset] != 10 {
                    break;
                }
                let kind = data[offset + 1];
                let seq = u16::from_be_bytes([data[offset + 2], data[offset + 3]]);
                let op = u16::from_be_bytes([data[offset + 4], data[offset + 5]]);
                let flag = data[offset + 6];
                let length =
                    (u32::from_be_bytes([data[offset + 6], data[offset + 7], data[offset + 8], data[offset + 9]])
                        & 0x00ff_ffff) as usize;
                let begin = offset + 10;
                let end = begin.saturating_add(length);
                if end > data.len() || length > 4 << 20 {
                    bail!("MAX invalid frame");
                }
                offset = end;
                if seq != self.seq || op != opcode {
                    continue;
                }
                match kind {
                    1 => return decode_body(flag, &data[begin..end]),
                    3 => {
                        let refusal = decode_body(flag, &data[begin..end]).unwrap_or_else(|_| json!({}));
                        let reason = refusal
                            .get("error")
                            .and_then(Value::as_str)
                            .unwrap_or("session refused");
                        if reason.starts_with("login.") {
                            bail!("MAX refused the session; bind the account again");
                        }
                        bail!("MAX refused opcode {opcode}: {reason}");
                    }
                    _ => continue,
                }
            }
        }
        bail!("MAX did not answer")
    }
}

// ---------------------------------------------------------------------------
// Calls service
// ---------------------------------------------------------------------------

async fn post_form(
    client: &reqwest::Client,
    endpoint: &str,
    method: &str,
    mut fields: Vec<(String, String)>,
) -> Result<Value> {
    fields.push(("method".into(), method.into()));
    fields.push(("format".into(), "JSON".into()));
    fields.push(("application_key".into(), MAX_APP_KEY.into()));
    let response = client
        .post(endpoint)
        .header(reqwest::header::CONTENT_TYPE, "application/x-www-form-urlencoded")
        .header(reqwest::header::ORIGIN, MAX_ORIGIN)
        .header(reqwest::header::REFERER, format!("{MAX_ORIGIN}/"))
        .header(reqwest::header::USER_AGENT, MAX_AGENT)
        .form(&fields)
        .send()
        .await
        .with_context(|| format!("Calls {method}: request failed"))?;
    let status = response.status();
    let bytes = response.bytes().await.context("Calls response read failed")?;
    if !status.is_success() || bytes.len() > MAX_HTTP_LIMIT {
        bail!("Calls {method}: invalid response");
    }
    let value: Value =
        serde_json::from_slice(&bytes).context("Calls response is not JSON")?;
    let object = value
        .as_object()
        .context("Calls response is not an object")?;
    if object.is_empty() {
        bail!("Calls {method}: empty response");
    }
    if let Some(error) = object.get("error") {
        let code = error
            .get("error_code")
            .and_then(|v| v.as_i64().or_else(|| v.as_str().and_then(|s| s.parse().ok())))
            .unwrap_or(0);
        let message = error
            .get("error_msg")
            .and_then(Value::as_str)
            .unwrap_or("error");
        if code == 1114 {
            return Ok(json!({}));
        }
        bail!("Calls {method}: {message} ({code})");
    }
    if let Some(error) = object.get("error_code") {
        bail!("Calls {method}: server error {}", json_string(error));
    }
    Ok(value)
}

fn form(fields: &[(&str, String)]) -> Vec<(String, String)> {
    fields
        .iter()
        .map(|(key, value)| ((*key).to_owned(), value.clone()))
        .collect()
}

// ---------------------------------------------------------------------------
// Native MAX session (LaLune Auth phone login)
// ---------------------------------------------------------------------------

fn mp_str(value: &str) -> rmpv::Value {
    rmpv::Value::String(value.into())
}

fn mp_map(fields: Vec<(&str, rmpv::Value)>) -> rmpv::Value {
    rmpv::Value::Map(
        fields
            .into_iter()
            .map(|(key, value)| (mp_str(key), value))
            .collect(),
    )
}

fn native_fingerprint(calls_seed: i64, device_id: &str) -> Vec<u8> {
    fn digest(prefix: &str, seed: &[u8], device: &[u8]) -> [u8; 32] {
        let mut hasher = Sha256::new();
        if let Ok(bytes) = hex_decode(prefix) {
            hasher.update(bytes);
        }
        hasher.update(seed);
        hasher.update(device);
        hasher.finalize().into()
    }
    let seed = calls_seed.to_be_bytes();
    let device = device_id.as_bytes();
    let mut out = Vec::with_capacity(96);
    out.extend_from_slice(&digest(NATIVE_SIGNATURE_DIGEST, &seed, device));
    out.extend_from_slice(&digest(NATIVE_DEX_DIGEST, &seed, device));
    out.extend_from_slice(&digest(NATIVE_SO_DIGEST, &seed, device));
    out
}

fn hex_decode(value: &str) -> Result<Vec<u8>> {
    if value.len() % 2 != 0 {
        bail!("invalid hex digest");
    }
    let mut out = Vec::with_capacity(value.len() / 2);
    for index in (0..value.len()).step_by(2) {
        out.push(u8::from_str_radix(&value[index..index + 2], 16)?);
    }
    Ok(out)
}

fn oneme_root_store() -> Result<rustls::RootCertStore> {
    let mut store = rustls::RootCertStore::empty();
    let mut body = String::new();
    let mut in_block = false;
    for raw_line in ONEME_CA_PEM.lines() {
        let line = raw_line.trim();
        if line.starts_with("-----BEGIN CERTIFICATE-----") {
            in_block = true;
            body.clear();
            continue;
        }
        if line.starts_with("-----END CERTIFICATE-----") {
            if in_block {
                let der = BASE64.decode(body.as_bytes())?;
                store
                    .add(rustls::pki_types::CertificateDer::from(der))
                    .context("cannot add the oneme root certificate")?;
            }
            in_block = false;
            body.clear();
            continue;
        }
        if in_block {
            body.push_str(line);
        }
    }
    if store.is_empty() {
        bail!("no oneme root certificate found");
    }
    Ok(store)
}

fn native_user_agent(account: &MaxAccount) -> rmpv::Value {
    let read = |key: &str, default: &str| -> String {
        account
            .user_agent
            .as_ref()
            .and_then(|agent| agent.get(key))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .unwrap_or(default)
            .to_owned()
    };
    let build_number = account
        .user_agent
        .as_ref()
        .and_then(|agent| agent.get("buildNumber"))
        .and_then(|value| {
            value
                .as_i64()
                .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
        })
        .unwrap_or(6779);
    let fields = vec![
        ("deviceType", mp_str(&read("deviceType", "ANDROID"))),
        ("appVersion", mp_str(&read("appVersion", "26.23.2"))),
        ("osVersion", mp_str(&read("osVersion", "Android 14"))),
        ("timezone", mp_str(&read("timezone", "Europe/Moscow"))),
        ("screen", mp_str(&read("screen", "420dpi 420dpi 1080x2340"))),
        ("pushDeviceType", mp_str(&read("pushDeviceType", "GCM"))),
        ("locale", mp_str(&read("locale", "ru"))),
        ("arch", mp_str(&read("arch", "arm64-v8a"))),
        ("deviceName", mp_str(&read("deviceName", "Xiaomi 23127PN0CG"))),
        ("deviceLocale", mp_str(&read("deviceLocale", "ru"))),
        ("buildNumber", rmpv::Value::Integer(build_number.into())),
    ];
    mp_map(fields)
}

struct NativeMax {
    stream: tokio_rustls::client::TlsStream<tokio::net::TcpStream>,
    buffer: Vec<u8>,
    sequence: u16,
}

impl NativeMax {
    async fn connect() -> Result<Self> {
        let store = oneme_root_store()?;
        let config = rustls::ClientConfig::builder()
            .with_root_certificates(store)
            .with_no_client_auth();
        let connector = tokio_rustls::TlsConnector::from(Arc::new(config));
        let tcp = tokio::net::TcpStream::connect((MAX_NATIVE_HOST, MAX_NATIVE_PORT))
            .await
            .context("MAX native connection failed")?;
        let name = rustls::pki_types::ServerName::try_from(MAX_NATIVE_HOST.to_string())
            .map_err(|_| anyhow::anyhow!("invalid MAX host name"))?;
        let stream = connector
            .connect(name, tcp)
            .await
            .context("MAX native TLS handshake failed")?;
        Ok(Self {
            stream,
            buffer: Vec::new(),
            sequence: 0,
        })
    }

    async fn send(&mut self, opcode: u16, payload: rmpv::Value) -> Result<()> {
        let mut body = Vec::new();
        rmpv::encode::write_value(&mut body, &payload)
            .context("cannot encode MAX request")?;
        if body.len() > 8 << 20 {
            bail!("MAX request is too large");
        }
        let (data, flag) = if body.len() >= 32 {
            let compressed = lz4_flex::block::compress(&body);
            let ratio = body.len() / compressed.len().max(1) + 1;
            (compressed, ratio.min(255) as u8)
        } else {
            (body, 0u8)
        };
        self.sequence = self.sequence.wrapping_add(1);
        let packed = ((flag as u32) << 24) | (data.len() as u32 & 0x00ff_ffff);
        let mut frame = Vec::with_capacity(10 + data.len());
        frame.push(10u8);
        frame.push(0u8);
        frame.extend_from_slice(&self.sequence.to_be_bytes());
        frame.extend_from_slice(&opcode.to_be_bytes());
        frame.extend_from_slice(&packed.to_be_bytes());
        frame.extend_from_slice(&data);
        self.stream
            .write_all(&frame)
            .await
            .context("MAX native send failed")?;
        self.stream.flush().await.ok();
        Ok(())
    }

    async fn exchange(&mut self, opcode: u16, payload: rmpv::Value) -> Result<Value> {
        self.send(opcode, payload).await?;
        let expected = self.sequence;
        tokio::time::timeout(Duration::from_secs(20), async {
            loop {
                while self.buffer.len() >= 10 {
                    let packed = u32::from_be_bytes([
                        self.buffer[6],
                        self.buffer[7],
                        self.buffer[8],
                        self.buffer[9],
                    ]);
                    let length = (packed & 0x00ff_ffff) as usize;
                    if length > 8 << 20 {
                        bail!("MAX invalid native frame");
                    }
                    let total = 10 + length;
                    if self.buffer.len() < total {
                        break;
                    }
                    let header = self.buffer[..10].to_vec();
                    let body = self.buffer[10..total].to_vec();
                    self.buffer.drain(..total);
                    let cmd = header[1];
                    let seq = u16::from_be_bytes([header[2], header[3]]);
                    let op = u16::from_be_bytes([header[4], header[5]]);
                    let flag = header[6];
                    if seq != expected || op != opcode {
                        continue;
                    }
                    if cmd == 1 {
                        return decode_body(flag, &body);
                    }
                    if cmd == 3 || cmd == 2 {
                        let refusal =
                            decode_body(flag, &body).unwrap_or_else(|_| json!({}));
                        let reason = refusal
                            .get("error")
                            .and_then(Value::as_str)
                            .or_else(|| refusal.get("message").and_then(Value::as_str))
                            .unwrap_or("request refused");
                        bail!("MAX native refused opcode {opcode}: {reason}");
                    }
                }
                let mut chunk = [0u8; 8192];
                let read = self
                    .stream
                    .read(&mut chunk)
                    .await
                    .context("MAX native read failed")?;
                if read == 0 {
                    bail!("MAX native connection closed");
                }
                self.buffer.extend_from_slice(&chunk[..read]);
            }
        })
        .await
        .map_err(|_| anyhow::anyhow!("MAX native request timed out"))?
    }
}

async fn native_call_token(account: &mut MaxAccount) -> Result<String> {
    let mut connection = NativeMax::connect().await?;
    let device_id = account.device_id.clone();
    let session_id = (SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
        & 0x7fff_ffff) as i64;
    let init = connection
        .exchange(
            6,
            mp_map(vec![
                ("mt_instanceid", mp_str(&Uuid::new_v4().to_string())),
                ("userAgent", native_user_agent(account)),
                ("clientSessionId", rmpv::Value::Integer(session_id.into())),
                ("deviceId", mp_str(&device_id)),
            ]),
        )
        .await
        .context("MAX INIT")?;
    let calls_seed = init
        .get("callsSeed")
        .and_then(|value| {
            value
                .as_i64()
                .or_else(|| value.as_str().and_then(|text| text.parse::<i64>().ok()))
        })
        .unwrap_or(0);
    let fingerprint = native_fingerprint(calls_seed, &device_id);
    let login = connection
        .exchange(
            19,
            mp_map(vec![
                ("token", mp_str(&account.token)),
                ("interactive", rmpv::Value::Boolean(true)),
                (
                    "exp",
                    mp_map(vec![(
                        "chatsCountGroups",
                        rmpv::Value::Binary(vec![0x0b, 0x32]),
                    )]),
                ),
                (
                    "presenceSync",
                    rmpv::Value::Integer((-1i64).into()),
                ),
                ("chatsSync", rmpv::Value::Integer((-1i64).into())),
                (
                    "chatCacheFingerprint",
                    rmpv::Value::Binary(fingerprint),
                ),
            ]),
        )
        .await
        .context("MAX LOGIN")?;
    if login.get("error").is_some() && login.get("tokenAttrs").is_none() {
        let message = login
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("MAX rejected the session");
        bail!("{message}");
    }
    let rotated = login
        .get("tokenAttrs")
        .and_then(|attrs| attrs.get("LOGIN"))
        .and_then(|entry| entry.get("token"))
        .and_then(Value::as_str)
        .unwrap_or("");
    if !rotated.is_empty() && rotated != account.token {
        account.token = rotated.to_owned();
    }
    let response = connection
        .exchange(158, mp_map(vec![]))
        .await
        .context("MAX call token")?;
    let token = response
        .get("token")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    if token.is_empty() || token.len() > 8192 || token == account.token {
        bail!("MAX did not issue a call token");
    }
    Ok(token)
}

async fn call_token(account: &mut MaxAccount) -> Result<String> {
    if account.native {
        match native_call_token(account).await {
            Ok(token) => return Ok(token),
            Err(error) => {
                eprintln!("ToTS MAX native session failed ({error:#}); retrying as web");
            }
        }
    }
    web_call_token(account).await
}

async fn web_call_token(account: &mut MaxAccount) -> Result<String> {
    let mut socket = MaxSocket::connect().await?;
    socket
        .exchange(
            6,
            &json!({
                "deviceId": account.device_id,
                "userAgent": {
                    "deviceType": "WEB", "pushDeviceType": "WEBPUSH",
                    "locale": "ru", "deviceLocale": "ru", "osVersion": "Windows",
                    "deviceName": "Chrome", "headerUserAgent": MAX_AGENT,
                    "isPwa": false, "appVersion": "26.12.1",
                    "screen": "1080x1920 1.0x", "timezone": "Europe/Moscow",
                },
                "clientSessionId": SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_millis() as i64)
                    .unwrap_or(0),
            }),
        )
        .await
        .context("MAX INIT")?;
    let response = socket
        .exchange(
            19,
            &json!({
                "token": account.token,
                "interactive": true,
                "chatsCount": 0,
                "chatsSync": 0,
                "contactsSync": 0,
                "presenceSync": 0,
                "draftsSync": 0,
            }),
        )
        .await
        .context("MAX LOGIN")?;
    let rotated = response
        .get("tokenAttrs")
        .and_then(|attrs| attrs.get("LOGIN"))
        .and_then(|login| login.get("token"))
        .and_then(Value::as_str)
        .or_else(|| response.get("token").and_then(Value::as_str))
        .unwrap_or("");
    if !rotated.is_empty() && rotated != account.token {
        account.token = rotated.to_owned();
    }
    let response = socket
        .exchange(158, &json!({}))
        .await
        .context("MAX call token")?;
    let token = response
        .get("token")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    if token.is_empty() || token.len() > 8192 || token == account.token {
        bail!("MAX did not issue a call token");
    }
    Ok(token)
}

fn uuid_v4() -> String {
    Uuid::new_v4().to_string()
}

struct CallsSession<'a> {
    client: &'a reqwest::Client,
    account: &'a MaxAccount,
    session_key: String,
    conversation: Option<String>,
}

impl<'a> CallsSession<'a> {
    async fn start(
        client: &'a reqwest::Client,
        account: &'a MaxAccount,
        call_token: &str,
        conversation: Option<String>,
    ) -> Result<Self> {
        let session_data = json!({
            "auth_token": call_token,
            "device_id": account.device_id,
            "client_type": "SDK_JS",
            "client_version": "1.1",
            "version": 3,
        })
        .to_string();
        let login = post_form(
            client,
            CALLS_ENDPOINT,
            "auth.anonymLogin",
            form(&[
                ("session_data", session_data),
                ("device_id", account.device_id.clone()),
            ]),
        )
        .await?;
        let session_key = login
            .get("session_key")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .context("Calls: no authenticated session")?
            .to_owned();
        Ok(Self {
            client,
            account,
            session_key,
            conversation,
        })
    }

    async fn assignment(&mut self) -> Result<Assignment> {
        let mut id = self.conversation.clone();
        if id.is_none() {
            let candidate = uuid_v4();
            let payload = json!({"chat_id": self.account.group_id, "is_video": false});
            let started = post_form(
                self.client,
                CALLS_ENDPOINT,
                "vchat.startConversation",
                form(&[
                    ("session_key", self.session_key.clone()),
                    ("conversationId", candidate.clone()),
                    ("protocolVersion", "5".into()),
                    ("isVideo", "false".into()),
                    ("payload", payload.to_string()),
                ]),
            )
            .await
            .unwrap_or(Value::Null);
            let mut chosen = candidate;
            for field in ["id", "conversationId"] {
                if let Some(returned) = started.get(field).and_then(Value::as_str) {
                    if Uuid::parse_str(returned).is_ok() {
                        chosen = returned.to_owned();
                        break;
                    }
                }
            }
            id = Some(chosen);
        }
        let conversation = id.context("Calls: no conversation id")?;
        let _ = post_form(
            self.client,
            CALLS_ENDPOINT,
            "vchat.joinConversation",
            form(&[
                ("session_key", self.session_key.clone()),
                ("conversationId", conversation.clone()),
                ("isVideo", "false".into()),
                ("payload", json!({"is_video": false}).to_string()),
            ]),
        )
        .await;
        let params = post_form(
            self.client,
            CALLS_ENDPOINT,
            "vchat.getConversationParams",
            form(&[
                ("session_key", self.session_key.clone()),
                ("conversationId", conversation.clone()),
            ]),
        )
        .await?;
        let mut assignment = turn_from_params(&params)
            .context("Call did not provide usable TURN credentials")?;
        assignment.conversation_id = Some(conversation.clone());
        self.conversation = Some(conversation);
        Ok(assignment)
    }
}

async fn fetch_assignments(
    client: &reqwest::Client,
    account: &mut MaxAccount,
    conversation: &mut Option<String>,
) -> Result<(Vec<Assignment>, i64)> {
    let token = call_token(account).await?;
    let mut session = CallsSession::start(client, account, &token, conversation.clone()).await?;
    let first = match session.assignment().await {
        Ok(assignment) => assignment,
        Err(_error) => {
            // A conversation that ended cannot be joined again; start a new one.
            *conversation = None;
            session = CallsSession::start(client, account, &token, None).await?;
            let assignment = session.assignment().await?;
            assignment
        }
    };
    let mut assignments = vec![first];
    if let Ok(second) = session.assignment().await {
        if second.username != assignments[0].username
            || second.password != assignments[0].password
            || second.urls != assignments[0].urls
        {
            assignments.push(second);
        }
    }
    *conversation = session.conversation.clone();
    let now = now_secs();
    assignments.retain(|a| a.expires_at > now + 60);
    if assignments.is_empty() {
        bail!("MAX did not provide a fresh TURN assignment");
    }
    let earliest = assignments
        .iter()
        .map(|a| a.expires_at)
        .min()
        .unwrap_or(now + 300);
    Ok((assignments, earliest))
}

fn write_turn_file(account: &MaxAccount, assignments: &[Assignment]) -> Result<()> {
    let path = turn_file_path().context("MAX turn file path is unavailable")?;
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let entries: Vec<Value> = assignments
        .iter()
        .map(|assignment| {
            json!({
                "username": assignment.username,
                "password": assignment.password,
                "urls": assignment.urls,
                "stun": assignment.stun,
                "conversation_id": assignment.conversation_id,
                "expires_at": assignment.expires_at,
            })
        })
        .collect();
    let first = &assignments[0];
    let document = json!({
        "group_id": account.group_id,
        "username": first.username,
        "password": first.password,
        "urls": first.urls,
        "stun": first.stun,
        "conversation_id": first.conversation_id,
        "expires_at": first.expires_at,
        "assignments": entries,
    });
    let temporary = path.with_extension(format!("json.{}", std::process::id()));
    std::fs::write(&temporary, serde_json::to_vec(&document)?)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o600));
    }
    std::fs::rename(&temporary, &path)?;
    Ok(())
}

/// Fetches one fresh batch of TURN assignments and publishes `max-turn.json`.
/// Returns the earliest expiry (Unix seconds) for scheduling the next refresh.
pub async fn refresh(account: &mut MaxAccount, conversation: &mut Option<String>) -> Result<i64> {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .context("cannot create MAX HTTP client")?;
    let (assignments, earliest) = fetch_assignments(&client, account, conversation).await?;
    write_turn_file(account, &assignments)?;
    if let Err(error) = persist_token(account) {
        eprintln!("ToTS MAX binding token was not updated: {error:#}");
    }
    Ok(earliest)
}

/// Keeps `max-turn.json` fresh until the task is aborted by the bridge.
pub async fn refresh_loop(mut account: MaxAccount, mut conversation: Option<String>) {
    let mut failures = 0u32;
    loop {
        let wait = match refresh(&mut account, &mut conversation).await {
            Ok(earliest) => {
                failures = 0;
                let now = now_secs();
                let until = (earliest - now - REFRESH_MARGIN_SECONDS)
                    .clamp(15, REFRESH_MAX_SECONDS);
                Duration::from_secs(until as u64)
            }
            Err(error) => {
                failures = failures.saturating_add(1);
                eprintln!("ToTS MAX TURN refresh failed: {error:#}");
                Duration::from_secs((5 * failures.min(6)) as u64)
            }
        };
        sleep(wait).await;
    }
}
