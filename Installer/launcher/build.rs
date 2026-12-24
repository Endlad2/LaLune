// SPDX-License-Identifier: Apache-2.0
//
// build.rs — скачивает все ресурсы в OUT_DIR перед сборкой launcher'а.
//
// wintun.zip — три источника с fallback.

use anyhow::{anyhow, bail, Context, Result};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use sha2::{Digest, Sha256};

const URL_LALUNE_ZIP: &str =
    "https://github.com/Endlad2/LaLune/releases/latest/download/LaLune-Windows.zip";
const URL_BACKEND_ZIP: &str =
    "https://github.com/Endlad2/LaLune/releases/latest/download/Backend-Windows.zip";
const URL_ICON: &str =
    "https://raw.githubusercontent.com/Endlad2/LaLune/refs/heads/main/icon.ico";

const WINTUN_SOURCES: &[&str] = &[
    "https://raw.githubusercontent.com/Endlad2/Endlad2.github.io/refs/heads/main/wintun.zip",
    "https://endlad2.github.io/wintun.zip",
    "https://www.wintun.net/builds/wintun-0.14.1.zip",
];

const MIN_PLAUSIBLE_ZIP_BYTES: u64 = 32 * 1024;

fn out_dir() -> PathBuf {
    PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR not set"))
}

fn looks_like_zip(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && bytes[0] == 0x50 && bytes[1] == 0x4B
        && bytes[2] == 0x03 && bytes[3] == 0x04
}

fn download(client: &reqwest::blocking::Client, url: &str, dest: &Path) -> Result<()> {
    if dest.exists() && dest.metadata().map(|m| m.len() > 0).unwrap_or(false) {
        println!("cargo:warning=already present: {}", dest.display());
        return Ok(());
    }
    println!("cargo:warning=downloading: {}", url);
    let mut resp = client.get(url).send().with_context(|| format!("GET {url}"))?;
    let status = resp.status();
    if !status.is_success() {
        bail!("{url}: HTTP {status}");
    }
    if let Some(parent) = dest.parent() { fs::create_dir_all(parent).ok(); }
    let tmp = dest.with_extension("part");
    let mut f = fs::File::create(&tmp)?;
    std::io::copy(&mut resp, &mut f)?;
    f.flush()?;
    drop(f);
    fs::rename(&tmp, dest)?;
    let size = fs::metadata(dest).map(|m| m.len()).unwrap_or(0);
    println!("cargo:warning=downloaded {size} bytes");
    Ok(())
}

fn sha256_hex(path: &Path) -> Result<String> {
    Ok(format!("{:x}", Sha256::digest(fs::read(path)?)))
}

fn load_release(path: &str) -> Result<serde_json::Value> {
    let manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(path);
    println!("cargo:rerun-if-changed={}", manifest.display());
    Ok(serde_json::from_str(&fs::read_to_string(manifest)?)?)
}

fn download_pinned(
    client: &reqwest::blocking::Client,
    release: &serde_json::Value,
    asset: &str,
    dest: &Path,
) -> Result<()> {
    let info = release["assets"]
        .get(asset)
        .with_context(|| format!("missing pinned core asset {asset}"))?;
    let sha = info["sha256"].as_str().context("missing pinned SHA-256")?;
    let size = info["size"].as_u64().context("missing pinned size")?;
    if dest.is_file() && fs::metadata(dest)?.len() == size && sha256_hex(dest)? == sha {
        return Ok(());
    }
    if dest.exists() {
        fs::remove_file(dest)?;
    }
    let repository = release["repository"].as_str().context("missing core repository")?;
    let tag = release["tag"].as_str().context("missing core tag")?;
    let url = format!("https://github.com/{repository}/releases/download/{tag}/{asset}");
    download(client, &url, dest)?;
    if fs::metadata(dest)?.len() != size || sha256_hex(dest)? != sha {
        let _ = fs::remove_file(dest);
        bail!("{asset}: SHA-256 or size mismatch");
    }
    Ok(())
}

fn try_fetch_wintun(client: &reqwest::blocking::Client, url: &str) -> Option<Vec<u8>> {
    println!("cargo:warning=wintun: trying {}", url);
    let resp = client.get(url).send().ok()?;
    if !resp.status().is_success() { return None; }
    let bytes = resp.bytes().ok()?.to_vec();
    if (bytes.len() as u64) < MIN_PLAUSIBLE_ZIP_BYTES { return None; }
    if !looks_like_zip(&bytes) { return None; }
    println!("cargo:warning=wintun: {} → OK ({} bytes)", url, bytes.len());
    Some(bytes)
}

fn load_wintun_zip(client: &reqwest::blocking::Client) -> Result<Vec<u8>> {
    for url in WINTUN_SOURCES {
        if let Some(bytes) = try_fetch_wintun(client, url) { return Ok(bytes); }
    }
    bail!("Не удалось скачать wintun.zip ни из одного источника");
}

fn extract_wintun_dll(zip_bytes: Vec<u8>, out: &Path) -> Result<()> {
    let dll_dest = out.join("wintun.dll");
    if dll_dest.exists() { return Ok(()); }
    let reader = std::io::Cursor::new(zip_bytes);
    let mut archive = zip::ZipArchive::new(reader)?;

    let mut found_idx = None;
    for i in 0..archive.len() {
        let name = archive.by_index(i)?.name().replace('\\', "/");
        if name.ends_with("amd64/wintun.dll") { found_idx = Some(i); break; }
    }
    if found_idx.is_none() {
        for i in 0..archive.len() {
            let name = archive.by_index(i)?.name().replace('\\', "/");
            if name.ends_with("wintun.dll") { found_idx = Some(i); break; }
        }
    }

    let idx = found_idx.ok_or_else(|| anyhow!("wintun.dll не найден в архиве"))?;
    let mut entry = archive.by_index(idx)?;
    let mut out_file = fs::File::create(&dll_dest)?;
    let copied = std::io::copy(&mut entry, &mut out_file)?;
    if copied < 100_000 { bail!("Извлечённый wintun.dll подозрительно мал"); }
    println!("cargo:warning=extracted: {}", dll_dest.display());
    Ok(())
}

fn extract_tots_client(zip_path: &Path, out: &Path) -> Result<()> {
    let reader = fs::File::open(zip_path)?;
    let mut archive = zip::ZipArchive::new(reader)?;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i)?;
        let name = entry.name().replace('\\', "/");
        if name.ends_with("tots-client.exe") {
            let mut dest = fs::File::create(out.join("tots-client.exe"))?;
            std::io::copy(&mut entry, &mut dest)?;
            return Ok(());
        }
    }
    bail!("tots-client.exe не найден в ToTS archive")
}

fn main() -> Result<()> {
    let out = out_dir();
    fs::create_dir_all(&out).ok();
    println!("cargo:rerun-if-changed=build.rs");
    let frontend_zip = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("Frontend.zip");
    println!("cargo:rerun-if-changed={}", frontend_zip.display());

    let client = reqwest::blocking::Client::builder()
        .user_agent("LaLune-Installer-Build/0.6")
        .timeout(std::time::Duration::from_secs(300))
        .build()?;

    let embedded_frontend = out.join("LaLune-Windows.zip");
    if frontend_zip.is_file() {
        println!("cargo:warning=using local Frontend.zip: {}", frontend_zip.display());
        fs::copy(&frontend_zip, &embedded_frontend)
            .with_context(|| format!("copy local Frontend.zip from {}", frontend_zip.display()))?;
    } else {
        println!("cargo:warning=Frontend.zip not found next to build.rs; downloading latest LaLune-Windows.zip");
        download(&client, URL_LALUNE_ZIP, &embedded_frontend)?;
    }
    // Локальный Backend-Windows.zip (его кладёт build.py) важнее скачивания: в новом репозитории
    // релиза ещё нет, и ссылка /releases/latest/download/ отвечает 404.
    let backend_zip = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("Backend-Windows.zip");
    println!("cargo:rerun-if-changed={}", backend_zip.display());
    if backend_zip.is_file() {
        println!("cargo:warning=using local Backend-Windows.zip: {}", backend_zip.display());
        fs::copy(&backend_zip, out.join("Backend-Windows.zip"))
            .with_context(|| format!("copy local Backend-Windows.zip from {}", backend_zip.display()))?;
    } else {
        download(&client, URL_BACKEND_ZIP, &out.join("Backend-Windows.zip"))?;
    }
    let csqtt_release = load_release("../../Core/csqtt-core/release.json")?;
    let csqtt219_release = load_release("../../Core/csqtt-core/release-2.1.9.json")?;
    let csqttr_release = load_release("../../Core/csqttr-core/release.json")?;
    let rovs_release = load_release("../../Core/RoVS/release.json")?;
    let tots_release = load_release("../../Core/ToTS/release.json")?;

    download_pinned(&client, &csqtt_release, "client-windows-x86_64.exe", &out.join("client-windows-x86_64.exe"))?;
    download_pinned(&client, &csqtt219_release, "client-windows-x86_64.exe", &out.join("csqtt-219.exe"))?;
    fs::write(out.join("LATEST.CSQTT-2.1.9"), csqtt219_release["tag"].as_str().unwrap_or(""))?;
    download_pinned(&client, &csqttr_release, "client-windows-x86_64.exe", &out.join("csqttr-windows-x86_64.exe"))?;
    fs::write(out.join("LATEST.CSQTTR"), csqttr_release["tag"].as_str().unwrap_or(""))?;
    let rovs = out.join("rovs-windows-x86_64.exe");
    download_pinned(&client, &rovs_release, "client-windows-x86_64.exe", &rovs)?;
    fs::write(out.join("LATEST.RoVS"), rovs_release["tag"].as_str().unwrap_or(""))?;
    fs::write(out.join("LATEST.Csqtt"), csqtt_release["tag"].as_str().unwrap_or(""))?;
    download(&client, URL_ICON, &out.join("icon.ico"))?;
    println!("cargo:rerun-if-env-changed=LALUNE_TOTS_CLIENT");
    println!("cargo:rerun-if-env-changed=TOTS_REVISION");
    if let Some(local) = std::env::var_os("LALUNE_TOTS_CLIENT") {
        println!("cargo:rerun-if-changed={}", PathBuf::from(&local).display());
        fs::copy(local, out.join("tots-client.exe"))?;
    } else {
        let tots_zip = out.join("tots-client-x86_64-pc-windows-msvc.zip");
        download_pinned(&client, &tots_release, "tots-client-x86_64-pc-windows-msvc.zip", &tots_zip)?;
        extract_tots_client(&tots_zip, &out)?;
    }
    fs::write(out.join("LATEST.ToTS"), tots_release["commit"].as_str().unwrap_or(""))?;

    let jorey_asset = "lalune-jorey-windows-x86_64.zip";
    let jorey_local = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(jorey_asset);
    let version_manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/Jorey/Cargo.toml");
    println!("cargo:rerun-if-changed={}", jorey_local.display());
    println!("cargo:rerun-if-changed={}", version_manifest.display());
    let jorey_marker = out.join("LATEST.Jorey");
    let jorey_zip = if jorey_local.is_file() {
        let manifest = fs::read_to_string(version_manifest)?;
        let version = manifest.lines().find_map(|line| {
            line.strip_prefix("version = \"")?.strip_suffix('"')
        }).context("missing Jorey package version")?;
        fs::write(&jorey_marker, version)?;
        jorey_local
    } else {
        const DOWNLOAD: &str = "https://github.com/Endlad2/LaLune/releases/latest/download";
        let archive = out.join(jorey_asset);
        download(&client, &format!("{DOWNLOAD}/{jorey_asset}"), &archive)?;
        download(&client, &format!("{DOWNLOAD}/LATEST.Jorey"), &jorey_marker)?;
        archive
    };
    let mut archive = zip::ZipArchive::new(fs::File::open(jorey_zip)?)?;
    let mut entry = archive.by_name("lalune-jorey.exe")?;
    let mut dest = fs::File::create(out.join("lalune-jorey.exe"))?;
    std::io::copy(&mut entry, &mut dest)?;

    let soar_asset = "lalune-soar-windows-x86_64.exe";
    let soar_local = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join(soar_asset);
    let soar_manifest = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Core/Soar/Cargo.toml");
    println!("cargo:rerun-if-changed={}", soar_local.display());
    println!("cargo:rerun-if-changed={}", soar_manifest.display());
    let soar_dest = out.join("lalune-soar.exe");
    let soar_marker = out.join("LATEST.Soar");
    if soar_local.is_file() {
        let manifest = fs::read_to_string(soar_manifest)?;
        let version = manifest.lines().find_map(|line| {
            line.strip_prefix("version = \"")?.strip_suffix('"')
        }).context("missing Soar package version")?;
        fs::copy(soar_local, &soar_dest)?;
        fs::write(soar_marker, version)?;
    } else {
        const DOWNLOAD: &str = "https://github.com/Endlad2/LaLune/releases/latest/download";
        download(&client, &format!("{DOWNLOAD}/{soar_asset}"), &soar_dest)?;
        download(&client, &format!("{DOWNLOAD}/LATEST.Soar"), &soar_marker)?;
    }

    let zip_bytes = load_wintun_zip(&client)?;
    extract_wintun_dll(zip_bytes, &out)?;

    println!("cargo:warning=LaLune installer: all resources ready");
    Ok(())
}
