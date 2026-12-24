// SPDX-License-Identifier: Apache-2.0
//
// Ядра CSQTT / CSQTTR / ToTS. Трёхуровневый fallback (direct / proxy-browserUA / proxy-curlUA).
//
// stdout/stderr читаются построчно, эмитятся с префиксом [CORE]
// и параллельно пишутся в logs.log (для watchdog'а).

use anyhow::{anyhow, Result};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, Command};

use crate::events::{Event, EventBus};

pub const LATEST_CSQTT_URL: &str =
    "https://raw.githubusercontent.com/Endlad2/csqtt-core/refs/heads/main/LATEST";
pub const LATEST_CSQTTR_URL: &str =
    "https://raw.githubusercontent.com/Endlad2/csqttr-core/refs/heads/main/LATEST";
pub const CSQTTR_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/csqttr-core/releases/download/{VER}/{FILE}";

pub const CSQTT_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/csqtt-core/releases/download/{VER}/{FILE}";
pub const ROVS_RELEASE: &str = "2026.12.24.13.50.49";
pub const CSQTT_219_RELEASE: &str = "2026.09.17.17.36";
pub const CSQTT_RELEASE: &str = "2026.12.24.14.05";
pub const CSQTTR_RELEASE: &str = "2026.12.24.15.07";
const TOTS_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/ToTS/releases/download/{VER}/{FILE}";
pub const TOTS_CORE_VERSION: &str = match option_env!("TOTS_REVISION") {
    Some(revision) => revision,
    None => "4a168f938958ff47f33c9eb34b567adc500f64d1",
};

const CSQTT_RELEASE_JSON: &str = include_str!("../../../Core/csqtt-core/release.json");
const CSQTT_219_RELEASE_JSON: &str = include_str!("../../../Core/csqtt-core/release-2.1.9.json");
const CSQTTR_RELEASE_JSON: &str = include_str!("../../../Core/csqttr-core/release.json");
const TOTS_RELEASE_JSON: &str = include_str!("../../../Core/ToTS/release.json");

pub const PROXY_URL: &str = "http://31.77.148.203:8855/?url=";
pub const USER_AGENT_BROWSER: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
pub const USER_AGENT_CURL: &str = "curl/7.68.0";

// ============================================================
//  CSQTT: имена ассетов
// ============================================================

pub fn csqtt_asset_name() -> &'static str {
    #[cfg(target_os = "windows")]
    { "client-windows-x86_64.exe" }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    { "client-linux-arm64" }
    #[cfg(all(target_os = "linux", not(target_arch = "aarch64")))]
    { "client-linux-x86_64" }
    #[cfg(target_os = "macos")]
    { "client-macos-universal" }
    #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
    { "client-unknown" }
}

pub fn csqtt_local_filename() -> &'static str {
    #[cfg(target_os = "windows")]
    { "csqtt-core.exe" }
    #[cfg(not(target_os = "windows"))]
    { "csqtt-core" }
}

fn csqtt_219_asset_name() -> &'static str {
    #[cfg(target_os = "macos")]
    { "client-macos-x86_64" }
    #[cfg(not(target_os = "macos"))]
    { csqtt_asset_name() }
}

// ============================================================
//  CSQTTR: имена ассетов
// ============================================================

pub fn csqttr_asset_name() -> &'static str {
    #[cfg(target_os = "macos")]
    { "client-macos-universal" }
    #[cfg(not(target_os = "macos"))]
    { csqtt_asset_name() }
}

pub fn rovs_asset_name() -> &'static str {
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    { return "client-linux-arm64"; }
    #[cfg(all(target_os = "linux", target_arch = "arm"))]
    { return "client-linux-armv7"; }
    #[cfg(all(target_os = "linux", target_arch = "x86"))]
    { return "client-linux-i686"; }
    #[allow(unreachable_code)]
    csqttr_asset_name()
}

pub fn rovs_local_filename() -> &'static str {
    if cfg!(target_os = "windows") { "rovs-core.exe" } else { "rovs-core" }
}

pub async fn fetch_latest_rovs(_client: &reqwest::Client, _events: &EventBus) -> Option<String> {
    Some(ROVS_RELEASE.to_owned())
}

pub async fn download_rovs(
    client: &reqwest::Client, version: &str, dest: &Path, events: &EventBus,
) -> Result<()> {
    use sha2::{Digest, Sha256};
    let manifest: serde_json::Value = serde_json::from_str(include_str!("../../../Core/RoVS/release.json"))?;
    if manifest["tag"].as_str() != Some(version) { return Err(anyhow!("unsupported RoVS version")); }
    let asset = rovs_asset_name();
    let info = &manifest["assets"][asset];
    let expected = info["sha256"].as_str().ok_or_else(|| anyhow!("RoVS asset unsupported"))?;
    let size = info["size"].as_u64().ok_or_else(|| anyhow!("RoVS asset size missing"))?;
    let url = format!("https://github.com/Endlad2/RoVS/releases/download/{version}/{asset}");
    let staging = dest.with_file_name(format!(".rovs-{}.download", uuid::Uuid::new_v4()));
    let result: Result<()> = async {
        download_binary(client, &url, &staging, events).await?;
        let bytes = tokio::fs::read(&staging).await?;
        if bytes.len() as u64 != size || format!("{:x}", Sha256::digest(&bytes)) != expected {
            return Err(anyhow!("RoVS SHA-256 or size mismatch"));
        }
        #[cfg(target_os = "windows")]
        if dest.exists() { tokio::fs::remove_file(dest).await?; }
        tokio::fs::rename(&staging, dest).await?;
        Ok(())
    }.await;
    if result.is_err() { let _ = tokio::fs::remove_file(&staging).await; }
    result
}

pub fn csqttr_local_filename() -> &'static str {
    #[cfg(target_os = "windows")]
    { "csqttr-core.exe" }
    #[cfg(not(target_os = "windows"))]
    { "csqttr-core" }
}

// ============================================================
//  ToTS: latest release archive
// ============================================================

pub const JOREY_CORE_VERSION: &str = "0.1.1";

pub fn jorey_local_filename() -> &'static str {
    if cfg!(target_os = "windows") { "lalune-jorey.exe" } else { "lalune-jorey" }
}

pub fn jorey_asset_name() -> &'static str {
    match (std::env::consts::OS, std::env::consts::ARCH) {
        ("windows", "x86_64") => "lalune-jorey-windows-x86_64.zip",
        ("linux", "x86_64") => "lalune-jorey-linux-x86_64",
        ("linux", "aarch64") => "lalune-jorey-linux-aarch64",
        ("macos", "x86_64") => "lalune-jorey-macos-x86_64",
        ("macos", "aarch64") => "lalune-jorey-macos-aarch64",
        _ => "",
    }
}

pub async fn download_jorey(dest: &Path, events: &EventBus) -> Result<()> {
    let asset = jorey_asset_name();
    anyhow::ensure!(!asset.is_empty(), "Jorey core is unavailable for this architecture");
    let url = format!("https://github.com/Endlad2/LaLune/releases/latest/download/{asset}");
    let client = reqwest::Client::builder()
        .https_only(true)
        .timeout(std::time::Duration::from_secs(90))
        .build()?;
    events.emit(Event::progress("core_download", 20));
    let mut response = client.get(&url).send().await?.error_for_status()?;
    const MAX_ASSET: usize = 32 * 1024 * 1024;
    let mut binary = Vec::new();
    while let Some(chunk) = response.chunk().await? {
        anyhow::ensure!(chunk.len() <= MAX_ASSET - binary.len(), "Jorey asset is too large");
        binary.extend_from_slice(&chunk);
    }
    #[cfg(target_os = "windows")]
    let binary = {
        use std::io::Read as _;
        let mut archive = zip::ZipArchive::new(std::io::Cursor::new(binary))?;
        let mut read = |name| -> Result<Vec<u8>> {
            let entry = archive.by_name(name)?;
            anyhow::ensure!(entry.size() <= MAX_ASSET as u64, "Jorey archive entry is too large");
            let mut contents = Vec::new();
            entry.take(MAX_ASSET as u64 + 1).read_to_end(&mut contents)?;
            anyhow::ensure!(contents.len() <= MAX_ASSET, "Jorey archive entry is too large");
            anyhow::ensure!(contents.starts_with(b"MZ"), "invalid PE in Jorey archive");
            Ok(contents)
        };
        let exe = read("lalune-jorey.exe")?;
        let dll = dest.with_file_name("wintun.dll");
        if !dll.is_file() {
            install_jorey_file(&dll, &read("wintun.dll")?).await?;
        }
        exe
    };
    #[cfg(target_os = "linux")]
    anyhow::ensure!(binary.starts_with(b"\x7fELF"), "invalid Jorey ELF executable");
    #[cfg(target_os = "macos")]
    anyhow::ensure!(binary.starts_with(&[0xcf, 0xfa, 0xed, 0xfe]), "invalid Jorey Mach-O executable");
    install_jorey_file(dest, &binary).await?;
    tokio::fs::write(dest.with_file_name("LATEST.Jorey"), JOREY_CORE_VERSION).await?;
    events.emit(Event::progress("core_download", 100));
    Ok(())
}

async fn install_jorey_file(dest: &Path, bytes: &[u8]) -> Result<()> {
    let temporary = dest.with_file_name(format!(".jorey-{}.tmp", uuid::Uuid::new_v4()));
    let result = async {
        tokio::fs::write(&temporary, bytes).await?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            tokio::fs::set_permissions(&temporary, std::fs::Permissions::from_mode(0o755)).await?;
        }
        tokio::fs::rename(&temporary, dest).await
    }.await;
    if result.is_err() { let _ = tokio::fs::remove_file(&temporary).await; }
    Ok(result?)
}

pub fn tots_asset_name() -> &'static str {
    #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
    { "tots-client-x86_64-pc-windows-msvc.zip" }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    { "tots-client-x86_64-unknown-linux-gnu.tar.gz" }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    { "tots-client-aarch64-unknown-linux-gnu.tar.gz" }
    #[cfg(target_os = "macos")]
    { "tots-client-universal-apple-darwin.tar.gz" }
    #[cfg(any(
        all(target_os = "windows", not(target_arch = "x86_64")),
        all(target_os = "linux", not(any(target_arch = "x86_64", target_arch = "aarch64"))),
        not(any(target_os = "windows", target_os = "linux", target_os = "macos"))
    ))]
    { "tots-client-unsupported" }
}

pub fn tots_local_filename() -> &'static str {
    #[cfg(target_os = "windows")]
    { "tots-client.exe" }
    #[cfg(not(target_os = "windows"))]
    { "tots-client" }
}

// ============================================================
//  WDTToR: ядро wdtt-rslib (WireGuard поверх TURN/DTLS)
// ============================================================

/// Ядро публикуется в релизах Endlad2/wdtt-rslib под фиксированными именами.
pub const WDTT_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/wdtt-rslib/releases/latest/download/{FILE}";

pub fn wdtt_asset_name() -> &'static str {
    #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
    { "wdtt-core-windows-x86_64.exe" }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    { "wdtt-core-linux-x86_64" }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    { "wdtt-openwrt-aarch64" }
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    { "wdtt-core-macos-universal" }
    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    { "wdtt-core-macos-universal" }
    #[cfg(any(
        all(target_os = "windows", not(target_arch = "x86_64")),
        all(target_os = "linux", not(any(target_arch = "x86_64", target_arch = "aarch64"))),
        not(any(target_os = "windows", target_os = "linux", target_os = "macos"))
    ))]
    { "wdtt-core-unsupported" }
}

pub fn wdtt_local_filename() -> &'static str {
    #[cfg(target_os = "windows")]
    { "wdtt-core.exe" }
    #[cfg(not(target_os = "windows"))]
    { "wdtt-core" }
}

// ============================================================
//  MRTT: Go-клиент из релизов Endlad2/MRTT
// ============================================================

/// Ядро MRTT публикуется в релизах Endlad2/MRTT под фиксированными именами.
pub const MRTT_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/MRTT/releases/latest/download/{FILE}";
pub const MRTT_LATEST_URL: &str =
    "https://github.com/Endlad2/MRTT/releases/latest/download/LATEST";
/// Канал релизов ядра MRTT.
pub const MRTT_CORE_VERSION: &str = "stable";

pub fn mrtt_asset_name() -> &'static str {
    #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
    { "mrtt-client-windows-amd64.exe" }
    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    { "mrtt-client-linux-amd64" }
    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    { "mrtt-client-linux-arm64" }
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    { "mrtt-client-darwin-arm64" }
    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    { "mrtt-client-darwin-amd64" }
    #[cfg(any(
        all(target_os = "windows", not(target_arch = "x86_64")),
        all(target_os = "linux", not(any(target_arch = "x86_64", target_arch = "aarch64"))),
        all(target_os = "macos", not(any(target_arch = "aarch64", target_arch = "x86_64"))),
        not(any(target_os = "windows", target_os = "linux", target_os = "macos"))
    ))]
    { "mrtt-client-unsupported" }
}

pub fn mrtt_local_filename() -> &'static str {
    #[cfg(target_os = "windows")]
    { "mrtt-client.exe" }
    #[cfg(not(target_os = "windows"))]
    { "mrtt-client" }
}

/// Скачивает LATEST (ревизию) ядра MRTT.
pub async fn fetch_latest_mrtt(client: &reqwest::Client, events: &EventBus) -> Option<String> {
    fetch_latest_generic(client, events, MRTT_LATEST_URL).await
}

/// Скачивает ядро MRTT для текущей платформы.
pub async fn download_mrtt(
    client: &reqwest::Client,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let url = MRTT_URL_TEMPLATE.replace("{FILE}", mrtt_asset_name());
    download_binary(client, &url, dest, events).await
}

/// Список поддерживаемых протоколов (делегируем в protocol.rs).
pub fn supported_protocols() -> Vec<serde_json::Value> {
    crate::protocol::supported_protocols()
}

// ============================================================
//  fetch_latest / download — общие, per-protocol
// ============================================================

/// Скачивает LATEST для CSQTT.
pub async fn fetch_latest_csqtt(client: &reqwest::Client, events: &EventBus) -> Option<String> {
    let _ = (client, events);
    Some(CSQTT_RELEASE.to_owned())
}

/// Скачивает LATEST для CSQTTR.
pub async fn fetch_latest_csqttr(client: &reqwest::Client, events: &EventBus) -> Option<String> {
    let _ = (client, events);
    Some(CSQTTR_RELEASE.to_owned())
}

/// Скачивает и кладёт ядро CSQTTR.
pub async fn download_csqttr(
    client: &reqwest::Client,
    version: &str,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let _ = version;
    let manifest: serde_json::Value = serde_json::from_str(CSQTTR_RELEASE_JSON)?;
    let tag = manifest["tag"].as_str().ok_or_else(|| anyhow!("CSQTTR release tag missing"))?;
    let asset = csqttr_asset_name();
    let info = &manifest["assets"][asset];
    let sha = info["sha256"].as_str().ok_or_else(|| anyhow!("CSQTTR asset unsupported"))?;
    let size = info["size"].as_u64().ok_or_else(|| anyhow!("CSQTTR asset size missing"))?;
    let url = CSQTTR_URL_TEMPLATE.replace("{VER}", tag).replace("{FILE}", asset);
    download_binary(client, &url, dest, events).await?;
    let bytes = tokio::fs::read(dest).await?;
    if bytes.len() as u64 != size || format!("{:x}", Sha256::digest(&bytes)) != sha {
        let _ = tokio::fs::remove_file(dest).await;
        return Err(anyhow!("CSQTTR SHA-256 or size mismatch"));
    }
    Ok(())
}

async fn fetch_latest_generic(
    client: &reqwest::Client,
    events: &EventBus,
    base_url: &str,
) -> Option<String> {
    let urls = [
        base_url.to_string(),
        format!("{}{}", PROXY_URL, urlencode(base_url)),
        format!("{}{}", PROXY_URL, urlencode(base_url)),
    ];

    for (i, url) in urls.iter().enumerate() {
        let level = i + 1;
        let ua = if level == 3 { USER_AGENT_CURL } else { USER_AGENT_BROWSER };

        events.emit(Event::log(format!(
            "[NET][LEVEL {}] Fetching LATEST: {}", level, truncate(url, 100)
        )));

        let resp = match client.get(url).header("User-Agent", ua).send().await {
            Ok(r) => r,
            Err(e) => {
                events.emit(Event::log(format!("[NET][LEVEL {}] error: {}", level, e)));
                continue;
            }
        };

        if resp.status().as_u16() != 200 {
            events.emit(Event::log(format!("[NET][LEVEL {}] HTTP {}", level, resp.status())));
            continue;
        }

        let text = match resp.text().await { Ok(t) => t, Err(_) => continue };

        let version: String = text
            .chars()
            .filter(|c| *c != '\n' && *c != '\r')
            .collect::<String>()
            .trim()
            .to_string();

        if version.is_empty()
            || version.contains("Server error")
            || version.contains("No connection adapters")
            || version.contains("curl error")
        {
            events.emit(Event::log(format!("[NET][LEVEL {}] server error payload", level)));
            continue;
        }

        events.emit(Event::log(format!("[NET][LEVEL {}] LATEST = {}", level, version)));
        return Some(version);
    }
    None
}

/// Скачивает и кладёт ядро CSQTT.
pub async fn download_csqtt(
    client: &reqwest::Client,
    version: &str,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let _ = version;
    let manifest: serde_json::Value = serde_json::from_str(CSQTT_RELEASE_JSON)?;
    let tag = manifest["tag"].as_str().ok_or_else(|| anyhow!("CSQTT release tag missing"))?;
    let file = csqtt_asset_name();
    let info = &manifest["assets"][file];
    let sha = info["sha256"].as_str().ok_or_else(|| anyhow!("CSQTT asset unsupported"))?;
    let size = info["size"].as_u64().ok_or_else(|| anyhow!("CSQTT asset size missing"))?;
    let url = CSQTT_URL_TEMPLATE
        .replace("{VER}", tag)
        .replace("{FILE}", file);
    download_binary(client, &url, dest, events).await?;
    let bytes = tokio::fs::read(dest).await?;
    if bytes.len() as u64 != size || format!("{:x}", Sha256::digest(&bytes)) != sha {
        let _ = tokio::fs::remove_file(dest).await;
        return Err(anyhow!("CSQTT SHA-256 or size mismatch"));
    }
    Ok(())
}

/// Скачивает CSQTT 2.1.9 строго из закреплённого релиза.
pub async fn download_csqtt_219(
    client: &reqwest::Client,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let manifest: serde_json::Value = serde_json::from_str(CSQTT_219_RELEASE_JSON)?;
    let tag = manifest["tag"].as_str().ok_or_else(|| anyhow!("CSQTT 2.1.9 release tag missing"))?;
    let file = csqtt_219_asset_name();
    let info = &manifest["assets"][file];
    let sha = info["sha256"].as_str().ok_or_else(|| anyhow!("CSQTT 2.1.9 asset unsupported"))?;
    let size = info["size"].as_u64().ok_or_else(|| anyhow!("CSQTT 2.1.9 asset size missing"))?;
    let url = CSQTT_URL_TEMPLATE
        .replace("{VER}", tag)
        .replace("{FILE}", file);
    download_binary(client, &url, dest, events).await?;
    let bytes = tokio::fs::read(dest).await?;
    if bytes.len() as u64 != size || format!("{:x}", Sha256::digest(&bytes)) != sha {
        let _ = tokio::fs::remove_file(dest).await;
        return Err(anyhow!("CSQTT 2.1.9 SHA-256 or size mismatch"));
    }
    Ok(())
}

pub async fn download_tots(
    client: &reqwest::Client,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    #[cfg(target_os = "macos")]
    if let Some(bundled) = std::env::current_exe()?.parent().map(|path| path.join("cores/tots-client")) {
        if bundled.is_file() {
            let tmp = dest.with_file_name(format!(".tots-client-{}.tmp", uuid::Uuid::new_v4()));
            let install = async {
                tokio::fs::copy(&bundled, &tmp).await?;
                tokio::fs::rename(&tmp, dest).await?;
                let version = tokio::fs::read(bundled.with_file_name("LATEST.ToTS")).await?;
                tokio::fs::write(dest.with_file_name("LATEST.ToTS"), version).await
            }.await;
            if install.is_err() { let _ = tokio::fs::remove_file(&tmp).await; }
            install?;
            return Ok(());
        }
    }

    let manifest: serde_json::Value = serde_json::from_str(TOTS_RELEASE_JSON)?;
    let tag = manifest["tag"].as_str().ok_or_else(|| anyhow!("ToTS release tag missing"))?;
    let asset = tots_asset_name();
    if asset == "tots-client-unsupported" {
        return Err(anyhow!("ToTS desktop binary is not published for this platform/architecture"));
    }
    let info = &manifest["assets"][asset];
    let sha = info["sha256"].as_str().ok_or_else(|| anyhow!("ToTS asset unsupported"))?;
    let size = info["size"].as_u64().ok_or_else(|| anyhow!("ToTS asset size missing"))?;
    let url = TOTS_URL_TEMPLATE.replace("{VER}", tag).replace("{FILE}", asset);
    if let Some(parent) = dest.parent() { tokio::fs::create_dir_all(parent).await?; }
    let urls = [
        url.clone(),
        format!("{}{}", PROXY_URL, urlencode(&url)),
        format!("{}{}", PROXY_URL, urlencode(&url)),
    ];
    for (i, candidate) in urls.iter().enumerate() {
        let level = i + 1;
        let ua = if level == 3 { USER_AGENT_CURL } else { USER_AGENT_BROWSER };
        events.emit(Event::log(format!("[DOWNLOAD][ToTS][LEVEL {}] {}", level, truncate(candidate, 120))));
        let resp = match client.get(candidate).header("User-Agent", ua).send().await { Ok(v) => v, Err(_) => continue };
        if resp.status().as_u16() != 200 { continue; }
        let bytes = match resp.bytes().await { Ok(v) if v.len() > 1024 => v, _ => continue };
        if bytes.len() as u64 != size || format!("{:x}", Sha256::digest(&bytes)) != sha {
            events.emit(Event::log("[DOWNLOAD][ToTS] SHA-256 or size mismatch".to_string()));
            continue;
        }
        let extracted: Vec<u8> = {
            #[cfg(target_os = "windows")]
            {
                let reader = std::io::Cursor::new(bytes.as_ref());
                let mut archive = zip::ZipArchive::new(reader)?;
                let mut found = None;
                let mut wintun = None;
                for idx in 0..archive.len() {
                    let mut entry = archive.by_index(idx)?;
                    let name = entry.name().rsplit(['/', '\\']).next().unwrap_or("");
                    let out = match name {
                        "tots-client.exe" => &mut found,
                        "wintun.dll" => &mut wintun,
                        _ => continue,
                    };
                    let mut data = Vec::new();
                    std::io::Read::read_to_end(&mut entry, &mut data)?;
                    *out = Some(data);
                }
                let exe = found.ok_or_else(|| anyhow!("tots-client.exe missing in ToTS archive"))?;
                let dll = wintun.ok_or_else(|| anyhow!("wintun.dll missing in ToTS archive"))?;
                let dll_path = dest.with_file_name("wintun.dll");
                if !dll_path.is_file() {
                    let tmp = dll_path.with_file_name(format!(".wintun-{}.tmp", uuid::Uuid::new_v4()));
                    tokio::fs::write(&tmp, dll).await?;
                    if let Err(error) = tokio::fs::rename(&tmp, &dll_path).await {
                        let _ = tokio::fs::remove_file(&tmp).await;
                        return Err(error.into());
                    }
                }
                exe
            }
            #[cfg(not(target_os = "windows"))]
            {
                let decoder = flate2::read::GzDecoder::new(bytes.as_ref());
                let mut archive = tar::Archive::new(decoder);
                let mut found = None;
                for entry in archive.entries()? {
                    let mut entry = entry?;
                    let path = entry.path()?.to_string_lossy().replace('\\', "/");
                    if path.ends_with("tots-client") {
                        let mut out = Vec::new();
                        std::io::Read::read_to_end(&mut entry, &mut out)?;
                        found = Some(out);
                        break;
                    }
                }
                found.ok_or_else(|| anyhow!("tots-client missing in ToTS archive"))?
            }
        };
        let tmp = dest.with_file_name(format!(".tots-client-{}.tmp", uuid::Uuid::new_v4()));
        tokio::fs::write(&tmp, &extracted).await?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = tokio::fs::metadata(&tmp).await?.permissions();
            perms.set_mode(0o755);
            tokio::fs::set_permissions(&tmp, perms).await?;
        }
        tokio::fs::rename(&tmp, dest).await?;
        tokio::fs::write(dest.with_file_name("LATEST.ToTS"), TOTS_CORE_VERSION).await?;
        events.emit(Event::log(format!("[DOWNLOAD][ToTS] OK ({} bytes) → {}", extracted.len(), dest.display())));
        return Ok(());
    }
    Err(anyhow!("failed to download ToTS archive"))
}

/// Скачивает ядро WDTToR (один бинарник, без архива).
pub async fn download_wdtt(
    client: &reqwest::Client,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let asset = wdtt_asset_name();
    if asset == "wdtt-core-unsupported" {
        return Err(anyhow!(
            "WDTToR desktop binary is not published for this platform/architecture"
        ));
    }
    let url = WDTT_URL_TEMPLATE.replace("{FILE}", asset);
    let urls = [
        url.clone(),
        format!("{}{}", PROXY_URL, urlencode(&url)),
        format!("{}{}", PROXY_URL, urlencode(&url)),
    ];
    for (i, candidate) in urls.iter().enumerate() {
        let level = i + 1;
        let ua = if level == 3 { USER_AGENT_CURL } else { USER_AGENT_BROWSER };
        events.emit(Event::log(format!(
            "[DOWNLOAD][WDTToR][LEVEL {}] {}",
            level,
            truncate(candidate, 120)
        )));
        let resp = match client.get(candidate).header("User-Agent", ua).send().await {
            Ok(v) => v,
            Err(_) => continue,
        };
        if resp.status().as_u16() != 200 {
            continue;
        }
        let bytes = match resp.bytes().await {
            Ok(v) if v.len() > 1024 => v,
            _ => continue,
        };
        if let Some(parent) = dest.parent() {
            std::fs::create_dir_all(parent).ok();
        }
        let staging = dest.with_extension("tmp");
        std::fs::write(&staging, bytes.as_ref())?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = std::fs::metadata(&staging)?.permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&staging, perms)?;
        }
        std::fs::rename(&staging, dest)?;
        events.emit(Event::log(format!(
            "[DOWNLOAD][WDTToR] saved {} ({} bytes)",
            dest.display(),
            bytes.len()
        )));
        return Ok(());
    }
    Err(anyhow!("could not download the WDTToR core from any mirror"))
}

async fn download_binary(
    client: &reqwest::Client,
    base_url: &str,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let urls = [
        base_url.to_string(),
        format!("{}{}", PROXY_URL, urlencode(base_url)),
        format!("{}{}", PROXY_URL, urlencode(base_url)),
    ];

    for (i, url) in urls.iter().enumerate() {
        let level = i + 1;
        let ua = if level == 3 { USER_AGENT_CURL } else { USER_AGENT_BROWSER };

        events.emit(Event::log(format!("[DOWNLOAD][LEVEL {}] {}", level, truncate(url, 120))));

        let resp = match client.get(url).header("User-Agent", ua).send().await {
            Ok(r) => r, Err(_) => continue,
        };
        if resp.status().as_u16() != 200 { continue; }
        let bytes = match resp.bytes().await { Ok(b) => b, Err(_) => continue };
        if bytes.len() < 1024 {
            events.emit(Event::log(format!(
                "[DOWNLOAD][LEVEL {}] too small ({} bytes)", level, bytes.len()
            )));
            continue;
        }

        let tmp = dest.with_extension("tmp");
        if let Some(parent) = tmp.parent() {
            tokio::fs::create_dir_all(parent).await.ok();
        }
        let mut f = tokio::fs::File::create(&tmp).await?;
        f.write_all(&bytes).await?;
        f.flush().await?;
        drop(f);

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mut perms = tokio::fs::metadata(&tmp).await?.permissions();
            perms.set_mode(0o755);
            tokio::fs::set_permissions(&tmp, perms).await?;
        }

        if dest.exists() { let _ = tokio::fs::remove_file(dest).await; }
        tokio::fs::rename(&tmp, dest).await?;

        events.emit(Event::log(format!(
            "[DOWNLOAD][LEVEL {}] OK ({} bytes) → {}", level, bytes.len(), dest.display()
        )));
        return Ok(());
    }
    Err(anyhow!("failed to download after 3 attempts: {}", base_url))
}

fn urlencode(s: &str) -> String {
    s.replace('%', "%25")
        .replace(':', "%3A")
        .replace('/', "%2F")
        .replace('?', "%3F")
        .replace('&', "%26")
        .replace('=', "%3D")
}

fn truncate(s: &str, max: usize) -> String {
    if s.len() <= max { s.to_string() } else { format!("{}...", &s[..max]) }
}

// ============================================================
//  CoreProcess
// ============================================================

pub struct CoreProcess {
    pub child: Child,
    pub graceful_stdin_close: bool,
    log_tasks: Vec<tokio::task::JoinHandle<()>>,
    #[cfg(target_os = "linux")]
    pub user: Option<crate::linux_core::CoreUser>,
}

impl CoreProcess {
    pub async fn spawn(
        core_path: &Path,
        args: &[String],
        log_file: &Path,
        events: EventBus,
        isolate_network: bool,
        stdin: Stdio,
        mut env: Vec<(&str, String)>,
        wb_session: Option<&Path>,
    ) -> Result<Self> {
        if let Some(parent) = log_file.parent() {
            tokio::fs::create_dir_all(parent).await?;
        }

        #[cfg(target_os = "linux")]
        let user = if isolate_network { Some(crate::linux_core::CoreUser::prepare(core_path)?) } else { None };
        #[cfg(target_os = "linux")]
        let mut cmd = Command::new(user.as_ref().map_or_else(|| core_path.to_path_buf(), |user| user.executable()));
        #[cfg(not(target_os = "linux"))]
        let mut cmd = Command::new(core_path);
        // Ядро MRTT создаёт unix-сокет, через который принимает дескриптор
        // TUN. Каталог под него принадлежит root, а ядро работает под своим
        // UID: без передачи каталога bind падает с permission denied и ядро
        // бесконечно повторяет попытку. Отдаём каталог до запуска.
        #[cfg(target_os = "linux")]
        if let Some(user) = &user {
            if let Some(index) = args.iter().position(|arg| arg == "-tun-fd-sock") {
                if let Some(parent) = args
                    .get(index + 1)
                    .and_then(|path| std::path::Path::new(path).parent())
                {
                    user.hand_over_dir(parent)?;
                }
            }
        }
        #[cfg(target_os = "linux")]
        if let Some(user) = &user { user.configure(&mut cmd, args)?; } else { cmd.args(args); }
        #[cfg(not(target_os = "linux"))]
        { let _ = isolate_network; cmd.args(args); }

        // The isolated core UID cannot read the GUI user's MAX profile, so the
        // browser gets a writable copy of just the files that hold the session.
        #[cfg(target_os = "linux")]
        if let Some(user) = &user {
            if let Some(index) = env.iter().position(|(key, _)| *key == "TOTS_MAX_PROFILE") {
                let source = std::path::PathBuf::from(&env[index].1);
                if source.is_dir() {
                    // A copy next to the user's profile: the isolated core UID
                    // cannot read the original, and the copy must keep the
                    // refreshed session between runs.
                    let destination = source
                        .parent()
                        .map(|parent| parent.join("max-browser-core"))
                        .unwrap_or_else(|| source.with_extension("core"));
                    let staged = user.stage_max_profile(&source, &destination)?;
                    events.emit(Event::log(format!(
                        "[CORE] MAX profile staged for the core: {}",
                        staged.display()
                    )));
                    env[index].1 = staged.to_string_lossy().into_owned();
                } else {
                    env.remove(index);
                }
            }
            // The binding file is 0600 and belongs to the GUI user; the group
            // already arrives in --provider-data, so the core does not need it.
            env.retain(|(key, _)| *key != "TOTS_MAX_BINDING");
            // MRTT reads its MAX assignment and the MDTT tunnel from files the
            // isolated core UID cannot reach; stage copies into its workdir.
            if let Some(index) = env.iter().position(|(key, _)| *key == "MRTT_MAX_TURN_FILE") {
                let source = std::path::PathBuf::from(&env[index].1);
                match user.stage_max_turn(&source) {
                    Ok(staged) => {
                        events.emit(Event::log(format!(
                            "[CORE] MAX TURN staged for the core: {}",
                            staged.display()
                        )));
                        env[index].1 = staged.to_string_lossy().into_owned();
                        // Ядро перечитывает файл, когда назначение TURN
                        // истекает, поэтому копию нужно обновлять: страница
                        // MAX пишет новый набор каждые ~45 секунд.
                        let uid = user.uid;
                        let staged_for_refresh = staged.clone();
                        tokio::spawn(async move {
                            let mut last = std::fs::metadata(&source)
                                .and_then(|meta| meta.modified())
                                .ok();
                            loop {
                                tokio::time::sleep(std::time::Duration::from_secs(5)).await;
                                let modified = std::fs::metadata(&source)
                                    .and_then(|meta| meta.modified())
                                    .ok();
                                if modified == last || modified.is_none() {
                                    continue;
                                }
                                last = modified;
                                let contents = match std::fs::read(&source) {
                                    Ok(contents) => contents,
                                    Err(_) => continue,
                                };
                                let staging = staged_for_refresh.with_extension("json.new");
                                let written = (|| -> std::io::Result<()> {
                                    use std::io::Write;
                                    use std::os::unix::fs::OpenOptionsExt;
                                    let mut file = std::fs::OpenOptions::new()
                                        .write(true)
                                        .create(true)
                                        .truncate(true)
                                        .mode(0o600)
                                        .open(&staging)?;
                                    file.write_all(&contents)?;
                                    drop(file);
                                    std::os::unix::fs::chown(
                                        &staging,
                                        Some(uid),
                                        Some(uid),
                                    )?;
                                    std::fs::rename(&staging, &staged_for_refresh)
                                })();
                                if let Err(error) = written {
                                    log::warn!("[CORE] MAX TURN refresh failed: {error}");
                                }
                            }
                        });
                    }
                    Err(error) => {
                        events.emit(Event::log(format!(
                            "[CORE] MAX TURN is not staged yet: {error}"
                        )));
                        env.remove(index);
                    }
                }
            }
            if let Some(index) = env.iter().position(|(key, _)| *key == "MRTT_DNS_TUNNEL_BIN") {
                let source = std::path::PathBuf::from(&env[index].1);
                match user.stage_helper(&source, "mdtt-client") {
                    Ok(staged) => env[index].1 = staged.to_string_lossy().into_owned(),
                    Err(error) => {
                        events.emit(Event::log(format!(
                            "[CORE] MDTT tunnel is unavailable: {error}"
                        )));
                        env.remove(index);
                    }
                }
            }
        }

        if let Some(path) = wb_session {
            #[cfg(target_os = "linux")]
            let staged;
            #[cfg(target_os = "linux")]
            let path = if let Some(user) = &user {
                staged = user.stage_wb_session(path)?;
                staged.as_path()
            } else {
                path
            };
            env.push(("TOTS_WB_CHAT_SESSION_FILE", path.to_string_lossy().into_owned()));
        }
        cmd.envs(env).stdin(stdin)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        tokio::fs::write(log_file, b"").await?;
        let mut child = cmd.spawn()?;
        let mut log_tasks = Vec::new();
        let pid = child.id();

        events.emit(Event::log(format!("[CORE] spawned pid={:?}", pid)));

        // --- stdout reader ---
        if let Some(stdout) = child.stdout.take() {
            let log_path = log_file.to_path_buf();
            let events_out = events.clone();
            log_tasks.push(tokio::spawn(async move {
                let mut reader = BufReader::new(stdout).lines();
                let mut file = tokio::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&log_path)
                    .await
                    .ok();

                while let Ok(Some(line)) = reader.next_line().await {
                    if let Some(f) = file.as_mut() {
                        let _ = f.write_all(format!("{line}\n").as_bytes()).await;
                        let _ = f.flush().await;
                    }
                    events_out.emit(Event::log(format!("[CORE] {}", line)));
                }
            }));
        }

        // --- stderr reader ---
        if let Some(stderr) = child.stderr.take() {
            let log_path = log_file.to_path_buf();
            let events_err = events.clone();
            log_tasks.push(tokio::spawn(async move {
                let mut reader = BufReader::new(stderr).lines();
                let mut file = tokio::fs::OpenOptions::new()
                    .create(true)
                    .append(true)
                    .open(&log_path)
                    .await
                    .ok();

                while let Ok(Some(line)) = reader.next_line().await {
                    if let Some(f) = file.as_mut() {
                        let _ = f.write_all(format!("{line}\n").as_bytes()).await;
                        let _ = f.flush().await;
                    }
                    events_err.emit(Event::log(format!("[CORE] {}", line)));
                }
            }));
        }

        Ok(Self { child, log_tasks, graceful_stdin_close: false, #[cfg(target_os = "linux")] user })
    }

    pub async fn kill(&mut self) -> Result<()> {
        let exited = if self.graceful_stdin_close {
            drop(self.child.stdin.take());
            tokio::time::timeout(std::time::Duration::from_secs(6), self.child.wait())
                .await.is_ok_and(|result| result.is_ok())
        } else {
            false
        };
        let result = if exited { Ok(()) } else { self.child.kill().await };
        for task in self.log_tasks.drain(..) { task.abort(); let _ = task.await; }
        result?;
        Ok(())
    }
}

/// Собирает аргументы для запуска ядра. Делегируем в protocol.rs,
/// чтобы не дублировать логику.
pub fn build_args(
    config: &crate::config::ConfigItem,
    settings: &crate::settings::Settings,
    listen_port: u16,
) -> Result<Vec<String>> {
    crate::protocol::build_args(config, settings, listen_port)
}

/// Путь к unix-сокету, через который ядро MRTT получает дескриптор TUN.
pub fn mrtt_tun_socket() -> std::path::PathBuf {
    crate::protocol::mrtt_tun_socket()
}

/// Каталог этого сокета: его LaLune создаёт под root и передаёт ядру.
pub fn mrtt_tun_socket_dir() -> std::path::PathBuf {
    crate::protocol::mrtt_tun_socket_dir()
}

#[cfg(all(test, target_os = "windows"))]
mod windows_lifecycle_tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn core_spawn_reads_both_logs_and_kills_child_without_network() {
        let log_file = std::env::temp_dir().join(format!("lalune-core-test-{}.log", uuid::Uuid::new_v4()));
        let executable = std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap())
            .join("System32/WindowsPowerShell/v1.0/powershell.exe");
        let args = vec![
            "-NoProfile".into(), "-NonInteractive".into(), "-Command".into(),
            "[Console]::Out.WriteLine('CORE-STDOUT-READY'); [Console]::Error.WriteLine('CORE-STDERR-READY'); Start-Sleep -Seconds 30".into(),
        ];
        let mut core = CoreProcess::spawn(
            &executable, &args, &log_file, EventBus::new(64), true, Stdio::null(), Vec::new(), None,
        )
            .await.unwrap();
        let ready = tokio::time::timeout(Duration::from_secs(10), async {
            loop {
                let contents = tokio::fs::read_to_string(&log_file).await.unwrap_or_default();
                if contents.contains("CORE-STDOUT-READY") && contents.contains("CORE-STDERR-READY") { break; }
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }).await;
        let was_running = matches!(core.child.try_wait(), Ok(None));
        tokio::time::timeout(Duration::from_secs(3), core.kill()).await.unwrap().unwrap();
        tokio::fs::remove_file(log_file).await.unwrap();

        assert!(ready.is_ok(), "stdout and stderr must both reach the log file");
        assert!(was_running);
        assert!(core.child.try_wait().unwrap().is_some());
    }
}
