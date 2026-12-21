// SPDX-License-Identifier: Apache-2.0
//
// HTTP API OpenWRT. Поддерживаемые OpenWRT-протоколы.
// Lua-рантайм вызывается из /smarttunnel/*.

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    response::{
        sse::{Event as SseEvent, KeepAlive, Sse},
        IntoResponse, Json,
    },
    routing::{delete, get, post},
    Router,
};
use futures::stream::Stream;
use serde::Deserialize;
use serde_json::{json, Value};
use std::convert::Infallible;
use std::io::{Cursor, Read};
use std::sync::Arc;
use std::time::Duration;
use tower_http::cors::{Any, CorsLayer};

use crate::bundled_cores::{self, Core};
use crate::config::{parse_for_core, parse_link, ConfigItem};
use crate::core_manager::{self, CoreProcess};
use crate::events::Event;
use crate::state::AppState;
use crate::vk;
use crate::vpn;

use crate::core_logs::CORE_PREFIX;

pub fn router(state: Arc<AppState>) -> Router {
    let cors = CorsLayer::new().allow_origin(Any).allow_methods(Any).allow_headers(Any);

    Router::new()
        .merge(crate::panel::router())
        .route("/ping", get(ping))
        .route("/version", get(version))
        .route("/events", get(sse_events))
        .route("/shutdown", post(shutdown))
        .route("/configs", get(configs_list).post(configs_create))
        .route("/configs/parse", post(configs_parse))
        .route("/configs/selected", get(selected_get).put(selected_set))
        .route("/configs/:id", get(configs_get).put(configs_update).delete(configs_delete))
        .route("/settings", get(settings_get).put(settings_put).patch(settings_patch))
        .route("/settings/reset", post(settings_reset))
        .route("/settings/:key", get(settings_get_key).put(settings_put_key))
        .route("/settings-for/:proto", get(settings_for_proto))
        .route("/device/id", get(device_id))
        .route("/device/id/regenerate", post(device_id_regenerate))
        .route("/device/info", get(device_info))
        .route("/vpn/connect", post(vpn_connect))
        .route("/vpn/disconnect", post(vpn_disconnect))
        .route("/vpn/status", get(vpn_status))
        .route("/vpn/measure", post(vpn_measure))
        .route("/vpn/reconnect", post(vpn_reconnect))
        .route("/vpn/stats", get(vpn_stats))
        .route("/vpn/tunconf", get(vpn_tunconf))
        .route("/logs", get(logs_all).delete(logs_clear))
        .route("/logs/tail", get(logs_tail))
        .route("/logs/stream", get(sse_logs))
        .route("/logs/export", get(logs_export))
        .route("/core/version", get(core_version))
        .route("/core/latest", get(core_latest))
        .route("/core/check", get(core_check))
        .route("/core/download", post(core_download_async))
        .route("/core/download/sync", post(core_download_sync))
        .route("/core/path", get(core_path))
        .route("/core/protocols", get(core_protocols))
        .route("/core", delete(core_delete))
        .route("/update/check", get(update_check))
        .route("/update/url", get(update_url))
        .route("/vk/token/state", get(vk_state))
        .route("/vk/token/login", post(vk_login))
        .route("/vk/token/submit", post(vk_submit))
        .route("/vk/token/validate", get(vk_validate))
        .route("/vk/token/fetch/cancel", post(vk_cancel))
        .route("/vk/token", delete(vk_delete))
        .route("/vk/calls/start", post(vk_calls_start))
        .route("/vk/calls/stop", post(vk_calls_stop))
        .route("/vk/calls/stop-all", post(vk_calls_stop_all))
        .route("/vk/calls/active", get(vk_calls_active))
        .route("/smarttunnel/status", get(st_status))
        .route("/smarttunnel/start", post(st_start))
        .route("/smarttunnel/stop", post(st_stop))
        .route("/smarttunnel/reload", post(st_reload))
        .route("/smarttunnel/logs", get(st_logs))
        .route("/smarttunnel/args", get(st_args).put(st_args_put))
        .route("/platform/capabilities", get(platform_caps))
        .route("/platform/open-url", post(platform_open_url))
        .route("/platform/notify", post(platform_notify))
        .route("/platform/open-path", post(platform_open_path))
        .route("/platform/share", post(platform_share))
        .route("/debug/state", get(debug_state))
        .route("/debug/echo", post(debug_echo))
        .route("/debug/config", get(debug_config))
        .route("/debug/reload-config", post(debug_reload))
        .route("/debug/lua", get(debug_lua))
        .route("/debug/lua/eval", post(debug_lua_eval))
        .layer(cors)
        .with_state(state)
}

async fn ping(State(state): State<Arc<AppState>>) -> Json<Value> {
    Json(json!({
        "ok": true, "version": "1.1.15",
        "os": "linux", "arch": std::env::consts::ARCH, "platform": "openwrt",
        "hostname": hostname::get().ok().and_then(|s| s.into_string().ok()).unwrap_or_default(),
        "uptime": state.uptime(),
    }))
}

async fn version() -> Json<Value> {
    Json(json!({ "api": 1, "backend": "1.1.15", "core": "unknown", "ui": "1.1.15" }))
}

async fn shutdown(State(state): State<Arc<AppState>>) -> Json<Value> {
    state.notify_shutdown();
    Json(json!({"ok": true}))
}

async fn sse_events(State(state): State<Arc<AppState>>)
    -> Sse<impl Stream<Item = Result<SseEvent, Infallible>>>
{
    let mut rx = state.events.subscribe();
    let stream = async_stream::stream! {
        loop {
            match rx.recv().await {
                Ok(ev) => {
                    let data = serde_json::to_string(&ev).unwrap_or_default();
                    yield Ok(SseEvent::default().data(data));
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => break,
            }
        }
    };
    Sse::new(stream).keep_alive(KeepAlive::new().interval(Duration::from_secs(15)))
}

async fn sse_logs(State(state): State<Arc<AppState>>)
    -> Sse<impl Stream<Item = Result<SseEvent, Infallible>>>
{
    let mut rx = state.events.subscribe();
    let stream = async_stream::stream! {
        loop {
            match rx.recv().await {
                Ok(Event::Log { line, .. }) => {
                    let data = serde_json::to_string(&json!({"line": line})).unwrap_or_default();
                    yield Ok(SseEvent::default().data(data));
                }
                Ok(_) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => break,
            }
        }
    };
    Sse::new(stream).keep_alive(KeepAlive::new().interval(Duration::from_secs(15)))
}

async fn configs_list(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    match state.configs.list() {
        Ok(v) => Json(json!(v)).into_response(),
        Err(e) => err(500, e.to_string()),
    }
}

async fn configs_get(State(state): State<Arc<AppState>>, Path(id): Path<i64>) -> impl IntoResponse {
    match state.configs.get(id) {
        Ok(Some(c)) => Json(json!(c)).into_response(),
        Ok(None) => err(404, "not found"),
        Err(e) => err(500, e.to_string()),
    }
}

#[derive(Deserialize)]
struct ConfigCreateBody {
    protocol: Option<String>,
    link: Option<String>,
    peer: Option<String>,
    password: Option<String>,
    hashes: Option<String>,
    name: Option<String>,
}

async fn configs_create(State(state): State<Arc<AppState>>, Json(body): Json<ConfigCreateBody>) -> impl IntoResponse {
    let config = match config_from_body(body) {
        Ok(config) => config,
        Err(error) => return err(400, error.to_string()),
    };
    match state.configs.insert(&config) {
        Ok(id) => Json(json!({"id": id})).into_response(),
        Err(e) => err(500, format!(
            "Не удалось записать профиль в хранилище OpenWrt ({}): {e:#}",
            state.configs_path.display()
        )),
    }
}

async fn configs_update(State(state): State<Arc<AppState>>, Path(id): Path<i64>, Json(body): Json<ConfigCreateBody>) -> impl IntoResponse {
    let mut config = match config_from_body(body) {
        Ok(config) => config,
        Err(error) => return err(400, error.to_string()),
    };
    config.id = id;
    match state.configs.update(id, &config) {
        Ok(_) => {
            let mut selected = state.selected_config.write();
            if selected.as_ref().is_some_and(|current| current.id == id) {
                *selected = Some(config);
            }
            Json(json!({"ok": true})).into_response()
        }
        Err(e) => err(500, format!(
            "Не удалось обновить профиль в хранилище OpenWrt ({}): {e:#}",
            state.configs_path.display()
        )),
    }
}

fn config_from_body(body: ConfigCreateBody) -> anyhow::Result<ConfigItem> {
    let core = Core::parse(body.protocol.as_deref().unwrap_or("CSQTT"))
        .ok_or_else(|| anyhow::anyhow!("Неизвестный протокол профиля"))?;
    let mut config = if let Some(link) = body.link {
        let (link, core) = crate::config::normalize_for_core(&link, core);
        parse_for_core(&link, core)?
    } else {
        if core == Core::Soar { anyhow::bail!("Введите ссылку soar://"); }
        ConfigItem {
            protocol: core.id().into(),
            peer: body.peer.unwrap_or_default().trim().into(),
            password: body.password.unwrap_or_default(),
            hashes: body.hashes.unwrap_or_default(),
            ..Default::default()
        }
    };
    if config.peer.is_empty() { anyhow::bail!("Укажите адрес сервера"); }
    if let Some(name) = body.name.filter(|name| !name.trim().is_empty()) {
        config.name = name.trim().into();
    }
    if config.name.is_empty() { config.name = config.peer.clone(); }
    Ok(config)
}

async fn configs_delete(State(state): State<Arc<AppState>>, Path(id): Path<i64>) -> impl IntoResponse {
    match state.configs.delete(id) {
        Ok(_) => {
            let mut selected = state.selected_config.write();
            if selected.as_ref().is_some_and(|current| current.id == id) { *selected = None; }
            Json(json!({"ok": true})).into_response()
        }
        Err(e) => err(500, e.to_string()),
    }
}

#[derive(Deserialize)]
struct ParseBody { link: String, protocol: Option<String> }

async fn configs_parse(Json(body): Json<ParseBody>) -> impl IntoResponse {
    let result = if let Some(protocol) = body.protocol {
        let Some(core) = Core::parse(&protocol) else {
            return err(400, "Неизвестный протокол профиля");
        };
        let (link, core) = crate::config::normalize_for_core(&body.link, core);
        parse_for_core(&link, core)
    } else {
        parse_link(&body.link)
    };
    match result {
        Ok(c) => Json(json!(c)).into_response(),
        Err(e) => err(400, e.to_string()),
    }
}

async fn selected_get(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let c = state.selected_config.read().clone();
    match c {
        Some(c) => Json(json!(c)).into_response(),
        None => Json(json!({})).into_response(),
    }
}

#[derive(Deserialize)]
struct SelectedSetBody { id: Option<i64> }

async fn selected_set(State(state): State<Arc<AppState>>, Json(body): Json<SelectedSetBody>) -> impl IntoResponse {
    if let Some(id) = body.id {
        match state.configs.get(id) {
            Ok(Some(c)) => { *state.selected_config.write() = Some(c); Json(json!({"ok": true})).into_response() }
            Ok(None) => err(404, "config not found"),
            Err(e) => err(500, e.to_string()),
        }
    } else {
        *state.selected_config.write() = None;
        Json(json!({"ok": true})).into_response()
    }
}

async fn settings_get(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let s = state.settings.read().clone();
    let mut body = json!(s);
    body["dns_supported_types"] = json!(["dns"]);
    body["dns_supported_protocols"] = json!(Core::ALL.into_iter()
        .filter(|core| *core != Core::Soar && core.connect_supported() && core.bundled())
        .flat_map(|core| match core {
            Core::Csqtt => vec![core.id(), "CSQTT 2.5.1"],
            Core::Csqttr => vec![core.id(), "CSQTTR 2.5.2"],
            _ => vec![core.id()],
        })
        .collect::<Vec<_>>());
    Json(body)
}

async fn settings_for_proto(Path(proto): Path<String>) -> impl IntoResponse {
    let Some(core) = Core::supported(&proto) else {
        return err(404, "Протокол не поддерживается этой сборкой");
    };
    if core == Core::Rovs {
        return Json(json!({"protocol": core.id(), "keys": ["rovsSettings"], "linkPlaceholder": "rovs://connect?v=2&host=...&peer=...&password=..."})).into_response();
    }
    Json(json!({
        "protocol": core.id(),
        "keys": [
            "peer", "vkHashes", "password", "workers", "autoWorkers", "autoApiWorkers",
            "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds",
            "captchaMode", "vkAuthMode", "turnTransport", "turnHost", "turnPort",
            "allowHashRedistribution",
            "shareVpn", "showCoreLogs", "enableSmartTunnel"
        ],
        "linkPlaceholder": "csqtt://connect?v=2&host=...&peer=...&password=...&hashes=h1+h2",
    })).into_response()
}

async fn settings_put(State(state): State<Arc<AppState>>, Json(body): Json<Value>) -> impl IntoResponse {
    let preserve_dns = body.get("dns_profiles").is_none();
    let mut s: crate::settings::Settings = match serde_json::from_value(body) {
        Ok(s) => s, Err(e) => return err(400, e.to_string()),
    };
    s.normalize();
    if preserve_dns { s.dns_profiles = state.settings.read().dns_profiles.clone(); }
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, format!(
            "Не удалось записать настройки OpenWrt ({}): {e:#}",
            state.settings_path.display()
        ));
    }
    Json(json!({"ok": true})).into_response()
}

async fn settings_patch(State(state): State<Arc<AppState>>, Json(body): Json<Value>) -> impl IntoResponse {
    let mut s = state.settings.read().clone();
    if let Err(e) = s.merge_from_json(body) { return err(400, e.to_string()); }
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, format!(
            "Не удалось записать настройки OpenWrt ({}): {e:#}",
            state.settings_path.display()
        ));
    }
    Json(json!({"ok": true})).into_response()
}

async fn settings_reset(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let mut s = crate::settings::Settings::default();
    s.device_id = state.settings.read().device_id.clone();
    s.normalize();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, format!(
            "Не удалось сбросить настройки OpenWrt ({}): {e:#}",
            state.settings_path.display()
        ));
    }
    Json(json!({"ok": true})).into_response()
}

async fn settings_get_key(State(state): State<Arc<AppState>>, Path(key): Path<String>) -> impl IntoResponse {
    let s = state.settings.read().clone();
    match s.get_field(&key) {
        Some(v) => Json(v).into_response(),
        None => err(404, "key not found"),
    }
}

async fn settings_put_key(State(state): State<Arc<AppState>>, Path(key): Path<String>, Json(body): Json<Value>) -> impl IntoResponse {
    let mut s = state.settings.read().clone();
    if let Err(e) = s.set_field(&key, body) { return err(400, e.to_string()); }
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, format!(
            "Не удалось записать настройку OpenWrt ({}): {e:#}",
            state.settings_path.display()
        ));
    }
    Json(json!({"ok": true})).into_response()
}


async fn device_id(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({ "deviceId": state.settings.read().device_id }))
}

async fn device_id_regenerate(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let new_id = uuid::Uuid::new_v4().to_string();
    let path = state.app_dir.join("device_id.json");
    if let Err(e) = std::fs::write(
        &path,
        serde_json::to_string_pretty(&json!({ "deviceId": new_id })).unwrap_or_default(),
    ) {
        return err(500, format!("cannot save device id: {e}"));
    }
    state.settings.write().device_id = new_id.clone();
    if let Err(e) = state.save_settings() {
        return err(500, format!("cannot save settings: {e}"));
    }
    Json(json!({ "deviceId": new_id })).into_response()
}

async fn device_info(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let hostname = hostname::get().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let cores = num_cpus::get();
    Json(json!({
        "os": "linux", "arch": std::env::consts::ARCH, "platform": "openwrt",
        "hostname": hostname, "cores": cores, "totalMemMb": 0,
        "deviceId": state.settings.read().device_id,
    }))
}

async fn fetch_external_hashes(public_url: &str) -> Result<String, String> {
    let key = public_url.trim();
    let lower = key.to_ascii_lowercase();
    if !(lower.starts_with("https://disk.yandex.ru/") || lower.starts_with("https://disk.yandex.com/")) {
        return Err("external hashes must use a public https://disk.yandex.ru/d/... link".into());
    }

    let client = reqwest::Client::builder()
        .connect_timeout(Duration::from_secs(15))
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| format!("cannot create HTTP client: {e}"))?;

    let api = client
        .get("https://cloud-api.yandex.net/v1/disk/public/resources/download")
        .query(&[("public_key", key)])
        .send()
        .await
        .map_err(|e| format!("Yandex Disk API request failed: {e}"))?;
    let status = api.status();
    let body = api.text().await
        .map_err(|e| format!("cannot read Yandex Disk API response: {e}"))?;
    if !status.is_success() {
        return Err(format!("Yandex Disk API HTTP {}", status.as_u16()));
    }
    let payload: Value = serde_json::from_str(&body)
        .map_err(|e| format!("invalid Yandex Disk API response: {e}"))?;
    let href = payload.get("href").and_then(Value::as_str).unwrap_or("").trim();
    if !href.starts_with("https://") {
        return Err("Yandex Disk did not return a secure download URL".into());
    }

    let response = client.get(href).send().await
        .map_err(|e| format!("hash archive request failed: {e}"))?;
    if !response.status().is_success() {
        return Err(format!("hash archive HTTP {}", response.status().as_u16()));
    }
    const MAX_ARCHIVE: u64 = 32 * 1024 * 1024;
    if response.content_length().is_some_and(|n| n > MAX_ARCHIVE) {
        return Err("hash archive is too large".into());
    }
    let bytes = response.bytes().await
        .map_err(|e| format!("cannot download hash archive: {e}"))?;
    if bytes.len() as u64 > MAX_ARCHIVE {
        return Err("hash archive is too large".into());
    }

    let mut zip = zip::ZipArchive::new(Cursor::new(bytes))
        .map_err(|e| format!("invalid ZIP archive: {e}"))?;
    let mut text = None;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i)
            .map_err(|e| format!("cannot read ZIP entry: {e}"))?;
        if entry.is_dir() { continue; }
        let name = entry.name().replace('\\', "/");
        if !name.rsplit('/').next().unwrap_or("").eq_ignore_ascii_case("hashes.txt") {
            continue;
        }
        if entry.size() > 1024 * 1024 {
            return Err("hashes.txt is too large".into());
        }
        let mut value = String::new();
        entry.read_to_string(&mut value)
            .map_err(|e| format!("cannot read hashes.txt: {e}"))?;
        if value.len() > 1024 * 1024 {
            return Err("hashes.txt is too large".into());
        }
        text = Some(value);
        break;
    }
    let text = text.ok_or_else(|| "hashes.txt not found in ZIP".to_string())?;
    let mut hashes: Vec<String> = Vec::new();
    for item in text
        .split(|c: char| c == ',' || c == '+' || c.is_whitespace())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if !hashes.iter().any(|existing| existing == item) {
            hashes.push(item.to_string());
        }
        if hashes.len() >= 6 { break; }
    }
    if hashes.is_empty() {
        return Err("hashes.txt does not contain hashes".into());
    }
    Ok(hashes.join(","))
}

#[derive(Deserialize)]
struct ConnectBody { #[serde(rename = "configId")] config_id: Option<i64> }

async fn vpn_connect(State(state): State<Arc<AppState>>, Json(body): Json<ConnectBody>) -> impl IntoResponse {
    let _lifecycle = state.vpn.lifecycle.lock().await;
    let config = if let Some(id) = body.config_id {
        state.configs.get(id).ok().flatten()
    } else {
        state.selected_config.read().clone()
    };
    match config {
        Some(config) => connect_profile(&state, config, false).await,
        None => err(400, "no config selected"),
    }
}

/// Подставляет хеши VK-звонков в ToTS-конфиг как ссылки на звонки.
///
/// ToTS ждёт `provider_data.vk.vk_call_links`, а не список хешей: хеш без
/// ссылки ядро не примет.
fn settings_vk_links(config: &mut ConfigItem, hashes: &str) {
    let links = crate::tots::vk_call_links(hashes);
    if links.is_empty() {
        return;
    }
    // Ссылка хранит весь конфиг, поэтому пересобираем её с новыми ссылками.
    if let Ok(mut uri) = crate::tots::parse_uri(&config.raw_link) {
        let mut vk = uri
            .provider_data
            .get("vk")
            .and_then(serde_json::Value::as_object)
            .cloned()
            .unwrap_or_default();
        vk.insert("vk_call_links".into(), serde_json::json!(links));
        uri.provider_data.insert("vk".into(), serde_json::Value::Object(vk));
        if let Some(encoded) = crate::tots::encode_uri(&uri) {
            config.raw_link = encoded;
        }
    }
}

async fn connect_profile(state: &Arc<AppState>, config: ConfigItem, temporary: bool) -> axum::response::Response {
    let _operation = state.vpn.operation.lock().await;
    let Some(kind) = Core::supported(&config.protocol) else {
        return err(400, "Протокол не поддерживается этой сборкой");
    };
    let dns = {
        let settings = state.settings.read();
        match settings.dns_profiles.get(&config.id.to_string()).map(|dns| dns.ipv4()).transpose() {
            Ok(ip) => ip.map(|ip| ip.to_string()),
            Err(error) => return err(400, error),
        }
    };
    #[cfg(target_has_atomic = "64")]
    if kind == Core::Soar {
        if dns.is_some() {
            return err(400, "Soar использует собственный DNS");
        }
        let Ok(profile) = crate::soar::Profile::from_link(&config.raw_link) else {
            return err(400, "Invalid Soar profile");
        };
        state.vpn.stop().await;
        finish_vpn(state).await;
        let _connecting = Connecting::new(&state.vpn.connecting);
        let bundle = match bundled_cores::extract(Core::Soar).await {
            Ok(Some(core)) => core,
            _ => return err(503, "Soar helper not installed"),
        };
        let user = match crate::linux_core::CoreUser::prepare(bundle.path()) {
            Ok(user) => user,
            Err(error) => return err(502, error.to_string()),
        };
        let mut command = tokio::process::Command::new(user.executable());
        if let Err(error) = user.configure(&mut command, &profile.args(0)) {
            return err(502, error.to_string());
        }
        let (child, listen) = match crate::soar::start_command(command).await {
            Ok(session) => session,
            Err(error) => return err(502, error.to_string()),
        };
        *state.vpn.active_config_id.lock() = config.id;
        if let Err(error) = vpn::start_soar_tun(state.vpn.clone(), child, user, listen, state.events.clone()) {
            *state.vpn.active_config_id.lock() = 0;
            return err(502, error.to_string());
        }
        if !temporary { *state.selected_config.write() = Some(config); }
        state.events.emit(Event::status(true));
        return Json(json!({ "ok": true, "status": "connected" })).into_response();
    }
    let tots_config = if kind == Core::Tots {
        match crate::tots::parse_uri(&config.raw_link) {
            Ok(parsed) => Some(parsed),
            Err(error) => return err(400, format!("Некорректный ToTS-профиль: {error}")),
        }
    } else {
        if config.peer.trim().is_empty() || config.password.is_empty() {
            return err(400, "Укажите адрес и пароль в профиле");
        }
        None
    };
    let persisted = state.settings.read().clone();
    let settings = if kind == Core::Rovs {
        match persisted.for_rovs() {
            Ok(value) => value,
            Err(error) => return err(400, format!("invalid RoVS settings: {error}")),
        }
    } else { persisted };
    let wb_session = if settings.tots_wb_chat_enabled && tots_config.as_ref()
        .is_some_and(|parsed| parsed.provider_data.contains_key("wb-chat"))
    {
        let path = std::env::var_os("TOTS_WB_CHAT_SESSION_FILE")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| state.app_dir.join("session.wb-session"));
        if !path.is_file() {
            return err(400, "Сохраните session.wb-session в каталог данных LaLune на роутере");
        }
        Some(path)
    } else {
        None
    };
    let wants_auto_api = match kind {
        Core::Tots => settings.tots_vk_enabled && settings.tots_vk_auth_mode == "autoApi"
            && tots_config.as_ref().is_some_and(|parsed| {
                !matches!(parsed.provider.as_str(), "telemost" | "wb-chat" | "vk-workspace") || parsed.provider_data.contains_key("vk")
            }),
        Core::Wdtt => settings.wdtt_vk_auth_mode == "autoApi",
        _ => settings.auth_mode == "autoApi",
    };
    let mut token = if wants_auto_api
        || (matches!(kind, Core::Csqtt | Core::Csqttr | Core::Rovs | Core::Legacy) && settings.auth_mode == "autoVk")
    {
        match vk::read_token(&state.app_dir) {
            Some(token) => Some(token),
            None => return err(400, "Импортируйте VK-токен для автоматического режима"),
        }
    } else {
        None
    };

    state.vpn.stop().await;
    finish_vpn(&state).await;
    let _connecting = Connecting::new(&state.vpn.connecting);
    state.log(format!("[VPN] connecting using {}", kind.id()));

    let bundle_core = match bundled_cores::extract(kind).await {
        Ok(core) => core,
        Err(error) => return err(500, format!("Не удалось извлечь ядро: {error:#}")),
    };
    if bundle_core.is_none() && !state.core_path.exists() {
        state.log("[VPN] core not found, downloading...");
        let client = reqwest::Client::builder().timeout(Duration::from_secs(30)).build().unwrap();
        let version = match core_manager::fetch_latest(&client, &state.events).await {
            Some(v) => v, None => return err(500, "cannot fetch LATEST"),
        };
        if let Err(e) = core_manager::download_core(&client, &version, &state.core_path, &state.events).await {
            return err(500, format!("download failed: {}", e));
        }
    }

    let mut runtime_config = config.clone();
    if matches!(kind, Core::Csqtt | Core::Csqttr | Core::Rovs | Core::Legacy) && settings.auth_mode == "externalHashes" {
        if settings.external_hashes_url.trim().is_empty() {
            return err(400, "external hashes URL is empty");
        }
        state.log("[VPN] downloading external hashes from Yandex Disk");
        match fetch_external_hashes(&settings.external_hashes_url).await {
            Ok(hashes) => {
                let count = hashes.split(',').filter(|value| !value.is_empty()).count();
                runtime_config.hashes = hashes;
                state.log(format!("[VPN] external hashes loaded ({count})"));
            }
            Err(message) => {
                state.log(format!("[VPN] external hashes failed: {message}"));
                return err(502, message);
            }
        }
    }
    // У каждого протокола своё число воркеров: CSQTT считает по своим
    // настройкам, ToTS и WDTToR — по своим.
    let workers = match kind {
        Core::Tots => settings.tots_workers.clamp(1, 256),
        Core::Wdtt => settings.wdtt_workers.clamp(9, 108),
        Core::Rovs => core_manager::effective_workers(&settings).clamp(5, 100),
        _ => core_manager::effective_workers(&settings),
    };
    if settings.auto_workers && !matches!(kind, Core::Tots | Core::Wdtt) {
        state.log(format!("[VPN] Автоматический выбор воркеров: {workers}"));
    }

    let (tun_fd, tots_tun) = match &tots_config {
        Some(parsed) => {
            let mtu = settings.tots_mtu.clamp(576, 1400) as u16;
            match crate::linux_tun::open_tots_fd(vpn::TUN_NAME, &parsed.device_id, mtu, &state.events) {
                Ok((fd, address)) => (Some(fd), Some(vpn::TunConf {
                    ip: address.to_string(),
                    dns: dns.clone().unwrap_or_else(|| vpn::DEFAULT_DNS.into()),
                    mtu,
                })),
                Err(error) => return err(500, format!("Не удалось открыть ToTS TUN: {error:#}")),
            }
        }
        None => (None, None),
    };
    let auto_calls = if wants_auto_api {
        state.log("[VK] AutoAPI: запрашиваю хеши звонков");
        match vk::ActiveCalls::start(
            token.take().expect("AutoAPI token checked"), workers, settings.auto_api_workers,
        ).await {
            Ok((calls, hashes)) => {
                if kind == Core::Tots {
                    // ToTS принимает VK-ссылки в provider_data, а не хеши.
                    settings_vk_links(&mut runtime_config, &hashes);
                } else {
                    runtime_config.hashes = hashes;
                }
                Some(calls)
            }
            Err(vk::AutoApiError::InvalidToken) => return err(401, "VK-токен недействителен"),
            Err(vk::AutoApiError::NoCalls) => return err(502, "AutoAPI не смог создать звонки"),
            Err(vk::AutoApiError::Timeout) => return err(504, "AutoAPI: VK не ответил вовремя"),
        }
    } else {
        None
    };
    let args = core_manager::build_args(&runtime_config, &settings, vpn::CORE_LISTEN_PORT, workers);
    if args.is_empty() {
        return err(500, "Не удалось подготовить аргументы ядра");
    }
    let core_path = bundle_core.as_ref().map(|core| core.path()).unwrap_or(&state.core_path);
    let core = match CoreProcess::spawn(core_path, &args, state.core_logs.clone(), state.events.clone(),
        kind.password_env().then_some(runtime_config.password.as_str()), token.as_deref(), tun_fd, wb_session.as_deref()).await {
        Ok(c) => c, Err(e) => return err(500, format!("spawn failed: {}", e)),
    };
    drop(bundle_core);
    #[cfg(target_os = "linux")]
    state.vpn.core_uid.store(core.user.uid, std::sync::atomic::Ordering::Release);
    let readiness = core.readiness();
    *state.core.lock() = Some(core);
    *state.active_vk_calls.lock() = auto_calls;
    *state.vpn.active_config_id.lock() = config.id;
    if !temporary { *state.selected_config.write() = Some(config); }

    if settings.share_vpn {
        match crate::socks5::start(state.clone()) {
            Ok(port) => state.log(format!("[PROXY] socks5 on port {}", port)),
            Err(e) => state.log(format!("[PROXY] failed to start: {}", e)),
        }
    }

    if let Some(lua) = state.lua() {
        lua.on_connect();
    }

    let state2 = state.clone();
    let watchdog = tokio::spawn(async move {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(90);
        let mut tun_started = false;

        while tokio::time::Instant::now() < deadline && !tun_started {
            if core_stopped(&state2) { break; }

            let legacy_params = if tots_tun.is_none() {
                readiness.lock().ready_params()
            } else {
                None
            };
            let tots_ready = tots_tun.is_some() && readiness.lock().tots_ready();
            if tots_ready || legacy_params.is_some() {
                let _operation = state2.vpn.operation.lock().await;
                if core_stopped(&state2) { break; }
                let result = if let Some(conf) = &tots_tun {
                    vpn::start_tots_routing(&state2.vpn, conf.clone(), state2.events.clone())
                } else {
                    let (ip, proposed_dns) = legacy_params.expect("legacy TUN is ready");
                    let dns = dns.clone().unwrap_or(proposed_dns);
                    let mtu = vpn::mtu_for_core(kind == Core::Rovs);
                    state2.log(format!("[VPN] TUN params: ip={} dns={} mtu={}", ip, dns, mtu));
                    vpn::start_tun(state2.vpn.clone(), ip, dns, mtu, state2.events.clone())
                };
                if let Err(e) = result {
                    state2.log(format!("[VPN] tun start failed: {e:#}"));
                    state2.events.emit(Event::error(format!("tun start failed: {e:#}")));
                    finish_vpn(&state2).await;
                    return;
                }

                state2.events.emit(Event::status(true));
                state2.log("[VPN] connected");
                tun_started = true;
            }

            if !tun_started { tokio::time::sleep(Duration::from_millis(500)).await; }
        }

        if !tun_started {
            let reason = if kind == Core::Tots {
                "[VPN] ToTS did not report a ready tunnel and healthy worker"
            } else {
                "[VPN] timeout: 3 consecutive Активных>0 ticks not seen within 90s"
            };
            state2.log(reason);
            state2.events.emit(Event::status(false));
        }
        if tun_started {
            while !core_stopped(&state2) && state2.vpn.running.load(std::sync::atomic::Ordering::Acquire) {
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        }
        let _operation = state2.vpn.operation.lock().await;
        finish_vpn(&state2).await;
    });
    *state.vpn.watchdog.lock() = Some(watchdog);

    Json(json!({"ok": true, "status": "connecting"})).into_response()
}

struct Connecting<'a>(&'a std::sync::atomic::AtomicBool);

impl<'a> Connecting<'a> {
    fn new(flag: &'a std::sync::atomic::AtomicBool) -> Self {
        flag.store(true, std::sync::atomic::Ordering::Release);
        Self(flag)
    }
}

impl Drop for Connecting<'_> {
    fn drop(&mut self) {
        self.0.store(false, std::sync::atomic::Ordering::Release);
    }
}

fn core_stopped(state: &AppState) -> bool {
    let mut core = state.core.lock();
    match core.as_mut() {
        Some(core) => !matches!(core.child.try_wait(), Ok(None)),
        None => true,
    }
}

async fn finish_vpn(state: &Arc<AppState>) {
    state.vpn.stop_tun().await;
    crate::socks5::stop(state);
    let core = { state.core.lock().take() };
    if let Some(mut core) = core { let _ = core.kill().await; }
    state.stop_auto_api_calls().await;
    state.events.emit(Event::status(false));
    if let Some(lua) = state.lua() { lua.on_disconnect(); }
}

async fn vpn_disconnect(State(state): State<Arc<AppState>>) -> Json<Value> {
    let _lifecycle = state.vpn.lifecycle.lock().await;
    disconnect_profile(&state).await
}

async fn disconnect_profile(state: &Arc<AppState>) -> Json<Value> {
    let _operation = state.vpn.operation.lock().await;
    state.log("[VPN] disconnecting...");
    state.vpn.stop().await;
    finish_vpn(&state).await;
    Json(json!({"ok": true}))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct MeasureBody {
    temporary: bool,
    config_id: Option<i64>,
    link: Option<String>,
    protocol: Option<String>,
}

async fn vpn_measure(State(state): State<Arc<AppState>>, Json(body): Json<MeasureBody>) -> axum::response::Response {
    // The task owns temporary VPN cleanup even after the HTTP client goes away.
    match tokio::spawn(async move { measure_profile(state, body).await }).await {
        Ok(response) => response,
        Err(_) => err(500, "VPN measurement task failed"),
    }
}

async fn measure_profile(state: Arc<AppState>, body: MeasureBody) -> axum::response::Response {
    let Ok(_lifecycle) = state.vpn.lifecycle.try_lock() else {
        return err(409, "VPN operation in progress");
    };
    let configured = *state.vpn.active_config_id.lock();
    let ready = state.vpn.running.load(std::sync::atomic::Ordering::Acquire);
    if !body.temporary {
        if !ready || configured == 0 || body.config_id != Some(configured) {
            return err(409, "requested VPN profile is not connected");
        }
        return probe_tunnel(&state).await;
    }
    if ready || configured != 0 || !core_stopped(&state) {
        return err(409, "VPN is not disconnected");
    }
    let config = match (body.config_id, body.link) {
        (Some(id), None) => match state.configs.get(id) {
            Ok(Some(config)) => config,
            _ => return err(404, "profile not found"),
        },
        (None, Some(link)) => {
            let parsed = if let Some(protocol) = body.protocol {
                let Some(core) = Core::parse(&protocol) else {
                    return err(400, "unknown profile protocol");
                };
                let (link, core) = crate::config::normalize_for_core(&link, core);
                parse_for_core(&link, core)
            } else { parse_link(&link) };
            match parsed {
                Ok(mut config) => { config.id = -1; config },
                Err(error) => return err(400, error.to_string()),
            }
        },
        _ => return err(400, "provide a profile id or link"),
    };
    let id = config.id;
    let start = connect_profile(&state, config, true).await;
    let outcome = if start.status().is_success() {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(95);
        loop {
            if state.vpn.running.load(std::sync::atomic::Ordering::Acquire)
                && *state.vpn.active_config_id.lock() == id
            {
                break probe_tunnel(&state).await;
            }
            if core_stopped(&state) || tokio::time::Instant::now() >= deadline {
                break err(504, "temporary VPN did not become ready");
            }
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    } else { start };
    let _ = disconnect_profile(&state).await;
    outcome
}

async fn probe_tunnel(state: &Arc<AppState>) -> axum::response::Response {
    let _operation = state.vpn.operation.lock().await;
    if !state.vpn.running.load(std::sync::atomic::Ordering::Acquire) || core_stopped(state) {
        return err(409, "VPN is not connected");
    }
    let Some(conf) = state.vpn.tun_conf.lock().clone() else {
        return err(409, "tunnel has no IPv4 configuration");
    };
    let Ok(source) = conf.ip.parse::<std::net::Ipv4Addr>() else {
        return err(500, "invalid tunnel IPv4 address");
    };
    let socket = match vpn::latency_socket(&state.vpn, source) {
        Ok(socket) => socket,
        Err(error) => return err(503, error.to_string()),
    };
    let started = std::time::Instant::now();
    // Time a TCP handshake to a fixed public IPv4; no peer probing, DNS,
    // application payload, or fallback to the unprotected network.
    let target = std::net::SocketAddr::from(([1, 1, 1, 1], 443));
    match tokio::time::timeout(Duration::from_secs(5), socket.connect(target)).await {
        Ok(Ok(_)) => Json(json!({"latencyMs": started.elapsed().as_millis().max(1) as u64})).into_response(),
        _ => err(504, "tunnel latency probe did not respond"),
    }
}

async fn vpn_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let selected_id = state.selected_config.read().as_ref().map(|c| c.id).unwrap_or(0);
    let active_id = *state.vpn.active_config_id.lock();
    let cfg_id = if active_id != 0 { active_id } else { selected_id };
    let mut s = state.vpn.status(cfg_id);
    if !s.connected && (state.vpn.connecting.load(std::sync::atomic::Ordering::Acquire) || !core_stopped(&state)) {
        s.state = "connecting".into();
    }
    let socks5_port = *state.socks5_port.read();
    Json(json!({
        "state": s.state,
        "connected": s.connected,
        "uptimeSec": s.uptime_sec,
        "configId": s.config_id,
        "message": s.message,
        "since": s.since,
        "socks5Port": socks5_port,
    }))
}

async fn vpn_reconnect(state: State<Arc<AppState>>) -> impl IntoResponse {
    let _ = vpn_disconnect(state.clone()).await;
    tokio::time::sleep(Duration::from_millis(500)).await;
    let _ = vpn_connect(state, Json(ConnectBody { config_id: None })).await;
    Json(json!({"ok": true}))
}

async fn vpn_stats(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let session_before = state.vpn.session_id.lock().clone();
    let s = state.vpn.stats();
    let session_after = state.vpn.session_id.lock().clone();
    let socks5_port = *state.socks5_port.read();
    Json(json!({
        "rxBytes": s.rx_bytes,
        "txBytes": s.tx_bytes,
        "sessionId": if session_before == session_after { session_before } else { String::new() },
        "rxRate": s.rx_rate,
        "txRate": s.tx_rate,
        "activeSessions": s.active_sessions,
        "socks5Port": socks5_port,
    }))
}

async fn vpn_tunconf(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let c = state.vpn.tun_conf.lock().clone();
    match c { Some(c) => Json(json!(c)).into_response(), None => Json(json!({})).into_response() }
}

fn filter_logs(mut logs: Vec<String>, source: Option<&str>) -> Vec<String> {
    if let Some(core) = match source {
        Some("core") => Some(true),
        Some("backend") => Some(false),
        _ => None,
    } {
        logs.retain(|line| line.starts_with(CORE_PREFIX) == core);
    }
    logs
}

#[derive(Deserialize)]
struct LogsQuery {
    lines: Option<usize>,
    source: Option<String>,
}

async fn logs_all(State(state): State<Arc<AppState>>, Query(q): Query<LogsQuery>) -> impl IntoResponse {
    match state.log_history().await {
        Ok(logs) => Json(filter_logs(logs, q.source.as_deref())).into_response(),
        Err(e) => err(500, format!("cannot read log history: {e}")),
    }
}

async fn logs_tail(State(state): State<Arc<AppState>>, Query(q): Query<LogsQuery>) -> impl IntoResponse {
    let n = q.lines.unwrap_or(100);
    let logs = match state.log_history().await {
        Ok(logs) => logs,
        Err(e) => return err(500, format!("cannot read log history: {e}")),
    };
    let filtered = filter_logs(logs, q.source.as_deref());
    let start = filtered.len().saturating_sub(n);
    Json(&filtered[start..]).into_response()
}

async fn logs_clear(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    match state.clear_log_history().await {
        Ok(()) => Json(json!({"ok": true})).into_response(),
        Err(e) => err(500, format!("cannot clear log history: {e}")),
    }
}

async fn logs_export(State(state): State<Arc<AppState>>, Query(q): Query<LogsQuery>) -> impl IntoResponse {
    let logs = match state.log_history().await {
        Ok(logs) => logs,
        Err(e) => return err(500, format!("cannot read log history: {e}")),
    };
    let filtered = filter_logs(logs, q.source.as_deref());
    (StatusCode::OK, [("content-type", "text/plain; charset=utf-8")], filtered.join("\n"))
        .into_response()
}

async fn core_version(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() {
        return Json(json!({"version": "bundled", "bundled": true}));
    }
    let version = tokio::fs::read_to_string(state.app_dir.join("LATEST"))
        .await.unwrap_or_default().trim().to_string();
    Json(json!({"version": version}))
}

async fn core_latest(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() {
        return Json(json!({"version": "bundled", "bundled": true})).into_response();
    }
    let client = reqwest::Client::builder().timeout(Duration::from_secs(30)).build().unwrap();
    match core_manager::fetch_latest(&client, &state.events).await {
        Some(v) => Json(json!({"version": v})).into_response(),
        None => err(500, "cannot fetch LATEST"),
    }
}

async fn core_check(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() {
        return Json(json!({"hasUpdate": false, "local": "bundled", "remote": "bundled", "bundled": true}));
    }
    let client = reqwest::Client::builder().timeout(Duration::from_secs(30)).build().unwrap();
    let remote = core_manager::fetch_latest(&client, &state.events).await.unwrap_or_default();
    let local = tokio::fs::read_to_string(state.app_dir.join("LATEST"))
        .await.unwrap_or_default().trim().to_string();
    let has_update = !remote.is_empty() && remote != local;
    Json(json!({"hasUpdate": has_update, "local": local, "remote": remote}))
}

async fn core_download_async(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() { return err(409, "Ядра обновляются вместе с backend"); }
    if *state.core_downloading.lock() { return err(409, "already downloading"); }
    *state.core_downloading.lock() = true;

    let state2 = state.clone();
    tokio::spawn(async move {
        state2.events.emit(Event::progress("core_download", 0));
        let client = reqwest::Client::builder().timeout(Duration::from_secs(60)).build().unwrap();
        if let Some(version) = core_manager::fetch_latest(&client, &state2.events).await {
            state2.events.emit(Event::progress("core_download", 20));
            match core_manager::download_core(&client, &version, &state2.core_path, &state2.events).await {
                Ok(_) => {
                    let _ = tokio::fs::write(state2.app_dir.join("LATEST"), &version).await;
                    state2.events.emit(Event::progress("core_download", 100));
                }
                Err(e) => { state2.events.emit(Event::error(e.to_string())); }
            }
        }
        *state2.core_downloading.lock() = false;
    });

    Json(json!({"ok": true, "async": true})).into_response()
}

async fn core_download_sync(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() { return err(409, "Ядра обновляются вместе с backend"); }
    if *state.core_downloading.lock() { return err(409, "already downloading"); }
    *state.core_downloading.lock() = true;
    let client = reqwest::Client::builder().timeout(Duration::from_secs(60)).build().unwrap();
    let version = match core_manager::fetch_latest(&client, &state.events).await {
        Some(v) => v, None => { *state.core_downloading.lock() = false; return err(500, "cannot fetch LATEST"); }
    };
    let result = core_manager::download_core(&client, &version, &state.core_path, &state.events).await;
    *state.core_downloading.lock() = false;
    match result {
        Ok(_) => {
            let _ = tokio::fs::write(state.app_dir.join("LATEST"), &version).await;
            Json(json!({"ok": true, "version": version})).into_response()
        }
        Err(e) => err(500, e.to_string()),
    }
}

async fn core_path(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() {
        return Json(json!({"path": "", "bundled": true}));
    }
    Json(json!({"path": state.core_path.to_string_lossy()}))
}

async fn core_protocols() -> impl IntoResponse {
    Json(json!(core_manager::supported_protocols()))
}

async fn core_delete(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if bundled_cores::available() { return err(409, "Нельзя удалить встроенное ядро"); }
    let _ = tokio::fs::remove_file(&state.core_path).await;
    Json(json!({"ok": true})).into_response()
}

async fn update_check(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let client = reqwest::Client::builder().timeout(Duration::from_secs(15)).build().unwrap();
    let url = "https://api.github.com/repos/Endlad2/LaLune/releases/latest";
    let resp = client.get(url)
        .header("User-Agent", core_manager::USER_AGENT_BROWSER)
        .header("Accept", "application/vnd.github+json")
        .send().await;
    let remote_tag = match resp {
        Ok(r) => r.json::<Value>().await.ok()
            .and_then(|v| v.get("tag_name").and_then(|x| x.as_str()).map(String::from))
            .unwrap_or_default(),
        Err(_) => String::new(),
    };
    let local = "1.1.15";
    let has_update = !remote_tag.is_empty() && remote_tag != local;
    let _ = &state;
    Json(json!({"hasUpdate": has_update, "remoteTag": remote_tag, "localVersion": local}))
}

async fn update_url() -> impl IntoResponse {
    Json(json!({"url": "https://github.com/Endlad2/LaLune/releases/latest"}))
}

async fn vk_state(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!(vk::token_state(&state.app_dir)))
}

async fn vk_login(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let _ = state;
    Json(json!({"ok": true, "needsUi": true, "authUrl": vk::auth_url()})).into_response()
}

#[derive(Deserialize)]
struct VkSubmitBody { token: String }

async fn vk_submit(State(state): State<Arc<AppState>>, Json(body): Json<VkSubmitBody>) -> impl IntoResponse {
    let token = body.token.trim();
    if token.is_empty() || token.len() > 4096 || token.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return err(400, "Некорректный VK-токен");
    }
    match vk::save_token(&state.app_dir, token) {
        Ok(_) => { state.log("[VK] token saved via /vk/token/submit"); Json(json!({"ok": true})).into_response() }
        Err(e) => err(500, format!(
            "Не удалось сохранить VK-токен на OpenWrt ({}): {e:#}",
            state.app_dir.display()
        )),
    }
}

async fn vk_validate(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    match vk::read_token(&state.app_dir) {
        Some(t) => match vk::validate_token(&t).await {
            Ok(true) => Json(json!({"valid": true, "message": ""})).into_response(),
            Ok(false) => Json(json!({"valid": false, "message": "invalid token"})).into_response(),
            Err(e) => Json(json!({"valid": false, "message": e.to_string()})).into_response(),
        },
        None => Json(json!({"valid": false, "message": "no token"})).into_response(),
    }
}

async fn vk_cancel() -> impl IntoResponse { Json(json!({"ok": true})) }

async fn vk_delete(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let _ = vk::delete_token(&state.app_dir);
    state.log("[VK] token deleted");
    Json(json!({"ok": true}))
}

#[derive(Deserialize)]
struct VkCallsStartBody {
    workers: Option<i32>,
    #[serde(rename = "autoApiWorkers")] auto_api_workers: Option<i32>,
}

async fn vk_calls_start(State(state): State<Arc<AppState>>, Json(body): Json<VkCallsStartBody>) -> impl IntoResponse {
    let token = match vk::read_token(&state.app_dir) { Some(t) => t, None => return err(400, "no VK token") };
    let settings = state.settings.read().clone();
    let workers = body.workers.unwrap_or_else(|| core_manager::effective_workers(&settings));
    let auto_api_workers = body.auto_api_workers.unwrap_or(settings.auto_api_workers);
    let count = vk::call_count_for_workers(workers, auto_api_workers);
    let client = vk::VkApiClient::new(token);
    let mut hashes = Vec::new();
    let mut call_ids = Vec::new();

    for slot in 0..count {
        if slot > 0 {
            let delay = if count <= 4 { 80 } else { 202 };
            tokio::time::sleep(Duration::from_millis(delay)).await;
        }
        let result = client.start_call().await;
        if result.is_success() {
            hashes.push(result.hash.clone()); call_ids.push(result.call_id.clone());
        } else if result.token_invalid() {
            return err(401, "VK token invalid");
        }
    }

    if hashes.is_empty() { return err(500, "no calls created"); }
    Json(json!({"hashes": hashes, "callIds": call_ids})).into_response()
}

#[derive(Deserialize)]
struct VkCallsStopBody { #[serde(rename = "callIds")] call_ids: Vec<String> }

async fn vk_calls_stop(State(state): State<Arc<AppState>>, Json(body): Json<VkCallsStopBody>) -> impl IntoResponse {
    let token = match vk::read_token(&state.app_dir) { Some(t) => t, None => return err(400, "no VK token") };
    let client = vk::VkApiClient::new(token);
    let mut finished = 0;
    for id in body.call_ids { if client.force_finish(&id).await { finished += 1; } }
    Json(json!({"finished": finished})).into_response()
}

async fn vk_calls_stop_all(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let _ = state; Json(json!({"finished": 0}))
}

async fn vk_calls_active() -> impl IntoResponse { Json(json!({"callIds": []})) }

async fn st_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let running = *state.smarttunnel_running.lock();
    let lua_available = state.lua().is_some();
    Json(json!({ "running": running, "luaAvailable": lua_available }))
}

async fn st_start(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    *state.smarttunnel_running.lock() = true;
    state.log("[SMART-TUNNEL] start");
    if let Some(lua) = state.lua() { lua.on_connect(); }
    Json(json!({"ok": true}))
}

async fn st_stop(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    *state.smarttunnel_running.lock() = false;
    state.log("[SMART-TUNNEL] stop");
    if let Some(lua) = state.lua() { lua.on_disconnect(); }
    Json(json!({"ok": true}))
}

async fn st_reload(State(state): State<Arc<AppState>>) -> axum::response::Response {
    state.log("[SMART-TUNNEL] reload");
    match state.init_lua() {
        Ok(_) => Json(json!({"ok": true})).into_response(),
        Err(e) => err(500, format!("lua reload failed: {e:#}")),
    }
}

async fn st_logs(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let logs = state.logs_snapshot();
    let filtered: Vec<String> = logs
        .into_iter()
        .filter(|l| l.starts_with("[SMART-TUNNEL]") || l.starts_with("[LUA]"))
        .collect();
    Json(json!(filtered))
}

async fn st_args() -> impl IntoResponse { Json(json!(Vec::<String>::new())) }
async fn st_args_put(Json(_body): Json<Value>) -> impl IntoResponse { Json(json!({"ok": true})) }

async fn platform_caps(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let socks5_port = *state.socks5_port.read();
    Json(json!({
        "canShowWebView": false,
        "canRunTun": true,
        "canAutoUpdate": false,
        "canSendNotifications": false,
        "canOpenExternalUrl": false,
        "os": "linux",
        "platform": "openwrt",
        "socks5Port": socks5_port,
    }))
}
async fn platform_open_url() -> impl IntoResponse { Json(json!({"ok": true})) }
async fn platform_notify() -> impl IntoResponse { Json(json!({"ok": true})) }
async fn platform_open_path() -> impl IntoResponse { Json(json!({"ok": true})) }
async fn platform_share() -> impl IntoResponse { Json(json!({"ok": true})) }

async fn debug_state(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let logs = state.logs_snapshot();
    let settings = state.settings.read().clone();
    let selected = state.selected_config.read().clone();
    let vpn_status = state.vpn.status(selected.as_ref().map(|c| c.id).unwrap_or(0));
    let socks5_port = *state.socks5_port.read();
    Json(json!({
        "settings": settings,
        "selectedConfig": selected,
        "vpnStatus": vpn_status,
        "logCount": logs.len(),
        "appDir": state.app_dir.to_string_lossy(),
        "luaAvailable": state.lua().is_some(),
        "socks5Port": socks5_port,
    }))
}

async fn debug_echo(Json(body): Json<Value>) -> impl IntoResponse { Json(body) }

async fn debug_config(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({
        "appDir": state.app_dir.to_string_lossy(),
        "configsPath": state.configs_path.to_string_lossy(),
        "settingsPath": state.settings_path.to_string_lossy(),
        "logsPath": state.logs_path.to_string_lossy(),
        "tokenPath": state.token_path.to_string_lossy(),
        "corePath": state.core_path.to_string_lossy(),
        "luaAvailable": state.lua().is_some(),
    }))
}

async fn debug_reload(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    if let Ok(data) = std::fs::read_to_string(&state.settings_path) {
        if let Ok(mut s) = serde_json::from_str::<crate::settings::Settings>(&data) {
            s.normalize();
            *state.settings.write() = s;
        }
    }
    Json(json!({"ok": true}))
}

async fn debug_lua(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({
        "available": state.lua().is_some(),
        "smarttunnel_running": *state.smarttunnel_running.lock(),
    }))
}

#[derive(Deserialize)]
struct LuaEvalBody { code: String }

async fn debug_lua_eval(
    State(state): State<Arc<AppState>>,
    Json(body): Json<LuaEvalBody>,
) -> axum::response::Response {
    let lua = match state.lua() {
        Some(l) => l,
        None => return err(500, "lua not initialized"),
    };
    match lua.eval_str(&body.code) {
        Ok(v) => Json(json!({"ok": true, "result": v})).into_response(),
        Err(e) => err(500, format!("lua error: {e:#}")),
    }
}

fn err(code: u16, msg: impl Into<String>) -> axum::response::Response {
    let status = StatusCode::from_u16(code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (status, Json(json!({"error": msg.into(), "code": code}))).into_response()
}
