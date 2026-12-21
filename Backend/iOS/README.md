# iOS Backend (Swift) — SOCKS5 + incy

`Backend.swift` — точка входа. HTTP-сервер на `127.0.0.1:1062`, ядро CSQTT в
процессе приложения, userspace-стек (TCP/UDP/DNS) и локальный SOCKS5.

## Как это работает

У проекта нет Apple Developer, поэтому NetworkExtension (системный туннель)
недоступен. Схема такая:

1. `TunnelSession` запускает ядро CSQTT/CSQTTR **внутри приложения**; ядро
   отдаёт сырые IPv4-пакеты по UDP на `127.0.0.1:52230`.
2. `PacketPump` читает эти пакеты, `TcpStack` и `UdpNat` реализуют userspace
   TCP/UDP поверх них, `TunnelResolver` делает DNS через туннель.
3. `TunnelSocks5Server` поднимает локальный SOCKS5 на `127.0.0.1:1180`.
4. `IncyConfig` отправляет INCY профиль маршрутизации в каноническом формате
   `incy://routing/onadd/{base64}` (payload предварительно проверяется локально),
   а затем `incy://connect`. SOCKS5 слушает постоянный `127.0.0.1:1180`, чтобы
   уже сохранённый в INCY сервер LaLune не терял порт. Адрес ядра, локальные сети
   и служебные домены идут напрямую; остальной трафик проходит через SOCKS5.
   Для первого использования сервер LaLune должен быть один раз добавлен в INCY.
5. `CallKeepAlive` включает локальный «режим звонка»: аудиосессия
   `.playAndRecord` + `.voiceChat`, вход открыт (микрофон) и сразу
   выбрасывается, а в выход играет локально сгенерированный почти беззвучный
   сигнал «собеседника» (громкость 0). Это исторический режим, который не
   гарантирует работу VPN при блокировке. Если микрофон
   запрещён, режим откатывается в `.playback` (фоновое аудио).

Требуется установленный incy и хотя бы один ручной запуск incy, иначе оно не
примет конфиг.

## Файлы

| Файл | Назначение |
|---|---|
| `Backend.swift` | HTTP-сервер + все роуты |
| `TunnelSession.swift` | Жизненный цикл: ядро, мост, SOCKS5, incy, измерения |
| `TunnelTypes.swift` | Общие типы и протоколы стека |
| `PacketCodec.swift` | Разбор/сборка IPv4, TCP, UDP |
| `TcpStack.swift` | Userspace TCP-клиент |
| `UdpNat.swift` | UDP-флоу поверх туннеля |
| `DnsMessage.swift` / `TunnelResolver.swift` | DNS через туннель |
| `PacketPump.swift` | UDP-мост к ядру (`127.0.0.1:52230`) |
| `TunnelSocks5Server.swift` | Локальный SOCKS5 для incy |
| `Ipv4Routing.swift` | Правила «напрямую vs через туннель» |
| `IncyConfig.swift` | Deeplink-схема incy |
| `CallKeepAlive.swift` | Локальный «режим звонка» (тихий сгенерированный звук) |
| `LaLuneCoreBridge.h` | C API ядра (`csqtt_run`, `csqttr_run_extended`, ...) |
| `HttpServer.swift` | HTTP-сервер на Network.framework |
| `SceneDelegate.swift` | Окно + FlutterViewController, запуск Backend |
| `AppDelegate.swift` | Уведомления и background task |
| `CoreManager.swift` | Скачивание ядра и разбор логов |
| `VkWebViewController.swift` | WKWebView для OAuth ВК |

## Entitlements

Только App Group (общий каталог для настроек/логов):

```
<key>com.apple.security.application-groups</key>
<array><string>group.com.lalune</string></array>
```

Network Extension entitlement больше не нужен.

## Background modes

`audio` (Info.plist).

## Ограничения

- Системный VPN поднимает только incy; если incy не установлен, LaLune
  покажет подсказку и предложит импортировать SOCKS5 вручную.
- Импорт подписки доступен на устройстве по адресу
  `http://127.0.0.1:1062/vpn/incy-subscription` только пока LaLune подключена.
- Ядро iOS понимает только незашифрованные `csqtt://connect?...` ссылки.
- Замер задержки идёт TCP-рукопожатием до `1.1.1.1:443` через туннель.

### Soar

`soar://` profiles use an embedded local TCP SOCKS5 listener. As for the
existing iOS profiles, Incy provides the system-wide tunnel; LaLune does not
include a NetworkExtension target. Soar's IPv4 DNS resolvers are included in
Incy's direct IP rules to avoid feeding the transport back through itself.
Profiles with IPv6 DNS resolvers cannot start this system tunnel; subscription
import may still use them through its separate temporary SOCKS5 listener.
Arbitrary UDP is not carried through Soar.

## Раздельная маршрутизация на iOS

В «Настройки → Маршрутизация VPN» можно задать IPv4/CIDR и доменные
суффиксы по одному на строку. Чёрный список отправляет совпадения напрямую;
белый список отправляет в LaLune только совпадения. Локальные сети и
сетевые адреса собственного транспорта остаются прямыми, чтобы не
зациклить туннель. Пользовательские маршруты применяются при переподключении.

Системный трафик TCP/UDP и выбор DNS по профилю обрабатывает Incy. Запуск
самого локального SOCKS5 отдельно от Incy не равнозначен системной
маршрутизации. Формат профиля: https://docs.incy.cc/routing/.
LaLune не поддерживает пользовательские IPv6-префиксы в этом режиме.


## Блокировка экрана и проверка на устройстве

Локальный HTTP-слушатель восстанавливается после ошибки при возврате приложения
на экран. Его ошибка больше не перезапускает ядро или активный VPN.
Тем не менее Incy запускает системный VPN, а ядро и SOCKS5 остаются в процессе
LaLune; iOS вправе приостановить этот процесс. Перенос data plane в подписанный
`NEPacketTunnelProvider` нужен для независимой работы от UI.
Для него нужны корректные профили подписи приложения и расширения с
`packet-tunnel-provider`; текущий CI выпускает неподписанный IPA.

На iPhone с корректно подписанной сборкой и Incy проверьте холодный старт,
импорт ссылки и подключения, маршруты/адрес выхода для совпадающего и
несовпадающего домена, DNS и IPv4/CIDR в обоих режимах, затем заблокируйте
телефон на несколько минут и проверьте новый запрос после разблокировки.
Повторите при переключении Wi‑Fi ↔ мобильная сеть. Если приложение сразу
закрывается, сохраните системный crash log вместе с версией iOS и номером
сборки; успешная компиляция этого сценария не проверяет.
