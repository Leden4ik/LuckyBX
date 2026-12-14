# Network: DNS and IPv6

## DNS resolvers

At many hosters the DNS resolvers in `/etc/resolv.conf` answer only now and then, or refuse outright. Then packages and Bitrix updates do not download, and Let's Encrypt cannot check the domain.

During the install LuckyBX checks every resolver. Working ones stay, broken ones are replaced with 1.1.1.1, 8.8.8.8 or 9.9.9.10. Yandex 77.88.8.8 is used only if fewer than three of them answer. If there is only one resolver, a second one is added. If some resolver does not answer, the wizard asks what to do with it.

See which ones answer:

```
luckybx server dns
```

Replace broken ones, set your own or stop touching them:

```
luckybx server dns auto
luckybx server dns 1.1.1.1 77.88.8.8
luckybx server dns keep
```

The system reads only the first three resolvers, so there is no point in setting more. LuckyBX writes them where they will not be overwritten: to `/etc/resolv.conf`, to the systemd-resolved settings on Ubuntu or to the NetworkManager connection on AlmaLinux and Rocky. The old file is saved in `/var/backups/luckybx`. If names do not resolve with the new resolvers, the previous ones come back by themselves.

The server check every 15 minutes reports when a resolver stops answering.

## IPv6

Sometimes the server has an IPv6 address, but IPv6 at the hoster works badly. Then apt, composer and mail wait a long time for an IPv6 answer before trying IPv4.

Modes:

- `auto` (default): if outgoing IPv6 does not work, the server goes out over IPv4 first. Nothing is turned off.
- `prefer4`: always IPv4 first, IPv6 stays on.
- `off`: IPv6 is off on the network interfaces, no reboot needed. `::1` on loopback stays, Redis and other services need it.
- `kernel`: IPv6 is off in the kernel completely. Needs a reboot. LuckyBX comments out the `listen [::]` lines in nginx by itself, otherwise nginx would not start.

```
luckybx server ipv6
luckybx server ipv6 prefer4
luckybx server ipv6 off
luckybx server ipv6 kernel
luckybx server reboot
```

The same is in the "Server" menu. The install wizard asks about IPv6 only if the server has a public IPv6 address.

Put everything back:

```
luckybx server ipv6 auto
```

After leaving `kernel` one more reboot is needed. The `listen [::]` lines come back by themselves right after it.

In containers (OpenVZ, LXC) the hoster controls the kernel, so `kernel` is not available there, use `off`.

## In the answers file

```
LBX_DNS="auto"
LBX_IPV6="auto"
```

`LBX_DNS`: `auto`, `keep` or addresses separated by spaces. `LBX_IPV6`: `auto`, `prefer4`, `off` or `kernel`.
