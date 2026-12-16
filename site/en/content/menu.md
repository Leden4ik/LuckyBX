# Menu

```
luckybx
```

The top shows how the server is doing: memory, disk, services, sites and recent problems. Below are the items. Pick one by its number, 0 goes back.

![Main menu](img/menu-main.png)

## Menu at login

The menu opens by itself when you log in to the server over SSH as root. Item 0 exits to the normal console. The menu does not affect file copying or commands over ssh.

To turn it off:

```
luckybx server login-menu off
```

## Language

The program speaks English and Russian. The installer asks for the language before the first question. It can be changed at any time: the language item of the main menu or the command

```
luckybx lang en
luckybx lang ru
```

Everything changes: menus, commands, notifications. Messages from Bitrix itself stay in its language.

![Language choice](img/menu-lang.png)

## Server status

```
luckybx status
luckybx check
```

The first command shows services, program versions and sites. The second lists what is wrong right now and what to do about it.

![luckybx status](img/status.png)

## Working without questions

The `--yes` key answers "yes" to all questions. It is for scripts:

```
luckybx --yes server update
```

> [!warn]
> With the `--yes` key, commands that delete or disable something do not ask either.

Without a terminal and without `--yes` every question gets «no»: the command does nothing and says that `--yes` is needed. This way a script never agrees to something by accident.

The exit code is the same for all commands: 0 done, 1 error, 2 cancelled (a question was answered «no»).
