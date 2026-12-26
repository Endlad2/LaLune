# GitHub Actions — LaLune

## Workflow'ы

| Файл | Что делает |
|---|---|
| `build.yml` | Linux/Windows/macOS desktop, OpenWRT (7 ABI), Android APK, iOS IPA, Jorey, Token Fetcher, MAX helper, сборка релизных файлов |
| `publish-release.yml` | По событию `release: published`: проверяет, что сборка для тега уже прошла, прикрепляет к релизу артефакты и запускает публикацию iOS-сборки в TestFlight. Промоушен запускается только после успешного прикрепления файлов |
| `build-panel.yml` | Тесты и образ LaLune Panel |
| `deploy-site.yml` | Сайт на GitHub Pages |

## Триггеры `build.yml`

- `push` в `main` и `release` — обычная сборка с версией `<последний стабильный тег>-<sha>`;
- `push` в `main` создаёт **pre-release** (`<стабильная версия>-<sha>`), это канал предварительных версий;
- `push` тега `vX.Y.Z` на коммит из `main` — полная сборка всех платформ с версией из тега; tag-сборка собирает `LaLune-release-assets` (включая iOS, macOS, Jorey/Soar macOS) и отправляет iOS во внутренний TestFlight;
- `pull_request` в `main` — проверка сборки (без публикации);
- ручной запуск `workflow_dispatch`; `apple_only` собирает только Apple-приложения, остальные платформы пропускаются.

Ручной `release: published` для тега `vX.Y.Z` запускает `publish-release.yml`:
он прикрепляет к релизу файлы уже выполненной tag-сборки и только после успешного прикрепления
переводит iOS-сборку в публичный TestFlight. При отсутствии `LaLune-release-assets`
workflow завершается ошибкой и не отправляет билд на ревью.

### Каналы обновлений

- **stable** — опубликованный GitHub Release `vX.Y.Z`. Его получают все пользователи.
- **pre-release** — релиз, который создаётся на каждый push в `main`. Его получают только
  пользователи с включённой настройкой «Предварительные обновления» (раздел настроек
  «Экспериментальное»). Настройка хранится в `/settings` и не зависит от флага компиляции.
- Мелкие исправления публикуются как pre-release. Стабильный `vX.Y.Z` выходит только для
  готовой версии.
- Перед публикацией стабильного релиза `publish-release.yml` проверяет через
  `Strangerxxx/lalune-ios-release` (`Review status` workflow), что Apple одобрила
  Beta App Review предыдущего стабильного iOS-билда. Если ревью ещё не завершено,
  релиз автоматически переводится в pre-release, а публикация в TestFlight не запускается.

### Список изменённых платформ

В описании релиза укажите строку:

```text
Платформы: Android, iOS
```

Допустимые значения: `Android`, `iOS`, `Windows`, `Linux`, `macOS`, а также `all`.
Клиент показывает плашку «Доступно обновление LaLune» только на перечисленных
платформах. Если строки нет (старые релизы), обновление считается доступным для всех.
При ручной сборке релиза список можно передать в `attach-release-assets.yml` через
вход `platforms` — workflow сам добавит строку в тело релиза.

## Ядра и версии

Актуальные версии CSQTT, CSQTT 2.1.9, CSQTTR, RoVS и ToTS закреплены в:

- `Core/csqtt-core/release.json` и `Core/csqtt-core/release-2.1.9.json`;
- `Core/csqttr-core/release.json`;
- `Core/RoVS/release.json`;
- `Core/ToTS/release.json`.

В каждом манифесте указаны тег, коммит и SHA-256/размер каждого используемого файла.
Загрузка идёт через `scripts/fetch-core-asset.py`; OpenWRT-набор — через
`scripts/fetch-openwrt-cores.py`. Несовпадение размера или SHA-256 останавливает сборку.

Ядра собираются один раз в своих репозиториях:

- `Endlad2/csqtt-core`, `Endlad2/csqttr-core`, `Endlad2/RoVS` — Linux (x64/arm64/armv7/i686),
  Windows, universal macOS, Android, iOS staticlib и OpenWRT (7 ABI);
- `Endlad2/ToTS` — Linux (x64/arm64), universal macOS, Windows, Android и OpenWRT (7 ABI).

В LaLune эти ядра больше не компилируются из исходников: при сборке скачиваются готовые
файлы закреплённых релизов. Исключения — собственные компоненты LaLune (Soar, Jorey,
LuaJIT-код, DNS-резолвер) и legacy-сборки CSQTT 2.1.9 / ToTS-iOS, которым нужна
интеграция с кодом LaLune.

macOS-патч для packet-core (`rust-client/tun.rs` с Apple-заглушкой) применён
непосредственно в `csqttr-core` и `RoVS`; отдельного патча в LaLune больше нет.

## Основные jobs `build.yml`

### `prepare-version`

Определяет версию из тега `vX.Y.Z` или `<стабильный тег>-<sha>`, штампует её в файлы
проекта и передаёт `build_ref` всем остальным jobs.

### Desktop Linux (`ubuntu-22.04`, `ubuntu-22.04-arm`)

Rust + Flutter 3.47.5; собирает backend и Flutter-приложение, затем тянет закреплённые
CSQTT/CSQTTR/RoVS/ToTS из их релизов и упаковывает `.deb`, `.rpm` и portable-архивы.
Артефакты: `Output-Linux`, `Output-Linux-arm64`.

### Desktop Windows

Собирает backend, Flutter-приложение и Windows installer. ToTS, CSQTT, CSQTTR и RoVS
берутся из закреплённых релизов; installer встраивает их локально, без `latest`.
Артефакт: `Output-Windows`.

### Desktop macOS (`xcode-27`)

Один Apple-раннер на этап. Здесь собираются backend, Flutter-приложение, WB-login,
DeployManager и Soar; ядра CSQTT/CSQTT 2.1.9/CSQTTR/RoVS/ToTS скачиваются готовыми.
Результат: `LaLune-macOS.zip`, `LaLune-macOS.dmg`, `MacOS-core.zip`, `Output-macOS`.

### Android

Собирает `csqtt-link`, Jorey, Soar и DNS-резолвер из исходников LaLune, а ядра
CSQTT/CSQTT 2.1.9/CSQTTR/RoVS/ToTS скачивает из их релизов с проверкой SHA-256.
Затем собирает universal release APK и подписывает его через
`ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_PASSWORD`.
Артефакт: `Output-Android` (`LaLune-Android.apk`, `tots-android-multiabi.zip`).

### iOS

Один Apple-раннер. Скачивает готовые `libcsqtt_ios_core.a`, `libcsqttr_ios_core.a`,
`librovs_ios_core.a`; собирает ToTS XCFramework из закреплённого ToTS с мостом
`Core/ToTS-iOS`, legacy CSQTT 2.1.9 и Jorey; затем Flutter/Xcode сборку двух target'ов
(`Runner` + `LaLuneTunnel` packet-tunnel-provider) и неподписанный IPA.
Артефакт: `LaLune-iOS-unsigned`.

Сборка Apple-задач намеренно выстроена последовательно (iOS → Jorey → desktop macOS),
чтобы не занимать несколько macOS-раннеров одновременно.

### Bitrise (iOS и macOS)

Bitrise остаётся дополнительным каналом Apple-сборок; для tag-релизов GitHub-сборка сама собирает полный набор файлов. Те же Apple-сборки можно запускать на раннерах Bitrise: `bitrise.yml` содержит
workflow `ios` и `macos` на стеке `osx-xcode-27.0.x`. Скрипты
`scripts/bitrise-ios.sh` и `scripts/bitrise-macos.sh` повторяют шаги GitHub-сборки
(те же закреплённые версии ядер, Flutter и Xcode), а готовые IPA/DMG/ZIP
выкладываются через `deploy-to-bitrise-io`. Любой push и любой тег запускают
оба workflow через GitHub webhook Bitrise; стадии идут последовательно.
GitHub Actions Apple-задачи при этом собирают полный набор файлов для tag-релизов.

### OpenWRT

Три jobs: aarch64, ramips/mipsel_24kc и matrix `x86_64/i386/armv7/armv5/mips`.
Для каждого ABI скачиваются CSQTT/CSQTTR/RoVS/ToTS из закреплённых релизов; Soar и
legacy CSQTT 2.1.9 собираются локально. Собранный backend проверяется под QEMU.
Артефакты: `Output-OpenWRT`, `Output-OpenWRT-Ramips`, `Output-OpenWRT-Multi-*`.

### `assemble-release` и `create-release`

После успешной сборки всех платформ собирает релизные архивы и публикует GitHub Release.
Для тега `vX.Y.Z` сборка iOS передаётся в `strangerxxx/lalune-ios-release` и попадает
во внутренний TestFlight.

## Локальная проверка

```bash
# Linux desktop
python3 build.py --ci --target linux

# Windows desktop
python build.py --ci --target windows

# Один OpenWRT ABI
bash scripts/build-openwrt.sh x86_64
```

Для локального запуска нужны Flutter 3.47.5, Rust и Python в `PATH`. Полный список
зависимостей и шагов конкретного job'а виден в `build.yml`.
