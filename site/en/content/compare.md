# How it differs from BitrixVM

BitrixVM is the server build from 1C-Bitrix. A question mark has an explanation: hover over it or tap it.

| | LuckyBX | BitrixVM 9 |
|---|---|---|
| Made by | an independent project | 1C-Bitrix |
| Age | new, the first release is ahead | many years |
| Systems [?](# "Support periods: Debian 13 until 2030, Ubuntu 24.04 until 2029, AlmaLinux 10 and CentOS Stream 10 longer than version 9.") | Debian 12 and 13, Ubuntu 22.04 and 24.04, AlmaLinux 9 and 10, Rocky Linux 9, CentOS Stream 10 | CentOS Stream, AlmaLinux, Rocky, Oracle Linux, version 9 only |
| PHP version [?](# "Each site has its own PHP-FPM pool. The version is changed with luckybx site php, and back the same way.") | 8.2 to 8.6, its own for each site | one for the whole server |
| Database [?](# "Bitrix supports both. Bitrix supports PostgreSQL only in a separate edition.") | MariaDB 11.8 or Percona 8.4 | Percona, PostgreSQL available |
| What serves pages [?](# "Apache keeps a separate process with PHP for each connection. On a 2 GB server under four parallel requests BitrixVM lost MySQL twice for lack of memory. In LuckyBX Apache is turned on for a single site when it needs .htaccess.") | nginx and PHP-FPM, Apache can be turned on for a single site | nginx and Apache |
| Memory right after installation [?](# "A 2 GB server, no sites. In LuckyBX Apache, PostgreSQL and Sphinx are not started by the installation.") | about 0.6 GB | about 1.5 GB |
| Bitrix24 portal speed [?](# "Response time goes almost entirely to Bitrix code, which is the same in both environments.") | about the same | about the same |
| Swap file when memory is low [?](# "Without it, when memory runs out the kernel kills the biggest process, usually the database.") | created automatically | not created |
| Menu | English or Russian, your choice | English |
| Backups from the menu [?](# "Site database and files without caches. Before a restore the current state is saved as a separate copy.") | yes, with site restore | removed in version 9 |
| Copies to another server or a cloud [?](# "Encrypted before sending. Where to: another server over SFTP, S3 cloud or a folder. Only changes are sent.") | yes, encrypted | not in the menu |
| Copy of a site under another domain [?](# "The copy gets its own database, cache, cron and search.") | one command | not in the menu |
| Moving a site from an old server [?](# "Cache, search and push are switched to the new server. The old server is only read.") | one command | not in the menu |
| Server check and failure alerts [?](# "Every 15 minutes: services, disk space, sites, certificates, agents, backups.") | by email and Telegram | monitoring removed in version 9 |
| Password guessing protection [?](# "fail2ban for the admin login and SSH: after several failed attempts the address is blocked for an hour, for repeats for a week.") | yes | not in the menu |
| Search [?](# "With LuckyBX settings Sphinx and OpenSearch find by part of a word, by article numbers written any way and by a query typed in the wrong keyboard layout.") | built-in, in the database, Sphinx 3, OpenSearch | built-in, Sphinx |
| Free Let's Encrypt certificate | yes | yes |
| Push server, cron, composite, several sites | yes | yes |
| Active Directory login (NTLM) | no | yes |
| File converter for the portal | no | yes |
| Memcached from the menu [?](# "Redis is already installed for cache and the push server. Memcached can be installed separately and set in bitrix/.settings_extra.php.") | no, Redis instead | yes |
| Bitrix24 "System check" [?](# "The check looks for a BitrixVM marker. The error does not affect how the portal works.") | one error: "not a Bitrix web environment" | no such error |

## What only one of them has

Only BitrixVM: a build from Bitrix itself, Active Directory login, file converter, PostgreSQL, Memcached.

Only LuckyBX: Debian and Ubuntu, version 10 of EL, its own PHP version for each site, backups sent to another server, server check with notifications, a Russian menu.

Moving from BitrixVM is described on the [Moving a site](import.md) page.
