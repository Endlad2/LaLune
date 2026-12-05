// SPDX-License-Identifier: Apache-2.0
//
// MRTT: `mrtt://` и `mrttsub://` ссылки, серверные привязки TURN и файл
// назначения MAX (`max-turn.json`), который пишет мост страницы MAX.
//
// Формат ссылки (совместим с MRTT-клиентом): base64url без паддинга от
// `nonce[12] || AES-256-GCM(ciphertext)`, ключ — SHA-256 от строки
// "mrtt-chiper-key". Внутри — query-строка `connect?...` с URL-encoded полями.
//
//   v=2: host, peer, password, client, workers, dk, sa, name
//   v=3: те же поля + binding — JSON привязки TURN (VK/MAX) от сервера.
//
// Ничего секретного здесь не логируется: пароль и grant не попадают в Debug.

use aes_gcm::{
    aead::{Aead, KeyInit},
    Aes256Gcm, Key, Nonce,
};
use anyhow::{anyhow, bail, Context, Result};
use base64::{
    engine::general_purpose::{URL_SAFE, URL_SAFE_NO_PAD},
    Engine as _,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::Path;

const FORMAT_KEY: &str = "mrtt-chiper-key";
const MAX_LINK_LEN: usize = 16_384;
const MAX_SUBSCRIPTION_LEN: usize = 512_000;
const MAX_BINDING_WORKERS: u8 = 100;

fn default_workers() -> u8 { 9 }
fn default_true() -> bool { true }
fn default_binding_workers() -> u8 { 20 }

/// One server-issued TURN binding (VK or MAX account held by the VPS).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MrttBinding {
    pub provider: String,
    pub peer: String,
    pub url: String,
    pub grant: String,
    #[serde(default = "default_binding_workers")]
    pub workers: u8,
    #[serde(default)]
    pub pin: String,
    /// DNS-туннель MDTT до сервера привязки (белые списки).
    #[serde(default, rename = "dns")]
    pub dns_domain: String,
    #[serde(default, rename = "dk")]
    pub dns_key: String,
}

impl MrttBinding {
    pub fn has_dns_tunnel(&self) -> bool {
        !self.dns_domain.is_empty() && !self.dns_key.is_empty()
    }

    pub fn label(&self) -> &'static str {
        if self.provider == "max" { "MAX" } else { "VK" }
    }
}

/// The bindings carried by an `mrtt://` v3 link.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MrttBindings {
    pub selected: String,
    pub bindings: Vec<MrttBinding>,
    #[serde(default)]
    pub default_tunnel: bool,
    #[serde(default = "default_true")]
    pub server_selected: bool,
}

impl MrttBindings {
    /// Binding for the requested provider (`""` — the one the server selected).
    pub fn active(&self, preferred: &str) -> Result<&MrttBinding> {
        let provider = match preferred {
            "" => self.selected.as_str(),
            "vk" | "max" => preferred,
            other => bail!("Неизвестный провайдер привязки MRTT: {other}"),
        };
        self.bindings
            .iter()
            .find(|binding| binding.provider == provider)
            .ok_or_else(|| anyhow!("В этой привязке MRTT нет аккаунта {}", provider.to_uppercase()))
    }

    pub fn providers(&self) -> Vec<&str> {
        self.bindings.iter().map(|binding| binding.provider.as_str()).collect()
    }
}

/// Decoded `mrtt://` link.
#[derive(Debug, Clone)]
pub struct MrttLink {
    pub version: u32,
    pub name: String,
    pub host: String,
    /// `host:port` in the form the core expects (IPv6 hosts bracketed).
    pub peer: String,
    pub password: String,
    pub listen_port: u16,
    pub workers: u8,
    pub diag_key: String,
    /// VK-хеши, вложенные панелью в ссылку (`hashes`), — расширение LaLune.
    ///
    /// Формат MRTT их не описывает: собственный клиент берёт хеши из настроек,
    /// а панель, которая раздаёт конфиги, кладёт их в ссылку. Неизвестное поле
    /// клиент MRTT просто игнорирует, поэтому ссылка остаётся совместимой.
    pub hashes: String,
    pub server_access: Option<Value>,
    pub bindings: Option<MrttBindings>,
    pub raw_link: String,
}

impl MrttLink {
    pub fn peer_port(&self) -> u16 {
        self.peer.rsplit(':').next().and_then(|port| port.parse().ok()).unwrap_or(0)
    }
}

/// Decoded `mrttsub://` subscription.
#[derive(Debug, Clone)]
pub struct MrttSubscription {
    pub name: String,
    /// (label, `mrtt://` link) pairs in subscription order.
    pub links: Vec<(String, String)>,
}

pub fn is_mrtt_link(link: &str) -> bool {
    let lower = link.trim().to_ascii_lowercase();
    lower.starts_with("mrtt://") || lower.starts_with("mrttsub://")
}

pub fn is_mrtt_subscription(link: &str) -> bool {
    link.trim().to_ascii_lowercase().starts_with("mrttsub://")
}

fn format_key() -> Key<Aes256Gcm> {
    let digest = Sha256::digest(FORMAT_KEY.as_bytes());
    *Key::<Aes256Gcm>::from_slice(&digest)
}

fn decrypt_payload(payload: &str) -> Result<Vec<u8>> {
    let envelope = URL_SAFE_NO_PAD
        .decode(payload)
        .or_else(|_| URL_SAFE.decode(payload))
        .map_err(|_| anyhow!("Ссылка MRTT повреждена"))?;
    if envelope.len() < 28 {
        bail!("Ссылка MRTT слишком короткая");
    }
    let cipher = Aes256Gcm::new(&format_key());
    cipher
        .decrypt(Nonce::from_slice(&envelope[..12]), &envelope[12..])
        .map_err(|_| anyhow!("Ссылка MRTT не расшифровалась"))
}

/// Encrypts a plain query string into the `mrtt://` envelope (tests and tools).
pub fn encrypt_payload(plain: &str, nonce: &[u8; 12]) -> String {
    let cipher = Aes256Gcm::new(&format_key());
    let ciphertext = cipher
        .encrypt(Nonce::from_slice(nonce), plain.as_bytes())
        .expect("AES-256-GCM encryption cannot fail for a short payload");
    let mut envelope = Vec::with_capacity(12 + ciphertext.len());
    envelope.extend_from_slice(nonce);
    envelope.extend_from_slice(&ciphertext);
    URL_SAFE_NO_PAD.encode(envelope)
}

fn percent_decode(raw: &str) -> Result<String> {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'%' => {
                if index + 2 >= bytes.len() {
                    bail!("Некорректное URL-кодирование в ссылке MRTT");
                }
                let hex = std::str::from_utf8(&bytes[index + 1..index + 3])
                    .map_err(|_| anyhow!("Некорректное URL-кодирование в ссылке MRTT"))?;
                out.push(u8::from_str_radix(hex, 16)
                    .map_err(|_| anyhow!("Некорректное URL-кодирование в ссылке MRTT"))?);
                index += 3;
            }
            b'+' => {
                out.push(b' ');
                index += 1;
            }
            byte => {
                out.push(byte);
                index += 1;
            }
        }
    }
    String::from_utf8(out).map_err(|_| anyhow!("Некорректная строка в ссылке MRTT"))
}

fn percent_encode(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for byte in raw.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char)
            }
            b' ' => out.push_str("%20"),
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

fn valid_group(raw: &str) -> Option<String> {
    let tail = raw
        .trim()
        .trim_end_matches('/')
        .trim_start_matches("https://web.max.ru/");
    let digits = tail.strip_prefix('-').unwrap_or("");
    if digits.is_empty() || digits.len() > 19 || !digits.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some(format!("-{digits}"))
}

fn valid_dns_domain(raw: &str) -> bool {
    if raw.is_empty() || raw.len() > 120 {
        return false;
    }
    raw.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && label.bytes().next().is_some_and(|b| b.is_ascii_alphanumeric())
            && label.bytes().last().is_some_and(|b| b.is_ascii_alphanumeric())
            && label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
    })
}

fn validate_binding(raw: Value, peer: &str) -> Result<MrttBinding> {
    let text = |key: &str| {
        raw.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_owned)
    };
    let provider = text("provider").ok_or_else(|| anyhow!("Привязка MRTT без провайдера"))?;
    if provider != "vk" && provider != "max" {
        bail!("Привязка MRTT с неизвестным провайдером");
    }
    let binding_peer = text("peer").ok_or_else(|| anyhow!("Привязка MRTT без адреса сервера"))?;
    if binding_peer != peer {
        bail!("У привязки MRTT другой адрес подключения");
    }
    let url = text("url").ok_or_else(|| anyhow!("Привязка MRTT без адреса API"))?;
    let url = url::Url::parse(&url).map_err(|_| anyhow!("Некорректный адрес API привязки"))?;
    if url.scheme() != "https"
        || url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.path() != "/api/turn-binding"
        || url.query().is_some()
        || url.fragment().is_some()
    {
        bail!("Некорректный адрес API привязки MRTT");
    }
    let grant = text("grant").ok_or_else(|| anyhow!("Привязка MRTT без ключа"))?;
    let grant_ok = grant.len() == 43
        && grant.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_');
    if !grant_ok {
        bail!("Некорректный ключ привязки MRTT");
    }
    let workers = raw
        .get("workers")
        .and_then(Value::as_u64)
        .unwrap_or(default_binding_workers() as u64);
    if workers == 0 || workers > MAX_BINDING_WORKERS as u64 {
        bail!("Некорректное число потоков в привязке MRTT");
    }
    let pin = text("pin").unwrap_or_default();
    if !pin.is_empty() {
        let digest = pin.strip_prefix("sha256/").unwrap_or("");
        let decoded = URL_SAFE.decode(digest).or_else(|_| URL_SAFE_NO_PAD.decode(digest));
        if digest.is_empty() || !decoded.is_ok_and(|bytes| bytes.len() == 32) {
            bail!("Некорректный отпечаток сертификата в привязке MRTT");
        }
    }
    let dns_domain = text("dns").unwrap_or_default();
    if !dns_domain.is_empty() && !valid_dns_domain(&dns_domain) {
        bail!("Некорректный домен MDTT в привязке MRTT");
    }
    let dns_key = text("dk").unwrap_or_default();
    if !dns_domain.is_empty() && (dns_key.len() < 16 || dns_key.len() > 128) {
        bail!("Некорректный ключ MDTT в привязке MRTT");
    }
    Ok(MrttBinding {
        provider,
        peer: binding_peer,
        url: url.to_string(),
        grant,
        workers: workers as u8,
        pin,
        dns_domain,
        dns_key,
    })
}

fn parse_bindings(raw: &str, peer: &str) -> Result<MrttBindings> {
    let value: Value = serde_json::from_str(raw)
        .map_err(|_| anyhow!("Некорректная привязка TURN в ссылке MRTT"))?;
    let object = value
        .as_object()
        .ok_or_else(|| anyhow!("Некорректная привязка TURN в ссылке MRTT"))?;
    let selected = object
        .get("selected")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let default_tunnel = object.get("default_tunnel").and_then(Value::as_bool).unwrap_or(false);
    let server_selected = object
        .get("server_selected")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let entries = match object.get("bindings") {
        Some(Value::Array(items)) => items.clone(),
        Some(Value::Object(_)) => vec![value.clone()],
        Some(_) => bail!("Некорректный список привязок TURN"),
        None => vec![value.clone()],
    };
    if entries.is_empty() || entries.len() > 2 {
        bail!("Привязка MRTT должна содержать один или два аккаунта");
    }
    let mut bindings = Vec::with_capacity(entries.len());
    for entry in entries {
        bindings.push(validate_binding(entry, peer)?);
    }
    let mut providers: Vec<&str> = bindings.iter().map(|b| b.provider.as_str()).collect();
    providers.sort_unstable();
    providers.dedup();
    if providers.len() != bindings.len() {
        bail!("В привязке MRTT повторяются провайдеры");
    }
    let selected = if selected.is_empty() {
        bindings[0].provider.clone()
    } else {
        selected
    };
    if selected != "vk" && selected != "max" {
        bail!("В привязке MRTT неверно выбран провайдер");
    }
    if !bindings.iter().any(|binding| binding.provider == selected) {
        bail!("В привязке MRTT нет выбранного провайдера");
    }
    let peers: Vec<&str> = bindings.iter().map(|b| b.peer.as_str()).collect();
    if peers.windows(2).any(|pair| pair[0] != pair[1]) {
        bail!("Привязки MRTT указывают на разные серверы");
    }
    Ok(MrttBindings { selected, bindings, default_tunnel, server_selected })
}

/// Decodes an `mrtt://` link. Passwords and grants are validated but never logged.
pub fn parse_link(link: &str) -> Result<MrttLink> {
    let text = link.trim();
    if text.len() > MAX_LINK_LEN {
        bail!("Ссылка MRTT слишком длинная");
    }
    let payload = text
        .strip_prefix("mrtt://")
        .or_else(|| text.strip_prefix("MRTT://"))
        .ok_or_else(|| anyhow!("Это не ссылка mrtt://"))?;
    let plain = String::from_utf8(decrypt_payload(payload)?)
        .map_err(|_| anyhow!("Ссылка MRTT содержит не текст"))?;
    let query = plain
        .strip_prefix("connect?")
        .unwrap_or(plain.as_str())
        .replace("&amp;", "&");
    let mut fields = std::collections::BTreeMap::new();
    for chunk in query.split(['&', ';']) {
        if chunk.is_empty() {
            continue;
        }
        let (key, value) = chunk
            .split_once('=')
            .ok_or_else(|| anyhow!("Некорректное поле в ссылке MRTT"))?;
        let key = percent_decode(key)?;
        let value = percent_decode(value)?;
        if fields.insert(key.clone(), value).is_some() {
            bail!("Поле {key} повторяется в ссылке MRTT");
        }
    }
    let version: u32 = fields
        .get("v")
        .ok_or_else(|| anyhow!("В ссылке MRTT нет версии"))?
        .parse()
        .map_err(|_| anyhow!("Некорректная версия ссылки MRTT"))?;
    if version != 2 && version != 3 {
        bail!("Неподдерживаемая версия ссылки MRTT: {version}");
    }
    let host = fields
        .get("host")
        .map(|value| value.trim_matches(['[', ']']))
        .filter(|value| !value.is_empty())
        .ok_or_else(|| anyhow!("В ссылке MRTT нет адреса сервера"))?
        .to_string();
    let port: u16 = fields
        .get("peer")
        .ok_or_else(|| anyhow!("В ссылке MRTT нет порта сервера"))?
        .parse()
        .map_err(|_| anyhow!("Некорректный порт сервера MRTT"))?;
    if port == 0 {
        bail!("Некорректный порт сервера MRTT");
    }
    let peer = if host.contains(':') { format!("[{host}]:{port}") } else { format!("{host}:{port}") };
    let password = fields.get("password").cloned().unwrap_or_default();
    if password.len() > 256 || password.chars().any(|c| c.is_control() || c == '|') {
        bail!("Некорректный пароль в ссылке MRTT");
    }
    let bindings = match fields.get("binding") {
        Some(raw) if !raw.is_empty() => {
            if version != 3 {
                bail!("Привязка TURN допустима только в ссылке MRTT v3");
            }
            if password.is_empty() {
                bail!("Ссылка MRTT с привязкой должна содержать пароль");
            }
            Some(parse_bindings(raw, &peer)?)
        }
        _ => None,
    };
    let listen_port = fields
        .get("client")
        .and_then(|value| value.parse::<u16>().ok())
        .filter(|value| *value != 0)
        .unwrap_or(9000);
    let workers = fields
        .get("workers")
        .and_then(|value| value.parse::<u8>().ok())
        .filter(|value| (1..=MAX_BINDING_WORKERS).contains(value))
        .unwrap_or_else(default_workers);
    let diag_key = fields.get("dk").cloned().unwrap_or_default();
    let hashes = fields
        .get("hashes")
        .map(|value| {
            value
                .split([',', '+', ' ', '\t', '\n', '\r'])
                .map(str::trim)
                .filter(|hash| !hash.is_empty() && hash.len() <= 512)
                .take(10)
                .collect::<Vec<_>>()
                .join(",")
        })
        .unwrap_or_default();
    let server_access = fields
        .get("sa")
        .filter(|value| value.len() <= 2048)
        .and_then(|value| serde_json::from_str::<Value>(value).ok())
        .filter(Value::is_object);
    let name = fields
        .get("name")
        .map(|value| value.chars().take(100).collect::<String>())
        .filter(|value: &String| !value.trim().is_empty())
        .unwrap_or_else(|| format!("MRTT {host}"));
    Ok(MrttLink {
        version,
        name,
        host,
        peer,
        password,
        listen_port,
        workers,
        diag_key,
        hashes,
        server_access,
        bindings,
        raw_link: format!("mrtt://{payload}"),
    })
}

/// Decodes an `mrttsub://` subscription into its `mrtt://` links.
pub fn parse_subscription(link: &str) -> Result<MrttSubscription> {
    let text = link.trim();
    if text.len() > MAX_SUBSCRIPTION_LEN {
        bail!("Подписка MRTT слишком длинная");
    }
    let payload = text
        .strip_prefix("mrttsub://")
        .or_else(|| text.strip_prefix("MRTTSUB://"))
        .ok_or_else(|| anyhow!("Это не подписка mrttsub://"))?;
    let plain = String::from_utf8(decrypt_payload(payload)?)
        .map_err(|_| anyhow!("Подписка MRTT содержит не текст"))?;
    let value: Value = serde_json::from_str(&plain)
        .map_err(|_| anyhow!("Некорректная подписка MRTT"))?;
    if value.get("v").and_then(Value::as_u64) != Some(1) {
        bail!("Неподдерживаемая версия подписки MRTT");
    }
    let entries = value
        .get("links")
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("В подписке MRTT нет ссылок"))?;
    if entries.is_empty() || entries.len() > 1000 {
        bail!("Некорректное число ссылок в подписке MRTT");
    }
    let mut links = Vec::with_capacity(entries.len());
    for entry in entries {
        let link = entry
            .get("link")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("Некорректная ссылка в подписке MRTT"))?;
        let parsed = parse_link(link).context("Некорректная ссылка в подписке MRTT")?;
        let label = entry
            .get("name")
            .and_then(Value::as_str)
            .map(|name| name.chars().take(100).collect::<String>())
            .filter(|name: &String| !name.trim().is_empty())
            .unwrap_or(parsed.name);
        links.push((label, parsed.raw_link));
    }
    let name = value
        .get("name")
        .and_then(Value::as_str)
        .map(|name| name.chars().take(100).collect::<String>())
        .unwrap_or_default();
    Ok(MrttSubscription { name, links })
}

/// Builds a v2 `mrtt://` link. Used by tools and round-trip tests.
pub fn encode_link(fields: &[(&str, &str)], nonce: &[u8; 12]) -> String {
    let query = fields
        .iter()
        .map(|(key, value)| format!("{}={}", percent_encode(key), percent_encode(value)))
        .collect::<Vec<_>>()
        .join("&");
    format!("mrtt://{}", encrypt_payload(&format!("connect?{query}"), nonce))
}

// ============================================================
//  MAX TURN assignment (`max-turn.json`)
// ============================================================

/// TURN assignment produced by the MAX page (phone WebView or desktop browser).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MaxTurn {
    #[serde(default)]
    pub group_id: String,
    #[serde(default)]
    pub conversation_id: String,
    pub username: String,
    pub password: String,
    pub urls: Vec<String>,
    #[serde(default)]
    pub stun: Vec<String>,
    #[serde(default)]
    pub expires_at: i64,
}

impl MaxTurn {
    pub fn is_fresh(&self, now: i64) -> bool {
        self.expires_at > now + 5
            && !self.username.is_empty()
            && !self.password.is_empty()
            && self.urls.iter().any(|url| url.starts_with("turn:") || url.starts_with("turns:"))
    }
}

/// Reads and validates the MAX assignment written by LaLune's MAX page bridge.
pub fn read_max_turn(path: &Path) -> Result<MaxTurn> {
    let raw = std::fs::read(path)
        .map_err(|error| anyhow!("MAX: не удалось прочитать {}: {error}", path.display()))?;
    let value: Value = serde_json::from_slice(&raw)
        .map_err(|_| anyhow!("MAX: файл назначения TURN повреждён"))?;
    if value.get("ok").and_then(Value::as_bool) == Some(false) {
        bail!("MAX: страница не выдала TURN");
    }
    let mut assignment: MaxTurn = serde_json::from_value(value)
        .map_err(|_| anyhow!("MAX: файл назначения TURN неполный"))?;
    assignment.urls.retain(|url| url.starts_with("turn:") || url.starts_with("turns:"));
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|value| value.as_secs() as i64)
        .unwrap_or(0);
    if !assignment.is_fresh(now) {
        bail!("MAX: назначение TURN устарело — откройте страницу MAX заново");
    }
    Ok(assignment)
}

/// The MAX group from `max-binding.json`, if the user bound one.
pub fn bound_max_group(app_dir: &Path) -> Result<Option<String>> {
    let path = app_dir.join("max-binding.json");
    let raw = match std::fs::read(&path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(anyhow!("MAX: не удалось прочитать {}: {error}", path.display())),
    };
    let value: Value = serde_json::from_slice(&raw)
        .map_err(|_| anyhow!("MAX: файл привязки повреждён"))?;
    let candidate = value
        .get("group_id")
        .and_then(Value::as_str)
        .or_else(|| value.get("group_url").and_then(Value::as_str))
        .unwrap_or("");
    Ok(valid_group(candidate))
}

#[cfg(test)]
mod tests {
    use super::*;

    const NONCE: [u8; 12] = [7u8; 12];

    fn v2_link() -> String {
        encode_link(
            &[
                ("v", "2"),
                ("name", "Тест MRTT"),
                ("host", "203.0.113.7"),
                ("peer", "56001"),
                ("password", "fixture-password"),
                ("client", "9000"),
                ("workers", "18"),
                ("dk", "diag-key"),
            ],
            &NONCE,
        )
    }

    #[test]
    fn parses_a_v2_link() {
        let parsed = parse_link(&v2_link()).unwrap();
        assert_eq!(parsed.version, 2);
        assert_eq!(parsed.host, "203.0.113.7");
        assert_eq!(parsed.peer, "203.0.113.7:56001");
        assert_eq!(parsed.password, "fixture-password");
        assert_eq!(parsed.workers, 18);
        assert_eq!(parsed.diag_key, "diag-key");
        assert_eq!(parsed.name, "Тест MRTT");
        assert!(parsed.bindings.is_none());
        assert!(parsed.raw_link.starts_with("mrtt://"));
    }

    #[test]
    fn parses_a_link_the_panel_bot_issues() {
        // Вывод build_mrtt_link из Telegram-бота панели: v2 без привязки,
        // поля в порядке контракта, хеши через запятую. Ссылка вшита как
        // фикстура — если формат разойдётся, сломается именно этот тест.
        const LINK: &str = "mrtt://esGfmRMlw4WskQz9o81o8OmVZMRL_QBfAcx_KCuON21Bsz-Ph7h7OEXRTASVVHB\
                            hCUKH-WoBziu1qKz1t8OYg4nctRQjNj3YS2PuzYgp4j3YoPbbolnY81w7HRNrCj_8knUjQBA0Se\
                            o9vJI5kohWFPgtw7Nh1X0ywKLwjwkQI68t5TTcqETEItHfRYYmwW7Ppf3R3NGnO_NeuvZIG5FP\
                            cIkzLMlZFlSFDnvt1VTGre4aWo6_";
        let parsed = parse_link(LINK).unwrap();
        assert_eq!(parsed.version, 2);
        assert_eq!(parsed.peer, "203.0.113.10:56010");
        assert_eq!(parsed.password, "AAECAwQFBgcICQoLDA0ODxAR");
        assert_eq!(parsed.name, "user · MRTT #1");
        assert_eq!(parsed.hashes, "hashOne,hashTwo");
        assert!(parsed.bindings.is_none());
    }

    #[test]
    fn reads_vk_hashes_embedded_by_a_panel() {
        // Панель кладёт хеши в ссылку: формат MRTT их не описывает, но
        // неизвестное поле собственный клиент игнорирует.
        let link = encode_link(
            &[
                ("v", "2"),
                ("host", "203.0.113.7"),
                ("peer", "56010"),
                ("password", "fixture-password"),
                ("hashes", "hash-one+hash-two"),
            ],
            &NONCE,
        );
        let parsed = parse_link(&link).unwrap();
        assert_eq!(parsed.hashes, "hash-one,hash-two");
    }

    #[test]
    fn a_link_without_hashes_stays_empty() {
        assert_eq!(parse_link(&v2_link()).unwrap().hashes, "");
    }

    #[test]
    fn keeps_ipv6_hosts_bracketed() {
        let link = encode_link(
            &[
                ("v", "2"),
                ("host", "2001:db8::1"),
                ("peer", "443"),
                ("password", "x"),
            ],
            &NONCE,
        );
        let parsed = parse_link(&link).unwrap();
        assert_eq!(parsed.peer, "[2001:db8::1]:443");
    }

    fn binding_json(selected: &str) -> String {
        serde_json::json!({
            "selected": selected,
            "bindings": [
                {
                    "provider": "vk",
                    "peer": "203.0.113.7:56001",
                    "url": "https://203.0.113.7:56002/api/turn-binding",
                    "grant": "A".repeat(43),
                    "workers": 60,
                    "pin": "",
                    "dns": "",
                    "dk": ""
                },
                {
                    "provider": "max",
                    "peer": "203.0.113.7:56001",
                    "url": "https://203.0.113.7:56002/api/turn-binding",
                    "grant": "B".repeat(43),
                    "workers": 100,
                    "pin": "sha256/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                    "dns": "t.example.org",
                    "dk": "0123456789abcdef0123456789abcdef"
                }
            ]
        })
        .to_string()
    }

    fn v3_link(selected: &str) -> String {
        encode_link(
            &[
                ("v", "3"),
                ("host", "203.0.113.7"),
                ("peer", "56001"),
                ("password", "fixture-password"),
                ("binding", &binding_json(selected)),
            ],
            &NONCE,
        )
    }

    #[test]
    fn parses_server_bindings_and_selects_provider() {
        let parsed = parse_link(&v3_link("vk")).unwrap();
        let bindings = parsed.bindings.as_ref().unwrap();
        assert_eq!(bindings.selected, "vk");
        assert_eq!(bindings.active("").unwrap().provider, "vk");
        assert_eq!(bindings.active("max").unwrap().provider, "max");
        assert!(bindings.active("max").unwrap().has_dns_tunnel());
        assert!(bindings.active("other").is_err());
        assert_eq!(bindings.providers(), vec!["vk", "max"]);
    }

    #[test]
    fn rejects_a_binding_for_another_server() {
        let binding = binding_json("vk").replace("203.0.113.7:56001", "198.51.100.9:56001");
        let link = encode_link(
            &[
                ("v", "3"),
                ("host", "203.0.113.7"),
                ("peer", "56001"),
                ("password", "fixture-password"),
                ("binding", &binding),
            ],
            &NONCE,
        );
        assert!(parse_link(&link).is_err());
    }

    #[test]
    fn rejects_foreign_or_truncated_links() {
        assert!(parse_link("mrtt://AAAA").is_err());
        assert!(parse_link("tots://AAAA").is_err());
        let mut link = v2_link();
        link.truncate(link.len() - 8);
        assert!(parse_link(&link).is_err());
    }

    #[test]
    fn parses_a_subscription() {
        let inner = v2_link();
        let document = serde_json::json!({
            "v": 1,
            "name": "MRTT подписка",
            "links": [{"name": "Первый", "link": inner}]
        })
        .to_string();
        let link = format!("mrttsub://{}", encrypt_payload(&document, &NONCE));
        let subscription = parse_subscription(&link).unwrap();
        assert_eq!(subscription.name, "MRTT подписка");
        assert_eq!(subscription.links.len(), 1);
        assert_eq!(subscription.links[0].0, "Первый");
        assert!(subscription.links[0].1.starts_with("mrtt://"));
    }

    fn write_assignment(dir: &Path, expires_at: i64) -> std::path::PathBuf {
        let path = dir.join("max-turn.json");
        std::fs::write(
            &path,
            serde_json::json!({
                "ok": true,
                "group_id": "-80425095163241",
                "conversation_id": "conv",
                "username": format!("{expires_at}:user"),
                "password": "secret",
                "urls": ["turn:turn.max.ru:3478?transport=udp", "stun:stun.max.ru:3478"],
                "stun": ["stun:stun.max.ru:3478"],
                "expires_at": expires_at
            })
            .to_string(),
        )
        .unwrap();
        path
    }

    #[test]
    fn reads_a_fresh_max_assignment_and_drops_stun_urls() {
        let dir = std::env::temp_dir().join(format!("lalune-mrtt-max-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        let path = write_assignment(&dir, now + 600);
        let assignment = read_max_turn(&path).unwrap();
        assert_eq!(assignment.group_id, "-80425095163241");
        assert_eq!(assignment.urls.len(), 1);
        assert!(assignment.urls[0].starts_with("turn:"));
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn rejects_an_expired_max_assignment() {
        let dir = std::env::temp_dir().join(format!("lalune-mrtt-exp-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = write_assignment(&dir, 1_000);
        assert!(read_max_turn(&path).is_err());
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn reads_the_bound_max_group() {
        let dir = std::env::temp_dir().join(format!("lalune-mrtt-group-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("max-binding.json"),
            br#"{"group_url":"https://web.max.ru/-80425095163241","group_id":"-80425095163241"}"#,
        )
        .unwrap();
        assert_eq!(bound_max_group(&dir).unwrap().as_deref(), Some("-80425095163241"));
        std::fs::remove_dir_all(&dir).ok();
    }
}
