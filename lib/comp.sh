#!/bin/bash
# Компоненты сервера. У каждого одно и то же: состояние, включить, выключить.
# Включение ставит и настраивает (тем же этапом, что установщик), выключение останавливает,
# но ничего не удаляет: включить обратно можно без повторной загрузки.

COMPS=(push cache search sphinx apache mail firewall protect autotune monitor)
declare -A COMP_TITLE=(
	[push]="Push-сервер: чаты, уведомления и счётчики в реальном времени"
	[cache]="Redis под кеш сайтов"
	[apache]="Apache за nginx: для сайтов, которым нужен .htaccess (включается у сайта опцией apache)"
	[search]="Поиск OpenSearch: морфология, поиск по документам; нужно от 4 ГБ памяти"
	[sphinx]="Поиск Sphinx: отдельная программа, работает на сервере с 2 ГБ памяти"
	[mail]="Почта: отправка писем с сайтов через локальный postfix"
	[firewall]="Файрвол: наружу открыты только SSH, 80 и 443"
	[protect]="Защита от подбора паролей: блокировка адресов, которые подбирают пароль к сайтам и SSH"
	[monitor]="Проверка сервера каждые 15 минут, ночное обслуживание и уведомления (luckybx notify)"
	[autotune]="Автонастройка: при загрузке настройки PHP, базы и кеша пересчитываются под память и ядра"
)

comp_fw_service() { [[ $OS_FAMILY == el ]] && echo firewalld || echo ufw; }

# comp_state ИМЯ -> y | n
comp_state() {
	case "$1" in
		push) systemctl is-active -q push-server@sub-8010 && echo y || echo n ;;
		mail) systemctl is-active -q postfix && echo y || echo n ;;
		cache) systemctl is-active -q redis-cache && echo y || echo n ;;
		search) systemctl is-active -q opensearch && echo y || echo n ;;
		sphinx) systemctl is-active -q "$SPHINX_UNIT" && echo y || echo n ;;
		protect) systemctl is-active -q fail2ban && echo y || echo n ;;
		apache) systemctl is-active -q "$(apache_service)" && echo y || echo n ;;
		monitor) systemctl is-enabled -q luckybx-check.timer 2>/dev/null && echo y || echo n ;;
		autotune) [[ "$(conf_get LBX_AUTOTUNE y)" == y ]] && systemctl is-enabled -q luckybx-tune 2>/dev/null && echo y || echo n ;;
		firewall)
			if [[ $OS_FAMILY == el ]]; then systemctl is-active -q firewalld && echo y || echo n
			else ufw status 2>/dev/null | grep -q '^Status: active' && echo y || echo n; fi ;;
	esac
}

# comp_bx_sites КОМАНДА ОПИСАНИЕ: выполнить команду bxtool на всех сайтах с установленным Битриксом
comp_bx_sites() {
	local d out
	for d in $(site_list); do
		[[ -n "$(site_get "$d" FINISHED)" && -z "$(site_link "$d")" ]] || continue
		if [[ $1 == finish ]]; then
			site_finish "$d" >/dev/null && ui_success "$d: $2" || ui_warn "$d: не получилось, подробности в $LBX_LOG"
			continue
		fi
		out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" "$(php_bin "$(site_get "$d" PHP)")" \
			"$LBX_CODE/tools/bxtool.php" "$1" 2>&1)
		[[ "$(tail -n 1 <<<"$out")" == ok ]] && ui_success "$d: $2" || { log "$d: $1: $out"; ui_warn "$d: не получилось, подробности в $LBX_LOG"; }
	done
	return 0
}

# после смены push: настройки push у сайтов, где Битрикс уже установлен
comp_push_sites() {
	local d mode="$1" out
	for d in $(site_list); do
		[[ -n "$(site_get "$d" FINISHED)" ]] || continue
		if [[ $mode == on ]]; then
			site_finish "$d" >/dev/null && ui_success "$d: push подключён" || ui_warn "$d: подключить push не удалось"
		else
			out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" "$(php_bin "$(site_get "$d" PHP)")" \
				"$LBX_CODE/tools/bxtool.php" pull-off 2>&1)
			[[ "$(tail -n 1 <<<"$out")" == ok ]] && ui_success "$d: push отключён в настройках сайта" || ui_warn "$d: не удалось отключить push в настройках сайта"
		fi
	done
}

comp_set() { # comp_set ИМЯ y|n
	local c="$1" v="$2"
	[[ -n "${COMP_TITLE[$c]:-}" ]] || { ui_error "Нет компонента «$c». Есть: ${COMPS[*]}"; return 1; }
	[[ "$(comp_state "$c")" == "$v" ]] && { ui_info "$c уже $([[ $v == y ]] && echo включён || echo выключен)"; return 0; }
	case "$c:$v" in
		push:y)
			conf_set LBX_PUSH y
			LBX_FORCE=1 run_stage push || { conf_set LBX_PUSH n; return 1; }
			sites_rebuild_nginx || return 1
			comp_push_sites on ;;
		push:n)
			# сначала сайты перестают ссылаться на push, потом убираем сам push
			comp_push_sites off
			conf_set LBX_PUSH n
			mv -f /etc/nginx/conf.d/01-luckybx-push.conf "$LBX_ETC/push-nginx.conf.off" 2>/dev/null
			if ! sites_rebuild_nginx; then
				conf_set LBX_PUSH y; mv -f "$LBX_ETC/push-nginx.conf.off" /etc/nginx/conf.d/01-luckybx-push.conf
				return 1
			fi
			systemctl disable -q --now push-server@sub-8010 push-server@pub-9010 ;;
		cache:y)
			systemctl enable -q --now redis-cache || return 1
			comp_bx_sites finish "кеш в Redis" ;;
		cache:n)
			comp_bx_sites cache-off "кеш в файлах"
			systemctl disable -q --now redis-cache ;;
		search:y)
			if (($(mem_mb) < OS_MIN_MEM)); then
				ui_warn "На сервере $(mem_mb) МБ памяти. OpenSearch занимает около 800 МБ, ему нужно от 4 ГБ."
				[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Всё равно включить?" n || { ui_cancel; return; }
			fi
			conf_set LBX_SEARCH y
			LBX_FORCE=1 run_stage search || { conf_set LBX_SEARCH n; return 1; }
			ui_info "Поиск включается для каждого сайта отдельно: luckybx site search ДОМЕН opensearch" ;;
		search:n)
			local sd
			for sd in $(site_list); do [[ "$(site_search_engine "$sd")" == opensearch && -z "$(site_link "$sd")" ]] || continue
				# пока хоть один сайт ищет через OpenSearch, выключать его нельзя: поиск на сайте начнёт падать
				site_search_run "$sd" bitrix || { ui_error "$sd не перешёл на встроенный поиск, OpenSearch оставляю. Подробности: $(site_search_log "$sd")"; return 1; }
				ui_success "$sd: поиск встроенный"
			done
			systemctl disable -q --now opensearch
			conf_set LBX_SEARCH n ;;
		sphinx:y)
			conf_set LBX_SPHINX y
			LBX_FORCE=1 run_stage sphinx || { conf_set LBX_SPHINX n; return 1; }
			ui_info "Поиск включается для каждого сайта отдельно: luckybx site search ДОМЕН sphinx" ;;
		sphinx:n)
			local sd
			for sd in $(site_list); do
				[[ -z "$(site_link "$sd")" ]] && site_sphinx_ours "$sd" || continue
				site_search_run "$sd" bitrix || { ui_error "$sd не перешёл на встроенный поиск, Sphinx оставляю. Подробности: $(site_search_log "$sd")"; return 1; }
				ui_success "$sd: поиск встроенный"
			done
			systemctl disable -q --now "$SPHINX_UNIT"
			conf_set LBX_SPHINX n ;;
		mail:y) conf_set LBX_MAIL y; LBX_FORCE=1 run_stage mail || return 1 ;;
		mail:n) conf_set LBX_MAIL n; systemctl disable -q --now postfix ;;
		firewall:y) conf_set LBX_FIREWALL y; LBX_FORCE=1 run_stage firewall || return 1 ;;
		protect:y) conf_set LBX_PROTECT y; LBX_FORCE=1 run_stage protect || return 1 ;;
		protect:n) conf_set LBX_PROTECT n; systemctl disable -q --now fail2ban ;;
		monitor:y) conf_set LBX_MONITOR y; maint_units_install ;;
		monitor:n) conf_set LBX_MONITOR n; systemctl disable -q --now luckybx-check.timer luckybx-maint.timer ;;
		autotune:y) conf_set LBX_AUTOTUNE y; tune_unit_install ;;
		autotune:n) conf_set LBX_AUTOTUNE n ;;
		apache:y) conf_set LBX_APACHE y; LBX_FORCE=1 run_stage apache || return 1
			ui_info "Сайт переводится на Apache отдельно: luckybx site option ДОМЕН apache on" ;;
		apache:n)
			[[ -z "$(apache_sites)" ]] || { ui_error "Apache нужен сайтам: $(apache_sites | xargs). Сначала: luckybx site option ДОМЕН apache off"; return 1; }
			conf_set LBX_APACHE n; systemctl disable -q --now "$(apache_service)" ;;
		firewall:n)
			conf_set LBX_FIREWALL n
			if [[ $OS_FAMILY == el ]]; then systemctl disable -q --now firewalld; else ufw --force disable >/dev/null; fi ;;
	esac
	event component "" ok "компонент $c = $v"
	ui_success "${COMP_TITLE[$c]%%:*}: $([[ $v == y ]] && echo включён || echo выключен)"
}

comp_list() {
	local c
	for c in "${COMPS[@]}"; do
		printf '  %-9s %-5s %s\n' "$c" "$([[ "$(comp_state "$c")" == y ]] && echo вкл || echo выкл)" "${COMP_TITLE[$c]}"
	done
}
