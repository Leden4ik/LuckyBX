#!/bin/bash
# Сеть сервера: DNS-резолверы и режим IPv6.
#
# LBX_DNS в luckybx.conf:
#   auto   неработающие резолверы заменить, рабочие оставить (так ставится при установке)
#   keep   resolv.conf не трогать
#   адреса через пробел, используются первые три
# Система читает только первые три строки nameserver, поэтому резолверов три.
#
# LBX_IPV6 в luckybx.conf:
#   auto     IPv4 первым, только если IPv6 у хостера наружу не работает
#   prefer4  всегда ходить наружу по IPv4 первым, IPv6 не выключать
#   off      выключить IPv6 на сетевых интерфейсах без перезагрузки, ::1 на loopback остаётся
#   kernel   выключить IPv6 в ядре (ipv6.disable=1), нужна перезагрузка
#
#   luckybx server dns [auto|keep|адреса]
#   luckybx server ipv6 [auto|prefer4|off|kernel]

NET_PROBE=deb.debian.org
# Яндекс последним: на сервере за рубежом российский DNS ни к чему, он попадает в resolv.conf,
# только если из остальных отвечают меньше трёх (бывает у хостеров в РФ)
NET_DNS_PUBLIC="1.1.1.1 8.8.8.8 9.9.9.10 77.88.8.8"
NET_MARK='# luckybx: '
NET_OFF_MARK='#luckybx-ipv6-off# '
NET_BACKUP=/var/backups/luckybx
NET_SYSCTL=/etc/sysctl.d/60-luckybx-ipv6.conf
NET_GRUB=/etc/default/grub.d/60-luckybx-ipv6.cfg
NET_GAI_MARK='# luckybx: ipv4-first'
NET_IPV6_STATE=/var/lib/luckybx/ipv6.mode
NET_FINISH_UNIT=/etc/systemd/system/luckybx-ipv6-finish.service

# ---------------------------------------------------------------- DNS-резолверы

net_dig_ready() {
	command -v dig >/dev/null && return 0
	if [[ $OS_FAMILY == deb ]]; then pkg_install bind9-dnsutils >>"$LBX_LOG" 2>&1; else pkg_install bind-utils >>"$LBX_LOG" 2>&1; fi
	command -v dig >/dev/null
}

# кто ведёт resolv.conf: file, resolved, nm, other:<куда ссылка>
net_dns_manager() {
	local tgt; tgt=$(readlink -f /etc/resolv.conf 2>/dev/null)
	if [[ "$tgt" == /run/systemd/resolve/* ]] && systemctl is-active -q systemd-resolved 2>/dev/null; then echo resolved
	elif systemctl is-active -q NetworkManager 2>/dev/null && nmcli -t -f NAME con show --active 2>/dev/null | grep -qv '^lo$'; then echo nm
	elif [[ -L /etc/resolv.conf ]]; then echo "other:$tgt"
	else echo file; fi
}

# резолверы, к которым реально идут запросы (у systemd-resolved — его вышестоящие)
net_dns_upstream() {
	local f=/etc/resolv.conf l
	if [[ "$(net_dns_manager)" == resolved ]]; then
		# у systemd-resolved главный общий список, если он задан, иначе список интерфейса (DHCP)
		if command -v resolvectl >/dev/null; then
			l=$(resolvectl dns 2>/dev/null | awk -F': ' '/^Global:/{print $2}')
			[[ -n "${l// /}" ]] || l=$(resolvectl dns 2>/dev/null | awk -F': ' '/^Link /{print $2; exit}')
			[[ -n "${l// /}" ]] && { tr ' ' '\n' <<<"$l" | grep .; return 0; }
		fi
		[[ -f /run/systemd/resolve/resolv.conf ]] && f=/run/systemd/resolve/resolv.conf
	fi
	awk '$1=="nameserver"{print $2}' "$f" 2>/dev/null
}

# Без dig (минимальная Alma, Rocky): один запрос A через /dev/udp самого bash, ответ читаем по байтам.
# Нужен мастеру: он спрашивает про резолверы до установки пакетов.
net_dns_probe_raw() {
	local q="" l hex rc
	local IFS=.
	for l in $NET_PROBE; do q+="\\x$(printf '%02x' "${#l}")$l"; done
	unset IFS
	# заголовок: ID 0x4c58, рекурсия, один вопрос; дальше имя, тип A, класс IN
	# dd читает ровно один ответ и выходит, head ждал бы ещё и терял прочитанное по таймауту
	hex=$( { exec 3<>"/dev/udp/$1/53" && printf "\x4c\x58\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00${q}\x00\x00\x01\x00\x01" >&3 \
		&& timeout 3 dd bs=512 count=1 status=none <&3; } 2>/dev/null | od -An -v -tx1 | tr -d ' \n')
	[[ ${#hex} -ge 24 && "${hex:0:4}" == 4c58 ]] || { echo timeout; return 0; }
	rc=$((16#${hex:7:1}))
	case $rc in
		0) if [[ "${hex:12:4}" != 0000 ]]; then echo ok; else echo noanswer; fi ;;
		2) echo servfail ;;
		3) echo nxdomain ;;
		5) echo refused ;;
		*) echo "rcode$rc" ;;
	esac
}

# отвечает ли резолвер: ok, refused, servfail, timeout…
net_dns_probe() {
	local out st
	command -v dig >/dev/null || { net_dns_probe_raw "$1"; return 0; }
	out=$(dig "@$1" +tries=1 +time=3 A "$NET_PROBE" 2>/dev/null)
	st=$(grep -oP 'status: \K[A-Z]+' <<<"$out" | head -n 1)
	if [[ -z "$st" ]]; then echo timeout
	elif [[ "$st" == NOERROR ]] && grep -qE 'ANSWER: [1-9]' <<<"$out"; then echo ok
	else echo "${st,,}"; fi
}

# первые три отвечающих из кандидатов, по порядку
net_dns_pick() {
	local ns out=()
	for ns in "$@"; do
		[[ " ${out[*]} " == *" $ns "* ]] && continue
		[[ "$(net_dns_probe "$ns")" == ok ]] || continue
		out+=("$ns")
		((${#out[@]} >= 3)) && break
	done
	echo "${out[*]}"
}

net_dns_valid() {
	local a
	[[ -n "$1" ]] || return 1
	for a in $1; do
		[[ "$a" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ || "$a" =~ ^[0-9a-fA-F:]+:[0-9a-fA-F:]*$ ]] || return 1
	done
}

net_dns_write_file() {
	local f=/etc/resolv.conf bak ns
	install -d -m 700 "$NET_BACKUP"
	bak="$NET_BACKUP/resolv.conf.$(date +%Y%m%d-%H%M%S)"
	cp -p "$f" "$bak" 2>/dev/null || : >"$bak"
	{
		echo "${NET_MARK}DNS (luckybx server dns), прежний файл: $bak"
		grep -E '^(search|domain)[[:space:]]' "$bak"
		for ns in "$@"; do echo "nameserver $ns"; done
		echo "options timeout:2 attempts:2"
	} >"$f.luckybx-new"
	cat "$f.luckybx-new" >"$f"; rm -f "$f.luckybx-new"
	if ! getent ahostsv4 "$NET_PROBE" >/dev/null; then
		cat "$bak" >"$f"
		ui_warn "С новыми резолверами имена не разрешаются, вернул прежний resolv.conf"
		return 1
	fi
	# DHCP-клиент не должен переписать файл при продлении аренды
	if [[ -d /etc/dhcp/dhclient-enter-hooks.d ]]; then
		printf '%s\n%s\n' "${NET_MARK}resolv.conf ведёт LuckyBX, не DHCP" 'make_resolv_conf() { :; }' >/etc/dhcp/dhclient-enter-hooks.d/luckybx-resolv
	fi
	if [[ -f /etc/dhcpcd.conf ]] && ! grep -qE '^nohook[[:space:]]+resolv\.conf' /etc/dhcpcd.conf; then
		printf '\n%sDNS\nnohook resolv.conf\n' "$NET_MARK" >>/etc/dhcpcd.conf
	fi
}

net_dns_write_resolved() {
	local f=/etc/systemd/resolved.conf.d/luckybx-dns.conf old=""
	install -d -m 755 /etc/systemd/resolved.conf.d
	[[ -f "$f" ]] && old=$(cat "$f")
	# прежние версии клали сюда только второй DNS, теперь список целиком в luckybx-dns.conf
	grep -qs '^# LuckyBX: ' /etc/systemd/resolved.conf.d/luckybx.conf && rm -f /etc/systemd/resolved.conf.d/luckybx.conf
	# пустой DNS= сбрасывает список из resolved.conf: хостеры прописывают туда свои резолверы
	printf '%sDNS\n[Resolve]\nDNS=\nDNS=%s\nDomains=~.\n' "$NET_MARK" "$*" >"$f"
	systemctl restart systemd-resolved
	if ! getent ahostsv4 "$NET_PROBE" >/dev/null; then
		if [[ -n "$old" ]]; then printf '%s
' "$old" >"$f"; else rm -f "$f"; fi
		systemctl restart systemd-resolved
		ui_warn "С новыми резолверами имена не разрешаются, вернул прежнюю настройку systemd-resolved"
		return 1
	fi
}

# NetworkManager (AlmaLinux, Rocky): DNS у активного соединения, прежние значения сохраняем
net_dns_write_nm() {
	local con dev old odns oign
	con=$(nmcli -t -f NAME,DEVICE con show --active | grep -v ':lo$' | head -n 1)
	dev=${con##*:}; con=${con%%:*}
	[[ -n "$con" ]] || { ui_warn "Не нашёл активное соединение NetworkManager, DNS не менял"; return 1; }
	old=$(nmcli -g ipv4.dns,ipv4.ignore-auto-dns con show "$con" 2>/dev/null | tr '\n' '|')
	# LBX_DNS_NM_OLD — что было до LuckyBX (на будущее, вернуть как у хостера), пишем один раз
	[[ -n "$(conf_get LBX_DNS_NM_OLD)" ]] || conf_set LBX_DNS_NM_OLD "$con|$old"
	nmcli con mod "$con" ipv4.dns "$*" ipv4.ignore-auto-dns yes && nmcli dev reapply "$dev" >/dev/null || return 1
	sleep 1
	if ! getent ahostsv4 "$NET_PROBE" >/dev/null; then
		# откат на то, что было прямо перед этой сменой, а не на самое первое
		IFS='|' read -r odns oign <<<"$old"
		nmcli con mod "$con" ipv4.dns "${odns//,/ }" ipv4.ignore-auto-dns "${oign:-no}" && nmcli dev reapply "$dev" >/dev/null
		ui_warn "С новыми резолверами имена не разрешаются, вернул прежние DNS соединения $con"
		return 1
	fi
}

net_dns_ours() {
	grep -qsF "$NET_MARK" /etc/resolv.conf || [[ -f /etc/systemd/resolved.conf.d/luckybx-dns.conf ]] \
		|| [[ -n "$(conf_get LBX_DNS_NM_OLD)" ]]
}

# net_dns_apply: привести резолверы к LBX_DNS
net_dns_apply() {
	local mode cur bad="" good="" ns want mgr
	mode=$(conf_get LBX_DNS auto)
	[[ "$mode" == keep ]] && return 0
	net_dig_ready || :   # не поставился: проверяем без него, net_dns_probe_raw
	mgr=$(net_dns_manager)
	cur=$(net_dns_upstream | head -n 3 | tr '\n' ' '); cur=${cur% }
	for ns in $cur; do
		if [[ "$(net_dns_probe "$ns")" == ok ]]; then good+=" $ns"; else bad+=" $ns"; fi
	done
	if [[ "$mode" == auto ]]; then
		# всё отвечает и резолверов хотя бы два: ничего не меняем
		if [[ -z "$bad" ]] && (($(wc -w <<<"$cur") >= 2)) && ! net_dns_ours; then return 0; fi
		# файл уже наш: публичные адреса берём в порядке NET_DNS_PUBLIC, впереди остаются только чужие рабочие
		if net_dns_ours; then
			local keep=""
			for ns in $good; do [[ " $NET_DNS_PUBLIC " == *" $ns "* ]] || keep+=" $ns"; done
			good=$keep
		fi
		# shellcheck disable=SC2086
		want=$(net_dns_pick $good $NET_DNS_PUBLIC)
	else
		net_dns_valid "$mode" || { ui_warn "LBX_DNS: «$mode» не похоже на список адресов, не меняю"; return 0; }
		want=$(awk '{print $1, $2, $3}' <<<"$mode" | sed 's/ *$//')
		for ns in $want; do [[ "$(net_dns_probe "$ns")" == ok ]] || ui_warn "Резолвер $ns сейчас не отвечает"; done
	fi
	[[ -n "$bad" ]] && ui_warn "Не отвечают резолверы:$bad"
	[[ -n "$want" ]] || { ui_warn "Ни один из запасных резолверов не ответил, resolv.conf не меняю"; return 0; }
	[[ "$want" == "$cur" ]] && return 0
	# shellcheck disable=SC2086  # $want — список адресов, делится на слова нарочно
	case "$mgr" in
		file) net_dns_write_file $want || return 1 ;;
		resolved) net_dns_write_resolved "$want" || return 1 ;;
		nm) net_dns_write_nm "$want" || return 1 ;;
		*) ui_warn "resolv.conf ссылается на ${mgr#other:}, им управляет другая программа. Нужные резолверы: $want"; return 0 ;;
	esac
	event server.dns "" ok "DNS: $want"
	ui_success "DNS-резолверы: $want"
}

# строки для luckybx check: уровень|ключ|текст
net_dns_collect() {
	local all ns st good=0
	all=$(net_dns_upstream | head -n 3)
	[[ -n "$all" ]] || { echo "crit|dns|в resolv.conf нет ни одного DNS-резолвера"; return 0; }
	for ns in $all; do
		st=$(net_dns_probe "$ns")
		if [[ "$st" == ok ]]; then good=$((good + 1)); else echo "warn|dns:$ns|DNS-резолвер $ns не отвечает ($st): luckybx server dns auto"; fi
	done
	((good > 0)) || echo "crit|dns|ни один DNS-резолвер не отвечает"
	return 0
}

net_dns_cmd() {
	local arg="$*" ns st prev
	if [[ -n "$arg" ]]; then
		[[ "$arg" == auto || "$arg" == keep ]] || net_dns_valid "$arg" \
			|| { ui_error "Нужно auto, keep или адреса через пробел, например: luckybx server dns 1.1.1.1 77.88.8.8"; return 1; }
		prev=$(conf_get LBX_DNS auto)
		conf_set LBX_DNS "$arg"
		[[ "$arg" == keep ]] && { ui_success "resolv.conf больше не трогаю"; return 0; }
		# новые резолверы не заработали и прежние возвращены: режим тоже прежний, иначе
		# обновления будут снова пробовать нерабочие адреса
		net_dns_apply || { conf_set LBX_DNS "$prev"; ui_info "Режим остался прежним: $prev"; }
	fi
	net_dig_ready || :   # не поставился: проверяем без него, net_dns_probe_raw
	ui_info "Режим: $(conf_get LBX_DNS auto)"
	for ns in $(net_dns_upstream | head -n 3); do
		st=$(net_dns_probe "$ns")
		if [[ "$st" == ok ]]; then ui_success "$ns: отвечает"; else ui_warn "$ns: не отвечает ($st)"; fi
	done
	[[ -n "$arg" ]] || ui_info "Сменить: luckybx server dns auto | keep | адреса через пробел"
	return 0
}

# ---------------------------------------------------------------- IPv6

net_kernel_v6_off() { [[ ! -d /proc/sys/net/ipv6 ]]; }

# можно ли писать listen [::] в конфиги nginx
# у файлов в /proc размер всегда 0, поэтому проверяем содержимое, а не -s
net_listen_v6_ok() {
	[[ "$(conf_get LBX_IPV6 auto)" != kernel ]] && grep -q . /proc/net/if_inet6 2>/dev/null
}

# 0 — IPv6 наружу работает, 1 — не работает, 2 — проверить нечем
net_v6_egress() {
	ip -6 addr show scope global 2>/dev/null | grep -q inet6 && ip -6 route show default 2>/dev/null | grep -q . || return 2
	local h a tried=0
	for h in deb.debian.org www.google.com one.one.one.one; do
		a=$(getent ahostsv6 "$h" 2>/dev/null | awk '$1 !~ /^::ffff:/ {print $1; exit}')
		[[ -n "$a" ]] || continue
		tried=1
		timeout 6 bash -c "exec 3<>/dev/tcp/$a/443" 2>/dev/null && return 0
	done
	((tried)) && return 1
	return 2
}

net_gai_on() {
	grep -qsxF "$NET_GAI_MARK" /etc/gai.conf && return 0
	printf '%s\nprecedence ::ffff:0:0/96  100\n' "$NET_GAI_MARK" >>/etc/gai.conf
}
net_gai_off() {
	grep -qsxF "$NET_GAI_MARK" /etc/gai.conf && sed -i "\|^${NET_GAI_MARK}\$|{N;d}" /etc/gai.conf
	return 0
}

net_sysctl_on() {
	printf '%s\n' "${NET_MARK}IPv6 выключен на интерфейсах, loopback оставлен" \
		'-net.ipv6.conf.all.disable_ipv6 = 1' '-net.ipv6.conf.default.disable_ipv6 = 1' \
		'-net.ipv6.conf.lo.disable_ipv6 = 0' >"$NET_SYSCTL"
	net_kernel_v6_off && return 0
	sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1 >/dev/null
	sysctl -qw net.ipv6.conf.lo.disable_ipv6=0 >/dev/null
}
net_sysctl_off() {
	local f
	[[ -f "$NET_SYSCTL" ]] || return 0
	rm -f "$NET_SYSCTL"
	net_kernel_v6_off && return 0
	for f in /proc/sys/net/ipv6/conf/*/disable_ipv6; do echo 0 >"$f" 2>/dev/null; done
	ui_info "IPv6 на интерфейсах снова включён, статические адреса вернутся после перезагрузки"
}

# NetworkManager сам включает IPv6 на своих соединениях: выключаем и там, прежний способ храним
net_nm_v6() { # on|off
	command -v nmcli >/dev/null && systemctl is-active -q NetworkManager || return 0
	local con old
	if [[ "$1" == off ]]; then
		while IFS=: read -r con _; do
			[[ -n "$con" && "$con" != lo ]] || continue
			old=$(nmcli -g ipv6.method con show "$con")
			[[ "$old" == disabled ]] && continue
			echo "$con|$old" >>"$NET_BACKUP/nm-ipv6.methods"
			nmcli con mod "$con" ipv6.method disabled && nmcli con up "$con" >/dev/null 2>&1
		done < <(nmcli -t -f NAME,DEVICE con show --active)
	elif [[ -f "$NET_BACKUP/nm-ipv6.methods" ]]; then
		while IFS='|' read -r con old; do
			[[ -n "$con" ]] && nmcli con mod "$con" ipv6.method "${old:-auto}" && nmcli con up "$con" >/dev/null 2>&1
		done <"$NET_BACKUP/nm-ipv6.methods"
		rm -f "$NET_BACKUP/nm-ipv6.methods"
	fi
	return 0
}

# секции «iface … inet6» в /etc/network/interfaces: иначе ifupdown при загрузке спотыкается о выключенный IPv6
net_if_files() {
	local f d="${NET_IF_DIR:-/etc/network}"
	for f in "$d/interfaces" "$d"/interfaces.d/*; do [[ -f "$f" ]] && echo "$f"; done
	return 0
}
net_if_comment() {
	local f
	while read -r f; do
		grep -qE '^[[:space:]]*iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6([[:space:]]|$)' "$f" || continue
		install -d -m 700 "$NET_BACKUP"
		cp -p "$f" "$NET_BACKUP/$(basename "$f").$(date +%Y%m%d-%H%M%S)"
		awk -v m="$NET_OFF_MARK" '
			/^[[:space:]]*(iface|auto|allow-[^[:space:]]+|mapping|source|source-directory|no-auto-down|no-scripts)([[:space:]]|$)/ {
				in6 = ($1 == "iface" && $3 == "inet6")
			}
			{ if (in6 && $0 !~ /^[[:space:]]*$/) print m $0; else print }' "$f" >"$f.luckybx-tmp" && cat "$f.luckybx-tmp" >"$f"
		rm -f "$f.luckybx-tmp"
		ui_info "Секции inet6 в $f закомментированы"
	done < <(net_if_files)
	return 0
}
net_if_restore() {
	local f
	while read -r f; do
		grep -qF "$NET_OFF_MARK" "$f" || continue
		sed -i "s|^${NET_OFF_MARK}||" "$f"
		ui_info "Секции inet6 в $f возвращены"
	done < <(net_if_files)
	return 0
}

# listen [::] в nginx: при выключенном в ядре IPv6 nginx с ними не запустится
net_nginx_files() { local f; for f in /etc/nginx/conf.d/*.conf /etc/nginx/nginx.conf; do [[ -f "$f" ]] && echo "$f"; done; return 0; }
net_listens_off() {
	local f n=0
	while read -r f; do
		grep -qE '^[[:space:]]*listen[[:space:]]+\[::\]' "$f" || continue
		sed -i -E "s/^([[:space:]]*)(listen[[:space:]]+\[::\])/\1${NET_OFF_MARK}\2/" "$f"
		n=$((n + 1))
	done < <(net_nginx_files)
	((n)) || return 0
	if nginx -t >>"$LBX_LOG" 2>&1; then systemctl reload nginx; else ui_warn "nginx -t не прошёл после правки listen [::], подробности в $LBX_LOG"; fi
	ui_info "listen [::] в nginx закомментированы: файлов $n"
}
net_listens_pending() {
	local f
	while read -r f; do grep -qF "$NET_OFF_MARK" "$f" && return 0; done < <(net_nginx_files)
	return 1
}
net_listens_on() {
	local f n=0
	if net_kernel_v6_off; then
		net_listens_pending && ui_info "listen [::] вернутся сами после перезагрузки"
		return 0
	fi
	while read -r f; do
		grep -qF "$NET_OFF_MARK" "$f" || continue
		sed -i "s/${NET_OFF_MARK}//" "$f"; n=$((n + 1))
	done < <(net_nginx_files)
	((n)) || return 0
	nginx -t >>"$LBX_LOG" 2>&1 && systemctl reload nginx
	ui_info "listen [::] в nginx возвращены: файлов $n"
}

# после выхода из kernel listen [::] можно вернуть только после перезагрузки: одноразовая служба
net_finish_unit() {
	local mode; mode=$(conf_get LBX_IPV6 auto)
	if [[ "$mode" != kernel ]] && net_kernel_v6_off && net_listens_pending; then
		[[ -f "$NET_FINISH_UNIT" ]] && return 0
		printf '%s\n' '[Unit]' 'Description=LuckyBX: return listen [::] after IPv6 is back in the kernel' \
			'After=network-online.target nginx.service' 'ConditionPathExists=/proc/sys/net/ipv6' \
			'[Service]' 'Type=oneshot' "ExecStart=/usr/local/bin/luckybx --yes server ipv6 $mode" \
			'[Install]' 'WantedBy=multi-user.target' >"$NET_FINISH_UNIT"
		systemctl daemon-reload; systemctl enable -q luckybx-ipv6-finish.service
	elif [[ -f "$NET_FINISH_UNIT" ]]; then
		systemctl disable -q luckybx-ipv6-finish.service; rm -f "$NET_FINISH_UNIT"; systemctl daemon-reload
	fi
	return 0
}

# Redis и Valkey: обязательный ::1 в bind не даст запуститься без IPv6 в ядре
net_redis_fix() {
	local f
	for f in /etc/redis/redis.conf /etc/redis.conf /etc/valkey/valkey.conf; do
		[[ -f "$f" ]] && grep -qE '^bind .*[[:space:]]::1([[:space:]]|$)' "$f" || continue
		sed -i -E '/^bind /s/[[:space:]]::1([[:space:]]|$)/\1/' "$f"
		ui_info "Redis: из bind убран ::1 ($f)"
	done
	return 0
}

net_grub_ready() {
	if systemd-detect-virt -cq 2>/dev/null; then
		ui_warn "Это контейнер ($(systemd-detect-virt -c)), ядром управляет хостер: режим kernel недоступен, подойдёт off"
		return 1
	fi
	command -v update-grub >/dev/null || command -v grubby >/dev/null \
		|| { ui_warn "Нет update-grub и grubby: режим kernel недоступен, подойдёт off"; return 1; }
}
net_grub_on() {
	if command -v grubby >/dev/null; then
		grubby --update-kernel=ALL --args=ipv6.disable=1 >>"$LBX_LOG" 2>&1 || return 1
		# новые ядра берут параметры отсюда
		grep -q 'ipv6.disable=1' /etc/default/grub 2>/dev/null \
			|| sed -i -E 's/^(GRUB_CMDLINE_LINUX="[^"]*)"/\1 ipv6.disable=1"/' /etc/default/grub
	else
		install -d -m 755 /etc/default/grub.d
		printf '%s\n%s\n' "${NET_MARK}IPv6 выключен в ядре" 'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX ipv6.disable=1"' >"$NET_GRUB"
		update-grub >>"$LBX_LOG" 2>&1 || { rm -f "$NET_GRUB"; update-grub >>"$LBX_LOG" 2>&1; return 1; }
	fi
}
net_grub_set() { [[ -f "$NET_GRUB" ]] || grep -qs 'ipv6.disable=1' /etc/default/grub; }
net_grub_off() {
	net_grub_set || return 0
	if [[ -f "$NET_GRUB" ]]; then
		rm -f "$NET_GRUB"; update-grub >>"$LBX_LOG" 2>&1
	elif command -v grubby >/dev/null; then
		grubby --update-kernel=ALL --remove-args=ipv6.disable=1 >>"$LBX_LOG" 2>&1
		sed -i -E 's/ ipv6\.disable=1//' /etc/default/grub
	fi
	net_kernel_v6_off && ui_warn "IPv6 в ядре вернётся после перезагрузки: luckybx server reboot"
	return 0
}

net_ipv6_valid() { [[ "$1" == auto || "$1" == prefer4 || "$1" == off || "$1" == kernel ]]; }

# net_ipv6_apply: привести сервер к LBX_IPV6
net_ipv6_apply() {
	local mode prev
	mode=$(conf_get LBX_IPV6 auto)
	prev=$(cat "$NET_IPV6_STATE" 2>/dev/null); prev=${prev:-auto}
	net_ipv6_valid "$mode" || { ui_warn "LBX_IPV6: «$mode» не из auto, prefer4, off, kernel"; return 0; }
	if [[ "$mode" == kernel ]] && ! net_grub_ready; then return 0; fi
	install -d -m 700 "$NET_BACKUP"
	case "$mode" in
		auto|prefer4)
			net_grub_off
			net_sysctl_off
			net_nm_v6 on
			net_if_restore
			net_listens_on
			if [[ "$mode" == prefer4 ]]; then
				net_gai_on
			else
				[[ "$prev" != auto ]] && net_gai_off
				local rc=0
				net_v6_egress || rc=$?
				((rc == 1)) && net_gai_on
				((rc == 0)) && net_gai_off
			fi
			;;
		off|kernel)
			net_if_comment
			net_nm_v6 off
			net_sysctl_on
			net_gai_on
			if [[ "$mode" == kernel ]]; then
				net_listens_off
				net_redis_fix
				net_grub_set || net_grub_on || { ui_warn "Не удалось добавить параметр ядра, подробности в $LBX_LOG"; }
			else
				net_grub_off
				net_listens_on
			fi
			;;
	esac
	net_finish_unit
	install -d -m 755 "${NET_IPV6_STATE%/*}" && echo "$mode" >"$NET_IPV6_STATE"
	event server.ipv6 "" ok "IPv6: $mode (был $prev)"
	[[ "$mode" == "$prev" ]] && return 0
	case "$mode" in
		auto) ui_success "IPv6: обычный режим, IPv4 первым только если IPv6 у хостера не работает" ;;
		prefer4) ui_success "IPv6: наружу по IPv4 первым, IPv6 не выключен" ;;
		off) ui_success "IPv6 выключен на интерфейсах, ::1 на loopback оставлен. Вернуть: luckybx server ipv6 auto" ;;
		kernel) if net_kernel_v6_off; then ui_success "IPv6 выключен в ядре"
			else ui_warn "IPv6 выключится в ядре после перезагрузки: luckybx server reboot. До неё он выключен на интерфейсах"; fi ;;
	esac
}

net_ipv6_collect() {
	case "$(conf_get LBX_IPV6 auto)" in
		off) [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == 1 ]] || net_kernel_v6_off \
			|| echo "warn|ipv6|LBX_IPV6=off, но IPv6 на интерфейсах включён: luckybx server ipv6 off" ;;
		kernel)
			if net_kernel_v6_off; then
				local f
				for f in $(net_nginx_files); do
					grep -qE '^[[:space:]]*listen[[:space:]]+\[::\]' "$f" && echo "crit|ipv6:$f|в $f есть listen [::], а IPv6 в ядре выключен: luckybx server ipv6 kernel"
				done
			else
				echo "warn|ipv6|IPv6 выключится в ядре после перезагрузки: luckybx server reboot"
			fi ;;
	esac
	return 0
}

net_ipv6_cmd() {
	local arg="${1:-}" a
	if [[ -n "$arg" ]]; then
		net_ipv6_valid "$arg" || { ui_error "Нужно auto, prefer4, off или kernel"; return 1; }
		if [[ "$arg" == kernel ]] && ! net_grub_ready; then return 1; fi
		conf_set LBX_IPV6 "$arg"
		net_ipv6_apply
		echo
	fi
	ui_info "Режим: $(conf_get LBX_IPV6 auto)"
	if net_kernel_v6_off; then
		ui_info "IPv6 в ядре: выключен"
	else
		if [[ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" == 1 ]]; then ui_info "IPv6 на интерфейсах: выключен"
		else ui_info "IPv6 на интерфейсах: включён"; fi
		a=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/{print $2}' | head -n 3 | tr '\n' ' ')
		ui_info "Глобальные IPv6-адреса: ${a:-нет}"
		if [[ -n "$a" ]]; then
			net_v6_egress; case $? in 0) ui_success "IPv6 наружу работает" ;; 1) ui_warn "IPv6 наружу не работает" ;; esac
		fi
	fi
	grep -qsxF "$NET_GAI_MARK" /etc/gai.conf && ui_info "IPv4 первым: да"
	[[ -n "$arg" ]] || ui_info "Сменить: luckybx server ipv6 auto | prefer4 | off | kernel"
	return 0
}
