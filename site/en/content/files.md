# Where things are

## Site

```
/home/bitrix/sites/shop.example.com/
    www/      site root
    logs/     PHP, update and search logs
    tmp/      PHP temporary files and sessions
    bxtmp/    Bitrix temporary files
    backup/   backups and before-… dumps made before a database fix and an update
    .msmtprc  access to the mail service, if one is connected
```

Disabled sites are in `/home/bitrix/sites/.trash/`.

## Settings

- `/etc/luckybx/luckybx.conf`: server settings.
- `/etc/luckybx/sites/domain.conf`: site settings and the database password. Only root can read it.
- `/etc/nginx/luckybx/domain.custom.conf`: your nginx rules. Not overwritten.
- `/etc/luckybx/search-synonyms.txt` and `search-stopwords.txt`: synonyms and skipped words for [search](search.md). Not overwritten.
- `/etc/luckybx/offsite/`: access to off-server copies and their password. Only root can read it.

> [!warn]
> Do not edit by hand other files that say "The file is overwritten" or «Файл перезаписывается» at the top. The changes will be lost.

## Logs

- `/var/log/luckybx/luckybx.log`: what LuckyBX itself did.
- `/var/log/nginx/domain-error.log`: nginx errors.
- `logs/php-error.log` in the site folder: PHP errors.

## The program

- `/opt/luckybx`: LuckyBX code.
- `/opt/luckybx.prev`: the previous version, appears after the first update.
