// SPDX-License-Identifier: Apache-2.0
//
// MAX TURN для MRTT.
//
// MAX разрешает только один сокет приложения на аккаунт, поэтому TURN для
// звонка выдаёт сама страница MAX. На Android это делает скрытый WebView
// (MaxTurnBridge), на десктопе — помощник `lalune-max-turn`, который
// запускает интерфейс LaLune от имени пользователя: Chromium под root не
// работает, а профиль MAX принадлежит пользователю.
//
// Бэкенд только читает `max-turn.json` и передаёт его путь ядру MRTT; ядро
// перечитывает файл, когда назначение TURN истекает.

use anyhow::{bail, Result};
use std::path::{Path, PathBuf};

use crate::events::{Event, EventBus};

/// Сколько ждать первый `max-turn.json` после старта туннеля.
const FIRST_ASSIGNMENT_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(150);

pub fn helper_name() -> &'static str {
    #[cfg(target_os = "windows")]
    { "lalune-max-turn.exe" }
    #[cfg(not(target_os = "windows"))]
    { "lalune-max-turn" }
}

/// Помощник кладётся рядом с остальными бинарниками LaLune.
pub fn helper_path(app_dir: &Path) -> PathBuf {
    app_dir.join(helper_name())
}

pub fn turn_file(app_dir: &Path) -> PathBuf {
    app_dir.join("max-turn.json")
}

pub fn binding_file(app_dir: &Path) -> PathBuf {
    app_dir.join("max-binding.json")
}

pub fn profile_dir(app_dir: &Path) -> PathBuf {
    app_dir.join("max-browser")
}

/// Свежее назначение TURN или `None`.
pub fn fresh_assignment(app_dir: &Path) -> Option<crate::mrtt::MaxTurn> {
    crate::mrtt::read_max_turn(&turn_file(app_dir)).ok()
}

/// Ждёт, пока страница MAX запишет назначение TURN.
///
/// Помощник запускает интерфейс, поэтому ядро может стартовать на секунду
/// раньше файла: здесь короткое ожидание вместо мгновенной ошибки.
pub async fn wait_for_assignment(app_dir: &Path, events: &EventBus) -> Result<()> {
    let deadline = tokio::time::Instant::now() + FIRST_ASSIGNMENT_TIMEOUT;
    let mut announced = false;
    loop {
        if let Some(assignment) = fresh_assignment(app_dir) {
            events.emit(Event::log(format!(
                "[MAX] TURN получен: {} адрес(ов), действует до {}",
                assignment.urls.len(),
                assignment.expires_at
            )));
            return Ok(());
        }
        if tokio::time::Instant::now() >= deadline {
            bail!(
                "MAX не выдал TURN за {} секунд — проверьте вход в MAX и выбранную группу",
                FIRST_ASSIGNMENT_TIMEOUT.as_secs()
            );
        }
        if !announced {
            announced = true;
            events.emit(Event::log(
                "[MAX] ждём TURN со страницы MAX (вход и группа в Chromium)…",
            ));
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn helper_lives_next_to_the_other_cores() {
        let dir = PathBuf::from("/tmp/lalune-test");
        assert_eq!(helper_path(&dir), dir.join(helper_name()));
        assert_eq!(turn_file(&dir), dir.join("max-turn.json"));
        assert_eq!(binding_file(&dir), dir.join("max-binding.json"));
        assert_eq!(profile_dir(&dir), dir.join("max-browser"));
    }

    #[tokio::test]
    async fn a_missing_assignment_times_out_with_a_clear_message() {
        let dir = std::env::temp_dir().join(format!("lalune-max-missing-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let events = EventBus::new(16);
        assert!(fresh_assignment(&dir).is_none());
        let deadline = tokio::time::timeout(
            std::time::Duration::from_millis(50),
            wait_for_assignment(&dir, &events),
        )
        .await;
        assert!(deadline.is_err(), "the wait must not return early");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn a_fresh_assignment_is_read_from_the_app_dir() {
        let dir = std::env::temp_dir().join(format!("lalune-max-fresh-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs() as i64;
        std::fs::write(
            turn_file(&dir),
            serde_json::json!({
                "ok": true,
                "group_id": "-1",
                "username": format!("{now}:u"),
                "password": "p",
                "urls": ["turn:turn.max.ru:3478?transport=udp"],
                "expires_at": now + 600
            })
            .to_string(),
        )
        .unwrap();
        let assignment = fresh_assignment(&dir).expect("fresh assignment");
        assert_eq!(assignment.urls.len(), 1);
        std::fs::remove_dir_all(&dir).ok();
    }
}
