# LaLune Backend API

Актуальные backend-ветки поддерживают CSQTT, CSQTTR, ToTS, WDTToR и MRTT.
Конкретный набор протоколов среды запрашивается через `GET /core/protocols`.

## Профили

`GET /configs` возвращает сохранённые профили.

`POST /configs/parse` разбирает профиль без сохранения. Тело:
```json
{"link":"csqtt://...","protocol":"CSQTT"}
```

`POST /configs` сохраняет профиль, `DELETE /configs/{id}` удаляет его.

Для CSQTT поддерживаются идентификаторы `CSQTT`, `CSQTT 2.1.9`,
`CSQTT 2.5.1`; для CSQTTR — `CSQTTR`; для ToTS — `ToTS`;
для WDTToR — `WDTToR` (в UI подписан как «WDTToR (WDTT)»); для MRTT — `MRTT`.

## MRTT

`mrtt://<base64url>` — зашифрованная ссылка MRTT: base64url без паддинга от
`nonce[12] || AES-256-GCM`, ключ — SHA-256 от строки `mrtt-chiper-key`.
Внутри query-строка `connect?...` с полями `v` (2 или 3), `host`, `peer`
(порт), `password`, `client`, `workers`, `dk`, `sa`, `name`; в v3 добавляется
`binding` — JSON серверной привязки TURN (VK/MAX). `mrttsub://` — подписка
(JSON `{"v":1,"name":...,"links":[{"name":...,"link":"mrtt://..."}]}`).

Профиль хранит адрес, пароль и исходную ссылку (`rawLink`); привязки TURN и
прочие параметры извлекаются из ссылки при каждом запуске, поэтому
перепривязка аккаунта на VPS не меняет конфиг.

`GET /core/protocols` показывает MRTT с `coreAsset`, равным
`mrtt-client-<os>-<arch>`; ядро скачивается из релизов `Endlad2/MRTT`, а если
оно уже лежит рядом с LaLune — берётся оттуда (`LATEST.MRTT` хранит ревизию).

Особенности запуска:

* ядро работает в packet-режиме (`-mode packet`): LaLune сама создаёт TUN и
  обменивается с ядром сырыми IP-пакетами по UDP на `127.0.0.1:52230` — это
  одинаково на Windows, Linux, macOS и Android;
* адрес, DNS и MTU интерфейса выдаёт сервер строкой
  `MRTT_RAWCONF|<ip>|<dns>|<mtu>`; LaLune применяет их к своему TUN;
* готовность — первые активные потоки, статистика печатается строкой
  `[СТАТИСТИКА] Активных: N | Трафик: X.XX МБ`.

### Аккаунты MRTT

Есть три источника TURN:

1. **Серверная привязка** из `mrtt://` v3: VPS держит аккаунт VK или MAX и
   выдаёт TURN по `grant`. Клиенту аккаунт не нужен. Выбор провайдера —
   настройка `mrttBindingProvider` (`""` — как в ссылке, `vk` или `max`).
   Ключи передаются ядру в окружении: `MRTT_BINDING_PROVIDER`,
   `MRTT_BINDING_URL`, `MRTT_BINDING_GRANT`, `MRTT_BINDING_PIN`,
   `MRTT_BINDING_DNS_DOMAIN`, `MRTT_BINDING_DNS_KEY`. Если у привязки есть
   DNS-туннель MDTT, путь к клиенту туннеля передаётся в
   `MRTT_DNS_TUNNEL_BIN`.
2. **Личный MAX** (`mrttMaxEnabled`): TURN выдаёт страница MAX, потому что MAX
   разрешает один сокет приложения на аккаунт. На Android это скрытый WebView
   (`MaxTurnBridge`), на десктопе — помощник `lalune-max-turn` (Chromium с
   профилем пользователя). Оба пишут `~/.la-lune/max-turn.json`, а ядро
   перечитывает файл, когда назначение истекает; путь передаётся в
   `MRTT_MAX_TURN_FILE`.
3. **VK-хеши** (`vkHashes` профиля или настройки), как у CSQTT.

Привязка MAX (`max-binding.json`) общая для ToTS и MRTT: интерфейс пишет
группу, ядро получает только её.

## VPN

`POST /vpn/connect/{id}` запускает выбранный профиль, `POST /vpn/disconnect`
останавливает его. `GET /vpn/status` и `GET /vpn/stats` возвращают состояние
и статистику текущего соединения.

ToTS получает параметры из разобранного `tots://` URI и настроек клиента;
CLI-флаг `--config` интеграцией LaLune не используется.

`GET /tots/max/binding` возвращает текущую привязку MAX (`bound`, `group_id`,
`group_url`); сам токен аккаунта наружу не отдаётся. `DELETE /tots/max/binding`
удаляет `max-binding.json`.

`POST http://127.0.0.1:1062/tots/max/binding` запрашивает выбор группы MAX в
открытом десктопном приложении. Ответ `202 Accepted` подтверждает отправку
события интерфейсу. Подтверждение и сохранение привязки происходят в LaLune.

Привязка MAX хранится в `~/.la-lune/max-binding.json` (0600): адрес группы,
access token, device id и user agent веб-сессии. Этот файл создаёт
`tots-client --max_connect`, а бэкенд переносит его содержимое в
`provider_data.max` при сборке аргументов ядра, поэтому логин выполняется один
раз и переиспользуется при каждом подключении. Формат тот же, что отдаёт
`--max_connect` (JSON-строка), поэтому телефоны подставляют результат WebView
без дополнительной обработки.

WDTToR — обратно совместимый с сервером WDTT клиент на Rust
(`Endlad2/wdtt-rslib`): WireGuard поверх TURN/DTLS. Ссылка
`wdtt://host:dtls:wg:local:password:hashes` разбирается в `peer`, `password`
и `hashes`, а `rawLink` сохраняется целиком.

Особенности запуска:

* на десктопе и OpenWRT ядро само поднимает TUN (нужен root/администратор);
* на Android TUN создаёт `VpnService`, а ядру передаётся `--packet-port`:
  оно принимает сырые IP-пакеты по UDP и само делает WireGuard;
* на iOS протокол недоступен — там нет системного VPN-провайдера.

Готовность приходит событием `__WDTT_EVENT__|READY|`, а адрес и DNS для
интерфейса — строкой `TUNCONF:<ip>:<dns>`; статистика печатается в формате
оригинального WDTT: `[СТАТИСТИКА] Активных: N | Трафик: X.XX МБ`.

Настройки: `wdttWorkers` (кратно 9, 9..108), `wdttObfs` (`audio`/`video`),
`wdttVkAuthMode` (`manual`/`autoApi`), `wdttLocalPort`, `wdttDeviceId`.
В режиме `autoApi` бэкенд создаёт VK-звонки перед запуском и подставляет их
хеши; в `manual` хеши берутся из конфига.
