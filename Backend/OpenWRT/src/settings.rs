// SPDX-License-Identifier: Apache-2.0
//
// Настройки OpenWRT. Device ID хранится отдельно и прокидывается через API.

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
    #[serde(rename = "dns_profiles")]
    pub dns_profiles: std::collections::BTreeMap<String, ProfileDns>,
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
    pub auto_workers: bool,
    pub auto_api_workers: i32,


    // -------- ToTS --------
    /// Число воркеров ToTS.
    pub tots_workers: i32,
    pub tots_mtu: i32,
    pub tots_relay_only: bool,
    /// Какие провайдеры включены.
    pub tots_vk_enabled: bool,
    pub tots_jazz_enabled: bool,
    pub tots_ya_docs_enabled: bool,
    pub tots_mail_docs_enabled: bool,
    pub tots_cups_enabled: bool,
    pub tots_wb_chat_enabled: bool,
    /// MAX: требует привязку аккаунта и группы (max-binding.json).
    pub tots_max_enabled: bool,
    /// Доли воркеров по провайдерам (нормализуются до 100).
    pub tots_vk_percent: i32,
    pub tots_jazz_percent: i32,
    pub tots_ya_docs_percent: i32,
    pub tots_mail_docs_percent: i32,
    pub tots_cups_percent: i32,
    pub tots_wb_chat_percent: i32,
    pub tots_max_percent: i32,
    /// Откуда брать VK-звонки: manual (из конфига) или autoApi.
    pub tots_vk_auth_mode: String,
    pub tots_vk_call_links: String,
    pub tots_vk_workspace_enabled: bool,
    pub tots_vk_workspace_percent: i32,
    pub tots_jazz_room_name: String,
    pub tots_jazz_random_name: bool,
    /// provider_data провайдеров, введённые вручную.
    pub tots_jazz_data: String,
    pub tots_ya_docs_data: String,
    pub tots_mail_docs_data: String,
    pub tots_cups_data: String,

    // -------- WDTToR (WDTT) --------
    /// Число сессий-воркеров (кратно 9).
    pub wdtt_workers: i32,
    /// Режим обфускации: audio или video.
    pub wdtt_obfs: String,
    /// Как получать хеши: manual (из конфига) или autoApi (VK API).
    pub wdtt_vk_auth_mode: String,
    /// Локальный порт WireGuard-эндпоинта.
    pub wdtt_local_port: i32,
    /// Переопределение device id.
    pub wdtt_device_id: String,

    // -------- Экспериментальное --------
    pub enable_smart_tunnel: bool,
    pub show_core_logs: bool,
    pub share_vpn: bool,
    /// Desktop UI compatibility: this flag is acted on only by the desktop backend,
    /// but OpenWRT persists it so switching API targets does not reset the toggle.
    #[serde(rename = "desktopSocks5Mode")]
    pub desktop_socks5_mode: bool,
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            dns_profiles: Default::default(),
            tots_workers: 8,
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
            auto_workers: false,
            auto_api_workers: DEFAULT_AUTO_API_WORKERS,


            enable_smart_tunnel: false,
            show_core_logs: false,
            share_vpn: false,
            desktop_socks5_mode: false,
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
        if self.tots_vk_auth_mode != "autoApi" {
            self.tots_vk_auth_mode = "manual".into();
        }

        // WDTToR: воркеры кратны 9 (одна группа), обфускация audio/video.
        self.wdtt_workers = self.wdtt_workers.clamp(9, 108);
        self.wdtt_workers = (self.wdtt_workers / 9) * 9;
        if self.wdtt_workers < 9 { self.wdtt_workers = 9; }
        if !matches!(self.wdtt_obfs.as_str(), "audio" | "video") {
            self.wdtt_obfs = "audio".into();
        }
        if self.wdtt_vk_auth_mode != "autoApi" {
            self.wdtt_vk_auth_mode = "manual".into();
        }
        self.wdtt_local_port = self.wdtt_local_port.clamp(1024, 65535);
        self.wdtt_device_id = self.wdtt_device_id.trim().to_string();

        if self.auto_api_workers < MIN_AUTO_API_WORKERS { self.auto_api_workers = MIN_AUTO_API_WORKERS; }
        if self.auto_api_workers > MAX_AUTO_API_WORKERS { self.auto_api_workers = MAX_AUTO_API_WORKERS; }

        if !matches!(self.auth_mode.as_str(), "manual" | "autoApi" | "autoVk" | "externalHashes") { self.auth_mode = "manual".into(); }
        self.external_hashes_url = self.external_hashes_url.trim().to_string();
        if self.turn_transport.is_empty() { self.turn_transport = "udp".into(); }
        if self.obfs.is_empty() { self.obfs = "video".into(); }
        if self.fingerprint.is_empty() { self.fingerprint = "firefox".into(); }
        if self.captcha_mode.is_empty() { self.captcha_mode = "auto".into(); }
        if self.vk_auth_mode.is_empty() { self.vk_auth_mode = "vkcalls".into(); }
        if self.client_ids.is_empty() { self.client_ids = "8202606,6287487".into(); }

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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn auto_workers_is_opt_in_and_does_not_overwrite_manual_workers() {
        let mut settings: Settings = serde_json::from_value(json!({"workers": 37})).unwrap();
        assert_eq!(settings.get_field("autoWorkers"), Some(json!(false)));
        settings.merge_from_json(json!({"autoWorkers": true})).unwrap();
        let serialized = serde_json::to_value(settings).unwrap();
        assert_eq!(serialized["autoWorkers"], true);
        assert_eq!(serialized["workers"], 37);
        let mut reloaded: Settings = serde_json::from_value(serialized).unwrap();
        reloaded.set_field("autoWorkers", json!(false)).unwrap();
        assert!(!reloaded.auto_workers);
        assert_eq!(reloaded.workers, 37);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProfileDns {
    pub dns_type: String,
    pub dns_address: String,
}

impl ProfileDns {
    pub fn ipv4(&self) -> Result<std::net::Ipv4Addr, &'static str> {
        if self.dns_type != "dns" {
            return Err("OpenWrt поддерживает только обычный DNS");
        }
        self.dns_address.trim().parse().map_err(|_| "Укажите IPv4-адрес DNS без порта")
    }
}

#[cfg(test)]
mod profile_dns_tests {
    use super::*;
    #[test]
    fn plain_ipv4_only() {
        let mut settings: Settings = serde_json::from_str(r#"{"dns_profiles":{"41":{"dns_type":"dns","dns_address":" 77.88.8.8 "}}}"#).unwrap();
        let dns = settings.dns_profiles.get_mut("41").unwrap();
        assert_eq!(dns.ipv4().unwrap().to_string(), "77.88.8.8");
        dns.dns_address = "77.88.8.8:53".into();
        assert!(dns.ipv4().is_err());
        dns.dns_type = "doh".into();
        dns.dns_address = "77.88.8.8".into();
        assert!(dns.ipv4().is_err());
        assert!(serde_json::to_value(settings).unwrap().get("dns_profiles").is_some());
    }
}
