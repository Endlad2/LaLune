# LaLune

<img src="https://count.owenewans.org/Endlad2/LaLune?theme=moebooru&notitle" alt="count" />

Кроссплатформенный VPN-клиент для протоколов **CSQTT**, **ToTS**, **MRTT** и **Jorey**. Единый Flutter UI,
платформенные бэкенды на Rust / Kotlin / Swift, поддержка десктопа,
мобильных устройств и роутеров OpenWRT / KeeneticOS.

## Что это

LaLune — клиент для обхода блокировок на базе протокола
[CSQTT](https://github.com/Endlad2/csqtt-core). Трафик маскируется под
VK Calls, TURN используется для обхода NAT, WRAP — для шифрования,
обфускация скрывает сигнатуру.

## Платформы

| Платформа | Статус | Стек | Ядро |
|---|---|---|---|
| Windows | ✅ | Flutter + Rust (axum) + Wintun + tray | `client-windows-x86_64.exe` |
| Linux | ✅ | Flutter + Rust (axum) + TUN | `client-linux-x86_64` |
| macOS | 🧪 | Flutter + Rust (axum) + utun + DMG installer | `MacOS-core.zip` |
| Android | ✅ | Flutter + Kotlin + VpnService | `libclient-android-*.so` |
| iOS 16.7+ | ✅ | Flutter + Swift + userspace SOCKS5 (incy) | `csqtt-core` (static lib) |
| OpenWRT | ✅ | Rust (axum) + `lalune0` + policy routing | встроенные CSQTT / CSQTTR / CSQTT 2.1.9 (MRTT недоступен) |
| KeeneticOS | ✅ | Rust (axum) + Entware (OPKG) + `lalune0` | встроенные CSQTT / CSQTTR / CSQTT 2.1.9 |

## Быстрая установка

### Windows

```powershell
irm https://raw.githubusercontent.com/Endlad2/LaLune/main/Installer/install.ps1 | iex
```

Или скачай `LaLune-Installer.exe` из
[Releases](https://github.com/Endlad2/LaLune/releases) и запусти.

Что делает: создаёт `%APPDATA%\.la-lune\`, качает клиент, backend,
ядро CSQTT, wintun.dll, создаёт ярлыки на рабочем столе и в меню Пуск.

### Linux

```
curl -fsSL https://raw.githubusercontent.com/Endlad2/LaLune/main/Installer/install.sh | bash
```

Что делает: создаёт `~/.la-lune/`, качает клиент, backend, ядро,
иконку, создаёт `.desktop`-файл и симлинк `~/.local/bin/lalune`.

### macOS

```bash
curl -fsSL https://raw.githubusercontent.com/Endlad2/LaLune/main/Installer/install-macos.sh | bash
```

Установщик скачивает DMG с готовыми ядрами и копирует `LaLune.app` в
`/Applications`. При первом запуске бэкенд копирует ядра в `~/.la-lune/`.
Ядра также доступны отдельно в `MacOS-core.zip`. ToTS на macOS доступен на Apple Silicon.

### OpenWRT (роутер: aarch64, x86_64, i386, mips/mipsel, arm)

```
wget -O /tmp/openwrt.sh https://raw.githubusercontent.com/Endlad2/LaLune/main/Installer/openwrt.sh && sh /tmp/openwrt.sh
```

Что делает: выбирает backend под архитектуру роутера, устанавливает
`firewall4`/`nftables` и kernel NAT modules, проверяет реальную поддержку
`masquerade`, устанавливает API и LuCI-панель, затем запускает
`lalune-openwrt-backend` на `0.0.0.0:1062` и проверяет ответ `/ping`. В LuCI появится
**Службы → LaLune VPN**: профили, Connect/Disconnect/Reconnect, состояние,
статистика и логи. LuCI обращается к локальному API через rpcd/ubus.
Мобильный и desktop-клиенты продолжают управлять тем же API на TCP/1062.
CSQTT, CSQTTR и CSQTT 2.1.9 уже встроены в backend.

### KeeneticOS (KN-3012 Speedster, Hopper, Giga, Titan, Viva, Ultra)

```sh
curl -fsSL https://raw.githubusercontent.com/Endlad2/LaLune/feature/keenetic-openwrt-router-support/Installer/keenetic.sh | sh
```

Что делает: определяет архитектуру процессора (MIPS `ramips` для KN-3012 Speedster, ARM для Titan/Ultra),
проверяет модули Entware, загружает оптимизированный бинарник, создает сервис автозапуска `/opt/etc/init.d/S99lalune`
и запускает автономный веб-интерфейс на порту `http://192.168.1.1:1062/panel`.
Подробное руководство (включая настройку моделей без USB во внутреннюю память): [README-KEENETIC.md](Installer/README-KEENETIC.md).


### Android

Скачай `LaLune-Android.apk` из [Releases](https://github.com/Endlad2/LaLune/releases)
и установи. Требуется Android 8.0+.

### iOS

Скачай `.ipa` из [Releases](https://github.com/Endlad2/LaLune/releases) и
поставь через AltStore / Scarlet / Sideloadly. Требуется iOS 16.7+.

Системного туннеля в приложении нет (для него нужен Apple Developer): LaLune
запускает ядро CSQTT внутри себя, поднимает локальный SOCKS5 и регистрирует
его в приложении **incy**, которое и поднимает VPN. Нужен установленный incy
и хотя бы один его ручной запуск — подробности в приложении по кнопке «!»
рядом со сканером QR.

Чтобы iOS не приостанавливала процесс в фоне, приложение включает «режим
звонка»: аудиосессия `.playAndRecord`/`.voiceChat` с открытым входом и
локально сгенерированным почти беззвучным сигналом «собеседника» (громкость
0). Микрофон используется только для того, чтобы система считала сессию
звонком; запись не сохраняется и никуда не отправляется.

## Архитектура

```
LaLune/
├── Backend/                 — платформенные HTTP-демоны
│   ├── Desktop/             — Rust (axum + tun) для Windows/Linux
│   ├── Android/             — Kotlin (ServerSocket + VpnService)
│   ├── iOS/                 — Swift (ядро в процессе + userspace SOCKS5 для incy)
│   └── OpenWRT/             — Rust (axum + tun), bind 0.0.0.0:1062
├── Core/                    — вспомогательное
│   ├── TokenFetcher/        — геттер VK-токена (Go + playwright-go)
│   └── LaLuneTokenFetcherAndroid.java
├── Frontend/                — Flutter UI (общий для всех платформ)
│   └── lib/
│       ├── api/             — HTTP + SSE клиент к 127.0.0.1:1062
│       ├── pages/           — Подключение / Настройки / Инфо / Логи
│       ├── state/           — Riverpod-провайдеры + notifier'ы
│       └── widgets/         — Moon button, navbar, router modal
├── Installer/               — установщики
│   ├── install.ps1          — Windows
│   ├── install.sh           — Linux
│   ├── openwrt.sh           — OpenWRT backend + LuCI installer
│   └── luci-app-lalune/     — LuCI menu/view + rpcd API bridge
├── OpenWRT/                 — standalone-клиент для роутера (без SDK)
├── Assets/                  — иконки, фоны, шрифты
├── build.py                 — единый сборщик Desktop
└── BUILD.md                 — подробности сборки
```

## Как это работает

1. **UI (Flutter)** общается с платформенным бэкендом по HTTP на
`127.0.0.1:1062`. Никакой платформенной специфики в UI нет — он
дёргает один и тот же REST + SSE.
2. **Бэкенд** (Rust / Kotlin / Swift) запускает ядро CSQTT, управляет
TUN-интерфейсом и UDP-мостом к ядру, хранит конфиги, настройки и
VK-токен.
3. **Ядро CSQTT** устанавливает соединение с VK Calls / TURN и
поднимает локальный UDP-listener на `127.0.0.1:52230`. Бэкенд
пробрасывает через него TUN-трафик.
4. **OpenWRT-режим**: если в UI подключиться к роутеру
(Настройки → Экспериментальное → Роутеры), все API-запросы уходят
на `<ip-роутера>:1062`. Наш VK-токен передаётся роутеру для
создания звонков. Ядро и бэкенд на роутере продолжают работать,
даже если UI отключится.

## Сборка из исходников

Требуется:

- **Rust 1.75+** (rustup.rs)
- **Flutter 3.29+** ([flutter.dev](https://docs.flutter.dev/get-started/install))
- **Python 3.10+**
- Для Windows: **Visual Studio 2022** (Native Desktop C++)
- Для Linux: `libgtk-3-dev liblzma-dev libstdc++-12-dev clang cmake ninja-build`

### Desktop (Windows / Linux)

```
python build.py                 # интерактивно: спросит платформу
python build.py --ci --target windows
python build.py --ci --target linux
```

Скрипт соберёт backend + frontend + (для Windows) installer, упакует в
`Output/*.zip` и сделает `flutter clean` / `cargo clean`.

Подробности — в [`BUILD.md`](https://build.md/).

### OpenWRT backend

Backend использует native nftables masquerade на firewall4; `iptables-nft`
оставлен только как legacy fallback. Установщик заранее проверяет, что
текущие kernel modules действительно поддерживают nft `masquerade`, и не
запускает VPN с полусобранным NAT.

Сборка через официальный OpenWRT SDK (armsr/armv8, musl):

```
cd Backend/OpenWRT
./build.sh
```

Скрипт скачает OpenWrt SDK 25.12.5, проверит SHA256, соберёт из
зафиксированных исходников CSQTT, CSQTTR и CSQTT 2.1.9, упакует их в ZIP и
встроит ZIP в `output/lalune-openwrt-backend` под
`aarch64-unknown-linux-musl`. Для ramips используется `build-ramips.sh` и тот
же набор встроенных core.

### Android

```
cd Frontend
flutter pub get
flutter build apk --release
```

APK появится в `Frontend/build/app/outputs/flutter-apk/`.

### iOS

```
cd Frontend/ios
xcodegen generate
xcodebuild -project Runner.xcodeproj -scheme Runner \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
```

## Конфигурация

### Ссылка подключения

```
csqtt://connect?v=2&host=HOST&peer=PORT&password=PASSWORD&hashes=H1+H2+H3
```

### ВБ Чат для ToTS

В настройках профиля `tots://` откройте «ВБ Чат». Профиль должен содержать
`provider_data["wb-chat"]` с идентификаторами `client_user_id` и `server_user_id`.

Токен нигде не вводится и не передаётся: скрипт
`Frontend/auth/wb_chat_session.js` (`Core/WbChatLogin/wb_chat_session.js`)
устанавливается в страницу до бандла сайта и берёт сессию из той же сессии
браузера, в которой пользователь уже вошёл. Скрипт наблюдает запросы вкладки
(`/oauth-bff/api/v1/token` и запросы `/api/platform/v2/users/<id>/…`) и раз в
**три секунды** проверяет текущий адрес. Как только открыта страница

```
https://chat.wb.ru/profile/privacySettings
```

сессия собирается, сохраняется в `session.wb-session` (права `0600`) и сразу
импортируется в ядро ToTS: если туннель уже поднят, он перезапускается и
читает новый файл. Открывать страницу вручную не нужно — после входа LaLune
сама переходит на неё.

Платформы:

* Windows, Linux, macOS — кнопка «Войти в аккаунт ВБ» открывает отдельное окно
  Chromium (Go-помощник Playwright; при первом запуске он может скачать
  Chromium). Скрипт ставится в контекст окна, адрес проверяется и в странице,
  и в самом помощнике.
* Android — страница ВБ Чата живёт в WebView внутри LaLune (после закрытия окна
  она остаётся скрытой 1×1 и продолжает опрашивать адрес). Тот же скрипт
  отдаёт сессию через `WebMessageListener`, а приложение сохраняет её и
  сообщает UI.
* iOS — то же самое в `WKWebView`: скрипт и таймер на три секунды.

Кнопка «Импорт сессии» по-прежнему принимает готовый файл.

«Экспорт сессии» открывает системный диалог сохранения файла `session.wb-session`
на Android, iOS, Linux, macOS и Windows. Файл содержит токен аккаунта.
Для подключения с OpenWRT положите его с правами `0600` в каталог данных
LaLune на роутере или задайте серверному процессу LaLune путь через
`TOTS_WB_CHAT_SESSION_FILE`. На iOS вход, импорт и экспорт доступны в настройках
приложения. Подключение ToTS на iOS пока недоступно.

### Файлы данных

Все платформы работают с одинаковой структурой в `<appDir>`:

| Файл ↕▾ | Назначение ↕▾ |
|---|---|
| −`settings.json` | настройки клиента |
| −`configs.json` / `configs.db` | список конфигов |
| −`token.json` | VK access_token |
| −`LATEST` | версия установленного ядра |
| −`logs.log` | логи ядра |
| −`client-*` / `libclient-*.so` | бинарник ядра |
⚙

Где искать `<appDir>`:

| ОС ↕▾ | Путь ↕▾ |
|---|---|
| −Windows | `%APPDATA%\.la-lune\` |
| −Linux | `~/.la-lune/` (бэкенд берёт каталог из `LALUNE_APP_DIR` или `PKEXEC_UID`) |
| −Android | `filesDir/la-lune/` |
| −iOS | `Documents/la-lune/` + App Group `group.com.lalune` |
| −OpenWRT | `~/.la-lune/` |
⚙

## API

Полное описание REST + SSE — в [`Backend/API.md`](https://backend/API.md).
Все платформы реализуют одинаковый контракт:

```
GET  /ping
GET  /version
GET  /events            (SSE)
POST /vpn/connect
GET  /vpn/status
GET  /configs
PUT  /settings
GET  /logs/tail?lines=100
POST /vk/token/login
GET  /vk/token/state
POST /vk/calls/start
...
```

## CI

GitHub Actions workflow `.github/workflows/build.yml` собирает:

| Job ↕▾ | Что делает ↕▾ |
|---|---|
| −`build-desktop-linux` | `python build.py --ci --target linux` |
| −`build-desktop-windows` | `python build.py --ci --target windows` |
| −`build-desktop-openwrt` | `Backend/OpenWRT/build.sh` через OpenWRT SDK |
| −`build-android` | `flutter build apk --debug` |
| −`build-token-fetcher` | `build_token_grabber.py` → Go-фетчер (встраивается в desktop-бэкенды) |
| −`create-release` | Собирает артефакты и публикует Release |
⚙

Триггеры: push в `main` / `release`, `workflow_dispatch`.

## Лицензия

**Код LaLune — Apache License 2.0** (см. `LICENSE` и `LICENSES/Apache-2.0.txt`).

Исключения перечислены в `NOTICE`:

| Компонент | Лицензия |
|---|---|
| LaLune (весь код репозитория) | Apache 2.0 |
| Шрифт Nunito (`Assets/fonts/`) | SIL Open Font License 1.1 |
| CSQTT и CSQTTR (`Core/csqtt-link/`, `Core/csqtt_decode.lua`, `Core/SmartTunnel.lua`) | PolyForm Noncommercial 1.0.0 |
| ToTS | Apache 2.0 |
| MRTT (бинарники `mrtt-client`, `mdtt-client`) | GNU GPL v3 |

Тексты лицензий лежат в `LICENSES/`:

- `LICENSES/Apache-2.0.txt`
- `LICENSES/OFL-1.1.txt` — Nunito
- `LICENSES/PolyForm-Noncommercial-1.0.0.txt` — CSQTT/CSQTTR
- `LICENSES/GPL-3.0.txt` — MRTT

Код протокола CSQTT/CSQTTR лицензирован только для некоммерческого
использования; для коммерческого нужно отдельное разрешение его авторов.
Остальная часть LaLune, включая ToTS, — Apache 2.0.

Ядро CSQTT: [github.com/Endlad2/csqtt-core](https://github.com/Endlad2/csqtt-core)

## Авторы

- **LaLune** — [@Endlad7373](https://github.com/Endlad2) & **LaLune Team**
- **CSQTT** — [@amurcanov](https://github.com/amurcanov)

## Jorey

LaLune принимает `jorey://` из отдельного конфига и из подписки LaLuneSUB.
На Windows, Linux и macOS ядро `lalune-jorey` скачивается из релиза LaLune при
первом подключении. На Android оно входит в APK. Приложение проверяет
соединение с сервером Jorey до запуска TUN. На настольных системах ядро
исключает оба адреса транспорта Jorey из маршрутов TUN.

Jorey передаёт TCP, а запросы DNS идут через тот же туннель по TCP.
iOS и OpenWRT поддерживают другие способы подключения, поэтому профили Jorey
для этих платформ можно использовать во внешнем клиенте.

## MRTT

**MRTT** — туннель через TURN-серверы звонков VK и MAX
([Endlad2/MRTT](https://github.com/Endlad2/MRTT), форк
[ttrroyy/MRTT](https://github.com/ttrroyy/MRTT), GPL-3.0). Для провайдера
соединение выглядит как обычный звонок, а трафик выходит в интернет через VPS.

* **Ссылки.** `mrtt://<base64url>` — зашифрованная ссылка (AES-256-GCM, ключ
  из строки `mrtt-chiper-key`), внутри `connect?...` с адресом, паролем и, в
  версии 3, серверной привязкой TURN. `mrttsub://` — подписка с набором
  профилей. Пароль и привязки извлекаются при каждом запуске, поэтому
  перепривязка аккаунта на сервере не меняет конфиг.
* **Ядро.** Для профилей MRTT LaLune использует отдельно выпущенное ядро
  `Endlad2/MRTT`. Ядро работает в packet-режиме: LaLune сама создаёт TUN и
  обменивается с ним сырыми IP-пакетами по UDP на `127.0.0.1:52230`, адрес,
  DNS и MTU приходят от сервера строкой `MRTT_RAWCONF|ip|dns|mtu`. На Android
  TUN создаёт `VpnService`, на десктопе — Wintun/`tun`.
* **Настройки.** В разделе «Настройки MRTT»: потоки (1–162), маскировка
  audio/video, TURN-транспорт UDP/TCP, DNS (Яндекс, Cloudflare, Google, DoH,
  операторский), режим капчи (auto / WebView / RJS), свой device id, «Без
  DTLS», режим SRTP (auto/dtls/wrap) и свои TURN-адреса.
* **Аккаунты.** TURN можно взять тремя способами: серверная привязка VK/MAX
  из ссылки (VPS держит аккаунт, клиенту он не нужен), личный MAX (TURN
  выдаёт страница MAX) или VK-хеши, как у CSQTT. Переключатель «Привязка
  сервера» выбирает VK или MAX, если сервер выдал оба.

### MAX в MRTT

MAX разрешает только один сокет приложения на аккаунт, поэтому TURN для
звонка выдаёт сама страница MAX:

* на Android — невидимый WebView (`MaxTurnBridge`), как в ToTS;
* на десктопе — помощник `lalune-max-turn` (Chromium с профилем
  `~/.la-lune/max-browser`), который LaLune запускает на время подключения.

Оба пишут `~/.la-lune/max-turn.json`, а ядро MRTT перечитывает файл, когда
назначение TURN истекает. Привязка группы общая с ToTS
(`~/.la-lune/max-binding.json`): нажмите «Привязать» в строке MAX, войдите в
аккаунт и откройте нужную группу.

MRTT недоступен на iOS и OpenWRT: там нет системного TUN-провайдера для
packet-режима в этой сборке.

## MAX в ToTS

MAX-транспорт использует обычный аккаунт MAX, а не отдельное приложение-клон:

* **Привязка.** В настройках ToTS у провайдера MAX кнопка «Привязать» открывает
  MAX: на десктопе — `tots-client --max_connect` (Chrome/Chromium/Edge с
  отдельным профилем `.la-lune/max-browser`, без Python и Playwright), на
  телефонах — WebView внутри приложения. Войдите в аккаунт и откройте группу:
  приложение принимает только адрес `https://web.max.ru/-<цифры>` и проверяет
  его каждые две секунды. Затем LaLune спрашивает «Оставить эту привязку?»;
  на «Нет» окно открывается заново, но сессия уже сохранена, поэтому логин
  повторять не нужно. После привязки кнопка меняется на «Изменить привязку».
* **Хранение.** Привязка лежит в `~/.la-lune/max-binding.json` (0600) и
  переиспользуется: бэкенд подставляет её в `provider_data.max` при сборке
  аргументов ядра, поэтому запуск туннеля не требует повторного входа.
* **Профиль для ядра.** На Linux бэкенд запущен через pkexec/sudo и ядро
  работает под отдельным UID со своим `HOME`, поэтому профиль пользователя
  ему недоступен. Бэкенд готовит копию `~/.la-lune/max-browser-core` (только
  `Local State`, `Default/Local Storage`, `Default/Network` и т.п.), отдаёт её
  ядру через `TOTS_MAX_PROFILE` и сохраняет между запусками: обновлённый
  страницей токен не откатывается, а новый вход пользователя перезаписывает
  копию.
* **Работа туннеля.** MAX разрешает один сокет приложения на устройство, поэтому
  страница MAX остаётся открытой: на десктопе — в headless-браузере, на
  телефоне — в невидимом WebView нулевого размера. Именно она отдаёт токен
  звонка и параметры TURN, а ядро ToTS поднимает через них воркеры.

Токен аккаунта MAX не передаётся в конфиг и не попадает в аргументы ядра:
сессия остаётся в браузерном профиле или WebView, а ядро (ToTS ≥
`196e244`) открывает страницу само и берёт звонок из неё. Старый конфиг,
в котором ещё лежал `access_token`, при разборе очищается: в
`provider_data.max` остаётся только `group_id` (или пустой объект, если группы
в нём не было), поэтому токен не может утечь в логи или аргументы.

`GET /tots/max/binding` возвращает текущую привязку (без токена аккаунта),
`DELETE` — удаляет её.
