# Site options

Options are also in the site menu: `luckybx`, then "Sites" and the site you need.

![Site menu](img/menu-site.png)

See all options:

```
luckybx site option shop.example.com
```

Turn one on or off:

```
luckybx site option shop.example.com http3 off
```

## Which ones there are

- `https_redirect`: send visitors from http to https. Needs a real [certificate](cert.md).
- `http3`: HTTP/3, goes over UDP on port 443. On from the start.
- `cron`: Bitrix background jobs and letters are run by cron. Turned on by `site finish`.
- `composite_nginx`: ready pages of a composite site are served by nginx without PHP. The composite itself is turned on in the Bitrix admin area.
- `search`: search through OpenSearch, more on the [Search](search.md) page.
- `login_limit`: no more than 10 login attempts a minute from one address. On from the start.
- `apache`: PHP runs through Apache, .htaccess is read.
- `url_fopen`: PHP can read files by URL. Bitrix does not need it, the security scanner advises keeping it off.

## When you need Apache

Bitrix does not need Apache. Apache reads rules from .htaccess, nginx does not. The option installs Apache itself if it is not there yet:

```
luckybx site option shop.example.com apache on
```

## Your own nginx rules

There is a separate file for them, see [Your own nginx rules](nginx.md).
