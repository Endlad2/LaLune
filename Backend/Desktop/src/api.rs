// SPDX-License-Identifier: Apache-2.0
//
// HTTP API. Device ID хранится отдельно; /smarttunnel/* реально дёргают Lua.
//
// ВАЖНО (исправление E0308):
//   Любой handler, у которого есть `return err(...)` (возвращает
//   axum::response::Response), обязан в tail-выражении тоже вернуть
//   Response. Поэтому все успешные ветки заканчиваются
//   `.into_response()`.
//
//   Голый `Json(...)` в tail-позиции НЕ компилируется, если хоть одна
//   ветка возвращает `err(...)` — Rust выводит return type из первой
//   конкретной ветки.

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

use crate::config::{parse_link_for_protocol, ConfigItem};
use crate::core_manager::{self, CoreProcess};
use crate::events::Event;
use crate::protocol::{self, ProtocolKind};
use crate::state::{self, AppState};
use crate::vk;
use crate::vpn;

pub const CORE_PREFIX: &str = "[CORE] ";

pub fn router(state: Arc<AppState>) -> Router {
    let cors = CorsLayer::new()
        .allow_origin(Any)
        .allow_methods(Any)
        .allow_headers(Any);

    Router::new()
        .route("/ping", get(ping))
        .route("/version", get(version))
        .route("/events", get(sse_events))
        .route("/shutdown", post(shutdown))
        .route("/configs", get(configs_list).post(configs_create))
        .route("/configs/parse", post(configs_parse))
        .route("/subscriptions/soar", post(subscriptions_soar))
        .route("/configs/selected", get(selected_get).put(selected_set))
        .route(
            "/configs/:id",
            get(configs_get).put(configs_update).delete(configs_delete),
        )
        .route(
            "/settings",
            get(settings_get).put(settings_put).patch(settings_patch),
        )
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
        .route(
            "/tots/max/binding",
            get(max_binding_state).post(max_binding_open).delete(max_binding_clear),
        )
        .route("/logs", get(logs_all).delete(logs_clear))
        .route("/logs/tail", get(logs_tail))
        .route("/logs/stream", get(sse_logs))
        .route("/logs/export", get(logs_export))
        .route("/core/protocols", get(core_protocols))
        .route("/core/:proto/version", get(core_version_p))
        .route("/core/:proto/latest", get(core_latest_p))
        .route("/core/:proto/check", get(core_check_p))
        .route("/core/:proto/download", post(core_download_async_p))
        .route("/core/:proto/download/sync", post(core_download_sync_p))
        .route("/core/:proto/path", get(core_path_p))
        .route("/core/:proto", delete(core_delete_p))
        .route("/core/version", get(core_version_alias))
        .route("/core/latest", get(core_latest_alias))
        .route("/core/check", get(core_check_alias))
        .route("/core/download", post(core_download_async_alias))
        .route("/core/download/sync", post(core_download_sync_alias))
        .route("/core/path", get(core_path_alias))
        .route("/core", delete(core_delete_alias))
        .route("/update/check", get(update_check))
        .route("/update/url", get(update_url))
        .route("/vk/token/state", get(vk_state))
        .route("/vk/token/login", post(vk_login))
        .route("/vk/token/submit", post(vk_submit))
        .route("/vk/token/validate", get(vk_validate))
        .route("/vk/token/fetch/cancel", post(vk_cancel))
        .route("/vk/token/raw", get(vk_token_raw))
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

// ============================================================
//  Basic
// ============================================================

async fn ping(State(state): State<Arc<AppState>>) -> Json<Value> {
    Json(json!({
        "ok": true,
        "version": "1.1.15",
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "hostname": hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .unwrap_or_default(),
        "platform": "desktop",
        "uptime": state.uptime(),
    }))
}

async fn version() -> Json<Value> {
    // Injected by build.rs from the release tag selected by CI.
    let version = env!("LALUNE_VERSION");
    Json(json!({
        "api": 1,
        "backend": version,
        "core": "unknown",
        "ui": version,
    }))
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct SoarSubscriptionRequest {
    config: crate::soar::Profile,
    url: String,
}

async fn subscriptions_soar(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
    Json(request): Json<SoarSubscriptionRequest>,
) -> impl IntoResponse {
    // Desktop binds 127.0.0.1. Reject browser Origins and DNS-rebinding Hosts.
    if headers.contains_key(axum::http::header::ORIGIN) ||
        !headers.get(axum::http::header::HOST).and_then(|host| host.to_str().ok())
            .is_some_and(|host| host.parse::<std::net::SocketAddr>().is_ok_and(|addr| addr.ip().is_loopback())
                || host == "localhost" || host.strip_prefix("localhost:").is_some_and(|port| port.parse::<u16>().is_ok()))
    {
        return err(403, "Soar subscription fetch requires the local LaLune client");
    }
    if request.config.validate().is_err() {
        return err(400, "Invalid Soar profile");
    }
    let Ok(url) = crate::soar::subscription_url(&request.url) else {
        return err(400, "Invalid subscription URL");
    };
    let Some(binary) = state::soar_binary(&state.app_dir) else {
        return err(503, "Soar helper not installed");
    };
    match crate::soar::fetch(&binary, &request.config, url).await {
        Ok(text) => Json(json!({ "text": text })).into_response(),
        Err(error) => err(502, error.to_string()),
    }
}

async fn shutdown(State(state): State<Arc<AppState>>) -> Json<Value> {
    state.notify_shutdown();
    Json(json!({"ok": true}))
}

// ============================================================
//  SSE
// ============================================================

/// Current MAX binding. The account session is never returned: only the group
/// address the user picked, so the UI can show "Привязать"/"Изменить привязку".
async fn max_binding_state() -> impl IntoResponse {
    match protocol::max_binding() {
        Ok(None) => Json(json!({"ok": true, "bound": false})).into_response(),
        Ok(Some(group)) => Json(json!({
            "ok": true,
            "bound": true,
            "group_id": group,
            "group_url": format!("https://web.max.ru/{group}"),
        }))
        .into_response(),
        Err(error) => err(500, format!("cannot read MAX binding: {error}")),
    }
}

async fn max_binding_clear(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
) -> impl IntoResponse {
    if let Err(response) = local_desktop_api(&headers) {
        return response;
    }
    match protocol::max_binding_path() {
        Ok(path) => match std::fs::remove_file(&path) {
            Ok(()) => {
                state.log("[ToTS][MAX] привязка удалена");
                Json(json!({"ok": true})).into_response()
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                Json(json!({"ok": true})).into_response()
            }
            Err(error) => err(500, format!("cannot remove MAX binding: {error}")),
        },
        Err(error) => err(500, format!("cannot resolve MAX binding path: {error}")),
    }
}

fn local_desktop_api(headers: &axum::http::HeaderMap) -> Result<(), axum::response::Response> {
    let host = headers.get("host").and_then(|host| host.to_str().ok());
    if headers.contains_key("origin") || !matches!(host, Some("127.0.0.1:1062" | "localhost:1062")) {
        return Err(err(403, "MAX binding requires the local desktop API"));
    }
    Ok(())
}

async fn max_binding_open(
    State(state): State<Arc<AppState>>,
    headers: axum::http::HeaderMap,
) -> impl IntoResponse {
    if let Err(response) = local_desktop_api(&headers) {
        return response;
    }
    if !state.events.try_emit(Event::named("max_binding_open", json!({}))) {
        return err(503, "Open the LaLune desktop app first");
    }
    (axum::http::StatusCode::ACCEPTED, Json(json!({"ok": true}))).into_response()
}

async fn sse_events(
    State(state): State<Arc<AppState>>,
) -> Sse<impl Stream<Item = Result<SseEvent, Infallible>>> {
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

async fn sse_logs(
    State(state): State<Arc<AppState>>,
) -> Sse<impl Stream<Item = Result<SseEvent, Infallible>>> {
    let mut rx = state.events.subscribe();
    let stream = async_stream::stream! {
        loop {
            match rx.recv().await {
                Ok(Event::Log { line, .. }) => {
                    let data = serde_json::to_string(&json!({"line": line}))
                        .unwrap_or_default();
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

// ============================================================
//  Configs
// ============================================================

async fn configs_list(State(state): State<Arc<AppState>>) -> axum::response::Response {
    match state.configs.list() {
        Ok(v) => Json(json!(v)).into_response(),
        Err(e) => err(500, e.to_string()),
    }
}

async fn configs_get(
    State(state): State<Arc<AppState>>,
    Path(id): Path<i64>,
) -> axum::response::Response {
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

fn retired_protocol(id: &str) -> bool {
    matches!(ProtocolKind::from_id(id), Some(ProtocolKind::Wdtt | ProtocolKind::Mrtt))
}

fn active_config(config: ConfigItem) -> Result<ConfigItem, String> {
    if retired_protocol(&config.protocol) {
        return Err("Этот протокол больше не поддерживается".into());
    }
    Ok(config)
}

fn body_to_item(body: ConfigCreateBody) -> Result<ConfigItem, String> {
    let protocol = body.protocol.unwrap_or_else(|| "CSQTT".into());
    if let Some(link) = body.link.as_ref().filter(|l| !l.trim().is_empty()) {
        return parse_link_for_protocol(link, &protocol).map_err(|e| e.to_string()).and_then(active_config);
    }
    let mut c = ConfigItem::default();
    c.protocol = protocol;
    c.peer = body.peer.unwrap_or_default();
    c.password = body.password.unwrap_or_default();
    c.hashes = body.hashes.unwrap_or_default();
    c.name = body.name.unwrap_or_default();
    if c.name.is_empty() {
        c.name = c.peer.clone();
    }
    active_config(c)
}

async fn configs_create(
    State(state): State<Arc<AppState>>,
    Json(body): Json<ConfigCreateBody>,
) -> axum::response::Response {
    let config = match body_to_item(body) {
        Ok(c) => c,
        Err(e) => return err(400, e),
    };
    match state.configs.insert(&config) {
        Ok(id) => Json(json!({"id": id})).into_response(),
        Err(e) => err(500, e.to_string()),
    }
}

async fn configs_update(
    State(state): State<Arc<AppState>>,
    Path(id): Path<i64>,
    Json(body): Json<ConfigCreateBody>,
) -> axum::response::Response {
    let config = match body_to_item(body) {
        Ok(c) => c,
        Err(e) => return err(400, e),
    };
    match state.configs.update(id, &config) {
        Ok(_) => {
            let selected = state.selected_config.read().as_ref().map(|c| c.id) == Some(id);
            if selected {
                if let Ok(Some(updated)) = state.configs.get(id) {
                    *state.selected_config.write() = Some(updated);
                }
            }
            Json(json!({"ok": true})).into_response()
        }
        Err(e) => err(500, e.to_string()),
    }
}

async fn configs_delete(
    State(state): State<Arc<AppState>>,
    Path(id): Path<i64>,
) -> axum::response::Response {
    let was_selected = state.selected_config.read().as_ref().map(|c| c.id) == Some(id);
    match state.configs.delete(id) {
        Ok(_) => {
            if was_selected {
                *state.selected_config.write() = None;
                if let Err(e) = std::fs::remove_file(&state.selected_config_path) {
                    if e.kind() != std::io::ErrorKind::NotFound {
                        return err(500, e.to_string());
                    }
                }
            }
            Json(json!({"ok": true})).into_response()
        }
        Err(e) => err(500, e.to_string()),
    }
}

#[derive(Deserialize)]
struct ParseBody {
    link: String,
    protocol: Option<String>,
}

async fn configs_parse(Json(body): Json<ParseBody>) -> axum::response::Response {
    let protocol = body.protocol.unwrap_or_else(|| "CSQTT".into());
    match parse_link_for_protocol(&body.link, &protocol).map_err(|e| e.to_string()).and_then(active_config) {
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
struct SelectedSetBody {
    id: Option<i64>,
}

async fn selected_set(
    State(state): State<Arc<AppState>>,
    Json(body): Json<SelectedSetBody>,
) -> axum::response::Response {
    if let Some(id) = body.id {
        match state.configs.get(id) {
            Ok(Some(c)) => {
                if let Err(e) = std::fs::write(&state.selected_config_path, id.to_string()) {
                    return err(500, e.to_string());
                }
                *state.selected_config.write() = Some(c);
                Json(json!({"ok": true})).into_response()
            }
            Ok(None) => err(404, "config not found"),
            Err(e) => err(500, e.to_string()),
        }
    } else {
        match std::fs::remove_file(&state.selected_config_path) {
            Ok(()) => {},
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {},
            Err(e) => return err(500, e.to_string()),
        }
        *state.selected_config.write() = None;
        Json(json!({"ok": true})).into_response()
    }
}

// ============================================================
//  Settings
// ============================================================

async fn settings_get(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let s = state.settings.read().clone();
    let mut response = json!(s);
    response["dns_supported_types"] = json!(crate::dns_profile::MODES);
    response["dns_supported_protocols"] = json!([
        ProtocolKind::Csqtt, ProtocolKind::Csqttr, ProtocolKind::Rovs,
        ProtocolKind::Mrtt, ProtocolKind::Tots,
    ].into_iter().filter(|kind| crate::dns_profile::supports_dns(*kind)).map(|kind| kind.id()).collect::<Vec<_>>());
    Json(response)
}

async fn settings_for_proto(Path(proto): Path<String>) -> impl IntoResponse {
    let kind = ProtocolKind::from_id(&proto).unwrap_or(ProtocolKind::Csqtt);
    let mut keys = protocol::settings_keys_for(kind);
    let is_csqtt_219 = proto.trim().eq_ignore_ascii_case("CSQTT 2.1.9");
    if is_csqtt_219 {
        keys.push("deviceId");
    }
    Json(json!({
        "protocol": if is_csqtt_219 {
            "CSQTT 2.1.9"
        } else if proto.trim().eq_ignore_ascii_case("CSQTT 2.5.1") {
            "CSQTT 2.5.1"
        } else {
            kind.id()
        },
        "keys": keys,
        "linkPlaceholder": protocol::link_placeholder(kind),
    }))
}

async fn settings_put(
    State(state): State<Arc<AppState>>,
    Json(body): Json<Value>,
) -> axum::response::Response {
    let keep_dns = body.get("dns_profiles").is_none();
    let mut s: crate::settings::Settings = match serde_json::from_value(body) {
        Ok(s) => s,
        Err(e) => return err(400, e.to_string()),
    };
    if keep_dns { s.dns_profiles = state.settings.read().dns_profiles.clone(); }
    if let Err(e) = crate::dns_profile::validate_profiles(&s.dns_profiles) {
        return err(400, e.to_string());
    }
    s.normalize();
    // Device identity is managed by device_id.json, never by settings form payloads.
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, e.to_string());
    }
    Json(json!({"ok": true})).into_response()
}

async fn settings_patch(
    State(state): State<Arc<AppState>>,
    Json(body): Json<Value>,
) -> axum::response::Response {
    let mut s = state.settings.read().clone();
    if let Err(e) = s.merge_from_json(body) {
        return err(400, e.to_string());
    }
    if let Err(e) = crate::dns_profile::validate_profiles(&s.dns_profiles) {
        return err(400, e.to_string());
    }
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    if let Err(e) = state.save_settings() {
        return err(500, e.to_string());
    }
    Json(json!({"ok": true})).into_response()
}

async fn settings_reset(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let mut s = crate::settings::Settings::default();
    s.device_id = state.settings.read().device_id.clone();
    s.normalize();
    *state.settings.write() = s;
    let _ = state.save_settings();
    Json(json!({"ok": true}))
}

async fn settings_get_key(
    State(state): State<Arc<AppState>>,
    Path(key): Path<String>,
) -> axum::response::Response {
    let s = state.settings.read().clone();
    match s.get_field(&key) {
        Some(v) => Json(v).into_response(),
        None => err(404, "key not found"),
    }
}

async fn settings_put_key(
    State(state): State<Arc<AppState>>,
    Path(key): Path<String>,
    Json(body): Json<Value>,
) -> axum::response::Response {
    let mut s = state.settings.read().clone();
    if let Err(e) = s.set_field(&key, body) {
        return err(400, e.to_string());
    }
    if let Err(e) = crate::dns_profile::validate_profiles(&s.dns_profiles) {
        return err(400, e.to_string());
    }
    s.device_id = state.settings.read().device_id.clone();
    *state.settings.write() = s;
    let _ = state.save_settings();
    Json(json!({"ok": true})).into_response()
}

// ============================================================
//  Device
// ============================================================

async fn device_id(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!({ "deviceId": state.settings.read().device_id }))
}

async fn device_id_regenerate(State(state): State<Arc<AppState>>) -> axum::response::Response {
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
    let hostname = hostname::get()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_default();
    let cores = num_cpus::get();
    Json(json!({
        "os": std::env::consts::OS,
        "arch": std::env::consts::ARCH,
        "hostname": hostname,
        "cores": cores,
        "totalMemMb": 0,
        "deviceId": state.settings.read().device_id,
    }))
}

// ============================================================
//  VPN
// ============================================================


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
    let body = api
        .text()
        .await
        .map_err(|e| format!("cannot read Yandex Disk API response: {e}"))?;
    if !status.is_success() {
        return Err(format!("Yandex Disk API HTTP {}", status.as_u16()));
    }
    let json: Value = serde_json::from_str(&body)
        .map_err(|e| format!("invalid Yandex Disk API response: {e}"))?;
    let href = json.get("href").and_then(Value::as_str).unwrap_or("").trim();
    if !href.starts_with("https://") {
        return Err("Yandex Disk did not return a secure download URL".into());
    }

    let response = client
        .get(href)
        .send()
        .await
        .map_err(|e| format!("hash archive request failed: {e}"))?;
    if !response.status().is_success() {
        return Err(format!("hash archive HTTP {}", response.status().as_u16()));
    }
    const MAX_ARCHIVE: u64 = 32 * 1024 * 1024;
    if response.content_length().is_some_and(|n| n > MAX_ARCHIVE) {
        return Err("hash archive is too large".into());
    }
    let bytes = response
        .bytes()
        .await
        .map_err(|e| format!("cannot download hash archive: {e}"))?;
    if bytes.len() as u64 > MAX_ARCHIVE {
        return Err("hash archive is too large".into());
    }

    let mut zip = zip::ZipArchive::new(Cursor::new(bytes))
        .map_err(|e| format!("invalid ZIP archive: {e}"))?;
    let mut text = None;
    for i in 0..zip.len() {
        let mut entry = zip.by_index(i).map_err(|e| format!("cannot read ZIP entry: {e}"))?;
        if entry.is_dir() { continue; }
        let name = entry.name().replace('\\', "/");
        if !name.rsplit('/').next().unwrap_or("").eq_ignore_ascii_case("hashes.txt") {
            continue;
        }
        if entry.size() > 1024 * 1024 {
            return Err("hashes.txt is too large".into());
        }
        let mut value = String::new();
        entry
            .read_to_string(&mut value)
            .map_err(|e| format!("cannot read hashes.txt: {e}"))?;
        if value.len() > 1024 * 1024 {
            return Err("hashes.txt is too large".into());
        }
        text = Some(value);
        break;
    }
    let text = text.ok_or_else(|| "hashes.txt not found in ZIP".to_string())?;
    let mut hashes = Vec::new();
    for item in text
        .split(|c: char| c == ',' || c == '+' || c.is_whitespace())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if !hashes.iter().any(|existing: &String| existing == item) {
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
struct ConnectBody {
    #[serde(rename = "configId")]
    config_id: Option<i64>,
}

async fn stop_vk_calls(state: &Arc<AppState>, call_ids: Vec<String>) -> usize {
    if call_ids.is_empty() {
        return 0;
    }
    let token = match vk::read_token(&state.app_dir) {
        Some(token) => token,
        None => {
            state.log("[VK] cannot finish active calls: token is missing");
            return 0;
        }
    };
    let client = vk::VkApiClient::new(token);
    let mut finished = 0usize;
    for call_id in call_ids {
        if client.force_finish(&call_id).await {
            finished += 1;
        } else {
            state.log(format!("[VK] calls.forceFinish failed for {}", call_id));
        }
    }
    if finished > 0 {
        state.log(format!("[VK] finished {} active call(s)", finished));
    }
    finished
}

async fn stop_active_vk_calls(state: &Arc<AppState>) -> usize {
    let call_ids = {
        let mut active = state.active_vk_call_ids.lock();
        std::mem::take(&mut *active)
    };
    stop_vk_calls(state, call_ids).await
}

fn update_tots_metrics_from_line(state: &AppState, line: &str) {
    if let Some((workers, workers_target)) = vpn::parse_tots_worker_status(line) {
        state.vpn.update_tots_worker_counts(workers, workers_target);
    }
    if let Some(metrics) = vpn::parse_tots_status(line) {
        state.vpn.update_tots_metrics(metrics);
        state.events.emit(Event::named(
            "tots_stats",
            json!({
                "rxBytes": metrics.rx_bytes,
                "txBytes": metrics.tx_bytes,
                "workers": metrics.workers,
                "workersTarget": metrics.workers_target,
                "workersVk": metrics.workers_vk,
                "workersJazz": metrics.workers_jazz,
                "workersYaDocs": metrics.workers_ya_docs,
                "workersMailDocs": metrics.workers_mail_docs,
                "workersCups": metrics.workers_cups,
                "workersVkWorkspace": metrics.workers_vk_workspace,
                "workersMax": metrics.workers_max,
            }),
        ));
    }
}

/// Обновляет метрики WDTToR из строк лога ядра.
fn update_wdtt_metrics_from_line(state: &AppState, line: &str) {
    if let Some((active, up, down)) = vpn::parse_wdtt_stats(line) {
        let metrics = vpn::wdtt_metrics(active, up, down);
        state.vpn.update_tots_metrics(metrics);
        state.events.emit(Event::named(
            "wdtt_stats",
            json!({
                "rxBytes": metrics.rx_bytes,
                "txBytes": metrics.tx_bytes,
                "workers": metrics.workers,
                "workersTarget": metrics.workers_target,
            }),
        ));
    }
}

async fn vpn_connect(
    State(state): State<Arc<AppState>>,
    Json(body): Json<ConnectBody>,
) -> axum::response::Response {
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

async fn connect_profile(state: &Arc<AppState>, mut config: ConfigItem, _temporary: bool) -> axum::response::Response {
    let _operation = state.vpn.operation.lock().await;

    let kind = ProtocolKind::from_id(&config.protocol).unwrap_or(ProtocolKind::Csqtt);
    if retired_protocol(&config.protocol) {
        return err(400, "Этот протокол больше не поддерживается");
    }

    let dns_profile = state.settings.read().dns_profiles.get(&config.id.to_string()).cloned();
    if let Some(profile) = &dns_profile {
        if !crate::dns_profile::supports_dns(kind) {
            return err(400, "Для этого ядра DNS пока задаётся самим туннелем");
        }
        if let Err(e) = profile.validate() { return err(400, e.to_string()); }
    }

    state.vpn.stop().await;
    finish_vpn(&state).await;
    state.vpn.reset_stats();
    if kind == ProtocolKind::Soar {
        let Ok(profile) = crate::soar::Profile::from_link(&config.raw_link) else {
            return err(400, "Invalid Soar profile");
        };
        let Some(binary) = state::soar_binary(&state.app_dir) else {
            return err(503, "Soar helper not installed");
        };
        state.vpn.set_phase("connecting", "Подключение Soar");
        state.events.emit(Event::status_detail(false, "connecting", "Подключение Soar"));
        let (child, listen) = match crate::soar::start(&binary, &profile).await {
            Ok(session) => session,
            Err(error) => {
                state.vpn.set_phase("error", "Не удалось запустить Soar");
                return err(502, error.to_string());
            }
        };
        *state.vpn.active_config_id.lock() = config.id;
        let tunnel = match crate::soar_tunnel::Tunnel::spawn(
            child, listen, &profile.resolvers, state.vpn.clone(), state.events.clone(),
        ) {
            Ok(tunnel) => tunnel,
            Err(error) => {
                *state.vpn.active_config_id.lock() = 0;
                state.vpn.set_phase("error", "Не удалось создать TUN Soar");
                return err(502, error.to_string());
            }
        };
        *state.vpn.soar_tunnel.lock() = Some(tunnel);
        if !_temporary { *state.selected_config.write() = Some(config); }
        return Json(json!({ "ok": true, "status": "connecting" })).into_response();
    }
    // Remember how many backend log lines belonged to earlier sessions. They
    // are removed only after the new core proves that it is actually alive
    // (first "Активных > 0"), so failed connection attempts remain visible.
    let previous_log_count = state.logs.lock().len();
    let tots_config = if kind == ProtocolKind::Tots {
        match crate::protocol::parse_tots_uri(&config.raw_link) {
            Ok(parsed) => Some(parsed),
            Err(error) => return err(400, format!("invalid ToTS profile: {error}")),
        }
    } else {
        None
    };
    state.vpn.set_phase("connecting", "Подключение");
    state.events.emit(Event::status_detail(false, "connecting", "Подключение"));
    state.log(format!("[VPN] connecting to {} ({})", config.name, kind.id()));

    let core_path = state::core_path_for(&state.app_dir, &config.protocol);
    // On Apple Silicon, use the signed core bundled with this application when
    // the user has not installed a separate core. Keep 2.1.9 on its own path.
    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    let core_path = if !core_path.exists()
        && !config.protocol.trim().eq_ignore_ascii_case("CSQTT 2.1.9")
    {
        let filename = match kind {
            ProtocolKind::Csqtt => Some("csqtt-macos-arm64"),
            ProtocolKind::Csqttr => Some("csqttr-macos-arm64"),
            ProtocolKind::Rovs => None,
            // WDTToR и ToTS создают интерфейс сами и качаются как отдельные
            // ядра, поэтому рядом с исполняемым файлом их не ищем.
            ProtocolKind::Tots | ProtocolKind::Wdtt | ProtocolKind::Mrtt | ProtocolKind::Jorey | ProtocolKind::Soar => None,
        };
        filename
            .and_then(|name| std::env::current_exe().ok()?.parent().map(|p| p.join(name)))
            .filter(|path| path.is_file())
            .unwrap_or(core_path)
    } else {
        core_path
    };

    // Keep using a sibling MRTT executable from older installations when present.
    let core_path = if kind == ProtocolKind::Mrtt && !core_path.is_file() {
        state::install_bundled_core(&state.app_dir, kind.local_filename()).unwrap_or(core_path)
    } else {
        core_path
    };

    let needs_tots_update = if kind == ProtocolKind::Tots && cfg!(any(target_os = "linux", target_os = "windows")) {
        let local = tokio::fs::read_to_string(state.app_dir.join("LATEST.ToTS")).await.unwrap_or_default();
        local.trim() != core_manager::TOTS_CORE_VERSION
    } else {
        false
    };
    // MRTT обновляется из собственных релизов: ревизия (commit sha) пишется в
    // LATEST.MRTT. ⚠️ Сравнивать нужно с УДАЛЁННЫМ маркером, а не с пустотой:
    // проверка «локальный файл пуст» выполнялась один раз за установку, и
    // после первого скачивания клиент больше никогда не обновлялся — ни один
    // выпущенный фикс до пользователя не доходил. Сетевой отказ здесь не
    // повод отказывать в подключении: тогда остаётся то, что уже скачано.
    let needs_mrtt_update = if kind == ProtocolKind::Mrtt {
        let local = tokio::fs::read_to_string(state.app_dir.join("LATEST.MRTT"))
            .await
            .unwrap_or_default();
        let local = local.trim();
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(20))
            .build()
            .ok();
        let remote = match client {
            Some(client) => core_manager::fetch_latest_mrtt(&client, &state.events).await,
            None => None,
        };
        match remote.map(|value| value.trim().to_string()) {
            Some(remote) if !remote.is_empty() => local != remote,
            _ => local.is_empty(),
        }
    } else {
        false
    };
    let needs_rovs_update = kind == ProtocolKind::Rovs &&
        tokio::fs::read_to_string(state.app_dir.join("LATEST.RoVS")).await.unwrap_or_default().trim() != core_manager::ROVS_RELEASE;
    let needs_jorey_update = kind == ProtocolKind::Jorey
        && tokio::fs::read_to_string(latest_file_for(state, "Jorey")).await.unwrap_or_default().trim()
            != core_manager::JOREY_CORE_VERSION;
    if !core_path.is_file() || needs_tots_update || needs_mrtt_update || needs_rovs_update || needs_jorey_update {
        state.log(format!("[VPN] downloading {} core", kind.id()));
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(30))
            .build()
            .unwrap();

        match kind {
            ProtocolKind::Csqtt => {
                if config.protocol.trim().eq_ignore_ascii_case("CSQTT 2.1.9") {
                    if let Err(e) = core_manager::download_csqtt_219(
                        &client,
                        &core_path,
                        &state.events,
                    )
                    .await
                    {
                        return err(500, format!("download CSQTT 2.1.9 failed: {}", e));
                    }
                } else {
                    let version =
                        match core_manager::fetch_latest_csqtt(&client, &state.events).await {
                            Some(v) => v,
                            None => return err(500, "cannot fetch CSQTT LATEST"),
                        };
                    if let Err(e) =
                        core_manager::download_csqtt(&client, &version, &core_path, &state.events)
                            .await
                    {
                        return err(500, format!("download CSQTT failed: {}", e));
                    }
                }
            }
            ProtocolKind::Csqttr => {
                let version = match core_manager::fetch_latest_csqttr(&client, &state.events).await {
                    Some(v) => v,
                    None => return err(500, "cannot fetch CSQTTR LATEST"),
                };
                if let Err(e) = core_manager::download_csqttr(&client, &version, &core_path, &state.events).await {
                    return err(500, format!("download CSQTTR failed: {}", e));
                }
            }
            ProtocolKind::Rovs => {
                let version = match core_manager::fetch_latest_rovs(&client, &state.events).await {
                    Some(v) => v,
                    None => return err(500, "cannot fetch RoVS LATEST"),
                };
                if let Err(e) = core_manager::download_rovs(&client, &version, &core_path, &state.events).await {
                    return err(500, format!("download RoVS failed: {}", e));
                }
                let _ = tokio::fs::write(state.app_dir.join("LATEST.RoVS"), &version).await;
            }
            ProtocolKind::Tots => {
                if let Err(e) = core_manager::download_tots(&client, &core_path, &state.events).await {
                    if core_path.is_file() {
                        state.log(format!("[VPN] ToTS update failed; using installed core: {}", e));
                    } else {
                        return err(500, format!("download ToTS failed: {}", e));
                    }
                }
            }
            ProtocolKind::Wdtt => {
                if let Err(e) = core_manager::download_wdtt(&client, &core_path, &state.events).await {
                    return err(500, format!("download WDTToR failed: {}", e));
                }
            }
            ProtocolKind::Soar => unreachable!("Soar uses its bundled helper"),
            ProtocolKind::Jorey => {
                if let Err(error) = core_manager::download_jorey(&core_path, &state.events).await {
                    state.vpn.set_phase("error", "Не удалось скачать ядро Jorey");
                    return err(500, format!("download Jorey failed: {error}"));
                }
            }
            ProtocolKind::Mrtt => {
                if let Err(e) = core_manager::download_mrtt(&client, &core_path, &state.events).await {
                    if core_path.is_file() {
                        state.log(format!("[VPN] MRTT update failed; using installed core: {}", e));
                    } else {
                        return err(500, format!("download MRTT failed: {}", e));
                    }
                }
                if let Some(version) = core_manager::fetch_latest_mrtt(&client, &state.events).await {
                    let _ = tokio::fs::write(state.app_dir.join("LATEST.MRTT"), version).await;
                }
            }
        }
    }

    let mut settings = state.settings.read().clone();
    if kind == ProtocolKind::Rovs {
        settings = match settings.for_rovs() {
            Ok(settings) => settings,
            Err(error) => return err(400, format!("invalid RoVS settings: {error}")),
        };
    }

    // «Авто ВК»: ядро само получает хеши звонков через JS-авторизацию, но
    // токен ему нужно передать. Идёт он по stdin, а не аргументом: аргументы
    // процесса видны в `ps` любому пользователю системы, stdin — только ему.
    let vk_bootstrap = if kind.supports_auto_vk() && settings.auth_mode == "autoVk" {
        let Some(token) = crate::vk::read_token(&state.app_dir) else {
            return err(400, "Авторизуйтесь в ВК перед подключением");
        };
        match protocol::vk_account_bootstrap(&token) {
            Ok(data) => Some(data),
            Err(error) => return err(400, error.to_string()),
        }
    } else {
        None
    };

    let mut auto_api_call_ids: Vec<String> = Vec::new();

    if matches!(kind, ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs)
        && settings.auth_mode == "externalHashes"
    {
        if settings.external_hashes_url.trim().is_empty() {
            return err(400, "external hashes URL is empty");
        }
        state.log("[VPN] downloading external hashes from Yandex Disk");
        match fetch_external_hashes(&settings.external_hashes_url).await {
            Ok(hashes) => {
                let count = hashes.split(',').filter(|v| !v.is_empty()).count();
                settings.vk_hashes = hashes;
                config.hashes.clear();
                state.log(format!("[VPN] external hashes loaded ({count})"));
            }
            Err(message) => {
                state.log(format!("[VPN] external hashes failed: {message}"));
                return err(502, message);
            }
        }
    }

    let tots_auto_api = tots_config.as_ref().is_some_and(|parsed| {
        !matches!(parsed.provider.as_str(), "telemost" | "wb-chat" | "vk-workspace") || parsed.provider_data.get("vk").is_some()
    }) && settings.tots_vk_enabled
        && settings.tots_vk_auth_mode == "autoApi";
    // WDTToR: режим «АвтоAPI» создаёт звонки так же, как CSQTT, и подставляет
    // их хеши в settings.vk_hashes — оттуда их берёт build_wdtt_args.
    let wdtt_auto_api = kind == ProtocolKind::Wdtt
        && settings.wdtt_vk_auth_mode == "autoApi";
    if (matches!(kind, ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs)
        && settings.auth_mode == "autoApi") || tots_auto_api || wdtt_auto_api
    {
        let token = match vk::read_token(&state.app_dir) {
            Some(token) => token,
            None => return err(400, "Auto API requires VK token"),
        };
        let call_workers = match kind {
            ProtocolKind::Tots => settings.tots_workers,
            ProtocolKind::Wdtt => settings.wdtt_workers,
            ProtocolKind::Mrtt => settings.mrtt_workers,
            _ => settings.workers,
        };
        let count = vk::call_count_for_workers(call_workers, settings.auto_api_workers);
        let client = vk::VkApiClient::new(token);
        let mut hashes: Vec<String> = Vec::new();

        state.log(format!(
            "[VK] Auto API: requesting {} call(s) before core start",
            count
        ));
        for slot in 0..count {
            if slot > 0 {
                let delay = if count <= 4 { 80 } else { 202 };
                tokio::time::sleep(Duration::from_millis(delay)).await;
            }
            state.log(format!("[VK] calls.start {}/{}", slot + 1, count));
            let result = client.start_call().await;
            if result.is_success() {
                hashes.push(result.hash);
                auto_api_call_ids.push(result.call_id);
            } else if result.token_invalid() {
                let ids = std::mem::take(&mut auto_api_call_ids);
                stop_vk_calls(&state, ids).await;
                return err(401, "VK token invalid");
            } else {
                state.log(format!(
                    "[VK] calls.start failed for slot {}: {}",
                    slot + 1,
                    if result.error_message.is_empty() {
                        "unknown error"
                    } else {
                        result.error_message.as_str()
                    }
                ));
            }
        }

        if hashes.is_empty() {
            return err(500, "Auto API could not create any VK calls");
        }

        if kind == ProtocolKind::Tots {
            settings.tots_vk_call_links = hashes.iter()
                .map(|hash| format!("https://vk.ru/call/join/{}", hash))
                .collect::<Vec<_>>()
                .join("\n");
            state.log(format!(
                "[VK] Auto API: received {} call(s); passing join links to ToTS provider_data",
                hashes.len()
            ));
        } else {
            settings.vk_hashes = hashes.join(",");
            // Auto API hashes are session-scoped and must win over hashes stored in
            // the selected config. Clearing only this in-memory clone makes
            // build_args take settings.vk_hashes without modifying the saved config.
            config.hashes.clear();
            state.log(format!(
                "[VK] Auto API: received {} hash(es); passing them to {} via --vk",
                hashes.len(),
                kind.id()
            ));
        }
    }

    if kind == ProtocolKind::Tots && settings.tots_jazz_enabled && settings.tots_jazz_random_name {
        const JAZZ_NAMES: &[&str] = &[
            "Иван", "Владимир", "Алексей", "Михаил", "Александр", "Дмитрий",
            "Николай", "Сергей", "Андрей", "Павел", "Мария", "Анна",
            "Елена", "Ольга", "Наталья", "Ирина", "Дарья", "София",
        ];
        let seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
            .map(|v| v.as_nanos() as usize).unwrap_or(0);
        settings.tots_jazz_room_name = JAZZ_NAMES[seed % JAZZ_NAMES.len()].to_string();
        state.log(format!("[ToTS][Jazz] random room name: {}", settings.tots_jazz_room_name));
    }

    vpn::configure_bypass_routes(
        &state.vpn,
        &settings.ip_routing_mode,
        &settings.ip_routing_ips,
        &state.events,
    );
    let desktop_socks5_mode = settings.desktop_socks5_mode
        && matches!(kind, ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs);
    if desktop_socks5_mode && dns_profile.is_some() {
        let ids = std::mem::take(&mut auto_api_call_ids);
        stop_vk_calls(&state, ids).await;
        return err(400, "Профильный DNS применяется только в режиме TUN, не SOCKS5");
    }
    let share_socks5 = settings.share_vpn;

    // Every fresh core start gets a fresh core log. This is intentionally done
    // before spawn so reconnecting cannot expose stale readiness/stat lines.
    if let Err(e) = tokio::fs::write(&state.logs_path, b"").await {
        let ids = std::mem::take(&mut auto_api_call_ids);
        stop_vk_calls(&state, ids).await;
        return err(500, format!("cannot clear core log before start: {}", e));
    }

    let mut args = match core_manager::build_args(&config, &settings, vpn::CORE_LISTEN_PORT) {
        Ok(args) => args,
        Err(e) => {
            let ids = std::mem::take(&mut auto_api_call_ids);
            stop_vk_calls(&state, ids).await;
            return err(400, format!("cannot build {} arguments: {}", kind.id(), e));
        }
    };
    if kind == ProtocolKind::Jorey {
        args.extend(state.vpn.bypass_routes.lock().iter().cloned());
    }
    // Arguments may contain passwords, VK hashes, tokens and profile URLs.
    state.log(format!("[VPN] core starting ({} arguments)", args.len()));

    // MRTT в rawtun слушает unix-сокет по этому пути. Файл, оставшийся от
    // прошлой сессии, валит ListenUnix с "address already in use", и ядро
    // молча не получает TUN. Убираем до запуска, а не после.
    #[cfg(target_os = "linux")]
    if kind == ProtocolKind::Mrtt {
        // Каталог сокета живёт вне домашнего каталога: ядро работает под
        // отдельным UID и в ~/.la-lune получает permission denied.
        let dir = core_manager::mrtt_tun_socket_dir();
        if let Err(error) = std::fs::create_dir_all(&dir) {
            state.log(format!("[VPN] cannot create MRTT socket dir: {error}"));
        }
        let _ = std::fs::set_permissions(
            &dir,
            std::os::unix::fs::PermissionsExt::from_mode(0o700),
        );
        // Сокет от прошлой сессии не даст ядру сделать bind.
        let _ = std::fs::remove_file(core_manager::mrtt_tun_socket());
    }

    let wb_session = if settings.tots_wb_chat_enabled && tots_config.as_ref()
        .is_some_and(|parsed| parsed.provider_data.get("wb-chat").is_some())
    {
        let path = std::env::var_os("TOTS_WB_CHAT_SESSION_FILE")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| state.app_dir.join("session.wb-session"));
        if !path.is_file() {
            stop_vk_calls(&state, auto_api_call_ids).await;
            return err(400, "Войдите в ВБ Чат или импортируйте сессию в настройках ToTS");
        }
        Some(path)
    } else {
        None
    };

    #[cfg(target_os = "linux")]
    let stdin = match &tots_config {
        Some(parsed) => match crate::linux_tun::open_tots_fd(
            vpn::TOTS_TUN_NAME, &parsed.device_id, settings.tots_mtu.clamp(576, 1400) as u16,
            &state.events,
        ) {
            Ok((fd, _)) => std::process::Stdio::from(fd),
            Err(error) => {
                stop_vk_calls(&state, auto_api_call_ids).await;
                return err(500, format!("cannot open ToTS TUN: {error:#}"));
            }
        },
        None => std::process::Stdio::null(),
    };
    #[cfg(not(target_os = "linux"))]
    let stdin = std::process::Stdio::null();
    #[cfg(target_os = "macos")]
    let mut env = if kind == ProtocolKind::Tots {
        match crate::macos_tun::tots_egress_env() {
            Ok(env) => env,
            Err(error) => {
                stop_vk_calls(&state, auto_api_call_ids).await;
                return err(500, format!("cannot select ToTS underlay: {error:#}"));
            }
        }
    } else {
        Vec::new()
    };
    #[cfg(not(target_os = "macos"))]
    let mut env = Vec::new();
    // MAX работает через уже авторизованную страницу в профиле пользователя.
    // Бэкенд запущен от root с чужим HOME, поэтому профиль и привязку передаём
    // явно: иначе ядро открыло бы пустой профиль и не нашло вход.
    if kind == ProtocolKind::Tots {
        env.push(("NO_COLOR", "1".into()));
        let profile = state.app_dir.join("max-browser");
        if profile.is_dir() {
            env.push(("TOTS_MAX_PROFILE", profile.to_string_lossy().into_owned()));
        }
        let binding = state.app_dir.join("max-binding.json");
        if binding.is_file() {
            env.push(("TOTS_MAX_BINDING", binding.to_string_lossy().into_owned()));
        }
    }
    // MRTT: серверная привязка VK/MAX (grant из ссылки) либо личный MAX,
    // которому нужен max-turn.json со страницы MAX.
    if kind == ProtocolKind::Mrtt {
        if settings.mrtt_max_enabled && protocol::parse_mrtt_config(&config)
            .map(|link| link.bindings.is_none())
            .unwrap_or(false)
        {
            // Личный MAX: TURN пишет помощник со страницы MAX. Даём ему время
            // открыть страницу, иначе ядро стартует без учётных данных.
            if let Err(error) = crate::max_turn::wait_for_assignment(&state.app_dir, &state.events).await {
                stop_vk_calls(&state, auto_api_call_ids).await;
                return err(400, format!("MRTT: {error}"));
            }
        }
        match protocol::mrtt_env(&config, &settings, &state.app_dir) {
            Ok(entries) => env.extend(entries),
            Err(error) => {
                stop_vk_calls(&state, auto_api_call_ids).await;
                return err(400, format!("MRTT: {}", error));
            }
        }
    }
    if kind == ProtocolKind::Rovs { env.push(("ROVS_PASSWORD", config.password.clone())); }
    // Кадр авторизации ВК уходит по stdin, поэтому ему нужен канал.
    // Для ToTS stdin занят дескриптором TUN, но ToTS не поддерживает «Авто ВК»,
    // так что эти два случая не пересекаются.
    let stdin = if vk_bootstrap.is_some() || kind == ProtocolKind::Jorey {
        std::process::Stdio::piped()
    } else {
        stdin
    };
    let mut core = match CoreProcess::spawn(
        &core_path,
        &args,
        &state.logs_path,
        state.events.clone(),
        matches!(kind, ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs | ProtocolKind::Tots | ProtocolKind::Mrtt),
        stdin,
        env,
        wb_session.as_deref(),
    )
        .await
    {
        Ok(c) => c,
        Err(e) => {
            let ids = std::mem::take(&mut auto_api_call_ids);
            stop_vk_calls(&state, ids).await;
            return err(500, format!("spawn failed: {}", e));
        }
    };
    if kind == ProtocolKind::Jorey {
        use tokio::io::AsyncWriteExt as _;
        core.graceful_stdin_close = true;
        let written = if let Some(input) = core.child.stdin.as_mut() {
            tokio::time::timeout(Duration::from_secs(5), async {
                input.write_all(config.raw_link.as_bytes()).await?;
                input.write_all(b"\n").await
            }).await.is_ok_and(|result| result.is_ok())
        } else {
            false
        };
        if !written {
            let _ = core.kill().await;
            return err(500, "Не удалось передать профиль ядру Jorey");
        }
    }

    // Передаём кадр сразу после старта: ядро читает ровно одну строку.
    // Если запись не удалась, ядро останется без авторизации и молча не
    // получит хеши — лучше сказать это прямо и остановить запуск.
    if let Some(data) = vk_bootstrap {
        let written = match core.child.stdin.as_mut() {
            Some(input) => matches!(
                tokio::time::timeout(Duration::from_secs(5), async {
                    use tokio::io::AsyncWriteExt as _;
                    input.write_all(data.as_bytes()).await?;
                    input.flush().await
                })
                .await,
                Ok(Ok(()))
            ),
            None => false,
        };
        if !written {
            let _ = core.kill().await;
            let ids = std::mem::take(&mut auto_api_call_ids);
            stop_vk_calls(&state, ids).await;
            return err(
                500,
                format!("Не удалось передать авторизацию ВК ядру {}", kind.id()),
            );
        }
        state.log("[VK] авторизация передана ядру через stdin");
    }
    #[cfg(target_os = "linux")]
    state.vpn.core_uid.store(core.user.as_ref().map_or(0, |user| user.uid), std::sync::atomic::Ordering::Release);
    state.vpn.core_pid.store(core.child.id().unwrap_or(0), std::sync::atomic::Ordering::Release);
    *state.vpn.core_peer.lock() = config.peer.clone();
    *state.vpn.active_config_id.lock() = config.id;
    // Запоминаем, какой интерфейс создаёт ядро: по нему latency-проба
    // выбирает исходящий интерфейс, когда TUN не принадлежит LaLune.
    *state.vpn.core_tun_name.lock() = match kind {
        ProtocolKind::Tots => vpn::TOTS_TUN_NAME.to_string(),
        ProtocolKind::Wdtt => vpn::WDTT_TUN_NAME.to_string(),
        _ => String::new(),
    };
    *state.core.lock() = Some(core);
    if !auto_api_call_ids.is_empty() {
        *state.active_vk_call_ids.lock() = auto_api_call_ids;
    }

    if let Some(lua) = state.lua() {
        lua.on_connect();
    }

    let state2 = state.clone();
    let kind_for_watchdog = kind;
    let watchdog_timeout = match kind {
        // tots-client waits up to 45s + 5s per requested worker before its
        // own healthy-pool deadline. Give the subsequent TUN/route setup room.
        ProtocolKind::Tots => {
            Duration::from_secs((45 + settings.tots_workers.max(1) as u64 * 5).min(300) + 30)
        }
        // WDTToR поднимает по TURN-аллокации на воркер, затем DTLS и
        // WireGuard-хендшейк: на 9 воркерах это занимает до минуты.
        ProtocolKind::Wdtt => Duration::from_secs(180),
        // MRTT поднимает по TURN-аллокации на поток и ждёт DTLS/SRTP.
        ProtocolKind::Mrtt => Duration::from_secs(180),
        _ => Duration::from_secs(90),
    };
    let watchdog = tokio::spawn(async move {
        let deadline = tokio::time::Instant::now() + watchdog_timeout;
        let mut last_size = 0u64;
        let mut tun_ip: Option<String> = None;
        let mut tun_dns: Option<String> = None;
        let mut tun_mtu: Option<u16> = None;
        // Адреса TURN-серверов, которые ядро назвало в логе: их трафик нельзя
        // заворачивать в собственный туннель (см. vpn::parse_turn_hosts).
        let mut mrtt_turn_hosts: Vec<String> = Vec::new();
        let mut consecutive_active_ticks: i32 = 0;
        let mut tun_started = false;
        let mut previous_logs_cleared = false;
        let mut tots_ready = false;
        // WDTToR signals readiness through a __WDTT_EVENT__|READY| line.
        let mut wdtt_ready = false;
        let mut jorey_tun = None;
        let mut core_exited_before_ready = false;

        while tokio::time::Instant::now() < deadline && !tun_started {
            if core_stopped(&state2) {
                core_exited_before_ready = true;
                break;
            }

            if let Ok(meta) = tokio::fs::metadata(&state2.logs_path).await {
                if meta.len() > last_size {
                    if let Ok(content) = tokio::fs::read_to_string(&state2.logs_path).await {
                        let start = (last_size as usize).min(content.len());
                        let new_part = &content[start..];
                        // The core log writer appends the line and newline in
                        // separate writes. Consume only complete lines so a
                        // poll cannot discard half of a ToTS status record.
                        let complete_len = new_part.rfind('\n').map(|idx| idx + 1).unwrap_or(0);
                        for line in new_part[..complete_len].lines() {
                            if kind_for_watchdog == ProtocolKind::Tots {
                                // Do not treat a healthy worker pool as a live VPN:
                                // ToTS still has to open TUN and install its routes.
                                if vpn::is_tots_tun_connected(line) {
                                    tots_ready = true;
                                }
                                update_tots_metrics_from_line(&state2, line);
                            }
                            if kind_for_watchdog == ProtocolKind::Wdtt {
                                if vpn::is_wdtt_ready(line) {
                                    wdtt_ready = true;
                                }
                                update_wdtt_metrics_from_line(&state2, line);
                            }
                            if kind_for_watchdog == ProtocolKind::Jorey {
                                if let Some(name) = line.strip_prefix("JOREY_TUN_READY ") {
                                    jorey_tun = Some(name.to_string());
                                }
                            }
                            if let Some((ip, dns)) = vpn::parse_tunconf(line) {
                                tun_ip = Some(ip);
                                tun_dns = Some(dns);
                            }
                            if kind_for_watchdog == ProtocolKind::Mrtt {
                                for host in vpn::parse_turn_hosts(&line) {
                                    if !mrtt_turn_hosts.iter().any(|known| known == &host) {
                                        mrtt_turn_hosts.push(host);
                                    }
                                }
                                if let Some((ip, dns, mtu)) = vpn::parse_mrtt_rawconf(line) {
                                    tun_ip = Some(ip);
                                    tun_dns = Some(dns);
                                    tun_mtu = Some(mtu);
                                }
                            }
                            if let Some((active, _traffic)) = vpn::parse_stats(line) {
                                if active > 0 {
                                    if !previous_logs_cleared {
                                        let removed = {
                                            let mut logs = state2.logs.lock();
                                            let count = previous_log_count.min(logs.len());
                                            if count > 0 {
                                                logs.drain(..count);
                                            }
                                            count
                                        };
                                        previous_logs_cleared = true;
                                        if removed > 0 {
                                            state2.log(format!(
                                                "[LOG] cleared {} line(s) from previous connection",
                                                removed
                                            ));
                                        }
                                    }
                                    consecutive_active_ticks += 1;
                                    if consecutive_active_ticks == 1 {
                                        state2.vpn.set_phase("checking", "Проверка...");
                                        state2.events.emit(Event::status_detail(
                                            false,
                                            "checking",
                                            "Проверка...",
                                        ));
                                    }
                                } else {
                                    if consecutive_active_ticks > 0 {
                                        state2.vpn.set_phase("connecting", "Подключение");
                                        state2.events.emit(Event::status_detail(
                                            false,
                                            "connecting",
                                            "Подключение",
                                        ));
                                    }
                                    consecutive_active_ticks = 0;
                                }
                            }
                        }
                        if complete_len > 0 {
                            last_size = start as u64 + complete_len as u64;
                        }
                    }
                }
            }

            let ready = match kind_for_watchdog {
                ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs => consecutive_active_ticks >= 3,
                ProtocolKind::Tots => tots_ready && (cfg!(target_os = "windows")
                    || state2.vpn.workers.load(std::sync::atomic::Ordering::Acquire) > 0),
                // WDTToR поднимает WireGuard и TUN сам; готовность приходит
                // событием READY от ядра либо первым активным воркером.
                ProtocolKind::Wdtt => wdtt_ready || consecutive_active_ticks >= 3,
                ProtocolKind::Jorey => jorey_tun.is_some(),
                ProtocolKind::Soar => false,
                // MRTT работает в packet-режиме: LaLune сама поднимает TUN,
                // готовность — первые активные потоки.
                ProtocolKind::Mrtt => consecutive_active_ticks >= 3,
            };

            if ready && !core_stopped(&state2) {
                let chosen_dns = if let Some(profile) = dns_profile.as_ref().filter(|_| !desktop_socks5_mode) {
                    let result = if profile.mode() == "dns" {
                        profile.plain_address()
                    } else {
                        async {
                            let args = profile.resolver_args().await?;
                            let config = lalune_dns::Config::from_args(args)?;
                            let resolver = lalune_dns::start(config).await?;
                            // Windows, macOS and Linux OS resolver settings
                            // take an address but not a nonstandard port.
                            let (stub, _) = crate::dns_stub::DnsStub::bind(53, resolver.addr).await
                                .map_err(|error| anyhow::anyhow!("Порт системного DNS 127.0.0.1:53 недоступен: {error}"))?;
                            state2.log(format!("[DNS] {:?} ready on {}", resolver.mode, resolver.addr));
                            *state2.vpn.dns_relay.lock() = Some((stub, resolver));
                            Ok::<_, anyhow::Error>(crate::dns_profile::LOOPBACK.to_string())
                        }.await
                    };
                    match result {
                        Ok(dns) => Some(dns),
                        Err(error) => {
                            state2.log(format!("[DNS] {error:#}"));
                            state2.events.emit(Event::error(format!("DNS: {error:#}")));
                            let _operation = state2.vpn.operation.lock().await;
                            finish_vpn(&state2).await;
                            state2.vpn.set_phase("error", "Не удалось запустить выбранный DNS");
                            return;
                        }
                    }
                } else { None };
                #[cfg(any(target_os = "linux", target_os = "macos"))]
                if kind_for_watchdog == ProtocolKind::Tots {
                    let _operation = state2.vpn.operation.lock().await;
                    if core_stopped(&state2) { break; }
                    if let Err(error) = vpn::start_tots_routing(&state2.vpn, chosen_dns.as_deref().unwrap_or(vpn::DEFAULT_DNS), &state2.events) {
                        state2.log(format!("[VPN] ToTS routing failed: {error:#}"));
                        state2.events.emit(Event::error(format!("ToTS routing failed: {error:#}")));
                        finish_vpn(&state2).await;
                        return;
                    }
                }
                if matches!(kind_for_watchdog, ProtocolKind::Tots | ProtocolKind::Wdtt | ProtocolKind::Jorey) {
                    if let Some(name) = jorey_tun.take() {
                        *state2.vpn.core_tun_name.lock() = name;
                    }
                    state2.vpn.running.store(true, std::sync::atomic::Ordering::Release);
                    *state2.vpn.started_at.lock() = Some(std::time::Instant::now());
                    *state2.vpn.session_id.lock() = uuid::Uuid::new_v4().to_string();
                    state2.vpn.set_phase("connected", "Подключено");
                    state2.events.emit(Event::status_detail(true, "connected", "Подключено"));
                    state2.log(format!(
                        "[VPN] connected ({} owns the desktop TUN)",
                        kind_for_watchdog.id()
                    ));
                    tun_started = true;
                    continue;
                }
                let ip = tun_ip
                    .clone()
                    .unwrap_or_else(|| vpn::DEFAULT_TUN_IP.to_string());
                let dns = chosen_dns.or_else(|| tun_dns.clone())
                    .unwrap_or_else(|| vpn::DEFAULT_DNS.to_string());
                let mut mtu = tun_mtu.unwrap_or(vpn::TUN_MTU);
                if kind_for_watchdog == ProtocolKind::Rovs {
                    let safe = vpn::rovs_safe_mtu(mtu);
                    if safe != mtu {
                        state2.log(format!(
                            "[VPN] RoVS: MTU {} -> {} (RoVS transport compatibility)",
                            mtu, safe
                        ));
                    }
                    mtu = safe;
                }
                if kind_for_watchdog == ProtocolKind::Mrtt {
                    // Ядро заворачивает каждый пакет в RTP+AEAD (до 80 байт) и
                    // шлёт одной UDP-датаграммой; если это больше MTU канала,
                    // ядро отбивает запись с EMSGSIZE и uplink встаёт целиком.
                    #[cfg(target_os = "linux")]
                    {
                        let safe = vpn::mrtt_safe_mtu(mtu);
                        if safe != mtu {
                            state2.log(format!(
                                "[VPN] MRTT: MTU {} -> {} (physical link overhead)",
                                mtu, safe
                            ));
                        }
                        mtu = safe;
                    }
                }

                state2.log(format!(
                    "[VPN] TUN params: ip={} dns={} mtu={} (proto={})",
                    ip,
                    dns,
                    mtu,
                    kind_for_watchdog.id()
                ));

                // MRTT: соединения ядра к TURN-серверам VK/MAX обязаны идти мимо
                // туннеля. Иначе UDP до TURN попадает в собственный TUN, сервер
                // пересылает его обратно — соединение «есть», а интернета нет.
                // Приложение MRTT решает это тем же способом (исключает себя из VPN).
                if kind_for_watchdog == ProtocolKind::Mrtt && !mrtt_turn_hosts.is_empty() {
                    let mut routes = state2.vpn.bypass_routes.lock();
                    for host in &mrtt_turn_hosts {
                        let prefix = format!("{host}/32");
                        if !routes.iter().any(|existing| existing == &prefix) {
                            routes.push(prefix);
                        }
                    }
                    let count = routes.len();
                    drop(routes);
                    state2.log(format!(
                        "[VPN] MRTT: {} TURN host(s) excluded from the tunnel",
                        count
                    ));
                }

                {
                    let _operation = state2.vpn.operation.lock().await;
                    if core_stopped(&state2) { break; }

                    // MRTT на Linux работает в rawtun: TUN принадлежит ядру,
                    // LaLune только создаёт интерфейс и отдаёт дескриптор.
                    #[cfg(target_os = "linux")]
                    let mrtt_raw = kind_for_watchdog == ProtocolKind::Mrtt && !desktop_socks5_mode;
                    #[cfg(not(target_os = "linux"))]
                    let mrtt_raw = false;

                    let tunnel_result = if mrtt_raw {
                        #[cfg(target_os = "linux")]
                        {
                            vpn::start_mrtt_tun(
                                state2.vpn.clone(),
                                ip.clone(),
                                dns.clone(),
                                mtu,
                                core_manager::mrtt_tun_socket(),
                                state2.events.clone(),
                            )
                        }
                        #[cfg(not(target_os = "linux"))]
                        {
                            unreachable!()
                        }
                    } else if desktop_socks5_mode {
                        vpn::start_proxy_tun(
                            state2.vpn.clone(),
                            ip.clone(),
                            dns.clone(),
                            mtu,
                            state2.events.clone(),
                        )
                    } else {
                        vpn::start_tun(
                            state2.vpn.clone(),
                            ip.clone(),
                            dns.clone(),
                            mtu,
                            state2.events.clone(),
                        )
                    };

                    if let Err(e) = tunnel_result {
                        state2.log(format!("[VPN] tunnel start failed: {}", e));
                        state2
                            .events
                            .emit(Event::error(format!("tunnel start failed: {}", e)));
                        state2.vpn.set_phase("error", &format!("Ошибка запуска туннеля: {}", e));
                        finish_vpn(&state2).await;
                        return;
                    }

                    if desktop_socks5_mode {
                        match crate::socks5::start(state2.clone(), share_socks5) {
                            Ok(port) => state2.log(format!(
                                "[PROXY] tunneled SOCKS5 ready on {}:{}",
                                if share_socks5 { "0.0.0.0" } else { "127.0.0.1" },
                                port
                            )),
                            Err(e) => {
                                state2.log(format!("[PROXY] failed to start tunneled SOCKS5: {}", e));
                                state2.events.emit(Event::error(format!(
                                    "SOCKS5 start failed: {}",
                                    e
                                )));
                                finish_vpn(&state2).await;
                                return;
                            }
                        }
                    }
                }

                state2.vpn.set_phase("connected", "Подключено");
                state2.events.emit(Event::status_detail(true, "connected", "Подключено"));
                {
                    let settings = state2.settings.read().clone();
                    if let Some(previous) = state2.app_routing.lock().take() {
                        previous.stop();
                    }
                    match crate::app_routing::start(&settings.app_routing_mode, &settings.app_routing_apps) {
                        Ok(handle) => *state2.app_routing.lock() = Some(handle),
                        Err(error) => state2.log(format!("[ROUTING] app routing database failed: {error:#}")),
                    }
                }
                state2.log(if desktop_socks5_mode {
                    "[VPN] connected (SOCKS5 mode)"
                } else {
                    "[VPN] connected"
                });
                tun_started = true;

                // Проверяем не флаг «подключено», а саму сеть: поднятый TUN с
                // растущими счётчиками и без интернета — это ровно та ошибка,
                // которую иначе ищут часами. Печатаем один раз, в отдельном
                // потоке, чтобы не задерживать цикл наблюдения.
                let events_selftest = state2.events.clone();
                let logs_path = state2.logs_path.clone();
                std::thread::spawn(move || {
                    std::thread::sleep(std::time::Duration::from_secs(2));
                    let result = vpn::self_test_tunnel();
                    let line = format!("[VPN] self-test: {result}");
                    events_selftest.emit(Event::log(line.clone()));
                    use std::io::Write;
                    if let Ok(mut file) = std::fs::OpenOptions::new()
                        .create(true)
                        .append(true)
                        .open(&logs_path)
                    {
                        let _ = writeln!(file, "{line}");
                    }
                });
            }

            if !tun_started {
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
        }

        if !tun_started {
            let (message, phase_message) = if core_exited_before_ready {
                (
                    format!("[VPN] {} process exited before reporting TUN readiness; see the preceding [CORE] error", kind_for_watchdog.id()),
                    "Ядро завершилось до поднятия TUN",
                )
            } else {
                (
                    format!("[VPN] timeout waiting for {} readiness", kind_for_watchdog.id()),
                    "Таймаут проверки подключения",
                )
            };
            state2.log(message);
            state2.vpn.set_phase("error", phase_message);
            state2.events.emit(Event::status_detail(false, "error", phase_message));
        }

        if tun_started {
            while !core_stopped(&state2)
                && state2.vpn.running.load(std::sync::atomic::Ordering::Acquire)
            {
                // ToTS and Jorey own their TUN and report counters in the core log.
                if matches!(kind_for_watchdog, ProtocolKind::Tots | ProtocolKind::Jorey) {
                    if let Ok(meta) = tokio::fs::metadata(&state2.logs_path).await {
                        if meta.len() < last_size {
                            last_size = 0;
                        }
                        if meta.len() > last_size {
                            if let Ok(content) = tokio::fs::read_to_string(&state2.logs_path).await {
                                let start = (last_size as usize).min(content.len());
                                let new_part = &content[start..];
                                let complete_len = new_part.rfind('\n').map(|idx| idx + 1).unwrap_or(0);
                                for line in new_part[..complete_len].lines() {
                                    if kind_for_watchdog == ProtocolKind::Tots {
                                        update_tots_metrics_from_line(&state2, line);
                                    } else if let Some(data) = line.strip_prefix("JOREY_TRAFFIC ") {
                                        if let Some((rx, tx)) = data.split_once(' ') {
                                            if let (Ok(rx), Ok(tx)) = (rx.parse(), tx.parse()) {
                                                state2.vpn.rx_bytes.store(rx, std::sync::atomic::Ordering::Relaxed);
                                                state2.vpn.tx_bytes.store(tx, std::sync::atomic::Ordering::Relaxed);
                                            }
                                        }
                                    }
                                }
                                if complete_len > 0 {
                                    last_size = start as u64 + complete_len as u64;
                                }
                            }
                        }
                    }
                }
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
        }
        let _operation = state2.vpn.operation.lock().await;
        finish_vpn(&state2).await;
    });
    *state.vpn.watchdog.lock() = Some(watchdog);

    Json(json!({"ok": true, "status": "connecting"})).into_response()
}

fn core_stopped(state: &AppState) -> bool {
    let mut core = state.core.lock();
    match core.as_mut() {
        Some(core) => !matches!(core.child.try_wait(), Ok(None)),
        None => true,
    }
}

async fn finish_vpn(state: &Arc<AppState>) {
    if let Some(handle) = state.app_routing.lock().take() {
        handle.stop();
    }
    state.vpn.stop_tun().await;
    #[cfg(target_os = "windows")]
    if !state.core.lock().as_ref().is_some_and(|core| core.graceful_stdin_close) {
        vpn::cleanup_routes(&state.vpn, &state.events);
    }
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    state.vpn.proxy_routes.lock().clear();
    crate::socks5::stop(state);
    let core = { state.core.lock().take() };
    if let Some(mut core) = core { let _ = core.kill().await; }
    stop_active_vk_calls(state).await;
    state.vpn.set_phase("disconnected", "");
    state.events.emit(Event::status_detail(false, "disconnected", ""));
    if let Some(lua) = state.lua() { lua.on_disconnect(); }
}

async fn vpn_disconnect(State(state): State<Arc<AppState>>) -> Json<Value> {
    let _lifecycle = state.vpn.lifecycle.lock().await;
    disconnect_profile(&state).await
}

async fn disconnect_profile(state: &Arc<AppState>) -> Json<Value> {
    let _operation = state.vpn.operation.lock().await;
    state.vpn.set_phase("disconnecting", "Отключение...");
    state.events.emit(Event::status_detail(false, "disconnecting", "Отключение..."));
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
        (None, Some(link)) => match parse_link_for_protocol(&link, body.protocol.as_deref().unwrap_or("CSQTT")) {
            Ok(mut config) => { config.id = -1; config },
            Err(error) => return err(400, error.to_string()),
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
    // The Rust-managed TUN supplies its address; ToTS owns its interface
    // and does not populate tun_conf.
    let source = match state.vpn.tun_conf.lock().clone() {
        Some(conf) => match conf.ip.parse::<std::net::Ipv4Addr>() {
            Ok(source) => Some(source),
            Err(_) => return err(500, "invalid tunnel IPv4 address"),
        },
        None => None,
    };
    let target = std::net::SocketAddr::from(([1, 1, 1, 1], 443));
    if *state.socks5_port.read() != 0 {
        if let Err(error) = vpn::ensure_proxy_route(&state.vpn, target.ip(), &state.events) {
            return err(503, error.to_string());
        }
    }
    let socket = match vpn::latency_socket(&state.vpn, source) {
        Ok(socket) => socket,
        Err(error) => return err(503, error.to_string()),
    };
    let started = std::time::Instant::now();
    // Time a TCP handshake to a fixed public IPv4; no peer probing, DNS,
    // application payload, or fallback to the unprotected network.
    match tokio::time::timeout(Duration::from_secs(5), socket.connect(target)).await {
        Ok(Ok(_)) => Json(json!({"latencyMs": started.elapsed().as_millis().max(1) as u64})).into_response(),
        _ => err(504, "tunnel latency probe did not respond"),
    }
}

async fn vpn_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let selected_id = state
        .selected_config
        .read()
        .as_ref()
        .map(|c| c.id)
        .unwrap_or(0);
    let active_id = *state.vpn.active_config_id.lock();
    let cfg_id = if active_id != 0 { active_id } else { selected_id };
    let s = state.vpn.status(cfg_id);
    let stats = state.vpn.stats();
    let socks5_port = *state.socks5_port.read();
    let settings = state.settings.read();
    let socks5_host = if socks5_port == 0 {
        ""
    } else if settings.desktop_socks5_mode && settings.share_vpn {
        "0.0.0.0"
    } else {
        "127.0.0.1"
    };
    Json(json!({
        "state": s.state,
        "connected": s.connected,
        "uptimeSec": s.uptime_sec,
        "configId": s.config_id,
        "message": s.message,
        "since": s.since,
        "rxBytes": stats.rx_bytes,
        "txBytes": stats.tx_bytes,
        "rxRate": stats.rx_rate,
        "txRate": stats.tx_rate,
        "workers": stats.workers,
        "workersTarget": stats.workers_target,
        "workersVk": stats.workers_vk,
        "workersJazz": stats.workers_jazz,
        "workersYaDocs": stats.workers_ya_docs,
        "workersMailDocs": stats.workers_mail_docs,
        "workersCups": stats.workers_cups,
        "workersVkWorkspace": stats.workers_vk_workspace,
        "workersMax": stats.workers_max,
        "activeSessions": stats.active_sessions,
        "socks5Port": socks5_port,
        "socks5Host": socks5_host,
        "socks5Mode": settings.desktop_socks5_mode,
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
        "workers": s.workers,
        "workersTarget": s.workers_target,
        "workersVk": s.workers_vk,
        "workersJazz": s.workers_jazz,
        "workersYaDocs": s.workers_ya_docs,
        "workersMailDocs": s.workers_mail_docs,
        "workersCups": s.workers_cups,
        "workersVkWorkspace": s.workers_vk_workspace,
        "workersMax": s.workers_max,
        "socks5Port": socks5_port,
    }))
}

async fn vpn_tunconf(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let c = state.vpn.tun_conf.lock().clone();
    match c {
        Some(c) => Json(json!(c)).into_response(),
        None => Json(json!({})).into_response(),
    }
}

// ============================================================
//  Logs
// ============================================================

fn filter_logs(all: &[String], source: Option<&str>) -> Vec<String> {
    match source {
        Some("core") => all
            .iter()
            .filter(|l| l.starts_with(CORE_PREFIX))
            .cloned()
            .collect(),
        Some("backend") => all
            .iter()
            .filter(|l| !l.starts_with(CORE_PREFIX))
            .cloned()
            .collect(),
        _ => all.to_vec(),
    }
}

async fn logs_snapshot_with_core(state: &AppState) -> Vec<String> {
    let mut logs = state.logs_snapshot();
    if let Ok(content) = tokio::fs::read_to_string(&state.logs_path).await {
        logs.extend(
            content
                .lines()
                .filter(|line| !line.trim().is_empty())
                .map(|line| {
                    if line.starts_with(CORE_PREFIX) {
                        line.to_string()
                    } else {
                        format!("{}{}", CORE_PREFIX, line)
                    }
                }),
        );
    }
    logs
}

#[derive(Deserialize)]
struct LogsQuery {
    lines: Option<usize>,
    source: Option<String>,
}

async fn logs_all(
    State(state): State<Arc<AppState>>,
    Query(q): Query<LogsQuery>,
) -> impl IntoResponse {
    let logs = logs_snapshot_with_core(&state).await;
    let filtered = filter_logs(&logs, q.source.as_deref());
    Json(json!(filtered))
}

async fn logs_tail(
    State(state): State<Arc<AppState>>,
    Query(q): Query<LogsQuery>,
) -> impl IntoResponse {
    let n = q.lines.unwrap_or(100);
    let logs = logs_snapshot_with_core(&state).await;
    let filtered = filter_logs(&logs, q.source.as_deref());
    let start = filtered.len().saturating_sub(n);
    Json(json!(filtered[start..].to_vec()))
}

// ВАЖНО: у функции есть `return err(...)`, значит tail-выражение
// должно тоже быть Response — поэтому `.into_response()`.
async fn logs_clear(State(state): State<Arc<AppState>>) -> axum::response::Response {
    state.logs.lock().clear();

    // Обнуляем файл логов на диске (create = truncate, создаёт если нет).
    if let Err(e) = tokio::fs::File::create(&state.logs_path).await {
        return err(500, format!("failed to clear log file: {}", e));
    }

    Json(json!({"ok": true})).into_response()
}

async fn logs_export(
    State(state): State<Arc<AppState>>,
    Query(q): Query<LogsQuery>,
) -> impl IntoResponse {
    let logs = logs_snapshot_with_core(&state).await;
    let filtered = filter_logs(&logs, q.source.as_deref());
    let body = filtered.join("\n");
    (
        StatusCode::OK,
        [("content-type", "text/plain; charset=utf-8")],
        body,
    )
}

// ============================================================
//  Core
// ============================================================

async fn core_protocols() -> impl IntoResponse {
    Json(json!(core_manager::supported_protocols()))
}

fn latest_file_for(state: &AppState, protocol: &str) -> std::path::PathBuf {
    if protocol.trim().eq_ignore_ascii_case("CSQTT 2.1.9") {
        state.app_dir.join("LATEST.CSQTT-2.1.9")
    } else {
        let kind = ProtocolKind::from_id(protocol).unwrap_or(ProtocolKind::Csqtt);
        state.app_dir.join(match kind {
            ProtocolKind::Csqtt => "LATEST.Csqtt",
            ProtocolKind::Csqttr => "LATEST.Csqttr",
            ProtocolKind::Rovs => "LATEST.RoVS",
            ProtocolKind::Tots => "LATEST.ToTS",
            ProtocolKind::Wdtt => "LATEST.WDTToR",
            ProtocolKind::Mrtt => "LATEST.MRTT",
            ProtocolKind::Jorey => "LATEST.Jorey",
            ProtocolKind::Soar => "LATEST.Soar",
        })
    }
}

async fn core_version_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> impl IntoResponse {
    let latest_file = latest_file_for(&state, &proto);
    let version = tokio::fs::read_to_string(&latest_file)
        .await
        .unwrap_or_default()
        .trim()
        .to_string();
    Json(json!({"version": version}))
}

async fn core_latest_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> axum::response::Response {
    let kind = ProtocolKind::from_id(&proto).unwrap_or(ProtocolKind::Csqtt);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap();
    let v = if proto.trim().eq_ignore_ascii_case("CSQTT 2.1.9") {
        Some(core_manager::CSQTT_219_RELEASE.to_string())
    } else {
        match kind {
            ProtocolKind::Csqtt => {
                core_manager::fetch_latest_csqtt(&client, &state.events).await
            }
            ProtocolKind::Csqttr => {
                core_manager::fetch_latest_csqttr(&client, &state.events).await
            }
            ProtocolKind::Rovs => {
                core_manager::fetch_latest_rovs(&client, &state.events).await
            }
            ProtocolKind::Tots => Some(core_manager::TOTS_CORE_VERSION.to_string()),
            ProtocolKind::Wdtt => Some("latest".to_string()),
            ProtocolKind::Jorey => Some(core_manager::JOREY_CORE_VERSION.to_string()),
            ProtocolKind::Soar => Some(crate::soar::VERSION.to_string()),
            ProtocolKind::Mrtt => Some(
                core_manager::fetch_latest_mrtt(&client, &state.events)
                    .await
                    .unwrap_or_else(|| core_manager::MRTT_CORE_VERSION.to_string()),
            ),
        }
    };
    match v {
        Some(v) => Json(json!({"version": v})).into_response(),
        None => err(500, "cannot fetch LATEST"),
    }
}

async fn core_check_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> impl IntoResponse {
    let kind = ProtocolKind::from_id(&proto).unwrap_or(ProtocolKind::Csqtt);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap();
    let remote = if proto.trim().eq_ignore_ascii_case("CSQTT 2.1.9") {
        core_manager::CSQTT_219_RELEASE.to_string()
    } else {
        match kind {
            ProtocolKind::Csqtt => core_manager::fetch_latest_csqtt(&client, &state.events)
                .await
                .unwrap_or_default(),
            ProtocolKind::Csqttr => core_manager::fetch_latest_csqttr(&client, &state.events)
                .await
                .unwrap_or_default(),
            ProtocolKind::Rovs => core_manager::fetch_latest_rovs(&client, &state.events)
                .await
                .unwrap_or_default(),
            ProtocolKind::Tots => core_manager::TOTS_CORE_VERSION.to_string(),
            ProtocolKind::Wdtt => "latest".to_string(),
            ProtocolKind::Jorey => core_manager::JOREY_CORE_VERSION.to_string(),
            ProtocolKind::Soar => crate::soar::VERSION.to_string(),
            ProtocolKind::Mrtt => core_manager::fetch_latest_mrtt(&client, &state.events)
                .await
                .unwrap_or_else(|| core_manager::MRTT_CORE_VERSION.to_string()),
        }
    };
    let latest_file = latest_file_for(&state, &proto);
    let local = tokio::fs::read_to_string(&latest_file)
        .await
        .unwrap_or_default()
        .trim()
        .to_string();
    let has_update = !remote.is_empty() && remote != local;
    Json(json!({"hasUpdate": has_update, "local": local, "remote": remote}))
}

async fn core_download_async_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> axum::response::Response {
    if retired_protocol(&proto) {
        return err(400, "Этот протокол больше не поддерживается");
    }
    if *state.core_downloading.lock() {
        return err(409, "already downloading");
    }
    *state.core_downloading.lock() = true;

    let use_csqtt_219 = proto.trim().eq_ignore_ascii_case("CSQTT 2.1.9");
    let kind = ProtocolKind::from_id(&proto).unwrap_or(ProtocolKind::Csqtt);
    let state2 = state.clone();
    tokio::spawn(async move {
        state2.events.emit(Event::progress("core_download", 0));
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(60))
            .build()
            .unwrap();
        let dest = crate::state::core_path_for(&state2.app_dir, &proto);
        let latest_file = if use_csqtt_219 {
            state2.app_dir.join("LATEST.CSQTT-2.1.9")
        } else {
            match kind {
                ProtocolKind::Csqtt => state2.app_dir.join("LATEST.Csqtt"),
                ProtocolKind::Csqttr => state2.app_dir.join("LATEST.Csqttr"),
                ProtocolKind::Rovs => state2.app_dir.join("LATEST.RoVS"),
                ProtocolKind::Tots => state2.app_dir.join("LATEST.ToTS"),
                ProtocolKind::Wdtt => state2.app_dir.join("LATEST.WDTToR"),
                ProtocolKind::Mrtt => state2.app_dir.join("LATEST.MRTT"),
                ProtocolKind::Jorey => state2.app_dir.join("LATEST.Jorey"),
                ProtocolKind::Soar => state2.app_dir.join("LATEST.Soar"),
            }
        };

        match kind {
            ProtocolKind::Csqtt => {
                let version = if use_csqtt_219 {
                    Some(core_manager::CSQTT_219_RELEASE.to_string())
                } else {
                    core_manager::fetch_latest_csqtt(&client, &state2.events).await
                };
                if let Some(version) = version {
                    state2.events.emit(Event::progress("core_download", 20));
                    let download = if use_csqtt_219 {
                        core_manager::download_csqtt_219(
                            &client,
                            &dest,
                            &state2.events,
                        )
                        .await
                    } else {
                        core_manager::download_csqtt(&client, &version, &dest, &state2.events)
                            .await
                    };
                    match download {
                        Ok(_) => {
                            let saved_version = version;
                            let _ = tokio::fs::write(&latest_file, &saved_version).await;
                            state2.events.emit(Event::progress("core_download", 100));
                            state2.log(format!("[CORE] CSQTT updated to {}", saved_version));
                        }
                        Err(e) => {
                            state2.log(format!("[CORE] CSQTT download failed: {}", e));
                            state2.events.emit(Event::error(e.to_string()));
                        }
                    }
                }
            }
            ProtocolKind::Csqttr => {
                state2.events.emit(Event::progress("core_download", 20));
                match core_manager::fetch_latest_csqttr(&client, &state2.events).await {
                    Some(version) => match core_manager::download_csqttr(&client, &version, &dest, &state2.events).await {
                        Ok(_) => {
                            let _ = tokio::fs::write(&latest_file, &version).await;
                            state2.events.emit(Event::progress("core_download", 100));
                            state2.log(format!("[CORE] CSQTTR updated to {}", version));
                        }
                        Err(e) => {
                            state2.log(format!("[CORE] CSQTTR download failed: {}", e));
                            state2.events.emit(Event::error(e.to_string()));
                        }
                    },
                    None => state2.events.emit(Event::error("cannot fetch CSQTTR LATEST".to_string())),
                }
            }
            ProtocolKind::Rovs => {
                state2.events.emit(Event::progress("core_download", 20));
                match core_manager::fetch_latest_rovs(&client, &state2.events).await {
                    Some(version) => match core_manager::download_rovs(&client, &version, &dest, &state2.events).await {
                        Ok(_) => {
                            let _ = tokio::fs::write(&latest_file, &version).await;
                            state2.events.emit(Event::progress("core_download", 100));
                            state2.log(format!("[CORE] RoVS updated to {}", version));
                        }
                        Err(e) => {
                            state2.log(format!("[CORE] RoVS download failed: {}", e));
                            state2.events.emit(Event::error(e.to_string()));
                        }
                    },
                    None => state2.events.emit(Event::error("cannot fetch RoVS LATEST".to_string())),
                }
            }
            ProtocolKind::Tots => {
                state2.events.emit(Event::progress("core_download", 20));
                match core_manager::download_tots(&client, &dest, &state2.events).await {
                    Ok(_) => {
                        state2.events.emit(Event::progress("core_download", 100));
                        state2.log("[CORE] ToTS updated".to_string());
                    }
                    Err(e) => {
                        state2.log(format!("[CORE] ToTS download failed: {}", e));
                        state2.events.emit(Event::error(e.to_string()));
                    }
                }
            }
            ProtocolKind::Wdtt => {
                state2.events.emit(Event::progress("core_download", 20));
                match core_manager::download_wdtt(&client, &dest, &state2.events).await {
                    Ok(_) => {
                        let _ = tokio::fs::write(&latest_file, "latest").await;
                        state2.events.emit(Event::progress("core_download", 100));
                        state2.log("[CORE] WDTToR updated".to_string());
                    }
                    Err(e) => {
                        state2.log(format!("[CORE] WDTToR download failed: {}", e));
                        state2.events.emit(Event::error(e.to_string()));
                    }
                }
            }
            ProtocolKind::Soar => {
                if state::soar_binary(&state2.app_dir).is_some() {
                    state2.events.emit(Event::progress("core_download", 100));
                } else {
                    state2.events.emit(Event::error("Soar helper not installed; reinstall LaLune".to_string()));
                }
            }
            ProtocolKind::Jorey => {
                if let Err(error) = core_manager::download_jorey(&dest, &state2.events).await {
                    state2.log(format!("[CORE] Jorey download failed: {error}"));
                    state2.events.emit(Event::error(error.to_string()));
                }
            }
            ProtocolKind::Mrtt => {
                state2.events.emit(Event::progress("core_download", 20));
                match core_manager::download_mrtt(&client, &dest, &state2.events).await {
                    Ok(_) => {
                        let version = core_manager::fetch_latest_mrtt(&client, &state2.events)
                            .await
                            .unwrap_or_else(|| "latest".to_string());
                        let _ = tokio::fs::write(&latest_file, &version).await;
                        state2.events.emit(Event::progress("core_download", 100));
                        state2.log(format!("[CORE] MRTT updated to {}", version));
                    }
                    Err(e) => {
                        state2.log(format!("[CORE] MRTT download failed: {}", e));
                        state2.events.emit(Event::error(e.to_string()));
                    }
                }
            }
        }
        *state2.core_downloading.lock() = false;
    });

    Json(json!({"ok": true, "async": true})).into_response()
}

async fn core_download_sync_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> axum::response::Response {
    if retired_protocol(&proto) {
        return err(400, "Этот протокол больше не поддерживается");
    }
    if *state.core_downloading.lock() {
        return err(409, "already downloading");
    }
    *state.core_downloading.lock() = true;

    let use_csqtt_219 = proto.trim().eq_ignore_ascii_case("CSQTT 2.1.9");
    let kind = ProtocolKind::from_id(&proto).unwrap_or(ProtocolKind::Csqtt);
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(60))
        .build()
        .unwrap();
    let dest = crate::state::core_path_for(&state.app_dir, &proto);
    let latest_file = latest_file_for(&state, &proto);

    let result = match kind {
        ProtocolKind::Csqtt => {
            let version = if use_csqtt_219 {
                core_manager::CSQTT_219_RELEASE.to_string()
            } else {
                match core_manager::fetch_latest_csqtt(&client, &state.events).await {
                    Some(v) => v,
                    None => {
                        *state.core_downloading.lock() = false;
                        return err(500, "cannot fetch LATEST");
                    }
                }
            };
            let download = if use_csqtt_219 {
                core_manager::download_csqtt_219(&client, &dest, &state.events).await
            } else {
                core_manager::download_csqtt(&client, &version, &dest, &state.events).await
            };
            match download {
                Ok(_) => {
                    let saved_version = version;
                    let _ = tokio::fs::write(&latest_file, &saved_version).await;
                    Ok(saved_version)
                }
                Err(e) => Err(e),
            }
        }
        ProtocolKind::Csqttr => {
            match core_manager::fetch_latest_csqttr(&client, &state.events).await {
                Some(version) => match core_manager::download_csqttr(&client, &version, &dest, &state.events).await {
                    Ok(_) => {
                        let _ = tokio::fs::write(&latest_file, &version).await;
                        Ok(version)
                    }
                    Err(e) => Err(e),
                },
                None => Err(anyhow::anyhow!("cannot fetch CSQTTR LATEST")),
            }
        }
        ProtocolKind::Rovs => {
            match core_manager::fetch_latest_rovs(&client, &state.events).await {
                Some(version) => match core_manager::download_rovs(&client, &version, &dest, &state.events).await {
                    Ok(_) => {
                        let _ = tokio::fs::write(&latest_file, &version).await;
                        Ok(version)
                    }
                    Err(e) => Err(e),
                },
                None => Err(anyhow::anyhow!("cannot fetch RoVS LATEST")),
            }
        }
        ProtocolKind::Tots => {
            match core_manager::download_tots(&client, &dest, &state.events).await {
                Ok(_) => Ok(core_manager::TOTS_CORE_VERSION.to_string()),
                Err(e) => Err(e),
            }
        }
        ProtocolKind::Wdtt => {
            match core_manager::download_wdtt(&client, &dest, &state.events).await {
                Ok(_) => {
                    let _ = tokio::fs::write(&latest_file, "latest").await;
                    Ok("latest".to_string())
                }
                Err(e) => Err(e),
            }
        }
        ProtocolKind::Soar => state::soar_binary(&state.app_dir)
            .map(|_| crate::soar::VERSION.to_string())
            .ok_or_else(|| anyhow::anyhow!("Soar helper not installed; reinstall LaLune")),
        ProtocolKind::Jorey => core_manager::download_jorey(&dest, &state.events)
            .await.map(|()| core_manager::JOREY_CORE_VERSION.to_string()),
        ProtocolKind::Mrtt => {
            match core_manager::download_mrtt(&client, &dest, &state.events).await {
                Ok(_) => {
                    let version = core_manager::fetch_latest_mrtt(&client, &state.events)
                        .await
                        .unwrap_or_else(|| "latest".to_string());
                    let _ = tokio::fs::write(&latest_file, &version).await;
                    Ok(version)
                }
                Err(e) => Err(e),
            }
        }
    };

    *state.core_downloading.lock() = false;
    match result {
        Ok(v) => Json(json!({"ok": true, "version": v})).into_response(),
        Err(e) => err(500, e.to_string()),
    }
}

async fn core_path_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> impl IntoResponse {
    let p = crate::state::core_path_for(&state.app_dir, &proto);
    Json(json!({"path": p.to_string_lossy()}))
}

async fn core_delete_p(
    State(state): State<Arc<AppState>>,
    Path(proto): Path<String>,
) -> impl IntoResponse {
    let p = crate::state::core_path_for(&state.app_dir, &proto);
    let _ = tokio::fs::remove_file(&p).await;
    Json(json!({"ok": true}))
}

async fn core_version_alias(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let latest_file = state.app_dir.join("LATEST.Csqtt");
    let version = tokio::fs::read_to_string(&latest_file)
        .await
        .unwrap_or_default()
        .trim()
        .to_string();
    Json(json!({"version": version}))
}

async fn core_latest_alias(State(state): State<Arc<AppState>>) -> axum::response::Response {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap();
    match core_manager::fetch_latest_csqtt(&client, &state.events).await {
        Some(v) => Json(json!({"version": v})).into_response(),
        None => err(500, "cannot fetch LATEST"),
    }
}

async fn core_check_alias(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .unwrap();
    let remote = core_manager::fetch_latest_csqtt(&client, &state.events)
        .await
        .unwrap_or_default();
    let local = tokio::fs::read_to_string(state.app_dir.join("LATEST.Csqtt"))
        .await
        .unwrap_or_default()
        .trim()
        .to_string();
    let has_update = !remote.is_empty() && remote != local;
    Json(json!({"hasUpdate": has_update, "local": local, "remote": remote}))
}

async fn core_download_async_alias(state: State<Arc<AppState>>) -> axum::response::Response {
    core_download_async_p(state, Path("CSQTT".into())).await
}

async fn core_download_sync_alias(state: State<Arc<AppState>>) -> axum::response::Response {
    core_download_sync_p(state, Path("CSQTT".into())).await
}

async fn core_path_alias(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let p = crate::state::core_path_for(&state.app_dir, "CSQTT");
    Json(json!({"path": p.to_string_lossy()}))
}

async fn core_delete_alias(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let p = crate::state::core_path_for(&state.app_dir, "CSQTT");
    let _ = tokio::fs::remove_file(&p).await;
    Json(json!({"ok": true}))
}

// ============================================================
//  Update
// ============================================================

async fn update_check(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .unwrap();
    let url = "https://api.github.com/repos/Endlad2/LaLune/releases/latest";
    let resp = client
        .get(url)
        .header("User-Agent", core_manager::USER_AGENT_BROWSER)
        .header("Accept", "application/vnd.github+json")
        .send()
        .await;
    let remote_tag = match resp {
        Ok(r) => r
            .json::<Value>()
            .await
            .ok()
            .and_then(|v| v.get("tag_name").and_then(|x| x.as_str()).map(String::from))
            .unwrap_or_default(),
        Err(_) => String::new(),
    };
    // Compare against the version baked into the running binary. STABLE can lag
    // behind a just-published manual release, which previously caused false
    // positives such as installed=0.9.4 / available=0.9.4.
    let local = env!("LALUNE_VERSION").trim();
    let remote_cmp = remote_tag.trim().trim_start_matches('v');
    let local_cmp = local.trim_start_matches('v');
    let has_update = !remote_cmp.is_empty() && remote_cmp != local_cmp;
    let _ = &state;
    Json(json!({
        "hasUpdate": has_update,
        "remoteTag": remote_tag,
        "localVersion": local,
    }))
}

async fn update_url() -> impl IntoResponse {
    Json(json!({"url": "https://github.com/Endlad2/LaLune/releases/latest"}))
}

// ============================================================
//  VK
// ============================================================

async fn vk_state(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    Json(json!(vk::token_state(&state.app_dir)))
}

async fn vk_login(State(state): State<Arc<AppState>>) -> axum::response::Response {
    #[cfg(any(target_os = "linux", target_os = "windows"))]
    {
        match vk::launch_token_fetcher(&state.app_dir, state.events.clone()).await {
            Ok(_) => Json(json!({"ok": true, "needsUi": false})).into_response(),
            Err(e) => err(500, e.to_string()),
        }
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        let _ = &state;
        Json(json!({"ok": true, "needsUi": true, "authUrl": vk::auth_url()})).into_response()
    }
}

#[derive(Deserialize)]
struct VkSubmitBody {
    token: String,
}

async fn vk_submit(
    State(state): State<Arc<AppState>>,
    Json(body): Json<VkSubmitBody>,
) -> axum::response::Response {
    match vk::save_token(&state.app_dir, &body.token) {
        Ok(_) => {
            state.log("[VK] token saved via /vk/token/submit");
            Json(json!({"ok": true})).into_response()
        }
        Err(e) => err(500, e.to_string()),
    }
}

async fn vk_validate(State(state): State<Arc<AppState>>) -> axum::response::Response {
    match vk::read_token(&state.app_dir) {
        Some(t) => match vk::validate_token(&t).await {
            Ok(true) => Json(json!({"valid": true, "message": ""})).into_response(),
            Ok(false) => {
                Json(json!({"valid": false, "message": "invalid token"})).into_response()
            }
            Err(e) => {
                Json(json!({"valid": false, "message": e.to_string()})).into_response()
            }
        },
        None => Json(json!({"valid": false, "message": "no token"})).into_response(),
    }
}

async fn vk_token_raw(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let token = vk::read_token(&state.app_dir).unwrap_or_default();
    Json(json!({"token": token}))
}

async fn vk_cancel() -> impl IntoResponse {
    Json(json!({"ok": true}))
}

async fn vk_delete(State(state): State<Arc<AppState>>) -> axum::response::Response {
    let _ = vk::delete_token(&state.app_dir);
    state.log("[VK] token deleted");
    Json(json!({"ok": true})).into_response()
}

#[derive(Deserialize)]
struct VkCallsStartBody {
    workers: Option<i32>,
    #[serde(rename = "autoApiWorkers")]
    auto_api_workers: Option<i32>,
}

async fn vk_calls_start(
    State(state): State<Arc<AppState>>,
    Json(body): Json<VkCallsStartBody>,
) -> axum::response::Response {
    let token = match vk::read_token(&state.app_dir) {
        Some(t) => t,
        None => return err(400, "no VK token"),
    };
    let settings = state.settings.read().clone();
    let workers = body.workers.unwrap_or(settings.workers);
    let auto_api_workers = body
        .auto_api_workers
        .unwrap_or(settings.auto_api_workers);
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
            hashes.push(result.hash.clone());
            call_ids.push(result.call_id.clone());
        } else if result.token_invalid() {
            stop_vk_calls(&state, call_ids).await;
            return err(401, "VK token invalid");
        }
    }

    if hashes.is_empty() {
        return err(500, "no calls created");
    }
    state
        .active_vk_call_ids
        .lock()
        .extend(call_ids.iter().cloned());
    Json(json!({"hashes": hashes, "callIds": call_ids})).into_response()
}

#[derive(Deserialize)]
struct VkCallsStopBody {
    #[serde(rename = "callIds")]
    call_ids: Vec<String>,
}

async fn vk_calls_stop(
    State(state): State<Arc<AppState>>,
    Json(body): Json<VkCallsStopBody>,
) -> axum::response::Response {
    let token = match vk::read_token(&state.app_dir) {
        Some(t) => t,
        None => return err(400, "no VK token"),
    };
    let client = vk::VkApiClient::new(token);
    let mut finished = 0;
    for id in body.call_ids {
        if client.force_finish(&id).await {
            finished += 1;
            state.active_vk_call_ids.lock().retain(|active| active != &id);
        }
    }
    Json(json!({"finished": finished})).into_response()
}

async fn vk_calls_stop_all(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let finished = stop_active_vk_calls(&state).await;
    Json(json!({"finished": finished}))
}

async fn vk_calls_active(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let call_ids = state.active_vk_call_ids.lock().clone();
    Json(json!({"callIds": call_ids}))
}

// ============================================================
//  SmartTunnel — реальные вызовы Lua
// ============================================================

async fn st_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let running = *state.smarttunnel_running.lock();
    let lua_available = state.lua().is_some();
    Json(json!({
        "running": running,
        "luaAvailable": lua_available,
    }))
}

async fn st_start(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    *state.smarttunnel_running.lock() = true;
    state.log("[SMART-TUNNEL] start");
    if let Some(lua) = state.lua() {
        lua.on_connect();
    }
    Json(json!({"ok": true}))
}

async fn st_stop(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    *state.smarttunnel_running.lock() = false;
    state.log("[SMART-TUNNEL] stop");
    if let Some(lua) = state.lua() {
        lua.on_disconnect();
    }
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

async fn st_args() -> impl IntoResponse {
    Json(json!(Vec::<String>::new()))
}

async fn st_args_put(Json(_body): Json<Value>) -> impl IntoResponse {
    Json(json!({"ok": true}))
}

// ============================================================
//  Platform
// ============================================================

async fn platform_caps(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let socks5_port = *state.socks5_port.read();
    Json(json!({
        "canShowWebView": false,
        "canRunTun": true,
        "canAutoUpdate": false,
        "canSendNotifications": true,
        "canOpenExternalUrl": true,
        "os": std::env::consts::OS,
        "platform": "desktop",
        "socks5Port": socks5_port,
    }))
}

#[derive(Deserialize)]
struct OpenUrlBody {
    url: String,
}

async fn platform_open_url(Json(body): Json<OpenUrlBody>) -> impl IntoResponse {
    #[cfg(target_os = "linux")]
    {
        let _ = std::process::Command::new("xdg-open")
            .arg(&body.url)
            .spawn();
    }
    #[cfg(target_os = "windows")]
    {
        let _ = std::process::Command::new("cmd")
            .args(["/c", "start", "", &body.url])
            .spawn();
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        let _ = &body;
    }
    Json(json!({"ok": true}))
}

#[derive(Deserialize)]
struct NotifyBody {
    title: String,
    body: String,
}

async fn platform_notify(Json(body): Json<NotifyBody>) -> impl IntoResponse {
    #[cfg(target_os = "linux")]
    {
        let _ = std::process::Command::new("notify-send")
            .args([&body.title, &body.body])
            .spawn();
    }
    #[cfg(target_os = "windows")]
    {
        let script = format!(
            "[reflection.assembly]::loadwithpartialname('System.Windows.Forms'); \
             [System.Windows.Forms.MessageBox]::Show('{}', '{}')",
            body.body.replace('\'', " "),
            body.title.replace('\'', " ")
        );
        let _ = std::process::Command::new("powershell")
            .args(["-NoProfile", "-Command", &script])
            .spawn();
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        let _ = &body;
    }
    Json(json!({"ok": true}))
}

#[derive(Deserialize)]
struct OpenPathBody {
    path: String,
}

async fn platform_open_path(Json(body): Json<OpenPathBody>) -> impl IntoResponse {
    #[cfg(target_os = "linux")]
    {
        let _ = std::process::Command::new("xdg-open")
            .arg(&body.path)
            .spawn();
    }
    #[cfg(target_os = "windows")]
    {
        let _ = std::process::Command::new("explorer")
            .arg(&body.path)
            .spawn();
    }
    #[cfg(not(any(target_os = "linux", target_os = "windows")))]
    {
        let _ = &body;
    }
    Json(json!({"ok": true}))
}

#[derive(Deserialize)]
struct ShareBody {
    #[serde(default)]
    text: Option<String>,
    #[serde(default, rename = "filePath")]
    file_path: Option<String>,
}

async fn platform_share(Json(_body): Json<ShareBody>) -> impl IntoResponse {
    Json(json!({"ok": true}))
}

// ============================================================
//  Debug
// ============================================================

async fn debug_state(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let logs = state.logs_snapshot();
    let settings = state.settings.read().clone();
    let selected = state.selected_config.read().clone();
    let vpn_status = state
        .vpn
        .status(selected.as_ref().map(|c| c.id).unwrap_or(0));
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

async fn debug_echo(Json(body): Json<Value>) -> impl IntoResponse {
    Json(body)
}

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
struct LuaEvalBody {
    code: String,
}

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

// ============================================================
//  err()
// ============================================================

fn err(code: u16, msg: impl Into<String>) -> axum::response::Response {
    let status = StatusCode::from_u16(code).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (status, Json(json!({"error": msg.into(), "code": code}))).into_response()
}
