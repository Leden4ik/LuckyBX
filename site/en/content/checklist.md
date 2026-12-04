# Before launch

A short list so that nothing is forgotten.

1. The domain points to the server, a [certificate](cert.md) is issued, `https_redirect` is on.
2. `luckybx site finish` has been run.
3. A test [email](mail.md) has been sent, and it did not land in spam.
4. Scheduled [backups](backup.md) are on and sending them [off the server](backup.md#off-server-copies) is set up. The backup password is written down somewhere else.
5. [Notifications](monitoring.md) are set up, and a test message arrived.
6. `luckybx check` shows no problems.
7. The Bitrix "System check" in the admin area passes.
8. If the site was moved, its cron is turned off on the old server.

To see whether everything is fine with a site:

```
luckybx site check shop.example.com
```
