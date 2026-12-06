// SPDX-License-Identifier: Apache-2.0
// Отдельная UID позволяет маршрутизировать транспорт ядра через обычную сеть.
use anyhow::{bail, Context, Result};
use std::collections::HashSet;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};

/// Каталог на флеше (не tmpfs) для ядра на роутерах с малой ОЗУ; доступен всем для чтения/запуска.
pub const FLASH_RUN_DIR: &str = "/usr/lib/lalune-run";

/// true, если ОЗУ меньше 192 МБ: тогда /tmp (tmpfs) не должен хранить копии ядра.
pub fn low_memory() -> bool {
    fs::read_to_string("/proc/meminfo")
        .ok()
        .and_then(|text| {
            text.lines()
                .find(|l| l.starts_with("MemTotal:"))
                .and_then(|l| l.split_whitespace().nth(1))
                .and_then(|kb| kb.parse::<u64>().ok())
        })
        .is_some_and(|kb| kb < 192 * 1024)
}

pub struct CoreUser {
    pub uid: u32,
    directory: PathBuf,
    /// Ядро запускается прямо из флеш-каталога (без копии в /tmp).
    exe_override: Option<PathBuf>,
    _lease: File,
}

impl CoreUser {
    pub fn prepare(source: &Path) -> Result<Self> {
        if unsafe { libc::geteuid() } != 0 {
            bail!("Для Linux TUN запустите backend от root: нужны TUN, смена UID и ip rule");
        }
        // После смены UID сигнал ядру требует CAP_KILL, иначе остаётся старый процесс.
        let status = fs::read_to_string("/proc/self/status")?;
        let capabilities = status.lines().find_map(|line| line.strip_prefix("CapEff:"))
            .context("Не удалось проверить права остановки ядра")?;
        let capabilities = u64::from_str_radix(capabilities.trim(), 16)?;
        if capabilities & (1 << 5) == 0 {
            bail!("Нужна CAP_KILL для остановки CSQTT под отдельным UID");
        }
        let lease = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
            .open(std::env::temp_dir().join("lalune-network.lock"))?;
        let metadata = lease.metadata()?;
        if metadata.uid() != 0 || metadata.mode() & 0o077 != 0 {
            bail!("Небезопасные права файла блокировки LaLune");
        }
        if unsafe { libc::flock(lease.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
            bail!("Другая сессия LaLune уже использует Linux TUN");
        }
        let mut used = HashSet::new();
        for line in fs::read_to_string("/etc/passwd")?.lines() {
            used.extend(
                line.split(':')
                    .skip(2)
                    .take(2)
                    .filter_map(|s| s.parse::<u32>().ok()),
            );
        }
        for line in fs::read_to_string("/etc/group")?.lines() {
            if let Some(gid) = line.split(':').nth(2).and_then(|s| s.parse::<u32>().ok()) {
                used.insert(gid);
            }
        }
        for entry in fs::read_dir("/proc")?.flatten() {
            if entry.file_name().to_string_lossy().parse::<u32>().is_err() {
                continue;
            }
            if let Ok(status) = fs::read_to_string(entry.path().join("status")) {
                for line in status.lines().filter(|l| {
                    l.starts_with("Uid:") || l.starts_with("Gid:") || l.starts_with("Groups:")
                }) {
                    used.extend(
                        line.split_whitespace()
                            .skip(1)
                            .filter_map(|s| s.parse::<u32>().ok()),
                    );
                }
            }
        }
        let uid = (61062..62062)
            .find(|uid| !used.contains(uid))
            .context("Нет свободной UID для ядра LaLune")?;
        let directory = std::env::temp_dir().join(format!("lalune-core-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&directory)?;
        let exe_override = if low_memory() && source.starts_with(FLASH_RUN_DIR) {
            Some(source.to_path_buf())
        } else {
            None
        };
        let user = Self {
            uid,
            directory,
            exe_override,
            _lease: lease,
        };
        fs::set_permissions(&user.directory, fs::Permissions::from_mode(0o755))?;
        if user.exe_override.is_none() {
            fs::copy(source, user.executable()).context("Копирование ядра во временный каталог")?;
            fs::set_permissions(user.executable(), fs::Permissions::from_mode(0o555))?;
        }
        fs::create_dir(user.workdir())?;
        fs::set_permissions(user.workdir(), fs::Permissions::from_mode(0o700))?;
        std::os::unix::fs::chown(user.workdir(), Some(uid), Some(uid))?;
        let profile = std::env::current_dir()?.join("vk_profile.json");
        if profile.exists() {
            let dest = user.workdir().join("vk_profile.json");
            fs::copy(profile, &dest)?;
            std::os::unix::fs::chown(dest, Some(uid), Some(uid))?;
        }
        Ok(user)
    }

    pub fn executable(&self) -> PathBuf {
        match &self.exe_override {
            Some(path) => path.clone(),
            None => self.directory.join("core"),
        }
    }
    pub fn workdir(&self) -> PathBuf {
        self.directory.join("work")
    }

    /// Передаёт каталог ядру: только после этого ядро может создать в нём
    /// unix-сокет для приёма TUN.
    ///
    /// Каталог создаёт LaLune под root, а ядро работает под своим UID. Без
    /// этого перехода `bind` в каталоге возвращает `permission denied`, и ядро
    /// бесконечно повторяет попытку, так и не получив TUN, — ровно то, что
    /// видно в логе как `recvTunFD попытка #87 неудачна`.
    pub fn hand_over_dir(&self, dir: &Path) -> Result<()> {
        if !dir.is_dir() {
            return Ok(());
        }
        fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
        std::os::unix::fs::chown(dir, Some(self.uid), Some(self.uid))?;
        Ok(())
    }

    pub fn stage_wb_session(&self, source: &Path) -> Result<PathBuf> {
        const MAX_SESSION_SIZE: u64 = 32 * 1024;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(source)
            .context("Не удалось открыть сессию ВБ Чата")?;
        if !file.metadata()?.is_file() {
            bail!("Укажите обычный файл сессии ВБ Чата");
        }
        let mut contents = Vec::new();
        file.take(MAX_SESSION_SIZE + 1).read_to_end(&mut contents)?;
        if contents.len() as u64 > MAX_SESSION_SIZE {
            bail!("Файл сессии ВБ Чата слишком большой");
        }
        let data: serde_json::Value = serde_json::from_slice(&contents)
            .map_err(|_| anyhow::anyhow!("Некорректный файл сессии ВБ Чата"))?;
        if data.get("version").and_then(serde_json::Value::as_u64) != Some(1)
            || ["user_id", "access_token"].iter().any(|key| {
                data.get(*key).and_then(serde_json::Value::as_str).is_none_or(str::is_empty)
            })
        {
            bail!("Некорректный файл сессии ВБ Чата");
        }
        let destination = self.workdir().join("session.wb-session");
        OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&destination)?
            .write_all(&contents)?;
        std::os::unix::fs::chown(&destination, Some(self.uid), Some(self.uid))?;
        Ok(destination)
    }

    /// `max-turn.json` со страницы MAX: ядро MRTT перечитывает его, когда
    /// назначение TURN истекает, поэтому копия должна быть свежей.
    pub fn stage_max_turn(&self, source: &Path) -> Result<PathBuf> {
        const MAX_TURN_SIZE: u64 = 64 * 1024;
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(source)
            .context("Не удалось открыть назначение TURN MAX")?;
        if !file.metadata()?.is_file() {
            bail!("MAX: назначение TURN не является файлом");
        }
        let mut contents = Vec::new();
        file.take(MAX_TURN_SIZE + 1).read_to_end(&mut contents)?;
        if contents.len() as u64 > MAX_TURN_SIZE {
            bail!("MAX: файл назначения TURN слишком большой");
        }
        let data: serde_json::Value = serde_json::from_slice(&contents)
            .map_err(|_| anyhow::anyhow!("MAX: файл назначения TURN повреждён"))?;
        for key in ["username", "password"] {
            if data.get(key).and_then(serde_json::Value::as_str).is_none_or(str::is_empty) {
                bail!("MAX: назначение TURN неполное");
            }
        }
        if data.get("urls").and_then(serde_json::Value::as_array).is_none_or(|urls| urls.is_empty()) {
            bail!("MAX: назначение TURN без адресов");
        }
        let destination = self.workdir().join("max-turn.json");
        let staging = self.workdir().join("max-turn.json.new");
        {
            use std::os::unix::fs::OpenOptionsExt;
            let mut out = OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&staging)?;
            out.write_all(&contents)?;
        }
        std::os::unix::fs::chown(&staging, Some(self.uid), Some(self.uid))?;
        fs::rename(&staging, &destination)?;
        Ok(destination)
    }

    /// Бинарник DNS-туннеля MDTT для серверных привязок MRTT.
    pub fn stage_helper(&self, source: &Path, name: &str) -> Result<PathBuf> {
        let destination = self.workdir().join(name);
        fs::copy(source, &destination).context("Копирование помощника ядра")?;
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&destination, fs::Permissions::from_mode(0o755))?;
        std::os::unix::fs::chown(&destination, Some(self.uid), Some(self.uid))?;
        Ok(destination)
    }

    /// Профиль MAX, доступный ядру (см. [`stage_profile`]).
    pub fn stage_max_profile(&self, source: &Path, destination: &Path) -> Result<PathBuf> {
        stage_profile(source, destination, self.uid)?;
        Ok(destination.to_path_buf())
    }

    pub fn configure(&self, command: &mut tokio::process::Command, args: &[String]) -> Result<()> {
        let mut args = args.to_vec();
        // Файлы, доступные root, могут лежать в закрытом домашнем каталоге.
        for i in 0..args.len().saturating_sub(1) {
            if args[i] == "--domains-file" {
                let dest = self.workdir().join(format!("domains-{i}.txt"));
                fs::copy(&args[i + 1], &dest).context("Копирование списка доменов для ядра")?;
                std::os::unix::fs::chown(&dest, Some(self.uid), Some(self.uid))?;
                args[i + 1] = dest.to_string_lossy().into_owned();
            }
        }
        command
            .args(args)
            .current_dir(self.workdir())
            .env("HOME", self.workdir())
            .kill_on_drop(true);
        let uid = self.uid;
        // Все три операции выполняются до exec и до потери root-привилегий.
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
        Ok(())
    }
}

impl Drop for CoreUser {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.directory) {
            log::warn!("Не удалось удалить временный каталог ядра: {error}");
        }
    }
}

/// Файлы профиля MAX, в которых живёт вход в аккаунт.
const MAX_PROFILE_ENTRIES: [&str; 9] = [
    "Local State",
    "First Run",
    "Default/Preferences",
    "Default/Secure Preferences",
    "Default/Cookies",
    "Default/Network",
    "Default/Local Storage",
    "Default/Session Storage",
    "Default/IndexedDB",
];

/// Каталог, по наличию которого видно, что копия содержит вход.
const MAX_PROFILE_SESSION: &str = "Default/Local Storage";

/// Готовит копию профиля MAX для ядра, работающего под `uid`.
///
/// Ядро запускается под отдельным UID и своим HOME, поэтому профиль
/// пользователя (`~/.la-lune/max-browser`) ему недоступен: Chrome не смог бы
/// ни прочитать сохранённый вход, ни записать свои файлы.
///
/// Копия переиспользуется между запусками: страница обновляет токен в своей
/// localStorage, и перезапись копии из пользовательского профиля на каждом
/// старте откатила бы этот токен назад. Поэтому копия обновляется только
/// когда в ней ещё нет сессии или когда пользователь вошёл заново (исходный
/// профиль стал новее).
pub fn stage_profile(source: &Path, destination: &Path, uid: u32) -> Result<()> {
    fs::create_dir_all(destination)?;
    let seeded = destination.join(MAX_PROFILE_SESSION).is_dir();
    // Chrome writes into leveldb files below the session directory, so the
    // newest timestamp in the whole subtree decides, not the directory itself.
    let user_changed = newest(&source.join(MAX_PROFILE_SESSION))
        > newest(&destination.join(MAX_PROFILE_SESSION));
    if !seeded || user_changed {
        for entry in MAX_PROFILE_ENTRIES {
            let from = source.join(entry);
            if !from.exists() {
                continue;
            }
            let to = destination.join(entry);
            if let Some(parent) = to.parent() {
                fs::create_dir_all(parent)?;
            }
            copy_tree(&from, &to)?;
        }
    }
    chown_tree(destination, uid)?;
    Ok(())
}

/// Самое свежее время изменения в поддереве; отсутствующий путь считается старым.
fn newest(path: &Path) -> std::time::SystemTime {
    let mut latest = fs::symlink_metadata(path)
        .and_then(|metadata| metadata.modified())
        .unwrap_or(std::time::SystemTime::UNIX_EPOCH);
    if fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir()) {
        if let Ok(entries) = fs::read_dir(path) {
            for entry in entries.flatten() {
                latest = latest.max(newest(&entry.path()));
            }
        }
    }
    latest
}

/// Копирует файл или каталог; символические ссылки пропускаются, чтобы профиль
/// не мог увести копию за свои пределы.
fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    let metadata = fs::symlink_metadata(from)?;
    if metadata.file_type().is_symlink() {
        return Ok(());
    }
    if metadata.is_dir() {
        fs::create_dir_all(to)?;
        for entry in fs::read_dir(from)? {
            let entry = entry?;
            copy_tree(&entry.path(), &to.join(entry.file_name()))?;
        }
        return Ok(());
    }
    if !metadata.is_file() {
        return Ok(());
    }
    fs::copy(from, to)?;
    fs::set_permissions(to, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

fn chown_tree(path: &Path, uid: u32) -> Result<()> {
    std::os::unix::fs::chown(path, Some(uid), Some(uid))?;
    if fs::symlink_metadata(path)?.is_dir() {
        for entry in fs::read_dir(path)? {
            chown_tree(&entry?.path(), uid)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(name: &str) -> std::path::PathBuf {
        let root = std::env::temp_dir().join(format!("{name}-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        root
    }

    fn seed_profile(source: &std::path::Path, token: &str) {
        std::fs::create_dir_all(source.join("Default/Local Storage/leveldb")).unwrap();
        std::fs::write(source.join("Local State"), b"state").unwrap();
        std::fs::write(source.join("Default/Local Storage/leveldb/000003.log"), token).unwrap();
    }

    #[test]
    fn stages_the_profile_for_the_core_uid() {
        let root = temp_dir("lalune-stage");
        let source = root.join("max-browser");
        let destination = root.join("max-browser-core");
        seed_profile(&source, "session");

        stage_profile(&source, &destination, unsafe { libc::geteuid() }).unwrap();

        assert_eq!(std::fs::read(destination.join("Local State")).unwrap(), b"state");
        assert_eq!(
            std::fs::read(destination.join("Default/Local Storage/leveldb/000003.log")).unwrap(),
            b"session"
        );
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn a_refreshed_session_survives_the_next_start() {
        let root = temp_dir("lalune-refresh");
        let source = root.join("max-browser");
        let destination = root.join("max-browser-core");
        seed_profile(&source, "old-token");
        let uid = unsafe { libc::geteuid() };
        stage_profile(&source, &destination, uid).unwrap();

        // The core refreshed the token in its copy; the user's profile is older,
        // so a restart must keep the refreshed copy instead of overwriting it.
        let copy = destination.join("Default/Local Storage/leveldb/000003.log");
        std::fs::write(&copy, b"refreshed-token").unwrap();
        stage_profile(&source, &destination, uid).unwrap();
        assert_eq!(std::fs::read(&copy).unwrap(), b"refreshed-token");

        // A fresh sign-in in the user's profile must win over the copy.
        std::thread::sleep(std::time::Duration::from_millis(20));
        seed_profile(&source, "new-login");
        stage_profile(&source, &destination, uid).unwrap();
        assert_eq!(std::fs::read(&copy).unwrap(), b"new-login");
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn copies_a_profile_tree_and_skips_symlinks() {
        let root = std::env::temp_dir().join(format!("lalune-copy-{}", uuid::Uuid::new_v4()));
        let source = root.join("profile");
        std::fs::create_dir_all(source.join("Default/Local Storage/leveldb")).unwrap();
        std::fs::write(source.join("Local State"), b"state").unwrap();
        std::fs::write(source.join("Default/Local Storage/leveldb/000003.log"), b"session").unwrap();
        std::os::unix::fs::symlink("/etc/passwd", source.join("leak")).unwrap();

        let destination = root.join("copy");
        copy_tree(&source, &destination).unwrap();

        assert_eq!(std::fs::read(destination.join("Local State")).unwrap(), b"state");
        assert_eq!(
            std::fs::read(destination.join("Default/Local Storage/leveldb/000003.log")).unwrap(),
            b"session"
        );
        assert!(!destination.join("leak").exists(), "symlinks must not be followed");
        std::fs::remove_dir_all(&root).ok();
    }
}
