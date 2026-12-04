# Systems

## Tested on

A full installation has been tested on these systems:

- Debian 12 and 13;
- Ubuntu 22.04 and 24.04;
- AlmaLinux 9 and 10;
- Rocky Linux 9;
- CentOS Stream 10.

Rocky Linux 10, CentOS Stream 9, Oracle Linux and RHEL 9 and 10 are accepted by the installer with a warning: installation on them has not been tested.

## What gets installed

- nginx from the nginx.org repository.
- PHP: from the Sury repository on Debian and Ubuntu, from the Remi repository on AlmaLinux and similar.
- MariaDB 11.8 or Percona Server 8.4.
- Redis. On AlmaLinux 10 and CentOS Stream 10 it is Valkey instead, which makes no difference to a site.
- PHP 8.6 is not offered on Ubuntu yet, the reason is on the [PHP](php.md) page.

## How they differ

Commands and site folders are the same everywhere. Only the inside differs:

- firewall: ufw on Debian and Ubuntu, firewalld on AlmaLinux and similar;
- PHP settings: `/etc/php/8.4` on Debian and Ubuntu, `/etc/opt/remi/php84` on AlmaLinux and similar.

## SELinux

It comes with AlmaLinux, Rocky and CentOS. The strict mode (enforcing) is not supported yet. The installer offers to switch it to permissive: denials are written to the log but not enforced. More on the [Installation](install.md#selinux) page.

## Will not work

- Debian 11, Ubuntu 20.04, CentOS 7 and 8 and anything older.
- A server that already has BitrixVM. Take a clean one and [move](import.md) the site to it.
