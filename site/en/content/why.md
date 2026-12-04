# Why another script

1C-Bitrix has its own server build, BitrixVM. Below is what BitrixVM 9 does not have and LuckyBX does.

## Systems

BitrixVM 9 installs only on version 9 of CentOS Stream, AlmaLinux, Rocky Linux and Oracle Linux.

LuckyBX installs on Debian 12 and 13, Ubuntu 22.04 and 24.04, AlmaLinux 9 and 10, Rocky Linux 9 and CentOS Stream 10. Commands and site folders are the same on every system.

## Language

The BitrixVM menu is in English only.

LuckyBX menus, questions, errors and notifications are in English or Russian. The language can be changed at any time.

## Management

| | LuckyBX | BitrixVM 9 |
|---|---|---|
| PHP version | its own for each site | one for the whole server |
| Backups | on a schedule, with site restore | removed in version 9 |
| Copies to another server or a cloud | yes, encrypted | not in the menu |
| Server check and notifications | every 15 minutes, by email and Telegram | removed in version 9 |
| Copy of a site under another domain | one command | not in the menu |

## Memory

Measured on a 2 GB server with no sites:

| | LuckyBX | BitrixVM 9 |
|---|---|---|
| Used right after installation | about 0.6 GB | about 1.5 GB |
| Swap file | created | not created |
| Database under four parallel requests | kept running | killed twice for lack of memory |

## What only BitrixVM has

- A build from Bitrix itself.
- Active Directory login, file converter, PostgreSQL, Memcached.
- The Bitrix24 "System check" does not show the "not a Bitrix web environment" error. LuckyBX gets this one error, and it does not affect how the portal works.

Portal speed is about the same in both environments.

All the differences are in the [table](compare.md).
