#!/bin/bash
# Обновление самого LuckyBX: проверить, поставить, вернуть прошлую версию.
# Ставятся только подписанные выпуски. Открытый ключ берётся из уже стоящей версии (assets/release-signers),
# поэтому подменить его вместе с архивом нельзя. Настройки в /etc/luckybx и сайты обновление не трогает.
# Для проверок адреса можно сменить: LBX_REPO (владелец/репозиторий), LBX_API, LBX_DL.

: "${LBX_REPO:=Leden4ik/LuckyBX}"
: "${LBX_API:=https://api.github.com}"
: "${LBX_DL:=https://github.com}"
SU_ID="luckybx-release"
SU_SIGNERS="$LBX_CODE/assets/release-signers"
SU_PREV="$LBX_OPT.prev"
SU_ERR=""

su_version_of() { grep -m1 -oP '^LBX_VERSION="\K[0-9.]+' "$1/lib/core.sh" 2>/dev/null; }
su_newer() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$2" ]]; }   # $2 новее $1

# su_latest: номер последнего выпуска -> SU_LATEST
su_latest() {
	local json
	SU_LATEST=""
	# ответ сначала целиком в переменную: curl | grep под pipefail падает, когда grep выходит раньше
	json=$(curl -fsSL --max-time 30 "$LBX_API/repos/$LBX_REPO/releases/latest" 2>/dev/null) || return 1
	SU_LATEST=$(grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"v[0-9]+\.[0-9]+\.[0-9]+"' <<<"$json" | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
	[[ -n "$SU_LATEST" ]]
}

# su_verify КАТАЛОГ ИМЯ_АРХИВА: подпись SHA256SUMS и сумма архива, причина отказа в SU_ERR
su_verify() {
	local d="$1" name="$2" want got
	[[ -s "$SU_SIGNERS" ]] || { SU_ERR="нет открытого ключа выпусков ($SU_SIGNERS)"; return 1; }
	command -v ssh-keygen >/dev/null || { SU_ERR="нет команды ssh-keygen"; return 1; }
	ssh-keygen -Y verify -f "$SU_SIGNERS" -I "$SU_ID" -n "$SU_ID" -s "$d/SHA256SUMS.sig" <"$d/SHA256SUMS" >/dev/null 2>&1 \
		|| { SU_ERR="подпись не сходится"; return 1; }
	want=$(awk -v n="$name" '$2 == n || $2 == "*" n { print $1; exit }' "$d/SHA256SUMS")
	got=$(sha256sum "$d/$name" 2>/dev/null | awk '{print $1}')
	[[ -n "$want" && "$want" == "$got" ]] || { SU_ERR="контрольная сумма архива не совпадает"; return 1; }
}

# su_check_code КАТАЛОГ ВЕРСИЯ: в архиве то, что обещано, и оно хотя бы читается
su_check_code() {
	local d="$1" f
	[[ "$(su_version_of "$d")" == "$2" ]] || { SU_ERR="внутри версия «$(su_version_of "$d")», а не $2"; return 1; }
	[[ -d "$d/templates" && -s "$d/tools/bxtool.php" && -s "$d/assets/release-signers" ]] || { SU_ERR="в архиве не хватает файлов"; return 1; }
	for f in "$d/luckybx" "$d/install.sh" "$d"/lib/*.sh "$d"/lang/en/{luckybx,install.sh} "$d"/lang/en/lib/*.sh; do
		[[ -f "$f" ]] || continue   # в старых выпусках английских файлов нет
		bash -n "$f" 2>/dev/null || { SU_ERR="файл ${f#"$d"/} с ошибкой"; return 1; }
	done
}

# сайты, которые отвечают нормально: до и после обновления список не должен сократиться
su_sites_ok() {
	local d
	# по https: на http у сайта с перенаправлением всегда 301, даже если сам сайт сломан
	for d in $(site_list); do
		[[ "$(curl -sk -o /dev/null -m 20 -w '%{http_code}' --resolve "$d:443:127.0.0.1" "https://$d/" 2>/dev/null)" =~ ^[23] ]] && echo "$d"
	done
	return 0
}

# su_apply: код уже на месте, применить его к серверу (конфиги nginx и пулы PHP из новых шаблонов, службы)
su_apply() {
	local before="$1" lost
	LBX_FORCE=1 NO_COLOR=1 "$LBX_OPT/install.sh" --only cli --unattended >>"$LBX_LOG" 2>&1 </dev/null \
		|| { SU_ERR="новая версия не применилась, подробности в $LBX_LOG"; return 1; }
	nginx -t >>"$LBX_LOG" 2>&1 || { SU_ERR="nginx не принял новые настройки, подробности в $LBX_LOG"; return 1; }
	sleep 3
	lost=$(comm -23 <(sort <<<"$before") <(su_sites_ok | sort) | grep . | paste -sd ' ')
	[[ -z "$lost" ]] || { SU_ERR="после обновления перестали отвечать: $lost"; return 1; }
}

# su_install КАТАЛОГ: поставить код из каталога. Если он не применился, прошлый возвращается сам.
su_install() {
	local src="$1" before old="$LBX_OPT.old" new="$LBX_OPT.new" err
	before=$(su_sites_ok)
	rm -rf "$new" "$old"
	cp -a "$src" "$new" && chown -R root:root "$new" && chmod -R u+rwX,go+rX,go-w "$new" && chmod 755 "$new/luckybx" "$new/install.sh" \
		|| { SU_ERR="не скопировался новый код"; rm -rf "$new"; return 1; }
	mv "$LBX_OPT" "$old" && mv "$new" "$LBX_OPT" || {
		[[ -d "$LBX_OPT" ]] || mv "$old" "$LBX_OPT"
		SU_ERR="не удалось заменить $LBX_OPT"; return 1
	}
	if su_apply "$before"; then
		rm -rf "$SU_PREV"; mv "$old" "$SU_PREV"
		return 0
	fi
	err="$SU_ERR"
	rm -rf "$LBX_OPT"; mv "$old" "$LBX_OPT"
	if su_apply "$before"; then SU_ERR="$err. Вернул прежнюю версию, всё работает как раньше"
	else SU_ERR="$err. Прежний код вернул, но и он применился с ошибкой: $SU_ERR"; fi
	return 1
}

# посреди обновления Битрикса или бэкапа код не меняем
su_busy() {
	local u
	u=$(systemctl list-units --plain --no-legend --state=active,activating 'luckybx-update-*' 'luckybx-search-*' luckybx-backup.service luckybx-maint.service 2>/dev/null | awk '{print $1; exit}')
	[[ -z "$u" ]] || { ui_error "Сейчас идёт другая работа LuckyBX ($u). Дождитесь конца и повторите."; return 0; }
	return 1
}

# luckybx self-update [check|rollback|X.Y.Z]
self_update() {
	local act="${1:-}" ver name tmp f
	[[ "$(readlink -f "$LBX_CODE")" == "$(readlink -f "$LBX_OPT")" ]] || { ui_error "Обновляется установленный LuckyBX: запустите команду luckybx self-update"; return 1; }
	exec 9>/run/luckybx-selfupdate.lock
	flock -n 9 || { ui_error "Обновление LuckyBX уже идёт"; return 1; }
	case "$act" in
		rollback) su_rollback; return ;;
		""|check) ;;
		*) [[ "$act" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { ui_error "Нужно: luckybx self-update [check|rollback|0.1.0]"; return 1; }; ver="$act" ;;
	esac
	if [[ -z "${ver:-}" ]]; then
		su_latest || { ui_error "Не удалось узнать последний выпуск: нет связи с GitHub или выпусков ещё нет"; return 1; }
		if ! su_newer "$LBX_VERSION" "$SU_LATEST"; then ui_success "Стоит последняя версия: $LBX_VERSION"; return 0; fi
		if [[ "$act" == check ]]; then ui_info "Есть новая версия: $SU_LATEST (стоит $LBX_VERSION). Поставить: luckybx self-update"; return 0; fi
		ver="$SU_LATEST"
	fi
	su_busy && return 1
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Обновить LuckyBX $LBX_VERSION → $ver? Сайты продолжат работать." y || { ui_cancel; return; }
	name="luckybx-$ver.tar.gz"; tmp=$(mktemp -d)
	ui_step "Скачиваю LuckyBX $ver"
	for f in "$name" SHA256SUMS SHA256SUMS.sig; do
		curl -fsSL --max-time 300 -o "$tmp/$f" "$LBX_DL/$LBX_REPO/releases/download/v$ver/$f" 2>/dev/null \
			|| { ui_error "Не скачался файл $f выпуска $ver. Ничего не изменено."; rm -rf "$tmp"; return 1; }
	done
	if ! su_verify "$tmp" "$name"; then ui_error "Выпуск $ver не прошёл проверку: $SU_ERR. Ничего не изменено."; rm -rf "$tmp"; return 1; fi
	ui_success "Подпись и контрольная сумма в порядке"
	if ! tar xzf "$tmp/$name" -C "$tmp" --no-same-owner --no-same-permissions 2>>"$LBX_LOG" || ! su_check_code "$tmp/luckybx-$ver" "$ver"; then
		ui_error "Архив выпуска $ver не годится: ${SU_ERR:-не распаковался}. Ничего не изменено."; rm -rf "$tmp"; return 1
	fi
	ui_step "Ставлю и применяю"
	if su_install "$tmp/luckybx-$ver"; then
		rm -rf "$tmp"
		event luckybx.update "" ok "LuckyBX обновлён: $LBX_VERSION -> $ver"
		ui_success "LuckyBX обновлён до $ver. Вернуть $LBX_VERSION: luckybx self-update rollback"
		return 0
	fi
	rm -rf "$tmp"
	event luckybx.update "" fail "LuckyBX не обновлён до $ver: $SU_ERR"
	ui_error "Обновить не получилось: $SU_ERR"
	return 1
}

su_rollback() {
	local ver tmp
	ver=$(su_version_of "$SU_PREV")
	[[ -n "$ver" ]] || { ui_error "Прошлой версии нет: LuckyBX ещё не обновлялся"; return 1; }
	su_busy && return 1
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Вернуть LuckyBX $ver (сейчас $LBX_VERSION)?" y || { ui_cancel; return; }
	tmp=$(mktemp -d)
	cp -a "$SU_PREV" "$tmp/code" || { ui_error "Прошлая версия не читается"; rm -rf "$tmp"; return 1; }
	ui_step "Возвращаю LuckyBX $ver"
	if su_install "$tmp/code"; then
		rm -rf "$tmp"
		event luckybx.rollback "" ok "LuckyBX возвращён: $LBX_VERSION -> $ver"
		ui_success "Снова LuckyBX $ver"
		return 0
	fi
	rm -rf "$tmp"
	ui_error "Вернуть не получилось: $SU_ERR"
	return 1
}
