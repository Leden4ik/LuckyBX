#!/bin/bash
# Обновления Битрикса с сервера обновлений вендора, без браузера.
#   luckybx site update ДОМЕН          поставить всё фоном (служба systemd), журнал в logs/update.log
#   luckybx site update ДОМЕН check    сколько обновлений доступно
#   luckybx site update ДОМЕН status   идёт ли обновление и что уже поставлено
# Внутри тот же клиент обновлений ядра, что у мастера установки и у кнопки в админке.

site_update_unit() { echo "luckybx-update-$(site_id "$1")"; }
site_update_log() { echo "$(site_base "$1")/logs/update.log"; }

site_update_bx() { # site_update_bx ДОМЕН [check]
	local d="$1"
	runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" \
		"$(php_bin "$(site_get "$d" PHP)")" -d memory_limit=1024M "$LBX_CODE/tools/bxtool.php" update ${2:+"$2"} 2>&1
}

site_update() {
	local d="${1:-}" act="${2:-start}" unit out
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -z "$(site_link "$d")" ]] || { ui_error "$d работает на ядре $(site_link "$d"): обновляется основной сайт"; return 1; }
	[[ -f "$(site_base "$d")/www/bitrix/.settings.php" ]] || { ui_error "На $d нет установленного Битрикса"; return 1; }
	unit=$(site_update_unit "$d")
	case "$act" in
		check)
			out=$(site_update_bx "$d" check)
			sed '$d' <<<"$out" | sed 's/^/  /'
			[[ "$(tail -n 1 <<<"$out")" == ok ]] || { ui_error "$(tail -n 1 <<<"$out")"; return 1; } ;;
		status)
			if systemctl is-active -q "$unit"; then ui_info "Обновление идёт (с $(systemctl show -p ActiveEnterTimestamp --value "$unit"))"
			else ui_info "Обновление сейчас не идёт. Последнее: $(site_get "$d" UPDATE_STATE нет)"; fi
			[[ -f "$(site_update_log "$d")" ]] && tail -n 8 "$(site_update_log "$d")" | sed 's/^/  /' ;;
		start)
			systemctl is-active -q "$unit" && { ui_info "Обновление уже идёт: luckybx site update $d status"; return 0; }
			site_update_dump "$d" || return 1
			: >"$(site_update_log "$d")"
			# отдельной службой: обновление переживёт закрытие SSH и не зависит от этого терминала
			systemd-run --quiet --unit="$unit" --description="LuckyBX: обновление Битрикса на $d" \
				--property=Nice=5 --setenv=NO_COLOR=1 /usr/local/bin/luckybx --yes site update "$d" run \
				|| { ui_error "Не удалось запустить обновление"; return 1; }
			conf_set UPDATE_STATE "идёт с $(date '+%F %H:%M')" "$(site_conf "$d")"
			event bitrix.update "$d" info "сайт $d: обновление Битрикса запущено"
			ui_success "Обновление запущено фоном. Ход: luckybx site update $d status (журнал $(site_update_log "$d"))" ;;
		run) site_update_run "$d" ;;
		*) ui_error "Нужно: luckybx site update $d [check|status]"; return 1 ;;
	esac
}

# дамп базы перед обновлением: обновления меняют структуру таблиц
site_update_dump() {
	local d="$1" dump
	dump="$(site_base "$d")/backup/before-update-$(date +%Y%m%d-%H%M%S).sql.gz"
	ui_step "Сайт $d: дамп базы перед обновлением"
	db_dump_db "$(site_get "$d" DB_NAME)" --single-transaction --quick | gzip >"$dump"
	[[ ${PIPESTATUS[0]} -eq 0 ]] || { ui_error "Дамп не получился, обновление не запускаю"; rm -f "$dump"; return 1; }
	chown "$BX_USER:$BX_USER" "$dump"; chmod 600 "$dump"
}

# сама работа, запускается службой: несколько попыток, если сервер обновлений обрывает связь
site_update_run() {
	local d="$1" lf i rc=1 t0
	lf=$(site_update_log "$d"); t0=$(date +%s)
	for i in 1 2 3 4 5; do
		echo "== попытка $i, $(date '+%F %H:%M:%S')" >>"$lf"
		site_update_bx "$d" >>"$lf"
		if [[ "$(tail -n 1 "$lf")" == ok ]]; then rc=0; break; fi
		# обрыв связи или занятый сервер вендора: подождать и продолжить с того же места
		grep -qiE 'timed out|соединени|connect|временно|503|502' <(tail -n 3 "$lf") || break
		sleep 60
	done
	if ((rc == 0)); then
		echo "== обновления поставлены за $(( ($(date +%s) - t0) / 60 )) мин, проверяю структуру базы" >>"$lf"
		site_dbfix "$d" >>"$lf" 2>&1 || echo "структуру базы исправить не удалось" >>"$lf"
		conf_set UPDATE_STATE "готово $(date '+%F %H:%M')" "$(site_conf "$d")"
		# число обновлений в проверке и меню: иначе до ночи показывалось бы прежнее
		conf_set UPDATES "$(site_update_bx "$d" check 2>/dev/null | grep -oP '^модулей с обновлениями: \K[0-9]+' || echo 0)" "$(site_conf "$d")"
		event bitrix.update "$d" ok "сайт $d: обновление Битрикса закончено"
	else
		conf_set UPDATE_STATE "ошибка $(date '+%F %H:%M'), см. $lf" "$(site_conf "$d")"
		event bitrix.update "$d" fail "сайт $d: обновление Битрикса не прошло, $lf"
	fi
	return $rc
}
