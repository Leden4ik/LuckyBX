#!/bin/bash
# Службы сервера понятными именами: остановить, запустить, перезапустить, посмотреть состояние.

SERVICES=(nginx apache php db redis cache push search sphinx mail cron)
declare -A SERVICE_TITLE=(
	[nginx]="nginx" [apache]="Apache за nginx" [php]="PHP-FPM (все версии)" [db]="база данных" [redis]="Redis основной"
	[cache]="Redis под кеш" [push]="push-сервер" [search]="OpenSearch" [sphinx]="Sphinx" [mail]="почта (postfix)" [cron]="cron"
)

# имена юнитов systemd для службы (у PHP и push их несколько)
service_units() {
	local v
	case "$1" in
		nginx) echo nginx ;;
		apache) apache_service ;;
		php) for v in $(php_versions_installed); do php_service "$v"; done ;;
		php8.[0-9]) php_installed "${1#php}" && php_service "${1#php}" ;;
		db) db_service ;;
		redis) os_redis_service ;;
		cache) echo redis-cache ;;
		push) echo push-server@sub-8010 push-server@pub-9010 ;;
		search) echo opensearch ;;
		sphinx) echo "$SPHINX_UNIT" ;;
		mail) echo postfix ;;
		cron) os_cron_service ;;
	esac
}

service_installed() { systemctl list-unit-files "$1.service" >/dev/null 2>&1 || systemctl cat "$1" >/dev/null 2>&1; }

service_list() {
	local s u st pad line
	for s in "${SERVICES[@]}"; do
		line=""
		for u in $(service_units "$s"); do
			service_installed "$u" || continue
			st=$(systemctl is-active "$u" 2>/dev/null)
			line+="$u: $([[ $st == active ]] && echo работает || echo "${st:-нет}")  "
		done
		[[ -n "$line" ]] || continue
		pad=$(ui_repeat ' ' $((22 - $(ui_vislen "${SERVICE_TITLE[$s]}"))))
		echo "  $(printf '%-7s' "$s") ${SERVICE_TITLE[$s]}$pad $line"
	done
}

# service_do start|stop|restart ИМЯ
service_do() {
	local act="$1" s="$2" units u bad=0
	units=$(service_units "$s")
	[[ -n "$units" ]] || { ui_error "Нет службы «$s». Есть: ${SERVICES[*]}, а также php8.3 и т. п."; return 1; }
	if [[ $act == stop && "${LBX_YES:-0}" != 1 ]]; then
		case "$s" in
			nginx|php|php8.*|db) ui_confirm "Остановить ${SERVICE_TITLE[$s]:-$s}? Сайты перестанут отвечать." n || { ui_cancel; return; } ;;
		esac
	fi
	for u in $units; do
		service_installed "$u" || continue
		if [[ $act == restart && $u == nginx ]]; then
			# перед перезапуском nginx проверяем конфиг: с ошибкой он не поднимется вовсе
			nginx -t >>"$LBX_LOG" 2>&1 || { ui_error "Конфиг nginx с ошибкой, перезапуск отменён (подробности в $LBX_LOG)"; bad=1; continue; }
		fi
		if systemctl "$act" "$u" 2>>"$LBX_LOG"; then
			ui_success "$u: $(case $act in start) echo запущена ;; stop) echo остановлена ;; *) echo перезапущена ;; esac)"
		else
			ui_error "$u: не получилось, подробности: journalctl -u $u -n 30"; bad=1
		fi
	done
	event service "" ok "служба $s: $act"
	return $bad
}

# --- доступ пользователя bitrix по SSH и SFTP ------------------------------------------------------
bitrix_password() {
	local p="${LBX_PASS:-}"
	if [[ -z "$p" ]]; then
		ui_password "Новый пароль пользователя $BX_USER"; p="$UI_PASSWORD"
		ui_password "Ещё раз"; [[ "$p" == "$UI_PASSWORD" ]] || { ui_error "Пароли не совпали"; return 1; }
	fi
	((${#p} >= 10)) || { ui_error "Пароль короче 10 символов"; return 1; }
	echo "$BX_USER:$p" | chpasswd || return 1
	event user.password "" ok "пароль пользователя $BX_USER изменён"
	ui_success "Пароль пользователя $BX_USER задан. Файлы сайтов: SFTP, логин $BX_USER, каталог $BX_SITES_DIR"
	if [[ "$(sshd -T 2>/dev/null | awk '$1=="passwordauthentication"{print $2}')" == no ]]; then
		ui_warn "Вход по паролю в SSH выключен в настройках сервера. Надёжнее добавить ключ: luckybx server bitrix-key"
	fi
}

bitrix_key() {
	local key="${1:-}" ak="$BX_HOME/.ssh/authorized_keys"
	if [[ -z "$key" ]]; then ui_input "Открытый ключ SSH (строка ssh-ed25519 … или ssh-rsa …)"; key="$UI_INPUT"; fi
	[[ "$key" =~ ^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+|sk-ssh-ed25519@openssh.com)\ [A-Za-z0-9+/=]+ ]] || { ui_error "Это не похоже на открытый ключ SSH"; return 1; }
	install -d -o "$BX_USER" -g "$BX_USER" -m 700 "$BX_HOME/.ssh"
	touch "$ak"; chown "$BX_USER:$BX_USER" "$ak"; chmod 600 "$ak"
	grep -qF "$key" "$ak" && { ui_info "Этот ключ уже добавлен"; return 0; }
	echo "$key" >>"$ak"
	event user.sshkey "" ok "ключ SSH добавлен пользователю $BX_USER"
	ui_success "Ключ добавлен. Вход: ssh $BX_USER@$(hostname -f), файлы сайтов в $BX_SITES_DIR"
}
