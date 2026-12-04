#!/bin/bash
# Установка LuckyBX одной командой:
#
#   curl -fsSL https://raw.githubusercontent.com/Leden4ik/LuckyBX/main/get.sh | sudo bash
#
# Скачивает последний выпуск, проверяет подпись и контрольную сумму и запускает установщик.
# Если подпись не сходится, ничего не ставится. Другая версия: LBX_GET_VERSION=0.1.0.
# Язык без вопроса: LBX_LANG=en или LBX_LANG=ru.
# Ключи установщика передаются так: ... | sudo bash -s -- --unattended --site shop.example.ru --distro business
set -euo pipefail

REPO="${LBX_REPO:-Leden4ik/LuckyBX}"
API="${LBX_API:-https://api.github.com}"
DL="${LBX_DL:-https://github.com}"
DEST="${LBX_GET_DIR:-/root}"
# Открытый ключ выпусков, тот же, что в assets/release-signers
SIGNERS='luckybx-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHb8ltFY6rP/BuwX3Ksp2hbWtgzTytC/AWF/r5rsignd'

# say РУССКИЙ АНГЛИЙСКИЙ: печатает на выбранном языке
say() { if [[ "${LBX_LANG:-ru}" == en ]]; then echo "LuckyBX${2}"; else echo "LuckyBX${1}"; fi; }
die() { say ": $1" ": $2" >&2; exit 1; }

# язык спрашиваем, если он не задан, вопросы вообще будут и есть терминал
ask_lang() {
	local a
	[[ -z "${LBX_LANG:-}" ]] || return 0
	for a in "$@"; do case "$a" in --unattended|--only|--from|--list|-h|--help) return 0 ;; esac; done
	[[ ! -x /opt/luckybx/luckybx ]] || return 0
	[[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null || return 0
	printf '\n  1) Русский\n  2) English\n\nЯзык / Language [1]: ' >/dev/tty
	read -r a </dev/tty || a=""
	case "$a" in 2|[eE]*) LBX_LANG=en ;; *) LBX_LANG=ru ;; esac
	export LBX_LANG
}

# весь скрипт в функции: если загрузка оборвётся на середине, половина команд не выполнится
main() {
	local ver json name tmp f want got dir c need=()
	ask_lang "$@"
	[[ $EUID -eq 0 ]] || die "нужны права root: curl -fsSL ... | sudo bash" "root access is required: curl -fsSL ... | sudo bash"
	[[ -n "$SIGNERS" ]] || die "в этой копии get.sh нет ключа выпусков, возьмите её из репозитория" "this copy of get.sh has no release key, take it from the repository"
	if [[ -x /opt/luckybx/luckybx && "${LBX_GET_FORCE:-}" != y ]]; then
		die "на этом сервере LuckyBX уже стоит. Обновить его: luckybx self-update" "LuckyBX is already installed here. To update it: luckybx self-update"
	fi

	# на минимальных образах нет tar (Alma, Rocky). Ставим только недостающее: на EL9 и EL10 вместо curl
	# бывает curl-minimal, и пакет curl с ним конфликтует
	for c in curl tar gzip sha256sum ssh-keygen; do
		command -v "$c" >/dev/null 2>&1 && continue
		case "$c" in
			sha256sum) need+=(coreutils) ;;
			ssh-keygen) if command -v dnf >/dev/null 2>&1; then need+=(openssh); else need+=(openssh-client); fi ;;
			*) need+=("$c") ;;
		esac
	done
	if ((${#need[@]})); then
		say ": ставлю недостающее: ${need[*]}" ": installing what is missing: ${need[*]}"
		if command -v dnf >/dev/null 2>&1; then
			dnf -y -q install "${need[@]}" >/dev/null || die "не поставились пакеты: ${need[*]}" "packages were not installed: ${need[*]}"
		elif command -v apt-get >/dev/null 2>&1; then
			apt-get update -q >/dev/null 2>&1 || true
			DEBIAN_FRONTEND=noninteractive apt-get install -y -q -o DPkg::Lock::Timeout=600 "${need[@]}" >/dev/null 				|| die "не поставились пакеты: ${need[*]}" "packages were not installed: ${need[*]}"
		else
			die "поставьте сами: ${need[*]}" "install these yourself: ${need[*]}"
		fi
	fi

	ver="${LBX_GET_VERSION:-}"
	if [[ -z "$ver" ]]; then
		# ответ сначала целиком в переменную: curl | grep под pipefail падает, когда grep выходит раньше
		json=$(curl -fsSL --max-time 30 "$API/repos/$REPO/releases/latest") || die "не удалось узнать последний выпуск на GitHub" "could not find the latest release on GitHub"
		ver=$(grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9.]+"' <<<"$json" | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' || true)
	fi
	[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "непонятная версия: $ver" "unclear version: $ver"
	name="luckybx-$ver.tar.gz"

	tmp=$(mktemp -d)
	# shellcheck disable=SC2064
	trap "rm -rf '$tmp'" EXIT
	say " $ver: загрузка" " $ver: downloading"
	for f in "$name" SHA256SUMS SHA256SUMS.sig; do
		curl -fsSL --max-time 300 -o "$tmp/$f" "$DL/$REPO/releases/download/v$ver/$f" || die "не скачался файл $f" "file $f did not download"
	done
	echo "$SIGNERS" >"$tmp/signers"
	ssh-keygen -Y verify -f "$tmp/signers" -I luckybx-release -n luckybx-release -s "$tmp/SHA256SUMS.sig" <"$tmp/SHA256SUMS" >/dev/null 2>&1 \
		|| die "подпись выпуска не сходится, ставить не буду" "the release signature does not match, not installing"
	want=$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1; exit }' "$tmp/SHA256SUMS")
	got=$(sha256sum "$tmp/$name" | awk '{print $1}')
	[[ -n "$want" && "$want" == "$got" ]] || die "контрольная сумма архива не совпадает, ставить не буду" "the archive checksum does not match, not installing"
	say " $ver: подпись и контрольная сумма в порядке" " $ver: signature and checksum are right"

	dir="$DEST/luckybx-$ver"
	[[ ! -e "$dir" ]] || mv "$dir" "$dir.old-$(date +%Y%m%d-%H%M%S)"
	tar xzf "$tmp/$name" -C "$DEST" --no-same-owner --no-same-permissions
	[[ -x "$dir/install.sh" ]] || die "в архиве нет install.sh" "there is no install.sh in the archive"
	say " $ver: распакован в $dir" " $ver: unpacked to $dir"
	rm -rf "$tmp"; trap - EXIT
	cd "$dir"
	# без вопросов терминал не нужен; с вопросами stdin занят этим скриптом, поэтому ввод берём из терминала
	for c in "$@"; do [[ "$c" == --unattended ]] && exec ./install.sh "$@" </dev/null; done
	if [[ -r /dev/tty ]] && { : </dev/tty; } 2>/dev/null; then exec ./install.sh "$@" </dev/tty; fi
	say ": терминала нет, установщик не запущен. Запустите сами: cd $dir && ./install.sh" ": there is no terminal, the installer is not started. Start it yourself: cd $dir && ./install.sh"
}

main "$@"
