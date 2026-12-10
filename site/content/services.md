# Службы и сервер

## Службы

```
luckybx service
luckybx service restart php
```

Имена служб: nginx, apache, php, db, redis, cache, push, search, sphinx, mail, cron. Если версий PHP несколько, можно указать одну: php8.4.

## Имя, время, перезагрузка

```
luckybx server
luckybx server hostname srv1.example.ru
luckybx server timezone Europe/Moscow
luckybx server reboot
luckybx server shutdown
```

Часовой пояс меняется сразу в системе, PHP и базе. Битрикс сверяет их между собой, поэтому по отдельности менять не надо.

> [!note]
> Включить выключенный сервер можно только из панели хостера.

## Доступ к файлам по SFTP

Все файлы сайтов принадлежат пользователю bitrix. Дайте ему пароль или ключ:

```
luckybx server bitrix-password
luckybx server bitrix-key "ssh-ed25519 AAAA..."
```

> [!warn]
> Пользователь bitrix видит файлы всех сайтов на сервере.
