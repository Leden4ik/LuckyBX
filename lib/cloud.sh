#!/bin/bash
# Агент кабинета: luckybx cloud connect|status|off.
# Без connect ничего никуда не отправляется. Соединение открывает сам сервер, порты открывать не нужно.
# Пока только пульс: раз в минуту состояние сервера (как status --json) и новые события журнала.
# Если кабинет недоступен, события не теряются: отметка CLOUD_SINCE не двигается, при связи уходят все.

CLOUD_CONF="$LBX_ETC/cloud.conf"
CLOUD_URL_DEFAULT=""   # адрес кабинета, когда он появится; пока только --url
CLOUD_API="api/agent/v1"
CLOUD_MAX_EVENTS=500   # за один пульс, остальные уйдут следующими
CLOUD_LOCK="/run/luckybx-cloud.lock"

cloud_get() { conf_get "$1" "${2:-}" "$CLOUD_CONF"; }
cloud_set() { conf_set "$1" "$2" "$CLOUD_CONF"; }
cloud_on() { [[ -f "$CLOUD_CONF" && -n "$(cloud_get CLOUD_TOKEN)" ]]; }

# адрес кабинета: https, а http только на этот же сервер, для проверки
cloud_url_ok() {
	[[ "$1" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]] \
		|| [[ "$1" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]]
}

# cloud_post АДРЕС ПУТЬ ФАЙЛ_ТЕЛА [ТОКЕН]: ответ в CLOUD_BODY, код HTTP в CLOUD_HTTP (000: не дошло).
# Токен идёт через -K из файла-дескриптора, в списке процессов его не видно.
cloud_post() {
	local url="${1%/}" path="$2" body="$3" tok="${4:-}" out
	out=$(mktemp) || return 1
	CLOUD_HTTP=$(curl -sS -m 20 --connect-timeout 10 --proto =https,http -o "$out" -w '%{http_code}' \
		-K <(printf 'header = "Content-Type: application/json"\n'
			[[ -z "$tok" ]] || printf 'header = "Authorization: Bearer %s"\n' "$tok") \
		--data-binary @"$body" "$url/$CLOUD_API/$path" 2>"$out.err")
	CLOUD_HTTP=${CLOUD_HTTP:-000}
	CLOUD_BODY=$(head -c 65536 "$out")
	CLOUD_ERR=$(head -n 1 "$out.err" | head -c 300)
	rm -f "$out" "$out.err"
	[[ "$CLOUD_HTTP" == 2?? ]]
}

# понятная причина последней неудачи
cloud_why() {
	local msg
	msg=$(grep -oP '"error"\s*:\s*"\K[^"]{1,200}' <<<"$CLOUD_BODY" | head -n 1)
	case "$CLOUD_HTTP" in
		000) echo "нет связи${CLOUD_ERR:+: ${CLOUD_ERR#curl: }}" ;;
		401 | 403) echo "доступ не подтверждён (код $CLOUD_HTTP${msg:+, $msg})" ;;
		*) echo "ответ $CLOUD_HTTP${msg:+, $msg}" ;;
	esac
}

cloud_units_install() {
	cat >/etc/systemd/system/luckybx-cloud.service <<'EOF'
[Unit]
Description=LuckyBX: связь с кабинетом
After=network-online.target
[Service]
Type=oneshot
Environment=NO_COLOR=1 LBX_BY=auto
Nice=5
ExecStart=/usr/local/bin/luckybx cloud pulse
EOF
	cat >/etc/systemd/system/luckybx-cloud.timer <<'EOF'
[Unit]
Description=LuckyBX: связь с кабинетом раз в минуту
[Timer]
OnBootSec=1min
OnUnitActiveSec=1min
AccuracySec=5s
[Install]
WantedBy=timers.target
EOF
	systemctl daemon-reload
	systemctl enable --now luckybx-cloud.timer >/dev/null 2>&1
}

cloud_units_remove() {
	systemctl disable --now luckybx-cloud.timer >/dev/null 2>&1
	rm -f /etc/systemd/system/luckybx-cloud.service /etc/systemd/system/luckybx-cloud.timer
	systemctl daemon-reload
}

# luckybx cloud connect КОД [--url АДРЕС]
cloud_connect() {
	local code="" url="" body id tok os
	while (($#)); do
		case "$1" in
			--url) url="${2:-}"; shift ;;
			-*) ui_error "Неизвестный ключ: $1"; return 1 ;;
			*) code="$1" ;;
		esac
		shift
	done
	[[ "$code" =~ ^[A-Za-z0-9-]{6,64}$ ]] || { ui_error "Нужен код подключения из кабинета: luckybx cloud connect КОД"; return 1; }
	url="${url:-$CLOUD_URL_DEFAULT}"
	[[ -n "$url" ]] || { ui_error "Адрес кабинета пока не задан: luckybx cloud connect КОД --url https://АДРЕС"; return 1; }
	cloud_url_ok "$url" || { ui_error "Адрес кабинета: https://АДРЕС (http можно только на 127.0.0.1 для проверки)"; return 1; }
	if cloud_on; then
		ui_error "Сервер уже подключён к $(cloud_get CLOUD_URL). Сначала отключите: luckybx cloud off"
		return 1
	fi
	os=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-}")
	body=$(mktemp) || return 1
	printf '{%s,"code":%s,"os":%s}' "$(api_head)" "$(json_str "$code")" "$(json_str "$os")" >"$body"
	ui_step "Подключение к $url"
	if ! cloud_post "$url" connect "$body"; then
		rm -f "$body"
		ui_error "Кабинет не принял подключение: $(cloud_why)"
		return 1
	fi
	rm -f "$body"
	id=$(grep -oP '"server_id"\s*:\s*"\K[A-Za-z0-9._-]{1,64}' <<<"$CLOUD_BODY" | head -n 1)
	tok=$(grep -oP '"token"\s*:\s*"\K[A-Za-z0-9._-]{20,256}' <<<"$CLOUD_BODY" | head -n 1)
	[[ -n "$id" && -n "$tok" ]] || { ui_error "Кабинет ответил непонятно, подключение не сохранено"; return 1; }
	rm -f "$CLOUD_CONF"
	(umask 077; : >"$CLOUD_CONF")
	cloud_set CLOUD_URL "$url"
	cloud_set CLOUD_ID "$id"
	cloud_set CLOUD_TOKEN "$tok"
	cloud_set CLOUD_CONNECTED "$(date '+%F %T')"
	# события за последние сутки до подключения тоже уйдут: в кабинете сразу видно, что было
	cloud_set CLOUD_SINCE "$(($(date +%s) - 86400))"
	cloud_units_install
	event cloud.connect "" ok "кабинет: подключено к $url, номер сервера $id"
	ui_success "Подключено к $url, номер сервера $id"
	if cloud_pulse; then
		ui_success "Первые данные ушли, дальше раз в минуту"
	else
		ui_warn "Первые данные не ушли: $(cloud_get CLOUD_LAST_ERR). Агент будет пробовать раз в минуту"
	fi
	return 0
}

# luckybx cloud pulse: запускает таймер. Код 0 — данные приняты.
cloud_pulse() {
	cloud_on || return 0
	exec 9>"$CLOUD_LOCK"
	flock -n 9 || return 0   # прошлый пульс ещё идёт
	local url tok id since now ev last body rc=0
	url=$(cloud_get CLOUD_URL); tok=$(cloud_get CLOUD_TOKEN); id=$(cloud_get CLOUD_ID)
	since=$(cloud_get CLOUD_SINCE 0); now=$(date +%s)
	# события текущей секунды ещё могут дописываться: их возьмёт следующий пульс
	ev=$(ev_rows $((since + 1)) "" "$now" | head -n "$CLOUD_MAX_EVENTS")
	last=$(tail -n 1 <<<"$ev" | grep -oP '"ts":\K[0-9]+')
	body=$(mktemp) || return 1
	printf '{"server_id":%s,"status":%s,"events":[%s]}' "$(json_str "$id")" "$(api_status)" "$(paste -sd, - <<<"$ev")" >"$body"
	if cloud_post "$url" pulse "$body" "$tok"; then
		[[ -n "$last" ]] && cloud_set CLOUD_SINCE "$last"
		cloud_set CLOUD_LAST_OK "$(date '+%F %T')"
		[[ -z "$(cloud_get CLOUD_LAST_ERR)" ]] || { cloud_set CLOUD_LAST_ERR ""; event cloud.link "" ok "кабинет: связь восстановлена"; }
	else
		rc=1
		local why; why=$(cloud_why)
		# одно событие на обрыв, а не по одному в минуту
		[[ -n "$(cloud_get CLOUD_LAST_ERR)" ]] || event cloud.link "" fail "кабинет: $why"
		cloud_set CLOUD_LAST_ERR "$why ($(date '+%F %T'))"
		if [[ "$CLOUD_HTTP" == 401 || "$CLOUD_HTTP" == 403 ]]; then
			# кабинет отозвал доступ: дальше не стучимся, токен больше не нужен
			cloud_set CLOUD_TOKEN ""
			cloud_units_remove
			event cloud.revoked "" fail "кабинет отозвал доступ, агент остановлен"
		fi
	fi
	rm -f "$body"
	return $rc
}

cloud_status() {
	if ! cloud_on; then
		if [[ -f "$CLOUD_CONF" ]]; then
			ui_warn "Агент остановлен: $(cloud_get CLOUD_LAST_ERR)"
			echo "  Подключить заново: luckybx cloud off, потом luckybx cloud connect КОД"
		else
			ui_info "Кабинет не подключён, сервер никуда ничего не отправляет"
			echo "  Подключить: luckybx cloud connect КОД"
		fi
		return 0
	fi
	local err since n
	err=$(cloud_get CLOUD_LAST_ERR)
	since=$(cloud_get CLOUD_SINCE 0)
	n=$(ev_rows $((since + 1)) | wc -l)
	echo "Кабинет:           $(cloud_get CLOUD_URL)"
	echo "Номер сервера:     $(cloud_get CLOUD_ID)"
	echo "Подключён:         $(cloud_get CLOUD_CONNECTED)"
	echo "Последняя связь:   $(cloud_get CLOUD_LAST_OK "ещё не было")"
	echo "Таймер:            $(systemctl is-active luckybx-cloud.timer 2>/dev/null)"
	echo "Событий в очереди: $n"
	if [[ -n "$err" ]]; then ui_warn "Сейчас: $err"; else ui_success "Связь есть"; fi
	return 0
}

# luckybx cloud off: остановить агент и забыть подключение. Кабинету сообщаем, если он отвечает.
cloud_off() {
	if [[ ! -f "$CLOUD_CONF" ]]; then
		ui_info "Кабинет не подключён"
		return 0
	fi
	local url tok body
	url=$(cloud_get CLOUD_URL); tok=$(cloud_get CLOUD_TOKEN)
	if [[ -n "$tok" ]]; then
		body=$(mktemp) && printf '{"server_id":%s}' "$(json_str "$(cloud_get CLOUD_ID)")" >"$body"
		cloud_post "$url" disconnect "$body" "$tok" || ui_warn "Кабинет не ответил ($(cloud_why)), на сервере отключаю всё равно"
		rm -f "$body"
	fi
	cloud_units_remove
	rm -f "$CLOUD_CONF"
	event cloud.off "" info "кабинет: отключено от $url"
	ui_success "Отключено. Сервер больше ничего не отправляет"
}

# для luckybx check: связь с кабинетом пропала больше чем на 10 минут или агент остановлен
cloud_collect() {
	[[ -f "$CLOUD_CONF" ]] || return 0
	local err ok t
	err=$(cloud_get CLOUD_LAST_ERR)
	if [[ -z "$(cloud_get CLOUD_TOKEN)" ]]; then
		echo "warn|cloud|агент кабинета остановлен: ${err:-нет токена} (luckybx cloud status)"
		return 0
	fi
	[[ -n "$err" ]] || return 0
	ok=$(cloud_get CLOUD_LAST_OK "$(cloud_get CLOUD_CONNECTED)")
	t=$(date -d "$ok" +%s 2>/dev/null || echo 0)
	(($(date +%s) - t > 600)) && echo "warn|cloud|нет связи с кабинетом с ${ok:-подключения}: $err"
	return 0
}

cmd_cloud() {
	local sub="${1:-status}"; shift || true
	case "$sub" in
		connect) cloud_connect "$@" ;;
		status) cloud_status ;;
		off) cloud_off ;;
		pulse) cloud_pulse || true ;;   # обрыв связи виден в cloud status и в журнале событий, таймеру он не ошибка
		*) ui_error "Нужно: luckybx cloud connect КОД | status | off"; return 1 ;;
	esac
}
