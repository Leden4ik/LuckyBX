#!/bin/bash
# Обслуживание сервера: обновление пакетов, перезагрузка, часовой пояс, имя, настройки под память.

server_info() {
	local tz; tz=$(os_timezone)
	echo "  Имя сервера:   $(hostname -f 2>/dev/null || hostname)"
	echo "  Часовой пояс:  $tz, сейчас $(date '+%F %T')"
	echo "  Память:        $(mem_mb) МБ, ядер $(cpu_n)"
	echo "  Работает:      $(awk '{s=int($1); d=int(s/86400); h=int(s%86400/3600); m=int(s%3600/60); if (d) printf "%d дн ", d; printf "%d ч %d мин", h, m}' /proc/uptime)"
	[[ -f /var/run/reboot-required ]] && echo "  Нужна перезагрузка: после обновления ядра или системных библиотек"
	return 0
}

server_update() {
	local n
	ui_step "Обновляю списки пакетов"
	pkg_update >>"$LBX_LOG" 2>&1 || { ui_error "Не удалось обновить списки пакетов, подробности в $LBX_LOG"; return 1; }
	if [[ $OS_FAMILY == deb ]]; then
		n=$(apt list --upgradable 2>/dev/null | grep -c upgradable)
	else
		n=$(dnf -q check-update 2>/dev/null | grep -c '^[a-zA-Z0-9]')
	fi
	# библиотеки push-сервера живут вне пакетов ОС, обновляем их здесь же
	server_push_refresh
	((n > 0)) || { ui_success "Обновлять нечего"; return 0; }
	ui_info "Доступно обновлений: $n"
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Обновить сейчас? Службы перезапустятся, сайты на несколько секунд могут не ответить." y || return 0
	ui_step "Обновляю пакеты"
	if [[ $OS_FAMILY == deb ]]; then
		DEBIAN_FRONTEND=noninteractive apt-get -y -q -o Dpkg::Options::=--force-confold upgrade >>"$LBX_LOG" 2>&1
	else
		dnf -y -q upgrade >>"$LBX_LOG" 2>&1
	fi || { ui_error "Обновление прервалось, подробности в $LBX_LOG"; return 1; }
	event server.packages "" ok "обновлено пакетов: $n"
	# при обновлении пакета OpenSearch возвращаются все его плагины; лишние убираем снова
	if systemctl is-active -q opensearch && [[ -n "$(os_trim_plugins)" ]]; then systemctl restart opensearch; fi
	ui_success "Пакеты обновлены"
	if [[ -f /var/run/reboot-required ]] || { [[ $OS_FAMILY == el ]] && command -v needs-restarting >/dev/null && ! needs-restarting -r >/dev/null 2>&1; }; then
		ui_warn "Обновилось ядро или системные библиотеки, нужна перезагрузка: luckybx server reboot"
	fi
}

# server_push_refresh: свежие исправления в библиотеках push-сервера; перезапуск только если что-то поменялось
# (на пару секунд браузеры переподключаются к push сами)
server_push_refresh() {
	local d=/opt/push-server/node_modules/push-server before
	[[ -f "$d/server.js" ]] || return 0
	before=$(cat "$d/package-lock.json" 2>/dev/null | md5sum)
	push_deps_update >>"$LBX_LOG" 2>&1 || { ui_warn "Библиотеки push-сервера обновить не удалось, подробности в $LBX_LOG"; return 0; }
	[[ "$(cat "$d/package-lock.json" 2>/dev/null | md5sum)" == "$before" ]] && return 0
	systemctl restart push-server@sub-8010 push-server@pub-9010 && ui_success "Библиотеки push-сервера обновлены"
	event server.push "" ok "библиотеки push-сервера обновлены"
}

server_shutdown() {
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Выключить сервер? Включить его обратно можно только из панели хостера." n || return 0
	event server.shutdown "" info "выключение по команде"
	ui_info "Выключаю."
	systemctl poweroff
}

server_reboot() {
	[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Перезагрузить сервер? Сайты будут недоступны около минуты." n || return 0
	event server.reboot "" info "перезагрузка по команде"
	ui_info "Перезагружаю. Подключитесь снова через минуту."
	systemctl reboot
}

# server_timezone ЗОНА: система, PHP и база вместе. Битрикс сверяет время PHP и базы.
server_timezone() {
	local tz="${1:-}" v d
	[[ -n "$tz" ]] || { server_info | grep 'Часовой'; return 0; }
	local zones; zones=$(timedatectl list-timezones)
	grep -qx "$tz" <<<"$zones" || { ui_error "Нет такого часового пояса: $tz. Например: Europe/Moscow, Asia/Yekaterinburg"; return 1; }
	timedatectl set-timezone "$tz" || return 1
	tune_calc
	for v in $(php_versions_installed); do
		for d in $(php_ini_dirs "$v"); do
			[[ -f "$d/90-luckybx.ini" ]] && sed -i "s|^date.timezone = .*|date.timezone = $tz|" "$d/90-luckybx.ini"
		done
		systemctl reload-or-restart "$(php_service "$v")"
	done
	# MariaDB берёт зону системы при старте
	systemctl restart "$(db_service)"
	event server.timezone "" ok "часовой пояс $tz"
	ui_success "Часовой пояс $tz: система, PHP и база"
}

server_hostname() {
	local h="${1:-}"
	[[ -n "$h" ]] || { hostname -f; return 0; }
	[[ "$h" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { ui_error "Имя сервера: латиница, цифры, точки и дефисы"; return 1; }
	hostnamectl set-hostname "$h" || return 1
	grep -q "[[:space:]]$h\b" /etc/hosts || echo "127.0.1.1 $h ${h%%.*}" >>/etc/hosts
	command -v postconf >/dev/null && postconf -e "myhostname=$h" && systemctl reload postfix 2>/dev/null
	mail_local_dest
	event server.hostname "" ok "имя сервера $h"
	ui_success "Имя сервера: $h"
}

# --- автонастройка под память и ядра ---------------------------------------------------------------
# Всё, что зависит от памяти и ядер, пишется заново из шаблонов. Перезапускается только то, где файл
# на самом деле изменился. При загрузке сервера то же самое делает служба luckybx-tune, до старта PHP,
# базы и кеша: после смены тарифа VPS настройки сразу под новую память, без перезапусков.

TUNE_PARTS=(ini pool db cache apache search)

# tune_files ЧАСТЬ: файлы, которые пишет автонастройка
tune_files() {
	local v d
	case "$1" in
		ini) for v in $(php_versions_installed); do for d in $(php_ini_dirs "$v"); do [[ -d "$d" ]] && echo "$d/90-luckybx.ini"; done; done ;;
		pool) for d in $(site_list); do echo "$(php_pool_dir "$(site_get "$d" PHP)")/site-$(site_id "$d").conf"; done ;;
		db) [[ -d "$(db_confd)" ]] && echo "$(db_confd)/90-luckybx.cnf" ;;
		cache) [[ -f "$(os_cache_conf)" ]] && os_cache_conf ;;
		apache) apache_installed && apache_global_conf ;;
		search) [[ -d /etc/opensearch/jvm.options.d ]] && echo /etc/opensearch/jvm.options.d/luckybx-heap.options ;;
	esac
	return 0
}

tune_sum() { local f; for f in $(tune_files "$1"); do [[ -f "$f" ]] && md5sum "$f"; done | md5sum | cut -d' ' -f1; }

tune_render() {
	local v d
	tune_calc
	for v in $(php_versions_installed); do
		for d in $(php_ini_dirs "$v"); do
			[[ -d "$d" ]] || continue
			tpl_render "$LBX_TPL/php.ini" "TIMEZONE=$(os_timezone)" "OPCACHE=$(conf_get LBX_OPCACHE "$TUNE_OPCACHE")" \
				"INTERNED=$(conf_get LBX_INTERNED "$TUNE_INTERNED")" >"$d/90-luckybx.ini"
		done
	done
	for d in $(site_list); do site_render_pool "$d"; done
	[[ -d "$(db_confd)" ]] && db_render_conf
	[[ -f "$(os_cache_conf)" ]] && sed -i "s|^maxmemory .*|maxmemory $(conf_get LBX_REDIS_CACHE "$TUNE_REDIS_CACHE")mb|" "$(os_cache_conf)"
	apache_installed && apache_render_global
	[[ -d /etc/opensearch/jvm.options.d ]] && os_heap_render
	return 0
}

tune_show() {
	tune_calc
	echo "  Память $(mem_mb) МБ, ядер $(cpu_n). Настройки:"
	echo "    OPcache $(conf_get LBX_OPCACHE "$TUNE_OPCACHE") МБ, строки $(conf_get LBX_INTERNED "$TUNE_INTERNED") МБ"
	echo "    процессов PHP на сайт до $(conf_get LBX_FPM_MAX "$TUNE_FPM_MAX")"
	echo "    буфер InnoDB $(conf_get LBX_INNODB "$TUNE_INNODB") МБ"
	[[ "$(db_engine)" == percona ]] && echo "    временные таблицы базы в памяти до $TUNE_TEMPTABLE МБ"
	[[ -f "$(os_cache_conf)" ]] && echo "    Redis под кеш $(conf_get LBX_REDIS_CACHE "$TUNE_REDIS_CACHE") МБ"
	[[ -f /etc/opensearch/jvm.options.d/luckybx-heap.options ]] && echo "    OpenSearch $(grep -oP '^-Xmx\K[0-9]+' /etc/opensearch/jvm.options.d/luckybx-heap.options) МБ"
	echo "  Своё значение можно закрепить в $LBX_CONF: LBX_OPCACHE, LBX_INTERNED, LBX_FPM_MAX, LBX_INNODB, LBX_REDIS_CACHE, LBX_SEARCH_HEAP"
	echo "  Автонастройка при загрузке: $([[ "$(comp_state autotune)" == y ]] && echo включена || echo выключена)"
}

declare -A TUNE_PART_TITLE=([ini]="PHP (перезапуск)" [pool]="пулы PHP (без простоя)" [db]="база (перезапуск)"
	[cache]="Redis под кеш (без перезапуска)" [apache]="Apache (без простоя)" [search]="OpenSearch (перезапуск, около минуты)")

# server_tune [--boot]
server_tune() {
	local boot=0 p f v tmp changed=() before=()
	[[ "${1:-}" == --boot ]] && boot=1
	if ((boot)) && [[ "$(conf_get LBX_AUTOTUNE y)" != y ]]; then return 0; fi
	((boot)) || tune_show
	# прежние файлы сохраняем: если применять откажутся, вернём как было
	local files=()
	tmp=$(mktemp)
	for p in "${TUNE_PARTS[@]}"; do
		before+=("$(tune_sum "$p")")
		for f in $(tune_files "$p"); do [[ -f "$f" ]] && files+=("$f"); done
	done
	tar -cPpf "$tmp" "${files[@]}" 2>>"$LBX_LOG"
	tune_render
	local i=0
	for p in "${TUNE_PARTS[@]}"; do
		[[ "$(tune_sum "$p")" == "${before[$i]}" ]] || changed+=("$p")
		((i++)) || true
	done
	if ((${#changed[@]} == 0)); then
		rm -f "$tmp"
		((boot)) || ui_success "Настройки уже соответствуют серверу, менять нечего"
		return 0
	fi
	if ((boot)); then
		# службы ещё не запущены и стартуют уже с новыми настройками
		rm -f "$tmp"
		event server.tune "" info "автонастройка при загрузке: память $(mem_mb) МБ, ядер $(cpu_n), изменено: ${changed[*]}"
		echo "Память $(mem_mb) МБ, ядер $(cpu_n). Изменены настройки: ${changed[*]}"
		return 0
	fi
	echo "  Изменится:"
	for p in "${changed[@]}"; do echo "    ${TUNE_PART_TITLE[$p]}"; done
	if [[ "${LBX_YES:-0}" != 1 ]] && ! ui_confirm "Применить?" y; then
		tar -xPpf "$tmp" 2>>"$LBX_LOG"; rm -f "$tmp"
		ui_info "Ничего не изменено"
		return 0
	fi
	rm -f "$tmp"
	local bad=0
	# выключенные службы не трогаем: новые настройки они возьмут, когда их включат
	tune_svc() { systemctl is-active -q "$2" || return 0; systemctl "$1" "$2" || bad=1; }
	for p in "${changed[@]}"; do
		case "$p" in
			ini) for v in $(php_versions_installed); do tune_svc restart "$(php_service "$v")"; done ;;
			pool) [[ " ${changed[*]} " == *" ini "* ]] || for v in $(php_versions_installed); do tune_svc reload "$(php_service "$v")"; done ;;
			db) tune_svc restart "$(db_service)" ;;
			cache)
				# объём кеша Redis меняется на ходу, кеш сайтов не теряется
				systemctl is-active -q redis-cache && ! os_redis_cli -s "$OS_CACHE_SOCK" CONFIG SET maxmemory \
					"$(conf_get LBX_REDIS_CACHE "$TUNE_REDIS_CACHE")mb" >/dev/null 2>&1 && tune_svc restart redis-cache ;;
			apache) tune_svc reload "$(apache_service)" ;;
			search) tune_svc restart opensearch ;;
		esac
	done
	event server.tune "" info "автонастройка: память $(mem_mb) МБ, ядер $(cpu_n), изменено: ${changed[*]}"
	((bad)) && { ui_warn "Не все службы перезапустились, проверьте: luckybx service list"; return 1; }
	ui_success "Настройки применены"
}

# служба, которая при загрузке пересчитывает настройки до старта PHP, базы, кеша, Apache и OpenSearch
tune_unit_install() {
	install -m 644 "$LBX_TPL/luckybx-tune.service" /etc/systemd/system/luckybx-tune.service
	systemctl daemon-reload
	systemctl enable -q luckybx-tune
}

# --- панель и меню при входе в терминал --------------------------------------------------------------
LOGIN_HOOK=/etc/profile.d/luckybx.sh

# server_panel: короткая сводка для шапки главного меню, строки в PANEL_LINES. Сайты опрашиваются разом, чтобы панель не ждала по очереди.
server_panel() {
	local ip down=() s u d c tmp ok=0 bad=() lvl key text n=0 when
	ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}')
	PANEL_LINES=()
	PANEL_LINES+=("$OS_NAME, $(hostname -f 2>/dev/null), ${ip:-нет IPv4}")
	PANEL_LINES+=("Память: $(mem_text). Диск занят на $(df -P "$BX_HOME" 2>/dev/null | awk 'NR==2{print $5}')")
	for s in "${SERVICES[@]}"; do
		for u in $(service_units "$s"); do
			service_installed "$u" && systemctl is-enabled -q "$u" 2>/dev/null && ! systemctl is-active -q "$u" && down+=("$u")
		done
	done
	if ((${#down[@]})); then PANEL_LINES+=("${UI_R}Не работают: ${down[*]}${UI_NC}"); else PANEL_LINES+=("Службы: все работают"); fi
	tmp=$(mktemp)
	for d in $(site_list); do
		[[ "$(site_get "$d" DISABLED)" == y ]] && continue
		{ echo "$d $(curl -s -o /dev/null -m 3 -w '%{http_code}' -H "Host: $d" http://127.0.0.1/ 2>/dev/null)" >>"$tmp"; } &
	done
	wait
	while read -r d c; do
		if [[ "$c" =~ ^[23] ]]; then ((ok++)); else bad+=("$d ${c/000/не отвечает}"); fi
	done < <(sort "$tmp")
	rm -f "$tmp"
	if ((ok + ${#bad[@]} == 0)); then PANEL_LINES+=("Сайтов пока нет")
	else
		PANEL_LINES+=("Сайты: отвечают $ok из $((ok + ${#bad[@]}))")
		for d in "${bad[@]}"; do PANEL_LINES+=("${UI_R}  $d${UI_NC}"); done
	fi
	# что нашла последняя плановая проверка (службы и ответы сайтов выше уже свежие)
	if [[ -s "$MAINT_STATE" ]]; then
		when=$(date -r "$MAINT_STATE" +%H:%M)
		while IFS='|' read -r lvl key text; do
			[[ "$key" == svc:* || "$key" == http:* ]] && continue
			((n++ < 5)) || continue
			case "$lvl" in
				crit) PANEL_LINES+=("${UI_R}! $text${UI_NC}") ;;
				warn) PANEL_LINES+=("${UI_Y}! $text${UI_NC}") ;;
				*) PANEL_LINES+=("i $text") ;;
			esac
		done <"$MAINT_STATE"
		((n > 5)) && PANEL_LINES+=("и ещё $((n - 5)), всё: luckybx check (проверка в $when)")
	fi
	return 0
}

# login_menu [on|off]: при входе root в терминал показывать панель и меню, как у BitrixVM
# --- язык программы: русский или английский -------------------------------------
lang_now() { conf_get LBX_LANG ru; }
lang_name() { [[ "$(lang_now)" == en ]] && echo English || echo русский; }
# английские файлы есть в выпусках; в копии из репозитория их может не быть
lang_ready() { [[ -f "$LBX_CODE/lang/en/luckybx" ]]; }
lang_set() { # lang_set ru|en
	conf_set LBX_LANG "$1"
	# итог последней проверки показан в меню: повторяем её уже на новом языке
	[[ ! -f "$MAINT_STATE" ]] || systemctl restart --no-block luckybx-check.service 2>/dev/null || true
}
lang_cmd() { # lang_cmd [ru|en]
	case "${1:-}" in
		"") lang_name; return 0 ;;
		ru|en) ;;
		*) ui_error "Нужно: luckybx lang [ru|en]"; return 1 ;;
	esac
	if [[ "$1" == en ]] && ! lang_ready; then ui_error "В этой копии нет английских файлов, они есть в выпусках LuckyBX"; return 1; fi
	lang_set "$1"
	if [[ "$1" == en ]]; then ui_success "Language: English"; else ui_success "Язык: русский"; fi
}

login_menu() {
	case "${1:-}" in
		"") [[ -f "$LOGIN_HOOK" ]] && echo "  меню при входе root в терминал: включено" || echo "  меню при входе root в терминал: выключено" ;;
		on)
			cat >"$LOGIN_HOOK" <<'HOOK'
# LuckyBX: панель и меню при входе root в терминал. Выключить: luckybx server login-menu off
# Только для живого терминала: scp, sftp и команды по ssh сюда не попадают.
if [ "$(id -u)" = 0 ] && [ -t 0 ] && [ -t 1 ] && [ -z "${LUCKYBX_LOGIN:-}" ] && [ -x /usr/local/bin/luckybx ]; then
	case $- in *i*) LUCKYBX_LOGIN=1; export LUCKYBX_LOGIN; /usr/local/bin/luckybx login ;; esac
fi
HOOK
			chmod 644 "$LOGIN_HOOK"; conf_set LBX_LOGIN_MENU y
			ui_success "При входе root в терминал откроется меню LuckyBX" ;;
		off) rm -f "$LOGIN_HOOK"; conf_set LBX_LOGIN_MENU n; ui_success "Меню при входе выключено, вызвать его: luckybx" ;;
		*) ui_error "Нужно: luckybx server login-menu [on|off]"; return 1 ;;
	esac
}
