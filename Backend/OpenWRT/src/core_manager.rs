// SPDX-License-Identifier: Apache-2.0
//
// Ядро CSQTT на OpenWRT.
//
// Fallback для dev-сборок без bundle: ~/.la-lune/csqtt-client-aarch64

use anyhow::{anyhow, Result};
use parking_lot::Mutex;
use regex::Regex;
use std::io;
use std::path::Path;
use std::process::Stdio;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncRead, AsyncWriteExt, BufReader};
use tokio::process::{Child, Command};

use crate::core_logs::{CoreLogs, CORE_PREFIX, MAX_LINE_BYTES};
use crate::events::{Event, EventBus};

pub const LATEST_URL: &str =
    "https://raw.githubusercontent.com/Endlad2/csqtt-core/refs/heads/main/LATEST";
pub const CORE_URL_TEMPLATE: &str =
    "https://github.com/Endlad2/csqtt-core/releases/download/{VER}/{FILE}";
pub const PROXY_URL: &str = "http://31.77.148.203:8855/?url=";
pub const USER_AGENT_BROWSER: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36";
pub const USER_AGENT_CURL: &str = "curl/7.68.0";

/// Фиксированное имя ядра на OpenWRT.
pub fn core_filename() -> &'static str {
    "csqtt-client-aarch64"
}

/// Имя ассета в GitHub Releases.
pub fn core_asset_name() -> &'static str {
    "client-linux-arm64"
}

/// Release-сборки ARM64 и ramips содержат одинаковый набор встроенных ядер.
pub fn supported_protocols() -> Vec<serde_json::Value> {
    use crate::bundled_cores::{available, Core};
    let bundled = available();
    // Показываем ядро, если оно реально есть в архиве (или на флеше); CSQTT
    // доступен всегда, потому что его можно скачать.
    Core::ALL
        .into_iter()
        .filter(|core| core.bundled() || *core == Core::Csqtt)
        .map(|core| serde_json::json!({
            "id": core.id(),
            "displayName": match core {
                Core::Wdtt => "WDTToR (WDTT)",
                _ => core.id(),
            },
            "repo": match core {
                Core::Csqttr => "Endlad2/csqttr-core",
                Core::Rovs => "Endlad2/RoVS",
                Core::Wdtt => "Endlad2/wdtt-rslib",
                _ => "Endlad2/csqtt-core",
            },
            "realtime": true,
            "description": match core {
                Core::Rovs => "Ядро RoVS: VK Calls и VK Workspace",
                Core::Wdtt => "WireGuard поверх TURN/DTLS, совместим с сервером WDTT",
                _ => "VK Calls, TURN и WRAP",
            },
            "coreAsset": if bundled { core.filename() } else { core_asset_name() },
            "bundled": bundled,
        })).collect()
}

pub async fn fetch_latest(client: &reqwest::Client, events: &EventBus) -> Option<String> {
    let urls = [
        LATEST_URL.to_string(),
        format!("{}{}", PROXY_URL, urlencode(LATEST_URL)),
        format!("{}{}", PROXY_URL, urlencode(LATEST_URL)),
    ];

    for (i, url) in urls.iter().enumerate() {
        let level = i + 1;
        let ua = if level == 3 { USER_AGENT_CURL } else { USER_AGENT_BROWSER };

        events.emit(Event::log(format!("[NET][LEVEL {}] LATEST: {}", level, truncate(url, 100))));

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
            continue;
        }

        events.emit(Event::log(format!("[NET][LEVEL {}] LATEST = {}", level, version)));
        return Some(version);
    }

    None
}

pub async fn download_core(
    client: &reqwest::Client,
    version: &str,
    dest: &Path,
    events: &EventBus,
) -> Result<()> {
    let file = core_asset_name();
    let base_url = CORE_URL_TEMPLATE.replace("{VER}", version).replace("{FILE}", file);

    let urls = [
        base_url.clone(),
        format!("{}{}", PROXY_URL, urlencode(&base_url)),
        format!("{}{}", PROXY_URL, urlencode(&base_url)),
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
        if bytes.len() < 1024 { continue; }

        let tmp = dest.with_extension("tmp");
        if let Some(parent) = tmp.parent() { tokio::fs::create_dir_all(parent).await.ok(); }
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

        events.emit(Event::log(format!("[DOWNLOAD][LEVEL {}] OK ({} bytes)", level, bytes.len())));
        return Ok(());
    }

    Err(anyhow!("failed to download core after 3 attempts"))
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

pub struct CoreProcess {
    pub child: Child,
    log_tasks: Vec<tokio::task::JoinHandle<()>>,
    readiness: Arc<Mutex<CoreReadiness>>,
    pub user: crate::linux_core::CoreUser,
}

#[derive(Default)]
pub struct CoreReadiness {
    params: Option<(String, String)>,
    active_ticks: u8,
    tots_tun_connected: bool,
    tots_workers: u32,
}

impl CoreReadiness {
    fn observe(&mut self, line: &str) {
        if line.contains("ToTS TUN connected") {
            self.tots_tun_connected = true;
        }
        if line.contains("ToTS status") {
            if let Some(workers) = line.split_whitespace().find_map(|field| {
                field.strip_prefix("workers=")?.parse::<u32>().ok()
            }) {
                self.tots_workers = workers;
            }
        }
        if let Some(params) = crate::vpn::parse_tunconf(line) {
            self.params = Some(params);
        }
        if let Some((active, _)) = crate::vpn::parse_stats(line) {
            self.active_ticks = if active > 0 {
                self.active_ticks.saturating_add(1)
            } else {
                0
            };
        }
    }

    pub fn tots_ready(&self) -> bool {
        self.tots_tun_connected && self.tots_workers > 0
    }

    pub fn ready_params(&self) -> Option<(String, String)> {
        if self.active_ticks < 3 {
            return None;
        }
        Some(self.params.clone().unwrap_or_else(|| {
            (crate::vpn::DEFAULT_TUN_IP.into(), crate::vpn::DEFAULT_DNS.into())
        }))
    }
}

#[derive(Clone)]
struct CoreOutput {
    logs: Arc<Mutex<CoreLogs>>,
    events: EventBus,
    readiness: Arc<Mutex<CoreReadiness>>,
    secrets: Option<Regex>,
}

impl CoreOutput {
    async fn capture(self, pipe: impl AsyncRead + Unpin) {
        let mut reader = BufReader::new(pipe);
        let mut bytes = Vec::new();
        loop {
            let line = match read_core_line(&mut reader, &mut bytes).await {
                Ok(Some(false)) => String::from_utf8_lossy(&bytes),
                Ok(Some(true)) => "[oversized output omitted]".into(),
                Ok(None) => break,
                Err(err) => {
                    log::warn!("cannot read core output: {err}");
                    break;
                }
            };
            self.readiness.lock().observe(&line);
            let line = line.trim_end_matches('\r');
            let line = match &self.secrets {
                Some(secrets) => secrets.replace_all(line, "[redacted]"),
                None => line.into(),
            };
            let line = format!("{CORE_PREFIX}{}", hide_control_payloads(&line));
            self.logs.lock().record(line.clone());
            self.events.emit(Event::log(line));
        }
    }
}

fn hide_control_payloads(line: &str) -> &str {
    if line.contains("CAPTCHA_SOLVE|") {
        "[CAPTCHA] Ядро запросило решение капчи"
    } else if line.contains("Запрос (хеш:") {
        "[VK] Запрос по хешу звонка"
    } else {
        line
    }
}

fn core_secrets<'a>(args: &'a [String], extra: impl IntoIterator<Item = &'a str>) -> Result<Option<Regex>> {
    let mut secrets: Vec<_> = extra.into_iter().collect();
    for pair in args.windows(2) {
        match pair[0].as_str() {
            "--password" | "--token" => secrets.push(pair[1].as_str()),
            "--vk" => secrets.extend(pair[1].split(',')),
            _ => {}
        }
    }
    secrets.retain(|secret| !secret.is_empty() && secret.len() <= MAX_LINE_BYTES);
    if secrets.is_empty() {
        return Ok(None);
    }
    secrets.sort_unstable_by_key(|secret| std::cmp::Reverse(secret.len()));
    let pattern = secrets.into_iter().map(regex::escape).collect::<Vec<_>>().join("|");
    Regex::new(&pattern)
        .map(Some)
        .map_err(|_| anyhow!("cannot prepare core log redaction"))
}

async fn read_core_line(
    reader: &mut (impl tokio::io::AsyncBufRead + Unpin),
    output: &mut Vec<u8>,
) -> io::Result<Option<bool>> {
    output.clear();
    let mut oversized = false;
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return Ok((oversized || !output.is_empty()).then_some(oversized));
        }
        let newline = available.iter().position(|&b| b == b'\n');
        let end = newline.unwrap_or(available.len());
        oversized |= output.len() + end > MAX_LINE_BYTES - CORE_PREFIX.len();
        if !oversized {
            output.extend_from_slice(&available[..end]);
        }
        reader.consume(end + usize::from(newline.is_some()));
        if newline.is_some() {
            return Ok(Some(oversized));
        }
    }
}

impl CoreProcess {
    pub async fn spawn(
        core_path: &Path,
        args: &[String],
        logs: Arc<Mutex<CoreLogs>>,
        events: EventBus,
        password_env: Option<&str>,
        vk_token: Option<&str>,
        tun_fd: Option<std::os::fd::OwnedFd>,
        wb_session: Option<&Path>,
    ) -> Result<Self> {
        let bootstrap = vk_token.map(vk_bootstrap);
        let secrets = core_secrets(args, password_env.into_iter().chain(vk_token)
            .chain(bootstrap.as_deref().map(str::trim_end)))?;
        let user = crate::linux_core::CoreUser::prepare(core_path)?;
        let mut cmd = Command::new(user.executable());
        user.configure(&mut cmd, args)?;
        if let Some(path) = wb_session {
            cmd.env("TOTS_WB_CHAT_SESSION_FILE", user.stage_wb_session(path)?);
        }
        if let Some(password) = password_env {
            cmd.env("CSQTT_PASSWORD", password);
        }
        let stdin = match (&bootstrap, tun_fd) {
            (Some(_), _) => Stdio::piped(),
            (None, Some(fd)) => Stdio::from(fd),
            (None, None) => Stdio::null(),
        };
        cmd.stdin(stdin)
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let mut child = cmd.spawn()?;
        if let Some(line) = bootstrap {
            let stdin = child.stdin.as_mut().ok_or_else(|| anyhow!("Нет stdin ядра"))?;
            tokio::time::timeout(std::time::Duration::from_secs(5), stdin.write_all(line.as_bytes()))
                .await??;
            // Newer cores cancel AutoVK when the control pipe is closed.
        }
        let mut log_tasks = Vec::new();
        let readiness = Arc::new(Mutex::new(CoreReadiness::default()));
        let output = CoreOutput { logs, events, readiness: readiness.clone(), secrets };

        let line = format!("{CORE_PREFIX}spawned pid={:?}", child.id());
        output.logs.lock().record(line.clone());
        output.events.emit(Event::log(line));

        if let Some(stdout) = child.stdout.take() {
            log_tasks.push(tokio::spawn(output.clone().capture(stdout)));
        }

        if let Some(stderr) = child.stderr.take() {
            log_tasks.push(tokio::spawn(output.capture(stderr)));
        }

        Ok(Self { child, log_tasks, readiness, user })
    }

    pub fn readiness(&self) -> Arc<Mutex<CoreReadiness>> {
        self.readiness.clone()
    }

    pub async fn kill(&mut self) -> Result<()> {
        let result = self.child.kill().await;
        for task in self.log_tasks.drain(..) { task.abort(); let _ = task.await; }
        result?;
        Ok(())
    }
}

fn vk_bootstrap(token: &str) -> String {
    use base64::Engine;
    let json = serde_json::json!({"token": token});
    format!("VK_JS_BOOTSTRAP:{}\n", base64::engine::general_purpose::STANDARD.encode(json.to_string()))
}

pub fn effective_workers(settings: &crate::settings::Settings) -> i32 {
    select_workers(settings, || {
        let meminfo = std::fs::read_to_string("/proc/meminfo").ok()?;
        available_memory_kib(&meminfo)
    })
}

fn available_memory_kib(meminfo: &str) -> Option<u64> {
    let line = meminfo.lines().find_map(|line| line.strip_prefix("MemAvailable:"))?;
    let mut fields = line.split_whitespace();
    let value = fields.next()?.parse().ok()?;
    // Linux labels these KiB values as kB.
    (fields.next() == Some("kB")).then_some(value)
}

fn select_workers(
    settings: &crate::settings::Settings,
    available_kib: impl FnOnce() -> Option<u64>,
) -> i32 {
    use crate::settings::{MAX_WORKERS, MIN_WORKERS};
    if !settings.auto_workers {
        return settings.workers.clamp(MIN_WORKERS, MAX_WORKERS);
    }
    let Some(kib) = available_kib() else {
        log::warn!("[CORE] не удалось определить доступную ОЗУ: используем {MIN_WORKERS} воркер");
        return MIN_WORKERS;
    };
    // Keep the fractional part for the strict >100 and >49 comparisons: KiB / 1024 / 1.9.
    workers_for_estimate(kib.saturating_mul(10))
}

const ESTIMATE_DIVISOR: u64 = 1024 * 19;

fn workers_for_estimate(scaled: u64) -> i32 {
    if scaled > 100 * ESTIMATE_DIVISOR {
        100
    } else if scaled >= 70 * ESTIMATE_DIVISOR {
        70
    } else if scaled > 49 * ESTIMATE_DIVISOR {
        50
    } else {
        let estimate = (scaled / ESTIMATE_DIVISOR) as i32;
        ((estimate - 5).div_euclid(10) * 10).max(crate::settings::MIN_WORKERS)
    }
}

/// Сборка аргументов ядра CSQTT для OpenWRT.
pub fn build_args(
    config: &crate::config::ConfigItem,
    settings: &crate::settings::Settings,
    listen_port: u16,
    workers: i32,
) -> Vec<String> {
    use crate::bundled_cores::{available, Core};
    let kind = Core::parse(&config.protocol).unwrap_or(Core::Csqtt);

    // ToTS и WDTToR — самостоятельные ядра со своим набором флагов.
    if kind == Core::Tots {
        return build_tots_args(config, settings);
    }
    if kind == Core::Wdtt {
        return build_wdtt_args(config, settings);
    }
    // Fallback: если в конфиге хешей нет — берём из settings.vk_hashes.
    let source_hashes = if config.hashes.trim().is_empty() {
        settings.vk_hashes.as_str()
    } else {
        config.hashes.as_str()
    };

    let normalized = source_hashes.replace([' ', '\t', '\n', '\r'], ",");
    let clean: Vec<String> = normalized
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .take(6)
        .collect();
    let hashes = if clean.is_empty() { String::new() } else { clean.join(",") };

    let auth_mode = if settings.auth_mode.is_empty() {
        "manual".to_string()
    } else {
        settings.auth_mode.clone()
    };
    let is_auto_vk = auth_mode == "autoVk";
    // RoVS — единственное ядро с выбором провайдера кредов: VK Teams guest
    // flow (vk_workspace) не использует VK-хеши и VK-токен.
    let is_rovs = kind == Core::Rovs;
    let is_workspace = is_rovs && auth_mode == "vkWorkspace";

    let hash_mode = if is_auto_vk { "auto_js" } else { "manual" };
    let vk_auth_mode = if is_workspace {
        "workspace"
    } else if is_auto_vk {
        "auto_js"
    } else if settings.vk_auth_mode.is_empty() {
        "vkcalls"
    } else {
        settings.vk_auth_mode.as_str()
    };

    let mut args: Vec<String> = vec![
        "--peer".into(), config.peer.clone(),
        "--vk-hash-mode".into(), hash_mode.into(),
        "--vk-auth-mode".into(), vk_auth_mode.into(),
        "--listen".into(), format!("127.0.0.1:{}", listen_port),
        "-n".into(), workers.to_string(),
        "--obfs".into(), settings.obfs.clone(),
        "--fingerprint".into(), settings.fingerprint.clone(),
        "--client-ids".into(), settings.client_ids.clone(),
        "--captcha-mode".into(), settings.captcha_mode.clone(),
        "--turn-transport".into(), settings.turn_transport.clone(),
    ];

    if is_rovs {
        args.push("--provider".into());
        args.push(if is_workspace { "vk_workspace" } else { "vk_calls" }.into());
    }

    if !kind.password_env() {
        args.push("--password".into());
        args.push(config.password.clone());
    }

    if !is_auto_vk && !is_workspace {
        args.push("--vk".into());
        args.push(hashes);
    }

    if kind == Core::Legacy
        && !settings.device_id.trim().is_empty()
    {
        args.push("--device-id".into());
        args.push(settings.device_id.trim().into());
    }

    if !settings.turn_host.is_empty() {
        args.push("--turn".into());
        args.push(settings.turn_host.clone());
    }
    if !settings.turn_port.is_empty() {
        args.push("--port".into());
        args.push(settings.turn_port.clone());
    }
    if settings.allow_hash_redistribution && (kind == Core::Legacy || (!available() && kind == Core::Csqtt)) {
        args.push("--allow-hash-redistribution".into());
    }
    args
}

/// Аргументы ядра WDTToR для OpenWRT.
///
/// На роутере есть root, поэтому TUN создаёт само ядро (без --no-tun и без
/// пакетного режима). Пароль передаётся флагом, хеши — либо из конфига
/// (ручной режим), либо из settings.vk_hashes (АвтоAPI).
fn build_wdtt_args(
    config: &crate::config::ConfigItem,
    settings: &crate::settings::Settings,
) -> Vec<String> {
    let mut workers = settings.wdtt_workers.clamp(9, 108);
    workers = (workers / 9) * 9;
    if workers < 9 {
        workers = 9;
    }

    let source_hashes = if config.hashes.trim().is_empty() {
        settings.vk_hashes.as_str()
    } else {
        config.hashes.as_str()
    };
    let normalized = source_hashes.replace([' ', '\t', '\n', '\r'], ",");
    let hashes: Vec<String> = normalized
        .split(',')
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let obfs = if settings.wdtt_obfs == "video" {
        "video"
    } else {
        "audio"
    };
    let vk_auth_mode = if settings.vk_auth_mode == "legacy" {
        "legacy"
    } else {
        "vkcalls"
    };

    let mut args: Vec<String> = vec![
        "--peer".into(),
        config.peer.clone(),
        "--password".into(),
        config.password.clone(),
        "--workers".into(),
        workers.to_string(),
        "--obfs".into(),
        obfs.into(),
        "--vk-auth-mode".into(),
        vk_auth_mode.into(),
        "--listen".into(),
        format!("127.0.0.1:{}", settings.wdtt_local_port),
        "--events".into(),
        "--log-level".into(),
        "info".into(),
    ];
    if !hashes.is_empty() {
        args.push("--vk".into());
        args.push(hashes.join(","));
    }
    if !settings.wdtt_device_id.trim().is_empty() {
        args.push("--device-id".into());
        args.push(settings.wdtt_device_id.trim().into());
    }
    args
}

/// Аргументы ядра ToTS для OpenWRT.
///
/// Ядро получает те же флаги, что и на десктопе: разобранный `tots://` URI
/// раскладывается на явные параметры, а `provider_data` собирается из конфига
/// с учётом включённых провайдеров и ручных данных.
fn build_tots_args(
    config: &crate::config::ConfigItem,
    settings: &crate::settings::Settings,
) -> Vec<String> {
    let parsed = match crate::tots::parse_uri(&config.raw_link) {
        Ok(parsed) => parsed,
        Err(error) => {
            log::error!("[ToTS] не удалось разобрать ссылку: {error:#}");
            return Vec::new();
        }
    };

    let mut provider_data = parsed.provider_data.clone();
    for (name, enabled) in [
        ("vk", settings.tots_vk_enabled),
        ("jazz", settings.tots_jazz_enabled),
        ("ya-docs", settings.tots_ya_docs_enabled),
        ("mail-docs", settings.tots_mail_docs_enabled),
        ("cups", settings.tots_cups_enabled),
        ("wb-chat", settings.tots_wb_chat_enabled),
        ("max", settings.tots_max_enabled),
    ] {
        if !enabled {
            provider_data.remove(name);
        }
    }

    let workspace_link = settings.tots_vk_workspace_call_link.trim();
    if !workspace_link.is_empty() {
        let data = provider_data.entry("vk-workspace".to_owned())
            .or_insert_with(|| serde_json::json!({}));
        if let Some(data) = data.as_object_mut() {
            data.insert("call_links".into(), serde_json::json!([workspace_link]));
        }
    }

    if settings.tots_vk_enabled && !settings.tots_vk_call_links.trim().is_empty() {
        let links = crate::tots::vk_call_links(&settings.tots_vk_call_links);
        if !links.is_empty() {
            let mut vk = provider_data
                .get("vk")
                .and_then(serde_json::Value::as_object)
                .cloned()
                .unwrap_or_default();
            vk.insert("vk_call_links".into(), serde_json::json!(links));
            provider_data.insert("vk".into(), serde_json::Value::Object(vk));
        }
    }

    for (name, raw, enabled) in [
        ("jazz", settings.tots_jazz_data.as_str(), settings.tots_jazz_enabled),
        ("ya-docs", settings.tots_ya_docs_data.as_str(), settings.tots_ya_docs_enabled),
        ("mail-docs", settings.tots_mail_docs_data.as_str(), settings.tots_mail_docs_enabled),
        ("cups", settings.tots_cups_data.as_str(), settings.tots_cups_enabled),
    ] {
        if enabled {
            if let Some(value) = crate::tots::parse_json_object(raw) {
                provider_data.insert(name.into(), value);
            }
        }
    }

    if settings.tots_max_enabled {
        // Ядру нужна только группа: сессия MAX остаётся в браузере клиента,
        // поэтому токен на роутер не попадает.
        let path = crate::state::app_dir()
            .unwrap_or_else(|_| std::path::PathBuf::from("."))
            .join("max-binding.json");
        let group = std::fs::read(&path)
            .ok()
            .and_then(|raw| serde_json::from_slice::<serde_json::Value>(&raw).ok())
            .and_then(|value| crate::tots::max_group_id(&value));
        match group {
            Some(group) => {
                // Ядру нужна только группа: сессия MAX остаётся в браузере.
                provider_data.insert("max".into(), serde_json::json!({"group_id": group}));
            }
            None => {
                log::error!(
                    "[ToTS][MAX] привязка не найдена: сохраните max-binding.json в каталог данных LaLune"
                );
                provider_data.remove("max");
            }
        }
    }

    if settings.tots_jazz_enabled {
        if let Some(jazz) = provider_data.get_mut("jazz") {
            if let Some(object) = jazz.as_object_mut() {
                if !settings.tots_jazz_room_name.trim().is_empty() {
                    object.insert(
                        "name".into(),
                        serde_json::Value::String(settings.tots_jazz_room_name.trim().into()),
                    );
                }
            }
        }
    }

    let workers = settings.tots_workers.clamp(1, 256) as usize;
    let provider = if !workspace_link.is_empty() && provider_data.contains_key("vk-workspace") {
        "vk-workspace".to_string()
    } else if provider_data.contains_key(&parsed.provider) {
        parsed.provider.clone()
    } else {
        ["vk", "jazz", "ya-docs", "mail-docs", "cups", "telemost", "wb-chat", "max", "vk-workspace"]
            .into_iter()
            .find(|name| provider_data.contains_key(*name))
            .unwrap_or("vk")
            .to_string()
    };

    let percentages = if provider == "vk-workspace" {
        Some(serde_json::json!({"vk-workspace": 100}))
    } else {
        crate::tots::normalize_percentages(&[
            ("telemost", true, if provider == "telemost" { 100 } else { 0 }, provider_data.contains_key("telemost")),
            ("vk", settings.tots_vk_enabled, settings.tots_vk_percent, provider_data.contains_key("vk")),
            ("jazz", settings.tots_jazz_enabled, settings.tots_jazz_percent, provider_data.contains_key("jazz")),
            ("ya-docs", settings.tots_ya_docs_enabled, settings.tots_ya_docs_percent, provider_data.contains_key("ya-docs")),
            ("mail-docs", settings.tots_mail_docs_enabled, settings.tots_mail_docs_percent, provider_data.contains_key("mail-docs")),
            ("wb-chat", settings.tots_wb_chat_enabled, settings.tots_wb_chat_percent, provider_data.contains_key("wb-chat")),
            ("max", settings.tots_max_enabled, settings.tots_max_percent, provider_data.contains_key("max")),
            ("cups", settings.tots_cups_enabled, settings.tots_cups_percent, provider_data.contains_key("cups")),
            ("vk-workspace", true, 0, provider_data.contains_key("vk-workspace")),
        ])
    };

    let mut args: Vec<String> = vec![
        "--peer".into(), parsed.peer,
        "--webrtc-port".into(), parsed.webrtc_port.to_string(),
        "--turn-port".into(), parsed.turn_port.to_string(),
        "--password".into(), parsed.password,
        "--device-id".into(), parsed.device_id,
        "--provider".into(), provider,
        "--provider-data".into(), serde_json::Value::Object(provider_data).to_string(),
        "--n".into(), workers.to_string(),
        "--mtu".into(), settings.tots_mtu.clamp(576, 1400).to_string(),
        "--tun-name".into(), crate::vpn::TUN_NAME.into(),
        "--tun-fd".into(), "0".into(),
    ];
    if let Some(pct) = percentages {
        args.push("--workers_percent".into());
        args.push(pct.to_string());
    }
    if settings.tots_relay_only {
        args.push("--relay-only".into());
    }
    args
}

#[cfg(test)]
mod log_tests {
    use super::*;

    #[test]
    fn redacts_exact_core_secrets_in_one_pass() {
        let args = ["--password", "secret.key", "--vk", "r,another", "--token", "token-value"]
            .map(str::to_owned);
        let pattern = core_secrets(&args, []).unwrap().unwrap();
        assert_eq!(
            pattern.replace_all("secret.key token-value another", "[redacted]"),
            "[redacted] [redacted] [redacted]"
        );
    }

    #[test]
    fn telemost_profile_import_passes_provider_and_waits_for_a_worker() {
        use base64::Engine as _;
        use crate::bundled_cores::Core;
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "telemost",
            "provider_data": {"telemost": {"join_link": "https://telemost.yandex.com/j/123"}}
        });
        let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(data.to_string());
        let (link, core) = crate::config::normalize_for_core(
            &format!(r"ToTS: tots\://{encoded}"), Core::Csqtt,
        );
        assert_eq!(core, Core::Tots);
        let config = crate::config::parse_for_core(&link, core).unwrap();
        let args = build_tots_args(&config, &crate::settings::Settings::default());
        assert_eq!(config.peer, "203.0.113.1");
        assert!(args.windows(2).any(|p| p == ["--provider", "telemost"]));
        assert!(args.windows(2).any(|p| p == ["--workers_percent", r#"{"telemost":100}"#]));
        assert!(args.windows(2).any(|p| p == ["--tun-fd", "0"]));

        let mut readiness = CoreReadiness::default();
        readiness.observe("ToTS TUN connected without changing system default routes workers=0");
        assert!(!readiness.tots_ready());
        readiness.observe("ToTS status tun_tx_mb=0.0 workers=1 workers_telemost=1");
        assert!(readiness.tots_ready());
    }

    #[test]
    fn readiness_uses_only_this_process_and_consecutive_ticks() {
        let mut previous = CoreReadiness::default();
        previous.observe("TUNCONF:10.1.0.2:1.1.1.1");
        for _ in 0..3 {
            previous.observe("Активных: 1");
        }
        assert_eq!(previous.ready_params(), Some(("10.1.0.2".into(), "1.1.1.1".into())));

        let mut current = CoreReadiness::default();
        assert!(current.ready_params().is_none());
        current.observe("Активных: 1");
        current.observe("Активных: 1");
        current.observe("Активных: 0");
        current.observe("Активных: 1");
        current.observe("Активных: 1");
        assert!(current.ready_params().is_none());
        current.observe("Активных: 1");
        assert_eq!(
            current.ready_params(),
            Some((crate::vpn::DEFAULT_TUN_IP.into(), crate::vpn::DEFAULT_DNS.into()))
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_workers_follow_available_memory_tiers() {
        let settings = crate::settings::Settings { auto_workers: true, ..Default::default() };
        assert_eq!(workers_for_estimate(49 * ESTIMATE_DIVISOR), 40);
        for (kib, expected) in [
            (0, 1),
            (20 * 1024, 1),
            (29_184, 10), // estimate = 15
            (68_095, 20), // just below 35
            (68_096, 30),
            (87_552, 40), // estimate = 45
            (95_334, 40), // just below 49
            (95_335, 50), // just above 49
            (97_279, 50),
            (95 * 1024, 50), // estimate = 50
            (136_191, 50),
            (133 * 1024, 70), // estimate = 70
            (190 * 1024, 70), // estimate = 100
            (190 * 1024 + 1, 100),
            (u64::MAX, 100),
        ] {
            assert_eq!(select_workers(&settings, || Some(kib)), expected, "{kib} KiB");
        }
        assert_eq!(select_workers(&settings, || None), crate::settings::MIN_WORKERS);
    }

    #[test]
    fn manual_workers_bypass_ram_detection_and_reach_the_core() {
        let settings = crate::settings::Settings { workers: 95, ..Default::default() };
        let workers = select_workers(&settings, || panic!("manual mode must not read memory"));
        assert_eq!(workers, 95);
        let args = build_args(&crate::config::ConfigItem::default(), &settings, 52230, workers);
        assert!(args.windows(2).any(|pair| pair[0] == "-n" && pair[1] == "95"));
    }

    #[test]
    fn meminfo_uses_available_kib_not_total_or_free_memory() {
        assert_eq!(available_memory_kib("MemTotal: 262144 kB\nMemFree: 12000 kB\nMemAvailable: 97280 kB\n"), Some(97280));
        assert_eq!(available_memory_kib("MemTotal: 262144 kB\nMemFree: 12000 kB\n"), None);
        assert_eq!(available_memory_kib("MemAvailable: invalid kB\n"), None);
    }

    #[test]
    fn captcha_bootstrap_and_partial_hash_do_not_reach_history() {
        assert_eq!(hide_control_payloads("CAPTCHA_SOLVE|rjs|https://example.test|credential"),
            "[CAPTCHA] Ядро запросило решение капчи");
        assert_eq!(hide_control_payloads("[VK] Запрос (хеш: prefix123...)"),
            "[VK] Запрос по хешу звонка");
        assert_eq!(hide_control_payloads("regular core output"), "regular core output");
    }

    #[test]
    fn csqttr_uses_environment_password_and_only_supported_cli_flags() {
        let config = crate::config::ConfigItem {
            protocol: "CSQTTR".into(),
            password: "fixture-password".into(),
            ..Default::default()
        };
        let settings = crate::settings::Settings {
            auth_mode: "autoVk".into(),
            allow_hash_redistribution: true,
            validate_vk_hashes: true,
            ..Default::default()
        };
        let args = build_args(&config, &settings, 52230, effective_workers(&settings));
        for omitted in ["--password", "fixture-password", "--token", "--allow-hash-redistribution", "--validate-vk-hashes"] {
            assert!(!args.iter().any(|arg| arg == omitted));
        }
        assert!(args.windows(2).any(|pair| pair[0] == "--vk-hash-mode" && pair[1] == "auto_js"));
        assert!(crate::bundled_cores::Core::Csqttr.password_env());
    }

    #[test]
    fn rovs_selects_provider_and_omits_vk_in_workspace_mode() {
        let config = crate::config::ConfigItem {
            protocol: "RoVS".into(),
            password: "fixture-password".into(),
            hashes: "h1,h2".into(),
            ..Default::default()
        };
        let workspace = crate::settings::Settings {
            auth_mode: "vkWorkspace".into(),
            ..Default::default()
        };
        let args = build_args(&config, &workspace, 52230, effective_workers(&workspace));
        assert!(args.windows(2).any(|pair| pair[0] == "--provider" && pair[1] == "vk_workspace"));
        assert!(args.windows(2).any(|pair| pair[0] == "--vk-auth-mode" && pair[1] == "workspace"));
        assert!(!args.iter().any(|arg| arg == "--vk"));
        // RoVS получает пароль флагом (без env-переменной CSQTT_PASSWORD).
        assert!(args.windows(2).any(|pair| pair[0] == "--password" && pair[1] == "fixture-password"));

        let manual = crate::settings::Settings {
            auth_mode: "manual".into(),
            ..Default::default()
        };
        let args = build_args(&config, &manual, 52230, effective_workers(&manual));
        assert!(args.windows(2).any(|pair| pair[0] == "--provider" && pair[1] == "vk_calls"));
        assert!(args.windows(2).any(|pair| pair[0] == "--vk" && pair[1] == "h1,h2"));
    }

    #[test]
    fn auto_vk_bootstrap_is_one_json_record_on_stdin() {
        use base64::Engine;
        let line = vk_bootstrap("fixture-token");
        let payload = line.strip_prefix("VK_JS_BOOTSTRAP:").unwrap().strip_suffix('\n').unwrap();
        let bytes = base64::engine::general_purpose::STANDARD.decode(payload).unwrap();
        let json: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(json, serde_json::json!({"token":"fixture-token"}));
    }

    #[test]
    fn device_id_is_only_sent_to_legacy_core() {
        let settings = crate::settings::Settings {
            device_id: "fixture-device".into(),
            ..Default::default()
        };
        for protocol in ["CSQTT", "CSQTTR", "CSQTT 2.1.9"] {
            let config = crate::config::ConfigItem {
                protocol: protocol.into(),
                ..Default::default()
            };
            let args = build_args(&config, &settings, 52230, effective_workers(&settings));
            let device = args.windows(2).find(|pair| pair[0] == "--device-id");
            assert_eq!(device.map(|pair| pair[1].as_str()),
                (protocol == "CSQTT 2.1.9").then_some("fixture-device"));
        }
    }
}
