# Server components

Components can be turned on and off at any time. A component that is off stays on disk, so it comes back on quickly.

```
luckybx comp
luckybx comp search on
luckybx comp search off
```

![Components menu](img/menu-components.png)

## Which ones there are

- `push`: chats, notifications and counters in real time. A portal needs it. More on the [Push server](push.md) page.
- `cache`: Redis for site cache.
- `search`: the OpenSearch search server, needs 4 GB of memory or more. More on the [Search](search.md) page.
- `sphinx`: Sphinx search, a separate program that works on a server with 2 GB of memory. Also on the [Search](search.md) page.
- `apache`: Apache for sites that need .htaccess.
- `mail`: sending letters from the server.
- `firewall`: only SSH, 80 and 443 are open to the outside.
- `protect`: blocks those who guess passwords.
- `autotune`: at server boot adjusts the settings to the memory and the processor.
- `monitor`: server check every 15 minutes and nightly cleanup.

If `push`, `cache`, `search` or `sphinx` is turned off, the sites stop using it by themselves first.

Apache is not turned off while at least one site needs it.
