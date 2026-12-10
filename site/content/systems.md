# Системы

## На чём проверено

Полная установка проверена на этих системах:

- Debian 12 и 13;
- Ubuntu 22.04 и 24.04;
- AlmaLinux 9 и 10;
- Rocky Linux 9;
- CentOS Stream 10.

Rocky Linux 10, CentOS Stream 9, Oracle Linux и RHEL 9 и 10 установщик принимает с предупреждением: на них установка не проверялась.

## Что ставится

- nginx из репозитория nginx.org.
- PHP: на Debian и Ubuntu из репозитория Sury, на AlmaLinux и похожих из репозитория Remi.
- MariaDB 11.8 или Percona Server 8.4.
- Redis. На AlmaLinux 10 и CentOS Stream 10 вместо него Valkey, для сайта разницы нет.
- PHP 8.6 на Ubuntu пока не предлагается, почему так, написано на странице [PHP](php.md).

## Чем отличаются

Команды и каталоги сайтов везде одинаковые. Разное только внутри:

- файрвол: ufw на Debian и Ubuntu, firewalld на AlmaLinux и похожих;
- настройки PHP: `/etc/php/8.4` на Debian и Ubuntu, `/etc/opt/remi/php84` на AlmaLinux и похожих.

## SELinux

Он бывает на AlmaLinux, Rocky и CentOS. Строгий режим (enforcing) пока не поддерживается. Установщик предложит перевести его в мягкий (permissive): запреты записываются в журнал, но не действуют. Подробнее на странице [Установка](install.md#selinux).

## Не подойдёт

- Debian 11, Ubuntu 20.04, CentOS 7 и 8 и всё, что старше.
- Сервер, где уже стоит BitrixVM. Возьмите чистый и [перенесите](import.md) сайт на него.
