# Questions and answers

## Let's Encrypt is not issued

Check in this order:

1. The domain and all its names point to this server. The DNS record may not have updated yet.
2. Port 80 is open, at the hosting provider too.
3. If there is protection like Cloudflare in front of the server, turn it off while issuing.

## Why the System check says there is no Bitrix web environment

Bitrix24 looks for a BitrixVM marker and does not find it. This is the only error that remains, and it does not affect how the site works.

## The System check complains about sockets

The certificate is self-signed, and the check is opened over https. [Issue](cert.md) a real certificate, and the error goes away.

## I got blocked

Log in to the server from another address or through the hosting provider's console and remove the block:

```
luckybx protect unban YOUR_ADDRESS
```

## Cannot get into the Bitrix admin area

If the password is forgotten:

```
luckybx site admin-password shop.example.com
```

If the page says access is denied, check the address list:

```
luckybx site admin-ip shop.example.com
```

## Letters do not arrive

Send a test letter with the command from the [Site mail](mail.md) page. If it says everything was sent, look in spam and check the SPF and DKIM records of the domain.

## Search finds nothing

Rebuild the index as described on the [Search](search.md#if-search-does-not-find-something) page.

## Not enough memory

OpenSearch takes the most memory, about 800 MB. The built-in search needs no separate memory:

```
luckybx site search shop.example.com bitrix
luckybx comp search off
```

## Can it be installed next to other programs

No. The installer overwrites nginx, PHP and database settings. A clean server is needed.

## Does it work on Oracle Linux

The installer accepts Oracle Linux 9 and 10 and warns that installation on them has not been tested.

## Where are the Bitrix administrator login and password

You make them up in the Bitrix wizard, LuckyBX does not store them. If you forgot, set a new password with the command from the section above.

## How to change the program language

With the language item of the main menu or the `luckybx lang ru` command (back with `luckybx lang en`).

## Where is Memcached

There is none, Redis is used instead. Why, and what to do if you need Memcached specifically, is on the [Cache](cache.md#your-own-storage) page.

## How is this different from BitrixVM

The table of differences is on the [How it differs from BitrixVM](compare.md) page. What BitrixVM does not have is collected on the [Why another script](why.md) page.

## Where to see an error

`luckybx check` names the problem. Common errors are covered on the [If a site does not open](problems.md) page. Details are in the logs, they are listed on the [Where things are](files.md#logs) page.
