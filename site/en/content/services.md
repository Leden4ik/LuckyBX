# Services and server

## Services

```
luckybx service
luckybx service restart php
```

Service names: nginx, apache, php, db, redis, cache, push, search, sphinx, mail, cron. If there are several PHP versions, one can be given: php8.4.

## Name, time, reboot

```
luckybx server
luckybx server hostname srv1.example.com
luckybx server timezone Europe/Berlin
luckybx server reboot
luckybx server shutdown
```

The time zone changes at once in the system, PHP and the database. Bitrix compares them with each other, so they should not be changed separately.

When the name changes, I set the hostname, write a line «IP full_name short» to /etc/hosts and comment out lines that confuse the name (the old name, the full name on 127.0.1.1 from cloud-init). Site lines marked `# luckybx` stay as they are. After that cloud-init does not rewrite the name and hosts on reboot. The name changes in the server mail too (Postfix, /etc/mailname). Previous files are in /var/backups/luckybx. The A record and the reverse record (PTR) for the new name have to be fixed at the hoster by hand.

Offsite backups are tagged with the server name. After a rename the previous backups stay but are no longer removed by age, they can be removed by hand.

> [!note]
> A server that is shut down can only be turned on from the hosting provider's panel.

## SSH port

```
luckybx server ssh-port
luckybx server ssh-port 2222
luckybx server ssh-port confirm
```

The port is written to a separate file in /etc/ssh/sshd_config.d, `sshd -t` checks it first. The new port is opened in ufw or firewalld the same way the old one was: if the old one let in only some addresses, the new one lets in the same ones. On AlmaLinux the port is labelled for SELinux, fail2ban starts watching both ports. On Ubuntu 24.04 SSH listens through ssh.socket, this is handled.

Then log in on the new port from another window and run `luckybx server ssh-port confirm`. If there is no confirmation within 5 minutes, SSH goes back to the old port by itself and the new one is closed in the firewall. The old port is closed only after confirmation and only if you agree. The waiting time can be changed: `LBX_SSH_MINUTES=10 luckybx server ssh-port 2222`.

Without a terminal, from a script, the command does not wait: the rollback is armed, confirm the same way from a new connection. With `--yes` the confirmation closes the old port at once.

> [!warn]
> If the hoster has its own firewall in the panel, open the new port there yourself before the change.

## File access over SFTP

All site files belong to the bitrix user. Give it a password or a key:

```
luckybx server bitrix-password
luckybx server bitrix-key "ssh-ed25519 AAAA..."
```

> [!warn]
> The bitrix user sees the files of all sites on the server.
