// SPDX-License-Identifier: Apache-2.0
//
// Настройки: Device ID передаётся только ядру CSQTT 2.1.9.

use serde::{Deserialize, Serialize};

pub const DEFAULT_WORKERS: i32 = 9;
pub const MIN_WORKERS: i32 = 1;
pub const MAX_WORKERS: i32 = 127;
pub const DEFAULT_AUTO_API_WORKERS: i32 = 9;
pub const MIN_AUTO_API_WORKERS: i32 = 9;
pub const MAX_AUTO_API_WORKERS: i32 = 27;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    // -------- CSQTT --------
    pub peer: String,
    pub vk_hashes: String,
    pub vk_js_token: String,
    pub device_id: String,
    pub password: String,
    pub obfs: String,
    pub fingerprint: String,
    pub client_ids: String,
    pub auth_mode: String,
    pub rovs_settings: serde_json::Map<String, serde_json::Value>,
    pub external_hashes_url: String,
    pub turn_transport: String,
    pub turn_host: String,
    pub turn_port: String,
    pub captcha_mode: String,
    pub vk_auth_mode: String,
    pub allow_hash_redistribution: bool,
    pub validate_vk_hashes: bool,

    // -------- Общие --------
    pub workers: i32,
    pub auto_api_workers: i32,

    // -------- ToTS --------
    pub tots_workers: i32,
    pub tots_mtu: i32,
    pub tots_relay_only: bool,
    pub tots_vk_enabled: bool,
    pub tots_jazz_enabled: bool,
    pub tots_ya_docs_enabled: bool,
    pub tots_mail_docs_enabled: bool,
    pub tots_cups_enabled: bool,
    pub tots_wb_chat_enabled: bool,
    /// MAX transport. Требует привязку аккаунта и группы (max-binding.json).
    pub tots_max_enabled: bool,
    pub tots_vk_percent: i32,
    pub tots_jazz_percent: i32,
    pub tots_ya_docs_percent: i32,
    pub tots_mail_docs_percent: i32,
    pub tots_cups_percent: i32,
    pub tots_wb_chat_percent: i32,
    pub tots_max_percent: i32,
    pub tots_vk_auth_mode: String,
    pub tots_vk_call_links: String,
    pub tots_vk_workspace_enabled: bool,
    pub tots_vk_workspace_percent: i32,
    pub tots_jazz_room_name: String,
    pub tots_jazz_random_name: bool,
    pub tots_jazz_data: String,
    pub tots_ya_docs_data: String,
    pub tots_mail_docs_data: String,
    pub tots_cups_data: String,

    // -------- WDTToR (WDTT) --------
    /// Число сессий-воркеров (кратно 9).
    pub wdtt_workers: i32,
    /// Режим обфускации: audio или video.
    pub wdtt_obfs: String,
    /// Как получать TURN-креды: manual (хеши из конфига) или autoApi (VK API).
    pub wdtt_vk_auth_mode: String,
    /// Локальный порт WireGuard-эндпоинта.
    pub wdtt_local_port: i32,
    /// Переопределение device id (пусто — из окружения/по умолчанию).
    pub wdtt_device_id: String,

    // -------- MRTT --------
    /// Число потоков Go-клиента (1..162, по 10 на группу/набор TURN).
    pub mrtt_workers: i32,
    /// Маскировка: audio или video.
    pub mrtt_obfs: String,
    /// Транспорт до TURN-relay: udp или tcp.
    pub mrtt_turn_transport: String,
    /// DNS для получения TURN: yandex/cloudflare/google/doh-*/operator/custom:IP.
    pub mrtt_go_dns: String,
    /// Как обходить капчу VK: auto, wv (WebView) или rjs.
    pub mrtt_captcha_mode: String,
    /// Переопределение device id (пусто — стабильный id LaLune).
    pub mrtt_device_id: String,
    /// Прямой режим без DTLS (RTP-obfs AEAD, сервер с -listen-direct).
    pub mrtt_notls: bool,
    /// Режим нового raw-IP MRTT: auto, dtls или wrap.
    pub mrtt_native_srtp: String,
    /// Свои TURN-адреса вместо адресов VK/MAX: IP или IP:порт через запятую.
    pub mrtt_turn_hosts: String,
    /// Личный аккаунт MAX: TURN берётся со страницы MAX (max-turn.json).
    pub mrtt_max_enabled: bool,
    /// Какая серверная привязка из mrtt:// ссылки используется: "" (из ссылки), vk или max.
    pub mrtt_binding_provider: String,


    // -------- Экспериментальное --------
    pub enable_smart_tunnel: bool,
    pub show_core_logs: bool,
    pub share_vpn: bool,
    /// Desktop-only: expose a SOCKS5 endpoint backed by the CSQTT/CSQTTR raw-IP UDP tunnel.
    #[serde(rename = "desktopSocks5Mode")]
    pub desktop_socks5_mode: bool,

    // -------- Split tunneling (Desktop) --------
    /// blacklist: listed IPv4/CIDR destinations bypass VPN.
    /// whitelist is preserved for API compatibility; desktop currently only applies blacklist.
    pub ip_routing_mode: String,
    pub ip_routing_ips: String,
    /// Per-application routing uses the shared settings names so an imported
    /// `.lalune-rules` file works on Android and desktop alike. Entries are
    /// process/window names (or numeric PIDs) on desktop.
    #[serde(rename = "androidAppRoutingMode")]
    pub app_routing_mode: String,
    #[serde(rename = "androidVpnApps")]
    pub app_routing_apps: Vec<String>,
    #[serde(rename = "dns_profiles")]
    pub dns_profiles: std::collections::BTreeMap<String, crate::dns_profile::DnsProfile>,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            peer: String::new(),
            vk_hashes: String::new(),
            vk_js_token: String::new(),
            device_id: String::new(),
            password: String::new(),
            obfs: "video".into(),
            fingerprint: "firefox".into(),
            client_ids: "8202606,6287487".into(),
            auth_mode: "manual".into(),
            rovs_settings: serde_json::Map::new(),
            external_hashes_url: String::new(),
            turn_transport: "udp".into(),
            turn_host: String::new(),
            turn_port: String::new(),
            captcha_mode: "auto".into(),
            vk_auth_mode: "vkcalls".into(),
            allow_hash_redistribution: false,
            validate_vk_hashes: false,

            workers: DEFAULT_WORKERS,
            auto_api_workers: DEFAULT_AUTO_API_WORKERS,

            tots_workers: 1,
            tots_mtu: 1200,
            tots_relay_only: false,
            tots_vk_enabled: true,
            tots_jazz_enabled: true,
            tots_ya_docs_enabled: true,
            tots_mail_docs_enabled: true,
            tots_cups_enabled: true,
            tots_wb_chat_enabled: true,
            tots_max_enabled: true,
            tots_vk_percent: 100,
            tots_jazz_percent: 0,
            tots_ya_docs_percent: 0,
            tots_mail_docs_percent: 0,
            tots_cups_percent: 0,
            tots_wb_chat_percent: 100,
            tots_max_percent: 100,
            tots_vk_auth_mode: "manual".into(),
            tots_vk_call_links: String::new(),
            tots_vk_workspace_enabled: true,
            tots_vk_workspace_percent: 100,
            tots_jazz_room_name: String::new(),
            tots_jazz_random_name: true,
            tots_jazz_data: String::new(),
            tots_ya_docs_data: String::new(),
            tots_mail_docs_data: String::new(),
            tots_cups_data: String::new(),
            wdtt_workers: 9,
            wdtt_obfs: "audio".into(),
            wdtt_vk_auth_mode: "manual".into(),
            wdtt_local_port: 9000,
            wdtt_device_id: String::new(),

            mrtt_workers: 9,
            mrtt_obfs: "audio".into(),
            mrtt_turn_transport: "udp".into(),
            mrtt_go_dns: "yandex".into(),
            mrtt_captcha_mode: "auto".into(),
            mrtt_device_id: String::new(),
            mrtt_notls: false,
            mrtt_native_srtp: "auto".into(),
            mrtt_turn_hosts: String::new(),
            mrtt_max_enabled: false,
            mrtt_binding_provider: String::new(),


            enable_smart_tunnel: false,
            show_core_logs: false,
            share_vpn: false,
            desktop_socks5_mode: false,
            ip_routing_mode: "blacklist".into(),
            ip_routing_ips: String::new(),
            app_routing_mode: "blacklist".into(),
            app_routing_apps: Vec::new(),
            dns_profiles: Default::default(),
        }
    }
}

impl Settings {
    /// Disposable connection settings: never mutate another protocol.
    pub fn for_rovs(&self) -> anyhow::Result<Self> {
        let mut values = serde_json::to_value(self)?;
        let defaults = serde_json::to_value(Self::default())?;
        let obj = values.as_object_mut().ok_or_else(|| anyhow::anyhow!("invalid settings"))?;
        for key in ["peer", "password", "vkHashes", "workers", "autoWorkers", "autoApiWorkers", "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds", "captchaMode", "vkAuthMode", "turnTransport", "turnHost", "turnPort", "validateVkHashes", "allowHashRedistribution", "enableSmartTunnel", "showCoreLogs", "shareVpn", "desktopSocks5Mode", "ipRoutingMode", "ipRoutingIps", "androidAppRoutingMode", "androidVpnApps", "androidAutoSleepTunnel"] {
            if let Some(value) = self.rovs_settings.get(key).or_else(|| defaults.get(key)) {
                obj.insert(key.to_string(), value.clone());
            }
        }
        for key in ["workers", "autoApiWorkers"] {
            if !self.rovs_settings.contains_key(key) { obj.insert(key.to_string(), serde_json::json!(10)); }
        }
        let workspace = obj.get("authMode").and_then(|v| v.as_str()) == Some("vkWorkspace");
        let mut result: Self = serde_json::from_value(values)?;
        result.normalize();
        result.workers = result.workers.clamp(5, 100);
        result.allow_hash_redistribution = false;
        result.validate_vk_hashes = false; // RoVS uses the flag for validation-only invocations.
        if workspace { result.auth_mode = "vkWorkspace".into(); }
        Ok(result)
    }

    pub fn normalize(&mut self) {
        if self.workers < MIN_WORKERS { self.workers = MIN_WORKERS; }
        if self.workers > MAX_WORKERS { self.workers = MAX_WORKERS; }

        if self.auto_api_workers < MIN_AUTO_API_WORKERS { self.auto_api_workers = MIN_AUTO_API_WORKERS; }
        if self.auto_api_workers > MAX_AUTO_API_WORKERS { self.auto_api_workers = MAX_AUTO_API_WORKERS; }
        self.tots_workers = self.tots_workers.clamp(1, 256);
        self.tots_mtu = self.tots_mtu.clamp(576, 1400);
        self.tots_vk_percent = self.tots_vk_percent.clamp(0, 100);
        self.tots_jazz_percent = self.tots_jazz_percent.clamp(0, 100);
        self.tots_ya_docs_percent = self.tots_ya_docs_percent.clamp(0, 100);
        self.tots_mail_docs_percent = self.tots_mail_docs_percent.clamp(0, 100);
        self.tots_cups_percent = self.tots_cups_percent.clamp(0, 100);
        self.tots_wb_chat_percent = self.tots_wb_chat_percent.clamp(0, 100);
        self.tots_max_percent = self.tots_max_percent.clamp(0, 100);
        self.tots_vk_workspace_percent = self.tots_vk_workspace_percent.clamp(0, 100);
        if self.tots_vk_auth_mode != "autoApi" { self.tots_vk_auth_mode = "manual".into(); }

        // WDTToR: воркеры кратны 9 (одна группа), обфускация — audio/video,
        // режим кредов — manual (хеши из конфига) или autoApi (VK API).
        self.wdtt_workers = self.wdtt_workers.clamp(9, 108);
        self.wdtt_workers = (self.wdtt_workers / 9) * 9;
        if self.wdtt_workers < 9 { self.wdtt_workers = 9; }
        if !matches!(self.wdtt_obfs.as_str(), "audio" | "video") { self.wdtt_obfs = "audio".into(); }
        if self.wdtt_vk_auth_mode != "autoApi" { self.wdtt_vk_auth_mode = "manual".into(); }
        self.wdtt_local_port = self.wdtt_local_port.clamp(1024, 65535);
        self.wdtt_device_id = self.wdtt_device_id.trim().to_string();

        // MRTT: 1..162 потока, маскировка audio/video, транспорт udp/tcp,
        // SRTP auto/dtls/wrap, привязка "" | vk | max.
        self.mrtt_workers = self.mrtt_workers.clamp(1, 162);
        if !matches!(self.mrtt_obfs.as_str(), "audio" | "video") {
            self.mrtt_obfs = "audio".into();
        }
        if !matches!(self.mrtt_turn_transport.as_str(), "udp" | "tcp") {
            self.mrtt_turn_transport = "udp".into();
        }
        if !matches!(self.mrtt_captcha_mode.as_str(), "auto" | "wv" | "rjs") {
            self.mrtt_captcha_mode = "auto".into();
        }
        if !matches!(self.mrtt_native_srtp.as_str(), "auto" | "dtls" | "wrap") {
            self.mrtt_native_srtp = "auto".into();
        }
        if !matches!(self.mrtt_binding_provider.as_str(), "" | "vk" | "max") {
            self.mrtt_binding_provider.clear();
        }
        self.mrtt_device_id = self.mrtt_device_id.trim().to_string();
        self.mrtt_turn_hosts = self.mrtt_turn_hosts.trim().to_string();
        self.mrtt_go_dns = self.mrtt_go_dns.trim().to_string();
        if self.mrtt_go_dns.is_empty() {
            self.mrtt_go_dns = "yandex".into();
        }

        if !matches!(self.auth_mode.as_str(), "manual" | "autoApi" | "autoVk" | "externalHashes") { self.auth_mode = "manual".into(); }
        self.external_hashes_url = self.external_hashes_url.trim().to_string();
        if self.turn_transport.is_empty() { self.turn_transport = "udp".into(); }
        if self.obfs.is_empty() { self.obfs = "video".into(); }
        if self.fingerprint.is_empty() { self.fingerprint = "firefox".into(); }
        if self.captcha_mode.is_empty() { self.captcha_mode = "auto".into(); }
        if self.vk_auth_mode.is_empty() { self.vk_auth_mode = "vkcalls".into(); }
        if self.client_ids.is_empty() { self.client_ids = "8202606,6287487".into(); }


        if self.ip_routing_mode != "whitelist" {
            self.ip_routing_mode = "blacklist".into();
        }
        if self.app_routing_mode != "whitelist" {
            self.app_routing_mode = "blacklist".into();
        }
        let mut seen = std::collections::HashSet::new();
        self.app_routing_apps = self.app_routing_apps.drain(..)
            .map(|name| name.trim().to_string())
            .filter(|name| !name.is_empty() && seen.insert(name.to_lowercase()))
            .collect();
    }

    pub fn merge_from_json(&mut self, value: serde_json::Value) -> anyhow::Result<()> {
        let mut base = serde_json::to_value(&*self)?;
        if let (Some(base_obj), Some(patch_obj)) = (base.as_object_mut(), value.as_object()) {
            for (k, v) in patch_obj {
                base_obj.insert(k.clone(), v.clone());
            }
        }
        let merged: Settings = serde_json::from_value(base)?;
        *self = merged;
        self.normalize();
        Ok(())
    }

    pub fn get_field(&self, key: &str) -> Option<serde_json::Value> {
        let v = serde_json::to_value(self).ok()?;
        v.get(key).cloned()
    }

    pub fn set_field(&mut self, key: &str, value: serde_json::Value) -> anyhow::Result<()> {
        let mut v = serde_json::to_value(&*self)?;
        if let Some(obj) = v.as_object_mut() {
            obj.insert(key.to_string(), value);
        }
        let new_settings: Settings = serde_json::from_value(v)?;
        *self = new_settings;
        self.normalize();
        Ok(())
    }
}
