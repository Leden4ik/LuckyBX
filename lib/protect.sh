#!/bin/bash
# Защита: подбор пароля (ограничение в nginx + блокировка в fail2ban), доступ к админке по адресам,
# фильтр активности модуля статистики Битрикса.

# --- доступ к /bitrix/admin/ по списку адресов -------------------------------------------------------
# адреса самого сервера разрешены всегда: «Проверка системы» и агенты ходят в админку с них
server_own_ips() { echo 127.0.0.1 ::1; hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^fe80' | grep .; return 0; }
site_admin_ips_all() { { server_own_ips; tr ' ' '\n' <<<"$(site_get "$1" ADMIN_IPS)"; } | grep . | sort -u; }

valid_ip_or_net() {
	local ip="${1%/*}" o
	if [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}(/([0-9]|[12][0-9]|3[0-2]))?$ ]]; then
		# каждое число адреса от 0 до 255
		IFS=. read -r -a o <<<"$ip"
		for ip in "${o[@]}"; do ((10#$ip <= 255)) || return 1; done
		return 0
	fi
	[[ "$1" =~ ^[0-9a-fA-F:]+(/[0-9]{1,3})?$ && "$1" == *:* ]]
}

site_admin_ip() { # site_admin_ip ДОМЕН [list|add АДРЕС|del АДРЕС|off]
	local d="$1" act="${2:-list}" ip="${3:-}" cur f
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	f=$(site_conf "$d"); cur=$(site_get "$d" ADMIN_IPS)
	case "$act" in
		list)
			if [[ -z "$cur" ]]; then echo "  /bitrix/admin/ открыт для всех адресов"
			else echo "  /bitrix/admin/ открыт только для: $cur (и для адресов самого сервера)"; fi
			return 0 ;;
		add)
			valid_ip_or_net "$ip" || { ui_error "«$ip» не похоже на адрес или сеть, например 203.0.113.5 или 203.0.113.0/24"; return 1; }
			[[ " $cur " == *" $ip "* ]] && { ui_info "$ip уже в списке"; return 0; }
			if [[ -z "$cur" ]]; then
				local me; me=$(echo "${SSH_CLIENT:-}" | awk '{print $1}')
				ui_warn "После этого админка $d откроется только с перечисленных адресов."
				[[ -n "$me" && "$me" != "$ip" ]] && ui_warn "Вы сейчас подключены с $me, его в списке нет. Добавьте и его, если заходите в админку отсюда."
				[[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Продолжить?" y || { ui_cancel; return; }
			fi
			conf_set ADMIN_IPS "$(echo $cur $ip)" "$f" ;;
		del)
			conf_set ADMIN_IPS "$(tr ' ' '\n' <<<"$cur" | grep -vx "$ip" | tr '\n' ' ' | xargs)" "$f" ;;
		off) conf_set ADMIN_IPS "" "$f" ;;
		*) ui_error "Нужно: luckybx site admin-ip $d [add АДРЕС | del АДРЕС | off]"; return 1 ;;
	esac
	site_apply_nginx "$d" || { conf_set ADMIN_IPS "$cur" "$f"; site_apply_nginx "$d"; return 1; }
	event site.admin_ip "$d" ok "сайт $d: доступ к админке: ${cur:-все} -> $(site_get "$d" ADMIN_IPS)"
	site_admin_ip "$d" list
}

# --- фильтр активности модуля статистики ------------------------------------------------------------
# Битрикс по умолчанию блокирует адрес на 5 минут после 15 запросов за 10 секунд. Офис за одним адресом
# или мобильный оператор могут упереться в это сами.
bx_opt() { # bx_opt ДОМЕН МОДУЛЬ ИМЯ [ЗНАЧЕНИЕ]
	runuser -u "$BX_USER" -- env BXROOT="$(site_base "$1")/www" BXDOMAIN="$1" "$(php_bin "$(site_get "$1" PHP)")" \
		"$LBX_CODE/tools/bxtool.php" opt "$2" "$3" ${4:+"$4"} 2>/dev/null | tail -n 1
}

site_activity() { # site_activity ДОМЕН [on|off|ЧИСЛО]
	local d="$1" act="${2:-}" on hits secs
	site_exists "$d" || { ui_error "Сайта $d нет"; return 1; }
	[[ -n "$(site_get "$d" FINISHED)" && -z "$(site_link "$d")" ]] || { ui_error "Настраивается на основном сайте с установленным Битриксом"; return 1; }
	on=$(bx_opt "$d" statistic DEFENCE_ON)
	[[ "$on" == "нет модуля" ]] && { ui_info "На $d не установлен модуль «Веб-аналитика», а фильтр активности есть только в нём"; return 0; }
	case "$act" in
		"") ;;
		on) bx_opt "$d" statistic DEFENCE_ON Y >/dev/null ;;
		off) bx_opt "$d" statistic DEFENCE_ON N >/dev/null ;;
		*)
			[[ "$act" =~ ^[0-9]+$ ]] && ((act >= 10)) || { ui_error "Порог: число запросов за 10 секунд, не меньше 10"; return 1; }
			bx_opt "$d" statistic DEFENCE_MAX_STACK_HITS "$act" >/dev/null
			bx_opt "$d" statistic DEFENCE_ON Y >/dev/null ;;
	esac
	[[ -n "$act" ]] && event site.protect "$d" ok "сайт $d: фильтр активности $act"
	on=$(bx_opt "$d" statistic DEFENCE_ON); hits=$(bx_opt "$d" statistic DEFENCE_MAX_STACK_HITS); secs=$(bx_opt "$d" statistic DEFENCE_STACK_TIME)
	if [[ "$on" == N ]]; then
		echo "  фильтр активности выключен"
	else
		echo "  фильтр активности включён: больше ${hits:-15} запросов за ${secs:-10} с с одного адреса — блокировка на $(bx_opt "$d" statistic DEFENCE_DELAY) с"
		((${hits:-15} < 40)) && echo "  при таком пороге офис за одним адресом или мобильный оператор могут заблокировать сами себя; разумно 60–100: luckybx site activity $d 80"
	fi
	return 0
}

# --- fail2ban: блокировка подбора пароля к сайтам и SSH ----------------------------------------------
stage_protect() {
	set -e
	if [[ $OS_FAMILY == deb ]]; then pkg_install fail2ban python3-systemd; else pkg_install fail2ban-server fail2ban-sendmail 2>/dev/null || pkg_install fail2ban; fi
	install -d -m 755 /etc/fail2ban/jail.d
	cat >/etc/fail2ban/jail.d/luckybx.conf <<EOF
# LuckyBX: файл перезаписывается
[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
ignoreip = 127.0.0.1/8 ::1 $(hostname -I 2>/dev/null)

# SSH: журнал берём из systemd, на свежем Debian файла auth.log нет
[sshd]
enabled = true
backend = systemd
port = $(os_ssh_port)
maxretry = 6
findtime = 10m
bantime = 1h

# подбор пароля к сайтам: nginx отвечает 429 и пишет об этом в журнал ошибок сайта
[nginx-limit-req]
enabled = true
port = http,https
# общий журнал есть всегда: без него на сервере без сайтов fail2ban не стартует вовсе
logpath = /var/log/nginx/error.log
          /var/log/nginx/*-error.log
maxretry = 5
findtime = 10m
bantime = 1h

# повторные нарушители: неделя
[recidive]
enabled = true
logpath = /var/log/fail2ban.log
bantime = 1w
findtime = 1d
EOF
	# журнал правила recidive пишет сам fail2ban: до первого запуска его нет, и без файла fail2ban не стартует
	touch /var/log/fail2ban.log
	systemctl enable -q fail2ban
	systemctl restart fail2ban
	sleep 2
	fail2ban-client status | grep 'Jail list'
}

protect_status() {
	local j
	systemctl is-active -q fail2ban || { echo "  fail2ban не работает: luckybx comp protect on"; return 0; }
	for j in sshd nginx-limit-req recidive; do
		fail2ban-client status "$j" 2>/dev/null | awk -v j="$j" '/Currently banned/{b=$NF} /Total banned/{t=$NF} END{printf "  %-16s сейчас заблокировано %s, всего %s\n", j, b, t}'
	done
}

protect_unban() {
	local ip="$1"
	valid_ip_or_net "$ip" || { ui_error "Укажите адрес: luckybx protect unban 203.0.113.5"; return 1; }
	fail2ban-client unban "$ip" >/dev/null 2>&1 && ui_success "Адрес $ip разблокирован" || ui_info "Адрес $ip не был заблокирован"
}
