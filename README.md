# LuckyBX

[Русский](README.ru.md)

An environment for 1C-Bitrix sites and portals. It installs nginx, PHP-FPM, MariaDB, Redis and the push server on a clean server, sets everything up the way Bitrix wants it and gives you one command to manage it all.

The project is at the very beginning. I have tested it on Debian 12 and 13, Ubuntu 22.04 and 24.04, AlmaLinux 9 and 10, Rocky Linux 9 and CentOS Stream 10, on servers with 2 GB of memory.

## Why another script

What BitrixVM 9 does not have and LuckyBX does:

- Systems: BitrixVM 9 installs only on version 9 of CentOS Stream, AlmaLinux, Rocky Linux and Oracle Linux. LuckyBX also runs on Debian, Ubuntu and version 10.
- Language: the BitrixVM menu is in English only. LuckyBX menus, errors and notifications are in English or Russian.
- PHP: BitrixVM has one version per server, LuckyBX has its own for each site.
- Backups and server monitoring were removed from BitrixVM 9. LuckyBX has backups that can go to another server and a check with notifications.
- Memory on a 2 GB server right after installation: BitrixVM about 1.5 GB, LuckyBX about 0.6 GB.

Only BitrixVM has: a build from Bitrix itself, Active Directory login, the file converter, PostgreSQL. Portal speed is about the same.

## Requirements

A clean server with Debian 12 or 13, Ubuntu 22.04 or 24.04, AlmaLinux 9 or 10, Rocky Linux 9 or CentOS Stream 10, root access, 2 GB of memory or more.

I do not support SELinux in enforcing mode yet. If it is on, the installer offers to switch it to permissive, and without questions (--unattended) it does that only if the answers file has the line LBX_SELINUX=permissive.

How long the Bitrix wizard takes depends on where the server is: the wizard downloads several hundred updates from Bitrix servers in Russia. A portal took 12 minutes to install on a server in Russia and 1 hour 35 minutes on a server abroad.

## Installation

One command on the server as root:

    curl -fsSL https://raw.githubusercontent.com/Leden4ik/LuckyBX/main/get.sh | sudo bash

It downloads the latest release, checks its signature and checksum, unpacks it to /root/luckybx-VERSION and starts the installer. If the signature does not match, nothing gets installed.

A minimal Debian may have neither curl nor sudo. Then as root run `apt install -y curl` first and start the command without sudo, ending with `| bash`.

Or by hand: download luckybx-VERSION.tar.gz from the releases page, unpack it and run ./install.sh inside.

First the installer asks for the language, English or Russian, and it can be changed later in the menu. Then it asks step by step what the server is for, which PHP version to install, which components are needed and whether to create the first site right away. Then it shows the plan and after you confirm it runs it stage by stage. If some stage failed, fix the cause and run install.sh again, it continues from where it stopped.

Without questions:

    curl -fsSL https://raw.githubusercontent.com/Leden4ik/LuckyBX/main/get.sh | sudo bash -s -- --unattended --site shop.example.com --distro business

All keys: ./install.sh --help

## Management

    luckybx

With no arguments it opens the menu. The menu also opens by itself when you log in to the server over SSH as root: at the top a short summary (memory, disk, services, whether sites answer, what the last check found), the menu below it. Item 0 exits to the normal console. If the menu at login gets in the way, it can be turned off: luckybx server login-menu off. It does not affect scp, sftp and commands over ssh. The language is changed with the language item of the menu or with luckybx lang ru (luckybx lang en).

Everything in the menu can also be done with commands:

    luckybx status
    luckybx site add shop.example.com --distro business
    luckybx site finish shop.example.com
    luckybx site info shop.example.com
    luckybx php add 8.3

PHP to choose from: 8.2, 8.3, 8.4, 8.5 and 8.6, each site has its own version. The default is 8.4, all the tests ran on it. Version 8.6 came out in November 2026, Bitrix has not announced support for it yet, and on Ubuntu it cannot be installed yet: there is no redis extension for it.

I have not tested Rocky Linux 10, CentOS Stream 9, Oracle Linux and RHEL. The installer runs on them and warns about it.

## Updating LuckyBX

    luckybx self-update check
    luckybx self-update
    luckybx self-update rollback

Only signed releases are installed. If the signature or the checksum does not match, nothing changes. If the new version did not apply or after it even one site stopped answering, the previous one comes back by itself. The update does not touch site settings and files. The same is in the menu: Server, Update LuckyBX.

## Check and notifications

Every 15 minutes the server checks services, disk space, sites, certificates, agents and backups by itself. If something broke or got fixed, an email or a Telegram message arrives:

    luckybx notify email admin@example.com
    luckybx notify telegram BOT_TOKEN CHAT_ID
    luckybx check

At night the server cleans old sessions and temporary site files, once a week rebuilds tables that have grown large and finds out whether there are Bitrix updates.

## How a site is laid out

All sites are laid out the same way, the first one is no different from the tenth:

    /home/bitrix/sites/shop.example.com/
        www/      site root
        logs/     PHP log
        tmp/      PHP temporary files and sessions
        bxtmp/    Bitrix temporary files (BX_TEMPORARY_FILES_DIRECTORY)
        backup/   backups

Each site has its own PHP-FPM pool and its own PHP version, its own database and its own nginx rules file that is never overwritten: /etc/nginx/luckybx/domain.custom.conf.

Sites answer over HTTP/2 and HTTP/3. HTTP/3 goes over UDP. Port 443/udp is opened in the firewall by itself, HTTP/3 can be turned off for a site like this: luckybx site option domain http3 off.

## Working with a new site

1. luckybx site add domain --distro business. Folders, a database, a PHP pool and an nginx config are created, the distribution is downloaded. The command shows the database name and password. Later they can be seen with luckybx site info domain, and until Bitrix is installed they are also shown at the top of the site menu. They are kept in /etc/luckybx/sites/domain.conf, only root can read the file.
2. Open the site in a browser and go through the Bitrix installation wizard. At the database step enter the details from step one. You set the administrator login and password in the wizard yourself, LuckyBX does not store them. If the password is forgotten: luckybx site admin-password domain, the command sets a new one and removes the block after failed login attempts.
3. luckybx site finish domain. Connects the push server, moves agents to cron, turns on the Redis cache, fast file delivery and word forms in search, moves Bitrix temporary files out of the site, fixes the database structure.
4. luckybx site cert domain le, and then luckybx site option domain https_redirect on. With the https redirect the site sends the HSTS header, and session cookies go over https only. While the certificate is self-signed, the Bitrix "System check" opened over https shows a socket error: Bitrix connects to itself and does not trust such a certificate.

The PHAR extension and reading files by URL (allow_url_fopen) are off, as the Bitrix security scanner asks. Bitrix itself does not need them: the portal and the update check work without them. If a third-party library needs them, PHAR is turned on like this: luckybx php ext 8.4 phar on, and reading by URL for one site like this: luckybx site option domain url_fopen on. The database password of sites created before this can be changed to a stronger one: luckybx site db-password domain.

I do not turn on the frame protection: with it, pages of the site or portal cannot be embedded in other sites. Bitrix turns it on itself in "Proactive protection → Frame protection". The other scanner remarks are about the site's own settings: captcha, two-step authentication, the security level of the administrator group, the host restriction. I do not touch them, that is up to the site owner. Once a month the nightly maintenance checks and optimizes all site tables, like "Database optimization" in the admin area.

The Bitrix admin area has no setting for cache storage, it is set in bitrix/.settings.php. In LuckyBX this is done by luckybx site cache domain redis or files, the choice is remembered, and site finish does not overwrite it later. If a developer needs something of their own, for example Memcache, they can write a cache section in bitrix/.settings_extra.php: Bitrix takes it on top of .settings.php, and LuckyBX does not touch this file.

Search is also chosen for each site: luckybx site search domain bitrix, mysql, sphinx or opensearch. The first is built-in, the second is done by the database itself, the third and fourth are separate programs: Sphinx works on a server with 2 GB of memory, OpenSearch needs 4 GB or more. The index is rebuilt there too: luckybx site search domain reindex. For Sphinx and OpenSearch LuckyBX installs its own settings: search by part of a word, by article numbers, by brands written in Russian and by queries typed in the wrong keyboard layout.

## Moving a site from another server

    luckybx site import shop.example.com --from root@old-server

Works with BitrixVM, normal hosting with SSH access or another server with LuckyBX. The command finds the site folder on the old server by itself, if it did not, the folder can be given with --path. Files are taken with rsync, the database as a dump over SSH, nothing changes on the old server. Before copying the command checks whether there is enough space.

After copying the site is switched to the local database, cache and push, and everything left from the old server is removed: sessions and cache in its Memcache or Redis, its temporary folders, its push server settings, search through Sphinx. The site can be checked through hosts on your computer before switching DNS. Then you switch DNS, issue a certificate and turn off the site's cron on the old server.

If a copy has already been made, for example an archive and a dump, the move is done from it:

    luckybx site import shop.example.com --from /root/copy --dump /root/db.sql.gz

## Backups

    luckybx backup schedule on 03:30
    luckybx backup restore shop.example.com

Copies are kept on the server itself. They can also be sent elsewhere: to another server over SSH, to an S3 cloud or to a mounted disk. They are encrypted before sending, and only what has changed is sent.

    luckybx backup offsite sftp user@backup.example.com copies
    luckybx backup offsite restore shop.example.com

The second command restores a site from such a copy. If the site is not on the server, it creates it. This is also how you move to another system: a portal moved from Ubuntu to Rocky and to CentOS with one command. Sending to a real S3 cloud has not been tested yet.

## How it differs from BitrixVM

BitrixVM is the server build from 1C-Bitrix. A question mark has an explanation, you see it when you hover over it.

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

Only BitrixVM: a build from Bitrix itself, Active Directory login, the file converter, PostgreSQL, Memcached.

Only LuckyBX: Debian and Ubuntu, version 10 of EL, its own PHP version for each site, backups sent to another server, server check with notifications, a Russian menu.

## About the Bitrix24 "System check"

The self-hosted Bitrix24 "System check" keeps one error: it must be installed on the Bitrix web environment. The check looks for a BitrixVM marker and does not find it. This does not affect how the portal works.

## Documentation

https://luckybx.luckyman.name/en/ in English, https://luckybx.luckyman.name in Russian.

## License

MIT. 1C-Bitrix itself and the push server are not included: they are downloaded from the vendor's servers during installation and are distributed on the vendor's terms. Sphinx 3 is not included either: it is downloaded from sphinxsearch.com when it is turned on and is distributed on the terms of Sphinx Technologies.
