#!/bin/bash
# Проверка сервера, обслуживание по расписанию и уведомления.
#   luckybx check                    что сейчас не так (службы, место, сайты, сертификаты, агенты, бэкапы)
#   luckybx maint run                ночное обслуживание: сессии, временные файлы, таблицы, обновления, сводка
#   luckybx notify ...               куда сообщать о проблемах: почта, Telegram
# Проверка идёт каждые 15 минут; сообщение уходит, только когда появилась новая проблема или старая ушла.

LBX_VAR="/var/lib/luckybx"
MAINT_STATE="$LBX_VAR/problems"

# maint_collect: печатает проблемы строками УРОВЕНЬ|КЛЮЧ|ТЕКСТ (crit, warn, info)
maint_collect() {
	local s u d code days n free pct f lf
	# службы, которые включены, но не работают; выключенные компонентом не трогаем
	for s in "${SERVICES[@]}"; do
		for u in $(service_units "$s"); do
			service_installed "$u" || continue
			systemctl is-enabled -q "$u" 2>/dev/null || continue
			systemctl is-active -q "$u" || echo "crit|svc:$u|служба $u не работает"
		done
	done
	# место на диске
	read -r free pct < <(df -Pk "$BX_HOME" | awk 'NR==2{print $4, 100 - $5}')
	if ((free < 2097152 || pct < 10)); then echo "crit|disk|на диске осталось $((free / 1024)) МБ ($pct%)"
	elif ((pct < 20)); then echo "warn|disk|на диске осталось $((free / 1024)) МБ ($pct%)"; fi
	# сертификаты Let's Encrypt продлевает таймер certbot
	if grep -qs 'CERT_TYPE="letsencrypt"' "$LBX_SITES"/*.conf; then
		systemctl is-active -q certbot.timer 2>/dev/null || systemctl is-active -q certbot-renew.timer 2>/dev/null \
			|| echo "crit|certbot|таймер продления сертификатов Let's Encrypt не работает"
	fi
	# письма, которые не уходят больше часа: чужой сервер отказывает или сайт попал в чёрный список
	if [[ -d /var/spool/postfix/deferred ]]; then
		n=$(find /var/spool/postfix/deferred -type f -mmin +60 2>/dev/null | wc -l)
		((n >= 5)) && echo "warn|mailq|писем не уходят больше часа: $n (причина в выводе mailq)"
	fi
	for d in $(site_list); do
		[[ "$(site_get "$d" DISABLED)" == y ]] && continue
		code=$(curl -sk -o /dev/null -m 20 -w '%{http_code}' --resolve "$d:443:127.0.0.1" "https://$d/" 2>/dev/null)
		[[ "$code" == 000 ]] && code=$(curl -s -o /dev/null -m 20 -w '%{http_code}' -H "Host: $d" http://127.0.0.1/ 2>/dev/null)
		case "$code" in
			000) echo "crit|http:$d|сайт $d не отвечает" ;;
			5*) echo "crit|http:$d|сайт $d отвечает ошибкой $code" ;;
		esac
		if [[ "$(site_get "$d" CERT_TYPE)" =~ ^(letsencrypt|own)$ ]]; then
			days=$(( ( $(date -d "$(openssl x509 -in "$(site_get "$d" CERT)" -noout -enddate 2>/dev/null | cut -d= -f2)" +%s 2>/dev/null || echo 0) - $(date +%s) ) / 86400 ))
			if ((days < 0)); then echo "crit|cert:$d|сертификат сайта $d истёк"
			elif ((days < 14)); then echo "crit|cert:$d|сертификат сайта $d истекает через $days дн."; fi
		fi
		[[ -z "$(site_link "$d")" && -n "$(site_get "$d" FINISHED)" ]] || continue
		if [[ "$(site_opt_get "$d" cron)" == y ]]; then
			# cron не работает: есть агенты, которым давно пора, а за час не выполнился ни один.
			# Одной просрочки мало: у периодических агентов следующий запуск считается от прошлого планового,
			# и агент с интервалом в секунду всегда выглядит просроченным, хотя выполняется каждую минуту.
			local t="\`$(site_get "$d" DB_NAME)\`.b_agent"
			n=$(db_cli -N -e "SELECT COUNT(*) FROM $t WHERE ACTIVE='Y' AND NEXT_EXEC < NOW() - INTERVAL 1 HOUR
				AND (SELECT MAX(LAST_EXEC) FROM $t) < NOW() - INTERVAL 1 HOUR" 2>/dev/null)
			((${n:-0} > 0)) && echo "crit|agents:$d|агенты сайта $d не выполняются больше часа, ждут $n: cron не работает"
			# агент, который падает при каждом запуске: Битрикс повторяет его и считает попытки
			n=$(db_cli -N -e "SELECT GROUP_CONCAT(CONCAT(MODULE_ID, ' ', SUBSTRING_INDEX(REPLACE(NAME, '::', ' '), '\\\\', -1)) SEPARATOR '; ')
				FROM $t WHERE ACTIVE='Y' AND RETRY_COUNT >= 3" 2>/dev/null)
			[[ -n "$n" && "$n" != NULL ]] && echo "warn|agentfail:$d|у сайта $d агенты падают при каждом запуске: $n"
		else
			echo "warn|cron:$d|агенты сайта $d не на cron: luckybx site option $d cron on"
		fi
		# поиск: выбран отдельный сервер, а его нет, значит поиск на сайте падает с ошибкой
		[[ "$(site_search_engine "$d")" == opensearch && "$(comp_state search)" != y ]] \
			&& echo "crit|search:$d|у сайта $d выбран поиск OpenSearch, а он не работает: luckybx comp search on или luckybx site search $d bitrix"
		if [[ "$(site_search_engine "$d")" == opensearch && "$(comp_state search)" == y ]] && site_search_os_stale "$d"; then
			echo "warn|searchtpl:$d|поиск OpenSearch на сайте $d работает без настроек LuckyBX или со старыми: luckybx site search $d reindex. Если не помогло, проверьте строки в $SEARCH_SYN"
		fi
		if site_sphinx_ours "$d"; then
			if [[ "$(comp_state sphinx)" != y ]] || ! sphinx_ready; then
				echo "crit|search:$d|у сайта $d выбран поиск Sphinx, а он не работает: сайт не может сохранять материалы. luckybx comp sphinx on или luckybx site search $d bitrix"
			elif ! sphinx_has "$(site_sphinx_name "$d")"; then
				echo "crit|search:$d|у сайта $d нет своей таблицы в Sphinx: luckybx site search $d reindex"
			elif site_sphinx_empty "$d"; then
				echo "crit|search:$d|у сайта $d таблица в Sphinx пустая, поиск ничего не находит: luckybx site search $d reindex"
			fi
		fi
		[[ "$(site_get "$d" SEARCH_STATE)" == ошибка* ]] && echo "warn|searchidx:$d|у сайта $d не собрался поисковый индекс: luckybx site search $d reindex"
		lf="$(site_base "$d")/logs/php-error.log"
		if [[ -f "$lf" ]]; then
			n=$(grep -cE "^\[($(date +%d-%b-%Y)|$(date -d yesterday +%d-%b-%Y)) .*PHP Fatal" "$lf" 2>/dev/null)
			((${n:-0} > 0)) && echo "warn|fatal:$d|у сайта $d фатальных ошибок PHP за сутки: $n ($lf)"
		fi
		# бэкапы по расписанию: свежая копия не старше полутора суток
		if systemctl is-enabled -q luckybx-backup.timer 2>/dev/null && ! site_young "$d"; then
			f=$(backup_list_ids "$d" | tail -n 1)
			if [[ -z "$f" ]] || (( $(date +%s) - $(date -d "${f:0:8} ${f:9:2}:${f:11:2}" +%s 2>/dev/null || echo 0) > 129600 )); then
				echo "warn|backup:$d|у сайта $d нет свежей резервной копии${f:+ (последняя $f)}"
			fi
		fi
		# обновления Битрикса: ночное обслуживание записывает число в настройки сайта
		n=$(site_get "$d" UPDATES 0)
		((n > 0)) && echo "info|updates:$d|для сайта $d есть обновления модулей: $n (luckybx site update $d)"
	done
	if systemctl is-enabled -q luckybx-backup.timer 2>/dev/null && [[ "$(systemctl show -p Result --value luckybx-backup.service 2>/dev/null)" =~ ^(exit-code|signal|timeout|core-dump)$ ]]; then
		echo "crit|backup-run|последний запуск резервного копирования упал: journalctl -u luckybx-backup -n 30"
	fi
	offsite_collect
	net_dns_collect
	net_ipv6_collect
	cloud_collect
	return 0
}

# luckybx check --json: то же для программ (кабинет, мониторинг). key — постоянный идентификатор
# проблемы, text — на языке программы. Код возврата как у обычного check: 1, если есть crit.
maint_check_json() {
	local out lvl key text items="" st=ok
	out=$(maint_collect)
	while IFS='|' read -r lvl key text; do
		[[ -n "$lvl" ]] || continue
		case "$lvl" in crit) st=crit ;; warn) [[ "$st" == ok ]] && st=warn ;; esac
		items+="${items:+,}{\"level\":$(json_str "$lvl"),\"key\":$(json_str "$key"),\"text\":$(json_str "$text")}"
	done <<<"$out"
	printf '{"luckybx":%s,"host":%s,"time":%s,"status":"%s","items":[%s]}
' 		"$(json_str "$LBX_VERSION")" "$(json_str "$(hostname -f 2>/dev/null || hostname)")" "$(json_str "$(date -Iseconds)")" "$st" "$items"
	[[ "$st" != crit ]]
}

# luckybx check: отчёт человеку
maint_check() {
	local out l lvl text crit=0
	out=$(maint_collect)
	echo
	if [[ -z "$out" ]]; then
		ui_success "Проблем не найдено: службы работают, места хватает, сайты отвечают"
	else
		while IFS='|' read -r lvl _ text; do
			case "$lvl" in
				crit) echo -e "  ${UI_R}✗${UI_NC} $text"; crit=1 ;;
				warn) echo -e "  ${UI_Y}!${UI_NC} $text" ;;
				*) echo -e "  ${UI_C}i${UI_NC} $text" ;;
			esac
		done <<<"$out"
	fi
	echo "  Уведомления: $(notify_where)"
	return $crit
}

# maint_notify_changes: сравнить с прошлой проверкой и сообщить о разнице
maint_notify_changes() {
	local now old new gone text k
	# каталог открыт на чтение: в нём же лежит acme/ для проверки Let's Encrypt, nginx должен пройти до файла
	install -d -m 755 "$LBX_VAR"
	now=$(maint_collect | sort -t'|' -k2,2 -u)
	old=$(cat "$MAINT_STATE" 2>/dev/null)
	(umask 077; printf '%s\n' "$now" | grep . >"$MAINT_STATE.tmp") || true
	mv -f "$MAINT_STATE.tmp" "$MAINT_STATE"
	new=$(comm -13 <(cut -d'|' -f2 <<<"$old" | grep . | sort) <(cut -d'|' -f2 <<<"$now" | grep . | sort))
	gone=$(comm -23 <(cut -d'|' -f2 <<<"$old" | grep . | sort) <(cut -d'|' -f2 <<<"$now" | grep . | sort))
	[[ -n "$new$gone" ]] || return 0
	text=""
	if [[ -n "$new" ]]; then
		text+="Новые проблемы:"$'\n'
		while read -r k; do text+="- $(grep -F "|$k|" <<<"$now" | head -n 1 | cut -d'|' -f3-)"$'\n'; done <<<"$new"
	fi
	if [[ -n "$gone" ]]; then
		text+="Исправилось:"$'\n'
		while read -r k; do text+="- $(grep -F "|$k|" <<<"$old" | head -n 1 | cut -d'|' -f3-)"$'\n'; done <<<"$gone"
	fi
	if [[ -n "$new" ]]; then
		while read -r k; do event check.problem "" fail "проверка: $(grep -F "|$k|" <<<"$now" | head -n 1 | cut -d'|' -f3-)"; done <<<"$new"
	fi
	if [[ -n "$gone" ]]; then
		while read -r k; do event check.fixed "" ok "проверка: исправилось: $(grep -F "|$k|" <<<"$old" | head -n 1 | cut -d'|' -f3-)"; done <<<"$gone"
	fi
	notify_configured || return 0   # некуда сообщать: это не сбой проверки
	notify_send "$(hostname -f): $( [[ -n "$new" ]] && echo "новые проблемы" || echo "проблемы ушли")" "$text"
}

# --- ночное обслуживание -------------------------------------------------------------------------
maint_run() {
	local d base n db t f
	log "обслуживание: начало"
	for d in $(site_list); do
		base=$(site_base "$d")
		# сессии старше суток: на Debian PHP их сам не удаляет (там это делает cron, но только в /var/lib/php)
		n=$(find "$base/tmp/sessions" -type f -name 'sess_*' -mmin +1440 -print -delete 2>/dev/null | wc -l)
		# временные файлы сайта старше двух дней (кроме сессий)
		find "$base/tmp" -mindepth 1 -type f -mtime +2 -not -path "$base/tmp/sessions/*" -delete 2>>"$LBX_LOG"
		# временные файлы Битрикса: он чистит их сам, здесь только забытые больше недели
		[[ -d "$base/bxtmp" ]] && find "$base/bxtmp" -mindepth 1 -type f -mtime +7 -delete 2>>"$LBX_LOG" \
			&& find "$base/bxtmp" -mindepth 1 -type d -empty -delete 2>>"$LBX_LOG"
		((n > 0)) && log "обслуживание: $d: удалено старых сессий $n"
		# дампы перед исправлением структуры и обновлением Битрикса: остаются три последних каждого вида
		for t in before-dbfix before-update; do
			ls -1 "$base/backup/$t-"*.sql.gz 2>/dev/null | sort -r | tail -n +4 | while read -r f; do
				rm -f -- "$f" && log "обслуживание: $d: удалён старый дамп $(basename "$f")"
			done
		done
		[[ -z "$(site_link "$d")" && -n "$(site_get "$d" FINISHED)" ]] || continue
		# по воскресеньям: таблицы, в которых больше 30% пустого места и больше 64 МБ. InnoDB перестраивает их без блокировки записи.
		if [[ "$(date +%u)" == 7 ]]; then
			db=$(site_get "$d" DB_NAME)
			for t in $(db_cli -N -e "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='$db' AND ENGINE='InnoDB'
				AND DATA_FREE > 67108864 AND DATA_FREE > 0.3 * (DATA_LENGTH + INDEX_LENGTH)" 2>/dev/null); do
				db_cli -e "OPTIMIZE TABLE \`$db\`.\`$t\`" >/dev/null 2>&1 && log "обслуживание: $d: таблица $t перестроена"
			done
		fi
		# раз в месяц все таблицы, как «Оптимизация БД» в админке: панель производительности ждёт её не реже раза в 31 день
		maint_dboptimize "$d"
		# обновления Битрикса: только узнать, сколько; ставит человек (luckybx site update)
		n=$(site_update_bx "$d" check 2>/dev/null | grep -oP '^модулей с обновлениями: \K[0-9]+')
		[[ -n "$n" ]] && conf_set UPDATES "$n" "$(site_conf "$d")"
	done
	maint_notify_changes
	# по понедельникам сводка, даже если всё хорошо: так видно, что уведомления доходят
	[[ "$(date +%u)" == 1 ]] && notify_configured && notify_send "$(hostname -f): сводка за неделю" "$(maint_summary)"
	event maint "" ok "обслуживание: конец"
	return 0
}

# maint_dboptimize ДОМЕН [force]: проверка, оптимизация и анализ всех таблиц сайта, если с прошлого раза прошло 28 дней
maint_dboptimize() {
	local d="$1" last free out
	last=$(site_get "$d" DB_OPTIMIZED)
	if [[ "${2:-}" != force && -n "$last" ]] && (($(date +%s) - $(date -d "$last" +%s 2>/dev/null || echo 0) < 28 * 86400)); then return 0; fi
	free=$(df -P -B1 "$(db_cli -N -e 'select @@datadir' 2>/dev/null || echo /var/lib/mysql)" 2>/dev/null | awk 'NR==2{print $4}')
	out=$(runuser -u "$BX_USER" -- env BXROOT="$(site_base "$d")/www" BXDOMAIN="$d" BXDBFREE="${free:-0}" \
		"$(php_bin "$(site_get "$d" PHP)")" "$LBX_CODE/tools/bxtool.php" dboptimize 2>&1)
	if [[ "$(tail -n 1 <<<"$out")" == ok ]]; then
		conf_set DB_OPTIMIZED "$(date +%F)" "$(site_conf "$d")"
		log "обслуживание: $d: $(sed '$d' <<<"$out" | tr -s ' \n' ' ')"
	else
		log "обслуживание: $d: оптимизация таблиц не прошла: $out"
	fi
	return 0
}

maint_summary() {
	local d out
	out=$(maint_collect | cut -d'|' -f3-)
	echo "Сайтов: $(site_list | wc -l). Диск: свободно $(df -Ph "$BX_HOME" | awk 'NR==2{print $4}'). Память: доступно $(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo) МБ."
	for d in $(site_list); do echo "- $d: последняя копия $(backup_list_ids "$d" | tail -n 1 | grep . || echo нет)$(offsite_on && echo ", вне сервера $(site_get "$d" OFFSITE_AT нет)")"; done
	if [[ -n "$out" ]]; then echo "Сейчас:"; sed 's/^/- /' <<<"$out"; else echo "Проблем нет."; fi
}

# службы проверки и обслуживания: проверка каждые 15 минут, обслуживание ночью после бэкапов
maint_units_install() {
	cat >/etc/systemd/system/luckybx-check.service <<'EOF'
[Unit]
Description=LuckyBX: проверка сервера
[Service]
Type=oneshot
Environment=NO_COLOR=1
ExecStart=/usr/local/bin/luckybx maint check-notify
EOF
	cat >/etc/systemd/system/luckybx-check.timer <<'EOF'
[Unit]
Description=LuckyBX: проверка сервера каждые 15 минут
[Timer]
OnBootSec=5min
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
EOF
	cat >/etc/systemd/system/luckybx-maint.service <<'EOF'
[Unit]
Description=LuckyBX: ночное обслуживание
[Service]
Type=oneshot
Environment=NO_COLOR=1
Nice=10
IOSchedulingClass=idle
ExecStart=/usr/local/bin/luckybx maint run
EOF
	cat >/etc/systemd/system/luckybx-maint.timer <<'EOF'
[Unit]
Description=LuckyBX: ночное обслуживание
[Timer]
OnCalendar=*-*-* 04:40:00
RandomizedDelaySec=10m
Persistent=true
[Install]
WantedBy=timers.target
EOF
	# журналы PHP сайтов и свои: раз в неделю, восемь недель
	cat >/etc/logrotate.d/luckybx <<EOF
$BX_SITES_DIR/*/logs/*.log {
	su $BX_USER $BX_USER
	weekly
	rotate 8
	compress
	delaycompress
	missingok
	notifempty
	copytruncate
}
$LBX_LOG_DIR/*.log {
	monthly
	rotate 12
	compress
	delaycompress
	missingok
	notifempty
	copytruncate
}
EOF
	systemctl daemon-reload
	if [[ "$(conf_get LBX_MONITOR y)" == y ]]; then
		systemctl enable -q --now luckybx-check.timer luckybx-maint.timer
	fi
	return 0
}

# --- уведомления ---------------------------------------------------------------------------------
notify_configured() { [[ -n "$(conf_get LBX_NOTIFY_EMAIL)" || -n "$(conf_get LBX_TG_TOKEN)" ]]; }
notify_where() {
	local w=()
	[[ -n "$(conf_get LBX_NOTIFY_EMAIL)" ]] && w+=("почта $(conf_get LBX_NOTIFY_EMAIL)")
	[[ -n "$(conf_get LBX_TG_TOKEN)" ]] && w+=("Telegram")
	((${#w[@]})) && (IFS=,; echo "${w[*]}" | sed 's/,/, /g') || echo "не настроены (luckybx notify email АДРЕС или telegram ТОКЕН ЧАТ)"
}

# notify_send ТЕМА ТЕКСТ
notify_send() {
	local subj="$1" body="$2" to tok chat ok=1
	to=$(conf_get LBX_NOTIFY_EMAIL); tok=$(conf_get LBX_TG_TOKEN); chat=$(conf_get LBX_TG_CHAT)
	if [[ -n "$to" ]] && command -v sendmail >/dev/null; then
		printf 'To: %s\nSubject: =?UTF-8?B?%s?=\nMIME-Version: 1.0\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n%s\n' \
			"$to" "$(printf '[LuckyBX] %s' "$subj" | base64 -w0)" "$body" | sendmail -t && ok=0
	fi
	if [[ -n "$tok" && -n "$chat" ]]; then
		curl -fsS -m 20 -o /dev/null "https://api.telegram.org/bot$tok/sendMessage" \
			--data-urlencode "chat_id=$chat" --data-urlencode "text=LuckyBX, $subj"$'\n\n'"$body" && ok=0
	fi
	return $ok
}

# luckybx notify [email АДРЕС | telegram ТОКЕН ЧАТ | test | off]
notify_cmd() {
	case "${1:-}" in
		"") echo "  Уведомления: $(notify_where)" ;;
		email)
			[[ "${2:-}" =~ ^[^@[:space:]]+@([^@[:space:]]+\.[^@[:space:]]+|localhost)$ ]] || { ui_error "Нужен адрес почты: luckybx notify email admin@example.ru"; return 1; }
			conf_set LBX_NOTIFY_EMAIL "$2"
			ui_success "Уведомления на $2"
			ui_info "Письма уходят через postfix этого сервера. Если не приходят, проверьте спам и записи SPF домена сервера." ;;
		telegram)
			[[ -n "${2:-}" && -n "${3:-}" ]] || { ui_error "Нужно: luckybx notify telegram ТОКЕН_БОТА ID_ЧАТА (бота создаёт @BotFather, ID чата можно узнать у @userinfobot)"; return 1; }
			curl -fsS -m 20 -o /dev/null "https://api.telegram.org/bot$2/getMe" || { ui_error "Telegram не принял токен бота"; return 1; }
			conf_set LBX_TG_TOKEN "$2"; conf_set LBX_TG_CHAT "$3"
			ui_success "Уведомления в Telegram. Если сообщение не придёт, напишите боту /start." ;;
		test)
			notify_configured || { ui_error "Уведомления не настроены"; return 1; }
			notify_send "$(hostname -f): проверка уведомлений" "Если вы это читаете, уведомления работают."$'\n\n'"$(maint_summary)" \
				&& ui_success "Отправлено: $(notify_where)" || { ui_error "Отправить не получилось"; return 1; } ;;
		off) conf_set LBX_NOTIFY_EMAIL ""; conf_set LBX_TG_TOKEN ""; conf_set LBX_TG_CHAT ""; ui_success "Уведомления выключены" ;;
		*) ui_error "Нужно: luckybx notify [email АДРЕС | telegram ТОКЕН ЧАТ | test | off]"; return 1 ;;
	esac
}
