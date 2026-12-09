// SPDX-License-Identifier: Apache-2.0
//
// VK: получение токена (встроенный Go-фетчер), валидация, auto-calls.

use anyhow::{anyhow, Context, Result};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::process::Command;

use crate::events::{Event, EventBus};

pub const VK_API_BASE: &str = "https://api.vk.ru/method/";
pub const VK_API_VERSION: &str = "5.199";

pub const VK_CLIENT_ID: &str = "7793118";
pub const VK_SCOPE: &str = "1073737727";
pub const VK_REDIRECT_URI: &str = "https://oauth.vk.ru/blank.html";

/// Legacy fallback scripts, used only when the embedded fetcher is missing
/// (a `cargo build` in a checkout that never ran `Core/TokenFetcher/build.sh`).
pub const TOKEN_PS1_URL: &str =
    "https://raw.githubusercontent.com/Endlad2/LaLune/refs/heads/main/Token.ps1";
pub const TOKEN_SH_URL: &str =
    "https://raw.githubusercontent.com/Endlad2/LaLune/refs/heads/main/Token.sh";

/// Ход входа в ВК: что именно сейчас происходит.
///
/// Пользователь нажимает «Войти» и должен сразу увидеть окно с объяснением.
/// Раньше между нажатием и появлением браузера не было ничего: на новой машине
/// фетчер молча скачивал ~120 МиБ, а при ошибке (например, нет DISPLAY под
/// pkexec) не оставалось вообще никакого следа, кроме файла лога.
#[derive(Debug, Clone, Default)]
pub struct LoginProgress {
    pub running: bool,
    /// starting | checking | downloading | opening | waiting | done | error
    pub stage: String,
    pub percent: i32,
    pub message: String,
}

static LOGIN: std::sync::OnceLock<std::sync::Mutex<LoginProgress>> = std::sync::OnceLock::new();

fn login_state() -> &'static std::sync::Mutex<LoginProgress> {
    LOGIN.get_or_init(|| std::sync::Mutex::new(LoginProgress::default()))
}

fn set_login_progress(percent: i32, stage: &str, message: &str) {
    if let Ok(mut state) = login_state().lock() {
        state.running = !matches!(stage, "done" | "error");
        state.percent = percent.clamp(0, 100);
        state.stage = stage.to_string();
        state.message = message.to_string();
    }
}

/// Разбирает строку прогресса фетчера: `LALUNE_PROGRESS <процент> <этап> <текст>`.
///
/// Формат — единственный контракт между двумя программами, у которых нет
/// общего кода, поэтому он разбирается отдельной функцией и покрыт тестами.
/// Текст может содержать пробелы: он берётся как остаток строки.
pub fn parse_progress_line(line: &str) -> Option<(i32, String, String)> {
    let rest = line.trim().strip_prefix("LALUNE_PROGRESS ")?;
    let mut parts = rest.splitn(3, ' ');
    let percent = parts.next()?.parse::<i32>().ok()?;
    let stage = parts.next()?.trim();
    let message = parts.next().unwrap_or("").trim();
    if stage.is_empty() {
        return None;
    }
    Some((percent, stage.to_string(), message.to_string()))
}

/// Снимок хода входа для HTTP-ответа.
pub fn login_snapshot() -> LoginProgress {
    login_state().lock().map(|state| state.clone()).unwrap_or_default()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VkTokenState {
    pub has_token: bool,
    pub fetching: bool,
    pub progress: i32,
    pub message: String,
}

impl Default for VkTokenState {
    fn default() -> Self {
        Self {
            has_token: false,
            fetching: false,
            progress: 0,
            message: String::new(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VkLoginResponse {
    pub ok: bool,
    pub needs_ui: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auth_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

/// Строит URL страницы авторизации VK (для мобильных платформ).
pub fn auth_url() -> String {
    format!(
        "https://oauth.vk.ru/authorize?client_id={}&scope={}&redirect_uri={}&display=page&response_type=token&revoke=1&v=5.199",
        VK_CLIENT_ID,
        VK_SCOPE,
        urlencode(VK_REDIRECT_URI)
    )
}

fn urlencode(s: &str) -> String {
    s.replace(':', "%3A").replace('/', "%2F")
}

/// Читает token.json из appDir. Поддерживает "Token" и "token".
pub fn read_token(app_dir: &PathBuf) -> Option<String> {
    let path = app_dir.join("token.json");
    let data = std::fs::read_to_string(&path).ok()?;
    let v: serde_json::Value = serde_json::from_str(&data).ok()?;

    if let Some(t) = v.get("Token").and_then(|x| x.as_str()) {
        if !t.trim().is_empty() {
            return Some(t.trim().to_string());
        }
    }
    if let Some(t) = v.get("token").and_then(|x| x.as_str()) {
        if !t.trim().is_empty() {
            return Some(t.trim().to_string());
        }
    }
    None
}

/// Сохраняет токен в token.json.
pub fn save_token(app_dir: &PathBuf, token: &str) -> Result<()> {
    let path = app_dir.join("token.json");
    let payload = serde_json::json!({
        "Token": token,
        "SavedAt": chrono::Utc::now().to_rfc3339(),
    });
    std::fs::write(path, serde_json::to_string_pretty(&payload)?)?;
    Ok(())
}

pub fn delete_token(app_dir: &PathBuf) -> Result<()> {
    let path = app_dir.join("token.json");
    if path.exists() {
        std::fs::remove_file(path)?;
    }
    Ok(())
}

pub fn token_state(app_dir: &PathBuf) -> VkTokenState {
    let has = read_token(app_dir).is_some();
    let login = login_snapshot();
    // Токен мог появиться, пока окно ещё открыто: тогда вход завершён,
    // независимо от того, что успел сообщить фетчер.
    if has {
        return VkTokenState {
            has_token: true,
            fetching: false,
            progress: 100,
            message: if login.stage == "done" && !login.message.is_empty() {
                login.message.clone()
            } else {
                "VK token active".into()
            },
        };
    }
    VkTokenState {
        has_token: false,
        fetching: login.running,
        progress: login.percent,
        message: login.message.clone(),
    }
}

/// Embedded Go token fetcher (gzip-compressed), linked by `build.rs`.
///
/// The backend ships the fetcher inside its own binary: on login it is
/// unpacked into `<appDir>/token-fetcher/` and executed. It installs the
/// Playwright Chromium itself when the machine does not have one yet.
#[cfg(all(has_embedded_token_fetcher, target_os = "windows"))]
const EMBEDDED_TOKEN_FETCHER: &[u8] =
    include_bytes!("../assets/token-fetcher-windows-amd64.exe.gz");
#[cfg(all(has_embedded_token_fetcher, target_os = "linux", target_arch = "aarch64"))]
const EMBEDDED_TOKEN_FETCHER: &[u8] = include_bytes!("../assets/token-fetcher-linux-arm64.gz");
#[cfg(all(has_embedded_token_fetcher, target_os = "linux", not(target_arch = "aarch64")))]
const EMBEDDED_TOKEN_FETCHER: &[u8] = include_bytes!("../assets/token-fetcher-linux-amd64.gz");

/// Directory (relative to appDir) where the unpacked fetcher lives.
const FETCHER_DIR: &str = "token-fetcher";

fn fetcher_file_name() -> &'static str {
    if cfg!(target_os = "windows") {
        "token-fetcher.exe"
    } else {
        "token-fetcher"
    }
}

/// Writes the embedded fetcher next to the token file and returns its path.
///
/// The file is rewritten on every login: it is small, and a stale binary from
/// an older app version must never be executed.
#[cfg(all(has_embedded_token_fetcher, any(target_os = "windows", target_os = "linux")))]
fn extract_embedded_fetcher(app_dir: &Path) -> Result<PathBuf> {
    let dir = app_dir.join(FETCHER_DIR);
    std::fs::create_dir_all(&dir)
        .with_context(|| format!("cannot create {}", dir.display()))?;
    let path = dir.join(fetcher_file_name());

    let mut decoder = flate2::read::GzDecoder::new(EMBEDDED_TOKEN_FETCHER);
    let mut binary = Vec::new();
    decoder
        .read_to_end(&mut binary)
        .context("embedded token fetcher is corrupted")?;
    if binary.len() < 1024 {
        return Err(anyhow!("embedded token fetcher is truncated"));
    }

    // Write through a temporary file so a half-written binary is never run.
    let staging = dir.join(format!("{}.tmp", fetcher_file_name()));
    std::fs::write(&staging, &binary)
        .with_context(|| format!("cannot write {}", staging.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut perms = std::fs::metadata(&staging)?.permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&staging, perms)?;
    }
    std::fs::rename(&staging, &path)
        .with_context(|| format!("cannot install {}", path.display()))?;
    Ok(path)
}

/// Переменные графической сессии пользователя, если backend запущен через
/// pkexec/sudo.
///
/// Под pkexec окружение урезано, и `DISPLAY`/`WAYLAND_DISPLAY` до потомков не
/// доходят. Chromium в этом случае падает с «Missing X server or $DISPLAY», а
/// пользователь видит только «нажал — ничего не произошло». Забираем значения
/// из окружения процессов того же пользователя: у любого живого процесса его
/// графической сессии они есть.
#[cfg(target_os = "linux")]
fn graphical_session_env() -> Vec<(&'static str, String)> {
    // Если рабочий дисплей уже в окружении, ничего не выдумываем. Проверяем
    // именно работоспособность: DISPLAY может быть задан, но указывать на
    // сессию, которой уже нет (backend пережил перезапуск графики), и тогда
    // браузер запустится и сразу закроется — «playwright: target closed».
    let current = std::env::var("DISPLAY").ok();
    if current.as_deref().is_some_and(display_socket_exists) {
        return Vec::new();
    }
    if std::env::var_os("WAYLAND_DISPLAY").is_some() {
        return Vec::new();
    }
    let Some(uid) = crate::state::session_user_uid() else {
        return Vec::new();
    };
    // DBUS_SESSION_BUS_ADDRESS тоже нужен: без него Chromium не может
    // достучаться до шины сессии и часть подсистем инициализируется в
    // урезанном режиме.
    const WANTED: [&str; 5] = [
        "DISPLAY",
        "WAYLAND_DISPLAY",
        "XAUTHORITY",
        "XDG_RUNTIME_DIR",
        "DBUS_SESSION_BUS_ADDRESS",
    ];
    let mut found: Vec<(&'static str, String)> = Vec::new();
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return found;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(pid) = name.to_str().and_then(|value| value.parse::<u32>().ok()) else {
            continue;
        };
        // Только процессы этого же пользователя: чужие переменные — не наши.
        let Ok(metadata) = std::fs::metadata(entry.path()) else { continue };
        use std::os::unix::fs::MetadataExt;
        if metadata.uid() != uid {
            continue;
        }
        let Ok(raw) = std::fs::read(entry.path().join("environ")) else { continue };
        for pair in raw.split(|byte| *byte == 0) {
            let Ok(text) = std::str::from_utf8(pair) else { continue };
            let Some((key, value)) = text.split_once('=') else { continue };
            let Some(wanted) = WANTED.iter().find(|name| **name == key) else {
                continue;
            };
            if value.is_empty() || found.iter().any(|(known, _)| known == wanted) {
                continue;
            }
            // Мёртвый DISPLAY хуже отсутствующего: с ним браузер стартует и
            // молча падает. Берём только тот, чей сокет существует.
            if *wanted == "DISPLAY" && !display_socket_exists(value) {
                continue;
            }
            found.push((wanted, value.to_string()));
        }
        // DISPLAY и WAYLAND_DISPLAY вместе встречаются у одной сессии, но
        // XAUTHORITY может лежать в другом процессе — дочитываем до конца.
        if found.len() == WANTED.len() {
            break;
        }
        let _ = pid;
    }
    found
}

#[cfg(not(target_os = "linux"))]
fn graphical_session_env() -> Vec<(&'static str, String)> {
    Vec::new()
}

/// Runs the fetcher as the desktop user instead of root.
///
/// ⚠️ This is not tidiness — it is the difference between a login window and no
/// window at all. The backend is elevated (pkexec/sudo), so the fetcher and the
/// Chromium it starts inherit root. Chromium then creates its window inside the
/// user's X session as a foreign uid: `xwininfo` reports `IsViewable`, the
/// window is in `wmctrl -l`, and the screen still shows the desktop behind it,
/// because the window is never painted. Running as the session user makes the
/// window render normally.
///
/// Also rewrites HOME/USER/LOGNAME: Chromium resolves its profile and its
/// per-user cache from them, and as root they would point at /root.
#[cfg(target_os = "linux")]
fn run_as_session_user(command: &mut Command) {
    use std::os::unix::process::CommandExt;

    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    // UID пользователя сессии. PKEXEC_UID/SUDO_UID есть не всегда: если
    // backend подняли иначе (systemd, ручной запуск от root), их не будет, и
    // без запасного варианта фетчер снова остался бы root'ом с невидимым
    // окном. Владелец каталога данных — всегда тот, кто пользуется LaLune.
    let Some(uid) = crate::state::session_user_uid().or_else(|| {
        let app_dir = crate::state::app_dir().ok()?;
        use std::os::unix::fs::MetadataExt;
        let metadata = std::fs::metadata(&app_dir).ok()?;
        (metadata.uid() != 0).then_some(metadata.uid())
    }) else {
        return;
    };
    let Some(home) = crate::state::session_user_home().or_else(|| {
        let passwd = std::fs::read_to_string("/etc/passwd").ok()?;
        passwd.lines().find_map(|line| {
            let mut fields = line.split(':');
            let _name = fields.next()?;
            let _password = fields.next()?;
            let id = fields.next()?.parse::<u32>().ok()?;
            let _gid = fields.next()?;
            let home = fields.next()?;
            (id == uid).then(|| std::path::PathBuf::from(home))
        })
    }) else {
        return;
    };
    let user = std::fs::read_to_string("/etc/passwd")
        .ok()
        .and_then(|passwd| {
            passwd
                .lines()
                .find(|line| line.split(':').nth(2).and_then(|v| v.parse::<u32>().ok()) == Some(uid))
                .and_then(|line| line.split(':').next().map(str::to_string))
        })
        .unwrap_or_else(|| uid.to_string());

    command
        .env("HOME", &home)
        .env("USER", &user)
        .env("LOGNAME", &user);
    unsafe {
        command.as_std_mut().pre_exec(move || {
            if libc::setgroups(0, std::ptr::null()) != 0
                || libc::setgid(uid) != 0
                || libc::setuid(uid) != 0
            {
                return Err(std::io::Error::last_os_error());
            }
            Ok(())
        });
    }
}

/// Gives the desktop user ownership of the files the fetcher writes.
///
/// The browser profile and the downloaded browsers live under the app
/// directory, which the elevated backend may have created as root. Once the
/// fetcher runs as the user, root-owned paths are unwritable and Playwright
/// would try to download 120 MiB again on every login.
#[cfg(target_os = "linux")]
fn hand_to_session_user(path: &Path) {
    use std::os::unix::fs::MetadataExt;

    if unsafe { libc::geteuid() } != 0 {
        return;
    }
    let Some(uid) = crate::state::session_user_uid().or_else(|| {
        let app_dir = crate::state::app_dir().ok()?;
        let metadata = std::fs::metadata(&app_dir).ok()?;
        (metadata.uid() != 0).then_some(metadata.uid())
    }) else {
        return;
    };
    let Ok(metadata) = std::fs::metadata(path) else {
        return;
    };
    // ⚠️ Рекурсия выполняется ВСЕГДА, даже если сам каталог уже принадлежит
    // пользователю. Раньше здесь был ранний выход по владельцу верхнего
    // каталога, и root-овые подкаталоги внутри оставались нетронутыми:
    // `vk-token-fetcher` принадлежал пользователю, а `userdata` внутри — root,
    // Chromium не мог писать в профиль и падал сразу после запуска. Снаружи
    // это выглядело как «playwright: target closed».
    let owned_by_user = metadata.uid() == uid;
    if !owned_by_user && std::os::unix::fs::chown(path, Some(uid), Some(uid)).is_err() {
        return;
    }
    if metadata.is_dir() {
        if let Ok(entries) = std::fs::read_dir(path) {
            for entry in entries.flatten() {
                hand_to_session_user(&entry.path());
            }
        }
    }
}

/// Проверяет, что для `DISPLAY` существует локальный X-сокет.
///
/// `DISPLAY` вида `:0` или `host:0.0`; сокет есть только у локального
/// дисплея — `/tmp/.X11-unix/X0`. Удалённый дисплей пропускаем: проверить его
/// отсюда нельзя, а мешать не за что.
#[cfg(target_os = "linux")]
fn display_socket_exists(display: &str) -> bool {
    let Some((host, rest)) = display.split_once(':') else {
        return false;
    };
    if !host.is_empty() && host != "unix" {
        return true;
    }
    let number = rest.split('.').next().unwrap_or("");
    if number.is_empty() || !number.chars().all(|c| c.is_ascii_digit()) {
        return false;
    }
    std::path::Path::new(&format!("/tmp/.X11-unix/X{number}")).exists()
}

#[cfg(not(target_os = "linux"))]
fn display_socket_exists(_display: &str) -> bool {
    true
}

#[cfg(not(target_os = "linux"))]
fn run_as_session_user(_command: &mut Command) {}

#[cfg(not(target_os = "linux"))]
fn hand_to_session_user(_path: &Path) {}

/// Launches the token fetcher in a detached process.
///
/// The fetcher opens a browser window and may take minutes, so this returns as
/// soon as the process is spawned; the UI polls `/vk/token/state` and shows the
/// progress the fetcher reports on its stdout.
pub async fn launch_token_fetcher(app_dir: &PathBuf, events: EventBus) -> Result<()> {
    let token_path = app_dir.join("token.json");

    // Второй вход при уже открытом окне только наплодил бы браузеров.
    if login_snapshot().running {
        return Err(anyhow!("Вход в ВК уже открыт — завершите его в окне браузера"));
    }
    // Окно входа должно ожить сразу, даже если дальше всё пойдёт не по
    // встроенному пути (legacy Token.sh/Token.ps1).
    set_login_progress(3, "starting", "Запускаю подготовку входа в ВК…");

    #[cfg(all(has_embedded_token_fetcher, any(target_os = "windows", target_os = "linux")))]
    {
        let binary = extract_embedded_fetcher(app_dir)?;
        let log_path = app_dir.join("token-fetcher.log");
        let log_file = std::fs::File::create(&log_path)
            .with_context(|| format!("cannot create {}", log_path.display()))?;

        // stdout читаем сами: строки прогресса рисуют окно входа, остальное
        // дублируем в файл лога, чтобы разбор после сбоя оставался возможным.
        let mut command = Command::new(&binary);
        command
            .arg("--token-path")
            .arg(&token_path)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        for (key, value) in graphical_session_env() {
            command.env(key, value);
        }
        // Chromium под root создаёт окно, которое X считает видимым, а на
        // экране его нет: композитор сессии пользователя его не отрисовывает.
        // Отдаём процесс пользователю сессии, а вместе с ним и каталоги,
        // которые root успел создать: профиль браузера и скачанные браузеры.
        hand_to_session_user(&app_dir.join(FETCHER_DIR));
        hand_to_session_user(&app_dir.join("vk-token-fetcher"));
        run_as_session_user(&mut command);

        #[cfg(target_os = "windows")]
        {
            // DETACHED_PROCESS: the fetcher owns its browser window, and we do
            // not want a console attached to the backend's process.
            // `tokio::process::Command::creation_flags` is inherent on Windows.
            const DETACHED_PROCESS: u32 = 0x0000_0008;
            command.creation_flags(DETACHED_PROCESS);
        }

        let mut child = command
            .spawn()
            .with_context(|| format!("cannot start {}", binary.display()))?;
        let pid = child.id().unwrap_or(0);
        set_login_progress(5, "starting", "Запускаю подготовку входа в ВК…");
        events.emit(Event::log(format!(
            "[VK] token fetcher started (pid {pid}), log: {}",
            log_path.display()
        )));

        // Поток-читатель: пока фетчер жив, приложение видит его состояние.
        let app_dir = app_dir.clone();
        let reader_events = events.clone();
        if let Some(stdout) = child.stdout.take() {
            let stderr = child.stderr.take();
            tokio::spawn(async move {
                use std::io::Write;
                use tokio::io::{AsyncBufReadExt, BufReader};
                let mut log = log_file;
                let mut lines = BufReader::new(stdout).lines();
                let mut tail: Vec<String> = Vec::new();
                while let Ok(Some(line)) = lines.next_line().await {
                    let _ = writeln!(log, "{line}");
                    if let Some((percent, stage, message)) = parse_progress_line(&line) {
                        set_login_progress(percent, &stage, &message);
                        continue;
                    }
                    if !line.trim().is_empty() {
                        reader_events.emit(Event::log(format!("[VK] {line}")));
                        tail.push(line);
                        if tail.len() > 20 {
                            tail.remove(0);
                        }
                    }
                }
                // stderr фетчера содержит причину отказа (нет DISPLAY, ошибка
                // загрузки). Без него окно показало бы только «не вышло».
                if let Some(stderr) = stderr {
                    let mut errors = BufReader::new(stderr).lines();
                    while let Ok(Some(line)) = errors.next_line().await {
                        let _ = writeln!(log, "{line}");
                        if !line.trim().is_empty() {
                            reader_events.emit(Event::log(format!("[VK] {line}")));
                            tail.push(line);
                            if tail.len() > 20 {
                                tail.remove(0);
                            }
                        }
                    }
                }
                let status = child.wait().await;
                let has_token = read_token(&app_dir).is_some();
                if has_token {
                    set_login_progress(100, "done", "Вход выполнен, токен получен");
                } else if login_snapshot().stage == "error" {
                    // Фетчер уже назвал причину — её и оставляем.
                } else {
                    let reason = tail
                        .iter()
                        .rev()
                        .find(|line| line.to_lowercase().contains("ошибка") || line.contains("не "))
                        .cloned()
                        .unwrap_or_else(|| match status {
                            Ok(code) => format!("вход не завершён (код {code})"),
                            Err(error) => format!("процесс входа завершился: {error}"),
                        });
                    set_login_progress(100, "error", &reason);
                }
            });
        }
        return Ok(());
    }

    #[cfg(all(not(has_embedded_token_fetcher), target_os = "windows"))]
    {
        let _ = &token_path;
        let inner = format!(
            "$ErrorActionPreference='Continue'; \
             try {{ irm {} | iex }} \
             catch {{ Write-Host ('[Token.ps1] ' + $_.Exception.Message) -ForegroundColor Red; \
             Read-Host 'Press Enter to close' }}",
            TOKEN_PS1_URL
        );
        let status = Command::new("cmd")
            .args([
                "/c",
                "start",
                "",
                "powershell",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-Command",
                &inner,
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await?;
        if !status.success() {
            return Err(anyhow!("failed to start PowerShell (exit {:?})", status.code()));
        }
        events.emit(Event::log(
            "[VK] token fetcher is not embedded; launched the legacy Token.ps1",
        ));
        // Встроенного фетчера нет: прогресса не будет, но окно должно
        // объяснить, что происходит, а не молчать.
        set_login_progress(
            40,
            "waiting",
            "Открыл окно авторизации (встроенный фетчер недоступен)…",
        );
        Ok(())
    }

    #[cfg(all(not(has_embedded_token_fetcher), target_os = "linux"))]
    {
        let _ = &token_path;
        let cmd_line = format!("curl -fsSL {} | bash", TOKEN_SH_URL);
        let child = Command::new("bash")
            .args(["-c", &cmd_line])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        set_login_progress(
            40,
            "waiting",
            "Открыл окно авторизации (встроенный фетчер недоступен)…",
        );
        events.emit(Event::log(format!(
            "[VK] token fetcher is not embedded; launched the legacy Token.sh (pid {})",
            child.id().unwrap_or(0)
        )));
        Ok(())
    }

    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = (app_dir, events);
        Err(anyhow!("unsupported platform for token fetcher"))
    }
}

// ============================================================
//  VK API client (calls.start / calls.forceFinish)
// ============================================================

pub struct VkApiClient {
    http: Client,
    pub token: String,
}

#[derive(Debug, Default, Clone)]
pub struct VkCallStartResult {
    pub call_id: String,
    pub hash: String,
    pub error_code: i32,
    pub error_message: String,
    pub failed: bool,
}

impl VkCallStartResult {
    pub fn is_success(&self) -> bool {
        !self.call_id.is_empty() && !self.hash.is_empty()
    }
    pub fn token_invalid(&self) -> bool {
        matches!(self.error_code, 4 | 5 | 27 | 28)
    }
}

impl VkApiClient {
    pub fn new(token: String) -> Self {
        let http = Client::builder()
            .timeout(Duration::from_secs(8))
            .build()
            .expect("http client");
        Self { http, token }
    }

    async fn call(
        &self,
        method: &str,
        params: &[(&str, &str)],
    ) -> Result<serde_json::Value> {
        let url = format!("{}{}", VK_API_BASE, method);
        let mut form: Vec<(String, String)> = params
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        form.push(("v".to_string(), VK_API_VERSION.to_string()));

        let resp = self
            .http
            .post(&url)
            .bearer_auth(&self.token)
            .header("Content-Type", "application/x-www-form-urlencoded")
            .header("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")
            .header("Accept", "*/*")
            .header("Origin", "https://vk.com")
            .header("Referer", "https://vk.com/")
            .form(&form)
            .send()
            .await?
            .json::<serde_json::Value>()
            .await?;
        Ok(resp)
    }

    pub async fn start_call(&self) -> VkCallStartResult {
        let j = match self.call("calls.start", &[]).await {
            Ok(v) => v,
            Err(e) => {
                return VkCallStartResult {
                    failed: true,
                    error_message: e.to_string(),
                    ..Default::default()
                }
            }
        };

        if let Some(err) = j.get("error") {
            return VkCallStartResult {
                error_code: err
                    .get("error_code")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0) as i32,
                error_message: err
                    .get("error_msg")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                failed: true,
                ..Default::default()
            };
        }

        let resp = match j.get("response") {
            Some(r) => r,
            None => {
                return VkCallStartResult {
                    failed: true,
                    error_message: "no response in calls.start".into(),
                    ..Default::default()
                }
            }
        };

        let call_id = resp
            .get("call_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let ok_join_link = resp
            .get("ok_join_link")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let join_link = resp
            .get("join_link")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();

        let mut hash = ok_join_link;
        if hash.is_empty() && !join_link.is_empty() {
            if let Some(seg) = join_link.rsplit('/').next() {
                hash = seg.to_string();
            }
        }

        if call_id.is_empty() || hash.is_empty() {
            return VkCallStartResult {
                failed: true,
                error_message: "empty call_id/hash".into(),
                ..Default::default()
            };
        }
        VkCallStartResult {
            call_id,
            hash,
            ..Default::default()
        }
    }

    pub async fn force_finish(&self, call_id: &str) -> bool {
        match self.call("calls.forceFinish", &[("call_id", call_id)]).await {
            Ok(j) => j.get("error").is_none(),
            Err(_) => false,
        }
    }
}

/// Как в Go-версии: ceil(workers / autoApiWorkers), ограничено 1..6.
pub fn call_count_for_workers(workers: i32, auto_api_workers: i32) -> i32 {
    let aw = if auto_api_workers <= 0 {
        crate::settings::DEFAULT_AUTO_API_WORKERS
    } else {
        auto_api_workers
    };
    let w = if workers <= 0 {
        crate::settings::DEFAULT_WORKERS
    } else {
        workers
    };
    let count = ((w as f64) / (aw as f64)).ceil() as i32;
    count.clamp(1, 6)
}

/// Проверяет токен через users.get — возвращает true, если токен валиден.
pub async fn validate_token(token: &str) -> Result<bool> {
    let client = VkApiClient::new(token.to_string());
    let j = client.call("users.get", &[]).await?;
    Ok(j.get("error").is_none())
}

#[cfg(test)]
mod login_progress_tests {
    use super::*;

    /// Формат строки — контракт с Go-фетчером, у которого нет общего с нами
    /// кода. Если он поедет, окно входа замрёт на «Запускаю…» без ошибки.
    #[test]
    fn parses_the_line_the_fetcher_writes() {
        let (percent, stage, message) =
            parse_progress_line("LALUNE_PROGRESS 20 downloading Скачиваю браузер (~120 МиБ), это займёт несколько минут…")
                .expect("строка прогресса должна разбираться");
        assert_eq!(percent, 20);
        assert_eq!(stage, "downloading");
        // Текст содержит пробелы и запятые — он берётся целиком.
        assert_eq!(message, "Скачиваю браузер (~120 МиБ), это займёт несколько минут…");
    }

    #[test]
    fn ignores_everything_that_is_not_progress() {
        // Обычные строки лога фетчера не должны приниматься за прогресс.
        assert!(parse_progress_line("[LaLune] Профиль Chromium: /tmp/x").is_none());
        assert!(parse_progress_line("").is_none());
        assert!(parse_progress_line("LALUNE_PROGRESS").is_none());
        assert!(parse_progress_line("LALUNE_PROGRESS abc waiting").is_none());
        assert!(parse_progress_line("LALUNE_PROGRESS 10").is_none());
    }

    #[test]
    fn accepts_a_stage_without_a_message() {
        let (percent, stage, message) =
            parse_progress_line("LALUNE_PROGRESS 60 done").expect("этап без текста допустим");
        assert_eq!(percent, 60);
        assert_eq!(stage, "done");
        assert_eq!(message, "");
    }

    #[test]
    fn a_finished_login_stops_reporting_progress() {
        set_login_progress(20, "downloading", "Скачиваю браузер");
        let snapshot = login_snapshot();
        assert!(snapshot.running);
        assert_eq!(snapshot.percent, 20);

        set_login_progress(100, "done", "Вход выполнен");
        let snapshot = login_snapshot();
        // Завершённый вход не должен держать окно открытым.
        assert!(!snapshot.running);
        assert_eq!(snapshot.percent, 100);
    }

    #[test]
    fn clamps_percent_into_the_progress_bar_range() {
        set_login_progress(-40, "starting", "начало");
        assert_eq!(login_snapshot().percent, 0);
        set_login_progress(400, "error", "сбой");
        assert_eq!(login_snapshot().percent, 100);
    }
}

#[cfg(all(test, has_embedded_token_fetcher, any(target_os = "windows", target_os = "linux")))]
mod embedded_fetcher_tests {
    use super::*;

    /// The embedded blob must be a real, runnable executable for this target:
    /// a corrupted or truncated gzip would otherwise only fail at login time.
    #[test]
    fn embedded_fetcher_is_a_valid_executable() {
        let mut decoder = flate2::read::GzDecoder::new(EMBEDDED_TOKEN_FETCHER);
        let mut binary = Vec::new();
        decoder.read_to_end(&mut binary).expect("embedded gzip must decode");
        assert!(binary.len() > 1024, "embedded binary is truncated");

        if cfg!(target_os = "windows") {
            assert_eq!(&binary[..2], b"MZ", "embedded fetcher is not a PE executable");
        } else {
            assert_eq!(&binary[..4], b"\x7fELF", "embedded fetcher is not an ELF binary");
        }
    }

    #[test]
    fn extraction_writes_an_executable_and_never_leaves_a_partial_file() {
        let dir = std::env::temp_dir().join(format!(
            "lalune-fetcher-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let path = extract_embedded_fetcher(&dir).expect("extract");
        assert!(path.exists());
        let name = path.file_name().unwrap().to_string_lossy().to_string();
        assert_eq!(name, fetcher_file_name());
        assert!(!dir.join(format!("{}.tmp", name)).exists(), "staging file left behind");

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o111, 0o111, "fetcher is not executable");
        }

        // A second extraction overwrites the previous binary.
        let again = extract_embedded_fetcher(&dir).expect("re-extract");
        assert_eq!(again, path);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
