# Где что лежит

## Сайт

```
/home/bitrix/sites/shop.example.ru/
    www/      корень сайта
    logs/     журналы PHP, обновления и поиска
    tmp/      временные файлы PHP и сессии
    bxtmp/    временные файлы Битрикса
    backup/   резервные копии и дампы before-… перед исправлением базы и обновлением
    .msmtprc  доступ к почтовому сервису, если он подключён
```

Отключённые сайты лежат в `/home/bitrix/sites/.trash/`.

## Настройки

- `/etc/luckybx/luckybx.conf`: настройки сервера.
- `/etc/luckybx/sites/домен.conf`: настройки сайта и пароль базы. Читает только root.
- `/etc/nginx/luckybx/домен.custom.conf`: ваши правила nginx. Не перезаписывается.
- `/etc/luckybx/search-synonyms.txt` и `search-stopwords.txt`: синонимы и лишние слова для [поиска](search.md). Не перезаписываются.
- `/etc/luckybx/offsite/`: доступ к копиям вне сервера и пароль от них. Читает только root.

> [!warn]
> Другие файлы, где вверху написано «Файл перезаписывается», руками не правьте. Изменения пропадут.

## Журналы

- `/var/log/luckybx/luckybx.log`: что делал сам LuckyBX.
- `/var/log/nginx/домен-error.log`: ошибки nginx.
- `logs/php-error.log` в каталоге сайта: ошибки PHP.

## Программа

- `/opt/luckybx`: код LuckyBX.
- `/opt/luckybx.prev`: прошлая версия, появляется после первого обновления.
