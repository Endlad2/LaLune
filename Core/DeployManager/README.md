# DeployManager

`cargo build --locked --release` собирает `lalune-deploy-manager`.
Программа читает один JSON-объект со stdin. Поддерживаются поля
`host`, `port`, `user`, `host_key`, `password`, `private_key`,
`panel_token`, `panel_port`, `panel_url` и `panel_image`.
Ключ хоста задаётся в формате OpenSSH `алгоритм base64`.
Для входа нужен пароль или приватный ключ. При приватном ключе поле
`password` используется как его парольная фраза.

Нужны системный OpenSSH и доступ к Docker у пользователя удалённого Linux.
Установщик сохраняет данные в Docker volume `lalune-panel-data` и при
неудачном обновлении возвращает предыдущий контейнер.
