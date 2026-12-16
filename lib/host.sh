#!/bin/bash
# Имя сервера и порт SSH: luckybx server hostname, luckybx server ssh-port.
# Порт SSH меняется с откатом: если за HOST_SSH_MINUTES никто не зашёл по новому порту и не подтвердил,
# sshd сам возвращается на прежний порт.

HOST_MARK='# luckybx: '
# пометки в /etc/hosts у строк, которые сбивали имя
HOST_BAD="${HOST_MARK}сбивала имя сервера: "
HOST_WAS="${HOST_MARK}было: "
HOST_REVERT_MARK="${HOST_MARK}порт SSH (откат)"
HOST_CLOUD_CFG=/etc/cloud/cloud.cfg.d/99-luckybx-hostname.cfg
HOST_BACKUP=/var/backups/luckybx
HOST_SSH_DROPIN=/etc/ssh/sshd_config.d/00-luckybx-port.conf
HOST_RUN=/run/luckybx/ssh-port
HOST_F2B=/etc/fail2ban/jail.d/luckybx.conf
HOST_SSH_MINUTES="${LBX_SSH_MINUTES:-5}"

host_ip4() { ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") {print $(i + 1); exit}}'; }

# --- имя сервера ---------------------------------------------------------------------------------

host_valid() {
	local h="$1" l
	((${#h} <= 253)) || return 1
	[[ "$h" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*$ ]] || return 1
	IFS=. read -ra l <<<"$h"
	for h in "${l[@]}"; do ((${#h} <= 63)) || return 1; done
}

# есть ли незакомментированная строка, где и полное, и короткое имя
host_has_pair() {
	awk -v f="$1" -v s="$2" '/^[[:space:]]*#/ {next}
		{ hf = 0; hs = 0; for (i = 2; i <= NF; i++) { if ($i == f) hf = 1; if ($i == s) hs = 1 } if (hf && hs) found = 1 }
		END { exit !found }' /etc/hosts 2>/dev/null
}

server_hostname() {
	local fqdn="${1,,}" short old_s old_f ip b changes cur tmp
	if [[ -z "$fqdn" ]]; then hostname -f 2>/dev/null || hostname; return 0; fi
	host_valid "$fqdn" || { ui_error "Имя «$1» не подходит: латиница, цифры, дефисы, части через точку, например srv1.example.ru"; return 1; }
	short=${fqdn%%.*}
	[[ "$fqdn" == *.* ]] || ui_warn "Имя без домена: для почты и сертификатов нужно полное, вида srv1.example.ru"
	old_s=$(hostname -s 2>/dev/null); old_f=$(hostname -f 2>/dev/null)
	# сломанное имя вроде localhost за «прежнее» не считаем, иначе задели бы строку localhost
	[[ "$old_s" =~ ^(localhost|ip6-) ]] && old_s=""
	[[ "$old_f" =~ ^(localhost|ip6-) ]] && old_f=""
	if [[ "$fqdn" == "$old_f" ]] && host_has_pair "$fqdn" "$short"; then
		ui_success "Имя сервера уже $fqdn"
		return 0
	fi

	b="$HOST_BACKUP/hostname-$(date +%Y%m%d-%H%M%S)"
	install -d -m 700 "$b"
	cp -p /etc/hosts "$b/"; [[ -f /etc/hostname ]] && cp -p /etc/hostname "$b/"

	if ! hostnamectl set-hostname "$short" 2>>"$LBX_LOG"; then
		# нет systemd-шины (контейнер): ставим руками
		echo "$short" >/etc/hostname; hostname "$short" 2>/dev/null
	fi

	ip=$(host_ip4); [[ -n "$ip" ]] || ip=127.0.1.1
	tmp=$(mktemp) || return 1
	# Строки, которые сбивают имя: наше короткое с чужим полным, прежнее имя, полное имя на 127.x
	# (так пишут cloud-init и установщик Ubuntu, тогда имя разрешается в loopback, а не во внешний
	# адрес). Строку комментируем, а если в ней ещё и localhost, убираем из неё только эти имена.
	# Строки сайтов (127.0.0.1 ДОМЕН # luckybx) не трогаем: по ним Битрикс ходит к себе локально.
	awk -v s="$short" -v f="$fqdn" -v os="$old_s" -v of="$old_f" -v ip="$ip" -v bad_m="$HOST_BAD" -v was_m="$HOST_WAS" '
		function isloc(x) { return x ~ /^(localhost(\.localdomain)?|localhost[46](\.localdomain[46])?|ip6-[a-z]+)$/ }
		function ours(x) { return x == s || x == f || (os != "" && x == os) || (of != "" && x == of) }
		/^[[:space:]]*#/ || NF < 2 { print; next }
		$1 == "127.0.0.1" && $NF == "luckybx" && $(NF - 1) == "#" { print; next }
		{
			hs = hf = ho = loc = 0
			for (i = 2; i <= NF; i++) {
				if ($i == s) hs = 1; if ($i == f) hf = 1
				if ((os != "" && $i == os) || (of != "" && $i == of)) ho = 1
				if (isloc($i)) loc = 1
			}
			bad = (hs && !hf && f != s) || (ho && !hf && !hs) || (hf && $1 ~ /^127\./ && ip !~ /^127\./)
			if (!bad) { print; next }
			print "  " $0 > "/dev/stderr"
			if (!loc) { print bad_m $0; next }
			out = $1; for (i = 2; i <= NF; i++) if (!ours($i) || isloc($i)) out = out " " $i
			print was_m $0; print out
		}' /etc/hosts >"$tmp" 2>"$tmp.msg"
	changes=$(cat "$tmp.msg")
	if [[ -n "$changes" ]]; then
		cat "$tmp" >/etc/hosts
		ui_warn "В /etc/hosts поправлены строки, которые сбивали имя:"
		echo "$changes"
	fi
	# имя вернули обратно: раскомментировать свою же прежнюю строку, а не плодить новую
	if [[ "$fqdn" == *.* ]] && ! host_has_pair "$fqdn" "$short" \
		&& grep -qxF "$HOST_BAD$ip $fqdn $short" /etc/hosts; then
		awk -v l="$HOST_BAD$ip $fqdn $short" -v m="$HOST_BAD" \
			'$0 == l && !done { print substr($0, length(m) + 1); done = 1; next } { print }' /etc/hosts >"$tmp" \
			&& cat "$tmp" >/etc/hosts
	fi
	rm -f "$tmp" "$tmp.msg"
	if [[ "$fqdn" == *.* ]] && ! host_has_pair "$fqdn" "$short"; then
		printf '%s %s %s\n' "$ip" "$fqdn" "$short" >>/etc/hosts
		ui_info "В /etc/hosts добавлено: $ip $fqdn $short"
	elif [[ "$fqdn" != *.* ]] && ! grep -qE "^[^#]*[[:space:]]${short}([[:space:]]|\$)" /etc/hosts; then
		printf '%s %s\n' "$ip" "$short" >>/etc/hosts
	fi

	# cloud-init при перезагрузке вернул бы имя и /etc/hosts из настроек хостера
	if [[ -d /etc/cloud/cloud.cfg.d ]]; then
		printf '%s\n%s\n%s\n' "${HOST_MARK}имя сервера задано вручную (luckybx server hostname)" 'preserve_hostname: true' 'manage_etc_hosts: false' >"$HOST_CLOUD_CFG"
	fi

	# почта сервера наша: имя в Postfix и /etc/mailname всегда новое
	if command -v postconf >/dev/null && [[ -f /etc/postfix/main.cf ]]; then
		cur=$(postconf -h myhostname 2>/dev/null)
		[[ "$cur" == "$fqdn" ]] || { postconf -e "myhostname=$fqdn" && systemctl reload postfix 2>/dev/null; }
	fi
	if [[ -f /etc/mailname && "$fqdn" == *.* ]]; then echo "$fqdn" >/etc/mailname; fi
	mail_local_dest

	event server.hostname "" ok "имя сервера $fqdn (было ${old_f:-не задано}), копии в $b"
	cur=$(hostname -f 2>/dev/null)
	if [[ "$fqdn" == *.* && "$cur" != "$fqdn" ]]; then
		ui_warn "hostname -f отвечает «$cur», а должно быть $fqdn: проверьте /etc/hosts"
	else
		ui_success "Имя сервера: $fqdn (прежние файлы в $b)"
	fi
	[[ -n "$(conf_get LBX_OFFSITE)" ]] \
		&& ui_warn "Копии вне сервера помечены именем сервера: прежние, под ${old_f:-старым именем}, остаются, но по сроку больше не удаляются"
	[[ "$fqdn" == *.* ]] && ui_info "Не забудьте A-запись $fqdn → $ip и обратную запись (PTR) у хостера: без них письма с сервера попадают в спам"
	return 0
}

# --- порт SSH ------------------------------------------------------------------------------------

host_ssh_ports() {
	local p
	p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}')
	[[ -n "$p" ]] || p=$(grep -hiE '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | awk '{print $2}')
	echo "${p:-22}"
}
host_ssh_unit() { if systemctl cat ssh.service >/dev/null 2>&1; then echo ssh; else echo sshd; fi; }

# Ubuntu 22.10+ слушает SSH через ssh.socket: порт берётся из sshd_config при daemon-reload,
# поэтому перезапускать надо сокет, одного ssh.service мало
host_ssh_restart() {
	local u; u=$(host_ssh_unit)
	if systemctl is-active -q ssh.socket 2>/dev/null; then
		systemctl daemon-reload
		systemctl restart ssh.socket
		systemctl is-active -q "$u" && systemctl restart "$u"
	else
		systemctl restart "$u"
	fi
}

host_listening() { [[ -n "$(ss -Hltn "( sport = :$1 )" 2>/dev/null)" ]]; }

host_fw_kind() {
	if command -v ufw >/dev/null && [[ "$(ufw status 2>/dev/null)" == "Status: active"* ]]; then echo ufw
	elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then echo firewalld
	else echo none; fi
}
host_fw_zones() { { firewall-cmd --get-active-zones 2>/dev/null | grep -v '^[[:space:]]'; firewall-cmd --get-default-zone 2>/dev/null; } | sort -u; }

# правила ufw для порта (в виде «allow 22/tcp», «allow from 203.0.113.5 to any port 22 proto tcp»…)
host_ufw_rules() {
	local p="$1" r
	while read -r r; do
		r=${r#ufw }
		# пометку comment '…' ufw при удалении не требует, а кавычки в ней словами не передать
		r=${r%% comment *}
		if [[ "$r" =~ (^|[[:space:]])(port[[:space:]]+)?$p(/tcp)?([[:space:]]|$) ]] \
			|| { [[ "$p" == 22 ]] && [[ "$r" =~ (^|[[:space:]])OpenSSH([[:space:]]|$) ]]; }; then
			echo "$r"
		fi
	done < <(ufw show added 2>/dev/null | grep '^ufw ')
	return 0
}

# открыть новый порт так же, как открыт прежний (если прежний только с отдельных адресов — с них же)
host_fw_open() {
	local new="$1" old="$2" r rules n=0 z
	case "$(host_fw_kind)" in
		ufw)
			rules=$(host_ufw_rules "$old")
			if [[ -n "$rules" ]] && ! grep -qv ' from ' <<<"$rules"; then
				while read -r r; do
					# shellcheck disable=SC2086  # правило ufw словами
					ufw ${r//port $old/port $new} >>"$LBX_LOG" 2>&1 && n=$((n + 1))
				done <<<"$rules"
				ui_info "ufw: порт $new открыт с тех же адресов, что и $old (правил: $n)"
			else
				ufw allow "$new/tcp" comment 'luckybx ssh' >>"$LBX_LOG" 2>&1 || ufw allow "$new/tcp" >>"$LBX_LOG" 2>&1
				ui_info "ufw: порт $new/tcp открыт"
			fi ;;
		firewalld)
			while read -r z; do
				[[ -n "$z" ]] && firewall-cmd -q --permanent --zone="$z" --add-port="$new/tcp" >>"$LBX_LOG" 2>&1
			done < <(host_fw_zones)
			firewall-cmd -q --reload
			ui_info "firewalld: порт $new/tcp открыт" ;;
		none)
			ui_warn "Фаервола ufw или firewalld не вижу, порт $new сам не открывал. Если у хостера свой фаервол в панели, откройте $new там" ;;
	esac
}

# открыт ли порт в фаерволе сейчас (до смены: тогда при откате его не закрываем)
host_fw_has() {
	local p="$1" z
	case "$(host_fw_kind)" in
		ufw) [[ -n "$(host_ufw_rules "$p")" ]] ;;
		firewalld)
			while read -r z; do
				[[ -n "$z" ]] && firewall-cmd -q --zone="$z" --query-port="$p/tcp" 2>/dev/null && return 0
			done < <(host_fw_zones)
			return 1 ;;
		*) return 1 ;;
	esac
}

host_fw_close() {
	local old="$1" r n=0 z
	case "$(host_fw_kind)" in
		ufw)
			while read -r r; do
				[[ -n "$r" ]] || continue
				# shellcheck disable=SC2086
				ufw --force delete $r >>"$LBX_LOG" 2>&1 && n=$((n + 1))
			done <<<"$(host_ufw_rules "$old")"
			ui_info "ufw: правил для порта $old убрано: $n" ;;
		firewalld)
			while read -r z; do
				[[ -n "$z" ]] || continue
				[[ "$old" == 22 ]] && firewall-cmd -q --permanent --zone="$z" --remove-service=ssh >>"$LBX_LOG" 2>&1
				firewall-cmd -q --permanent --zone="$z" --remove-port="$old/tcp" >>"$LBX_LOG" 2>&1
			done < <(host_fw_zones)
			firewall-cmd -q --reload
			ui_info "firewalld: порт $old закрыт" ;;
		none) ui_info "Фаервола нет, закрывать нечего. Порт $old больше не слушается" ;;
	esac
}

# SELinux (AlmaLinux, Rocky): sshd пустят на порт, только если он помечен ssh_port_t
host_selinux_allow() {
	local p="$1"
	command -v getenforce >/dev/null && [[ "$(getenforce)" != Disabled ]] || return 0
	command -v semanage >/dev/null || pkg_install policycoreutils-python-utils >>"$LBX_LOG" 2>&1 \
		|| { ui_error "Нет semanage, SELinux не пустит sshd на порт $p"; return 1; }
	semanage port -l 2>/dev/null | awk '$1=="ssh_port_t"' | grep -qE "[[:space:]]$p(,|$)" && return 0
	semanage port -a -t ssh_port_t -p tcp "$p" 2>>"$LBX_LOG" || semanage port -m -t ssh_port_t -p tcp "$p" 2>>"$LBX_LOG" \
		|| { ui_error "SELinux: не получилось пометить порт $p для SSH"; return 1; }
	ui_info "SELinux: порт $p разрешён для SSH"
}

# fail2ban: порты в секции [sshd] нашего файла
host_f2b_ports() {
	[[ -f "$HOST_F2B" ]] || return 0
	awk -v p="$1" '/^\[/ { s = ($0 == "[sshd]") } s && /^port[[:space:]]*=/ { print "port = " p; next } { print }' "$HOST_F2B" >"$HOST_F2B.tmp" \
		&& cat "$HOST_F2B.tmp" >"$HOST_F2B"
	rm -f "$HOST_F2B.tmp"
	systemctl is-active -q fail2ban && { fail2ban-client reload >>"$LBX_LOG" 2>&1 || systemctl restart fail2ban; }
	return 0
}

# из копии. Сначала убрать свой файл порта, потом вернуть файлы копии: если порт меняли не первый раз,
# в копии лежит свой же файл с прежним портом, и удалять его после восстановления нельзя
host_ssh_restore() {
	local b="$1" f
	rm -f "$HOST_SSH_DROPIN"
	cp -p "$b/sshd_config" /etc/ssh/sshd_config
	for f in "$b"/sshd_config.d/*; do [[ -e "$f" ]] && cp -p "$f" /etc/ssh/sshd_config.d/; done
	return 0
}

# Откат: если за HOST_SSH_MINUTES никто не подтвердил доступ из нового соединения, вернуть прежний sshd.
# Текущая сессия переживает смену порта, поэтому доказать доступ может только новое подключение.
host_ssh_arm() {
	local b="$1" old="$2" tok s="$HOST_RUN/revert.sh"
	tok="$(date +%s%N)-$$"
	rm -f "$HOST_RUN/ok" "$HOST_RUN/reverted"
	echo "$tok" >"$HOST_RUN/token"
	echo $(($(date +%s) + HOST_SSH_MINUTES * 60)) >"$HOST_RUN/deadline"
	cat >"$s" <<EOF
#!/bin/bash
tok="\$1"
while :; do
	[ "\$(cat $HOST_RUN/token 2>/dev/null)" = "\$tok" ] || exit 0
	[ -e $HOST_RUN/ok ] && exit 0
	[ "\$(date +%s)" -ge "\$(cat $HOST_RUN/deadline 2>/dev/null || echo 0)" ] && break
	sleep 5
done
rm -f "$HOST_SSH_DROPIN"
cp -p "$b/sshd_config" /etc/ssh/sshd_config
for f in "$b"/sshd_config.d/*; do [ -e "\$f" ] && cp -p "\$f" /etc/ssh/sshd_config.d/; done
# копия должна вернуть прежний порт; если нет, прописать его явно, иначе фаервол не пустит
sshd -T 2>/dev/null | grep -qx "port $old" || printf '%s\nPort %s\n' "$HOST_REVERT_MARK" "$old" >"$HOST_SSH_DROPIN"
if sshd -t; then
	if systemctl is-active -q ssh.socket; then systemctl daemon-reload; systemctl restart ssh.socket; fi
	systemctl restart $(host_ssh_unit)
fi
logger -t luckybx "доступ по новому порту SSH не подтвердили, вернул прежний sshd из $b"
LBX_BY=auto /usr/local/bin/luckybx server ssh-port reverted "$b" >/dev/null 2>&1
touch $HOST_RUN/reverted
EOF
	chmod 700 "$s"
	# отдельной службой: так откат переживёт и закрытое окно, и перезапуск sshd
	systemd-run --quiet --collect --unit "luckybx-ssh-revert-${tok%%-*}" /bin/bash "$s" "$tok" >/dev/null 2>&1 \
		|| { setsid /bin/bash "$s" "$tok" >/dev/null 2>&1 </dev/null & disown; }
}

host_ssh_wait() {
	local port="$1" host="$2" waited=0 now dl
	echo
	ui_warn "Проверьте вход по новому порту, иначе через $HOST_SSH_MINUTES мин SSH вернётся на прежний."
	ui_info "Это окно не закрывайте. В другом окне:"
	echo "    1) ssh -p $port root@$host"
	echo "    2) luckybx server ssh-port confirm"
	echo "$BASHPID" >"$HOST_RUN/waiting"
	while :; do
		[[ -e "$HOST_RUN/reverted" ]] && break
		[[ -e "$HOST_RUN/ok" ]] && { rm -f "$HOST_RUN/waiting"; return 0; }
		now=$(date +%s); dl=$(cat "$HOST_RUN/deadline" 2>/dev/null || echo 0)
		((now > dl + 30)) && break
		sleep 5; waited=$((waited + 5))
		((waited % 30 == 0 && dl > now)) && echo "    жду подтверждения, осталось ~$(((dl - now + 59) / 60)) мин"
	done
	rm -f "$HOST_RUN/waiting"
	return 1
}

# после подтверждения: закрыть прежний порт, если согласны (с --yes закрываем)
host_ssh_finish() {
	local new="$1" old="$2"
	rm -f "$HOST_RUN/token"
	event server.ssh_port "" ok "порт SSH $old → $new подтверждён"
	if [[ "${LBX_YES:-0}" == 1 ]] || ui_confirm "Закрыть прежний порт $old в фаерволе?" y; then
		host_fw_close "$old"
		host_f2b_ports "$new"
	else
		ui_info "Закрыть потом: $([[ $(host_fw_kind) == firewalld ]] && echo "firewall-cmd --permanent --remove-port=$old/tcp && firewall-cmd --reload" || echo "ufw delete allow $old/tcp")"
	fi
}

server_ssh_port_set() {
	local port="$1" rollback="$2" cur all b cfg=/etc/ssh/sshd_config f host
	if ! [[ "$port" =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then ui_error "Порт: число от 1 до 65535"; return 1; fi
	[[ -f "$cfg" ]] && command -v sshd >/dev/null || { ui_error "Не нашёл sshd и $cfg"; return 1; }
	if [[ -f "$HOST_RUN/token" ]] && [[ ! -e "$HOST_RUN/ok" && ! -e "$HOST_RUN/reverted" ]]; then
		ui_error "Прошлая смена порта ещё ждёт подтверждения: luckybx server ssh-port confirm"
		return 1
	fi
	all=$(host_ssh_ports); cur=$(head -n 1 <<<"$all")
	if grep -qx "$port" <<<"$all"; then ui_success "SSH уже на порту $port"; return 0; fi
	if host_listening "$port"; then
		ui_error "Порт $port уже занят: $(ss -Hltnp "( sport = :$port )" 2>/dev/null | grep -oP 'users:\(\("\K[^"]+' | head -n 1)"
		return 1
	fi
	((port < 1024)) && ui_info "Порт ниже 1024: такие часто заняты службами, проверьте, что $port свободен и у хостера"

	b="$HOST_BACKUP/ssh-$(date +%Y%m%d-%H%M%S)"
	install -d -m 700 "$b" "$HOST_RUN"
	cp -p "$cfg" "$b/"
	[[ -d /etc/ssh/sshd_config.d ]] && cp -rp /etc/ssh/sshd_config.d "$b/"

	# sshd берёт ПЕРВОЕ значение Port, а Include sshd_config.d/*.conf стоит в начале основного
	# конфига: файл 00-* читается раньше файлов cloud-init и хостера и побеждает
	if grep -qE '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/' "$cfg"; then
		sed -i -E 's/^([[:space:]]*Port[[:space:]]+[0-9]+)/#&/' "$cfg"
		for f in /etc/ssh/sshd_config.d/*.conf; do
			[[ -f "$f" && "$f" != "$HOST_SSH_DROPIN" ]] && sed -i -E 's/^([[:space:]]*Port[[:space:]]+[0-9]+)/#&/' "$f"
		done
		printf '%s\nPort %s\n' "${HOST_MARK}порт SSH (luckybx server ssh-port)" "$port" >"$HOST_SSH_DROPIN"
	elif grep -qE '^[#[:space:]]*Port[[:space:]]' "$cfg"; then
		sed -i -E "0,/^[#[:space:]]*Port[[:space:]].*/s//Port $port/" "$cfg"
	else
		printf 'Port %s\n' "$port" >>"$cfg"
	fi
	if ! sshd -t 2>>"$LBX_LOG"; then
		host_ssh_restore "$b"; ui_error "sshd -t не принял новый конфиг, вернул прежний (подробности в $LBX_LOG)"; return 1
	fi
	if ! grep -qx "$port" <<<"$(host_ssh_ports)"; then
		host_ssh_restore "$b"; ui_error "sshd всё равно на порту $(host_ssh_ports | tr '\n' ' '): где-то свой Port (Match?). Вернул прежний конфиг"; return 1
	fi
	host_selinux_allow "$port" || { host_ssh_restore "$b"; return 1; }
	if host_fw_has "$port"; then echo 1 >"$HOST_RUN/new_was_open"; else rm -f "$HOST_RUN/new_was_open"; fi
	host_fw_open "$port" "$cur"
	host_f2b_ports "$cur,$port"
	echo "$cur" >"$HOST_RUN/old"; echo "$port" >"$HOST_RUN/new"

	if ((rollback)); then host_ssh_arm "$b" "$cur"; else ui_warn "Без отката (--no-rollback): если порт не пустит, вход только через консоль хостера"; fi
	host_ssh_restart
	sleep 2
	if ! host_listening "$port"; then
		ui_error "sshd не слушает порт $port после перезапуска, возвращаю прежний"
		host_ssh_restore "$b"; host_ssh_restart; date +%s >"$HOST_RUN/ok"
		event server.ssh_port "" fail "порт SSH $cur → $port: sshd не поднялся на новом порту, вернул прежний"
		return 1
	fi
	event server.ssh_port "" info "порт SSH $cur → $port, ждёт подтверждения, копия $b"
	ui_success "SSH слушает порт $port, $cur уже нет (в фаерволе $cur пока открыт для отката)"
	host=$(host_ip4)
	if ((!rollback)); then host_ssh_finish "$port" "$cur"; return 0; fi
	# без терминала (скрипт, кабинет) не ждём: откат взведён, подтверждают отдельной командой
	if [[ ! -t 0 ]]; then
		ui_info "Подтвердите вход за $HOST_SSH_MINUTES мин: ssh -p $port root@${host:-АДРЕС}, затем luckybx server ssh-port confirm"
		return 0
	fi
	if ! host_ssh_wait "$port" "${host:-АДРЕС-СЕРВЕРА}"; then
		if [[ -e "$HOST_RUN/reverted" ]]; then ui_warn "Подтверждения не было: SSH вернулся на порт $cur"
		else ui_warn "Подтверждения не было, а откат не сработал. Проверьте: sshd -T | grep ^port"; fi
		return 1
	fi
	ui_success "Доступ по порту $port подтверждён"
	host_ssh_finish "$port" "$cur"
	return 0
}

# luckybx server ssh-port confirm: зовут из нового SSH-соединения
server_ssh_port_confirm() {
	local new old
	if [[ ! -f "$HOST_RUN/token" ]] || [[ -e "$HOST_RUN/reverted" ]]; then
		ui_info "Подтверждать нечего: смены порта SSH, которая ждёт ответа, нет"
		return 0
	fi
	new=$(cat "$HOST_RUN/new" 2>/dev/null); old=$(cat "$HOST_RUN/old" 2>/dev/null)
	date +%s >"$HOST_RUN/ok"
	ui_success "Доступ по порту ${new:-?} подтверждён, откат отменён"
	# если первое окно ждёт, прежний порт закрывает оно; иначе спрашиваем тут
	local w; w=$(cat "$HOST_RUN/waiting" 2>/dev/null)
	if [[ -n "$w" ]] && kill -0 "$w" 2>/dev/null; then
		ui_info "Прежний порт закроет первое окно, там же вопрос"
		return 0
	fi
	[[ -n "$new" && -n "$old" ]] && host_ssh_finish "$new" "$old"
	return 0
}

server_ssh_port() {
	local port="" rollback=1
	while (($#)); do
		case "$1" in
			--no-rollback) rollback=0 ;;
			confirm) server_ssh_port_confirm; return ;;
			# зовёт служба отката: только записать событие
			reverted)
				event server.ssh_port "" fail "доступ по новому порту SSH не подтвердили, вернул прежний sshd из ${2:-?}"
				[[ -s "$HOST_RUN/old" ]] && host_f2b_ports "$(cat "$HOST_RUN/old")"
				# новый порт открывали только ради смены: закрыть
				[[ -s "$HOST_RUN/new" && ! -e "$HOST_RUN/new_was_open" ]] && host_fw_close "$(cat "$HOST_RUN/new")" >/dev/null
				return 0 ;;
			-*) ui_error "Неизвестный ключ: $1"; return 1 ;;
			*) port="$1" ;;
		esac
		shift
	done
	if [[ -z "$port" ]]; then
		echo "Порт SSH: $(host_ssh_ports | tr '\n' ' ')"
		echo "Сменить: luckybx server ssh-port ПОРТ"
		return 0
	fi
	server_ssh_port_set "$port" "$rollback"
}
