// SPDX-License-Identifier: Apache-2.0
//
// Protocol registry: CSQTT, CSQTTR и ToTS.
// Device ID передаётся только ядру CSQTT 2.1.9.

use anyhow::{anyhow, Result};
use base64::{engine::general_purpose::{STANDARD, URL_SAFE, URL_SAFE_NO_PAD}, Engine as _};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use crate::config::ConfigItem;
use crate::settings::Settings;

pub const CORE_LISTEN_PORT: u16 = 52230;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "UPPERCASE")]
pub enum ProtocolKind {
    Csqtt,
    Csqttr,
    Rovs,
    Tots,
    /// WDTToR — Rust-клиент WDTT (WireGuard поверх TURN/DTLS).
    Wdtt,
    /// MRTT — Go-клиент: туннель через TURN-серверы звонков VK и MAX.
    Mrtt,
    Jorey,
    Soar,
}

impl ProtocolKind {
    pub fn from_id(s: &str) -> Option<Self> {
        match s.trim().to_ascii_uppercase().as_str() {
            "CSQTT" | "CSQTT 2.1.9" | "CSQTT 2.5.1" => Some(Self::Csqtt),
            "CSQTTR" | "CSQTTR 2.5.2" => Some(Self::Csqttr),
            "ROVS" => Some(Self::Rovs),
            "TOTS" => Some(Self::Tots),
            // Сравнение идёт по upper-case строке: "WDTToR" → "WDTTOR".
            "WDTTOR" | "WDTTOR (WDTT)" | "WDTTO" | "WDTT" => Some(Self::Wdtt),
            "MRTT" | "MRTT (TURN VK/MAX)" => Some(Self::Mrtt),
            "JOREY" => Some(Self::Jorey),
            "SOAR" => Some(Self::Soar),
            _ => None,
        }
    }

    /// Умеет ли ядро этого протокола брать авторизацию ВК через stdin.
    ///
    /// Только CSQTT и CSQTTR: остальные ядра авторизуются иначе — ToTS и WDTToR
    /// получают хеши звонков от LaLune, MRTT работает через TURN VK/MAX.
    pub fn supports_auto_vk(self) -> bool {
        matches!(self, Self::Csqtt | Self::Csqttr | Self::Rovs)
    }

    pub fn id(&self) -> &'static str {
        match self {
            Self::Csqtt => "CSQTT",
            Self::Csqttr => "CSQTTR",
            Self::Rovs => "RoVS",
            Self::Tots => "ToTS",
            Self::Wdtt => "WDTToR",
            Self::Mrtt => "MRTT",
            Self::Jorey => "Jorey",
            Self::Soar => "Soar",
        }
    }

    pub fn display_name(&self) -> &'static str {
        match self {
            Self::Csqtt => "CSQTT (VK Calls)",
            Self::Csqttr => "CSQTTR",
            Self::Rovs => "RoVS",
            Self::Tots => "ToTS",
            Self::Wdtt => "WDTToR (WDTT)",
            Self::Mrtt => "MRTT (TURN VK/MAX)",
            Self::Jorey => "Jorey",
            Self::Soar => "Soar",
        }
    }

    pub fn repo(&self) -> &'static str {
        match self {
            Self::Csqtt => "Endlad2/csqtt-core",
            Self::Csqttr => "Endlad2/csqttr-core",
            Self::Rovs => "Endlad2/RoVS",
            Self::Tots => "Endlad2/ToTS",
            Self::Wdtt => "Endlad2/wdtt-rslib",
            Self::Mrtt => "Endlad2/MRTT",
            Self::Jorey => "Endlad2/Jorey",
            Self::Soar => "getlantern/soar-rs",
        }
    }

    pub fn description(&self) -> &'static str {
        match self {
            Self::Csqtt => "Оригинальный протокол на базе VK Calls, TURN и WRAP.",
            Self::Csqttr => "CSQTTR 2.5.2.",
            Self::Rovs => "RoVS",
            Self::Tots => "ToTS: multi-provider transport (VK, Jazz, Ya Docs, Mail Docs, Cups).",
            Self::Wdtt => "WDTToR: WireGuard поверх TURN/DTLS, совместим с сервером WDTT.",
            Self::Mrtt => "MRTT: туннель через TURN-серверы звонков VK и MAX.",
            Self::Jorey => "Jorey: TCP-туннель через TLS.",
            Self::Soar => "Soar: TCP-туннель через DNS.",
        }
    }

    pub fn core_asset(&self) -> &'static str {
        match self {
            Self::Csqtt => crate::core_manager::csqtt_asset_name(),
            Self::Csqttr => crate::core_manager::csqttr_asset_name(),
            Self::Rovs => crate::core_manager::rovs_asset_name(),
            Self::Tots => crate::core_manager::tots_asset_name(),
            Self::Wdtt => crate::core_manager::wdtt_asset_name(),
            Self::Mrtt => crate::core_manager::mrtt_asset_name(),
            Self::Jorey => crate::core_manager::jorey_asset_name(),
            Self::Soar => crate::soar::BINARY,
        }
    }

    pub fn local_filename(&self) -> &'static str {
        match self {
            Self::Csqtt => crate::core_manager::csqtt_local_filename(),
            Self::Csqttr => crate::core_manager::csqttr_local_filename(),
            Self::Rovs => crate::core_manager::rovs_local_filename(),
            Self::Tots => crate::core_manager::tots_local_filename(),
            Self::Wdtt => crate::core_manager::wdtt_local_filename(),
            Self::Mrtt => crate::core_manager::mrtt_local_filename(),
            Self::Jorey => crate::core_manager::jorey_local_filename(),
            Self::Soar => crate::soar::BINARY,
        }
    }
}

pub fn supported_protocols() -> Vec<serde_json::Value> {
    vec![
        serde_json::json!({
            "id": "CSQTT 2.1.9",
            "displayName": "CSQTT 2.1.9",
            "repo": "Endlad2/csqtt-core",
            "realtime": true,
            "description": "Plain links; pinned release 2026.09.17.17.36.",
            "coreAsset": crate::core_manager::csqtt_asset_name(),
        }),
        serde_json::json!({
            "id": "CSQTT 2.5.1",
            "displayName": "CSQTT 2.5.1 ⚠",
            "repo": "Endlad2/csqtt-core",
            "realtime": true,
            "description": "Latest CSQTT core; DTLS compatibility warning.",
            "coreAsset": crate::core_manager::csqtt_asset_name(),
        }),
        serde_json::json!({
            "id": "CSQTTR",
            "displayName": "CSQTTR",
            "repo": "Endlad2/csqttr-core",
            "realtime": true,
            "description": "CSQTTR 2.5.2.",
            "coreAsset": crate::core_manager::csqttr_asset_name(),
        }),
        serde_json::json!({
            "id": "RoVS",
            "displayName": "RoVS",
            "repo": "Endlad2/RoVS",
            "realtime": true,
            "description": "RoVS",
            "coreAsset": crate::core_manager::rovs_asset_name(),
        }),
        serde_json::json!({
            "id": "ToTS",
            "displayName": "ToTS",
            "repo": "Endlad2/ToTS",
            "realtime": true,
            "description": "Multi-provider ToTS tunnel.",
            "coreAsset": crate::core_manager::tots_asset_name(),
        }),
        serde_json::json!({
            "id": ProtocolKind::Jorey.id(),
            "displayName": ProtocolKind::Jorey.display_name(),
            "repo": ProtocolKind::Jorey.repo(),
            "realtime": false,
            "description": ProtocolKind::Jorey.description(),
            "coreAsset": ProtocolKind::Jorey.core_asset(),
        }),
        serde_json::json!({
            "id": ProtocolKind::Soar.id(),
            "displayName": ProtocolKind::Soar.display_name(),
            "repo": ProtocolKind::Soar.repo(),
            "realtime": false,
            "description": ProtocolKind::Soar.description(),
            "coreAsset": ProtocolKind::Soar.core_asset(),
        }),
    ]
}

pub fn settings_keys_for(kind: ProtocolKind) -> Vec<&'static str> {
    match kind {
        ProtocolKind::Csqtt => vec![
            "peer", "vkHashes", "password", "workers", "autoApiWorkers",
            "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds",
            "captchaMode", "vkAuthMode", "turnTransport",
            "allowHashRedistribution", "validateVkHashes",
            "shareVpn", "desktopSocks5Mode", "showCoreLogs",
            "ipRoutingMode", "ipRoutingIps",
        ],
        ProtocolKind::Csqttr => vec![
            "peer", "vkHashes", "password", "workers", "autoApiWorkers",
            "authMode", "externalHashesUrl", "obfs", "fingerprint", "clientIds",
            "captchaMode", "vkAuthMode", "turnTransport",
            "allowHashRedistribution", "validateVkHashes",
            "shareVpn", "desktopSocks5Mode", "showCoreLogs",
            "ipRoutingMode", "ipRoutingIps",
        ],
        ProtocolKind::Rovs => vec!["rovsSettings"],
        ProtocolKind::Jorey => vec!["ipRoutingMode", "ipRoutingIps"],
        ProtocolKind::Soar => Vec::new(),
        ProtocolKind::Tots => vec![
            "totsWorkers", "autoApiWorkers", "totsMtu", "totsRelayOnly",
            "totsVkEnabled", "totsJazzEnabled", "totsYaDocsEnabled",
            "totsMailDocsEnabled", "totsCupsEnabled", "totsWbChatEnabled",
            "totsMaxEnabled",
            "totsVkPercent", "totsJazzPercent", "totsYaDocsPercent",
            "totsMailDocsPercent", "totsCupsPercent", "totsWbChatPercent",
            "totsMaxPercent",
            "totsVkAuthMode", "totsVkCallLinks", "totsVkWorkspaceEnabled", "totsVkWorkspacePercent",
            "totsJazzRoomName", "totsJazzRandomName",
            "totsJazzData", "totsYaDocsData", "totsMailDocsData", "totsCupsData",
            "showCoreLogs", "ipRoutingMode", "ipRoutingIps",
        ],
        ProtocolKind::Wdtt => vec![
            "wdttWorkers", "wdttObfs", "wdttVkAuthMode", "wdttLocalPort",
            "wdttDeviceId", "autoApiWorkers",
            "showCoreLogs", "ipRoutingMode", "ipRoutingIps",
        ],
        ProtocolKind::Mrtt => vec![
            "mrttWorkers", "mrttObfs", "mrttTurnTransport", "mrttGoDns",
            "mrttCaptchaMode", "mrttDeviceId", "mrttNotls", "mrttNativeSrtp",
            "mrttTurnHosts", "mrttMaxEnabled", "mrttBindingProvider",
            "shareVpn", "showCoreLogs", "ipRoutingMode", "ipRoutingIps",
        ],
    }
}

pub fn build_args(
    config: &ConfigItem,
    settings: &Settings,
    listen_port: u16,
) -> Result<Vec<String>> {
    let kind = ProtocolKind::from_id(&config.protocol)
        .unwrap_or(ProtocolKind::Csqtt);

    Ok(match kind {
        ProtocolKind::Csqtt | ProtocolKind::Csqttr => build_csqtt_args(config, settings, listen_port),
        ProtocolKind::Rovs => build_rovs_args(config, settings, listen_port),
        ProtocolKind::Tots => build_tots_args(config, settings)?,
        ProtocolKind::Wdtt => build_wdtt_args(config, settings)?,
        ProtocolKind::Mrtt => build_mrtt_args(config, settings, listen_port, &crate::state::app_dir()?)?,
        ProtocolKind::Jorey => Vec::new(),
        ProtocolKind::Soar => crate::soar::Profile::from_link(&config.raw_link)?.args(listen_port),
    })
}

/// Аргументы ядра WDTToR (`wdtt-rslib`).
///
/// Ядро само поднимает WireGuard (boringtun) и TUN, поэтому LaLune не создаёт
/// интерфейс: достаточно передать ссылку и параметры сессий. Хеши VK берутся из
/// конфига в ручном режиме и из `settings.vkHashes` в режиме АвтоAPI (бэкенд
/// подставляет их перед запуском).
fn build_wdtt_args(config: &ConfigItem, settings: &Settings) -> Result<Vec<String>> {
    let raw = config.raw_link.trim();
    let mut args: Vec<String> = Vec::new();

    if raw.to_ascii_lowercase().starts_with("wdtt://") {
        // Ссылка уже содержит пароль и хеши: ядро разбирает её само.
        args.push("--link".into());
        args.push(raw.to_string());
    } else {
        if config.peer.trim().is_empty() {
            anyhow::bail!("WDTToR: пустой peer в конфиге");
        }
        if config.password.trim().is_empty() {
            anyhow::bail!("WDTToR: пустой пароль подключения в конфиге");
        }
        let hashes = if config.hashes.trim().is_empty() {
            settings.vk_hashes.clone()
        } else {
            config.hashes.clone()
        };
        if hashes.trim().is_empty() {
            anyhow::bail!("WDTToR: нет ни одного хеша VK-звонка");
        }
        args.push("--peer".into());
        args.push(config.peer.trim().to_string());
        args.push("--password".into());
        args.push(config.password.clone());
        args.push("--vk".into());
        args.push(hashes);
    }

    args.push("--workers".into());
    args.push(settings.wdtt_workers.max(9).to_string());
    args.push("--obfs".into());
    args.push(settings.wdtt_obfs.clone());
    args.push("--vk-auth-mode".into());
    args.push(settings.vk_auth_mode.clone());
    args.push("--listen".into());
    args.push(format!("127.0.0.1:{}", settings.wdtt_local_port));

    if !settings.wdtt_device_id.trim().is_empty() {
        args.push("--device-id".into());
        args.push(settings.wdtt_device_id.trim().to_string());
    }

    // Имя интерфейса должно совпадать с тем, что знает LaLune: по нему
    // latency-проба выбирает исходящий интерфейс.
    args.push("--tun-name".into());
    args.push(crate::vpn::WDTT_TUN_NAME.into());

    // События в stdout нужны, чтобы UI видел готовность и статистику.
    args.push("--events".into());
    args.push("--log-level".into());
    args.push("info".into());

    Ok(args)
}


// ============================================================
//  MRTT
// ============================================================

/// Декодированная ссылка MRTT из конфига.
///
/// Ссылка хранится целиком: адрес, пароль и серверные привязки из неё
/// извлекаются при каждом запуске, поэтому перепривязка аккаунта на VPS не
/// требует менять конфиг.
pub fn parse_mrtt_config(config: &ConfigItem) -> Result<crate::mrtt::MrttLink> {
    let raw = config.raw_link.trim();
    if raw.to_ascii_lowercase().starts_with("mrtt://") {
        return crate::mrtt::parse_link(raw);
    }
    if config.peer.trim().is_empty() || config.password.is_empty() {
        return Err(anyhow!("MRTT: пустой peer или пароль в конфиге"));
    }
    // Конфиг, сохранённый до появления mrtt://, но с заполненными полями.
    Ok(crate::mrtt::MrttLink {
        version: 2,
        name: config.name.clone(),
        host: config.peer.clone(),
        peer: config.peer.clone(),
        password: config.password.clone(),
        listen_port: 9000,
        workers: 9,
        diag_key: String::new(),
        hashes: config.hashes.clone(),
        server_access: None,
        bindings: None,
        raw_link: raw.to_string(),
    })
}

/// Переменные окружения ядра MRTT: серверная привязка VK/MAX или личный MAX.
pub fn mrtt_env(
    config: &ConfigItem,
    settings: &Settings,
    app_dir: &std::path::Path,
) -> Result<Vec<(&'static str, String)>> {
    let link = parse_mrtt_config(config)?;
    let mut env: Vec<(&'static str, String)> = Vec::new();
    if let Some(bindings) = &link.bindings {
        let binding = bindings.active(&settings.mrtt_binding_provider)?;
        env.push(("MRTT_BINDING_PROVIDER", binding.provider.clone()));
        env.push(("MRTT_BINDING_URL", binding.url.clone()));
        env.push(("MRTT_BINDING_GRANT", binding.grant.clone()));
        if !binding.pin.is_empty() {
            env.push(("MRTT_BINDING_PIN", binding.pin.clone()));
        }
        if binding.has_dns_tunnel() {
            // TURN выдаёт VPS через DNS-туннель MDTT: клиенту нужен путь к
            // бинарнику туннеля. На десктопе его кладёт установщик рядом с ядром.
            env.push(("MRTT_BINDING_DNS_DOMAIN", binding.dns_domain.clone()));
            env.push(("MRTT_BINDING_DNS_KEY", binding.dns_key.clone()));
            if let Some(bin) = mdtt_binary_path(app_dir) {
                env.push(("MRTT_DNS_TUNNEL_BIN", bin));
            }
        }
        return Ok(env);
    }
    if settings.mrtt_max_enabled {
        // Личный MAX: TURN пишет мост страницы MAX (max-turn.json), ядро
        // перечитывает файл, когда назначение истекает.
        env.push((
            "MRTT_MAX_TURN_FILE",
            crate::max_turn::turn_file(app_dir).to_string_lossy().into_owned(),
        ));
    }
    Ok(env)
}

/// Путь к клиенту DNS-туннеля MDTT, если он установлен рядом с ядром.
fn mdtt_binary_path(app_dir: &std::path::Path) -> Option<String> {
    let name = if cfg!(target_os = "windows") {
        "mdtt-client.exe"
    } else {
        "mdtt-client"
    };
    let installed = app_dir.join(name);
    if installed.is_file() {
        return Some(installed.to_string_lossy().into_owned());
    }
    // Сборка кладёт туннель рядом с интерфейсом; копируем в каталог данных,
    // чтобы ядро под отдельным UID могло его запустить.
    crate::state::install_bundled_core(&app_dir.to_path_buf(), name)
        .map(|path| path.to_string_lossy().into_owned())
}

/// Каталог, в котором ядро MRTT создаёт свой unix-сокет.
///
/// ⚠️ Не в каталоге данных LaLune. Ядро на Linux работает под отдельным UID
/// (`CoreUser`), а домашний каталог пользователя — `drwxr-x---`, поэтому
/// `bind` в `~/.la-lune` возвращает `permission denied`, и ядро бесконечно
/// повторяет попытку, так и не получив TUN. Здесь каталог создаёт LaLune под
/// root и передаёт его ядру (см. CoreProcess::spawn), так что писать в него
/// может только ядро: сокет не виден и не доступен остальным пользователям.
pub fn mrtt_tun_socket_dir() -> std::path::PathBuf {
    std::env::temp_dir().join("lalune-mrtt-tun")
}

/// Путь к unix-сокету, через который ядро MRTT получает дескриптор TUN.
///
/// Сокет создаёт само ядро (`recvTunFD`), LaLune к нему подключается.
pub fn mrtt_tun_socket() -> std::path::PathBuf {
    mrtt_tun_socket_dir().join("tun.sock")
}

/// Аргументы ядра MRTT.
///
/// На Linux ядро подключает НАСТОЯЩИЙ TUN само (`-mode rawtun`): LaLune создаёт
/// интерфейс и отдаёт его дескриптор по unix-сокету, ядро делает
/// `disp.AttachTUN(fd)`, и пакеты идут прямо в диспетчер. UDP-моста нет вообще:
/// ни копирования через loopback, ни лишней пары сокетов, ни потолка MTU на
/// мосту. Так же устроен MRTT в Rawline.
///
/// На Windows и macOS rawtun недоступен (`rawTunInProcess() == false`), поэтому
/// там остаётся packet-режим: LaLune создаёт TUN сама и обменивается с ядром
/// сырыми IP-пакетами по UDP на `127.0.0.1:{listen_port}`.
fn build_mrtt_args(
    config: &ConfigItem,
    settings: &Settings,
    listen_port: u16,
    app_dir: &std::path::Path,
) -> Result<Vec<String>> {
    let link = parse_mrtt_config(config)?;
    let workers = settings.mrtt_workers.clamp(1, 162);
    let obfs = if settings.mrtt_obfs.eq_ignore_ascii_case("video") { "video" } else { "audio" };
    let transport = if settings.mrtt_turn_transport.eq_ignore_ascii_case("tcp") { "tcp" } else { "udp" };
    let captcha = match settings.mrtt_captcha_mode.to_ascii_lowercase().as_str() {
        "wv" => "wv",
        "rjs" => "rjs",
        _ => "auto",
    };
    let srtp = match settings.mrtt_native_srtp.to_ascii_lowercase().as_str() {
        "dtls" => "dtls",
        "wrap" => "wrap",
        _ => "auto",
    };
    let dns = settings.mrtt_go_dns.trim();
    let dns = if dns.is_empty() { "yandex" } else { dns };
    // Device id сервер запоминает в пароле подключения, поэтому он должен
    // быть стабильным: сначала настройка MRTT, затем общий id LaLune, иначе
    // детерминированный id из адреса и пароля конфига.
    let device = {
        let configured = settings.mrtt_device_id.trim();
        if !configured.is_empty() {
            configured.to_string()
        } else if !settings.device_id.trim().is_empty() {
            settings.device_id.trim().to_string()
        } else {
            use sha2::{Digest, Sha256};
            let digest = Sha256::digest(format!("mrtt\u{0}{}\u{0}{}", link.peer, link.password).as_bytes());
            let mut bytes = [0u8; 16];
            bytes.copy_from_slice(&digest[..16]);
            uuid::Uuid::from_bytes(bytes).to_string()
        }
    };

    // Режим зависит от платформы: на Linux ядро забирает настоящий TUN через
    // unix-сокет, на остальных — packet по UDP (см. комментарий к функции).
    #[cfg(target_os = "linux")]
    let mode = "rawtun";
    #[cfg(not(target_os = "linux"))]
    let mode = "packet";

    let mut args: Vec<String> = vec![
        "-peer".into(), link.peer.clone(),
        "-password".into(), link.password.clone(),
        "-n".into(), workers.to_string(),
        "-listen".into(), format!("127.0.0.1:{listen_port}"),
        "-mode".into(), mode.into(),
        "-device-id".into(), device.to_string(),
        "-obfs".into(), obfs.into(),
        "-turn-transport".into(), transport.into(),
        "-go-dns".into(), dns.into(),
        "-captcha-mode".into(), captcha.into(),
        "-vk-auth".into(), "account".into(),
        "-native-srtp".into(), srtp.into(),
    ];
    #[cfg(target_os = "linux")]
    {
        args.push("-tun-fd-sock".into());
        args.push(mrtt_tun_socket().to_string_lossy().into_owned());
    }
    if settings.mrtt_notls {
        args.push("-notls".into());
    }
    if link.bindings.is_none() {
        let hosts = settings.mrtt_turn_hosts.trim();
        if !hosts.is_empty() {
            args.push("-turn".into());
            args.push(hosts.to_string());
        }
    }
    if !link.diag_key.is_empty() {
        args.push("-diag-key".into());
        args.push(link.diag_key.clone());
    }

    if link.bindings.is_some() {
        // TURN выдаёт сервер: своего аккаунта VK/MAX не нужно, ключ привязки
        // приходит в окружении (см. mrtt_env). `-vk` при привязке не требуется.
    } else if settings.mrtt_max_enabled {
        if crate::mrtt::bound_max_group(app_dir)?.is_none() {
            return Err(anyhow!(
                "MAX не привязан: нажмите «Привязать» в настройках MRTT"
            ));
        }
        args.push("-personal-max".into());
        args.push("-vk".into());
        args.push("personal-max".into());
        // Путь к max-turn.json передаётся в MRTT_MAX_TURN_FILE: на Linux ядро
        // работает под отдельным UID и получает подготовленную копию файла.
    } else {
        // Хеши из ссылки (их вкладывает панель) важнее общих настроек: конфиг
        // из бота должен работать сразу после импорта.
        let source = if !link.hashes.trim().is_empty() {
            link.hashes.as_str()
        } else if config.hashes.trim().is_empty() {
            settings.vk_hashes.as_str()
        } else {
            config.hashes.as_str()
        };
        let hashes: Vec<&str> = source
            .split([',', ' ', '\t', '\n', '\r'])
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .take(10)
            .collect();
        if hashes.is_empty() {
            return Err(anyhow!(
                "MRTT: нет VK-хешей — включите личный MAX, используйте серверную привязку или укажите хеши"
            ));
        }
        args.push("-vk".into());
        args.push(hashes.join(","));
    }
    Ok(args)
}


#[derive(Debug, Clone, Deserialize)]
pub struct TotsUriConfig {
    #[serde(default)]
    pub version: u32,
    pub peer: String,
    pub webrtc_port: u16,
    pub turn_port: u16,
    pub password: String,
    pub device_id: String,
    pub provider: String,
    #[serde(default)]
    pub provider_data: Value,
    #[serde(default = "default_tots_mtu")]
    pub mtu: u16,
}

fn default_tots_mtu() -> u16 { 1200 }

/// Only the group hint of a MAX provider object.
///
/// Old configs carried `access_token`, `device_id` and `user_agent`; those are
/// dropped here so they can never reach the core, its arguments or its logs.
fn max_group_hint(data: &Value) -> Value {
    let text = |key: &str| {
        data.get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
    };
    let digits = |raw: &str| {
        let tail = raw
            .trim_end_matches('/')
            .trim_start_matches("https://web.max.ru/");
        let digits = tail.strip_prefix('-').unwrap_or("");
        (!digits.is_empty() && digits.len() <= 19 && digits.bytes().all(|byte| byte.is_ascii_digit()))
            .then(|| format!("-{digits}"))
    };
    if let Some(group) = text("group_id").and_then(digits) {
        return serde_json::json!({ "group_id": group });
    }
    if let Some(group) = text("group_url").and_then(digits) {
        return serde_json::json!({ "group_id": group });
    }
    serde_json::json!({})
}

pub fn parse_tots_uri(link: &str) -> Result<TotsUriConfig> {
    let trimmed = link.trim();
    let (scheme, payload) = trimmed.split_once("://")
        .ok_or_else(|| anyhow!("invalid ToTS scheme"))?;
    if !scheme.trim_end_matches('\\').eq_ignore_ascii_case("tots") {
        return Err(anyhow!("invalid ToTS scheme"));
    }
    let encoded = payload.trim();
    let bytes = URL_SAFE_NO_PAD.decode(encoded)
        .or_else(|_| URL_SAFE.decode(encoded))
        .map_err(|e| anyhow!("invalid ToTS base64: {e}"))?;
    let mut cfg: TotsUriConfig = serde_json::from_slice(&bytes)
        .map_err(|e| anyhow!("invalid ToTS JSON: {e}"))?;
    if cfg.version != 1 { return Err(anyhow!("unsupported ToTS version {}", cfg.version)); }
    if cfg.peer.trim().is_empty() || cfg.password.is_empty() || cfg.device_id.trim().is_empty() {
        return Err(anyhow!("incomplete ToTS config"));
    }
    if !(576..=1400).contains(&cfg.mtu) { return Err(anyhow!("invalid ToTS MTU")); }
    if matches!(cfg.provider.as_str(), "vk-workspace" | "workspace" | "vk-teams" | "myteam") {
        cfg.provider = "vk-workspace".into();
        if let Some(fields) = cfg.provider_data.as_object_mut() {
            if ["call_links", "links", "join_link", "call_link", "url"]
                .iter().any(|&key| fields.contains_key(key))
            {
                fields.clear(); // Flat legacy Workspace invitation.
            }
            fields.insert("vk-workspace".into(), serde_json::json!({}));
        } else {
            cfg.provider_data = serde_json::json!({"vk-workspace": {}});
        }
    }
    if cfg.provider == "telemost" && cfg.provider_data.get("join_link").is_some() {
        cfg.provider_data = serde_json::json!({"telemost": cfg.provider_data});
    }
    if cfg.provider == "wb-chat" && cfg.provider_data.get("client_user_id").is_some() {
        cfg.provider_data = serde_json::json!({"wb-chat": cfg.provider_data});
    }
    if cfg.provider == "max" {
        // An old config may still carry a MAX account. Neither the account nor
        // its token belongs in a config any more: the core drives the page the
        // user signed in with and only needs the group.
        if !cfg.provider_data.get("max").is_some_and(Value::is_object) {
            let group = max_group_hint(&cfg.provider_data);
            cfg.provider_data = serde_json::json!({ "max": group });
        } else if let Some(max) = cfg.provider_data.get_mut("max") {
            let group = max_group_hint(max);
            *max = group;
        }
    }
    Ok(cfg)
}

fn parse_json_object(raw: &str) -> Option<Value> {
    if raw.trim().is_empty() { return None; }
    serde_json::from_str::<Value>(raw).ok().filter(Value::is_object)
}

fn tots_vk_call_links(raw: &str) -> Vec<String> {
    raw.split(|c: char| c == ',' || c == '+' || c == ';' || c.is_whitespace())
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(|v| {
            if v.starts_with("https://") || v.starts_with("http://") {
                v.to_owned()
            } else {
                format!("https://vk.ru/call/join/{v}")
            }
        })
        .collect()
}

fn normalize_worker_percentages(entries: &[(&str, bool, i32, bool)]) -> Option<Value> {
    let active: Vec<_> = entries.iter()
        .filter(|(_, enabled, _, has_data)| *enabled && *has_data)
        .collect();
    if active.is_empty() { return None; }

    let sum: i32 = active.iter().map(|(_, _, pct, _)| (*pct).clamp(0, 100)).sum();
    let mut out = Map::new();
    if sum <= 0 {
        for (idx, (name, _, _, _)) in active.iter().enumerate() {
            out.insert((*name).to_string(), Value::from(if idx == 0 { 100 } else { 0 }));
        }
        return Some(Value::Object(out));
    }

    let mut used = 0i32;
    for (idx, (name, _, pct, _)) in active.iter().enumerate() {
        let value = if idx + 1 == active.len() {
            100 - used
        } else {
            let scaled = ((*pct).clamp(0, 100) * 100) / sum;
            used += scaled;
            scaled
        };
        out.insert((*name).to_string(), Value::from(value));
    }
    Some(Value::Object(out))
}

fn validate_jazz_worker_capacity(data: &Value, requested_workers: usize) -> Result<()> {
    let jazz = data.as_object().ok_or_else(|| anyhow!("Jazz provider_data must be an object"))?;
    let room_count = if let Some(value) = jazz.get("worker_rooms") {
        let rooms = value.as_array().ok_or_else(|| anyhow!("Jazz worker_rooms must be an array"))?;
        if rooms.is_empty() || rooms.len() > 50 {
            return Err(anyhow!("Jazz worker_rooms must contain 1..=50 server-provisioned rooms"));
        }
        if let Some(count) = jazz.get("worker_count") {
            if count.as_u64() != Some(rooms.len() as u64) {
                return Err(anyhow!("Jazz worker_count does not match worker_rooms ({} rooms)", rooms.len()));
            }
        }
        let mut links = std::collections::HashSet::new();
        for (index, room) in rooms.iter().enumerate() {
            let object = room.as_object().ok_or_else(|| anyhow!("Jazz worker_rooms[{}] is invalid", index))?;
            let join_link = object.get("join_link").and_then(Value::as_str).unwrap_or("").trim();
            let connector = object.get("connector_url").and_then(Value::as_str).unwrap_or("").trim();
            if join_link.is_empty() || connector.is_empty() || !links.insert(join_link) {
                return Err(anyhow!("Jazz worker_rooms[{}] is incomplete or duplicated", index));
            }
        }
        rooms.len()
    } else {
        // A legacy invite provides one slot. worker_count alone is only a
        // provisioning request and cannot manufacture server-side bridges.
        if jazz.get("join_link").and_then(Value::as_str).unwrap_or("").trim().is_empty() {
            return Err(anyhow!("Jazz provider_data has no server-provisioned join_link"));
        }
        1
    };

    if room_count < requested_workers {
        return Err(anyhow!(
            "Jazz has {} provisioned room(s), but ToTS --n {} requires {}. Create a new ToTS config through the server API with provider_data.jazz.worker_count={}; do not change worker_count manually.",
            room_count, requested_workers, requested_workers, requested_workers
        ));
    }
    Ok(())
}

/// Path of the reusable MAX binding written by `tots-client --max_connect`.
pub fn max_binding_path() -> Result<std::path::PathBuf> {
    Ok(crate::state::app_dir()?.join("max-binding.json"))
}

/// The bound MAX group, or `None` when nothing is bound.
///
/// Only the group is read: the MAX session lives in the browser profile and the
/// ToTS core drives that page, so LaLune never handles an account secret.
pub fn max_binding() -> Result<Option<String>> {
    let path = max_binding_path()?;
    let raw = match std::fs::read(&path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(anyhow!("cannot read {}: {error}", path.display())),
    };
    let value: Value = serde_json::from_slice(&raw)
        .map_err(|_| anyhow!("MAX binding file is not valid JSON"))?;
    let text = |key: &str| {
        value
            .get(key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .map(str::to_owned)
    };
    let group = text("group_id").or_else(|| {
        text("group_url").map(|url| {
            url.trim_end_matches('/')
                .trim_start_matches("https://web.max.ru/")
                .to_owned()
        })
    });
    let group = group.ok_or_else(|| anyhow!("MAX binding has no group"))?;
    let digits = group.strip_prefix('-').unwrap_or("");
    if digits.is_empty() || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
        return Err(anyhow!("MAX binding group must look like -80425095163241"));
    }
    Ok(Some(format!("-{digits}")))
}

fn build_tots_args(config: &ConfigItem, settings: &Settings) -> Result<Vec<String>> {
    // Always decode the URI and pass explicit flags. Intentionally never use --config.
    let parsed = parse_tots_uri(&config.raw_link)?;
    let mut provider_data = parsed.provider_data.as_object().cloned().unwrap_or_default();

    let enabled = [
        ("vk", settings.tots_vk_enabled),
        ("jazz", settings.tots_jazz_enabled),
        ("ya-docs", settings.tots_ya_docs_enabled),
        ("mail-docs", settings.tots_mail_docs_enabled),
        ("cups", settings.tots_cups_enabled),
        ("wb-chat", settings.tots_wb_chat_enabled),
        ("max", settings.tots_max_enabled),
        ("vk-workspace", settings.tots_vk_workspace_enabled),
    ];
    for (name, is_enabled) in enabled {
        if !is_enabled { provider_data.remove(name); }
    }

    if let Some(workspace) = provider_data.get_mut("vk-workspace") {
        *workspace = serde_json::json!({});
    }

    if settings.tots_vk_enabled && !settings.tots_vk_call_links.trim().is_empty() {
        let links = tots_vk_call_links(&settings.tots_vk_call_links);
        if !links.is_empty() {
            let mut vk = provider_data.get("vk")
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            vk.insert("vk_call_links".into(), serde_json::json!(links));
            provider_data.insert("vk".into(), Value::Object(vk));
        }
    }
    for (name, raw, is_enabled) in [
        ("jazz", settings.tots_jazz_data.as_str(), settings.tots_jazz_enabled),
        ("ya-docs", settings.tots_ya_docs_data.as_str(), settings.tots_ya_docs_enabled),
        ("mail-docs", settings.tots_mail_docs_data.as_str(), settings.tots_mail_docs_enabled),
        ("cups", settings.tots_cups_data.as_str(), settings.tots_cups_enabled),
    ] {
        if is_enabled {
            if let Some(value) = parse_json_object(raw) { provider_data.insert(name.into(), value); }
        }
    }
    if provider_data.contains_key("max") {
        // The group comes from the binding the «Привязать» button wrote. Only the
        // group is passed: the MAX session itself stays in the browser profile,
        // so no account secret ever reaches the arguments or the config.
        let group = max_binding()?.ok_or_else(|| anyhow!(
            "MAX не привязан: нажмите «Привязать» в настройках ToTS"
        ))?;
        provider_data.insert("max".into(), serde_json::json!({"group_id": group}));
    } else {
        provider_data.remove("max");
    }

    if settings.tots_jazz_enabled {
        if let Some(jazz) = provider_data.get_mut("jazz") {
            validate_jazz_worker_capacity(jazz, settings.tots_workers.clamp(1, 256) as usize)?;
            if let Some(object) = jazz.as_object_mut() {
                if !settings.tots_jazz_room_name.trim().is_empty() {
                    object.insert("name".into(), Value::String(settings.tots_jazz_room_name.trim().to_string()));
                }
            }
        }
    }

    if provider_data.is_empty() { return Err(anyhow!("ToTS provider_data is empty after applying enabled providers")); }
    let provider = if provider_data.contains_key(&parsed.provider) {
        parsed.provider.clone()
    } else {
        ["vk", "jazz", "ya-docs", "mail-docs", "cups", "telemost", "wb-chat", "max", "vk-workspace"].into_iter()
            .find(|name| provider_data.contains_key(*name)).unwrap_or("vk").to_string()
    };

    let has = |name: &str| provider_data.contains_key(name);
    let percentages = normalize_worker_percentages(&[
        ("telemost", true, if provider == "telemost" { 100 } else { 0 }, has("telemost")),
        ("vk", settings.tots_vk_enabled, settings.tots_vk_percent, has("vk")),
        ("jazz", settings.tots_jazz_enabled, settings.tots_jazz_percent, has("jazz")),
        ("ya-docs", settings.tots_ya_docs_enabled, settings.tots_ya_docs_percent, has("ya-docs")),
        ("mail-docs", settings.tots_mail_docs_enabled, settings.tots_mail_docs_percent, has("mail-docs")),
        ("wb-chat", settings.tots_wb_chat_enabled, settings.tots_wb_chat_percent, provider_data.contains_key("wb-chat")),
        ("max", settings.tots_max_enabled, settings.tots_max_percent, provider_data.contains_key("max")),
        ("cups", settings.tots_cups_enabled, settings.tots_cups_percent, has("cups")),
        ("vk-workspace", settings.tots_vk_workspace_enabled, settings.tots_vk_workspace_percent, has("vk-workspace")),
    ]);

    let mut args = vec![
        "--peer".into(), parsed.peer,
        "--webrtc-port".into(), parsed.webrtc_port.to_string(),
        "--turn-port".into(), parsed.turn_port.to_string(),
        "--password".into(), parsed.password,
        "--device-id".into(), parsed.device_id,
        "--provider".into(), provider,
        "--provider-data".into(), Value::Object(provider_data).to_string(),
        "--n".into(), settings.tots_workers.clamp(1, 256).to_string(),
        "--mtu".into(), settings.tots_mtu.clamp(576, 1400).to_string(),
    ];
    if let Some(pct) = percentages {
        args.push("--workers_percent".into());
        args.push(pct.to_string());
    }
    if settings.tots_relay_only { args.push("--relay-only".into()); }
    args.push("--tun-name".into());
    args.push(crate::vpn::TOTS_TUN_NAME.into());
    #[cfg(target_os = "linux")]
    args.extend(["--tun-fd".into(), "0".into()]);
    #[cfg(target_os = "windows")]
    args.push("--tun-default-route".into());
    Ok(args)
}

fn build_csqtt_args(
    config: &ConfigItem,
    settings: &Settings,
    listen_port: u16,
) -> Vec<String> {
    // Fallback: если в конфиге хешей нет — берём из settings.vk_hashes.
    // Это позволяет UI сохранять хеши в settings.vkHashes и не привязывать
    // их к конкретному ConfigItem.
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

    let hash_mode = if is_auto_vk { "auto_js" } else { "manual" };
    let vk_auth_mode = if is_auto_vk {
        "auto_js"
    } else if settings.vk_auth_mode.is_empty() {
        "vkcalls"
    } else {
        settings.vk_auth_mode.as_str()
    };

    let workers = settings.workers.clamp(
        crate::settings::MIN_WORKERS,
        crate::settings::MAX_WORKERS,
    );

    let mut args: Vec<String> = vec![
        "--peer".into(), config.peer.clone(),
        "--password".into(), config.password.clone(),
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

    if !is_auto_vk {
        args.push("--vk".into());
        args.push(hashes);
    }

    if config.protocol.trim().eq_ignore_ascii_case("CSQTT 2.1.9")
        && !settings.device_id.trim().is_empty()
    {
        args.push("--device-id".into());
        args.push(settings.device_id.trim().to_string());
    }

    if !settings.turn_host.is_empty() {
        args.push("--turn".into());
        args.push(settings.turn_host.clone());
    }
    if !settings.turn_port.is_empty() {
        args.push("--port".into());
        args.push(settings.turn_port.clone());
    }
    if settings.allow_hash_redistribution {
        args.push("--allow-hash-redistribution".into());
    }
    // В режиме «Авто ВК» хешей на входе нет — ядро получает их само, поэтому
    // просить проверку нечего: с этим флагом ядро ждало бы валидации пустого
    // списка и не поднимало звонки.
    if settings.validate_vk_hashes && !is_auto_vk {
        args.push("--validate-vk-hashes".into());
    }

    args
}

/// RoVS shares the common raw-IP CLI but has its own provider/password.
fn build_rovs_args(config: &ConfigItem, settings: &Settings, listen_port: u16) -> Vec<String> {
    let workspace = settings.auth_mode == "vkWorkspace";
    let args = build_csqtt_args(config, settings, listen_port);
    let mut input = args.into_iter();
    let mut result = Vec::new();
    while let Some(arg) = input.next() {
        match arg.as_str() {
            "--password" => { input.next(); }
            "--allow-hash-redistribution" | "--validate-vk-hashes" => {}
            "--vk" if workspace => { input.next(); }
            _ => result.push(arg),
        }
    }
    result.push(if workspace { "--provider=vk_workspace" } else { "--provider=vk_calls" }.into());
    result
}

#[cfg(test)]
mod rovs_tests {
    use super::*;
    #[test]
    fn workspace_uses_distinct_provider_without_vk_or_password_args() {
        let config = ConfigItem { protocol: "RoVS".into(), peer: "127.0.0.1:46000".into(),
            password: "fixture-password".into(), hashes: "fixture-hash".into(), ..Default::default() };
        let mut settings = Settings::default();
        settings.rovs_settings.insert("authMode".into(), serde_json::json!("vkWorkspace"));
        settings.rovs_settings.insert("workers".into(), serde_json::json!(50));
        let effective = settings.for_rovs().unwrap();
        let args = build_args(&config, &effective, 52230).unwrap();
        assert!(args.contains(&"--provider=vk_workspace".into()));
        assert!(!args.iter().any(|a| ["--vk","--password","fixture-password","fixture-hash","--validate-vk-hashes","--allow-hash-redistribution"].contains(&a.as_str())));
        assert_eq!(settings.auth_mode, "manual");
        assert_eq!(effective.workers, 50);
        assert_ne!(settings.workers, effective.workers);
    }
    #[test]
    fn calls_preserves_manual_hashes() {
        let config = ConfigItem { protocol: "RoVS".into(), hashes: "fixture-hash".into(), ..Default::default() };
        let args = build_args(&config, &Settings::default().for_rovs().unwrap(), 52230).unwrap();
        assert!(args.contains(&"--provider=vk_calls".into()));
        assert!(args.windows(2).any(|p| p[0] == "--vk" && p[1] == "fixture-hash"));
    }
}

/// Кадр авторизации ВК для ядра: одна JSON-запись в base64 на stdin.
///
/// Токен уходит именно так, а не аргументом командной строки: аргументы видны
/// в `ps` любому пользователю системы, а stdin принадлежит только процессу.
/// Ядро читает одну строку при старте и дальше получает хеши само, поэтому в
/// режиме «Авто ВК» LaLune не передаёт `--vk` вовсе.
pub fn vk_account_bootstrap(token: &str) -> Result<String> {
    let payload = STANDARD.encode(serde_json::to_vec(&serde_json::json!({ "token": token }))?);
    // Ядро отбрасывает слишком длинные кадры; проверяем здесь, чтобы ошибка
    // была понятной, а не «ядро не авторизовалось».
    if payload.len() > 32 * 1024 {
        return Err(anyhow!("Данные авторизации ВК слишком велики"));
    }
    Ok(format!("VK_JS_BOOTSTRAP:{payload}\n"))
}

#[cfg(test)]
mod auto_vk_tests {
    use super::*;

    #[test]
    fn auto_vk_uses_the_stdin_bootstrap_instead_of_arguments() {
        let settings = Settings {
            auth_mode: "autoVk".into(),
            validate_vk_hashes: true,
            ..Settings::default()
        };
        for name in ["CSQTT", "CSQTT 2.1.9", "CSQTT 2.5.1", "CSQTTR"] {
            let config = ConfigItem { protocol: name.into(), ..ConfigItem::default() };
            assert!(ProtocolKind::from_id(name).unwrap().supports_auto_vk());
            let args = build_args(&config, &settings, CORE_LISTEN_PORT).unwrap();
            // Ядро должно само получать хеши через JS-авторизацию.
            assert!(args
                .windows(2)
                .any(|pair| pair[0] == "--vk-auth-mode" && pair[1] == "auto_js"));
            // И не должно получать ни хешей, ни токена: токен идёт по stdin.
            assert!(!args.iter().any(|arg| matches!(
                arg.as_str(),
                "--vk" | "--token" | "--validate-vk-hashes"
            )));
        }
    }

    #[test]
    fn the_bootstrap_carries_the_token_as_one_json_record() {
        let frame = vk_account_bootstrap("fixture-token").unwrap();
        assert!(frame.starts_with("VK_JS_BOOTSTRAP:"));
        assert!(frame.ends_with('\n'));
        let data = frame
            .strip_prefix("VK_JS_BOOTSTRAP:")
            .unwrap()
            .strip_suffix('\n')
            .unwrap();
        let decoded: Value = serde_json::from_slice(&STANDARD.decode(data).unwrap()).unwrap();
        assert_eq!(decoded, serde_json::json!({ "token": "fixture-token" }));
    }

    #[test]
    fn only_the_csqtt_cores_take_the_vk_bootstrap() {
        // У остальных ядер другая авторизация: подсовывать им кадр ВК нельзя.
        assert!(!ProtocolKind::Tots.supports_auto_vk());
        assert!(!ProtocolKind::Wdtt.supports_auto_vk());
        assert!(!ProtocolKind::Mrtt.supports_auto_vk());
    }
}

pub fn link_placeholder(kind: ProtocolKind) -> &'static str {
    match kind {
        ProtocolKind::Csqtt | ProtocolKind::Csqttr | ProtocolKind::Rovs => {
            "csqtt://connect?v=2&host=...&peer=...&password=...&hashes=h1+h2"
        }
        ProtocolKind::Tots => "tots://<base64url-json>",
        ProtocolKind::Wdtt => "wdtt://host:56000:56001:9000:пароль:хеш1,хеш2",
        ProtocolKind::Mrtt => "mrtt://<base64url>",
        ProtocolKind::Jorey => "jorey://<base64url>",
        ProtocolKind::Soar => "soar://<base64url>",
    }
}


#[cfg(test)]
mod tots_tests {
    use super::*;
    use base64::Engine as _;

    #[test]
    fn imports_workspace_when_provider_data_omits_its_block() {
        let mut data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "workspace"
        });
        let encode = |data: &Value| format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let parsed = parse_tots_uri(&encode(&data)).unwrap();
        assert_eq!(parsed.provider, "vk-workspace");
        assert_eq!(parsed.provider_data, serde_json::json!({"vk-workspace": {}}));

        let fallback = serde_json::json!({"jazz": {"name": "fixture"}});
        data["provider_data"] = fallback.clone();
        let parsed = parse_tots_uri(&encode(&data)).unwrap();
        assert_eq!(parsed.provider_data["vk-workspace"], serde_json::json!({}));
        assert_eq!(parsed.provider_data["jazz"], fallback["jazz"]);
    }

    #[test]
    fn imports_workspace_and_ignores_legacy_invitation() {
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "vk-workspace",
            "provider_data": {
                "vk-workspace": {"call_links": ["https://calls.myteam.mail.ru/join/original"], "workers_per_credential": 10},
                "vk": {"vk_call_links": ["https://vk.ru/call/join/fallback"]}
            },
            "mtu": 1200
        });
        let link = format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        let settings = Settings { tots_vk_percent: 0, ..Settings::default() };
        let args = build_tots_args(&config, &settings).unwrap();
        assert!(args.windows(2).any(|p| p == ["--provider", "vk-workspace"]));
        let shares = args.windows(2).find(|p| p[0] == "--workers_percent").unwrap();
        let shares: Value = serde_json::from_str(&shares[1]).unwrap();
        assert_eq!(shares["vk-workspace"], 100);
        assert!(shares.get("vk").is_none_or(|value| value == 0));
        let providers: Value = serde_json::from_str(
            &args.windows(2).find(|p| p[0] == "--provider-data").unwrap()[1],
        ).unwrap();
        assert_eq!(providers["vk-workspace"], serde_json::json!({}));
        assert_eq!(providers["vk"], data["provider_data"]["vk"]);
    }

    #[test]
    fn imports_escaped_telemost_profile_and_passes_provider_to_core() {
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "telemost",
            "provider_data": {"telemost": {"join_link": "https://telemost.yandex.com/j/123"}},
            "mtu": 1200
        });
        let link = format!(r"ToTS\://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        assert_eq!(config.protocol, "ToTS");
        assert!(config.raw_link.starts_with("tots://"));

        let args = build_tots_args(&config, &Settings::default()).unwrap();
        assert!(args.windows(2).any(|p| p == ["--provider", "telemost"]));
        assert!(args.windows(2).any(|p| p == ["--workers_percent", r#"{"telemost":100}"#]));
        assert_eq!(args.iter().any(|arg| arg == "--tun-default-route"), cfg!(windows));
        assert_eq!(args.iter().any(|arg| arg == "--tun-fd"), cfg!(target_os = "linux"));
    }
    #[test]
    fn max_binding_from_the_app_dir_reaches_the_core() {
        // The «Привязать» button writes max-binding.json into the app dir; the
        // arguments must carry its group even when the config itself has none.
        let root = std::env::temp_dir().join(format!("lalune-max-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(
            root.join("max-binding.json"),
            br#"{"group_url":"https://web.max.ru/-80425095163241","group_id":"-80425095163241"}"#,
        ).unwrap();
        std::env::set_var("LALUNE_APP_DIR", &root);

        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "vk-workspace",
            "provider_data": {"vk-workspace": {}, "max": {}},
            "mtu": 1200
        });
        let link = format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        let mut settings = Settings::default();
        settings.tots_max_enabled = true;

        let args = build_tots_args(&config, &settings).unwrap();
        let provider_data = args.windows(2).find(|p| p[0] == "--provider-data").unwrap();
        let providers: Value = serde_json::from_str(&provider_data[1]).unwrap();
        assert_eq!(providers["max"]["group_id"], "-80425095163241");
        assert!(providers["max"].get("access_token").is_none());
        let shares = args.windows(2).find(|p| p[0] == "--workers_percent").unwrap();
        assert_eq!(serde_json::from_str::<Value>(&shares[1]).unwrap(),
                   serde_json::json!({"vk-workspace": 50, "max": 50}));

        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn legacy_max_config_keeps_only_the_group() {
        // Old profiles still carried the account, its token, the device id and
        // the user agent. None of that may reach the core any more.
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "max",
            "provider_data": {
                "access_token": "secret-token",
                "device_id": "device",
                "user_agent": "agent",
                "group_url": "https://web.max.ru/-80425095163241"
            },
            "mtu": 1200
        });
        let link = format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        let parsed = parse_tots_uri(&config.raw_link).unwrap();
        assert_eq!(parsed.provider_data, serde_json::json!({"max": {"group_id": "-80425095163241"}}));
        assert!(!config.raw_link.is_empty());
    }

    #[test]
    fn max_config_without_a_group_migrates_to_an_empty_relay() {
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "max",
            "provider_data": {"access_token": "secret-token"},
            "mtu": 1200
        });
        let link = format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        let parsed = parse_tots_uri(&config.raw_link).unwrap();
        assert_eq!(parsed.provider_data, serde_json::json!({"max": {}}));
    }

    #[test]
    fn wb_chat_profile_preserves_account_ids_and_can_be_disabled() {
        let data = serde_json::json!({
            "version": 1,
            "peer": "203.0.113.1",
            "webrtc_port": 7800,
            "turn_port": 7801,
            "password": "fixture-password",
            "device_id": "00000000-0000-4000-8000-000000000001",
            "provider": "wb-chat",
            "provider_data": {
                "wb-chat": {"client_user_id": "client", "server_user_id": "server"},
                "telemost": {"join_link": "https://telemost.yandex.com/j/123"}
            },
            "mtu": 1200
        });
        let link = format!("tots://{}", URL_SAFE_NO_PAD.encode(data.to_string()));
        let config = crate::config::parse_link(&link).unwrap();
        let mut settings = Settings::default();

        let args = build_tots_args(&config, &settings).unwrap();
        assert!(args.windows(2).any(|p| p == ["--provider", "wb-chat"]));
        assert!(args.windows(2).any(|p| p == [
            "--workers_percent", r#"{"telemost":0,"wb-chat":100}"#
        ]));
        let provider_data = args.windows(2).find(|p| p[0] == "--provider-data").unwrap();
        let providers: Value = serde_json::from_str(&provider_data[1]).unwrap();
        assert_eq!(providers["wb-chat"]["client_user_id"], "client");
        assert_eq!(providers["wb-chat"]["server_user_id"], "server");

        settings.tots_wb_chat_enabled = false;
        let args = build_tots_args(&config, &settings).unwrap();
        assert!(args.windows(2).any(|p| p == ["--provider", "telemost"]));
        assert!(args.iter().all(|arg| !arg.contains("wb-chat")));
    }

}

#[cfg(test)]
mod mrtt_tests {
    use super::*;
    use crate::config::ConfigItem;

    const NONCE: [u8; 12] = [3u8; 12];

    fn link_with(fields: &[(&str, &str)]) -> String {
        crate::mrtt::encode_link(fields, &NONCE)
    }

    fn v2_config() -> ConfigItem {
        let link = link_with(&[
            ("v", "2"),
            ("name", "MRTT"),
            ("host", "203.0.113.7"),
            ("peer", "56001"),
            ("password", "fixture-password"),
            ("workers", "18"),
        ]);
        let mut config = crate::config::parse_link(&link).unwrap();
        assert_eq!(config.protocol, "MRTT");
        assert_eq!(config.peer, "203.0.113.7:56001");
        config
    }

    #[test]
    fn retired_protocols_are_not_advertised() {
        for entry in supported_protocols() {
            assert!(!matches!(entry["id"].as_str(), Some("WDTToR" | "MRTT")));
        }
    }

    #[test]
    fn recognizes_mrtt_ids() {
        for id in ["MRTT", "mrtt", "MRTT (TURN VK/MAX)"] {
            assert_eq!(ProtocolKind::from_id(id), Some(ProtocolKind::Mrtt), "{id}");
        }
        assert_eq!(ProtocolKind::Mrtt.id(), "MRTT");
        assert_eq!(ProtocolKind::Mrtt.local_filename(), "mrtt-client");
    }

    #[test]
    fn packet_mode_arguments_carry_the_server_and_password() {
        let mut settings = Settings::default();
        settings.vk_hashes = "hashone,hashtwo".into();
        settings.mrtt_workers = 18;
        settings.mrtt_obfs = "video".into();
        settings.mrtt_turn_transport = "tcp".into();
        settings.mrtt_captcha_mode = "wv".into();
        settings.mrtt_notls = true;
        let root = std::env::temp_dir().join(format!("lalune-mrtt-args-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();

        let args = build_mrtt_args(&v2_config(), &settings, CORE_LISTEN_PORT, &root).unwrap();
        let value = |flag: &str| -> String {
            let index = args.iter().position(|arg| arg == flag).expect(flag);
            args[index + 1].clone()
        };
        assert_eq!(value("-peer"), "203.0.113.7:56001");
        assert_eq!(value("-password"), "fixture-password");
        assert_eq!(value("-listen"), format!("127.0.0.1:{CORE_LISTEN_PORT}"));
        assert_eq!(value("-n"), "18");
        assert_eq!(value("-obfs"), "video");
        assert_eq!(value("-turn-transport"), "tcp");
        assert_eq!(value("-captcha-mode"), "wv");
        assert_eq!(value("-vk"), "hashone,hashtwo");
        assert!(args.iter().any(|arg| arg == "-notls"));
        // На Linux ядро забирает настоящий TUN по дескриптору (rawtun); на
        // остальных платформах rawtun недоступен и остаётся packet по UDP.
        #[cfg(target_os = "linux")]
        {
            assert_eq!(value("-mode"), "rawtun");
            assert_eq!(
                value("-tun-fd-sock"),
                mrtt_tun_socket().to_string_lossy().into_owned()
            );
        }
        #[cfg(not(target_os = "linux"))]
        {
            assert_eq!(value("-mode"), "packet");
            assert!(!args.iter().any(|arg| arg == "-tun-fd-sock"));
        }
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn personal_max_needs_a_binding_and_passes_the_turn_key() {
        let root = std::env::temp_dir().join(format!("lalune-mrtt-max-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();

        let mut settings = Settings::default();
        settings.mrtt_max_enabled = true;
        let error = build_mrtt_args(&v2_config(), &settings, CORE_LISTEN_PORT, &root)
            .unwrap_err()
            .to_string();
        assert!(error.contains("MAX не привязан"), "{error}");

        std::fs::write(
            root.join("max-binding.json"),
            br#"{"group_url":"https://web.max.ru/-80425095163241","group_id":"-80425095163241"}"#,
        )
        .unwrap();
        let args = build_mrtt_args(&v2_config(), &settings, CORE_LISTEN_PORT, &root).unwrap();
        assert!(args.windows(2).any(|pair| pair == ["-vk", "personal-max"]));
        assert!(args.iter().any(|arg| arg == "-personal-max"));
        let env = mrtt_env(&v2_config(), &settings, &root).unwrap();
        assert!(env.iter().any(|(key, value)| *key == "MRTT_MAX_TURN_FILE"
            && value.ends_with("max-turn.json")));

        std::fs::remove_dir_all(&root).ok();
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
                    "workers": 60
                },
                {
                    "provider": "max",
                    "peer": "203.0.113.7:56001",
                    "url": "https://203.0.113.7:56002/api/turn-binding",
                    "grant": "B".repeat(43),
                    "workers": 100,
                    "dns": "t.example.org",
                    "dk": "0123456789abcdef0123456789abcdef"
                }
            ]
        })
        .to_string()
    }

    fn v3_config() -> ConfigItem {
        let binding = binding_json("vk");
        let link = link_with(&[
            ("v", "3"),
            ("name", "MRTT bound"),
            ("host", "203.0.113.7"),
            ("peer", "56001"),
            ("password", "fixture-password"),
            ("binding", &binding),
        ]);
        crate::config::parse_link(&link).unwrap()
    }

    #[test]
    fn server_binding_goes_to_the_environment_and_not_to_arguments() {
        let config = v3_config();
        let root = std::env::temp_dir().join(format!("lalune-mrtt-bound-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let mut settings = Settings::default();
        let env = mrtt_env(&config, &settings, &root).unwrap();
        let field = |key: &str| {
            env.iter()
                .find(|(name, _)| *name == key)
                .map(|(_, value)| value.clone())
                .unwrap_or_default()
        };
        assert_eq!(field("MRTT_BINDING_PROVIDER"), "vk");
        assert_eq!(field("MRTT_BINDING_URL"), "https://203.0.113.7:56002/api/turn-binding");
        assert_eq!(field("MRTT_BINDING_GRANT"), "A".repeat(43));
        assert!(field("MRTT_BINDING_DNS_DOMAIN").is_empty());

        settings.mrtt_binding_provider = "max".into();
        let env = mrtt_env(&config, &settings, &root).unwrap();
        let field = |key: &str| {
            env.iter()
                .find(|(name, _)| *name == key)
                .map(|(_, value)| value.clone())
                .unwrap_or_default()
        };
        assert_eq!(field("MRTT_BINDING_PROVIDER"), "max");
        assert_eq!(field("MRTT_BINDING_GRANT"), "B".repeat(43));
        assert_eq!(field("MRTT_BINDING_DNS_DOMAIN"), "t.example.org");

        // A server binding needs no VK hashes and no personal MAX.
        let args = build_mrtt_args(&config, &settings, CORE_LISTEN_PORT, &root).unwrap();
        assert!(!args.iter().any(|arg| arg == "-vk"));
        assert!(!args.iter().any(|arg| arg == "-personal-max"));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn mrtt_without_hashes_is_rejected() {
        let settings = Settings::default();
        let root = std::env::temp_dir().join(format!("lalune-mrtt-nohash-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let error = build_mrtt_args(&v2_config(), &settings, CORE_LISTEN_PORT, &root)
            .unwrap_err()
            .to_string();
        assert!(error.contains("нет VK-хешей"), "{error}");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn settings_normalize_sanitizes_mrtt_fields() {
        let mut settings = Settings::default();
        settings.mrtt_workers = 500;
        settings.mrtt_obfs = "nonsense".into();
        settings.mrtt_turn_transport = "quic".into();
        settings.mrtt_captcha_mode = "weird".into();
        settings.mrtt_native_srtp = "plain".into();
        settings.mrtt_binding_provider = "telemost".into();
        settings.mrtt_go_dns = "  ".into();
        settings.normalize();
        assert_eq!(settings.mrtt_workers, 162);
        assert_eq!(settings.mrtt_obfs, "audio");
        assert_eq!(settings.mrtt_turn_transport, "udp");
        assert_eq!(settings.mrtt_captcha_mode, "auto");
        assert_eq!(settings.mrtt_native_srtp, "auto");
        assert_eq!(settings.mrtt_binding_provider, "");
        assert_eq!(settings.mrtt_go_dns, "yandex");
    }

    #[test]
    fn mrtt_subscription_imports_the_first_profile() {
        let inner = link_with(&[
            ("v", "2"),
            ("host", "203.0.113.7"),
            ("peer", "56001"),
            ("password", "fixture-password"),
        ]);
        let document = serde_json::json!({
            "v": 1,
            "name": "MRTT подписка",
            "links": [{"name": "Первый", "link": inner}]
        })
        .to_string();
        let link = format!("mrttsub://{}", crate::mrtt::encrypt_payload(&document, &NONCE));
        let config = crate::config::parse_link(&link).unwrap();
        assert_eq!(config.protocol, "MRTT");
        assert_eq!(config.name, "Первый");
        assert_eq!(config.peer, "203.0.113.7:56001");
        assert!(config.raw_link.starts_with("mrtt://"));
    }
}

#[cfg(test)]
mod jazz_pool_validation_tests {
    use super::validate_jazz_worker_capacity;
    use serde_json::json;

    #[test]
    fn rejects_a_single_room_for_a_multi_worker_pool() {
        let data = json!({"join_link":"invite"});
        let error = validate_jazz_worker_capacity(&data, 30).unwrap_err().to_string();
        assert!(error.contains("has 1 provisioned room"));
        assert!(error.contains("--n 30"));
    }

    #[test]
    fn accepts_a_server_provisioned_pool_with_matching_count() {
        let data = json!({
            "worker_count": 2,
            "worker_rooms": [
                {"join_link":"room-1", "connector_url":"connector-1"},
                {"join_link":"room-2", "connector_url":"connector-2"}
            ]
        });
        assert!(validate_jazz_worker_capacity(&data, 2).is_ok());
    }

    #[test]
    fn rejects_mismatched_worker_count_and_room_array() {
        let data = json!({
            "worker_count": 30,
            "worker_rooms": [{"join_link":"room-1", "connector_url":"connector-1"}]
        });
        let error = validate_jazz_worker_capacity(&data, 1).unwrap_err().to_string();
        assert!(error.contains("does not match worker_rooms"));
    }
}

#[cfg(test)]
mod wdtt_tests {
    use super::*;
    use crate::config::ConfigItem;

    const REAL_LINK: &str = "wdtt://82.40.38.237:56005:56006:9000:uVCF2Nf6dZK8hEKe:sBvxpZXkz_CAoAstXFslhAZmukJ8rI54l8sJDEbQOO4,BRtpXEy74qSrZ-6A6QS5THpi9qoQx7-4JzBRWU4f9Q0,Yb_jusGtRZxh3MFVSmbOqVb6cZm5McRKzrH4YPWE_xM";

    fn config_with_link(link: &str) -> ConfigItem {
        ConfigItem {
            id: 0,
            protocol: "WDTToR".into(),
            peer: String::new(),
            password: String::new(),
            hashes: String::new(),
            name: "test".into(),
            raw_link: link.into(),
        }
    }

    #[test]
    fn recognizes_wdtt_ids() {
        for id in ["WDTToR", "wdtto", "WDTT", "WDTToR (WDTT)"] {
            assert_eq!(ProtocolKind::from_id(id), Some(ProtocolKind::Wdtt), "{id}");
        }
        assert_eq!(ProtocolKind::Wdtt.id(), "WDTToR");
        assert_eq!(ProtocolKind::Wdtt.display_name(), "WDTToR (WDTT)");
        assert_eq!(ProtocolKind::Wdtt.local_filename(), "wdtt-core");
    }

    #[test]
    fn link_is_passed_through_verbatim() {
        let settings = Settings::default();
        let args = build_wdtt_args(&config_with_link(REAL_LINK), &settings).unwrap();
        let idx = args.iter().position(|a| a == "--link").expect("--link");
        assert_eq!(args[idx + 1], REAL_LINK);
        // The password must not be duplicated on the command line.
        assert!(!args.iter().any(|a| a == "--password"));
        // Events are always on so the UI sees readiness.
        assert!(args.iter().any(|a| a == "--events"));
    }

    #[test]
    fn manual_mode_uses_config_hashes() {
        let mut settings = Settings::default();
        settings.wdtt_workers = 18;
        settings.wdtt_obfs = "video".into();
        settings.wdtt_local_port = 9100;
        let config = ConfigItem {
            peer: "1.2.3.4:56005".into(),
            password: "secret".into(),
            hashes: "hashone1,hashtwo2".into(),
            ..config_with_link("")
        };
        let args = build_wdtt_args(&config, &settings).unwrap();
        let value = |flag: &str| -> String {
            let i = args.iter().position(|a| a == flag).expect(flag);
            args[i + 1].clone()
        };
        assert_eq!(value("--peer"), "1.2.3.4:56005");
        assert_eq!(value("--password"), "secret");
        assert_eq!(value("--vk"), "hashone1,hashtwo2");
        assert_eq!(value("--workers"), "18");
        assert_eq!(value("--obfs"), "video");
        assert_eq!(value("--listen"), "127.0.0.1:9100");
        // LaLune must know the interface name to bind its latency probe.
        assert_eq!(value("--tun-name"), crate::vpn::WDTT_TUN_NAME);
    }

    #[test]
    fn auto_api_mode_falls_back_to_settings_hashes() {
        let mut settings = Settings::default();
        settings.wdtt_vk_auth_mode = "autoApi".into();
        settings.vk_hashes = "fromApi123,fromApi456".into();
        let config = ConfigItem {
            peer: "1.2.3.4:56005".into(),
            password: "secret".into(),
            hashes: String::new(),
            ..config_with_link("")
        };
        let args = build_wdtt_args(&config, &settings).unwrap();
        let i = args.iter().position(|a| a == "--vk").expect("--vk");
        assert_eq!(args[i + 1], "fromApi123,fromApi456");
    }

    #[test]
    fn missing_credentials_are_rejected() {
        let settings = Settings::default();
        let no_peer = ConfigItem {
            password: "secret".into(),
            hashes: "h1".into(),
            ..config_with_link("")
        };
        assert!(build_wdtt_args(&no_peer, &settings).is_err());

        let no_password = ConfigItem {
            peer: "1.2.3.4:56005".into(),
            hashes: "h1".into(),
            ..config_with_link("")
        };
        assert!(build_wdtt_args(&no_password, &settings).is_err());

        let no_hashes = ConfigItem {
            peer: "1.2.3.4:56005".into(),
            password: "secret".into(),
            ..config_with_link("")
        };
        assert!(build_wdtt_args(&no_hashes, &settings).is_err());
    }

    #[test]
    fn worker_count_is_normalized() {
        let mut settings = Settings::default();
        settings.wdtt_workers = 0;
        settings.normalize();
        assert_eq!(settings.wdtt_workers, 9);

        settings.wdtt_workers = 20;
        settings.normalize();
        assert_eq!(settings.wdtt_workers, 18, "must round down to a multiple of 9");

        settings.wdtt_workers = 500;
        settings.normalize();
        assert_eq!(settings.wdtt_workers, 108);
    }

    #[test]
    fn settings_normalize_sanitizes_wdtt_fields() {
        let mut settings = Settings::default();
        settings.wdtt_obfs = "nonsense".into();
        settings.wdtt_vk_auth_mode = "weird".into();
        settings.wdtt_local_port = 1;
        settings.normalize();
        assert_eq!(settings.wdtt_obfs, "audio");
        assert_eq!(settings.wdtt_vk_auth_mode, "manual");
        assert_eq!(settings.wdtt_local_port, 1024);
    }
}
