#!/bin/bash
# Необязательные расширения PHP: включить и выключить для одной версии PHP.
# Обязательные для Битрикса (gd, mbstring, opcache, zip и др.) ставит этап PHP, здесь их нет.

PHPEXTS=(imagick xdebug ssh2 xhprof phar)
declare -A PHPEXT_TITLE=(
	[imagick]="ImageMagick: обработка картинок, которую не умеет GD"
	[xdebug]="отладка и профилирование кода (на рабочем сайте замедляет PHP)"
	[ssh2]="работа с SSH и SFTP из PHP"
	[xhprof]="профилировщик производительности"
	[phar]="архивы PHAR (нужны composer.phar и части сторонних библиотек; сканер Битрикса просит выключить)"
)

phpext_pkg() { # пакет расширения для версии PHP
	local v="$1" e="$2" id
	# phar входит в сам PHP, отдельного пакета нет
	if [[ $OS_FAMILY == deb ]]; then [[ $e == phar ]] && echo "php$v-common" || echo "php$v-$e"; return; fi
	id=$(php_id "$v")
	case "$e" in
		phar)    echo "php$id-php-cli" ;;
		imagick) echo "php$id-php-pecl-imagick-im7" ;;
		xdebug)  echo "php$id-php-pecl-xdebug3" ;;
		*)       echo "php$id-php-pecl-$e" ;;
	esac
}

# ini-файлы расширения в каталогах конфигурации этой версии PHP
phpext_inis() {
	local v="$1" e="$2" d
	if [[ $OS_FAMILY == deb ]]; then
		echo "/etc/php/$v/mods-available/$e.ini"
	else
		d="/etc/opt/remi/php$(php_id "$v")/php.d"
		ls "$d"/*-"$e".ini "$d"/*-"$e".ini.off 2>/dev/null
	fi
}

phpext_state() { # y, если расширение загружено
	# вывод забираем целиком: «php -m | grep -q» под pipefail ложно падает, grep закрывает трубу раньше
	local mods; mods=$("$(php_bin "$1")" -m 2>/dev/null)
	grep -qix "$2" <<<"$mods" && echo y || echo n
}

phpext_set() { # phpext_set ВЕРСИЯ РАСШИРЕНИЕ y|n
	local v="$1" e="$2" want="$3" f
	php_installed "$v" || { ui_error "PHP $v не установлен"; return 1; }
	[[ -n "${PHPEXT_TITLE[$e]:-}" ]] || { ui_error "Нет расширения «$e». Есть: ${PHPEXTS[*]}"; return 1; }
	[[ "$(phpext_state "$v" "$e")" == "$want" ]] && { ui_info "$e в PHP $v уже $([[ $want == y ]] && echo включено || echo выключено)"; return 0; }
	if [[ $want == y ]]; then
		ui_step "Ставлю $e для PHP $v"
		pkg_install "$(phpext_pkg "$v" "$e")" >>"$LBX_LOG" 2>&1 || { ui_error "Пакет $(phpext_pkg "$v" "$e") не поставился, подробности в $LBX_LOG"; return 1; }
		if [[ $OS_FAMILY == deb ]]; then
			phpenmod -v "$v" "$e"
		else
			for f in $(phpext_inis "$v" "$e"); do
				[[ $f == *.off ]] && { mv -f "$f" "${f%.off}"; f="${f%.off}"; }
				sed -i -E 's/^;lbx-off;//' "$f"
			done
		fi
	else
		# пакет не удаляем: включить обратно можно без загрузки
		if [[ $OS_FAMILY == deb ]]; then
			phpdismod -v "$v" "$e"
		else
			# строку загрузки закомментируем, а файл оставляем: удалённый или переименованный ini
			# обновление пакета (rpm, %config) положит заново, и расширение молча включится
			for f in $(phpext_inis "$v" "$e"); do
				[[ $f == *.ini ]] && sed -i -E 's/^((zend_)?extension[[:space:]]*=)/;lbx-off;\1/' "$f"
			done
		fi
	fi
	systemctl reload-or-restart "$(php_service "$v")"
	if [[ "$(phpext_state "$v" "$e")" != "$want" ]]; then ui_error "Состояние $e не изменилось, подробности в $LBX_LOG"; return 1; fi
	event php.extension "" ok "PHP $v: расширение $e = $want"
	ui_success "PHP $v: $e $([[ $want == y ]] && echo включено || echo выключено)"
	[[ $want == y && $e == xdebug ]] && ui_warn "xdebug заметно замедляет PHP. На рабочем сайте выключите его после отладки."
	return 0
}

# phpext_secure_defaults ВЕРСИЯ: при установке PHP выключаем phar (сканер безопасности Битрикса), если в
# файле ответов нет LBX_PHAR=y. Сам Битрикс phar не использует, обновления и Marketplace без него работают.
phpext_secure_defaults() {
	[[ "$(conf_get LBX_PHAR n)" == y ]] && return 0
	[[ "$(phpext_state "$1" phar)" == y ]] || return 0
	phpext_set "$1" phar n >/dev/null
}

phpext_list() {
	local v="$1" e
	php_installed "$v" || { ui_error "PHP $v не установлен"; return 1; }
	echo "  PHP $v"
	for e in "${PHPEXTS[@]}"; do
		printf '    %-8s %-5s %s\n' "$e" "$([[ "$(phpext_state "$v" "$e")" == y ]] && echo вкл || echo выкл)" "${PHPEXT_TITLE[$e]}"
	done
}
