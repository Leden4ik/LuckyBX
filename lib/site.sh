#!/bin/bash
# Сайты. У всех одна раскладка: /home/bitrix/sites/<домен>/{www,logs,tmp,bxtmp,backup}.
# Данные сайта (версия PHP, база, пароль) лежат в /etc/luckybx/sites/<домен>.conf.

site_valid_domain() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; }
site_id()    { local s="${1//[^a-z0-9]/_}"; echo "${s:0:40}"; }
site_conf()  { echo "$LBX_SITES/$1.conf"; }
site_base()  { echo "$BX_SITES_DIR/$1"; }
site_exists() { [[ -f "$(site_conf "$1")" ]]; }
site_list()  { local f; for f in "$LBX_SITES"/*.conf; do [[ -f "$f" ]] && basename "$f" .conf; done; }
site_get()   { conf_get "$2" "${3:-}" "$(site_conf "$1")"; }
site_link()  { site_get "$1" LINK; }              # у связанного сайта: домен основного
site_links_of() { local x; for x in $(site_list); do [[ "$(site_link "$x")" == "$1" ]] && echo "$x"; done; return 0; }

# имя базы и пользователя: до 32 символов, при совпадении добавляется номер
site_db_name() {
	local base n=1 name
	base=$(site_id "$1"); base="${base:0:28}"; name="$base"
	while db_cli -N -e "SHOW DATABASES LIKE '$name'" 2>/dev/null | grep -q .; do n=$((n + 1)); name="${base}_$n"; done
	echo "$name"
}

# дистрибутивы вендора: в репозиторий не кладём, качаем при создании сайта
site_distro_url() {
	case "$1" in
		start|standard|small_business|business) echo "https://www.1c-bitrix.ru/download/$1_encode.tar.gz" ;;
		bitrix24) echo "https://www.1c-bitrix.ru/download/portal/bitrix24_encode.tar.gz" ;;
		setup)    echo "https://www.1c-bitrix.ru/download/scripts/bitrixsetup.php" ;;
		restore)  echo "https://www.1c-bitrix.ru/download/scripts/restore.php" ;;
		*) return 1 ;;
	esac
}

# собрать конфиг nginx сайта из шаблонов
site_render_nginx() {
	local d="$1" id base sock up loc push="" custom names a http listen
	id=$(site_id "$d"); base=$(site_base "$d"); up="bxphp_$id"
	sock="$LBX_RUN/site-$id.sock"
	custom="/etc/nginx/luckybx/$d.custom.conf"
	install -d -m 755 /etc/nginx/luckybx
	[[ -f "$custom" ]] || echo "# свои правила nginx для $d (внутри server). Файл не перезаписывается." >"$custom"
	# push по факту: стоит общий конфиг push в nginx. Ключ LBX_PUSH при --unattended мог не записаться
	[[ "$(conf_get LBX_PUSH y)" == y && -f /etc/nginx/conf.d/01-luckybx-push.conf ]] && push=$(<"$LBX_TPL/nginx-locations-push.conf")
	local comp=""
	if [[ "$(site_get "$d" COMPOSITE_NGINX y)" == y ]]; then
		comp=$'    # есть готовая страница в композитном кеше — проверяем, включён ли композит\n    if (-f $document_root$bx_comp_try) { rewrite ^ /.bxcomp-check last; }'
	fi
	# PHP напрямую в PHP-FPM или через Apache (опция сайта apache)
	local php_part="$LBX_TPL/nginx-php-fpm.conf"
	[[ "$(site_get "$d" APACHE n)" == y ]] && php_part="$LBX_TPL/nginx-php-apache.conf"
	# HTTP/3: браузер узнаёт о нём из заголовка Alt-Svc и со следующего запроса идёт по UDP.
	# add_header не наследуется в location со своими add_header, поэтому композиту отдельно.
	local altsvc="" hdr
	[[ "$(site_get "$d" HTTP3 y)" == y ]] && altsvc="add_header Alt-Svc 'h3=\":443\"; ma=86400' always;"
	# заголовки, которых ждёт сканер безопасности Битрикса: запрет угадывания типа файла всегда,
	# HSTS только с перенаправлением на https (с ним сайт уже точно на настоящем сертификате)
	hdr="add_header X-Content-Type-Options nosniff always;"
	[[ "$(site_get "$d" HTTPS_REDIRECT n)" == y ]] && hdr+=" add_header Strict-Transport-Security \"max-age=31536000\" always;"
	[[ -n "$altsvc" ]] && hdr+=" $altsvc"
	# временные файлы Битрикса лежат вне сайта (BX_TEMPORARY_FILES_DIRECTORY), у связанного сайта — у основного
	local bxtmp; bxtmp=$(site_bxtmp "$(site_link "$d" | grep . || echo "$d")")
	loc=$(tpl_render "$LBX_TPL/nginx-locations.conf" "PHP_HANDLING=$(<"$php_part")" "UPSTREAM=$up" "PUSH_LOCATIONS=$push" "COMPOSITE=$comp" \
		"HEADERS=$hdr" "BXTMP=$bxtmp" | sed 's/^\(.\)/    \1/')
	names="$d"; for a in $(site_get "$d" ALIASES); do names+=" $a"; done
	# перенаправление на https: отдельный server на 80 с одной лишь проверкой Let's Encrypt
	if [[ "$(site_get "$d" HTTPS_REDIRECT n)" == y ]]; then
		http=$(tpl_render "$LBX_TPL/nginx-http-redirect.conf" "NAMES=$names" "LISTEN80=$(net_listen 80)")
		listen=$(net_listen "443 ssl")
	else
		http=""
		listen="$(net_listen 80)"$'\n'"$(net_listen "443 ssl")"
	fi
	[[ -n "$altsvc" ]] && listen+=$'\n'"$(net_listen "443 quic")"
	# защита: ограничение отправки формы входа и доступ к админке по списку адресов
	local hx="" sx="" ips ip
	sx+="    $hdr"$'\n'
	[[ "$(site_get "$d" LOGIN_LIMIT y)" == y ]] && sx+=$'    limit_req zone=bxlogin burst=5 nodelay;\n'
	ips=$(site_get "$d" ADMIN_IPS)
	if [[ -n "$ips" ]]; then
		hx+="geo \$bx_adm_ok_$id {"$'\n'"    default 0;"$'\n'
		for ip in $(site_admin_ips_all "$d"); do hx+="    $ip 1;"$'\n'; done
		hx+="}"$'\n'"map \"\$bx_adm_ok_$id:\$uri\" \$bx_adm_deny_$id {"$'\n'"    default 0;"$'\n'"    \"~^0:/bitrix/admin/\" 1;"$'\n'"}"
		sx+="    if (\$bx_adm_deny_$id) { return 403; }"$'\n'
	fi
	tpl_render "$LBX_TPL/nginx-site.conf" "HTTP_SERVER=$http" "LISTEN=$listen" "LOCATIONS=$loc" "HTTP_EXTRA=$hx" "SERVER_EXTRA=${sx%$'\n'}" \
		"DOMAIN=$d" "NAMES=$names" "UPSTREAM=$up" "SOCK=$sock" \
		"CERT=$(site_get "$d" CERT)" "KEY=$(site_get "$d" CERT_KEY)" "WWW=$base/www" "CUSTOM=$custom" \
		>"/etc/nginx/conf.d/site-$d.conf"
}

# строки listen для IPv4 и, если он есть на сервере, IPv6: Let's Encrypt ходит и по AAAA-записи
net_listen() {
	echo "    listen $1;"
	if net_listen_v6_ok; then
		echo "    listen [::]:$1;"
	# IPv6 выключен в ядре: строку оставляем закомментированной той же меткой, что ставит
	# net_listens_off, иначе после возврата IPv6 у сайта, созданного в это время, его не будет
	elif [[ "$(conf_get LBX_IPV6 auto)" == kernel ]] || net_kernel_v6_off; then
		echo "    ${NET_OFF_MARK}listen [::]:$1;"
	fi
	return 0
}

# sites_rebuild_nginx: пересобрать конфиги всех сайтов разом и проверить один раз.
# Поштучно нельзя: пока один сайт уже новый, а другой старый, nginx может не принять общую конфигурацию.
sites_rebuild_nginx() {
	local d tmp f
	tmp=$(mktemp -d)
	for f in /etc/nginx/conf.d/site-*.conf; do [[ -f "$f" ]] && cp -p "$f" "$tmp/"; done
	for d in $(site_list); do site_render_nginx "$d"; done
	if nginx -t >>"$LBX_LOG" 2>&1; then
		systemctl reload nginx; rm -rf "$tmp"; return 0
	fi
	ui_error "nginx не принял пересобранные конфиги сайтов, возвращаю прежние (подробности в $LBX_LOG)"
	rm -f /etc/nginx/conf.d/site-*.conf
	cp -p "$tmp"/site-*.conf /etc/nginx/conf.d/ 2>/dev/null
	rm -rf "$tmp"
	nginx -t >>"$LBX_LOG" 2>&1 && systemctl reload nginx
	return 1
}

# site_apply_nginx ДОМЕН: пересобрать конфиг и применить; при ошибке вернуть прежний
site_apply_nginx() {
	local d="$1" f="/etc/nginx/conf.d/site-$1.conf" bak
	bak=$(mktemp); [[ -f "$f" ]] && cp -p "$f" "$bak"
	site_render_nginx "$d"
	if nginx -t >>"$LBX_LOG" 2>&1; then
		systemctl reload nginx; rm -f "$bak"; return 0
	fi
	ui_error "nginx не принял новый конфиг сайта $d, возвращаю прежний (подробности в $LBX_LOG)"
	if [[ -s "$bak" ]]; then mv -f "$bak" "$f"; else rm -f "$f" "$bak"; fi
	return 1
}

site_render_pool() {
	local d="$1" id php
	id=$(site_id "$d"); php=$(site_get "$d" PHP)
	tune_calc
	local mail=""
	# почта через внешний SMTP: у сайта свой msmtp со своим конфигом, иначе локальный postfix
	[[ "$(site_get "$d" MAIL_MODE local)" == smtp ]] && mail="php_admin_value[sendmail_path] = $(site_sendmail "$d")"
	# cookie сессии только по https, когда сайт весь на https (опция https_redirect): иначе по http вход сломается
	[[ "$(site_get "$d" HTTPS_REDIRECT n)" == y ]] && mail+=$'\n'"php_admin_flag[session.cookie_secure] = on"
	# чтение файлов по URL (file_get_contents("https://…")) выключено: ядро Битрикса ходит в сеть через HttpClient,
	# а сканер безопасности просит выключить. Стороннему коду, которому это нужно, есть опция сайта url_fopen
	[[ "$(site_get "$d" URL_FOPEN n)" == y ]] || mail+=$'\n'"php_admin_flag[allow_url_fopen] = off"
	tpl_render "$LBX_TPL/php-pool.conf" "DOMAIN=$d" "ID=$id" "USER=$BX_USER" "SOCK=$LBX_RUN/site-$id.sock" \
		"FPM_MAX=$(site_get "$d" FPM_MAX "$(conf_get LBX_FPM_MAX "$TUNE_FPM_MAX")")" "BASE=$(site_base "$d")" "MAIL=$mail" \
		>"$(php_pool_dir "$php")/site-$id.conf"
}

# site_add ДОМЕН [--php 8.4] [--distro business|bitrix24|start|standard|small_business|setup|restore|none] [--alias имя]... [--link ОСНОВНОЙ]
site_add() {
	local d="${1:-}" php distro=none aliases="" base id db pw f url link=""
	shift || true
	php=$(conf_get LBX_PHP 8.4)
	while (($#)); do
		case "$1" in
			--php) php="$2"; shift 2 ;;
			--distro) distro="$2"; shift 2 ;;
			--alias) aliases+="$2 "; shift 2 ;;
			--link) link="${2,,}"; shift 2 ;;
			*) ui_error "Неизвестный параметр: $1"; return 1 ;;
		esac
	done
	d="${d,,}"
	site_valid_domain "$d" || { ui_error "Домен «$d» не похож на доменное имя"; return 1; }
	site_exists "$d" && { ui_error "Сайт $d уже есть"; return 1; }
	if [[ -n "$link" ]]; then
		# многосайтовость на одном ядре: своя папка, а ядро, загрузки и local общие с основным сайтом
		site_exists "$link" || { ui_error "Основного сайта $link нет"; return 1; }
		[[ -z "$(site_link "$link")" ]] || { ui_error "$link сам связан с $(site_link "$link"). Укажите основной сайт."; return 1; }
		[[ -d "$(site_base "$link")/www/bitrix" ]] || { ui_error "На $link ещё нет Битрикса: сначала установите его"; return 1; }
		php=$(site_get "$link" PHP); distro=none
	fi
	php_installed "$php" || { ui_error "PHP $php не установлен. Поставить: luckybx php add $php"; return 1; }
	[[ $distro == none ]] || site_distro_url "$distro" >/dev/null || { ui_error "Неизвестный дистрибутив: $distro"; return 1; }

	base=$(site_base "$d"); id=$(site_id "$d"); f=$(site_conf "$d")
	ui_step "Сайт $d: каталоги"
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$base" "$base/logs" "$base/backup"
	install -d -o "$BX_USER" -g "$BX_USER" -m 755 "$base/www"
	install -d -o "$BX_USER" -g "$BX_USER" -m 700 "$base/tmp" "$base/tmp/sessions"
	# временные файлы Битрикса; nginx (он в группе bitrix) отдаёт их по /bx_tmp_download/
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$base/bxtmp"

	: >"$f"; chmod 600 "$f"
	conf_set PHP "$php" "$f"
	if [[ -n "$link" ]]; then
		local lw; lw="$(site_base "$link")/www"
		ui_step "Сайт $d: ссылки на ядро сайта $link"
		runuser -u "$BX_USER" -- ln -sfn "$lw/bitrix" "$base/www/bitrix"
		runuser -u "$BX_USER" -- ln -sfn "$lw/upload" "$base/www/upload"
		runuser -u "$BX_USER" -- ln -sfn "$lw/local" "$base/www/local"
		conf_set LINK "$link" "$f"
	else
		ui_step "Сайт $d: база данных"
		db=$(site_db_name "$d"); pw=$(gen_db_password)
		# сопоставление 0900: его же мастер Битрикса пропишет в соединение, даже на MariaDB
		db_cli -e "CREATE DATABASE \`$db\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
			CREATE USER '$db'@'localhost' IDENTIFIED BY '$pw';
			GRANT ALL ON \`$db\`.* TO '$db'@'localhost';" || {
			# имя базы подобрано свободным именно сейчас, так что убираем только своё
			db_cli -e "DROP DATABASE IF EXISTS \`$db\`; DROP USER IF EXISTS '$db'@'localhost';" 2>/dev/null
			ui_error "Не удалось создать базу $db"; rm -f "$f"; return 1
		}
		conf_set DB_NAME "$db" "$f"; conf_set DB_USER "$db" "$f"; conf_set DB_PASS "$pw" "$f"
		site_redis_flush "$d"
	fi
	conf_set ALIASES "${aliases% }" "$f"; conf_set CREATED "$(date +%F)" "$f"; conf_set CREATED_AT "$(date +%s)" "$f"

	ui_step "Сайт $d: сертификат"
	# временный самоподписанный; настоящий выпускается отдельной командой
	cert_make_selfsigned "$d" || { ui_error "Не удалось создать сертификат"; return 1; }
	cert_use "$d" selfsigned "$LBX_SSL/$d.crt" "$LBX_SSL/$d.key"

	ui_step "Сайт $d: PHP $php и nginx"
	site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$php")" || { ui_error "PHP-FPM не принял пул сайта"; return 1; }
	site_apply_nginx "$d" || return 1

	if [[ $distro != none ]]; then
		url=$(site_distro_url "$distro")
		ui_step "Сайт $d: скачиваю «$distro» с сайта 1С-Битрикс"
		if [[ $url == *.php ]]; then
			runuser -u "$BX_USER" -- curl -fsSL -o "$base/www/${url##*/}" "$url" || { ui_error "Не удалось скачать $url"; return 1; }
		else
			runuser -u "$BX_USER" -- curl -fsSL -o "$base/tmp/distro.tar.gz" "$url" \
				&& runuser -u "$BX_USER" -- tar xzf "$base/tmp/distro.tar.gz" -C "$base/www" \
				|| { ui_error "Не удалось скачать или распаковать $url"; return 1; }
			rm -f "$base/tmp/distro.tar.gz"
		fi
	fi
	conf_set DISTRO "$distro" "$f"
	# Битрикс обращается к себе по своему домену; пока DNS не настроен или смотрит на старый сервер, это не работает
	site_hosts_add "$d"
	event site.add "$d" ok "сайт $d создан: php $php, база ${db:-общая с $link}, дистрибутив $distro"
	ui_success "Сайт $d создан"
	site_info "$d"
	echo
	if [[ -n "$link" ]]; then
		ui_info "Дальше: в админке $link откройте «Настройки → Настройки продукта → Сайты» и добавьте сайт:"
		ui_info "  доменное имя $d, папка сайта $base/www (абсолютный путь к корню), свой шаблон."
		ui_info "Папка сайта пока пустая. Публичную часть создаст мастер решения: в админке $link «Marketplace → Установленные решения»,"
		ui_info "  или скопируйте туда свои файлы. Ядро, загрузки и local уже ведут на $link."
		ui_info "Агенты и почту выполняет cron сайта $link, у $d своего cron нет."
	else
		ui_info "Дальше: откройте http://$d/ и пройдите мастер установки Битрикса."
		ui_info "После мастера выполните: luckybx site finish $d"
	fi
}

site_info() {
	local d="$1" base
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	base=$(site_base "$d")
	ui_box_top "$d"
	ui_box_line "Каталог сайта:  $base/www"
	ui_box_line "Журнал PHP:     $base/logs"
	ui_box_line "Журналы nginx:  /var/log/nginx/$d-*.log"
	ui_box_line "PHP:            $(site_get "$d" PHP)"
	if [[ -n "$(site_link "$d")" ]]; then
		ui_box_line "Ядро и база:    общие с сайтом $(site_link "$d")"
	else
		ui_box_line "База данных:    $(site_get "$d" DB_NAME)"
		ui_box_line "Пользователь:   $(site_get "$d" DB_USER)"
		ui_box_line "Пароль базы:    $(site_get "$d" DB_PASS)"
		[[ -n "$(site_links_of "$d")" ]] && ui_box_line "Связанные сайты: $(site_links_of "$d" | tr '\n' ' ')"
	fi
	ui_box_line "Сертификат:     $(cert_type_text "$d")"
	ui_box_line "Кеш Битрикса:   $(site_cache_text "$d")"
	[[ -n "$(site_get "$d" FINISHED)$(site_link "$d")" ]] && ui_box_line "Поиск:          $(site_search_text "$d")"
	ui_box_line "Настроен после установки Битрикса: $(site_get "$d" FINISHED нет)"
	local o
	for o in "${SITE_OPTS[@]}"; do
		ui_box_line "$(printf '%-16s' "$o:") $([[ "$(site_opt_get "$d" "$o")" == y ]] && echo 'вкл ' || echo выкл)  ${SITE_OPT_TITLE[$o]}"
	done
	ui_box_bottom
}

# --- опции сайта: у каждой одно и то же — состояние, включить, выключить ----------------
SITE_OPTS=(https_redirect http3 cron composite_nginx search login_limit apache url_fopen)
declare -A SITE_OPT_TITLE=(
	[https_redirect]="перенаправлять http на https"
	[http3]="HTTP/3 по UDP через порт 443"
	[cron]="агенты и почта Битрикса через cron"
	[composite_nginx]="страницы композитного кеша отдаёт nginx, без PHP"
	[search]="поиск через OpenSearch (нужен компонент search)"
	[login_limit]="не больше 10 попыток входа в минуту с адреса"
	[apache]="PHP через Apache за nginx, работает .htaccess"
	[url_fopen]="чтение файлов по URL (allow_url_fopen), редко нужно"
)

site_cron_file() { echo "$(site_base "$1")/www/bitrix/modules/main/tools/cron_events.php"; }
# site_cron_set ДОМЕН: строка cron сайта. Обычные письма Битрикс отправляет отсюда, а настройки пула PHP на cron
# не действуют, поэтому внешний SMTP указываем и здесь
site_cron_set() {
	local d="$1" mail=""
	[[ "$(site_get "$d" MAIL_MODE local)" == smtp ]] && mail=" -d sendmail_path=\"$(site_sendmail "$d")\""
	( crontab -u "$BX_USER" -l 2>/dev/null | grep -vF "$(site_cron_file "$d")" || true
	  echo "* * * * * $(php_bin "$(site_get "$d" PHP)")$mail -f $(site_cron_file "$d") >/dev/null 2>&1" ) | crontab -u "$BX_USER" - >>"$LBX_LOG" 2>&1
}
# обновить строку cron, если она у сайта есть
site_cron_refresh() { [[ "$(site_opt_get "$1" cron)" != y ]] || site_cron_set "$1"; }

# Временные файлы Битрикса (CTempFile) по умолчанию в upload/tmp внутри сайта; сканер безопасности просит
# вынести их. Переносим в bxtmp рядом с www. Путь из перенесённого dbconn.php (BitrixVM, другой сайт) заменяем своим.
site_bxtmp() { echo "$(site_base "$1")/bxtmp"; }
site_tmp_define() {
	local d="$1" dbconn t line
	dbconn="$(site_base "$d")/www/bitrix/php_interface/dbconn.php"; t=$(site_bxtmp "$d")
	[[ -f "$dbconn" ]] || return 0
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$t"
	line="define(\"BX_TEMPORARY_FILES_DIRECTORY\", \"$t\");"
	if grep -q 'BX_TEMPORARY_FILES_DIRECTORY' "$dbconn"; then
		sed -i "s|^[[:space:]]*define([[:space:]]*[\"']BX_TEMPORARY_FILES_DIRECTORY[\"'].*|$line|" "$dbconn"
	else
		# первая строка файла бывает и «<?php», и «<?»
		sed -i "0,/^<?\(php\)\?[[:space:]]*$/s||<?php\n$line|" "$dbconn"
	fi
	grep -qF "$line" "$dbconn"
}

site_opt_get() {
	local d="$1"
	case "$2" in
		https_redirect) site_get "$d" HTTPS_REDIRECT n ;;
		http3) site_get "$d" HTTP3 y ;;
		composite_nginx) site_get "$d" COMPOSITE_NGINX y ;;
		search) [[ "$(site_search_engine "$d")" == opensearch ]] && echo y || echo n ;;
		login_limit) site_get "$d" LOGIN_LIMIT y ;;
		url_fopen) site_get "$d" URL_FOPEN n ;;
		apache) site_get "$d" APACHE n ;;
		cron) crontab -u "$BX_USER" -l 2>/dev/null | grep -qF "$(site_cron_file "$d")" && echo y || echo n ;;
	esac
}

# site_opt_set ДОМЕН ОПЦИЯ y|n
site_opt_set() {
	local d="$1" o="$2" v="$3" base dbconn
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -n "${SITE_OPT_TITLE[$o]:-}" ]] || { ui_error "Нет опции «$o». Есть: ${SITE_OPTS[*]}"; return 1; }
	[[ "$(site_opt_get "$d" "$o")" == "$v" ]] && { ui_info "$o уже $([[ $v == y ]] && echo включено || echo выключено)"; return 0; }
	base=$(site_base "$d")
	[[ $o == cron && -n "$(site_link "$d")" ]] && { ui_error "У $d нет своего cron: агентов выполняет сайт $(site_link "$d")"; return 1; }
	case "$o" in
		https_redirect)
			if [[ $v == y && "$(site_get "$d" CERT_TYPE)" == selfsigned ]]; then
				ui_error "У сайта самоподписанный сертификат: посетители после перенаправления увидят предупреждение браузера."
				ui_info "Сначала выпустите настоящий: luckybx site cert $d le"
				return 1
			fi
			conf_set HTTPS_REDIRECT "$v" "$(site_conf "$d")"
			site_apply_nginx "$d" || { conf_set HTTPS_REDIRECT "$([[ $v == y ]] && echo n || echo y)" "$(site_conf "$d")"; return 1; }
			# вместе с перенаправлением: cookie сессии только по https и заголовок HSTS
			site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")"
			[[ $v == y ]] && ui_info "Браузеры запомнят, что сайт только на https, на год (заголовок HSTS): сертификат должен оставаться настоящим" ;;
		search)
			[[ -z "$(site_link "$d")" ]] || { ui_error "Поиск настраивается на основном сайте $(site_link "$d")"; return 1; }
			site_search "$d" "$([[ $v == y ]] && echo opensearch || echo bitrix)"; return ;;
		apache)
			[[ -z "$(site_link "$d")" ]] || { ui_error "Связанный сайт работает так же, как основной $(site_link "$d")"; return 1; }
			site_apache_set "$d" "$v" || return 1 ;;
		http3)
			[[ $v == y ]] && fw_allow_quic
			conf_set HTTP3 "$v" "$(site_conf "$d")"
			site_apply_nginx "$d" || { conf_set HTTP3 "$([[ $v == y ]] && echo n || echo y)" "$(site_conf "$d")"; return 1; } ;;
		url_fopen)
			conf_set URL_FOPEN "$v" "$(site_conf "$d")"
			site_render_pool "$d" && systemctl reload-or-restart "$(php_service "$(site_get "$d" PHP)")" ;;
		login_limit)
			conf_set LOGIN_LIMIT "$v" "$(site_conf "$d")"
			site_apply_nginx "$d" || { conf_set LOGIN_LIMIT "$([[ $v == y ]] && echo n || echo y)" "$(site_conf "$d")"; return 1; } ;;
		composite_nginx)
			# сам композит включается в админке Битрикса; здесь только то, кто отдаёт готовые страницы
			conf_set COMPOSITE_NGINX "$v" "$(site_conf "$d")"
			site_apply_nginx "$d" || { conf_set COMPOSITE_NGINX "$([[ $v == y ]] && echo n || echo y)" "$(site_conf "$d")"; return 1; } ;;
		cron)
			dbconn="$base/www/bitrix/php_interface/dbconn.php"
			[[ -f "$dbconn" ]] || { ui_error "Битрикс на сайте ещё не установлен"; return 1; }
			if [[ $v == y ]]; then
				# константа говорит ядру не выполнять агентов на хитах посетителей
				# первая строка файла бывает и «<?php», и «<?»
				grep -q 'BX_CRONTAB_SUPPORT' "$dbconn" || sed -i '0,/^<?\(php\)\?\s*$/s//<?php\ndefine("BX_CRONTAB_SUPPORT", true);/' "$dbconn"
				grep -q 'BX_CRONTAB_SUPPORT' "$dbconn" || { ui_error "Не удалось вписать BX_CRONTAB_SUPPORT в $dbconn"; return 1; }
				site_cron_set "$d"
			else
				# без cron агенты снова выполняются на хитах: убираем и строку, и константу
				crontab -u "$BX_USER" -l 2>/dev/null | grep -vF "$(site_cron_file "$d")" | crontab -u "$BX_USER" - >>"$LBX_LOG" 2>&1
				sed -i '/^define("BX_CRONTAB_SUPPORT", true);$/d' "$dbconn"
			fi ;;
	esac
	event site.option "$d" ok "сайт $d: $o = $v"
	ui_success "$d: ${SITE_OPT_TITLE[$o]} — $([[ $v == y ]] && echo включено || echo выключено)"
}

site_opt_list() {
	local d="$1" o
	for o in "${SITE_OPTS[@]}"; do
		printf '  %-16s %-5s %s\n' "$o" "$([[ "$(site_opt_get "$d" "$o")" == y ]] && echo вкл || echo выкл)" "${SITE_OPT_TITLE[$o]}"
	done
}

# --- где Битрикс сайта хранит кеш: в Redis под кеш или в файлах -------------------------
# Выбор хранится в настройках сайта (CACHE), site finish и включение компонента cache его соблюдают.
site_cache_text() {
	local d="$1" m
	[[ -n "$(site_link "$d")" ]] && d=$(site_link "$d")
	m=$(site_get "$d" CACHE redis)
	if [[ $m == files ]]; then echo "в файлах"
	elif [[ "$(comp_state cache)" == y ]]; then echo "Redis"
	else echo "в файлах (выбран Redis, но он выключен: luckybx comp cache on)"; fi
}

# site_cache ДОМЕН [redis|files]
site_cache() {
	local d="$1" v="${2:-}" base out extra
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "У $d кеш общий с сайтом $(site_link "$d"), переключается там: luckybx site cache $(site_link "$d")"; return 1; }
	[[ -n "$v" ]] || { echo "  Кеш Битрикса: $(site_cache_text "$d")"; return 0; }
	[[ $v == redis || $v == files ]] || { ui_error "Нужно redis или files: luckybx site cache $d redis"; return 1; }
	[[ $v == redis && "$(comp_state cache)" != y ]] && { ui_error "Redis под кеш выключен. Сначала включите его: luckybx comp cache on"; return 1; }
	base=$(site_base "$d")
	# до мастера Битрикса только запоминаем: настройки впишет site finish
	if [[ -f "$base/www/bitrix/.settings.php" ]]; then
		out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$d" "$(php_bin "$(site_get "$d" PHP)")" \
			"$LBX_CODE/tools/bxtool.php" "$([[ $v == redis ]] && echo cache-redis || echo cache-off)" 2>&1)
		if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
			log "сайт $d: кеш $v: $out"; event site.cache "$d" fail "сайт $d: кеш $v не включился"
			ui_error "Не получилось: $(tail -n 1 <<<"$out")"
			return 1
		fi
		sed '$d' <<<"$out"
		# старый кеш в прежнем хранилище уже не нужен, а в другом мог устареть
		backup_flush_cache "$d"
		extra="$base/www/bitrix/.settings_extra.php"
		[[ -f "$extra" ]] && grep -q "'cache'" "$extra" \
			&& ui_warn "В bitrix/.settings_extra.php у сайта свой кеш: он важнее .settings.php, Битрикс возьмёт его"
	fi
	conf_set CACHE "$v" "$(site_conf "$d")"
	event site.cache "$d" ok "сайт $d: кеш $v"
	ui_success "$d: кеш Битрикса $([[ $v == redis ]] && echo 'в Redis' || echo 'в файлах')"
}

# код ответа главной страницы с этого же сервера; при перенаправлении на https спрашиваем сразу https,
# иначе у каждого такого сайта было бы 301
site_http_code() {
	if [[ "$(site_get "$1" HTTPS_REDIRECT)" == y ]]; then
		curl -sk -o /dev/null -m 10 -w '%{http_code}' --resolve "$1:443:127.0.0.1" "https://$1/" 2>/dev/null
	else
		curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $1" http://127.0.0.1/ 2>/dev/null
	fi
}

site_list_show() {
	local d any=0
	for d in $(site_list); do
		any=1
		printf '  %-34s PHP %-4s ответ %s\n' "$d" "$(site_get "$d" PHP)" "$(site_http_code "$d")"
	done
	((any)) || ui_info "Сайтов пока нет. Создать: luckybx site add домен"
}

# site_finish ДОМЕН: то, что нужно сделать после мастера Битрикса (push, cron, быстрая отдача, проверки)
site_finish() {
	local d="$1" base php bin line push=n
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "$d работает на ядре сайта $(site_link "$d"): настройка делается там, luckybx site finish $(site_link "$d")"; return 1; }
	# обновление Битрикса фоном само исправляет структуру базы в конце; два исправления разом мешают друг другу
	if systemctl is-active -q "$(site_update_unit "$d")" 2>/dev/null; then
		ui_error "На $d сейчас идёт обновление Битрикса (с $(systemctl show -p ActiveEnterTimestamp --value "$(site_update_unit "$d")" | awk '{print $3}')). Оно в конце само исправит структуру базы."
		ui_info "Дождитесь окончания: luckybx site update $d status"
		return 1
	fi
	base=$(site_base "$d"); php=$(site_get "$d" PHP); bin=$(php_bin "$php")
	[[ -f "$base/www/bitrix/.settings.php" ]] || { ui_error "Битрикс на сайте ещё не установлен: нет bitrix/.settings.php"; return 1; }
	[[ -f /etc/push-server/push-server-sub-8010.json ]] && push=y
	# скрипт запускаем от пользователя сайта из его каталога: в /opt он читается всем, в /root нет
	# Битрикс при своей ошибке завершается с кодом 0, поэтому смотрим на последнюю строку вывода
	local out
	out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$d" BXPUSH="$push" BXCACHE="$(site_get "$d" CACHE redis)" \
		"$bin" "$LBX_CODE/tools/bxtool.php" finish 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
		log "сайт $d: настройка не прошла: $out"; event site.finish "$d" fail "сайт $d: настройка после установки не прошла"
		ui_error "Настройка сайта не прошла:"
		sed 's/<[^>]*>//g' <<<"$out" | head -n 8 >&2
		return 1
	fi
	sed '$d' <<<"$out"
	site_dbfix "$d" || ui_warn "Структуру базы исправить не удалось, подробности в $LBX_LOG"
	if site_tmp_define "$d"; then echo "  временные файлы Битрикса: $(site_bxtmp "$d")"
	else ui_warn "Не удалось вписать BX_TEMPORARY_FILES_DIRECTORY в dbconn.php"; fi
	site_apply_nginx "$d" >/dev/null || ui_warn "nginx не принял конфиг сайта, подробности в $LBX_LOG"
	# пул тоже заново: у сайтов, созданных раньше, в нём нет новых настроек (allow_url_fopen и др.)
	site_render_pool "$d" && systemctl reload "$(php_service "$php")"
	# агенты на cron включаем только теперь. Если cron работает во время мастера Битрикса,
	# агенты успевают создать служебных пользователей раньше администратора.
	site_opt_set "$d" cron y >/dev/null || return 1
	conf_set FINISHED "$(date +%F)" "$(site_conf "$d")"
	event site.finish "$d" ok "сайт $d: настройка после установки выполнена"
	ui_success "Сайт $d настроен"
	# Битрикс в «Проверке системы» по https подключается сам к себе, PHP самоподписанный сертификат
	# отвергает, и падают «Работа с сокетами» и ещё десяток тестов за ней, хотя всё в порядке
	if [[ "$(site_get "$d" CERT_TYPE)" != letsencrypt && "$(site_get "$d" CERT_TYPE)" != own ]]; then
		ui_warn "Сертификат самоподписанный. «Проверка системы» Битрикса, открытая по https, покажет ошибку работы с сокетами и не пройдёт ещё десяток тестов. Выпустите настоящий: luckybx site cert $d le"
	fi
	local upd; upd=$(site_update_bx "$d" check 2>/dev/null | grep -oP '^модулей с обновлениями: \K[0-9]+')
	if [[ "${upd:-0}" -gt 0 ]]; then ui_info "Есть обновления модулей: $upd. Поставить фоном: luckybx site update $d"; fi
	return 0
}

# site_admin_password ДОМЕН [ЛОГИН]: новый пароль администратору Битрикса, если старый забыт.
# Без логина: единственный администратор, а если их несколько, выбор из списка.
# Пароль: из LBX_ADMIN_PASS, введённый или придуманный (тогда печатается один раз и нигде не хранится).
site_admin_password() {
	local d="$1" login="${2:-}" main base bin out pw pw2 gen=0 admins=() a
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	# у связанного сайта пользователи общие с основным
	main=$(site_link "$d"); [[ -n "$main" ]] || main="$d"
	base=$(site_base "$main"); bin=$(php_bin "$(site_get "$main" PHP)")
	[[ -f "$base/www/bitrix/.settings.php" ]] || { ui_error "Битрикс на сайте ещё не установлен: администратора задаёт мастер установки"; return 1; }
	if [[ -z "$login" ]]; then
		out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$main" "$bin" "$LBX_CODE/tools/bxtool.php" admin-list 2>&1)
		[[ "$(tail -n 1 <<<"$out")" == ok ]] || { log "сайт $d: admin-list: $out"; ui_error "Не прочитал список администраторов, подробности в $LBX_LOG"; return 1; }
		mapfile -t admins < <(sed '$d' <<<"$out" | grep .)
		((${#admins[@]})) || { ui_error "В группе администраторов Битрикса нет пользователей. Укажите логин: luckybx site admin-password $d логин"; return 1; }
		if ((${#admins[@]} == 1)); then
			login="${admins[0]%%|*}"
		elif [[ -t 0 && "${LBX_YES:-0}" != 1 ]]; then
			local items=()
			for a in "${admins[@]}"; do items+=("${a%%|*}${T:-$'\t'}${a#*|}"); done
			UI_MENU_ZERO="Отмена"; ui_menu "Чей пароль сменить" 1 "${items[@]}"
			((UI_MENU_CHOICE == 0)) && return 0
			login="${admins[UI_MENU_CHOICE-1]%%|*}"
		else
			ui_error "Администраторов несколько: $(printf '%s ' "${admins[@]%%|*}"). Укажите логин: luckybx site admin-password $d логин"
			return 1
		fi
	fi
	pw="${LBX_ADMIN_PASS:-}"
	if [[ -z "$pw" && -t 0 && "${LBX_YES:-0}" != 1 ]]; then
		ui_password "Новый пароль для $login (пусто — придумаю сам)"; pw="$UI_PASSWORD"
		if [[ -n "$pw" ]]; then
			ui_password "Ещё раз"; pw2="$UI_PASSWORD"
			[[ "$pw" == "$pw2" ]] || { ui_error "Пароли не совпали, ничего не менял"; return 1; }
		fi
	fi
	[[ -n "$pw" ]] || { pw=$(gen_db_password); gen=1; }
	out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$main" BXLOGIN="$login" BXNEWPASS="$pw" \
		"$bin" "$LBX_CODE/tools/bxtool.php" admin-password 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
		log "сайт $d: пароль $login не сменён: $out"; event site.admin_password "$d" fail "сайт $d: пароль $login не сменён"
		ui_error "Пароль не сменён: $(tail -n 1 <<<"$out")"
		return 1
	fi
	sed '$d' <<<"$out"
	event site.admin_password "$d" ok "сайт $d: пароль администратора $login сменён"
	ui_success "Пароль для $login на $main сменён, блокировка после неудачных попыток входа снята"
	((gen)) && ui_box_top "Новый пароль" && ui_box_line "$login: $pw" && ui_box_line "Запишите: он нигде не хранится" && ui_box_bottom
	return 0
}

# site_db_password ДОМЕН: новый пароль пользователя базы сайта, с обоими регистрами и знаками, как просит
# сканер безопасности Битрикса. Пароль меняется в базе, в .settings.php и dbconn.php и в настройках сайта.
# Если Битрикс не принял новый пароль в свои файлы, в базе возвращается прежний.
site_db_password() {
	local d="$1" db user old pw base out v
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "У $d база сайта $(site_link "$d"): luckybx site db-password $(site_link "$d")"; return 1; }
	db=$(site_get "$d" DB_NAME); user=$(site_get "$d" DB_USER); old=$(site_get "$d" DB_PASS); base=$(site_base "$d")
	[[ -n "$user" ]] || { ui_error "У $d в настройках нет пользователя базы"; return 1; }
	pw=$(gen_db_password)
	db_cli -e "ALTER USER '$user'@'localhost' IDENTIFIED BY '$pw'" || { ui_error "База не приняла новый пароль, ничего не менял"; return 1; }
	if [[ -f "$base/www/bitrix/.settings.php" ]]; then
		out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$d" BXDBPASS="$pw" "$(php_bin "$(site_get "$d" PHP)")" \
			"$LBX_CODE/tools/bxtool.php" db-password 2>&1)
		if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
			db_cli -e "ALTER USER '$user'@'localhost' IDENTIFIED BY '$old'"
			log "сайт $d: пароль базы не сменён: $out"; event site.db_password "$d" fail "сайт $d: пароль базы не сменён"
			ui_error "Не удалось записать пароль в настройки Битрикса, в базе вернул прежний: $(tail -n 1 <<<"$out")"
			return 1
		fi
		# dbconn.php мог остаться в OPcache у работающих процессов: перечитываем мягко, без обрыва запросов
		for v in $(php_versions_installed); do systemctl reload "$(php_service "$v")" 2>/dev/null; done
		grep -q "'connections'" "$base/www/bitrix/.settings_extra.php" 2>/dev/null \
			&& ui_warn "В bitrix/.settings_extra.php у сайта своё подключение к базе: поменяйте пароль и там"
	fi
	conf_set DB_PASS "$pw" "$(site_conf "$d")"
	event site.db_password "$d" ok "сайт $d: пароль базы $db сменён"
	ui_success "Пароль базы $db сменён. Посмотреть: luckybx site info $d"
}

# site_dbfix ДОМЕН: исправить структуру базы (после обновлений вендора в ней остаются расхождения).
# Сам Битрикс называет эту операцию потенциально опасной, поэтому сначала дамп.
site_dbfix() {
	local d="$1" base db dump out t0
	base=$(site_base "$d"); db=$(site_get "$d" DB_NAME); t0=$(date +%s)
	dump="$base/backup/before-dbfix-$(date +%Y%m%d-%H%M%S).sql.gz"
	ui_step "Сайт $d: дамп базы перед исправлением структуры"
	db_dump_db "$db" --single-transaction | gzip >"$dump"
	[[ ${PIPESTATUS[0]} -eq 0 ]] || { ui_error "Дамп не получился, структуру не трогаю"; rm -f "$dump"; return 1; }
	chown "$BX_USER:$BX_USER" "$dump"; chmod 600 "$dump"
	ui_step "Сайт $d: исправляю структуру базы (у портала это несколько минут: проверяется каждая из тысяч таблиц)"
	out=$(runuser -u "$BX_USER" -- env BXROOT="$base/www" BXDOMAIN="$d" "$(php_bin "$(site_get "$d" PHP)")" \
		"$LBX_CODE/tools/bxtool.php" dbfix 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then log "сайт $d: dbfix: $out"; event site.dbfix "$d" fail "сайт $d: структура базы не исправлена"; return 1; fi
	sed '$d' <<<"$out"
	echo "  заняло $(( ($(date +%s) - t0) / 60 )) мин $(( ($(date +%s) - t0) % 60 )) с"
	event site.dbfix "$d" ok "сайт $d: структура базы исправлена, дамп до исправления $dump"
}

# site_del ДОМЕН [purge]: сайт отключается, файлы и дамп базы переезжают в корзину, ничего не стирается.
# С purge сайт удаляется совсем: без дампа, вместе с его резервными копиями и сертификатами.
site_del() {
	local d="$1" purge="${2:-}" base id php trash="" db
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	local links; links=$(site_links_of "$d")
	[[ -z "$links" ]] || { ui_error "На ядре $d работают другие сайты: $(echo $links). Сначала отключите их."; return 1; }
	base=$(site_base "$d"); id=$(site_id "$d"); php=$(site_get "$d" PHP); db=$(site_get "$d" DB_NAME)
	# rm -rf ниже: каталог обязан быть каталогом этого сайта
	[[ -n "$d" && "$base" == "$BX_SITES_DIR/$d" ]] || { ui_error "Каталог сайта $d не там, где ожидалось: $base"; return 1; }
	if [[ -z "$purge" ]]; then
		trash="$BX_SITES_DIR/.trash/$d-$(date +%Y%m%d-%H%M%S)"
		install -d -o "$BX_USER" -g "$BX_USER" -m 700 "$BX_SITES_DIR/.trash" "$trash"
	fi
	if [[ -n "$db" && -n "$trash" ]]; then
		ui_step "Сайт $d: дамп базы $db"
		db_dump_db "$db" --single-transaction | gzip >"$trash/$db.sql.gz" && [[ ${PIPESTATUS[0]} -eq 0 ]] || {
			ui_error "Дамп базы не получился, сайт не трогаю"; return 1; }
	fi
	ui_step "Сайт $d: отключаю"
	rm -f "/etc/nginx/conf.d/site-$d.conf" "$(php_pool_dir "$php")/site-$id.conf"
	site_hosts_del "$d"
	if [[ -f "$(apache_site_conf "$d")" ]]; then rm -f "$(apache_site_conf "$d")"; systemctl reload "$(apache_service)" 2>/dev/null; fi
	nginx -t 2>>"$LBX_LOG" && systemctl reload nginx
	systemctl reload-or-restart "$(php_service "$php")"
	crontab -u "$BX_USER" -l 2>/dev/null | grep -vF "$base/www/" | crontab -u "$BX_USER" - >>"$LBX_LOG" 2>&1
	site_sphinx_trim "$d" all
	[[ -z "$db" ]] || site_redis_flush "$d"
	local custom="/etc/nginx/luckybx/$d.custom.conf" f
	if [[ -n "$trash" ]]; then
		mv "$base" "$trash/files"
		mv "$(site_conf "$d")" "$trash/site.conf"
		# свои правила nginx и свой сертификат тоже в корзину: без них сайт не вернуть как был
		[[ ! -f "$custom" ]] || mv "$custom" "$trash/nginx.custom.conf"
		for f in "$LBX_SSL/$d".*; do [[ -f "$f" ]] && mv "$f" "$trash/"; done
	else
		rm -rf "$base"
		rm -f "$(site_conf "$d")" "$custom" "$LBX_SSL/$d".*
		# сертификат Let's Encrypt удалённого сайта: иначе certbot будет пытаться его продлевать
		[[ ! -d "/etc/letsencrypt/live/$d" ]] || certbot delete --non-interactive --cert-name "$d" >>"$LBX_LOG" 2>&1 || true
	fi
	[[ -n "$db" ]] && db_cli -e "DROP DATABASE \`$db\`; DROP USER '$db'@'localhost';"
	# индекс поиска удалённого сайта не нужен: он соберётся заново, если сайт вернут
	site_search_os_drop "$d"
	if [[ -z "$trash" ]]; then
		event site.remove "$d" ok "сайт $d удалён совсем, без копии"
		ui_success "Сайт $d удалён совсем${db:+ вместе с базой $db}"
		offsite_on && ui_info "Копии сайта вне сервера остались там, где были"
		return 0
	fi
	event site.remove "$d" ok "сайт $d удалён, копия в $trash"
	if [[ -n "$db" ]]; then ui_success "Сайт $d отключён. Файлы, настройки и дамп базы лежат в $trash"
	else ui_success "Сайт $d отключён. Файлы и настройки лежат в $trash, база осталась у основного сайта"; fi
}

# site_del_ask ДОМЕН [purge]: подтверждение перед удалением. Удалить совсем можно, только набрав имя сайта.
site_del_ask() {
	local d="$1" purge="${2:-}"
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	if [[ -z "$purge" ]]; then
		[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Отключить сайт $d? Его файлы, настройки и дамп базы переедут в корзину, оттуда сайт можно вернуть." n || { ui_cancel; return; }
	elif [[ "${LBX_YES:-0}" != 1 ]]; then
		ui_warn "Сайт $d удалится совсем: файлы, база, резервные копии на этом сервере и сертификат. Вернуть его будет нельзя."
		[[ -t 0 ]] || { ui_warn "Нет терминала. Удалить совсем без вопросов можно с --yes"; ui_cancel; return; }
		ui_input "Чтобы подтвердить, наберите имя сайта (пусто — отмена)"
		[[ "${UI_INPUT,,}" == "$d" ]] || { ui_info "Отменено, сайт не тронут"; return 2; }
	fi
	site_del "$d" "$purge"
}

# --- проверка сайтов: то, что ломается тихо ------------------------------------------
# site_check [ДОМЕН]: без домена проверяются все сайты. Код возврата 1, если есть ошибки.
site_check() {
	local list d bad=0
	if [[ -n "${1:-}" ]]; then list="$1"; else list=$(site_list); fi
	[[ -n "$list" ]] || { ui_info "Сайтов нет"; return 0; }
	for d in $list; do site_check_one "$d" || bad=1; done
	return $bad
}

site_check_one() {
	local d="$1" base id php code days err=0 n www
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	base=$(site_base "$d"); www="$base/www"; id=$(site_id "$d"); php=$(site_get "$d" PHP)
	echo; echo -e "${UI_BOLD}$d${UI_NC}"
	ok()   { echo -e "  ${UI_G}✓${UI_NC} $*"; }
	warn() { echo -e "  ${UI_Y}!${UI_NC} $*"; }
	bad()  { echo -e "  ${UI_R}✗${UI_NC} $*"; err=1; }

	[[ -f "/etc/nginx/conf.d/site-$d.conf" ]] && ok "конфиг nginx" || bad "нет конфига nginx: luckybx site rebuild"
	if [[ -S "$LBX_RUN/site-$id.sock" ]]; then ok "PHP $php работает"
	elif [[ -f "$(php_pool_dir "$php")/site-$id.conf" ]]; then bad "пул PHP $php есть, но не запущен: systemctl status $(php_service "$php")"
	else bad "нет пула PHP $php для сайта"; fi

	if [[ "$(site_get "$d" APACHE n)" == y ]]; then
		if systemctl is-active -q "$(apache_service)" && [[ -f "$(apache_site_conf "$d")" ]]; then ok "PHP через Apache (.htaccess работает)"
		else bad "сайт настроен на Apache, но Apache не работает или нет его конфига: luckybx site option $d apache on"; fi
	fi
	code=$(curl -sk -o /dev/null -m 20 -w '%{http_code}' --resolve "$d:443:127.0.0.1" "https://$d/" 2>/dev/null)
	# сразу после изменения конфига nginx может ещё перечитывать его; тогда спрашиваем по http
	[[ "$code" == 000 ]] && code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' -H "Host: $d" http://127.0.0.1/ 2>/dev/null)
	case "$code" in
		200|301|302) ok "сайт отвечает: $code" ;;
		403|404) if [[ -f "$www/index.php" || -f "$www/index.html" ]]; then bad "сайт отвечает $code"; else warn "в каталоге сайта пока пусто ($code)"; fi ;;
		000) bad "сайт не отвечает" ;;
		*) bad "сайт отвечает $code" ;;
	esac

	case "$(site_get "$d" CERT_TYPE)" in
		selfsigned) warn "сертификат самоподписанный, проверка системы Битрикса по https с ним не пройдёт: luckybx site cert $d le" ;;
		*)
			days=$(( ( $(date -d "$(openssl x509 -in "$(site_get "$d" CERT)" -noout -enddate 2>/dev/null | cut -d= -f2)" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
			if ((days < 0)); then bad "сертификат истёк"
			elif ((days < 14)); then bad "сертификат истекает через $days дн., продление не сработало"
			else ok "сертификат $(site_get "$d" CERT_TYPE), ещё $days дн."; fi ;;
	esac

	if [[ -n "$(site_link "$d")" ]]; then
		[[ -f "$www/bitrix/.settings.php" ]] && ok "работает на ядре сайта $(site_link "$d")" || bad "ссылка на ядро сайта $(site_link "$d") не работает"
	elif [[ -f "$www/bitrix/.settings.php" ]]; then
		if [[ -z "$(site_get "$d" FINISHED)" ]]; then warn "Битрикс установлен, но сайт не настроен: luckybx site finish $d"
		else
			[[ "$(site_opt_get "$d" cron)" == y ]] && ok "агенты на cron" || bad "агенты не на cron: luckybx site option $d cron on"
		fi
	else
		warn "Битрикс ещё не установлен"
	fi

	if [[ -f "$base/logs/php-error.log" ]]; then
		n=$(find "$base/logs/php-error.log" -mtime -1 -print -quit 2>/dev/null | grep -q . && tail -n 500 "$base/logs/php-error.log" | grep -c 'PHP Fatal' || echo 0)
		((n > 0)) && warn "в журнале PHP за последние сутки фатальных ошибок: $n ($base/logs/php-error.log)" || ok "фатальных ошибок PHP за сутки нет"
	else
		ok "журнал ошибок PHP пуст"
	fi
	return $err
}

# --- корзина удалённых сайтов ----------------------------------------------------------------
site_trash() {
	local t="$BX_SITES_DIR/.trash" e any=0
	for e in "$t"/*/; do
		[[ -d "$e" ]] || continue
		any=1
		printf '  %-50s %6s  %s
' "$(basename "$e")" "$(du -sh "$e" 2>/dev/null | cut -f1)" "$(date -r "$e" +%F)"
	done
	((any)) || echo "  корзина пуста"
	return 0
}

# site_trash_clean [ДНЕЙ]: удалить из корзины то, что лежит дольше указанного (по умолчанию всё)
site_trash_clean() {
	local days="${1:-0}" t="$BX_SITES_DIR/.trash" e n=0
	[[ "$days" =~ ^[0-9]+$ ]] || { ui_error "Число дней: luckybx site trash clean 30"; return 1; }
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Удалить из корзины навсегда всё$( ((days)) && echo ", что старше $days дн.")?" n || { ui_cancel; return; }
	for e in "$t"/*/; do
		[[ -d "$e" ]] || continue
		if ((days == 0)) || [[ -n "$(find "$e" -maxdepth 0 -mtime +"$days")" ]]; then rm -rf "$e"; n=$((n + 1)); fi
	done
	event trash.clean "" info "корзина: удалено $n"
	ui_success "Удалено из корзины: $n"
}

# --- смена версии PHP у сайта ------------------------------------------------------------------
# site_php_set ДОМЕН ВЕРСИЯ. Связанные сайты на том же ядре переезжают вместе с основным.
site_php_set() {
	local d="$1" v="$2" old x list code
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "$d работает на ядре $(site_link "$d"): версия PHP меняется у основного сайта"; return 1; }
	php_installed "$v" || { ui_error "PHP $v не установлен. Поставить: luckybx php add $v"; return 1; }
	old=$(site_get "$d" PHP)
	[[ "$old" == "$v" ]] && { ui_info "У $d уже PHP $v"; return 0; }
	list="$d $(site_links_of "$d")"
	ui_step "Перевожу на PHP $v: $(echo $list)"
	for x in $list; do site_php_move "$x" "$old" "$v"; done
	# по очереди: старая версия должна отпустить сокет сайта раньше, чем новая его займёт
	systemctl reload-or-restart "$(php_service "$old")"
	systemctl reload-or-restart "$(php_service "$v")"
	sleep 1
	code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' -H "Host: $d" http://127.0.0.1/ 2>/dev/null)
	if [[ "$code" =~ ^(200|301|302|403|404)$ ]]; then
		event site.php "$d" ok "сайт $d: PHP $old -> $v"
		ui_success "$d теперь на PHP $v (ответ $code). Вернуть: luckybx site php $d $old"
	else
		ui_error "После переезда сайт отвечает $code, возвращаю PHP $old"
		for x in $list; do site_php_move "$x" "$v" "$old"; done
		systemctl reload-or-restart "$(php_service "$v")"
		systemctl reload-or-restart "$(php_service "$old")"
		return 1
	fi
}

# пул сайта из одной версии PHP в другую, строка cron следом
site_php_move() {
	local d="$1" from="$2" to="$3" id f
	id=$(site_id "$d"); f=$(site_conf "$d")
	rm -f "$(php_pool_dir "$from")/site-$id.conf"
	conf_set PHP "$to" "$f"
	site_render_pool "$d"
	site_cron_refresh "$d"
}

# site_hosts_add ДОМЕН: домен сайта ведёт на этот же сервер. Нужно новому и перенесённому сайту, пока DNS
# не настроен или смотрит на старый сервер: Битрикс обращается к себе по своему домену (проверка сокетов,
# отложенные запросы).
site_hosts_add() {
	local d="$1" a names
	names="$d"; for a in $(site_get "$d" ALIASES); do names+=" $a"; done
	awk -v d="$d" '$1 == "127.0.0.1" && $NF == "luckybx" && $2 == d {f=1} END {exit !f}' /etc/hosts && return 0
	echo "127.0.0.1 $names # luckybx" >>/etc/hosts
}
site_hosts_del() {
	local d="$1" t
	t=$(mktemp)
	awk -v d="$d" '!($1 == "127.0.0.1" && $NF == "luckybx" && $2 == d)' /etc/hosts >"$t" && cat "$t" >/etc/hosts
	rm -f "$t"
	return 0
}
