#!/bin/bash
# Резервные копии сайтов, восстановление и клонирование.
# Копия: <сайт>/backup/<ГГГГММДД-ЧЧММСС>/{db.sql.gz, files.tar.gz, site.conf, info.txt}

# что не нужно в копии: кеши, временные файлы, сами копии
# страницы композита не нужны, а его флаг и настройки (html_pages/.enabled и .config.php) нужны
BACKUP_EXCLUDES=(
	./bitrix/cache ./bitrix/managed_cache ./bitrix/stack_cache './bitrix/html_pages/*/*' ./bitrix/tmp
	./bitrix/backup ./upload/tmp ./upload/resize_cache
)

backup_dir() { echo "$(site_base "$1")/backup"; }
# сжатие: zstd в несколько потоков в разы быстрее gzip; без него gzip -1
bk_ext() { command -v zstd >/dev/null && echo zst || echo gz; }
bk_pack() { if command -v zstd >/dev/null; then zstd -q -T0 -3; else gzip -1; fi; }
# дамп базы: --rsyncable, чтобы в копии на другом сервере совпавшие части не отправлялись заново
bk_pack_db() {
	if command -v zstd >/dev/null; then zstd -q -T0 -3 --rsyncable
	elif gzip --help 2>&1 | grep -F -- --rsyncable >/dev/null; then gzip -1 --rsyncable
	else gzip -1; fi
}
bk_unpack() { case "$1" in *.zst) zstd -q -dc "$1" ;; *) gunzip -c "$1" ;; esac; }
bk_file() { local f; for f in "$1/$2.zst" "$1/$2.gz"; do [[ -f "$f" ]] && { echo "$f"; return 0; }; done; return 1; }
backup_list_ids() { local d; d=$(backup_dir "$1"); ls -1 "$d" 2>/dev/null | grep -E '^[0-9]{8}-[0-9]{6}' | sort; return 0; }

# backup_run ДОМЕН [метка]: копия одного сайта; печатает путь к копии в BACKUP_LAST
backup_run() {
	local d="$1" tag="${2:-}" base dir id db t0 ex=() e keep
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	base=$(site_base "$d"); db=$(site_get "$d" DB_NAME)
	id="$(date +%Y%m%d-%H%M%S)${tag:+-$tag}"; dir="$(backup_dir "$d")/$id"
	install -d -o "$BX_USER" -g "$BX_USER" -m 750 "$(backup_dir "$d")"
	install -d -m 700 "$dir"
	t0=$SECONDS
	ui_step "Копия $d: база $db"
	if [[ -n "$db" ]]; then
		db_dump_db "$db" --single-transaction --quick --routines --triggers --skip-dump-date | bk_pack_db >"$dir/db.sql.$(bk_ext)"
		[[ ${PIPESTATUS[0]} -eq 0 ]] || { ui_error "Дамп базы не получился"; event backup.create "$d" fail "копия $d: дамп базы не получился"; rm -rf "$dir"; return 1; }
	fi
	ui_step "Копия $d: файлы"
	for e in "${BACKUP_EXCLUDES[@]}"; do ex+=(--exclude="$e"); done
	# у связанного сайта ядро чужое: берём только его собственные файлы, ссылки остаются ссылками
	tar -C "$base/www" "${ex[@]}" -cf - . 2>>"$LBX_LOG" | bk_pack >"$dir/files.tar.$(bk_ext)"
	local ps=("${PIPESTATUS[@]}")
	# код 1: файл менялся или исчез, пока его читали, на живом сайте это обычное дело; ошибки начинаются с 2
	if ((ps[0] > 1 || ps[1] != 0)); then
		ui_error "Архив файлов не получился, подробности в $LBX_LOG"; event backup.create "$d" fail "копия $d: архив файлов не получился"; rm -rf "$dir"; return 1
	fi
	cp -p "$(site_conf "$d")" "$dir/site.conf"
	[[ -f "/etc/nginx/luckybx/$d.custom.conf" ]] && cp -p "/etc/nginx/luckybx/$d.custom.conf" "$dir/nginx.custom.conf"
	{
		echo "site=$d"
		echo "date=$(date '+%F %T')"
		echo "php=$(site_get "$d" PHP)"
		echo "db=$db"
		echo "link=$(site_link "$d")"
		echo "luckybx=$LBX_VERSION"
	} >"$dir/info.txt"
	chmod 600 "$dir"/*
	BACKUP_LAST="$dir"
	event backup.create "$d" ok "копия $d: $dir, $(du -sh "$dir" | cut -f1), $((SECONDS - t0)) с"
	ui_success "Копия $d: $(du -sh "$dir" | cut -f1) за $((SECONDS - t0)) с, $dir"
	# старые копии: оставляем последние N, страховочные перед восстановлением не трогаем
	keep=$(conf_get LBX_BACKUP_KEEP 7)
	backup_list_ids "$d" | grep -v -- '-before-' | head -n -"$keep" | while read -r e; do
		rm -rf "$(backup_dir "$d")/$e"; event backup.expire "$d" info "копия $d/$e удалена по сроку"
	done
	return 0
}

backup_run_all() {
	local d bad=0
	for d in $(site_list); do backup_run "$d" || bad=1; done
	return $bad
}

backup_list() {
	local d list id i sz
	if [[ -n "${1:-}" ]]; then list="$1"; else list=$(site_list); fi
	for d in $list; do
		echo "  $d"
		i=0
		while read -r id; do
			[[ -n "$id" ]] || continue
			i=$((i + 1))
			sz=$(du -sh "$(backup_dir "$d")/$id" 2>/dev/null | cut -f1)
			echo "    $id  $sz"
		done < <(backup_list_ids "$d")
		((i)) || echo "    копий нет"
	done
}

# --- восстановление -----------------------------------------------------------------------------
# backup_restore ДОМЕН [КОПИЯ]: вернуть сайт к копии. Перед этим страховочная копия текущего состояния.
backup_restore() {
	local d="$1" id="${2:-}" dir base db cur
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -n "$id" ]] || id=$(backup_list_ids "$d" | grep -v -- '-before-' | tail -n 1)
	dir="$(backup_dir "$d")/$id"
	[[ -n "$id" ]] && bk_file "$dir" files.tar >/dev/null || { ui_error "Нет копии «$id» у сайта $d. Список: luckybx backup list $d"; return 1; }
	base=$(site_base "$d"); db=$(site_get "$d" DB_NAME)
	if [[ "${LBX_YES:-0}" != 1 ]]; then
		ui_confirm "Вернуть сайт $d к копии $id? Текущее состояние сначала сохранится отдельной копией." n || { ui_cancel; return; }
	fi
	backup_run "$d" "before-restore" || { ui_error "Страховочная копия не получилась, восстановление не начинаю"; return 1; }
	cur="$BACKUP_LAST"
	if [[ -n "$db" ]] && bk_file "$dir" db.sql >/dev/null; then
		ui_step "Восстановление $d: база $db"
		backup_db_load "$db" "$(bk_file "$dir" db.sql)" || { ui_error "Импорт базы прервался. Текущее состояние лежит в $cur"; return 1; }
	fi
	ui_step "Восстановление $d: файлы"
	# прежние файлы не удаляем сразу: переносим рядом, пока новые не распакованы
	mv "$base/www" "$base/www.restore-old"
	install -d -o "$BX_USER" -g "$BX_USER" -m 755 "$base/www"
	if ! bk_unpack "$(bk_file "$dir" files.tar)" | tar -C "$base/www" -xf - 2>>"$LBX_LOG"; then
		rm -rf "$base/www"; mv "$base/www.restore-old" "$base/www"
		ui_error "Распаковка не удалась, файлы вернул как были"; return 1
	fi
	chown -R "$BX_USER:$BX_USER" "$base/www"
	rm -rf "$base/www.restore-old"
	backup_after_restore "$d"
	event backup.restore "$d" ok "сайт $d восстановлен из $id, страховочная копия $cur"
	ui_success "Сайт $d восстановлен из копии $id. Состояние до восстановления: $cur"
}

# backup_db_load БАЗА ФАЙЛ: заменить содержимое базы дампом
backup_db_load() {
	local ps
	db_cli -e "DROP DATABASE IF EXISTS \`$1\`; CREATE DATABASE \`$1\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;" || return 1
	bk_unpack "$2" | imp_sql_filter check | db_cli "$1"
	ps=("${PIPESTATUS[@]}")
	[[ ${ps[0]} -eq 0 && ${ps[1]} -eq 0 && ${ps[2]} -eq 0 ]]
}

# после возврата файлов и базы: в настройках из копии пароль базы и поиск могли быть другими
backup_after_restore() {
	local d="$1" out eng
	if [[ -z "$(site_link "$d")" && -f "$(site_base "$d")/www/bitrix/.settings.php" ]]; then
		out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" BXDBPASS="$(site_get "$d" DB_PASS)" \
			"$(php_bin "$(site_get "$d" PHP)")" "$LBX_CODE/tools/bxtool.php" db-password 2>&1)
		[[ "$(tail -n 1 <<<"$out")" == ok ]] || { log "восстановление $d: пароль базы: $out"; ui_warn "Пароль базы в настройках сайта не обновился: $(tail -n 1 <<<"$out")"; }
		for out in $(php_versions_installed); do systemctl reload "$(php_service "$out")" 2>/dev/null; done
		backup_flush_cache "$d"
		# индекс отдельного поиска собран по прежней базе, а таблицы из копии может уже не быть
		eng=$(site_search_engine "$d")
		case "$eng" in
			sphinx) site_sphinx_ours "$d" && { [[ "$(comp_state sphinx)" == y ]] && out=sphinx || out=bitrix; } || out="" ;;
			opensearch) [[ "$(comp_state search)" == y ]] && out=opensearch || out=bitrix ;;
			*) out="" ;;
		esac
		if [[ -n "$out" ]]; then
			ui_info "Поисковый индекс собирается заново, ход: luckybx site search $d"
			systemctl reset-failed "$(site_search_unit "$d")" 2>/dev/null
			systemd-run --quiet --unit="$(site_search_unit "$d")" --description="LuckyBX: поиск на $d" --property=Nice=5 --setenv=NO_COLOR=1 \
				/usr/local/bin/luckybx --yes site search "$d" run "$out" || ui_warn "Индекс не запустился: luckybx site search $d reindex"
		fi
	else
		backup_flush_cache "$d"
	fi
}

# site_redis_flush ДОМЕН: кеш сайта в Redis. Чистится и при удалении, и при создании сайта: иначе сайт с тем
# же именем возьмёт настройки прежнего, и Битрикс, например, напишет, что пробный период кончился.
site_redis_flush() {
	local sid
	# префикс тот же, что пишет bxtool.php: без обрезки до 40 знаков, как у site_id
	sid="${1//[^a-z0-9]/_}#01"
	if [[ -S $OS_CACHE_SOCK ]]; then
		os_redis_cli -s "$OS_CACHE_SOCK" --scan --pattern "${sid}*" 2>/dev/null \
			| xargs -r -n 500 "$(os_redis_name)-cli" -s "$OS_CACHE_SOCK" unlink >/dev/null 2>&1
	fi
	return 0
}

# кеш сайта после смены файлов и базы недействителен
backup_flush_cache() {
	local d="$1"
	site_redis_flush "$d"
	rm -rf "$(site_base "$d")/www/bitrix/managed_cache/"* "$(site_base "$d")/www/bitrix/cache/"* 2>/dev/null
	return 0
}

# --- клонирование -----------------------------------------------------------------------------
# site_clone ОТКУДА КУДА: новый сайт с копией файлов и базы. У копии свой кеш, свой cron,
# встроенный поиск вместо чужого индекса и новый домен в настройках сайтов Битрикса.
site_clone() {
	local src="${1,,}" dst="${2,,}" sb db src_db out ex=() e
	site_exists "$src" || { ui_error "Сайта $src нет"; return 1; }
	[[ -z "$(site_link "$src")" ]] || { ui_error "$src работает на ядре $(site_link "$src"): клонируйте основной сайт"; return 1; }
	[[ -f "$(site_base "$src")/www/bitrix/.settings.php" ]] || { ui_error "На $src нет установленного Битрикса, клонировать нечего"; return 1; }
	site_valid_domain "$dst" || { ui_error "«$dst» не похоже на доменное имя"; return 1; }
	site_exists "$dst" && { ui_error "Сайт $dst уже есть"; return 1; }
	site_add "$dst" --php "$(site_get "$src" PHP)" >/dev/null || { ui_error "Не удалось создать сайт $dst"; return 1; }
	sb=$(site_base "$src"); db=$(site_get "$dst" DB_NAME); src_db=$(site_get "$src" DB_NAME)
	ui_step "Клон $src → $dst: база"
	db_dump_db "$src_db" --single-transaction --quick --routines --triggers | db_cli "$db"
	[[ ${PIPESTATUS[0]} -eq 0 && ${PIPESTATUS[1]} -eq 0 ]] || { ui_error "Копирование базы не удалось"; return 1; }
	ui_step "Клон $src → $dst: файлы"
	for e in "${BACKUP_EXCLUDES[@]}"; do ex+=(--exclude="$e"); done
	tar -C "$sb/www" "${ex[@]}" -cf - . | tar -C "$(site_base "$dst")/www" -xf - || { ui_error "Копирование файлов не удалось"; return 1; }
	chown -R "$BX_USER:$BX_USER" "$(site_base "$dst")/www"
	ui_step "Клон $src → $dst: подключение к своей базе, свой кеш, поиск, домен"
	out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$dst")/www" BXDOMAIN="$dst" BXOLDDOMAIN="$src" \
		BXDB="$db" BXDBUSER="$(site_get "$dst" DB_USER)" BXDBPASS="$(site_get "$dst" DB_PASS)" \
		"$(php_bin "$(site_get "$dst" PHP)")" "$LBX_CODE/tools/bxtool.php" clone-fix 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" != ok ]]; then
		log "клон $dst: clone-fix: $out"; event site.clone "$dst" fail "клон $src → $dst: перенастройка не прошла"; ui_error "Перенастройка копии не прошла:"; sed 's/<[^>]*>//g' <<<"$out" | tail -n 5 >&2; return 1
	fi
	sed '$d' <<<"$out"
	conf_set FINISHED "$(date +%F)" "$(site_conf "$dst")"
	site_finish "$dst" >/dev/null || ui_warn "site finish для $dst не прошёл, запустите его вручную"
	event site.clone "$dst" ok "клон $src → $dst"
	ui_success "Сайт $dst — копия $src со своей базой, кешем и cron"
	ui_info "Копия тоже отправляет письма, через этот сервер. Если она для проверок, отключите отправку в настройках главного модуля."
}

# --- расписание: таймер systemd ------------------------------------------------------------------
backup_schedule() {
	local mode="${1:-}" at="${2:-03:30}"
	case "$mode" in
		on)
			[[ "$at" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || { ui_error "Время в виде ЧЧ:ММ, например 03:30"; return 1; }
			cat >/etc/systemd/system/luckybx-backup.service <<EOF
[Unit]
Description=LuckyBX: резервные копии сайтов

[Service]
Type=oneshot
Environment=NO_COLOR=1
ExecStart=/usr/local/bin/luckybx backup run --yes
Nice=10
IOSchedulingClass=idle
EOF
			cat >/etc/systemd/system/luckybx-backup.timer <<EOF
[Unit]
Description=LuckyBX: резервные копии сайтов каждый день

[Timer]
OnCalendar=*-*-* $at:00
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
EOF
			systemctl daemon-reload
			systemctl enable -q --now luckybx-backup.timer
			conf_set LBX_BACKUP_AT "$at"
			ui_success "Копии всех сайтов каждый день в $at, хранится последних $(conf_get LBX_BACKUP_KEEP 7)" ;;
		off)
			systemctl disable -q --now luckybx-backup.timer 2>/dev/null
			conf_set LBX_BACKUP_AT ""
			ui_success "Копии по расписанию выключены" ;;
		*)
			if systemctl is-enabled -q luckybx-backup.timer 2>/dev/null; then
				echo "  копии каждый день в $(conf_get LBX_BACKUP_AT), хранится последних $(conf_get LBX_BACKUP_KEEP 7)"
				echo "  следующий запуск: $(systemctl show luckybx-backup.timer -p NextElapseUSecRealtime --value 2>/dev/null)"
			else
				echo "  копии по расписанию выключены: luckybx backup schedule on 03:30"
			fi ;;
	esac
}
