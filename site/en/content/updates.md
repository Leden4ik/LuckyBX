# Updates

## Bitrix

```
luckybx site update shop.example.com check
luckybx site update shop.example.com
luckybx site update shop.example.com status
```

The first command shows what is out. The second installs updates in the background: the SSH window can be closed. A database dump is made first. The third shows how it is going.

Try a risky update on a [copy of the site](clone.md) first.

While an update is running, `site finish` does not start, so as not to get in its way.

## Server programs

```
luckybx server update
```

nginx, PHP, the database and the other packages are updated. If a reboot is needed after that, pick a convenient time for it.

## LuckyBX itself

```
luckybx self-update check
luckybx self-update
```

Only signed releases are installed. If the signature does not match, nothing changes. If after an update even one site stops opening, the previous version comes back by itself. The update does not touch site files.

Go back to the previous version yourself:

```
luckybx self-update rollback
```
