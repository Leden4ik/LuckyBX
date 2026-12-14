# Check and notifications

Every 15 minutes the server checks itself: services, disk space, sites, certificates, background jobs, search and backups.

See it now:

```
luckybx check
```

The same result in JSON, for your own scripts and monitoring:

```
luckybx check --json
```

```
{"luckybx":"0.1.1","host":"shop.example.com","time":"2026-12-10T12:00:00+03:00","status":"warn","items":[{"level":"warn","key":"dns:192.0.2.1","text":"DNS resolver 192.0.2.1 does not answer (refused): luckybx server dns auto"}]}
```

`status` is `ok`, `warn` or `crit`. The `key` of a problem stays the same, `text` is in the program language. If there is a `crit`, the command exits with code 1.

## Site errors

```
luckybx errors
luckybx errors shop.example.com --hours 3
```

Collects errors for the last day (or N hours) from the site PHP log, the nginx error log and the Bitrix exception log, if it is enabled in `.settings.php`. Identical errors are merged: you see how many times, when first and last, and an example. In examples, emails, visitor addresses and long numbers are replaced with `<email>`, `<ip>` and `<n>`. With `--json` the same for scripts.

## Event log

```
luckybx events
luckybx events shop.example.com --hours 168
```

What was done on the server and how it ended: sites created and removed, backups made or failed, services restarted, updates, DNS and PHP changes, problems the check found and when they went away. Without `--hours` it shows the last day.

The log is `/var/log/luckybx/events.jsonl`, one JSON line per event:

```
{"time":"2026-12-14T15:23:47+03:00","ts":1797250627,"type":"backup.create","site":"shop.example.com","result":"ok","text":"backup shop.example.com: …, 24K, 0 s","by":"auto"}
```

`type` of an action stays the same, `result` is `ok`, `fail` or `info`, `by` shows where it was started: `console` from a terminal, `auto` from a timer or a script. When the file grows over 2 MB it is cut in half, old events go away.

## Data for your own scripts

These commands have `--json`, the keys stay the same from release to release:

```
luckybx status --json
luckybx site list --json
luckybx backup list --json
luckybx backup list shop.example.com --json
luckybx errors --json
luckybx events --json
```

`status` gives the system, memory, disk, load, services and sites, `backup list` gives backups per site with size and time. If there is no such site, `backup list` answers `{"error":"no_site"}` with code 1.

## Where to report

By email:

```
luckybx notify email admin@example.com
```

To Telegram. A bot is created by @BotFather, the chat number can be found with @userinfobot:

```
luckybx notify telegram BOT_TOKEN CHAT_NUMBER
```

Test:

```
luckybx notify test
```

Stop reporting:

```
luckybx notify off
```

A message arrives when a problem appears and when it goes away. On Mondays a weekly summary arrives, even if everything is fine. That way you can see notifications work.

## Nightly cleanup

Every night the server:

- deletes old sessions and temporary files;
- keeps the three latest dumps made before a database fix and before a Bitrix update;
- on Sundays tidies up tables that have grown large;
- once every 28 days checks and optimizes all tables;
- finds out whether there are Bitrix updates. It does not install them by itself.

Run it now:

```
luckybx maint run
```
