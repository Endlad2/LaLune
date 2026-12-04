# LaLune Backend API

Актуальные backend-ветки поддерживают CSQTT, CSQTTR, ToTS и WDTToR.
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
для WDTToR — `WDTToR` (в UI подписан как «WDTToR (WDTT)»).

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
