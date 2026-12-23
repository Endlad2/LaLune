# LaLune Auth

Небольшой HTTPS-сайт, который превращает вход в MAX или VK в профиль привязок
Rawline и передаёт его в LaLune iOS через
`window.webkit.messageHandlers.laluneAuth` во временном WebView приложения.

Сайт доступен только через публичный профиль Soar LaLune: сервер Soar разрешает
соединения только на `13.143.161.84:8446` (плюс существующий порт подписок
8445), а egress-фильтр `nft` выпускает uid Soar только на эти адреса/порты.

## Файлы

| Файл | Назначение |
|---|---|
| `server.py` | HTTP(S)-сервер, страницы входа и cookies-сессии |
| `max_auth.py` | MAX (нативный протокол Komet): INIT 6 → AUTH_REQUEST 17 → AUTH 18 → 2FA 115 → LOGIN 19 → OK_TOKEN 158 |
| `oneme_ca.pem` | Корневой и промежуточный сертификаты для `api2.oneme.ru` |
| `lalune_account.js` | Копия `Core/SafariScript/lalune_account.js`, отдаётся по `/safari/lalune_account.js` |
| `vk_auth.py` | VK: `oauth.vk.com/token` (пароль/капча/2FA) и OAuth-фолбэк |
| `lalune-auth.service` | systemd-юнит |

## Развёртывание

```bash
# пакеты (Python 3.12)
apt-get install -y python3-requests python3-msgpack \
  python3-lz4 python3-zstandard

groupadd --system lalune-auth || true
useradd --system --no-create-home --home-dir /opt/lalune-auth \
  --shell /usr/sbin/nologin --gid lalune-auth lalune-auth || true
usermod -aG swg lalune-auth

install -d -o root -g lalune-auth -m 0750 /opt/lalune-auth
install -o root -g lalune-auth -m 0640 server.py max_auth.py vk_auth.py oneme_ca.pem \
  lalune_account.js \
  /opt/lalune-auth/
install -o root -g root -m 0644 lalune-auth.service \
  /etc/systemd/system/lalune-auth.service
systemctl daemon-reload
systemctl enable --now lalune-auth.service
```

TLS-сертификат берётся из `/etc/swg-panel/tls/fullchain.pem` и `key.pem`
(пользователь `lalune-auth` входит в группу `swg`). Пути можно переопределить
переменными `LALUNE_AUTH_CERT` / `LALUNE_AUTH_KEY`, порт — `LALUNE_AUTH_PORT`.

## Soar

Сервис Soar должен разрешать порт 8446:

```ini
ExecStart=/opt/lalune-soar/soar-server -zone soar.la-lune.site \
  -key-file /etc/lalune-soar/server.key -listen 13.143.161.84:53 \
  -allow-ports 8445,8446 -allow-private
```

В `/etc/lalune-soar/egress.nft` uid `lalune-soar` (993) выпускается только на
собственный адрес:

```
add rule inet lalune_soar_egress output meta skuid 993 ip daddr 13.143.161.84 tcp dport 8445 counter accept
add rule inet lalune_soar_egress output meta skuid 993 ip daddr 13.143.161.84 tcp dport 8446 counter accept
add rule inet lalune_soar_egress output meta skuid 993 ip daddr 177.202.71.159 tcp dport 8445 counter accept
add rule inet lalune_soar_egress output meta skuid 993 counter reject
```

Публичная ссылка LaLune на этот профиль Soar вшита в `Backend/iOS/Backend.swift`
(`LALUNE_AUTH_SOAR_LINK`).

## Как это работает

* **MAX.** Сайт работает как нативное приложение: raw TLS на `api2.oneme.ru:443`
  (фрейминг Kolibri, LZ4-блоки для payload ≥ 32 байт, PING 1 каждые 10 секунд).
  INIT 6 возвращает `callsSeed`; AUTH_REQUEST 17 отправляет 96-байтный
  anti-spoof `mode` (SHA-256 от digest'ов APK, `int64_be(callsSeed)` и
  `device_id`). AUTH 18 проверяет код, при 2FA используется
  AUTH_LOGIN_CHECK_PASSWORD 115. Затем на том же соединении выполняется
  нативный LOGIN 19 (`exp`, `chatCacheFingerprint`, sync-флаги), опционально
  проверяется OK_TOKEN 158 и запрашивается ссылка/номер группы. Профиль:
  `{"rawline_accounts":1,"max":[{token,group,device_id,user_agent}]}`;
  `user_agent.deviceType=ANDROID` сообщает ToTS-мосту, что сессия нативная.
  Без `mode` MAX отвечает ошибкой капчи, без нативного handshake — `session
  init forbidden`.
* **VK.** Основной путь — `oauth.vk.com/token` (`grant_type=password`,
  `scope=messages`): сервер обрабатывает пароль, image-капчу и 2FA, а сайт
  показывает капчу с картинки. Если VK отвечает flood control с адреса сервера,
  сайт предлагает официальную страницу OAuth; приложение перехватывает
  `blank.html#access_token=...` и импортирует тот же Rawline-профиль.

Пароли не пишутся в логи и не сохраняются после шага входа. Секреты MAX/VK
получает только приложение через `lalune://bindings?...` или `postMessage`.
